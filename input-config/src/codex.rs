//! Codex's system proxy setting. Never serialize provider names, auth or raw TOML.
use super::*;
use serde_json::json;

const KEY: &str = "respect_system_proxy";

fn enabled(doc: &Document<&str>) -> Result<bool> {
    let Some(section) = doc.as_table().get("features") else {
        return Ok(false);
    };
    section
        .as_table_like()
        .ok_or(Invalid)?
        .get(KEY)
        .map_or(Ok(false), |item| item.as_bool().ok_or(Invalid))
}

// Back up the exact bytes we inspected. Never follow or overwrite an existing file.
fn backup(dir: &File, src: &Source) -> Result<String> {
    let name = format!(
        "config.toml.before-xinhu-{}-{:08x}.bak",
        src.file.metadata()?.mtime(),
        unsafe { libc::arc4random() }
    );
    let cname = CString::new(name.as_str()).map_err(|_| IO)?;
    let fd = unsafe {
        libc::openat(
            dir.as_raw_fd(),
            cname.as_ptr(),
            libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_CLOEXEC | libc::O_NOFOLLOW,
            0o600 as libc::c_int,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error().into());
    }
    let mut file = unsafe { File::from_raw_fd(fd) };
    let result = (|| -> Result<()> {
        file.set_permissions(Permissions::from_mode(0o600))?;
        file.write_all(src.raw.as_bytes())?;
        file.sync_all()?;
        Ok(())
    })();
    if result.is_err() {
        unsafe {
            libc::unlinkat(dir.as_raw_fd(), cname.as_ptr(), 0);
        }
    }
    result?;
    Ok(name)
}

pub(super) fn exchange(path: &str, revision: &str) -> Result<Vec<u8>> {
    let writing = !revision.is_empty();
    let (dir, mut src) = open_config(path, writing)?;
    if writing && src.revision != revision {
        return Err(Conflict);
    }
    let doc = Document::parse(src.raw.as_str()).map_err(|_| Invalid)?;
    let mut active = enabled(&doc)?;
    let mut saved = None;
    if writing && !active {
        let changed = edit::set_literal(&src.raw, &doc, "features", KEY, "true")?;
        if changed.len() as u64 > LIMIT
            || !enabled(&Document::parse(changed.as_str()).map_err(|_| Unsupported)?)?
        {
            return Err(Unsupported);
        }
        if src.file.metadata()?.mode() & 0o200 == 0 {
            return Err(UnsafePath);
        }
        saved = Some(backup(&dir, &src)?);
        src = replace(&dir, &src, &changed)?;
        active = true;
    }
    serde_json::to_vec(&json!({"enabled": active, "revision": src.revision, "backup": saved}))
        .map_err(|_| IO)
}

/// # Safety
/// Inputs must be valid NUL-terminated strings and output writable for capacity bytes.
#[no_mangle]
pub unsafe extern "C" fn HXCodexProxy(
    directory: *const libc::c_char,
    revision: *const libc::c_char,
    output: *mut u8,
    capacity: usize,
) -> i32 {
    if directory.is_null() || revision.is_null() || output.is_null() || capacity < 1024 {
        return IO as i32;
    }
    let result = std::panic::catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(directory) }
            .to_str()
            .map_err(|_| WrongValue)?;
        let rev = unsafe { CStr::from_ptr(revision) }
            .to_str()
            .map_err(|_| WrongValue)?;
        exchange(path, rev)
    });
    match result {
        Ok(Ok(bytes)) if bytes.len() <= capacity => {
            unsafe {
                ptr::copy_nonoverlapping(bytes.as_ptr(), output, bytes.len());
            }
            bytes.len() as i32
        }
        Ok(Err(e)) => e as i32,
        _ => IO as i32,
    }
}
