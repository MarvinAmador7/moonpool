//! The btrfs calls the snapshot workspaces need: subvolumes, snapshots,
//! "what changed since transaction N" and inode-to-path lookups. All are
//! ioctls on a directory of the filesystem; none needs a mount.

use crate::sys;
use std::collections::HashMap;
use std::ffi::OsString;
use std::io;
use std::os::fd::{OwnedFd, RawFd};
use std::os::unix::ffi::OsStringExt;
use std::path::{Path, PathBuf};

const IOC_SUBVOL_CREATE: libc::c_ulong = 0x5000_940E;
const IOC_SNAP_DESTROY: libc::c_ulong = 0x5000_940F;
const IOC_SNAP_CREATE_V2: libc::c_ulong = 0x5000_9417;
const IOC_TREE_SEARCH_V2: libc::c_ulong = 0xC070_9411;
const IOC_INO_PATHS: libc::c_ulong = 0xC038_9423;
const IOC_GET_SUBVOL_INFO: libc::c_ulong = 0x81F8_943C;
const FICLONE: libc::c_ulong = 0x4004_9409;
const SUBVOL_RDONLY: u64 = 2;

/// `f_type` of btrfs in `statfs`.
pub const SUPER_MAGIC: i64 = 0x9123_683E;
/// The inode number of every subvolume's root directory.
pub const SUBVOL_ROOT_INO: u64 = 256;

const INODE_ITEM: u32 = 1;
const EXTENT_DATA: u32 = 108;

fn ioctl(fd: RawFd, req: libc::c_ulong, arg: *mut libc::c_void) -> io::Result<()> {
    if unsafe { libc::ioctl(fd, req as _, arg) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

pub fn open_dir(path: &Path) -> io::Result<OwnedFd> {
    sys::openat(
        libc::AT_FDCWD,
        &sys::cpath(path)?,
        libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW,
        0,
    )
}

fn name_bytes(name: &str, max: usize) -> io::Result<&[u8]> {
    let b = name.as_bytes();
    if b.is_empty() || b.len() >= max || b.contains(&b'/') || b.contains(&0) {
        return Err(io::Error::other(format!(
            "'{name}' is not a subvolume name"
        )));
    }
    Ok(b)
}

/// A new, empty subvolume `name` in the directory `parent`.
pub fn subvol_create(parent: RawFd, name: &str) -> io::Result<()> {
    // struct btrfs_ioctl_vol_args { __s64 fd; char name[4088]; }
    let mut args = vec![0u8; 4096];
    let n = name_bytes(name, 4088)?;
    args[8..8 + n.len()].copy_from_slice(n);
    ioctl(parent, IOC_SUBVOL_CREATE, args.as_mut_ptr().cast())
}

/// A snapshot of the subvolume `src` as `name` in the directory `parent`.
/// Creating it commits the filesystem, so it holds everything written so far.
pub fn snapshot(src: RawFd, parent: RawFd, name: &str, readonly: bool) -> io::Result<()> {
    // struct btrfs_ioctl_vol_args_v2 { __s64 fd; __u64 transid; __u64 flags; __u64 unused[4]; char name[4040]; }
    let mut args = vec![0u8; 4096];
    args[0..8].copy_from_slice(&(src as i64).to_le_bytes());
    args[16..24].copy_from_slice(&(if readonly { SUBVOL_RDONLY } else { 0 }).to_le_bytes());
    let n = name_bytes(name, 4040)?;
    args[56..56 + n.len()].copy_from_slice(n);
    ioctl(parent, IOC_SNAP_CREATE_V2, args.as_mut_ptr().cast())
}

/// Deletes the subvolume or snapshot `name` in `parent`. Its blocks are
/// freed by the filesystem's cleaner some time after, not at once.
pub fn subvol_delete(parent: RawFd, name: &str) -> io::Result<()> {
    let mut args = vec![0u8; 4096];
    let n = name_bytes(name, 4088)?;
    args[8..8 + n.len()].copy_from_slice(n);
    ioctl(parent, IOC_SNAP_DESTROY, args.as_mut_ptr().cast())
}

/// The filesystem transaction in which the subvolume `fd` is in was
/// created. Everything written to it or to its source after that carries a
/// larger transaction id.
pub fn created_at(fd: RawFd) -> io::Result<u64> {
    // struct btrfs_ioctl_get_subvol_info_args: treeid, name[256], parent_id,
    // dirid, generation, flags, uuid[16] x3, ctransid, otransid, ...
    let mut buf = vec![0u8; 504];
    ioctl(fd, IOC_GET_SUBVOL_INFO, buf.as_mut_ptr().cast())?;
    let at = 8 + 256 + 8 + 8 + 8 + 8 + 48 + 8;
    Ok(u64::from_le_bytes(buf[at..at + 8].try_into().unwrap()))
}

pub fn syncfs(fd: RawFd) -> io::Result<()> {
    if unsafe { libc::syncfs(fd) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// Makes `dst` share `src`'s data from offset 0 to `src`'s end.
pub fn clone_file(src: RawFd, dst: RawFd) -> io::Result<()> {
    if unsafe { libc::ioctl(dst, FICLONE as _, src) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// An inode that was written after some transaction.
#[derive(Clone, Copy, Debug)]
pub struct Touched {
    /// Some of its data extents are new. False when only its metadata moved
    /// (a rename, a link, a chmod, a truncate).
    pub new_data: bool,
}

/// Every inode of the subvolume `fd` is in whose item was written in a
/// transaction after `since`.
///
/// The search skips every tree block older than that, so its cost follows
/// the amount changed, not the size of the tree. It reads the tree as
/// committed: `syncfs` first to see what is still in memory.
///
/// `limit` bounds the work: once more inodes than that are found the search
/// stops and the answer is `None`.
pub fn touched_since(
    fd: RawFd,
    since: u64,
    limit: usize,
) -> io::Result<Option<HashMap<u64, Touched>>> {
    const BUF: usize = 1 << 20;
    const HEAD: usize = 112; // struct btrfs_ioctl_search_key (104) + __u64 buf_size
    let mut out: HashMap<u64, Touched> = HashMap::new();
    let mut new_data: Vec<u64> = Vec::new();
    let mut args = vec![0u8; HEAD + BUF];
    // The range is one compound key (objectid, type, offset), lowest to highest.
    let (mut obj, mut ty, mut off) = (SUBVOL_ROOT_INO, 0u32, 0u64);
    loop {
        let put = |a: &mut [u8], at: usize, v: u64| a[at..at + 8].copy_from_slice(&v.to_le_bytes());
        args[..HEAD].fill(0);
        put(&mut args, 0, 0); // tree_id 0: the subvolume of the descriptor
        put(&mut args, 8, obj);
        put(&mut args, 16, u64::MAX - 256); // BTRFS_LAST_FREE_OBJECTID
        put(&mut args, 24, off);
        put(&mut args, 32, u64::MAX);
        put(&mut args, 40, since + 1);
        put(&mut args, 48, u64::MAX);
        args[56..60].copy_from_slice(&ty.to_le_bytes());
        args[60..64].copy_from_slice(&255u32.to_le_bytes());
        args[64..68].copy_from_slice(&u32::MAX.to_le_bytes());
        put(&mut args, 104, BUF as u64);
        ioctl(fd, IOC_TREE_SEARCH_V2, args.as_mut_ptr().cast())?;
        let found = u32::from_le_bytes(args[64..68].try_into().unwrap());
        if found == 0 {
            break;
        }
        let mut at = HEAD;
        for _ in 0..found {
            // struct btrfs_ioctl_search_header { transid, objectid, offset, type, len }
            let u = |o: usize| u64::from_le_bytes(args[at + o..at + o + 8].try_into().unwrap());
            let (o, f) = (u(8), u(16));
            let t = u32::from_le_bytes(args[at + 24..at + 28].try_into().unwrap());
            let len = u32::from_le_bytes(args[at + 28..at + 32].try_into().unwrap()) as usize;
            let item = at + 32;
            let field =
                |o: usize| u64::from_le_bytes(args[item + o..item + o + 8].try_into().unwrap());
            if t == INODE_ITEM && len >= 16 && field(8) > since {
                // struct btrfs_inode_item: generation, transid, ...
                out.insert(o, Touched { new_data: false });
            } else if t == EXTENT_DATA && len >= 8 && field(0) > since {
                // struct btrfs_file_extent_item starts with the generation it was written in
                new_data.push(o);
            }
            (obj, ty, off) = (o, t, f);
            at = item + len;
        }
        if out.len() > limit {
            return Ok(None);
        }
        // Continue after the last key seen.
        if off == u64::MAX {
            if ty == 255 {
                obj += 1;
                ty = 0;
            } else {
                ty += 1;
            }
            off = 0;
        } else {
            off += 1;
        }
    }
    for ino in new_data {
        if let Some(t) = out.get_mut(&ino) {
            t.new_data = true;
        }
    }
    Ok(Some(out))
}

/// Every path of inode `ino` in the subvolume `fd` is in, relative to the
/// subvolume's root: one for a directory, one per hard link for a file.
/// Empty when the subvolume has no such inode.
pub fn paths_of(fd: RawFd, ino: u64) -> Vec<PathBuf> {
    if ino == SUBVOL_ROOT_INO {
        return vec![PathBuf::new()];
    }
    let mut size = 16 << 10;
    loop {
        // struct btrfs_data_container { bytes_left, bytes_missing, elem_cnt, elem_missed: u32; __u64 val[]; }
        let mut buf = vec![0u64; size / 8];
        // struct btrfs_ioctl_ino_path_args { inum, size, reserved[4], fspath }
        let mut args = [0u64; 7];
        args[0] = ino;
        args[1] = size as u64;
        args[6] = buf.as_mut_ptr() as u64;
        if ioctl(fd, IOC_INO_PATHS, args.as_mut_ptr().cast()).is_err() {
            return Vec::new();
        }
        let bytes: &[u8] = unsafe { std::slice::from_raw_parts(buf.as_ptr().cast(), size) };
        let word = |i: usize| u32::from_le_bytes(bytes[i * 4..i * 4 + 4].try_into().unwrap());
        let (missing, count, missed) = (word(1), word(2) as usize, word(3));
        if (missing > 0 || missed > 0) && size < 4 << 20 {
            size *= 4;
            continue;
        }
        let mut out = Vec::with_capacity(count);
        for i in 0..count {
            // Each value is the offset of a NUL-terminated path, counted from val[].
            let start = 16 + buf[2 + i] as usize;
            if start >= size {
                continue;
            }
            let end = bytes[start..]
                .iter()
                .position(|b| *b == 0)
                .map_or(size, |n| start + n);
            out.push(PathBuf::from(OsString::from_vec(
                bytes[start..end].to_vec(),
            )));
        }
        return out;
    }
}

/// Whether `fd` is a directory on btrfs.
pub fn is_btrfs(fd: RawFd) -> bool {
    let mut st: libc::statfs = unsafe { std::mem::zeroed() };
    unsafe { libc::fstatfs(fd, &mut st) == 0 && st.f_type as i64 == SUPER_MAGIC }
}

/// Bytes an unprivileged writer can still use on the filesystem of `fd`.
pub fn available(fd: RawFd) -> u64 {
    let mut st: libc::statfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstatfs(fd, &mut st) } != 0 {
        return 0;
    }
    st.f_bavail as u64 * st.f_bsize as u64
}
