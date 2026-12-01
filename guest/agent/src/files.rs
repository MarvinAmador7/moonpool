//! Paths inside the rootfs, and `copy.in` / `copy.out`.
//!
//! The agent lives in the initramfs and the rootfs is mounted at `ROOT`, so
//! a guest path is always resolved with `openat2(RESOLVE_IN_ROOT)` against
//! the rootfs directory: symlinks, absolute ones included, and `..` resolve
//! as they would for a process inside the rootfs, and never reach the
//! agent's own filesystem.

use crate::conn::{Conn, DataReader, DataWriter, Fail, R};
use crate::sys;
use moonpool_proto::msg::{CopyIn, CopyOut};
use serde_json::{json, Value};
use std::ffi::CString;
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::sync::atomic::{AtomicU64, Ordering};

pub const ROOT: &str = "/mnt/root";

/// An `O_PATH` handle on the rootfs directory.
pub fn root_fd() -> io::Result<OwnedFd> {
    sys::openat(
        libc::AT_FDCWD,
        &sys::cstr(ROOT)?,
        libc::O_PATH | libc::O_DIRECTORY,
        0,
    )
}

/// Opens a guest path.
pub fn open_in(root: RawFd, path: &str, flags: i32) -> io::Result<OwnedFd> {
    let rel = path.trim_start_matches('/');
    let rel = if rel.is_empty() { "." } else { rel };
    sys::openat2(root, &sys::cstr(rel)?, flags, 0, sys::RESOLVE_IN_ROOT)
}

/// Reads a small guest file, at most `max` bytes.
pub fn read_in_root(path: &str, max: u64) -> io::Result<Vec<u8>> {
    let root = root_fd()?;
    let fd = open_in(root.as_raw_fd(), path, libc::O_RDONLY)?;
    let mut out = Vec::new();
    File::from(fd).take(max).read_to_end(&mut out)?;
    Ok(out)
}

/// Splits a guest path into its components, refusing `..` and empty paths.
pub fn components(path: &str) -> R<Vec<&str>> {
    let parts: Vec<&str> = path
        .split('/')
        .filter(|c| !c.is_empty() && *c != ".")
        .collect();
    if parts.contains(&"..") {
        return Err(Fail::bad(format!(
            "path '{path}' contains '..'; give the path it resolves to"
        )));
    }
    if path.contains('\0') {
        return Err(Fail::bad("path contains a NUL byte"));
    }
    Ok(parts)
}

/// Opens the directory `parts` under `root`, making the missing ones. A new
/// directory takes the owner of the one it is made in.
pub fn ensure_dir(root: RawFd, parts: &[&str]) -> io::Result<OwnedFd> {
    let mut cur = sys::openat2(
        root,
        c".",
        libc::O_PATH | libc::O_DIRECTORY,
        0,
        sys::RESOLVE_IN_ROOT,
    )?;
    let mut so_far = String::new();
    for part in parts {
        if !so_far.is_empty() {
            so_far.push('/');
        }
        so_far.push_str(part);
        let c_so_far = sys::cstr(&so_far)?;
        let open = |root: RawFd| {
            sys::openat2(
                root,
                &c_so_far,
                libc::O_PATH | libc::O_DIRECTORY,
                0,
                sys::RESOLVE_IN_ROOT,
            )
        };
        cur = match open(root) {
            Ok(fd) => fd,
            Err(e) if e.raw_os_error() == Some(libc::ENOENT) => {
                let name = sys::cstr(part)?;
                let owner = sys::fstat(cur.as_raw_fd())?;
                if unsafe { libc::mkdirat(cur.as_raw_fd(), name.as_ptr(), 0o755) } < 0 {
                    let e = io::Error::last_os_error();
                    if e.raw_os_error() != Some(libc::EEXIST) {
                        return Err(e);
                    }
                } else {
                    unsafe {
                        libc::fchownat(
                            cur.as_raw_fd(),
                            name.as_ptr(),
                            owner.st_uid,
                            owner.st_gid,
                            libc::AT_SYMLINK_NOFOLLOW,
                        )
                    };
                }
                open(root)?
            }
            Err(e) => {
                return Err(sys::ctx(Err::<(), _>(e), || format!("open /{so_far}")).unwrap_err())
            }
        };
    }
    Ok(cur)
}

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// `copy.in {path, mode, size, uid, gid}`, then the bytes in type-4 frames.
/// The file appears under its name only when it is complete.
pub fn copy_in(conn: &mut Conn, id: &Value, p: CopyIn, t0: f64) -> R<()> {
    let parts = components(&p.path)?;
    let Some((name, dirs)) = parts.split_last() else {
        return Err(Fail::bad(
            "copy.in needs 'path', the file to write, e.g. /work/input.json",
        ));
    };
    let root = root_fd()?;
    let dir = ensure_dir(root.as_raw_fd(), dirs)?;
    let dir_st = sys::fstat(dir.as_raw_fd())?;
    let tmp = sys::cstr(format!(
        ".{name}.mp{}",
        TMP_SEQ.fetch_add(1, Ordering::Relaxed)
    ))?;
    let fd = sys::openat(
        dir.as_raw_fd(),
        &tmp,
        libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW,
        0o600,
    )
    .map_err(|e| {
        Fail::new(
            "io",
            format!("cannot create a file in /{}: {e}", dirs.join("/")),
        )
    })?;
    let mut file = File::from(fd);
    let unlink_tmp = |tmp: &CString| unsafe { libc::unlinkat(dir.as_raw_fd(), tmp.as_ptr(), 0) };

    let mut reader = DataReader::new(conn, p.size);
    let copied = io::copy(&mut reader, &mut file);
    let total = reader.total;
    let finish = || -> R<()> {
        copied?;
        if let Some(size) = p.size {
            if total != size {
                return Err(Fail::bad(format!(
                    "copy.in announced {size} bytes and sent {total}"
                )));
            }
        }
        let fd = file.as_raw_fd();
        unsafe {
            libc::fchown(
                fd,
                p.uid.unwrap_or(dir_st.st_uid),
                p.gid.unwrap_or(dir_st.st_gid),
            );
            libc::fchmod(fd, (p.mode.unwrap_or(0o644) & 0o7777) as libc::mode_t);
        }
        let name_c = sys::cstr(name)?;
        if unsafe {
            libc::renameat(
                dir.as_raw_fd(),
                tmp.as_ptr(),
                dir.as_raw_fd(),
                name_c.as_ptr(),
            )
        } < 0
        {
            let e = io::Error::last_os_error();
            return Err(Fail::new(
                "io",
                format!("cannot put the file at {}: {e}", p.path),
            ));
        }
        Ok(())
    };
    match finish() {
        Ok(()) => {
            conn.ok(
                id,
                json!({ "bytes": total, "ms": sys::round3(sys::mono_ms() - t0) }),
            )?;
            Ok(())
        }
        Err(f) => {
            unlink_tmp(&tmp);
            Err(f)
        }
    }
}

/// `copy.out {path}`: `{size, mode}`, the bytes in type-4 frames, then
/// `{event: "end", bytes}`. Regular files only.
pub fn copy_out(conn: &mut Conn, id: &Value, p: CopyOut, t0: f64) -> R<()> {
    if p.path.is_empty() {
        return Err(Fail::bad("copy.out needs 'path'"));
    }
    let root = root_fd()?;
    let fd =
        open_in(root.as_raw_fd(), &p.path, libc::O_RDONLY | libc::O_NONBLOCK).map_err(|e| {
            if e.raw_os_error() == Some(libc::ENOENT) {
                Fail::not_found(format!("{} does not exist in the guest", p.path))
            } else {
                Fail::new("io", format!("cannot open {}: {e}", p.path))
            }
        })?;
    let st = sys::fstat(fd.as_raw_fd())?;
    if st.st_mode & libc::S_IFMT != libc::S_IFREG {
        return Err(Fail::bad(format!(
            "{} is not a regular file; copy.out sends one file. For a directory, tar it with an exec, or use ws.export for a workspace",
            p.path
        )));
    }
    conn.ok(
        id,
        json!({ "size": st.st_size, "mode": st.st_mode & 0o7777 }),
    )?;
    let mut file = File::from(fd);
    let mut out = DataWriter::new(conn.w.clone());
    let res = io::copy(&mut file, &mut out).and_then(|_| out.finish());
    let mut end =
        json!({ "event": "end", "bytes": out.total, "ms": sys::round3(sys::mono_ms() - t0) });
    if let Err(e) = res {
        end["error"] = json!({ "code": "io", "message": e.to_string() });
    }
    crate::conn::send_json(&conn.w, &end)?;
    let _ = out.flush();
    Ok(())
}
