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
use crate::diff;
use crate::sys;
use crate::ws;
use moonpool_proto::msg::{ChangeKind, Manifest, RawPath, WsParams, PATCH_MAGIC};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::ffi::OsStr;
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::path::PathBuf;

/// `ws.export {ws, tx?, since?}` → `{base, entries, deleted, bytes}`, the
/// stream in type-4 frames, then `{event: "end", bytes}`.
pub fn export(conn: &mut Conn, id: &Value, p: WsParams, t0: f64) -> R<()> {
    let (base, entries) = ws::export_entries(&p)?;
    let mut manifest = Manifest {
        base,
        ..Manifest::default()
    };
    let mut skipped = 0u64;
    let mut members = Vec::new();
    for e in entries {
        if e.kind == ChangeKind::Deleted {
            // The lossy display string, plus the raw bytes when the path is
            // not UTF-8, so a non-UTF-8 deletion round-trips through apply.
            let (disp, raw) = diff::path_repr(&e.path);
            if let Some(b64) = raw {
                manifest.deleted_bytes.push(RawPath {
                    index: manifest.deleted.len() as u64,
                    path_bytes: b64,
                });
            }
            manifest.deleted.push(disp);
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
    let mut end =
        json!({ "event": "end", "bytes": out.total, "ms": sys::round3(sys::mono_ms() - t0) });
    if let Err(e) = res {
        end["error"] = json!({ "code": "io", "message": format!("export stopped: {e}") });
    }
    crate::conn::send_json(&conn.w, &end)?;
    Ok(())
}

/// Splits a workspace-relative path (raw bytes, so a non-UTF-8 name survives)
/// into its components, with the same checks as `files::components`: no
/// absolute path, no `..`, no NUL.
fn rel_parts(raw: &[u8]) -> R<Vec<Vec<u8>>> {
    if raw.first() == Some(&b'/') {
        return Err(Fail::bad(format!(
            "patch entry '{}' is an absolute path",
            String::from_utf8_lossy(raw)
        )));
    }
    if raw.contains(&0) {
        return Err(Fail::bad("path contains a NUL byte"));
    }
    let mut parts = Vec::new();
    for seg in raw.split(|b| *b == b'/') {
        if seg.is_empty() || seg == b"." {
            continue;
        }
        if seg == b".." {
            return Err(Fail::bad(format!(
                "path '{}' contains '..'; give the path it resolves to",
                String::from_utf8_lossy(raw)
            )));
        }
        parts.push(seg.to_vec());
    }
    Ok(parts)
}

/// The directory components joined with `/`, or `.` when there are none.
fn join_dirs(dirs: &[Vec<u8>]) -> Vec<u8> {
    if dirs.is_empty() {
        return b".".to_vec();
    }
    let mut out = Vec::new();
    for (i, d) in dirs.iter().enumerate() {
        if i > 0 {
            out.push(b'/');
        }
        out.extend_from_slice(d);
    }
    out
}

/// Opens the directory `dirs` under `root`, making the missing ones (each
/// inheriting its parent's owner), as `files::ensure_dir` does but for raw
/// byte components, so a directory whose name is not UTF-8 still works.
fn ensure_dir_bytes(root: RawFd, dirs: &[Vec<u8>]) -> io::Result<OwnedFd> {
    let mut cur = sys::openat2(
        root,
        c".",
        libc::O_PATH | libc::O_DIRECTORY,
        0,
        sys::RESOLVE_IN_ROOT,
    )?;
    for part in dirs {
        let name = sys::cstr(part.as_slice())?;
        let open = |dir: RawFd| {
            sys::openat2(
                dir,
                &name,
                libc::O_PATH | libc::O_DIRECTORY,
                0,
                sys::RESOLVE_IN_ROOT,
            )
        };
        cur = match open(cur.as_raw_fd()) {
            Ok(fd) => fd,
            Err(e) if e.raw_os_error() == Some(libc::ENOENT) => {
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
                open(cur.as_raw_fd())?
            }
            Err(e) => return Err(e),
        };
    }
    Ok(cur)
}

/// Removes `name` (raw bytes) in `dir`, whatever it is, without following
/// symlinks.
fn remove_at(dir: RawFd, name: &[u8]) -> io::Result<bool> {
    let c = sys::cstr(name)?;
    let Ok(st) = sys::fstatat(dir, &c) else {
        return Ok(false);
    };
    if sys::is_dir(&st) {
        let mut p = PathBuf::from(format!("/proc/self/fd/{dir}"));
        p.push(OsStr::from_bytes(name));
        std::fs::remove_dir_all(p)?;
    } else if unsafe { libc::unlinkat(dir, c.as_ptr(), 0) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(true)
}

fn set_times(fd: RawFd, name: Option<&std::ffi::CStr>, mtime: u64) {
    let t = libc::timespec {
        tv_sec: mtime as _,
        tv_nsec: 0,
    };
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
    let root = sys::openat(
        libc::AT_FDCWD,
        &sys::cstr(&target)?,
        libc::O_PATH | libc::O_DIRECTORY,
        0,
    )?;
    let root = root.as_raw_fd();
    let mut input = DataReader::new(conn, None);

    let mut magic = [0u8; 12];
    input
        .read_exact(&mut magic)
        .map_err(|e| Fail::bad(format!("the patch stream is too short: {e}")))?;
    if &magic[..8] != PATCH_MAGIC {
        return Err(Fail::bad("this is not a Moonpool patch (it does not start with MPPATCH1); send the bytes ws.export produced, unchanged"));
    }
    let len = u32::from_be_bytes([magic[8], magic[9], magic[10], magic[11]]) as u64;
    if len > 256 << 20 {
        return Err(Fail::bad(format!(
            "the patch manifest claims {len} bytes; the stream is damaged"
        )));
    }
    let mut head = Vec::new();
    (&mut input).take(len).read_to_end(&mut head)?;
    let manifest: Manifest = serde_json::from_slice(&head)
        .map_err(|e| Fail::bad(format!("the patch manifest is not valid JSON: {e}")))?;
    if manifest.base != base && p.force != Some(true) {
        return Err(Fail::state(format!(
            "this patch was made against base '{}' and this workspace's base is '{}'. Apply it to a workspace opened on the same base, or pass force: true to apply it anyway",
            manifest.base, base
        )));
    }

    // Paths the patch may not touch, so clean-room verify keeps the template's tools, runner and
    // config instead of the attempt's (SPEC §3.4). A prefix protects that entry and everything under
    // it. Entries under one are neither written nor deleted; they are counted and reported.
    let protected: Vec<Vec<Vec<u8>>> = p
        .protected
        .iter()
        .filter_map(|s| rel_parts(s.as_bytes()).ok())
        .filter(|parts| !parts.is_empty())
        .collect();
    let is_protected = |parts: &[Vec<u8>]| -> bool {
        protected
            .iter()
            .any(|pre| parts.len() >= pre.len() && parts[..pre.len()] == pre[..])
    };
    let mut protected_skipped = 0u64;

    // The raw bytes of each deleted path that is not UTF-8, by its index, so a
    // non-UTF-8 deletion is replayed on the exact name instead of a lossy one.
    let deleted_raw: HashMap<usize, Vec<u8>> = manifest
        .deleted_bytes
        .iter()
        .filter_map(|r| sys::base64_decode(&r.path_bytes).map(|b| (r.index as usize, b)))
        .collect();

    let mut deleted = 0u64;
    for (i, path) in manifest.deleted.iter().enumerate() {
        let raw = deleted_raw
            .get(&i)
            .cloned()
            .unwrap_or_else(|| path.clone().into_bytes());
        let parts = rel_parts(&raw)?;
        if is_protected(&parts) {
            protected_skipped += 1;
            continue;
        }
        let Some((name, dirs)) = parts.split_last() else {
            continue;
        };
        let dir = match sys::openat2(
            root,
            &sys::cstr(join_dirs(dirs))?,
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
        // Raw bytes, so a member whose name is not UTF-8 is written back exactly.
        let raw = path.as_os_str().as_bytes();
        let parts = rel_parts(raw)?;
        if is_protected(&parts) {
            // Not written; the next iteration skips this member's body. Still counted against the
            // manifest so a truncated archive is still detected.
            protected_skipped += 1;
            skipped_entries += 1;
            continue;
        }
        let Some((name, dirs)) = parts.split_last() else {
            continue;
        };
        let dir = ensure_dir_bytes(root, dirs)?;
        let dfd = dir.as_raw_fd();
        let name_c = sys::cstr(name.as_slice())?;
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
            let Some(link) = entry.link_name()? else {
                continue;
            };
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
            let fd = sys::openat(
                dfd,
                &name_c,
                libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW,
                0o600,
            )?;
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
    let _ = archive; // release the &mut borrow of `input` before draining it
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

#[cfg(test)]
mod tests {
    use super::*;

    // A path with components that are not valid UTF-8 (lone 0xFF bytes).
    const BAD: &[u8] = b"d\xffir/fi\xffle.txt";

    #[test]
    fn rel_parts_splits_raw_bytes_and_rejects() {
        assert_eq!(
            rel_parts(b"a/b/c").unwrap(),
            vec![b"a".to_vec(), b"b".to_vec(), b"c".to_vec()]
        );
        assert_eq!(
            rel_parts(b"a//./b").unwrap(),
            vec![b"a".to_vec(), b"b".to_vec()]
        );
        assert!(rel_parts(b"/abs").is_err());
        assert!(rel_parts(b"a/../b").is_err());
        assert!(rel_parts(b"a\0b").is_err());
        // Non-UTF-8 components survive byte for byte.
        assert_eq!(
            rel_parts(BAD).unwrap(),
            vec![b"d\xffir".to_vec(), b"fi\xffle.txt".to_vec()]
        );
    }

    #[test]
    fn deleted_bytes_decodes_to_the_exact_path() {
        // What ws.export writes for a non-UTF-8 deletion, read back as apply does.
        let (disp, raw) = diff::path_repr(&PathBuf::from(OsStr::from_bytes(BAD)));
        assert!(disp.contains('\u{fffd}'));
        let rp = RawPath {
            index: 0,
            path_bytes: raw.unwrap(),
        };
        assert_eq!(sys::base64_decode(&rp.path_bytes).unwrap(), BAD);
    }

    // A file with a non-UTF-8 name, packed as ws.export does and written back
    // as ws.apply does, lands under the exact same bytes with its content:
    // exercises rel_parts + ensure_dir_bytes + the tar round-trip, without
    // btrfs or a workspace.
    #[test]
    fn non_utf8_name_round_trips_through_tar_and_apply() {
        let dir = std::env::temp_dir().join(format!("mp-patch-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let payload = dir.join("payload");
        std::fs::write(&payload, b"hello").unwrap();

        let rel = PathBuf::from(OsStr::from_bytes(BAD));
        let mut buf = Vec::new();
        {
            let mut tar = tar::Builder::new(&mut buf);
            tar.follow_symlinks(false);
            tar.append_path_with_name(&payload, &rel).unwrap();
            tar.finish().unwrap();
        }

        let out = dir.join("out");
        std::fs::create_dir_all(&out).unwrap();
        let out_c = sys::cpath(&out).unwrap();
        let root =
            sys::openat(libc::AT_FDCWD, &out_c, libc::O_PATH | libc::O_DIRECTORY, 0).unwrap();
        let root = root.as_raw_fd();

        let mut archive = tar::Archive::new(&buf[..]);
        for entry in archive.entries().unwrap() {
            let mut entry = entry.unwrap();
            let path = entry.path().unwrap().into_owned();
            let parts = rel_parts(path.as_os_str().as_bytes()).unwrap();
            let (name, dirs) = parts.split_last().unwrap();
            let d = ensure_dir_bytes(root, dirs).unwrap();
            let name_c = sys::cstr(name.as_slice()).unwrap();
            let flags = libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW;
            let fd = sys::openat(d.as_raw_fd(), &name_c, flags, 0o600).unwrap();
            let mut f = File::from(fd);
            io::copy(&mut entry, &mut f).unwrap();
        }

        let written = out
            .join(OsStr::from_bytes(b"d\xffir"))
            .join(OsStr::from_bytes(b"fi\xffle.txt"));
        assert_eq!(std::fs::read(&written).unwrap(), b"hello");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
