//! File-tree operations for the snapshot workspaces: compare two entries,
//! remove a tree, and make a file or tree equal to another one by sharing
//! its blocks (reflink). Nothing here follows a symbolic link.

use crate::btrfs;
use crate::sys;
use std::ffi::CString;
use std::fs;
use std::io::{self, Read};
use std::os::fd::AsRawFd;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

pub fn fmt(st: &libc::stat) -> libc::mode_t {
    st.st_mode & libc::S_IFMT
}

/// Size as a change reports it: a file's or a symlink's length, else 0.
pub fn bytes(st: &libc::stat) -> u64 {
    match fmt(st) {
        libc::S_IFREG | libc::S_IFLNK => st.st_size as u64,
        _ => 0,
    }
}

/// Mode, owner, modification time and (for files) size are equal.
pub fn same_meta(a: &libc::stat, b: &libc::stat) -> bool {
    a.st_mode == b.st_mode
        && a.st_uid == b.st_uid
        && a.st_gid == b.st_gid
        && a.st_mtime == b.st_mtime
        && a.st_mtime_nsec == b.st_mtime_nsec
        && (fmt(a) == libc::S_IFDIR || a.st_size == b.st_size)
}

pub fn same_link(a: &Path, b: &Path) -> bool {
    matches!((fs::read_link(a), fs::read_link(b)), (Ok(x), Ok(y)) if x == y)
}

/// Whether two regular files of the same length hold the same bytes.
pub fn same_bytes(a: &Path, b: &Path) -> bool {
    let (Ok(mut fa), Ok(mut fb)) = (fs::File::open(a), fs::File::open(b)) else {
        return false;
    };
    let (mut ba, mut bb) = (vec![0u8; 1 << 16], vec![0u8; 1 << 16]);
    loop {
        let Ok(n) = fa.read(&mut ba) else {
            return false;
        };
        if n == 0 {
            return matches!(fb.read(&mut bb), Ok(0));
        }
        if fb.read_exact(&mut bb[..n]).is_err() || ba[..n] != bb[..n] {
            return false;
        }
    }
}

/// Two entries of the same type that are not the same inode: do they show
/// the same thing? Directories are not compared here.
pub fn same_content(a: &Path, sa: &libc::stat, b: &Path, sb: &libc::stat) -> bool {
    if !same_meta(sa, sb) {
        return false;
    }
    match fmt(sa) {
        libc::S_IFREG => same_bytes(a, b),
        libc::S_IFLNK => same_link(a, b),
        libc::S_IFCHR | libc::S_IFBLK => sa.st_rdev == sb.st_rdev,
        _ => true,
    }
}

/// Removes a file or a whole tree. Missing is fine. Returns how many
/// entries went.
pub fn remove(path: &Path) -> io::Result<u64> {
    let st = match sys::lstat(path) {
        Ok(st) => st,
        Err(e) if e.raw_os_error() == Some(libc::ENOENT) => return Ok(0),
        Err(e) => return Err(e),
    };
    if fmt(&st) != libc::S_IFDIR {
        fs::remove_file(path)?;
        return Ok(1);
    }
    let mut n = 1;
    for e in fs::read_dir(path)? {
        n += remove(&e?.path())?;
    }
    fs::remove_dir(path)?;
    Ok(n)
}

fn xattrs(src: &CString, dst: &CString) {
    let mut names = vec![0u8; 4096];
    let n = unsafe { libc::llistxattr(src.as_ptr(), names.as_mut_ptr().cast(), names.len()) };
    if n <= 0 {
        return;
    }
    let mut value = vec![0u8; 65536];
    for name in names[..n as usize]
        .split(|b| *b == 0)
        .filter(|s| !s.is_empty())
    {
        let Ok(name) = CString::new(name) else {
            continue;
        };
        let len = unsafe {
            libc::lgetxattr(
                src.as_ptr(),
                name.as_ptr(),
                value.as_mut_ptr().cast(),
                value.len(),
            )
        };
        if len >= 0 {
            unsafe {
                libc::lsetxattr(
                    dst.as_ptr(),
                    name.as_ptr(),
                    value.as_ptr().cast(),
                    len as usize,
                    0,
                )
            };
        }
    }
}

/// Gives `dst` the owner, mode and times in `st`, and `xattr_src`'s
/// extended attributes.
pub fn copy_meta(st: &libc::stat, dst: &Path, xattr_src: Option<&Path>) -> io::Result<()> {
    let d = sys::cpath(dst)?;
    unsafe {
        libc::lchown(d.as_ptr(), st.st_uid, st.st_gid);
        if fmt(st) != libc::S_IFLNK {
            libc::chmod(d.as_ptr(), st.st_mode & 0o7777);
        }
    }
    if let Some(src) = xattr_src {
        xattrs(&sys::cpath(src)?, &d);
    }
    let times = [
        libc::timespec {
            tv_sec: st.st_atime,
            tv_nsec: st.st_atime_nsec,
        },
        libc::timespec {
            tv_sec: st.st_mtime,
            tv_nsec: st.st_mtime_nsec,
        },
    ];
    if unsafe {
        libc::utimensat(
            libc::AT_FDCWD,
            d.as_ptr(),
            times.as_ptr(),
            libc::AT_SYMLINK_NOFOLLOW,
        )
    } < 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn copy_data(src: &fs::File, dst: &fs::File, size: u64) -> io::Result<()> {
    if size == 0 {
        return Ok(());
    }
    match btrfs::clone_file(src.as_raw_fd(), dst.as_raw_fd()) {
        Ok(()) => Ok(()),
        // Not shareable (another filesystem, a file marked no-COW): copy.
        Err(e)
            if matches!(
                e.raw_os_error(),
                Some(libc::EXDEV | libc::EOPNOTSUPP | libc::EINVAL | libc::ENOTTY)
            ) =>
        {
            let mut off: libc::off_t = 0;
            while (off as u64) < size {
                let n =
                    unsafe { libc::sendfile(dst.as_raw_fd(), src.as_raw_fd(), &mut off, 1 << 24) };
                if n < 0 {
                    return Err(io::Error::last_os_error());
                }
                if n == 0 {
                    break;
                }
            }
            Ok(())
        }
        Err(e) => Err(e),
    }
}

fn open_nofollow(path: &Path, flags: i32, mode: u32) -> io::Result<fs::File> {
    Ok(fs::File::from(sys::openat(
        libc::AT_FDCWD,
        &sys::cpath(path)?,
        flags | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        mode,
    )?))
}

/// Makes the existing regular file `dst` hold `src`'s bytes, in place: it
/// keeps its inode, so whoever has it open or watches it stays attached.
pub fn clone_over(src: &Path, dst: &Path, st: &libc::stat) -> io::Result<()> {
    let s = open_nofollow(src, libc::O_RDONLY, 0)?;
    let d = match open_nofollow(dst, libc::O_WRONLY, 0) {
        Ok(d) => d,
        // No write bit for anyone does not stop root, but an immutable file does; say which file.
        Err(e) => {
            return Err(io::Error::new(
                e.kind(),
                format!("cannot open {} to revert it: {e}", dst.display()),
            ))
        }
    };
    d.set_len(st.st_size as u64)?;
    copy_data(&s, &d, st.st_size as u64)
}

/// Creates `dst` as a copy of the non-directory `src`, sharing its blocks.
pub fn clone_new(src: &Path, dst: &Path, st: &libc::stat) -> io::Result<()> {
    match fmt(st) {
        libc::S_IFREG => {
            let s = open_nofollow(src, libc::O_RDONLY, 0)?;
            let d = open_nofollow(dst, libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL, 0o600)?;
            copy_data(&s, &d, st.st_size as u64)?;
        }
        libc::S_IFLNK => std::os::unix::fs::symlink(fs::read_link(src)?, dst)?,
        _ => {
            // A FIFO, a socket or a device node: the name and the numbers are all there is.
            let d = CString::new(dst.as_os_str().as_bytes()).map_err(io::Error::other)?;
            if unsafe { libc::mknod(d.as_ptr(), st.st_mode, st.st_rdev) } < 0 {
                return Err(io::Error::last_os_error());
            }
        }
    }
    copy_meta(st, dst, Some(src))
}

/// Writes `data` to `path` so that a power cut leaves the old file or the
/// new one: a temporary file, `fsync`, a rename, and `fsync` of the
/// directory.
pub fn write_durable(path: &Path, data: &[u8]) -> io::Result<()> {
    let tmp = path.with_extension("tmp");
    {
        let mut f = fs::File::create(&tmp)?;
        io::Write::write_all(&mut f, data)?;
        f.sync_all()?;
    }
    fs::rename(&tmp, path)?;
    if let Some(dir) = path.parent() {
        fs::File::open(dir)?.sync_all()?;
    }
    Ok(())
}
