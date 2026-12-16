//! Local TOML files and fixed, non-secret APIs. No process launch, watcher, or
//! reporting of parser diagnostics (which could contain private config text).
mod codex;
mod edit;

use std::ffi::{CStr, CString};
use std::fs::{File, Metadata, OpenOptions, Permissions};
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::ptr;
use toml_edit::Document;

#[repr(i32)]
#[derive(Debug, PartialEq)]
enum Error {
    Missing = -1,
    UnsafePath = -2,
    Invalid = -3,
    WrongValue = -4,
    Conflict = -5,
    Unsupported = -6,
    IO = -7,
}
use Error::*;
type Result<T> = std::result::Result<T, Error>;
impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        match e.raw_os_error() {
            Some(libc::ENOENT) => Missing,
            Some(libc::ELOOP | libc::EACCES | libc::EPERM | libc::ENOTDIR) => UnsafePath,
            _ => IO,
        }
    }
}
const FILE_NAME: &CStr = c"config.toml";
const LIMIT: u64 = 4 * 1024 * 1024;

fn version(m: &Metadata) -> String {
    format!(
        "{}-{}-{}-{}-{}-{}-{}",
        m.dev(),
        m.ino(),
        m.mtime(),
        m.mtime_nsec(),
        m.ctime(),
        m.ctime_nsec(),
        m.len()
    )
}

fn check_owner(m: &Metadata) -> Result<()> {
    if m.uid() != unsafe { libc::geteuid() } || m.mode() & 0o022 != 0 {
        return Err(UnsafePath);
    }
    Ok(())
}

struct Source {
    file: File,
    revision: String,
    raw: String,
}

fn read_file(dir: &File) -> Result<Source> {
    let fd = unsafe {
        libc::openat(
            dir.as_raw_fd(),
            FILE_NAME.as_ptr(),
            libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error().into());
    }
    let file = unsafe { File::from_raw_fd(fd) };
    let m = file.metadata()?;
    check_owner(&m)?;
    if !m.is_file() || m.nlink() != 1 || m.mode() & 0o7000 != 0 {
        return Err(UnsafePath);
    }
    if m.len() > LIMIT {
        return Err(Invalid);
    }
    let revision = version(&m);
    let mut raw = String::new();
    (&file)
        .take(LIMIT + 1)
        .read_to_string(&mut raw)
        .map_err(|_| Invalid)?;
    if raw.len() as u64 != m.len() || version(&file.metadata()?) != revision {
        return Err(Conflict);
    }
    Ok(Source {
        file,
        revision,
        raw,
    })
}

fn replace(dir: &File, src: &Source, patch: &str) -> Result<Source> {
    let base = dir.as_raw_fd();
    let original = src.file.metadata()?;
    if original.mode() & 0o200 == 0 {
        return Err(UnsafePath);
    }
    if patch.len() as u64 > LIMIT {
        return Err(Invalid);
    }
    let mut nonce = [0u8; 16];
    if unsafe { libc::getentropy(nonce.as_mut_ptr().cast(), nonce.len()) } != 0 {
        return Err(IO);
    }
    let name =
        CString::new(format!(".xinhu-{:032x}.tmp", u128::from_ne_bytes(nonce))).map_err(|_| IO)?;
    let fd = unsafe {
        libc::openat(
            base,
            name.as_ptr(),
            libc::O_RDWR | libc::O_CREAT | libc::O_EXCL | libc::O_CLOEXEC | libc::O_NOFOLLOW,
            0o600 as libc::c_int,
        )
    };
    if fd < 0 {
        return Err(IO);
    }
    let mut temp = unsafe { File::from_raw_fd(fd) };
    let result = (|| {
        temp.write_all(patch.as_bytes())?;
        if temp.metadata()?.gid() != original.gid()
            && unsafe { libc::fchown(fd, original.uid(), original.gid()) } != 0
        {
            return Err(UnsafePath);
        }
        temp.set_permissions(Permissions::from_mode(original.mode() & 0o777))?;
        if unsafe {
            libc::fcopyfile(
                src.file.as_raw_fd(),
                fd,
                ptr::null_mut(),
                libc::COPYFILE_ACL | libc::COPYFILE_XATTR,
            )
        } != 0
        {
            return Err(IO);
        }
        temp.sync_all()?;
        let m = temp.metadata()?;
        if m.mode() != original.mode()
            || m.uid() != original.uid()
            || m.gid() != original.gid()
            || m.len() != patch.len() as u64
            || m.nlink() != 1
        {
            return Err(UnsafePath);
        }
        // Check again after syncing, including editors that ignore advisory locks.
        let latest = read_file(dir)?;
        if latest.revision != src.revision || latest.raw != src.raw {
            return Err(Conflict);
        }
        if unsafe { libc::renameat(base, name.as_ptr(), base, FILE_NAME.as_ptr()) } != 0 {
            return Err(IO);
        }
        Ok(())
    })();
    if result.is_err() {
        unsafe {
            libc::unlinkat(base, name.as_ptr(), 0);
        }
    }
    result?;
    let committed = read_file(dir)?;
    if committed.file.metadata()?.ino() != temp.metadata()?.ino() || committed.raw != patch {
        return Err(Conflict);
    }
    Ok(committed)
}

fn open_config(path: &str, writing: bool) -> Result<(File, Source)> {
    let dir = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW_ANY | libc::O_DIRECTORY)
        .open(path)?;
    check_owner(&dir.metadata()?)?;
    if writing && unsafe { libc::flock(dir.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err(Conflict);
    }
    let src = read_file(&dir)?;
    Ok((dir, src))
}

fn exchange(path: &str, field: &str, value: &str, expected: &str) -> Result<Vec<u8>> {
    let (dir, mut src) = open_config(path, !field.is_empty())?;
    if !field.is_empty() {
        if src.revision != expected {
            return Err(Conflict);
        }
        let changed = edit::patch(&src.raw, field, value)?;
        if changed != src.raw {
            src = replace(&dir, &src, &changed)?;
        }
    }
    let doc = Document::parse(src.raw.as_str()).map_err(|_| Invalid)?;
    let mut fields = edit::snapshot(&doc)?;
    fields["revision"] = src.revision.into();
    serde_json::to_vec(&fields).map_err(|_| IO)
}

/// # Safety
/// Inputs must remain valid, NUL-terminated strings and output must be writable
/// for capacity bytes until this function returns. No pointers are retained.
#[no_mangle]
pub unsafe extern "C" fn HXInputConfig(
    directory: *const libc::c_char,
    field: *const libc::c_char,
    value: *const libc::c_char,
    revision: *const libc::c_char,
    output: *mut u8,
    capacity: usize,
) -> i32 {
    if output.is_null()
        || capacity < 1024
        || [directory, field, value, revision]
            .iter()
            .any(|p| p.is_null())
    {
        return IO as i32;
    }
    let result = std::panic::catch_unwind(|| {
        let s = |p| {
            unsafe { CStr::from_ptr(p) }
                .to_str()
                .map_err(|_| WrongValue)
        };
        exchange(s(directory)?, s(field)?, s(value)?, s(revision)?)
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

#[cfg(test)]
mod tests;
