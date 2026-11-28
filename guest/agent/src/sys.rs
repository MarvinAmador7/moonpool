//! Thin wrappers over the system calls the agent needs. Everything here
//! returns `io::Result`; nothing panics.

use std::ffi::{CStr, CString};
use std::fs::File;
use std::io::{self, Read};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

pub fn cstr(s: impl AsRef<[u8]>) -> io::Result<CString> {
    CString::new(s.as_ref())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "string contains a NUL byte"))
}

pub fn cpath(p: impl AsRef<Path>) -> io::Result<CString> {
    cstr(p.as_ref().as_os_str().as_bytes())
}

fn cvt(r: libc::c_long) -> io::Result<libc::c_long> {
    if r < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(r)
    }
}

/// Adds what was being done to an error.
pub fn ctx<T>(r: io::Result<T>, what: impl FnOnce() -> String) -> io::Result<T> {
    r.map_err(|e| io::Error::new(e.kind(), format!("{}: {}", what(), e)))
}

fn clock_ms(clock: libc::clockid_t) -> f64 {
    let mut t = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    unsafe { libc::clock_gettime(clock, &mut t) };
    t.tv_sec as f64 * 1e3 + t.tv_nsec as f64 / 1e6
}

/// Milliseconds on the monotonic clock.
pub fn mono_ms() -> f64 {
    clock_ms(libc::CLOCK_MONOTONIC)
}

/// Milliseconds since the kernel started, suspend included.
pub fn boot_clock_ms() -> f64 {
    clock_ms(libc::CLOCK_BOOTTIME)
}

/// Milliseconds since the Unix epoch.
pub fn wall_ms() -> u64 {
    clock_ms(libc::CLOCK_REALTIME).max(0.0) as u64
}

pub fn round3(x: f64) -> f64 {
    (x * 1000.0).round() / 1000.0
}

// ---- mounts ----------------------------------------------------------------

pub fn mount(
    src: Option<&str>,
    target: &str,
    fstype: Option<&str>,
    flags: libc::c_ulong,
    data: Option<&str>,
) -> io::Result<()> {
    let src = src.map(cstr).transpose()?;
    let target_c = cstr(target)?;
    let fstype = fstype.map(cstr).transpose()?;
    let data = data.map(cstr).transpose()?;
    let p = |c: &Option<CString>| c.as_ref().map_or(std::ptr::null(), |c| c.as_ptr());
    let r = unsafe {
        libc::mount(p(&src), target_c.as_ptr(), p(&fstype), flags, p(&data) as *const libc::c_void)
    };
    ctx(cvt(r as libc::c_long).map(|_| ()), || format!("mount {target}"))
}

pub fn umount(target: &str, flags: libc::c_int) -> io::Result<()> {
    let t = cstr(target)?;
    cvt(unsafe { libc::umount2(t.as_ptr(), flags) } as libc::c_long).map(|_| ())
}

const FSOPEN_CLOEXEC: libc::c_uint = 1;
const FSMOUNT_CLOEXEC: libc::c_uint = 1;
const FSCONFIG_SET_STRING: libc::c_uint = 1;
const FSCONFIG_CMD_CREATE: libc::c_uint = 6;
const MOVE_MOUNT_F_EMPTY_PATH: libc::c_uint = 0x4;
const MOVE_MOUNT_BENEATH: libc::c_uint = 0x200;

/// What the kernel logged on a filesystem context, e.g. overlayfs saying
/// which option it refused.
fn fs_log(fd: RawFd) -> String {
    let mut out = String::new();
    let mut buf = [0u8; 512];
    loop {
        let n = unsafe { libc::read(fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len()) };
        if n <= 0 {
            break;
        }
        if !out.is_empty() {
            out.push_str("; ");
        }
        out.push_str(String::from_utf8_lossy(&buf[..n as usize]).trim());
    }
    out
}

/// An overlay to mount: lower layers top first, and the upper and work
/// directories.
pub struct Overlay<'a> {
    pub lowers: &'a [String],
    pub upper: &'a str,
    pub work: &'a str,
    /// `index=on`, which makes the kernel refuse an upper or work directory
    /// another overlay still has mounted. Used only to probe.
    pub exclusive: bool,
}

/// Builds an overlay and returns it as a detached mount. `redirect_dir` and
/// `metacopy` are off: with them the upper directory is no longer a
/// complete record of what changed, and `diff` and `export` read the upper.
pub fn overlay(o: &Overlay) -> io::Result<OwnedFd> {
    let fs = cvt(unsafe { libc::syscall(libc::SYS_fsopen, c"overlay".as_ptr(), FSOPEN_CLOEXEC) })?;
    let fs = unsafe { OwnedFd::from_raw_fd(fs as RawFd) };
    let set = |key: &CStr, val: &str| -> io::Result<()> {
        let v = cstr(val)?;
        let r = unsafe {
            libc::syscall(
                libc::SYS_fsconfig,
                fs.as_raw_fd(),
                FSCONFIG_SET_STRING,
                key.as_ptr(),
                v.as_ptr(),
                0,
            )
        };
        cvt(r).map(|_| ()).map_err(|e| {
            let log = fs_log(fs.as_raw_fd());
            io::Error::new(e.kind(), format!("overlay option {}={val}: {e} {log}", key.to_string_lossy()))
        })
    };
    for l in o.lowers {
        set(c"lowerdir+", l)?;
    }
    set(c"upperdir", o.upper)?;
    set(c"workdir", o.work)?;
    set(c"redirect_dir", "off")?;
    set(c"metacopy", "off")?;
    set(c"index", if o.exclusive { "on" } else { "off" })?;
    let r = unsafe {
        libc::syscall(
            libc::SYS_fsconfig,
            fs.as_raw_fd(),
            FSCONFIG_CMD_CREATE,
            std::ptr::null::<libc::c_char>(),
            std::ptr::null::<libc::c_char>(),
            0,
        )
    };
    if r < 0 {
        let e = io::Error::last_os_error();
        let log = fs_log(fs.as_raw_fd());
        // Keep the errno: the in-use probe looks for EBUSY.
        return Err(match e.raw_os_error() {
            Some(code) if log.is_empty() => io::Error::from_raw_os_error(code),
            Some(code) => OsErrorWith::new(code, format!("overlay: {e} ({log})")),
            None => e,
        });
    }
    let m = cvt(unsafe { libc::syscall(libc::SYS_fsmount, fs.as_raw_fd(), FSMOUNT_CLOEXEC, 0) })?;
    Ok(unsafe { OwnedFd::from_raw_fd(m as RawFd) })
}

/// An error that keeps an errno readable through `errno_in` while carrying
/// a longer message.
#[derive(Debug)]
struct OsErrorWith {
    code: i32,
    msg: String,
}

impl OsErrorWith {
    fn new(code: i32, msg: String) -> io::Error {
        io::Error::new(io::Error::from_raw_os_error(code).kind(), OsErrorWith { code, msg })
    }
}

impl std::fmt::Display for OsErrorWith {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.msg)
    }
}

impl std::error::Error for OsErrorWith {}

/// The errno behind an error, whether raw or wrapped by `overlay`.
pub fn errno_in(e: &io::Error) -> i32 {
    if let Some(c) = e.raw_os_error() {
        return c;
    }
    e.get_ref().and_then(|r| r.downcast_ref::<OsErrorWith>()).map_or(0, |w| w.code)
}

/// Attaches a detached mount at `target`. With `beneath`, it goes under the
/// mount that is on top at `target`, so unmounting that one reveals it:
/// a switch with no moment at which `target` shows neither.
pub fn attach(mnt: &OwnedFd, target: &str, beneath: bool) -> io::Result<()> {
    let t = cstr(target)?;
    let flags = MOVE_MOUNT_F_EMPTY_PATH | if beneath { MOVE_MOUNT_BENEATH } else { 0 };
    let r = unsafe {
        libc::syscall(
            libc::SYS_move_mount,
            mnt.as_raw_fd(),
            c"".as_ptr(),
            libc::AT_FDCWD,
            t.as_ptr(),
            flags,
        )
    };
    cvt(r).map(|_| ())
}

// ---- files -----------------------------------------------------------------

pub const RESOLVE_IN_ROOT: u64 = 0x10;

/// `openat2`. With `RESOLVE_IN_ROOT`, `dir` is the root for the whole
/// lookup: absolute symlinks and `..` stay inside it, as under chroot.
pub fn openat2(dir: RawFd, path: &CStr, flags: i32, mode: u32, resolve: u64) -> io::Result<OwnedFd> {
    #[repr(C)]
    struct OpenHow {
        flags: u64,
        mode: u64,
        resolve: u64,
    }
    let how = OpenHow { flags: (flags | libc::O_CLOEXEC) as u64, mode: mode as u64, resolve };
    let r = unsafe {
        libc::syscall(libc::SYS_openat2, dir, path.as_ptr(), &how as *const OpenHow, std::mem::size_of::<OpenHow>())
    };
    cvt(r).map(|fd| unsafe { OwnedFd::from_raw_fd(fd as RawFd) })
}

pub fn openat(dir: RawFd, name: &CStr, flags: i32, mode: u32) -> io::Result<OwnedFd> {
    let r = unsafe { libc::openat(dir, name.as_ptr(), flags | libc::O_CLOEXEC, mode) };
    cvt(r as libc::c_long).map(|fd| unsafe { OwnedFd::from_raw_fd(fd as RawFd) })
}

pub fn fstat(fd: RawFd) -> io::Result<libc::stat> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    cvt(unsafe { libc::fstat(fd, &mut st) } as libc::c_long)?;
    Ok(st)
}

pub fn fstatat(dir: RawFd, name: &CStr) -> io::Result<libc::stat> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    cvt(unsafe { libc::fstatat(dir, name.as_ptr(), &mut st, libc::AT_SYMLINK_NOFOLLOW) } as libc::c_long)?;
    Ok(st)
}

pub fn lstat(path: &Path) -> io::Result<libc::stat> {
    let p = cpath(path)?;
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    cvt(unsafe { libc::lstat(p.as_ptr(), &mut st) } as libc::c_long)?;
    Ok(st)
}

/// The path an fd refers to, as the kernel names it.
pub fn fd_path(fd: RawFd) -> io::Result<String> {
    let p = std::fs::read_link(format!("/proc/self/fd/{fd}"))?;
    Ok(p.to_string_lossy().into_owned())
}

pub fn pipe() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [0 as RawFd; 2];
    cvt(unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) } as libc::c_long)?;
    Ok(unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) })
}

pub fn read_trim(path: impl AsRef<Path>) -> Option<String> {
    let mut s = String::new();
    File::open(path).ok()?.read_to_string(&mut s).ok()?;
    Some(s.trim().to_string())
}

/// `trusted.overlay.opaque` is `y`: the directory hides the one below it.
pub fn is_opaque(path: &Path) -> bool {
    let Ok(p) = cpath(path) else { return false };
    let mut buf = [0u8; 4];
    let n = unsafe {
        libc::lgetxattr(p.as_ptr(), c"trusted.overlay.opaque".as_ptr(), buf.as_mut_ptr() as *mut libc::c_void, buf.len())
    };
    n == 1 && buf[0] == b'y'
}

/// Overlayfs marks a deleted name with a character device 0/0.
pub fn is_whiteout(st: &libc::stat) -> bool {
    st.st_mode & libc::S_IFMT == libc::S_IFCHR && st.st_rdev == 0
}

pub fn is_dir(st: &libc::stat) -> bool {
    st.st_mode & libc::S_IFMT == libc::S_IFDIR
}

/// Standard base64, padding optional. `None` on any other character.
pub fn base64_decode(s: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(s.len() * 3 / 4);
    let (mut acc, mut bits) = (0u32, 0u32);
    for c in s.bytes() {
        let v = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' | b'-' => 62,
            b'/' | b'_' => 63,
            b'=' | b'\n' | b'\r' => continue,
            _ => return None,
        };
        acc = (acc << 6) | v as u32;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
            acc &= (1 << bits) - 1;
        }
    }
    Some(out)
}

pub fn signal_number(name: &str) -> Option<i32> {
    let n = name.trim().to_ascii_uppercase();
    let n = n.strip_prefix("SIG").unwrap_or(&n);
    Some(match n {
        "HUP" => libc::SIGHUP,
        "INT" => libc::SIGINT,
        "QUIT" => libc::SIGQUIT,
        "KILL" => libc::SIGKILL,
        "USR1" => libc::SIGUSR1,
        "USR2" => libc::SIGUSR2,
        "TERM" => libc::SIGTERM,
        "CONT" => libc::SIGCONT,
        "TSTP" => libc::SIGTSTP,
        "WINCH" => libc::SIGWINCH,
        _ => return n.parse().ok(),
    })
}

pub fn signal_name(sig: i32) -> String {
    match sig {
        libc::SIGHUP => "SIGHUP".into(),
        libc::SIGINT => "SIGINT".into(),
        libc::SIGQUIT => "SIGQUIT".into(),
        libc::SIGILL => "SIGILL".into(),
        libc::SIGABRT => "SIGABRT".into(),
        libc::SIGBUS => "SIGBUS".into(),
        libc::SIGFPE => "SIGFPE".into(),
        libc::SIGKILL => "SIGKILL".into(),
        libc::SIGUSR1 => "SIGUSR1".into(),
        libc::SIGSEGV => "SIGSEGV".into(),
        libc::SIGUSR2 => "SIGUSR2".into(),
        libc::SIGPIPE => "SIGPIPE".into(),
        libc::SIGALRM => "SIGALRM".into(),
        libc::SIGTERM => "SIGTERM".into(),
        libc::SIGXCPU => "SIGXCPU".into(),
        libc::SIGSYS => "SIGSYS".into(),
        n => format!("SIG{n}"),
    }
}
