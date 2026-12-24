"""Own one local Splash service. Validate, drain, switch, synchronize or roll back."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import socket
import subprocess
import sys
import time
import urllib.request

HOME = Path.home()
ROOT = HOME / '.local/share/qwen4-splash'
STATE = HOME / '.local/state/qwen4-splash'
SELECTED = ROOT / 'config/active-profile'
MUSE = 'Muse-Glimmer-1.5-30B-Uncensored'
PROFILES = {
    'qat': 'local/Qwen4-35B-A3B-QAT-5.2bit-Uncensored-MLX',
    'oq4e': 'exa-quants/Qwen4-35B-A3B-Uncensored-oQ4e-mtp',
    'muse': 'AtomicChat/' + MUSE + '-GGUF',
}
DRAFTS = {
    'int4': ('Muse-Glimmer-1.5-30B-INT4-assistant', 1750416504),
    'bf16': ('Muse-Glimmer-1.5-30B-assistant', 5544328424),
}
CONTEXTS = ('128K', '256K', '384K', '512K')
EFFORTS = ('off', 'low', 'medium', 'high', 'xhigh')
DOMAIN = 'gui/' + str(os.getuid())
LABEL = 'local.kirius.qwen4-splash'
HTTP = urllib.request.build_opener(urllib.request.ProxyHandler({}))


class Error(Exception):
    pass


def read_choice(path, default, choices):
    try:
        value = path.read_text().strip()
    except FileNotFoundError:
        return default
    if value not in choices:
        raise Error('无效的本机模型配置 ' + path.name)
    return value


def atomic(path, data):
    tmp = path.with_suffix('.%s.tmp' % os.getpid())
    with tmp.open('xb') as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    tmp.replace(path)


def require_file(path, size=None):
    if not path.is_file() or (path.stat().st_size != size if size else path.stat().st_size < 2):
        raise Error('文件缺失或大小异常 ' + str(path))


def occupied(port):
    with socket.socket() as sock:
        sock.settimeout(.5)
        return sock.connect_ex(('127.0.0.1', port)) == 0


def launch(*args):
    return subprocess.run(['/bin/launchctl', *args], text=True, capture_output=True)


class Plan:
    def __init__(self, profile, context, effort, draft=None):
        self.profile = profile
        self.model = PROFILES[profile]
        self.muse = profile == 'muse'
        self.alias = 'muse-glimmer-1.5-30b' if self.muse else 'qwen4-35b-a3b'
        self.context = context
        self.effort = effort or ('low' if self.muse else 'off')
        if context not in CONTEXTS or self.effort not in EFFORTS or (
                self.effort == ('off' if self.muse else 'medium')):
            raise Error('模型不支持该上下文或思考档位')
        version = '1.9.1' if self.muse else '1.8.1'
        self.engine = HOME / '.local/opt' / ('splash-' + version + '-arm64-macos26')
        self.directory = ROOT / 'models' / self.model.split('/')[1]
        if self.muse:
            variant = draft or read_choice(ROOT / 'config/muse-draft', 'int4', DRAFTS)
            name, self.draft_bytes = DRAFTS[variant]
            self.target = self.directory / (MUSE + '-Q4_K_M.gguf')
            self.vision = self.directory / ('mmproj-' + MUSE + '-F16.gguf')
        else:
            name = 'Qwen4-35B-A3B-DFlash2'
            self.target = self.directory
        self.draft = ROOT / 'models' / name

    @property
    def python(self):
        return self.engine / 'python/bin/python3'

    def verify(self):
        require_file(self.python)
        require_file(self.engine / 'install/launcher.py')
        require_file(self.engine / 'engine/splash')
        require_file(self.draft / 'config.json')
        if self.muse:
            require_file(self.target, 16935316192)
            require_file(self.vision, 3849174048)
            for f in (self.target, self.vision):
                with f.open('rb') as source:
                    if source.read(4) != b'GGUF':
                        raise Error('GGUF 文件头错误 ' + f.name)
            require_file(self.draft / 'model.safetensors', self.draft_bytes)
            if 'INT4' in self.draft.name:
                require_file(self.draft / 'packed_quant_config.json')
            return
        qat = self.profile == 'qat'
        require_file(self.draft / 'model.safetensors')
        require_file(self.directory / 'config.json')
        require_file(self.directory / ('tokenizer.json' if qat else 'tokenizer-compat/tokenizer.json'))
        index = self.directory / 'model.safetensors.index.json'
        files = set(json.loads(index.read_bytes())['weight_map'].values())
        sizes = {}
        if qat:
            config = ROOT / 'config' / (self.directory.name + '.json')
            sizes = json.loads(config.read_bytes())['shard_bytes']
        if len(files) != (10 if qat else 7) or (qat and set(sizes) != files):
            raise Error('权重分片清单不符 ' + self.directory.name)
        for name in files:
            if Path(name).name != name or not name.endswith('.safetensors'):
                raise Error('权重分片名称异常')
            require_file(self.directory / name, sizes.get(name))

    def command(self, port):
        cmd = ['serve', '--model', self.model, '--model-dir', str(self.target),
               '--draft-model', str(self.draft), '--offline', '--host', '127.0.0.1',
               '--port', str(port), '--served-model-name', self.alias,
               '--served-model-name', 'local-default', '--announce-served-name',
               '--max-context', self.context, '--max-concurrent-requests', '1',
               '--kv-format', 'int8', '--default-reasoning-effort', self.effort,
               '--max-cache-disk', '8G', '--idle-release', '10m', '--allow-idle-sleep',
               '--shutdown-timeout', '15s']
        if self.muse:
            cmd += ['--mmproj', str(self.vision)]
        elif self.profile == 'qat':
            cmd += ['--max-memory', '23G']
        return cmd

    def preflight(self, port):
        self.verify()
        probe = ('import sys;sys.path.insert(0,sys.argv[1]);'
                 'from install.launcher import parse_args;parse_args(sys.argv[2:])')
        check = subprocess.run([str(self.python), '-IsB', '-c', probe, str(self.engine),
                                *self.command(port)], capture_output=True, text=True, timeout=20)
        if check.returncode:
            raise Error('Splash 参数预检失败 ' + check.stderr.strip()[-260:])

    def clients(self, check):
        tool = HOME / 'scripts/qwen4-client-context.py'
        if not tool.exists():
            return
        cmd = ['/usr/bin/python3', '-IB', str(tool), self.context, '--profile', self.profile]
        # The synchronizer validates file identities and rolls back its own transaction.
        result = subprocess.run(cmd + (['--check'] if check else []), capture_output=True,
                                text=True, timeout=25 if check else None)
        if result.returncode:
            raise Error('客户端配置' + ('预检' if check else '同步') + '失败，请检查本机提供者。')


class Service:
    def __init__(self, staging):
        self.staging = staging
        self.port = 8001 if staging else 8000
        self.url = 'http://127.0.0.1:' + str(self.port)
        self.label = LABEL + ('-stage' if staging else '')
        self.job = DOMAIN + '/' + self.label
        self.state = STATE / 'staging' if staging else STATE
        self.log = self.state / 'server.log'
        self.plist = self.state / (self.label + '.plist')

    def fetch(self, path):
        try:
            with HTTP.open(self.url + path, timeout=2) as response:
                obj = json.load(response)
                return obj if isinstance(obj, dict) else {}
        except (OSError, ValueError, TimeoutError):
            return {}

    def registered(self):
        return launch('print', self.job).returncode == 0

    def current(self):
        """Check both the managed PID and the real checkpoint, never just an alias."""
        status = self.fetch('/status')
        instance = status.get('instance', {})
        identity = next((k for k, v in PROFILES.items() if v == instance.get('model')), None)
        if not identity or instance.get('port') != self.port:
            return None, status
        info = launch('print', self.job)
        match = re.search(r'^\s*pid = (\d+)\s*$', info.stdout, re.M)
        if not match or int(match[1]) != instance.get('pid'):
            return None, status
        return identity, status

    def ready(self, plan):
        if self.fetch('/ready').get('status') != 'ready':
            return False
        models = self.fetch('/v1/models').get('data', [])
        if not any(m.get('id') == 'local-default' and m.get('owned_by') == 'splash' for m in models):
            return False
        if not any(m.get('id') == plan.alias and m.get('owned_by') == 'splash'
                   and m.get('max_model_len', m.get('context_length')) == int(plan.context[:-1]) * 1024
                   for m in models):
            return False
        return self.current()[0] == plan.profile

    def previous(self):
        if not self.registered():
            if occupied(self.port):
                raise Error(f'{self.port} 由其他进程占用，未更改该进程。')
            return None
        if not occupied(self.port):
            if re.search(r'^\s*pid = \d+\s*$', launch('print', self.job).stdout, re.M):
                raise Error('现有服务正在启动或退出，请稍后重试。')
            self.unload()
            return None
        profile, _ = self.current()
        if not profile:
            raise Error('未能确认当前服务身份，已保留原进程。')
        job = plistlib.loads(self.plist.read_bytes())
        argv = job['ProgramArguments']

        def flag(name):
            return argv[argv.index(name) + 1]

        if job['Label'] != self.label or flag('--model') != PROFILES[profile]:
            raise Error('运行记录与模型不一致，已保留原进程。')
        variant = next((key for key, (folder, _) in DRAFTS.items()
                        if folder == Path(flag('--draft-model')).name), None)
        return Plan(profile, flag('--max-context'), flag('--default-reasoning-effort'), variant)

    def wait_idle(self, profile):
        until = time.monotonic() + 90
        idle = False
        while time.monotonic() < until:
            actual, status = self.current()
            queue = status.get('admission', {})
            # HTTP admission also covers uploads, prompt preparation and streaming replies.
            http = status.get('http', {})
            if (actual == profile and status.get('ready')
                    and http.get('requests', {}).get('active') == 0
                    and http.get('token_counts', {}).get('active') == 0
                    and not queue.get('suspended') and not queue.get('waiting')
                    and not status.get('transport', {}).get('status_stale')
                    and not status.get('weights', {}).get('restoring')
                    and status.get('active_requests') == []
                    and not queue.get('waiting_memory') and not queue.get('waiting_concurrency')):
                if idle:
                    return
                idle = True
            else:
                idle = False
            time.sleep(.25 if idle else .5)
        raise Error('原服务仍有请求或状态未知，本次切换已取消。')

    def unload(self):
        if not self.registered():
            if occupied(self.port):
                raise Error(f'{self.port} 端口由其他进程占用，未停止它。')
            return
        result = launch('bootout', self.job)
        if result.returncode and self.registered():
            raise Error('停止本机模型失败。')
        for _ in range(180):
            if not self.registered() and not occupied(self.port):
                return
            time.sleep(.25)
        raise Error('服务仍在退出或端口被占用，请检查服务日志。')

    def boot(self, plan):
        if occupied(self.port) or self.registered():
            raise Error('启动端口或服务名已被占用。')
        self.state.mkdir(exist_ok=True, parents=True)
        if self.log.exists() and self.log.stat().st_size > 8 * 2**20:
            self.log.replace(self.log.with_suffix('.log.prev'))
        with self.log.open('a') as f:
            print(time.strftime('%Y-%m-%d %H:%M:%S'), plan.model, plan.draft.name,
                  plan.context, plan.effort, file=f)
        data = ROOT / ('muse-runtime' if plan.muse else 'runtime')
        env = {'HOME': str(HOME), 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin',
               'LANG': 'en_US.UTF-8', 'HF_HUB_OFFLINE': '1', 'SPLASH_DATA_DIR': str(data)}
        argv = [str(plan.python), '-Is', '-B', '-u', str(plan.engine / 'install/launcher.py'),
                *plan.command(self.port)]
        job = {'Label': self.label, 'RunAtLoad': True, 'KeepAlive': False,
               'ProcessType': 'Interactive', 'ExitTimeOut': 35, 'ProgramArguments': argv,
               'WorkingDirectory': str(ROOT), 'StandardOutPath': str(self.log),
               'StandardErrorPath': str(self.log), 'EnvironmentVariables': env}
        atomic(self.plist, plistlib.dumps(job))
        result = launch('bootstrap', DOMAIN, str(self.plist))
        if result.returncode:
            raise Error('启动失败 ' + result.stderr.strip()[:160])
        try:
            start = time.monotonic()
            while time.monotonic() - start < 540:
                if self.ready(plan):
                    return
                if time.monotonic() - start > 4:
                    info = launch('print', self.job)
                    if info.returncode or ('last exit code =' in info.stdout and 'pid =' not in info.stdout):
                        break
                    if self.fetch('/ready').get('status') == 'ready':
                        if time.monotonic() - start > 20 and not self.ready(plan):
                            break
                time.sleep(.7)
            raise Error('服务未能按目标配置就绪，请查看 ' + str(self.log))
        except BaseException:
            self.unload()
            raise

    def switch(self, plan):
        if Service(not self.staging).registered():
            raise Error('请先停止另一个验证或正式服务，避免同时加载两套权重。')
        plan.preflight(self.port)
        if not self.staging:
            plan.clients(check=True)
        old = self.previous()
        same = old and old.command(self.port) == plan.command(self.port) and self.ready(plan)
        if old and not same:
            old.verify()
            self.wait_idle(old.profile)
        started = False
        changed = False
        try:
            if not same:
                if old:
                    self.unload()
                self.boot(plan)
                started = True
            if not self.staging:
                previous = SELECTED.read_bytes() if SELECTED.exists() else b'qat\n'
                atomic(SELECTED, (plan.profile + '\n').encode())
                changed = True
                plan.clients(check=False)
        except BaseException as failure:
            errors = []

            def restore(action, *args):
                try:
                    action(*args)
                except Exception as exc:
                    errors.append(str(exc))

            if changed:
                restore(atomic, SELECTED, previous)
            if started:
                restore(self.unload)
            if old and not same:
                restore(self.boot, old)
            if errors:
                raise Error(f'{failure} 回退未完成，' + '，'.join(errors)) from failure
            suffix = '已保留或恢复原服务。' if old else '已保留原配置。'
            raise Error(f'{failure} {suffix}') from failure
        print(f'已就绪 · {self.url}/v1 · {plan.alias} · {plan.context} · {plan.effort}')


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument('action', choices=('start', 'stop', 'status', 'check', 'select-qat',
                                           'select-oq4e', 'select-muse'))
    parser.add_argument('context', nargs='?', choices=CONTEXTS, default='128K')
    parser.add_argument('effort', nargs='?', choices=EFFORTS)
    parser.add_argument('target', nargs='?', choices=tuple(PROFILES))
    parser.add_argument('--staging', action='store_true')
    parser.add_argument('--profile', choices=tuple(PROFILES))
    parser.add_argument('--draft', choices=tuple(DRAFTS), help='Muse 验证服务的草稿精度')
    args = parser.parse_args()
    if args.draft and not (args.staging or args.action == 'check'):
        parser.error('草稿测试需在验证端口运行')
    if args.target and args.profile:
        parser.error('请只指定一个模型')
    server = Service(args.staging)
    if args.action == 'status':
        print('running' if server.current()[0] else 'stopped')
        return
    STATE.mkdir(exist_ok=True, parents=True)
    with (STATE / 'operation.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Error('正在启停模型，请稍后重试。')
        if args.action == 'stop':
            server.unload()
            print('本机服务已停止。')
            return
        if args.action.startswith('select-'):
            if args.staging or server.registered() or occupied(server.port):
                raise Error('切换下次启动的模型前请先停止正式服务。')
            choice = args.action[7:]
            Plan(choice, args.context, args.effort).preflight(server.port)
            atomic(SELECTED, (choice + '\n').encode())
            print('下次启动将使用 ' + PROFILES[choice])
            return
        choice = args.target or args.profile or read_choice(SELECTED, 'qat', PROFILES)
        plan = Plan(choice, args.context, args.effort, args.draft)
        if args.action == 'check':
            plan.preflight(server.port)
            print(plan.model, plan.alias, server.port, plan.context, plan.effort, plan.draft.name)
        else:
            server.switch(plan)


if __name__ == '__main__':
    try:
        main()
    except (Error, OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        sys.exit(str(exc))
