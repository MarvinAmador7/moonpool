//! SPEC §4.4 step 5: restore hooks and generation notices.
//!
//! After identity is fixed (steps 1 to 3) and before the handshake thaws and
//! replies (step 6), a restored VM runs the template's restore hooks and then
//! tells the guest it was cloned. Everything here resolves inside the rootfs
//! (`openat2(RESOLVE_IN_ROOT)` and chroot), never the agent's own filesystem.
//!
//! The hooks (`/etc/moonpool/restore.d/*`) let a long-lived service restart
//! cleanly after a park/wake or a fork. The notice is a file every tool can
//! watch (`/run/moonpool/generation`, rewritten atomically with the new
//! generation) plus an opt-in `SIGUSR2` for processes that register a pidfile.
//!
//! None of this is fatal: a hook that fails, times out or is skipped, and a
//! notice that cannot be written, are logged and reported but the handshake
//! still completes. The hooks are bounded in time so a wedged or malicious
//! hook cannot hold a restore open past the host's handshake timeout (§4.5,
//! 5 s by default): each hook gets `HOOK_TIMEOUT`, and all of them together
//! `HOOKS_TOTAL_BUDGET`, after which the rest are skipped. A hook should kick
//! off its work and return, not block on it; an operator whose hooks need
//! longer raises `handshakeTimeout`.

use crate::files::{self, ROOT};
use crate::{log, sys};
use serde_json::{json, Value};
use std::ffi::{c_void, CString};
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::time::{Duration, Instant};

/// Executable files here run after a restore, in lexical order, each inside
/// the rootfs with the rootfs as `/`.
const HOOK_DIR: &str = "/etc/moonpool/restore.d";
/// The generation notice: a watchable file holding the current generation.
const GEN_DIR_PARTS: &[&str] = &["run", "moonpool"];
const GEN_FILE: &str = "generation";
/// Processes that want a `SIGUSR2` push drop a pidfile here (opt-in).
const SIGNAL_DIR: &str = "/run/moonpool/generation.d";

/// Per-hook wall-clock budget; a hook still running is killed (its whole
/// process group) and recorded as a timeout.
const HOOK_TIMEOUT: Duration = Duration::from_secs(2);
/// Budget for all hooks together; once it is spent the rest are skipped. Kept
/// under the host's default 5 s handshake timeout (SPEC §4.5).
const HOOKS_TOTAL_BUDGET: Duration = Duration::from_secs(3);

/// Caps so a guest cannot stall the handshake by filling a directory.
const MAX_DIR_ENTRIES: usize = 4096;
const MAX_PIDFILE_BYTES: u64 = 64;

/// Runs step 5. `is_restore` is false on a plain first boot (generation 0, no
/// fork), when there is nothing to restart: the generation file is still
/// written so a tool has a baseline to watch, but no hooks run and no signals
/// are sent. Returns a summary for the handshake reply; never errors.
pub fn run(generation: u64, is_restore: bool) -> Value {
    let hooks = if is_restore {
        run_hooks(generation)
    } else {
        HookReport::default()
    };
    let generation_file = match write_generation(generation) {
        Ok(()) => true,
        Err(e) => {
            log(&format!("restore: cannot write the generation file: {e}"));
            false
        }
    };
    let signaled = if is_restore { signal_registered() } else { 0 };
    json!({
        "hooks": {
            "ran": hooks.ran,
            "failed": hooks.failed,
            "timedOut": hooks.timed_out,
            "skipped": hooks.skipped,
        },
        "generationFile": generation_file,
        "signaled": signaled,
    })
}

#[derive(Default)]
struct HookReport {
    ran: usize,
    failed: Vec<String>,
    timed_out: Vec<String>,
    skipped: usize,
}

/// Discovers and runs the hooks under a shared deadline.
fn run_hooks(generation: u64) -> HookReport {
    let mut report = HookReport::default();
    let names = match discover_hooks() {
        Ok(n) => n,
        Err(e) => {
            log(&format!("restore: cannot read {HOOK_DIR}: {e}"));
            return report;
        }
    };
    let overall = Instant::now() + HOOKS_TOTAL_BUDGET;
    let mut names = names.into_iter();
    for name in names.by_ref() {
        let now = Instant::now();
        if now >= overall {
            report.skipped += 1;
            report.skipped += names.len();
            break;
        }
        // Each hook gets the per-hook timeout, or whatever is left of the
        // shared budget, whichever is sooner.
        let timeout_ms = (overall - now)
            .min(HOOK_TIMEOUT)
            .as_millis()
            .clamp(1, u64::MAX as u128) as u64;
        let shown = String::from_utf8_lossy(&name).into_owned();
        report.ran += 1;
        match run_hook(&name, generation, timeout_ms) {
            HookOutcome::Ok => {}
            HookOutcome::Failed(why) => {
                log(&format!("restore: hook {shown} failed: {why}"));
                report.failed.push(shown);
            }
            HookOutcome::TimedOut => {
                log(&format!(
                    "restore: hook {shown} timed out after {} s and was killed",
                    HOOK_TIMEOUT.as_secs()
                ));
                report.timed_out.push(shown);
            }
        }
    }
    report
}

enum HookOutcome {
    Ok,
    Failed(String),
    TimedOut,
}

/// Runs one hook with the rootfs as `/`, bounded by `timeout_ms`, and returns
/// its outcome.
///
/// The agent runs a global reaper (`waitpid(-1)` on blocked `SIGCHLD`, see
/// `main::start_reaper`), so it cannot learn a direct child's exit status by
/// waiting on it. As `exec.rs` does, a shielded intermediate reports the
/// status instead: the agent forks it, it forks the hook (its own child, out
/// of the agent reaper's reach), waits for it with the timeout, and writes the
/// result down a pipe before exiting. The hook runs in a new session (so its
/// whole group can be killed on timeout), with the rootfs as `/` (chroot) and
/// stdio on `/dev/null`, so nothing it writes can reach the framed protocol; a
/// hook that wants a record writes its own log in the guest.
fn run_hook(name: &[u8], generation: u64, timeout_ms: u64) -> HookOutcome {
    // Everything the forked children touch is built here; past the fork they
    // use only these and bare system calls (the agent is multi-threaded).
    let mut path_bytes = Vec::with_capacity(HOOK_DIR.len() + 1 + name.len());
    path_bytes.extend_from_slice(HOOK_DIR.as_bytes());
    path_bytes.push(b'/');
    path_bytes.extend_from_slice(name);
    let (Ok(path), Ok(root_c)) = (CString::new(path_bytes), CString::new(ROOT)) else {
        return HookOutcome::Failed("the hook path is not valid".into());
    };
    // A clean environment: a default PATH plus the new generation.
    let path_env = c"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    let gen_env = match CString::new(format!("MOONPOOL_GENERATION={generation}")) {
        Ok(c) => c,
        Err(_) => return HookOutcome::Failed("the generation is not valid".into()),
    };
    let argv = [path.as_ptr(), std::ptr::null()];
    let envp = [path_env.as_ptr(), gen_env.as_ptr(), std::ptr::null()];

    let devnull = match sys::openat(libc::AT_FDCWD, c"/dev/null", libc::O_RDWR, 0) {
        Ok(f) => f,
        Err(e) => return HookOutcome::Failed(format!("cannot open /dev/null: {e}")),
    };
    let (r, w) = match sys::pipe() {
        Ok(p) => p,
        Err(e) => return HookOutcome::Failed(format!("cannot make a pipe: {e}")),
    };
    let (rfd, wfd, nullfd) = (r.as_raw_fd(), w.as_raw_fd(), devnull.as_raw_fd());

    let pid = unsafe { libc::fork() };
    if pid == 0 {
        unsafe {
            hook_runner(
                rfd,
                wfd,
                nullfd,
                root_c.as_ptr(),
                path.as_ptr(),
                argv.as_ptr(),
                envp.as_ptr(),
                timeout_ms,
            )
        };
    }
    // The agent keeps only the read end; the intermediate holds the write end.
    drop(w);
    if pid < 0 {
        return HookOutcome::Failed("cannot fork the hook runner".into());
    }
    let mut rf = File::from(r);
    // A backstop in case the intermediate itself wedges; it should report
    // within the timeout and exit well inside this.
    let mut pfd = libc::pollfd {
        fd: rf.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    let backstop = (timeout_ms + 2000).min(i32::MAX as u64) as i32;
    if unsafe { libc::poll(&mut pfd, 1, backstop) } <= 0 {
        return HookOutcome::Failed("the hook runner did not report in time".into());
    }
    let mut report = [0u8; 5];
    match rf.read(&mut report) {
        Ok(5) => interpret(report),
        _ => HookOutcome::Failed("the hook runner reported nothing".into()),
    }
}

/// The shielded intermediate, in the first fork's child. Only bare system
/// calls from here: the agent is multi-threaded and a lock may have been held
/// at the fork. Never returns.
#[allow(clippy::too_many_arguments)]
unsafe fn hook_runner(
    rfd: RawFd,
    wfd: RawFd,
    nullfd: RawFd,
    root: *const libc::c_char,
    path: *const libc::c_char,
    argv: *const *const libc::c_char,
    envp: *const *const libc::c_char,
    timeout_ms: u64,
) -> ! {
    libc::close(rfd);
    let hook = libc::fork();
    if hook == 0 {
        // The hook itself. A new session so the whole group can be killed.
        libc::setsid();
        if libc::chroot(root) < 0 || libc::chdir(c"/".as_ptr()) < 0 {
            libc::_exit(127);
        }
        libc::dup2(nullfd, 0);
        libc::dup2(nullfd, 1);
        libc::dup2(nullfd, 2);
        libc::execve(path, argv, envp);
        libc::_exit(127);
    }
    if hook < 0 {
        report_status(wfd, 3, 0);
        libc::_exit(0);
    }
    // clock_gettime only: no allocation, safe after the fork.
    let deadline_ms = sys::mono_ms() + timeout_ms as f64;
    loop {
        let mut st: libc::c_int = 0;
        if libc::waitpid(hook, &mut st, libc::WNOHANG) == hook {
            report_status(wfd, 1, st);
            libc::_exit(0);
        }
        if sys::mono_ms() >= deadline_ms {
            // The whole process group, since the hook is a session leader.
            libc::kill(-hook, libc::SIGKILL);
            libc::waitpid(hook, &mut st, 0);
            report_status(wfd, 2, 0);
            libc::_exit(0);
        }
        let ts = libc::timespec {
            tv_sec: 0,
            tv_nsec: 20_000_000,
        };
        libc::nanosleep(&ts, std::ptr::null_mut());
    }
}

/// Writes the 5-byte result (`tag`, then the raw wait status) to the pipe.
unsafe fn report_status(wfd: RawFd, tag: u8, status: libc::c_int) {
    let mut buf = [0u8; 5];
    buf[0] = tag;
    buf[1..].copy_from_slice(&status.to_ne_bytes());
    libc::write(wfd, buf.as_ptr() as *const c_void, buf.len());
}

/// Turns the intermediate's report into an outcome. `tag` 1 carries a raw
/// wait status, 2 is a timeout, 3 is a hook that could not be forked.
fn interpret(report: [u8; 5]) -> HookOutcome {
    let status = libc::c_int::from_ne_bytes([report[1], report[2], report[3], report[4]]);
    match report[0] {
        1 if libc::WIFEXITED(status) => {
            let code = libc::WEXITSTATUS(status);
            if code == 0 {
                HookOutcome::Ok
            } else {
                HookOutcome::Failed(format!("exited with status {code}"))
            }
        }
        1 if libc::WIFSIGNALED(status) => HookOutcome::Failed(format!(
            "killed by {}",
            sys::signal_name(libc::WTERMSIG(status))
        )),
        1 => HookOutcome::Failed("exited abnormally".into()),
        2 => HookOutcome::TimedOut,
        _ => HookOutcome::Failed("the hook could not be started".into()),
    }
}

/// Executable regular files in the hook directory, lexically sorted by their
/// raw bytes. Directories, symlinks and non-executable files are skipped. A
/// missing directory is no hooks, not an error.
fn discover_hooks() -> io::Result<Vec<Vec<u8>>> {
    let root = files::root_fd()?;
    let dir = match files::open_in(
        root.as_raw_fd(),
        HOOK_DIR,
        libc::O_RDONLY | libc::O_DIRECTORY,
    ) {
        Ok(d) => d,
        Err(e) if e.raw_os_error() == Some(libc::ENOENT) => return Ok(Vec::new()),
        Err(e) => return Err(e),
    };
    let mut names = Vec::new();
    for name in list_dir(dir.as_raw_fd())? {
        let Ok(nc) = CString::new(name.clone()) else {
            continue;
        };
        // AT_SYMLINK_NOFOLLOW: a symlink stats as a link, not a regular file,
        // so it is skipped rather than followed.
        if let Ok(st) = sys::fstatat(dir.as_raw_fd(), &nc) {
            if is_executable_regular(st.st_mode) {
                names.push(name);
            }
        }
    }
    names.sort();
    Ok(names)
}

fn is_executable_regular(mode: libc::mode_t) -> bool {
    mode & libc::S_IFMT == libc::S_IFREG && mode & 0o111 != 0
}

/// Entry names in the directory `fd`, up to `MAX_DIR_ENTRIES`, via
/// `getdents64`. `.` and `..` are left out.
fn list_dir(fd: RawFd) -> io::Result<Vec<Vec<u8>>> {
    let mut buf = vec![0u8; 32 * 1024];
    let mut out = Vec::new();
    loop {
        let n = unsafe {
            libc::syscall(
                libc::SYS_getdents64,
                fd,
                buf.as_mut_ptr() as *mut libc::c_void,
                buf.len(),
            )
        };
        if n < 0 {
            return Err(io::Error::last_os_error());
        }
        if n == 0 {
            break;
        }
        for name in parse_dents(&buf[..n as usize]) {
            out.push(name);
            if out.len() >= MAX_DIR_ENTRIES {
                return Ok(out);
            }
        }
    }
    Ok(out)
}

/// Pulls the names out of a `getdents64` buffer. Each `linux_dirent64` is
/// `d_ino` (8), `d_off` (8), `d_reclen` (2), `d_type` (1), then a
/// NUL-terminated `d_name`.
fn parse_dents(buf: &[u8]) -> Vec<Vec<u8>> {
    let mut out = Vec::new();
    let mut off = 0usize;
    while off + 19 <= buf.len() {
        let reclen = u16::from_ne_bytes([buf[off + 16], buf[off + 17]]) as usize;
        if reclen < 19 || off + reclen > buf.len() {
            break;
        }
        let name = &buf[off + 19..off + reclen];
        let name = match name.iter().position(|&b| b == 0) {
            Some(end) => &name[..end],
            None => name,
        };
        if !name.is_empty() && name != b"." && name != b".." {
            out.push(name.to_vec());
        }
        off += reclen;
    }
    out
}

/// Writes `/run/moonpool/generation` atomically: a temp file, then a rename.
fn write_generation(generation: u64) -> io::Result<()> {
    let root = files::root_fd()?;
    let dir = files::ensure_dir(root.as_raw_fd(), GEN_DIR_PARTS)?;
    let tmp = c".generation.mp";
    let fd = sys::openat(
        dir.as_raw_fd(),
        tmp,
        libc::O_WRONLY | libc::O_CREAT | libc::O_TRUNC | libc::O_NOFOLLOW,
        0o644,
    )?;
    if let Err(e) = File::from(fd).write_all(format!("{generation}\n").as_bytes()) {
        unsafe { libc::unlinkat(dir.as_raw_fd(), tmp.as_ptr(), 0) };
        return Err(e);
    }
    let final_c = sys::cstr(GEN_FILE)?;
    if unsafe {
        libc::renameat(
            dir.as_raw_fd(),
            tmp.as_ptr(),
            dir.as_raw_fd(),
            final_c.as_ptr(),
        )
    } < 0
    {
        let e = io::Error::last_os_error();
        unsafe { libc::unlinkat(dir.as_raw_fd(), tmp.as_ptr(), 0) };
        return Err(e);
    }
    Ok(())
}

/// Sends `SIGUSR2` to every process that registered a valid pidfile under
/// `SIGNAL_DIR`. A pid is signalled only when `/proc/<pid>/status` shows it is
/// a live thread-group leader other than the agent (pid 1), so a stale, dead
/// or bare-thread pid is ignored and the agent never signals itself. kill()
/// is confined to the agent's PID namespace, which holds only guest
/// processes, so a signal can never reach the host.
///
/// Only processes in the agent's root PID namespace are reachable this way:
/// services started by a restore hook, or the guest's own daemons. A tool
/// running inside an `exec.start` PID namespace has a pid the agent cannot
/// address, so it watches the generation file instead.
fn signal_registered() -> usize {
    let Ok(root) = files::root_fd() else {
        return 0;
    };
    let Ok(dir) = files::open_in(
        root.as_raw_fd(),
        SIGNAL_DIR,
        libc::O_RDONLY | libc::O_DIRECTORY,
    ) else {
        return 0;
    };
    let Ok(names) = list_dir(dir.as_raw_fd()) else {
        return 0;
    };
    let mut count = 0;
    for name in names {
        let Ok(nc) = CString::new(name) else { continue };
        let Ok(fd) = sys::openat(dir.as_raw_fd(), &nc, libc::O_RDONLY | libc::O_NOFOLLOW, 0) else {
            continue;
        };
        let Ok(st) = sys::fstat(fd.as_raw_fd()) else {
            continue;
        };
        if st.st_mode & libc::S_IFMT != libc::S_IFREG {
            continue;
        }
        let mut buf = Vec::new();
        if File::from(fd)
            .take(MAX_PIDFILE_BYTES)
            .read_to_end(&mut buf)
            .is_err()
        {
            continue;
        }
        if let Some(pid) = parse_pid(&buf) {
            if is_signalable(pid) && unsafe { libc::kill(pid, libc::SIGUSR2) } == 0 {
                count += 1;
            }
        }
    }
    count
}

/// A pid from a pidfile: a positive integer above 1 (never the agent, pid 1).
fn parse_pid(content: &[u8]) -> Option<libc::pid_t> {
    let n: i64 = std::str::from_utf8(content).ok()?.trim().parse().ok()?;
    if n > 1 && n <= libc::pid_t::MAX as i64 {
        Some(n as libc::pid_t)
    } else {
        None
    }
}

/// True when `pid` is a live thread-group leader that is not the agent.
fn is_signalable(pid: libc::pid_t) -> bool {
    match std::fs::read_to_string(format!("/proc/{pid}/status")) {
        Ok(status) => parse_tgid(&status) == Some(pid) && pid > 1,
        Err(_) => false,
    }
}

/// The `Tgid:` field of a `/proc/<pid>/status`.
fn parse_tgid(status: &str) -> Option<libc::pid_t> {
    status
        .lines()
        .find_map(|l| l.strip_prefix("Tgid:")?.trim().parse().ok())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dent(ino: u64, d_type: u8, name: &[u8]) -> Vec<u8> {
        // d_ino, d_off, d_reclen, d_type, d_name\0, padded to 8 bytes.
        let base = 19 + name.len() + 1;
        let reclen = base.div_ceil(8) * 8;
        let mut e = Vec::with_capacity(reclen);
        e.extend_from_slice(&ino.to_ne_bytes());
        e.extend_from_slice(&0i64.to_ne_bytes());
        e.extend_from_slice(&(reclen as u16).to_ne_bytes());
        e.push(d_type);
        e.extend_from_slice(name);
        e.resize(reclen, 0);
        e
    }

    #[test]
    fn parse_dents_reads_names_and_drops_dot_entries() {
        let mut buf = Vec::new();
        buf.extend(dent(1, libc::DT_DIR, b"."));
        buf.extend(dent(2, libc::DT_DIR, b".."));
        buf.extend(dent(3, libc::DT_REG, b"10-first"));
        buf.extend(dent(4, libc::DT_REG, b"20-second"));
        let names = parse_dents(&buf);
        assert_eq!(names, vec![b"10-first".to_vec(), b"20-second".to_vec()]);
    }

    #[test]
    fn parse_dents_stops_on_a_truncated_record() {
        let mut buf = dent(3, libc::DT_REG, b"ok");
        // A second header whose d_reclen claims 48 bytes though only the
        // 19-byte header follows: the parser must stop, not read past the end.
        buf.extend_from_slice(&3u64.to_ne_bytes()); // d_ino
        buf.extend_from_slice(&0i64.to_ne_bytes()); // d_off
        buf.extend_from_slice(&48u16.to_ne_bytes()); // d_reclen, past the buffer
        buf.push(libc::DT_REG); // d_type, name truncated
        assert_eq!(parse_dents(&buf), vec![b"ok".to_vec()]);
    }

    #[test]
    fn hooks_sort_lexically_by_bytes() {
        let mut names = vec![
            b"50-z".to_vec(),
            b"10-a".to_vec(),
            b"20-b".to_vec(),
            b"10-A".to_vec(),
        ];
        names.sort();
        assert_eq!(
            names,
            vec![
                b"10-A".to_vec(),
                b"10-a".to_vec(),
                b"20-b".to_vec(),
                b"50-z".to_vec(),
            ]
        );
    }

    #[test]
    fn only_executable_regular_files_are_hooks() {
        assert!(is_executable_regular(libc::S_IFREG | 0o755));
        assert!(is_executable_regular(libc::S_IFREG | 0o700));
        assert!(is_executable_regular(libc::S_IFREG | 0o111));
        // Not executable.
        assert!(!is_executable_regular(libc::S_IFREG | 0o644));
        // A directory, a symlink, a device: never a hook.
        assert!(!is_executable_regular(libc::S_IFDIR | 0o755));
        assert!(!is_executable_regular(libc::S_IFLNK | 0o777));
        assert!(!is_executable_regular(libc::S_IFCHR | 0o755));
    }

    #[test]
    fn pids_are_parsed_and_the_agent_and_junk_are_rejected() {
        assert_eq!(parse_pid(b"1234\n"), Some(1234));
        assert_eq!(parse_pid(b"  42  "), Some(42));
        // The agent (pid 1), pid 0 and negatives are never signalled.
        assert_eq!(parse_pid(b"1"), None);
        assert_eq!(parse_pid(b"0"), None);
        assert_eq!(parse_pid(b"-5"), None);
        // Not a number.
        assert_eq!(parse_pid(b""), None);
        assert_eq!(parse_pid(b"12x"), None);
        assert_eq!(parse_pid(b"99999999999999999999"), None);
    }

    #[test]
    fn tgid_is_read_from_status() {
        let status = "Name:\tsh\nUmask:\t0022\nState:\tS\nTgid:\t4210\nPid:\t4211\n";
        assert_eq!(parse_tgid(status), Some(4210));
        assert_eq!(parse_tgid("Name:\tx\n"), None);
    }
}
