// No real user configuration is consulted in these tests.
use super::*;
use std::fs::{self, DirBuilder};
use std::os::unix::fs::{symlink, DirBuilderExt};
use std::path::PathBuf;

struct Scratch(PathBuf);
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
fn scratch_dir() -> Scratch {
    let path = PathBuf::from(format!(
        "/private/tmp/xinhu-codex-tests-{}-{}",
        std::process::id(),
        unsafe { libc::arc4random() }
    ));
    DirBuilder::new().mode(0o700).create(&path).unwrap();
    Scratch(path)
}

#[test]
fn codex_proxy_refuses_locked_unsafe_or_read_only_files() {
    let scratch = scratch_dir();
    let dir = scratch.0.to_str().unwrap();
    let file = scratch.0.join("config.toml");
    let other = scratch.0.join("other");
    fs::write(&file, "[features]").unwrap();
    fs::set_permissions(&file, Permissions::from_mode(0o600)).unwrap();
    let read = || {
        let bytes = codex::exchange(dir, "").unwrap();
        let state: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        state["revision"].as_str().unwrap().to_owned()
    };
    let locked = File::open(&scratch.0).unwrap();
    assert_eq!(
        unsafe { libc::flock(locked.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) },
        0
    );
    assert_eq!(codex::exchange(dir, &read()), Err(Conflict));
    drop(locked);
    fs::set_permissions(&file, Permissions::from_mode(0o400)).unwrap();
    assert_eq!(codex::exchange(dir, &read()), Err(UnsafePath));
    assert_eq!(fs::read_dir(dir).unwrap().count(), 1);
    assert_eq!(fs::read_to_string(&file).unwrap(), "[features]");
    fs::set_permissions(&file, Permissions::from_mode(0o660)).unwrap();
    assert_eq!(codex::exchange(dir, ""), Err(UnsafePath));
    fs::set_permissions(&file, Permissions::from_mode(0o600)).unwrap();
    fs::hard_link(&file, &other).unwrap();
    assert_eq!(codex::exchange(dir, ""), Err(UnsafePath));
}

#[test]
fn codex_proxy_safe_edits_and_idempotent_backup() {
    let scratch = scratch_dir();
    let file = scratch.0.join("config.toml");
    let cdir = CString::new(scratch.0.to_str().unwrap()).unwrap();
    let proxy = |rev: &str| -> serde_json::Value {
        let revision = CString::new(rev).unwrap();
        let mut buf = [0u8; 1024];
        let n = unsafe {
            codex::HXCodexProxy(
                cdir.as_ptr(),
                revision.as_ptr(),
                buf.as_mut_ptr(),
                buf.len(),
            )
        };
        assert!(n > 0, "Codex status {n}");
        let state: serde_json::Value = serde_json::from_slice(&buf[..n as usize]).unwrap();
        assert_eq!(state.as_object().unwrap().len(), 3);
        assert!(!state.to_string().contains("fixture-only"));
        state
    };
    for (source, expected) in [
        ("[features] # x\r\nother = false\r\n", "[features] # x\r\nrespect_system_proxy = true\r\nother = false\r\n"),
        ("[features]\n'respect_system_proxy'= false # keep\n[profiles.work.features]\nrespect_system_proxy = false", "[features]\n'respect_system_proxy'= true # keep\n[profiles.work.features]\nrespect_system_proxy = false"),
        ("token='fixture-only'\ntext='''\n[features]\n'''", "token='fixture-only'\ntext='''\n[features]\n'''\n[features]\nrespect_system_proxy = true\n"),
        ("features.other=true", "features.respect_system_proxy = true\nfeatures.other=true"),
        ("features={ a=false }", "features={ respect_system_proxy = true, a=false }"),
        ("", "[features]\nrespect_system_proxy = true\n"),
    ] {
        fs::write(&file, source).unwrap();
        fs::set_permissions(&file, Permissions::from_mode(0o640)).unwrap();
        let state = proxy("");
        assert_eq!(state["enabled"], false);
        assert!(state["backup"].is_null());
        assert_eq!(fs::read_dir(&scratch.0).unwrap().count(), 1);
        let fixed = proxy(state["revision"].as_str().unwrap());
        assert_eq!(fixed["enabled"], true);
        assert_eq!(fs::read_to_string(&file).unwrap(), expected);
        assert_eq!(fs::metadata(&file).unwrap().mode() & 0o777, 0o640);
        let backup = scratch.0.join(fixed["backup"].as_str().unwrap());
        assert_eq!(backup.parent(), Some(scratch.0.as_path()));
        assert_eq!(fs::read_to_string(&backup).unwrap(), source);
        assert_eq!(fs::metadata(&backup).unwrap().mode() & 0o777, 0o600);
        let repeat = proxy(fixed["revision"].as_str().unwrap());
        assert_eq!(repeat["revision"], fixed["revision"]);
        assert!(repeat["backup"].is_null());
        assert_eq!(proxy(""), repeat);
        assert_eq!(fs::read_dir(&scratch.0).unwrap().count(), 2);
        fs::remove_file(backup).unwrap();
    }
}

#[test]
fn codex_proxy_never_overwrites_conflicts_or_invalid_files() {
    let scratch = scratch_dir();
    let dir = scratch.0.to_str().unwrap();
    let file = scratch.0.join("config.toml");
    assert_eq!(codex::exchange(dir, ""), Err(Missing));
    for invalid in [
        "features=1",
        "[features]\nrespect_system_proxy='true'",
        "[features]\n[features]",
    ] {
        fs::write(&file, invalid).unwrap();
        assert_eq!(codex::exchange(dir, ""), Err(Invalid));
    }
    fs::write(&file, "[features]").unwrap();
    let state: serde_json::Value =
        serde_json::from_slice(&codex::exchange(dir, "").unwrap()).unwrap();
    fs::write(&file, "[features]\nother=true").unwrap();
    assert_eq!(
        codex::exchange(dir, state["revision"].as_str().unwrap()),
        Err(Conflict)
    );
    assert_eq!(fs::read_to_string(&file).unwrap(), "[features]\nother=true");
    assert_eq!(fs::read_dir(dir).unwrap().count(), 1);
    fs::rename(&file, scratch.0.join("other")).unwrap();
    symlink("other", &file).unwrap();
    assert_eq!(codex::exchange(dir, ""), Err(UnsafePath));
}
