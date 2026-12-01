//! `ws.export` and `ws.apply`: a workspace's changes as one byte stream.
//!
//! ```text
//! "MPPATCH1" | u32 manifest length (big-endian) | manifest JSON | tar
//! ```
//!
//! The manifest is `{base, deleted: [path], entries, bytes}` and the tar
//! holds the added and modified files, directories and symlinks, with
//! their modes, owners and times. The stream is only ever unpacked here,
//! inside a guest (SPEC §5.3, rule 5), and every name in it is resolved
//! with the workspace directory as the root, so no entry and no symlink
//! can reach outside the workspace.

use crate::conn::{Conn, DataReader, DataWriter, Fail, R};
use crate::files;
use crate::sys;
use crate::ws;
use moonpool_proto::msg::{ChangeKind, Manifest, WsParams, PATCH_MAGIC};
use serde_json::{json, Value};
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, RawFd};

/// `ws.export {ws, tx?, since?}` → `{base, entries, deleted, bytes}`, the
/// stream in type-4 frames, then `{event: "end", bytes}`.
pub fn export(conn: &mut Conn, id: &Value, p: WsParams, t0: f64) -> R<()> {
    let (base, entries) = ws::export_entries(&p)?;
    let mut manifest = Manifest { base, ..Manifest::default() };
    let mut skipped = 0u64;
    let mut members = Vec::new();
    for e in entries {
        if e.kind == ChangeKind::Deleted {
            manifest.deleted.push(e.path.to_string_lossy().into_owned());
            continue;
        }
        match e.fmt {
            libc::S_IFREG | libc::S_IFDIR | libc::S_IFLNK => {
                manifest.entries += 1;
                if e.fmt == libc::S_IFREG {
                    manifest.bytes += e.bytes;
                }
                members.push(e);
            }
            // Sockets, FIFOs and device nodes are not carried.
            _ => skipped += 1,
        }
    }
    conn.ok(
        id,
        json!({ "base": manifest.base, "entries": manifest.entries, "deleted": manifest.deleted.len(),
                "bytes": manifest.bytes, "skipped": skipped }),
    )?;

    let mut out = DataWriter::new(conn.w.clone());
    let res = (|| -> io::Result<()> {
        let head = serde_json::to_vec(&manifest).map_err(io::Error::other)?;
        out.write_all(PATCH_MAGIC)?;
        out.write_all(&(head.len() as u32).to_be_bytes())?;
        out.write_all(&head)?;
        let mut tar = tar::Builder::new(&mut out);
        tar.follow_symlinks(false);
        for e in &members {
            let Some(src) = &e.src else { continue };
            if e.fmt == libc::S_IFDIR {
                tar.append_dir(&e.path, src)?;
            } else {
                tar.append_path_with_name(src, &e.path)?;
            }
        }
        tar.finish()?;
        drop(tar);
        out.finish()
    })();
    let mut end = json!({ "event": "end", "bytes": out.total, "ms": sys::round3(sys::mono_ms() - t0) });
    if let Err(e) = res {
        end["error"] = json!({ "code": "io", "message": format!("export stopped: {e}") });
    }
    crate::conn::send_json(&conn.w, &end)?;
    Ok(())
}

fn rel_parts(path: &std::path::Path) -> R<Vec<String>> {
    let s = path.to_string_lossy();
    if s.starts_with('/') {
        return Err(Fail::bad(format!("patch entry '{s}' is an absolute path")));
    }
    Ok(files::components(&s)?.into_iter().map(String::from).collect())
}

/// Removes `name` in `dir`, whatever it is, without following symlinks.
fn remove_at(dir: RawFd, name: &str) -> io::Result<bool> {
    let c = sys::cstr(name)?;
    let Ok(st) = sys::fstatat(dir, &c) else { return Ok(false) };
    if sys::is_dir(&st) {
        std::fs::remove_dir_all(format!("/proc/self/fd/{dir}/{name}"))?;
    } else if unsafe { libc::unlinkat(dir, c.as_ptr(), 0) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(true)
}

fn set_times(fd: RawFd, name: Option<&std::ffi::CStr>, mtime: u64) {
    let t = libc::timespec { tv_sec: mtime as _, tv_nsec: 0 };
    let times = [t, t];
    unsafe {
        match name {
            Some(n) => libc::utimensat(fd, n.as_ptr(), times.as_ptr(), libc::AT_SYMLINK_NOFOLLOW),
            None => libc::futimens(fd, times.as_ptr()),
        };
    }
}

/// `ws.apply {ws, branch?, force?}`, then the stream `ws.export` produced
/// in type-4 frames, ended by an empty one → `{entries, deleted, bytes}`.
pub fn apply(conn: &mut Conn, id: &Value, p: WsParams, t0: f64) -> R<()> {
    let (base, target) = ws::apply_target(&p)?;
    let root = sys::openat(libc::AT_FDCWD, &sys::cstr(&target)?, libc::O_PATH | libc::O_DIRECTORY, 0)?;
    let root = root.as_raw_fd();
    let mut input = DataReader::new(conn, None);

    let mut magic = [0u8; 12];
    input.read_exact(&mut magic).map_err(|e| Fail::bad(format!("the patch stream is too short: {e}")))?;
    if &magic[..8] != PATCH_MAGIC {
        return Err(Fail::bad("this is not a Moonpool patch (it does not start with MPPATCH1); send the bytes ws.export produced, unchanged"));
    }
    let len = u32::from_be_bytes([magic[8], magic[9], magic[10], magic[11]]) as u64;
    if len > 256 << 20 {
        return Err(Fail::bad(format!("the patch manifest claims {len} bytes; the stream is damaged")));
    }
    let mut head = Vec::new();
    (&mut input).take(len).read_to_end(&mut head)?;
    let manifest: Manifest =
        serde_json::from_slice(&head).map_err(|e| Fail::bad(format!("the patch manifest is not valid JSON: {e}")))?;
    if manifest.base != base && p.force != Some(true) {
        return Err(Fail::state(format!(
            "this patch was made against base '{}' and this workspace's base is '{}'. Apply it to a workspace opened on the same base, or pass force: true to apply it anyway",
            manifest.base, base
        )));
    }

    // Paths the patch may not touch, so clean-room verify keeps the template's tools, runner and
    // config instead of the attempt's (SPEC §3.4). A prefix protects that entry and everything under
    // it. Entries under one are neither written nor deleted; they are counted and reported.
    let protected: Vec<Vec<String>> = p
        .protected
        .iter()
        .filter_map(|s| rel_parts(std::path::Path::new(s)).ok())
        .filter(|parts| !parts.is_empty())
        .collect();
    let is_protected = |parts: &[String]| -> bool {
        protected.iter().any(|pre| parts.len() >= pre.len() && parts[..pre.len()] == pre[..])
    };
    let mut protected_skipped = 0u64;

    let mut deleted = 0u64;
    for path in &manifest.deleted {
        let parts = rel_parts(std::path::Path::new(path))?;
        if is_protected(&parts) {
            protected_skipped += 1;
            continue;
        }
        let Some((name, dirs)) = parts.split_last() else { continue };
        let dirs: Vec<&str> = dirs.iter().map(String::as_str).collect();
        let dir = match sys::openat2(
            root,
            &sys::cstr(if dirs.is_empty() { ".".to_string() } else { dirs.join("/") })?,
            libc::O_PATH | libc::O_DIRECTORY,
            0,
            sys::RESOLVE_IN_ROOT,
        ) {
            Ok(d) => d,
            Err(_) => continue,
        };
        if remove_at(dir.as_raw_fd(), name)? {
            deleted += 1;
        }
    }

    let (mut entries, mut bytes, mut skipped_entries) = (0u64, 0u64, 0u64);
    let mut archive = tar::Archive::new(&mut input);
    for entry in archive.entries()? {
        let mut entry = entry?;
        let path = entry.path()?.into_owned();
        let parts = rel_parts(&path)?;
        if is_protected(&parts) {
            // Not written; the next iteration skips this member's body. Still counted against the
            // manifest so a truncated archive is still detected.
            protected_skipped += 1;
            skipped_entries += 1;
            continue;
        }
        let Some((name, dirs)) = parts.split_last() else { continue };
        let dirs: Vec<&str> = dirs.iter().map(String::as_str).collect();
        let dir = files::ensure_dir(root, &dirs)?;
        let dfd = dir.as_raw_fd();
        let name_c = sys::cstr(name)?;
        let h = entry.header();
        let (mode, uid, gid, mtime) = (
            h.mode().unwrap_or(0o644) & 0o7777,
            h.uid().unwrap_or(0) as u32,
            h.gid().unwrap_or(0) as u32,
            h.mtime().unwrap_or(0),
        );
        let kind = h.entry_type();
        if kind.is_dir() {
            let existing = sys::fstatat(dfd, &name_c).ok();
            if !existing.as_ref().is_some_and(sys::is_dir) {
                remove_at(dfd, name)?;
                if unsafe { libc::mkdirat(dfd, name_c.as_ptr(), 0o700) } < 0 {
                    return Err(io::Error::last_os_error().into());
                }
            }
            unsafe {
                libc::fchownat(dfd, name_c.as_ptr(), uid, gid, libc::AT_SYMLINK_NOFOLLOW);
                libc::fchmodat(dfd, name_c.as_ptr(), mode as libc::mode_t, 0);
            }
            set_times(dfd, Some(&name_c), mtime);
        } else if kind.is_symlink() {
            let Some(link) = entry.link_name()? else { continue };
            let link_c = sys::cpath(&link)?;
            remove_at(dfd, name)?;
            if unsafe { libc::symlinkat(link_c.as_ptr(), dfd, name_c.as_ptr()) } < 0 {
                return Err(io::Error::last_os_error().into());
            }
            unsafe { libc::fchownat(dfd, name_c.as_ptr(), uid, gid, libc::AT_SYMLINK_NOFOLLOW) };
            set_times(dfd, Some(&name_c), mtime);
        } else if kind.is_file() || kind.is_gnu_sparse() {
            // A sparse member reads back as its full contents, holes as zeros.
            remove_at(dfd, name)?;
            let fd = sys::openat(dfd, &name_c, libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW, 0o600)?;
            let mut f = File::from(fd);
            bytes += io::copy(&mut entry, &mut f)?;
            unsafe {
                libc::fchown(f.as_raw_fd(), uid, gid);
                // Never setuid or setgid: a patch must not hand its files another user's rights.
                libc::fchmod(f.as_raw_fd(), (mode & 0o1777) as libc::mode_t);
            }
            set_times(f.as_raw_fd(), None, mtime);
        } else {
            return Err(Fail::bad(format!(
                "the patch holds '{}', which is neither a file, a directory nor a symlink; nothing ws.export writes looks like that",
                path.display()
            )));
        }
        entries += 1;
    }
    drop(archive);
    input.drain()?;
    if entries + skipped_entries != manifest.entries {
        return Err(Fail::bad(format!(
            "the patch's manifest lists {} entries and its archive held {}; the stream is damaged or was not written by ws.export",
            manifest.entries,
            entries + skipped_entries
        )));
    }
    conn.ok(
        id,
        json!({ "entries": entries, "deleted": deleted, "bytes": bytes, "protected": protected_skipped,
                "ms": sys::round3(sys::mono_ms() - t0) }),
    )?;
    Ok(())
}
