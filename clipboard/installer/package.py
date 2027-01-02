#!/usr/bin/env python3
"""Package prebuilt native clients as per-user, single-file Windows installers."""
import argparse
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parent
VERSION = '5.2.20'
UPGRADE_CODE = '{1BCD95E6-8B70-40C6-A9A8-AD388C08D3C3}'
ARCH = {'x64': ('x64', 0x8664), 'arm64': ('Arm64', 0xaa64)}
RUN = r'Software\Microsoft\Windows\CurrentVersion\Run'
META = r'Software\XinhuClipboard\Installer'
NEW = 'NOT Installed AND NOT OLDPRODUCTS AND NOT PRIORLOGIN AND NOT REMOVE'
COMMAND = '"[INSTALLFOLDER]XinhuClipboard.exe" --background'
# AppSearch precedes removal of the old product. During repair, upgrade and
# uninstall touch Run only when it points to this installation. Otherwise the
# formatted registry path keeps a private copy of the command in Installer.
OWN_OR_FRESH = ('PRIORLOGIN ~= ExpectedLogin OR (' + NEW +
                ' AND (XH_LOGIN = "1" OR (UILevel < 5 AND NOT XH_LOGIN)))')


def run(*args, cwd=None):
    return subprocess.run(args, cwd=cwd, check=True, stdout=subprocess.PIPE).stdout


def table(msi, name):
    lines = run('msiinfo', 'export', msi, name).decode().splitlines()
    keys = lines[0].split('\t')
    return [dict(zip(keys, line.split('\t'))) for line in lines[3:] if line]


def guid(name):
    return str(uuid.uuid5(uuid.NAMESPACE_URL, 'local.kirius.xinhu-clipboard/' + name)).upper()


def idt(stage, name, columns, types, keys, rows):
    # libmsi imports UTF-8 text, storing it in the database's own codepage.
    lines = [columns.split(), types.split(), [name] + keys.split()]
    for row in rows:
        if len(row) != len(lines[0]):
            raise ValueError((name, row))
        lines.append(list(map(str, row)))
    path = stage / (name + '.idt')
    path.write_bytes(''.join('\t'.join(row) + '\r\n' for row in lines).encode())
    return ['-i', path.name]


def dialogs(stage):
    # Use the built-in Windows Installer controls. No scripting runtimes,
    # bundled UI DLLs or elevated custom executables are required.
    dialogs, controls, events = [], [], []
    def page(name, heading, detail, accept, cancel, first='Accept'):
        default = 'Cancel' if name == 'MaintenanceDlg' else 'Accept'
        initial = default if name == 'MaintenanceDlg' else first
        dialogs.append((name, 50, 50, 348, 165, 3, '心狐互联安装程序', initial, default, 'Cancel'))
        def control(ident, kind, x, y, w, h, label, nxt='', prop='', attrs=3):
            controls.append((name, ident, kind, x, y, w, h, attrs, prop, label, nxt, ''))
        control('Title', 'Text', 16, 13, 316, 21, r'{\Heading}' + heading, attrs=65539)
        control('Body', 'Text', 16, 43, 316, 47, detail, attrs=65539)
        if first == 'Login':
            control('Login', 'CheckBox', 16, 95, 316, 17, '登录 Windows 时自动启动，在托盘运行', 'Accept', 'XH_LOGIN')
        control('Rule', 'Line', 0, 122, 348, 1, '')
        control('Accept', 'PushButton', 164, 134, 85, 20, accept, 'Cancel')
        control('Cancel', 'PushButton', 257, 134, 75, 20, cancel, first)
        if name == 'DoneDlg':
            events.append((name, 'Accept', 'DoAction', 'OpenClient', '1', 1))
        if name == 'MaintenanceDlg':
            events.append((name, 'Accept', 'Remove', 'ALL', '1', 1))
        events.append((name, 'Accept', 'EndDialog', 'Return', '1', 2))
        events.append((name, 'Cancel', 'EndDialog', 'Return' if name == 'DoneDlg' else 'Exit', '1', 1))

    page('WelcomeDlg', '安装心狐互联', '仅为当前用户安装，并在开始菜单中添加快捷方式。'
         '如果便携版正在运行，请先从托盘退出。原来的设备配对与同步偏好会保留。',
         '安装', '取消', 'Login')
    page('KeepDlg', '安装心狐互联', '请先退出正在运行的心狐互联。安装程序会保留原有的配对、同步偏好和登录启动设置。',
         '继续安装', '取消')
    page('MaintenanceDlg', '已安装心狐互联', '可在开始菜单中打开应用。若要卸载，请先从托盘退出程序。'
         '卸载会保留当前用户的配对信息与偏好，请在卸载前按需解除配对。', '卸载', '取消')
    page('DoneDlg', '心狐互联已安装', '已配对的电脑可自动重连。新设备请在 Mac 的心狐管理中选择“小功能”并点击“配对 Windows”。'
         '两端升级后，即可按需开启键鼠、监控和音频共享。', '打开并完成', '完成')
    return (
        idt(stage, 'TextStyle', 'TextStyle FaceName Size Color StyleBits', 's72 s32 i2 I4 I2', 'TextStyle',
            [('Normal', 'Microsoft YaHei UI', 9, '', 0), ('Heading', 'Microsoft YaHei UI', 13, '', 1)]) +
        idt(stage, 'Dialog', 'Dialog HCentering VCentering Width Height Attributes Title Control_First Control_Default Control_Cancel',
            's72 i2 i2 i2 i2 I4 L128 s50 S50 S50', 'Dialog', dialogs) +
        idt(stage, 'Control', 'Dialog_ Control Type X Y Width Height Attributes Property Text Control_Next Help',
            's72 s50 s20 i2 i2 i2 i2 I4 S50 L0 S50 L50', 'Dialog_ Control', controls) +
        idt(stage, 'ControlEvent', 'Dialog_ Control_ Event Argument Condition Ordering', 's72 s50 s50 l255 S255 I2',
            'Dialog_ Control_ Event Argument Condition', events) +
        idt(stage, 'CheckBox', 'Property Value', 's72 L64', 'Property', [('XH_LOGIN','1')]))


def edit(stage, template):
    msi = stage / 'client.msi'
    (stage / '_ForceCodepage.idt').write_bytes(b'\r\n\r\n936\t_ForceCodepage\r\n')
    # wixl 0.106 hard-codes language 1033 and does not have an Arm64 switch.
    # Both architectures use the same data-only 64-bit MSI tables. Select the
    # final native target in PID_TEMPLATE, with a different product & package.
    run('msibuild', msi, '-s', 'Xinhu Clipboard', 'Xinhu', template + ';2052',
        '{' + str(uuid.uuid4()).upper() + '}', cwd=stage)
    run('msibuild', msi, '-i', '_ForceCodepage.idt', cwd=stage)
    statements = [
        "UPDATE `Property` SET `Value`='心狐互联' WHERE `Property`='ProductName'",
        "UPDATE `Property` SET `Value`='OLDPRODUCTS;NEWERPRODUCT;PRIORLOGIN;XH_LOGIN' WHERE `Property`='SecureCustomProperties'",
        "UPDATE `Shortcut` SET `Name`='XHCLIP|心狐互联' WHERE `Shortcut`='StartShortcut'",
        "UPDATE `Directory` SET `DefaultDir`='XHCLIP|XinhuClipboard' WHERE `Directory`='INSTALLFOLDER'",
        "UPDATE `File` SET `FileName`='XHCLIP.EXE|XinhuClipboard.exe' WHERE `File`='Client'",
        "UPDATE `File` SET `FileName`='GOLIC.TXT|Go-LICENSE.txt' WHERE `File`='License'",
        "UPDATE `LaunchCondition` SET `Description`='已安装相同或更新版本。更换架构前请先卸载原版本。' WHERE `Condition`='Installed OR NOT NEWERPRODUCT'",
    ]
    def insert(name, row):
        cols, vals = [], []
        for key, value in row.items():
            cols.append('`' + key + '`')
            vals.append(str(value) if isinstance(value, int) else "'" + value.replace("'", "''") + "'")
        statements.append("INSERT INTO `" + name + "` (" + ','.join(cols) + ") VALUES (" + ','.join(vals) + ")")

    # Delete just our private installer subkey. The settings and DPAPI
    # credentials are separate files outside the application directory.
    insert('Registry', dict(Registry='RemoveMetadata', Root=1, Key=META, Name='-', Component_='ClientFiles'))
    for action, typ, source, target in [
        ('DefaultLogin', 51, 'XH_LOGIN', '1'),
        ('Location', 51, 'ARPINSTALLLOCATION', '[INSTALLFOLDER]'),
        ('Expected', 51, 'ExpectedLogin', COMMAND),
        ('SelectLogin', 51, 'LoginKey', RUN),
        ('OpenClient', 210, 'Client', '--open'),
        # Deferred, synchronous per-user cleanup, no elevation. A missing task must
        # never block uninstall. Keep the task across major upgrades.
        ('RemoveLoginTask', 1106, 'Client', '--remove-login-task'),
    ]:
        insert('CustomAction', dict(Action=action, Type=typ, Source=source, Target=target))
    for action, cond, seq in [
        ('DefaultLogin', NEW+' AND NOT XH_LOGIN', 1210),
        ('WelcomeDlg', NEW, 1220),
        ('KeepDlg', 'NOT Installed AND NOT REMOVE AND (OLDPRODUCTS OR PRIORLOGIN)', 1230),
        ('MaintenanceDlg', 'Installed AND NOT REMOVE AND NOT REINSTALL AND NOT PATCH', 1240),
        ('DoneDlg', 'NOT Installed AND NOT REMOVE', -1),
    ]:
        insert('InstallUISequence', dict(Action=action, Condition=cond, Sequence=seq))
    for action, cond, seq in [('Location', '1', 1010), ('Expected', '1', 1020), ('SelectLogin', OWN_OR_FRESH, 1030)]:
        insert('InstallExecuteSequence', dict(Action=action, Condition=cond, Sequence=seq))
    insert('InstallExecuteSequence', dict(Action='RemoveLoginTask',
        Condition='Installed AND REMOVE~="ALL" AND NOT UPGRADINGPRODUCTCODE', Sequence=3450))
    run('msibuild', msi, *dialogs(stage), *[x for stmt in statements for x in ['-q', stmt]], cwd=stage)


def check(condition, detail):
    if not condition:
        raise ValueError('MSI check failed: ' + detail)


def verify_upgrade(props, upgrades):
    check(props.get('UpgradeCode') == UPGRADE_CODE, 'upgrade family')
    check(len(upgrades) == 2 and all(r['UpgradeCode'] == UPGRADE_CODE for r in upgrades), 'upgrade table family')
    bounds = {(r['ActionProperty'], r['VersionMin'], r['VersionMax'], r['Attributes']) for r in upgrades}
    check(bounds == {('OLDPRODUCTS', '0.0.0', VERSION, '256'),
                     ('NEWERPRODUCT', VERSION, '', '258')}, 'upgrade version bounds')


def verify(msi, stage, arch):
    template, machine = ARCH[arch]
    def rows(name):
        return {next(iter(row.values())): row for row in table(msi, name)}
    props = {k: v['Value'] for k, v in rows('Property').items()}
    summary = {k: v['Value'] for k, v in rows('_SummaryInformation').items()}
    check(summary['7'] == template + ';2052' and summary['14'] == '500' and summary['15'] == '10', 'target and scope')
    check(props['ProductName'] == '心狐互联' and props['ProductVersion'] == VERSION and 'ALLUSERS' not in props, 'metadata')
    check(props['ProductCode'] == '{' + guid(arch + '-' + VERSION) + '}', 'identity')
    verify_upgrade(props, table(msi, 'Upgrade'))
    check('936\t_ForceCodepage' in run('msiinfo', 'export', msi, '_ForceCodepage').decode(), 'code page')
    check(all(row['Attributes'] == '260' and row['KeyPath'] != 'Login' for row in rows('Component').values()), '64-bit HKCU components')
    check(rows('Directory')['ProgramsDir']['Directory_Parent'] == 'LocalAppDataFolder', 'per-user install')
    shortcut = rows('Shortcut')['StartShortcut']
    check(shortcut['Name'].endswith('|心狐互联') and shortcut['Target'] == '[#Client]' and shortcut['Directory_'] == 'ProgramMenuFolder', 'start menu')
    check(run('msiinfo', 'extract', msi, 'Icon.Xinhu.ico') == (stage/'Xinhu.ico').read_bytes(), 'application icon')
    registry = rows('Registry')
    check(all(entry['Root'] == '1' for entry in registry.values()), 'HKCU only')
    check(registry['Login']['Value'] == '"[#Client]" --background' and registry['Login']['Key'] == '[LoginKey]'
          and registry['Login']['Name'] == 'XinhuClipboard', 'quoted startup command')
    check(props['LoginKey'] == META and registry['RemoveMetadata']['Key'] == META and registry['RemoveMetadata']['Name'] == '-', 'cleanup scope')
    check(rows('RegLocator')['FindLogin']['Key'] == RUN and rows('AppSearch')['PRIORLOGIN']['Signature_'] == 'FindLogin', 'ownership search')
    actions = rows('CustomAction')
    check(actions['SelectLogin']['Target'] == RUN and actions['Expected']['Target'] == COMMAND, 'login action')
    seq = rows('InstallExecuteSequence')
    check(actions['RemoveLoginTask']['Type'] == '1106' and actions['RemoveLoginTask']['Source'] == 'Client'
          and actions['RemoveLoginTask']['Target'] == '--remove-login-task'
          and 'NOT UPGRADINGPRODUCTCODE' in seq['RemoveLoginTask']['Condition']
          and int(seq['RemoveLoginTask']['Sequence']) < int(seq['RemoveFiles']['Sequence']), 'logon task cleanup')
    check(seq['SelectLogin']['Condition'] == OWN_OR_FRESH, 'honor opt-out and foreign entries')
    order = [int(seq[k]['Sequence']) for k in ['AppSearch','CostFinalize','Expected','SelectLogin','InstallInitialize',
                                              'RemoveExistingProducts','RemoveRegistryValues','InstallFiles','WriteRegistryValues','InstallFinalize']]
    check(sorted(order) == order, 'execute sequence')
    ui = rows('InstallUISequence')
    check(int(ui['DefaultLogin']['Sequence']) < int(ui['WelcomeDlg']['Sequence']) < int(ui['ExecuteAction']['Sequence']), 'startup selection')
    check(ui['DoneDlg']['Sequence'] == '-1' and rows('CheckBox')['XH_LOGIN']['Value'] == '1', 'completion dialog')
    controls = {(r['Dialog_'],r['Control']): r for r in table(msi, 'Control')}
    check('自动启动' in controls['WelcomeDlg','Login']['Text'], 'localized checkbox')
    for name, row in rows('Dialog').items():
        for key in ['Control_First','Control_Default','Control_Cancel']:
            check((name, row[key]) in controls, 'dialog controls')
    for event in table(msi, 'ControlEvent'):
        check((event['Dialog_'], event['Control_']) in controls, 'control event')
    extracted = stage/'extracted'
    extracted.mkdir()
    run('msiextract', '-C', extracted, msi)
    files = {f.relative_to(extracted).as_posix() for f in extracted.rglob('*') if f.is_file()}
    check(files == {'Programs/XinhuClipboard/' + x for x in ['XinhuClipboard.exe', 'Go-LICENSE.txt']}, 'exact payload')
    for name in files:
        check((extracted/name).read_bytes() == (stage/Path(name).name).read_bytes(), 'payload mismatch')
    binary = (stage/'XinhuClipboard.exe').read_bytes()
    offset, = struct.unpack_from('<I', binary, 60)
    check(binary[offset:offset+4] == b'PE\0\0' and struct.unpack_from('<H', binary, offset+4)[0] == machine and
          struct.unpack_from('<H', binary, offset+24+68)[0] == 2, 'native GUI architecture')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('source', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    for arch, (template, _) in ARCH.items():
        with tempfile.TemporaryDirectory(prefix='xinhu-msi-') as folder:
            stage = Path(folder)
            for name in ['Xinhu.ico', 'Go-LICENSE.txt']:
                shutil.copyfile(args.source/name, stage/name)
            shutil.copyfile(args.source/f'XinhuClipboard-{arch}.exe', stage/'XinhuClipboard.exe')
            shutil.copyfile(ROOT/'Clipboard.wxs', stage/'Clipboard.wxs')
            run('wixl', '-a', 'x64', '-D', 'Version='+VERSION,
                '-D', 'ProductCode='+guid(arch+'-'+VERSION), '-D', 'FilesGuid='+guid(arch+'-files'),
                '-D', 'MenuGuid='+guid(arch+'-menu'), '-o', 'client.msi', 'Clipboard.wxs', cwd=stage)
            edit(stage, template)
            verify(stage/'client.msi', stage, arch)
            dest = args.output/f'XinhuClipboard-{VERSION}-{arch}.msi'
            shutil.copyfile(stage/'client.msi', dest)
            print('Verified', dest)


if __name__ == '__main__':
    main()
