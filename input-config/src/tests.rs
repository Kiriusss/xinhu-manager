// No real user configuration is consulted in these tests.
use super::*;
use std::fs::{self, DirBuilder};
use std::os::unix::fs::{symlink, DirBuilderExt};
use std::path::PathBuf;

#[test]
fn only_edit_target_bytes() {
    let fixture = "# header\r\n[general] # comment\r\npage_size = 7 # keep\r\n[other]\r\npage_size = 7\r\ntext = '''\r\n[general]\r\n'''\r\n";
    let edited = edit::patch(fixture, "pageSize", "1").unwrap();
    assert_eq!(edited, fixture.replacen("7", "1", 1));
    let inserted = edit::patch(fixture, "menubarIndicator", "false").unwrap();
    assert_eq!(
        inserted,
        fixture.replacen(
            "# comment\r\n",
            "# comment\r\nmenubar_indicator = false\r\n",
            1
        )
    );
    assert_eq!(
        edit::patch("[general]", "appearance", "light").unwrap(),
        "[general]\nappearance = \"light\"\n"
    );
    assert_eq!(
        edit::patch("fuzzy = { z_zh=true } # end", "fuzzy.s_sh", "true").unwrap(),
        "fuzzy = { s_sh = true, z_zh=true } # end"
    );
    assert_eq!(
        edit::patch("fuzzy.z_zh=true", "fuzzy.s_sh", "true").unwrap(),
        "fuzzy.s_sh = true\nfuzzy.z_zh=true"
    );
}

#[test]
fn legacy_and_array_shortcuts() {
    let legacy = "[general]\ntraditional=true\ntheme='dark'\nshuangpin=' Xiaohe '\n[shortcut]\nswitch_mode='ctrl' # old\n";
    let copy = edit::patch(legacy, "shiftSwitch", "true").unwrap();
    let view = edit::snapshot(&Document::parse(copy.as_str()).unwrap()).unwrap();
    assert_eq!(view["shiftSwitch"], true);
    assert_eq!(view["appearance"], "dark");
    assert_eq!(view["traditionalVariant"], "taiwan");
    assert_eq!(view["scheme"], "xiaohe");
    assert!(copy.contains("['ctrl', \"shift\"] # old"));
    let many =
        "[shortcut]\nswitch_mode = [\n # keep,\n 'shift', 'ctrl',\n 'shift' # keep me,\n] # end\n";
    let copy = edit::patch(many, "shiftSwitch", "false").unwrap();
    assert_eq!(
        copy,
        many.replacen("'shift',", "", 1).replace("'shift'", "")
    );
}

#[test]
fn rejects_invalid_values_and_never_exports_custom_settings() {
    let sample =
        "[predict]\nenabled=true\nother='fixture-only'\n[fuzzy]\ncustom=['fixture-only']\n";
    let copy = edit::patch(sample, "fuzzy.eng_ong", "true").unwrap();
    let view = edit::snapshot(&Document::parse(copy.as_str()).unwrap()).unwrap();
    assert!(copy.contains("custom=['fixture-only']"));
    assert!(!view.to_string().contains("fixture-only"));
    assert_eq!(view["fuzzy"].as_object().unwrap().len(), 10);
    assert_eq!(view["fuzzy"]["eng_ong"], true);
    assert_eq!(view["cloudConfigured"], true);
    for (field, value) in [
        ("cloudConfigured", "false"),
        ("fuzzy.custom", "true"),
        ("fuzzy.z_zh\nk", "true"),
        ("scheme", "x\r\nb = 3"),
        ("pageSize", "0"),
        ("pageSize", "11"),
    ] {
        assert_eq!(edit::patch(sample, field, value), Err(WrongValue));
    }
    assert_eq!(
        edit::patch("[general]\n[general]\n", "englishMode", "true"),
        Err(Invalid)
    );
}

#[test]
fn local_transaction_checks() {
    struct Scratch(PathBuf);
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let path = PathBuf::from(format!(
        "/private/tmp/xinhuinput-tests-{}-{}",
        std::process::id(),
        unsafe { libc::arc4random() }
    ));
    DirBuilder::new().mode(0o700).create(&path).unwrap();
    let scratch = Scratch(path);
    let dir = scratch.0.to_str().unwrap();
    let file = scratch.0.join("config.toml");
    let other = scratch.0.join("other");
    let load = || exchange(dir, "", "", "");
    let save = |rev: &str| exchange(dir, "menubarIndicator", "false", rev);
    assert_eq!(load(), Err(Missing));
    fs::write(&file, "[general]\n").unwrap();
    fs::set_permissions(&file, Permissions::from_mode(0o600)).unwrap();
    let s: serde_json::Value = serde_json::from_slice(&load().unwrap()).unwrap();
    let rev = s["revision"].as_str().unwrap();
    let d = File::open(&scratch.0).unwrap();
    assert_eq!(
        unsafe { libc::flock(d.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) },
        0
    );
    assert_eq!(save(rev), Err(Conflict));
    drop(d);
    let edited = save(rev).unwrap();
    assert_eq!(save(rev), Err(Conflict));
    assert_eq!(load().unwrap(), edited);
    assert_eq!(fs::metadata(&file).unwrap().mode() & 0o777, 0o600);
    assert_eq!(fs::read_dir(dir).unwrap().count(), 1);
    fs::hard_link(&file, &other).unwrap();
    assert_eq!(load(), Err(UnsafePath));
    fs::remove_file(&file).unwrap();
    symlink(&other, &file).unwrap();
    assert_eq!(load(), Err(UnsafePath));
}
