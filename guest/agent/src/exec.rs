//! `exec.start`: one command inside the rootfs.
//!
//! Each exec gets a new mount namespace, a new PID namespace and its own
//! cgroup, in one `clone3`. The first process in there is a copy of the
//! agent that only makes system calls: it finishes the mounts, enters the
//! rootfs, forks the command and stays as that namespace's init, reaping
//! and forwarding signals until the command exits. When it exits, the
//! kernel kills whatever else the command left in the namespace.
//!
//! Between `clone3` and `execve` the child must not allocate or take a
//! lock: the agent is multi-threaded, and another thread may have held the
//! allocator's lock, or libc's thread-list lock, at the clone. So the child
//! uses only what `Setup` holds, built before the clone, and only libc
//! functions that are bare system calls.

use crate::cgroup::Cgroup;
use crate::conn::{self, Conn, Fail, Writer, R};
use crate::files::ROOT;
use crate::sys;
use crate::user::{self, User};
use crate::ws::{self, ExecView};
use moonpool_proto::frame::FrameType;
use moonpool_proto::msg::{self, Cost, ExecStart, ExitEvent, SignalSpec, StreamBytes};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::ffi::CString;
use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

static SEQ: AtomicU64 = AtomicU64::new(1);
static RUNNING: AtomicU64 = AtomicU64::new(0);

/// Execs running now, for `stats`.
pub fn running() -> u64 {
    RUNNING.load(Ordering::Relaxed)
}

const CLONE_INTO_CGROUP: u64 = 0x2_0000_0000;
const TIOCGPTPEER: libc::c_ulong = 0x5441;
const TIOCSPTLCK: libc::c_ulong = 0x4004_5431;
pub const BOOT_ID: &str = "/run/mp/boot_id";

const DEFAULT_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

/// Everything the child uses, allocated before the clone.
struct Setup {
    root: CString,
    proc_at: CString,
    /// A fresh `boot_id` to bind over the new `/proc`'s, after a restore.
    boot_id: Option<(CString, CString)>,
    /// The workspace path under `ROOT`, and the branch's snapshot to bind there.
    branch: Option<(CString, CString)>,
    cwd: CString,
    argv: Vec<*const libc::c_char>,
    envp: Vec<*const libc::c_char>,
    /// Paths to try for `argv[0]`, in `PATH` order.
    candidates: Vec<CString>,
    uid: libc::uid_t,
    gid: libc::gid_t,
    groups: Vec<libc::gid_t>,
    stdio: [RawFd; 3],
    tty: bool,
    err_w: RawFd,
    status_w: RawFd,
    // Owners of the pointers in argv and envp.
    _strings: Vec<CString>,
}

/// Where in the child a failure happened; sent up the error pipe with errno.
#[derive(Clone, Copy)]
#[repr(u8)]
enum Stage {
    Mounts = 1,
    Branch,
    Proc,
    EnterRoot,
    Fork,
    Session,
    User,
    Cwd,
    Exec,
}

unsafe fn die(s: &Setup, stage: Stage) -> ! {
    let e = *libc::__errno_location();
    let mut msg = [0u8; 5];
    msg[0] = stage as u8;
    msg[1..].copy_from_slice(&e.to_le_bytes());
    libc::write(s.err_w, msg.as_ptr() as *const libc::c_void, msg.len());
    libc::_exit(126)
}

/// The command's pid inside the namespace, for the init's signal handler.
static PAYLOAD: AtomicI32 = AtomicI32::new(0);

extern "C" fn forward(sig: libc::c_int) {
    let pid = PAYLOAD.load(Ordering::Relaxed);
    if pid > 0 {
        unsafe {
            // To its process group, as a terminal would; to the process
            // alone if it has not become a group leader yet.
            if libc::kill(-pid, sig) < 0 {
                libc::kill(pid, sig);
            }
        }
    }
}

const FORWARDED: [libc::c_int; 9] = [
    libc::SIGHUP,
    libc::SIGINT,
    libc::SIGQUIT,
    libc::SIGTERM,
    libc::SIGUSR1,
    libc::SIGUSR2,
    libc::SIGCONT,
    libc::SIGTSTP,
    libc::SIGWINCH,
];

/// PID 1 of the new namespaces. Only system calls from here on.
unsafe fn child(s: &Setup) -> ! {
    let mut none: libc::sigset_t = std::mem::zeroed();
    libc::sigemptyset(&mut none);
    libc::sigprocmask(libc::SIG_SETMASK, &none, std::ptr::null_mut());

    // Copies of the agent's shared mounts start as their peers. Make them
    // slaves: head switches arrive here, nothing done here leaves.
    if libc::mount(
        std::ptr::null(),
        c"/".as_ptr(),
        std::ptr::null(),
        libc::MS_REC | libc::MS_SLAVE,
        std::ptr::null(),
    ) < 0
    {
        die(s, Stage::Mounts);
    }
    if let Some((src, at)) = &s.branch {
        // Take the head and its hub off the workspace path, then put the
        // branch there, cut off from the agent's later mounts and unmounts.
        libc::umount2(at.as_ptr(), libc::MNT_DETACH);
        libc::umount2(at.as_ptr(), libc::MNT_DETACH);
        if libc::mount(
            src.as_ptr(),
            at.as_ptr(),
            std::ptr::null(),
            libc::MS_BIND,
            std::ptr::null(),
        ) < 0
            || libc::mount(
                std::ptr::null(),
                at.as_ptr(),
                std::ptr::null(),
                libc::MS_PRIVATE,
                std::ptr::null(),
            ) < 0
        {
            die(s, Stage::Branch);
        }
    }
    let flags = libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC;
    if libc::mount(
        c"proc".as_ptr(),
        s.proc_at.as_ptr(),
        c"proc".as_ptr(),
        flags,
        std::ptr::null(),
    ) < 0
    {
        die(s, Stage::Proc);
    }
    if let Some((src, at)) = &s.boot_id {
        libc::mount(
            src.as_ptr(),
            at.as_ptr(),
            std::ptr::null(),
            libc::MS_BIND,
            std::ptr::null(),
        );
    }
    // The agent's root is the initramfs, which pivot_root refuses; moving
    // the rootfs over `/` and chrooting into it is what switch_root does.
    if libc::chdir(s.root.as_ptr()) < 0
        || libc::mount(
            c".".as_ptr(),
            c"/".as_ptr(),
            std::ptr::null(),
            libc::MS_MOVE,
            std::ptr::null(),
        ) < 0
        || libc::chroot(c".".as_ptr()) < 0
        || libc::chdir(c"/".as_ptr()) < 0
    {
        die(s, Stage::EnterRoot);
    }

    let pid = libc::syscall(
        libc::SYS_clone,
        libc::SIGCHLD as libc::c_ulong,
        0usize,
        0usize,
        0usize,
        0usize,
    ) as libc::pid_t;
    if pid < 0 {
        die(s, Stage::Fork);
    }
    if pid == 0 {
        payload(s);
    }

    // The namespace's init.
    PAYLOAD.store(pid, Ordering::Relaxed);
    let mut act: libc::sigaction = std::mem::zeroed();
    act.sa_sigaction = forward as extern "C" fn(libc::c_int) as usize;
    act.sa_flags = libc::SA_RESTART;
    for sig in FORWARDED {
        libc::sigaction(sig, &act, std::ptr::null_mut());
    }
    // Keep only the status pipe: holding the output pipes or the error
    // pipe open would hide the command's end of stream from the agent.
    if s.status_w != 3 {
        libc::dup2(s.status_w, 3);
    }
    libc::syscall(libc::SYS_close_range, 4u32, u32::MAX, 0u32);
    for fd in 0..3 {
        libc::close(fd);
    }
    loop {
        let mut status: libc::c_int = 0;
        let r = libc::waitpid(-1, &mut status, 0);
        if r == pid {
            libc::write(3, &status as *const libc::c_int as *const libc::c_void, 4);
            libc::_exit(0);
        }
        if r < 0 && *libc::__errno_location() == libc::ECHILD {
            libc::_exit(1);
        }
    }
}

unsafe fn payload(s: &Setup) -> ! {
    libc::setsid();
    for (i, fd) in s.stdio.iter().enumerate() {
        if libc::dup2(*fd, i as RawFd) < 0 {
            die(s, Stage::Session);
        }
    }
    if s.tty && libc::ioctl(0, libc::TIOCSCTTY as _, 0) < 0 {
        die(s, Stage::Session);
    }
    // Everything but stdio closes at exec, the error pipe included: its
    // closing is how the agent knows the exec happened.
    libc::syscall(
        libc::SYS_close_range,
        3u32,
        u32::MAX,
        4u32, /* CLOSE_RANGE_CLOEXEC */
    );
    // Rust ignores SIGPIPE; the command must not inherit that.
    libc::signal(libc::SIGPIPE, libc::SIG_DFL);
    // Raw system calls, not libc's wrappers: musl's set*id take the
    // thread-list lock to change every thread, and another agent thread may
    // have held that lock at the clone. It would never be released here.
    if libc::syscall(libc::SYS_setgroups, s.groups.len(), s.groups.as_ptr()) < 0
        || libc::syscall(libc::SYS_setresgid, s.gid, s.gid, s.gid) < 0
        || libc::syscall(libc::SYS_setresuid, s.uid, s.uid, s.uid) < 0
    {
        die(s, Stage::User);
    }
    // As the user, so a directory it may not enter is refused.
    if libc::chdir(s.cwd.as_ptr()) < 0 {
        die(s, Stage::Cwd);
    }
    let mut last = libc::ENOENT;
    for c in &s.candidates {
        libc::execve(c.as_ptr(), s.argv.as_ptr(), s.envp.as_ptr());
        let e = *libc::__errno_location();
        // Keep the most telling error: "not executable" over "not here".
        if e != libc::ENOENT && e != libc::ENOTDIR {
            last = e;
        }
    }
    *libc::__errno_location() = last;
    die(s, Stage::Exec)
}

fn open_pty(cols: u16, rows: u16, user: &User) -> std::io::Result<(OwnedFd, OwnedFd)> {
    let master = sys::openat(
        libc::AT_FDCWD,
        c"/dev/ptmx",
        libc::O_RDWR | libc::O_NOCTTY,
        0,
    )?;
    let unlock: libc::c_int = 0;
    unsafe {
        if libc::ioctl(master.as_raw_fd(), TIOCSPTLCK as _, &unlock) < 0 {
            return Err(std::io::Error::last_os_error());
        }
        let slave = libc::ioctl(
            master.as_raw_fd(),
            TIOCGPTPEER as _,
            libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC,
        );
        if slave < 0 {
            return Err(std::io::Error::last_os_error());
        }
        let slave = OwnedFd::from_raw_fd(slave);
        let size = libc::winsize {
            ws_row: rows,
            ws_col: cols,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        libc::ioctl(master.as_raw_fd(), libc::TIOCSWINSZ as _, &size);
        libc::fchown(slave.as_raw_fd(), user.uid, user.gid);
        Ok((master, slave))
    }
}

/// Reads one output stream to its end and forwards it, up to `cap` bytes.
/// Returns what the process wrote and how much of that was cut.
fn pump(fd: OwnedFd, ty: FrameType, w: Writer, cap: u64) -> (u64, u64) {
    let mut f = File::from(fd);
    let mut buf = vec![0u8; 64 * 1024];
    let (mut total, mut sent, mut dead) = (0u64, 0u64, false);
    loop {
        let n = match f.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            // EIO: the last holder of a pty's slave side closed it.
            Err(_) => break,
        };
        total += n as u64;
        let allowed = if cap == 0 {
            n
        } else {
            (cap.saturating_sub(sent) as usize).min(n)
        };
        // Past the cap, or with the host gone, keep reading so the process
        // is not blocked on a full pipe; it is counted, not sent.
        if allowed > 0 && !dead {
            if conn::send(&w, ty, &buf[..allowed]).is_ok() {
                sent += allowed as u64;
            } else {
                dead = true;
            }
        }
    }
    (total, total - sent)
}

fn stage_message(stage: u8, errno: i32, p: &ExecStart, cwd: &str, user: &User) -> String {
    let e = std::io::Error::from_raw_os_error(errno);
    let arg0 = p.argv.first().map(String::as_str).unwrap_or("");
    match stage {
        x if x == Stage::Exec as u8 && errno == libc::ENOENT => format!(
            "'{arg0}' was not found in the guest{}. Check the name, or give a full path",
            if arg0.contains('/') {
                String::new()
            } else {
                format!(
                    " (looked in PATH={})",
                    p.env
                        .get("PATH")
                        .map(String::as_str)
                        .unwrap_or(DEFAULT_PATH)
                )
            }
        ),
        x if x == Stage::Exec as u8 => format!("cannot execute '{arg0}' as {}: {e}", user.name),
        x if x == Stage::Cwd as u8 => format!("cannot enter cwd '{cwd}' as {}: {e}", user.name),
        x if x == Stage::User as u8 => {
            format!("cannot switch to uid {} gid {}: {e}", user.uid, user.gid)
        }
        x if x == Stage::Branch as u8 => format!("cannot mount the branch for this exec: {e}"),
        x if x == Stage::Proc as u8 => format!(
            "cannot mount /proc in the rootfs (does the image have a /proc directory?): {e}"
        ),
        x if x == Stage::EnterRoot as u8 => format!("cannot enter the rootfs: {e}"),
        _ => format!("exec setup failed at step {stage}: {e}"),
    }
}

/// Turns a branch's `cpusEach` (a number of vCPUs, fractional allowed) into a
/// cgroup `cpu.max` pair `(quota, period)` in microseconds, over a 100 ms
/// period: the exec may run `cpusEach × period` out of every period. The
/// quota is floored at the kernel's 1 ms minimum, and not capped to the VM's
/// vCPU count — a value at or above the online CPUs simply never throttles.
fn cpu_bandwidth(cpus: f64) -> (u64, u64) {
    const PERIOD_US: f64 = 100_000.0;
    let quota = (cpus * PERIOD_US).round().clamp(1_000.0, u64::MAX as f64) as u64;
    (quota, PERIOD_US as u64)
}

/// Handles one `exec.start` to its exit event. The connection is the
/// exec's from here on.
pub fn start(conn: &mut Conn, id: &Value, p: ExecStart, t0: f64) -> R<()> {
    if p.argv.is_empty() || p.argv[0].is_empty() {
        return Err(Fail::bad(
            "exec.start needs 'argv', a non-empty array of strings, e.g. [\"bun\", \"test\"]",
        ));
    }
    let user = user::resolve(p.user.as_deref())?;
    let view: Option<ExecView> = match (&p.ws, &p.branch) {
        (Some(w), b) => Some(ws::exec_view(w, b.as_ref())?),
        (None, Some(_)) => {
            return Err(Fail::bad(
                "'branch' needs 'ws': the workspace the branch belongs to",
            ))
        }
        (None, None) => None,
    };
    let tty = p.tty.and_then(|t| t.size());

    let mut env: BTreeMap<String, String> = BTreeMap::new();
    env.insert("PATH".into(), DEFAULT_PATH.into());
    env.insert("HOME".into(), user.home.clone());
    env.insert("USER".into(), user.name.clone());
    env.insert("LOGNAME".into(), user.name.clone());
    env.insert("SHELL".into(), user.shell.clone());
    if tty.is_some() {
        env.insert("TERM".into(), "xterm-256color".into());
    }
    for (k, v) in &p.env {
        if k.is_empty() || k.contains('=') {
            return Err(Fail::bad(format!("env name '{k}' is not valid")));
        }
        env.insert(k.clone(), v.clone());
    }
    let cwd = match (&p.cwd, &view) {
        (Some(c), _) if c.starts_with('/') => c.clone(),
        (Some(c), Some(v)) => format!("{}/{c}", v.path),
        (Some(c), None) => {
            return Err(Fail::bad(format!(
                "cwd '{c}' must be absolute, or relative to a workspace given in 'ws'"
            )))
        }
        (None, Some(v)) => v.path.clone(),
        (None, None) => {
            if std::fs::metadata(format!("{ROOT}{}", user.home)).is_ok_and(|m| m.is_dir()) {
                user.home.clone()
            } else {
                "/".into()
            }
        }
    };

    // Build everything the child needs.
    let mut strings: Vec<CString> = Vec::new();
    let mut argv: Vec<*const libc::c_char> = Vec::new();
    for a in &p.argv {
        let c = sys::cstr(a).map_err(|_| Fail::bad("argv contains a NUL byte"))?;
        argv.push(c.as_ptr());
        strings.push(c);
    }
    argv.push(std::ptr::null());
    let mut envp: Vec<*const libc::c_char> = Vec::new();
    for (k, v) in &env {
        let c = sys::cstr(format!("{k}={v}"))
            .map_err(|_| Fail::bad(format!("env {k} contains a NUL byte")))?;
        envp.push(c.as_ptr());
        strings.push(c);
    }
    envp.push(std::ptr::null());
    let mut candidates = Vec::new();
    if p.argv[0].contains('/') {
        candidates.push(sys::cstr(&p.argv[0])?);
    } else {
        for dir in env["PATH"].split(':').filter(|d| !d.is_empty()) {
            candidates.push(sys::cstr(format!("{dir}/{}", p.argv[0]))?);
        }
    }

    // stdio
    let (mut master, mut child_fds): (Option<OwnedFd>, Vec<OwnedFd>) = (None, Vec::new());
    let (mut stdin_w, mut stdout_r, mut stderr_r) = (None, None, None);
    let stdio: [RawFd; 3];
    if let Some((cols, rows)) = tty {
        let (m, s) = open_pty(cols, rows, &user)
            .map_err(|e| Fail::new("io", format!("cannot open a pty: {e}")))?;
        stdio = [s.as_raw_fd(); 3];
        master = Some(m);
        child_fds.push(s);
    } else {
        let (out_r, out_w) = sys::pipe()?;
        let (err_r, err_w) = sys::pipe()?;
        let stdin_fd = if p.stdin {
            let (r, w) = sys::pipe()?;
            stdin_w = Some(w);
            r
        } else {
            sys::openat(libc::AT_FDCWD, c"/dev/null", libc::O_RDONLY, 0)?
        };
        stdio = [stdin_fd.as_raw_fd(), out_w.as_raw_fd(), err_w.as_raw_fd()];
        stdout_r = Some(out_r);
        stderr_r = Some(err_r);
        child_fds.extend([stdin_fd, out_w, err_w]);
    }
    let (err_r, err_w) = sys::pipe()?;
    let (status_r, status_w) = sys::pipe()?;

    let seq = SEQ.fetch_add(1, Ordering::Relaxed);
    let cg = Arc::new(
        Cgroup::create(&format!("x{seq}"))
            .map_err(|e| Fail::new("io", format!("cannot create a cgroup: {e}")))?,
    );
    // Cap this exec's memory, process count and, for a branch's exec, its CPU
    // bandwidth before anything is cloned into the cgroup, so the limits hold
    // for the very first process.
    let cpu_max = view.as_ref().and_then(|v| v.cpus_each).map(cpu_bandwidth);
    cg.set_limits(
        p.memory_mb.map(|mb| mb.saturating_mul(1024 * 1024)),
        p.max_pids,
        cpu_max,
    );
    let cg_fd = cg.fd()?;

    let setup = Setup {
        root: sys::cstr(ROOT)?,
        proc_at: sys::cstr(format!("{ROOT}/proc"))?,
        boot_id: if std::path::Path::new(BOOT_ID).exists() {
            Some((
                sys::cstr(BOOT_ID)?,
                sys::cstr(format!("{ROOT}/proc/sys/kernel/random/boot_id"))?,
            ))
        } else {
            None
        },
        branch: match &view {
            Some(ExecView {
                path,
                branch_mount: Some(b),
                ..
            }) => Some((sys::cstr(b)?, sys::cstr(format!("{ROOT}{path}"))?)),
            _ => None,
        },
        cwd: sys::cstr(&cwd)?,
        argv,
        envp,
        candidates,
        uid: user.uid,
        gid: user.gid,
        groups: user.groups.clone(),
        stdio,
        tty: tty.is_some(),
        err_w: err_w.as_raw_fd(),
        status_w: status_w.as_raw_fd(),
        _strings: strings,
    };

    let mut args: libc::clone_args = unsafe { std::mem::zeroed() };
    args.flags = (libc::CLONE_NEWNS | libc::CLONE_NEWPID) as u64 | CLONE_INTO_CGROUP;
    args.exit_signal = libc::SIGCHLD as u64;
    args.cgroup = cg_fd.as_raw_fd() as u64;
    let started = sys::mono_ms();
    let pid = unsafe {
        libc::syscall(
            libc::SYS_clone3,
            &args as *const libc::clone_args,
            std::mem::size_of::<libc::clone_args>(),
        )
    };
    if pid == 0 {
        unsafe { child(&setup) }
    }
    if pid < 0 {
        return Err(Fail::new(
            "io",
            format!(
                "cannot start a process: {}",
                std::io::Error::last_os_error()
            ),
        ));
    }
    let pid = pid as libc::pid_t;
    drop(setup);
    drop((child_fds, err_w, status_w, cg_fd));

    // The error pipe closes without a byte when the command is running.
    let mut report = [0u8; 5];
    let mut err_file = File::from(err_r);
    let mut status_file = File::from(status_r);
    // The child's setup is a handful of system calls. If it has not
    // finished in 30 s something is stuck: kill it rather than wait forever.
    let mut pfd = libc::pollfd {
        fd: err_file.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    if unsafe { libc::poll(&mut pfd, 1, 30_000) } == 0 {
        cg.kill();
        let _ = status_file.read(&mut [0u8; 4]);
        return Err(Fail::new("exec_failed", "the exec did not start within 30 s and was killed; the guest may be out of memory or its disk stalled"));
    }
    if matches!(err_file.read(&mut report), Ok(5)) {
        cg.kill();
        let _ = status_file.read(&mut [0u8; 4]);
        let errno = i32::from_le_bytes([report[1], report[2], report[3], report[4]]);
        return Err(Fail::new(
            "exec_failed",
            stage_message(report[0], errno, &p, &cwd, &user),
        ));
    }
    drop(err_file);
    RUNNING.fetch_add(1, Ordering::Relaxed);
    conn.ok(
        id,
        json!({ "pid": pid, "ms": sys::round3(sys::mono_ms() - t0) }),
    )?;

    // Output.
    let cap = p.output_cap_bytes.unwrap_or(0);
    let mut pumps = Vec::new();
    let mut master_w: Option<File> = None;
    if let Some(m) = master {
        master_w = m.try_clone().ok().map(File::from);
        let w = conn.w.clone();
        pumps.push((
            FrameType::Stdout,
            std::thread::spawn(move || pump(m, FrameType::Stdout, w, cap)),
        ));
    }
    for (fd, ty) in [(stdout_r, FrameType::Stdout), (stderr_r, FrameType::Stderr)] {
        if let Some(fd) = fd {
            let w = conn.w.clone();
            pumps.push((ty, std::thread::spawn(move || pump(fd, ty, w, cap))));
        }
    }

    // Input: stdin frames, signals, resizes, and the host going away.
    let done = Arc::new(AtomicBool::new(false));
    let input = {
        let mut r = conn.r.try_clone()?;
        let w = conn.w.clone();
        let (cg, done) = (cg.clone(), done.clone());
        let mut stdin = stdin_w.map(File::from);
        let is_tty = tty.is_some();
        let mut master_w = master_w;
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            loop {
                match moonpool_proto::read_frame(&mut r, &mut buf) {
                    Ok(Some(FrameType::Stdin)) => {
                        if is_tty {
                            if let Some(m) = master_w.as_mut() {
                                // An empty frame is end of input: ^D.
                                let _ = m.write_all(if buf.is_empty() { b"\x04" } else { &buf });
                            }
                        } else if buf.is_empty() {
                            stdin = None;
                        } else if let Some(s) = stdin.as_mut() {
                            if s.write_all(&buf).is_err() {
                                stdin = None;
                            }
                        }
                    }
                    Ok(Some(FrameType::Json)) => {
                        let Ok(req) = msg::parse_request(&buf) else {
                            continue;
                        };
                        let res: R<Value> = match req.method.as_str() {
                            "exec.signal" => signal(&req.params, pid, &cg),
                            "exec.resize" => resize(&req.params, master_w.as_ref()),
                            other => Err(Fail::new(
                                "unknown_method",
                                format!("'{other}' cannot be sent on an exec's connection; only exec.signal, exec.resize and stdin frames can. Open another connection for it"),
                            )),
                        };
                        let frame = match res {
                            Ok(v) => msg::Response::ok(req.id, v),
                            Err(f) => msg::Response::err(req.id, f.code, f.msg),
                        };
                        let _ = conn::send(&w, FrameType::Json, &frame.to_bytes());
                    }
                    // A bad frame or the host hanging up ends the exec.
                    _ => {
                        if !done.load(Ordering::SeqCst) {
                            cg.kill();
                        }
                        return;
                    }
                }
            }
        })
    };

    // Wait for the command, or the timeout.
    let mut timed_out = false;
    if let Some(ms) = p.timeout_ms.filter(|ms| *ms > 0) {
        let mut pfd = libc::pollfd {
            fd: status_file.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        let deadline = started + ms as f64;
        loop {
            let left = deadline - sys::mono_ms();
            if left <= 0.0 {
                timed_out = true;
                cg.kill();
                break;
            }
            let r = unsafe { libc::poll(&mut pfd, 1, left.ceil().min(i32::MAX as f64) as i32) };
            if r > 0 {
                break;
            }
        }
    }
    let mut raw = [0u8; 4];
    let status = match status_file.read(&mut raw) {
        Ok(4) => Some(i32::from_ne_bytes(raw)),
        // The init died without reporting: the cgroup was killed.
        _ => None,
    };
    let wall_ms = sys::mono_ms() - started;

    let mut bytes = StreamBytes::default();
    let mut truncated = StreamBytes::default();
    for (ty, h) in pumps {
        let (total, cut) = h.join().unwrap_or((0, 0));
        if ty == FrameType::Stdout {
            bytes.stdout = total;
            truncated.stdout = cut;
        } else {
            bytes.stderr = total;
            truncated.stderr = cut;
        }
    }
    cg.wait_empty(Duration::from_secs(2));
    let usage = cg.usage();
    RUNNING.fetch_sub(1, Ordering::Relaxed);

    let (code, sig) = match status {
        Some(s) if libc::WIFEXITED(s) => (Some(libc::WEXITSTATUS(s)), None),
        Some(s) if libc::WIFSIGNALED(s) => (None, Some(sys::signal_name(libc::WTERMSIG(s)))),
        _ => (None, Some("SIGKILL".to_string())),
    };
    let changed = match (&p.ws, &view) {
        (Some(w), Some(v)) => ws::changed_after_exec(w, v),
        _ => None,
    };
    let exit = ExitEvent {
        event: "exit".into(),
        code,
        signal: sig,
        timed_out,
        bytes,
        truncated,
        cost: Cost {
            wall_ms: sys::round3(wall_ms),
            cpu_ms: sys::round3(usage.cpu_ms),
            peak_rss_mb: sys::round3(usage.peak_rss_mb),
            disk_written_mb: sys::round3(usage.disk_written_mb),
        },
        changed,
        ms: sys::round3(sys::mono_ms() - t0),
    };
    done.store(true, Ordering::SeqCst);
    let sent = conn::send_json(&conn.w, &exit);
    conn.shutdown();
    let _ = input.join();
    drop(cg);
    sent?;
    Ok(())
}

fn signal(params: &Value, init: libc::pid_t, cg: &Cgroup) -> R<Value> {
    let p: msg::ExecSignal = serde_json::from_value(params.clone()).map_err(|e| {
        Fail::bad(format!(
            "exec.signal needs {{signal}}, a name such as \"SIGTERM\" or a number: {e}"
        ))
    })?;
    let sig = match &p.signal {
        SignalSpec::Number(n) => Some(*n),
        SignalSpec::Name(n) => sys::signal_number(n),
    };
    match sig {
        // The whole cgroup, so nothing the command started survives.
        Some(libc::SIGKILL) => cg.kill(),
        Some(s) if FORWARDED.contains(&s) => {
            // To the namespace's init, which passes it to the command's
            // process group.
            unsafe { libc::kill(init, s) };
        }
        _ => {
            return Err(Fail::bad(format!(
                "signal {:?} cannot be delivered; use one of SIGHUP, SIGINT, SIGQUIT, SIGTERM, SIGUSR1, SIGUSR2, SIGCONT, SIGTSTP, SIGWINCH or SIGKILL",
                p.signal
            )))
        }
    }
    Ok(json!({}))
}

fn resize(params: &Value, master: Option<&File>) -> R<Value> {
    let p: msg::ExecResize = serde_json::from_value(params.clone())
        .map_err(|e| Fail::bad(format!("exec.resize needs {{cols, rows}}: {e}")))?;
    let Some(m) = master else {
        return Err(Fail::state(
            "this exec has no terminal; start it with tty: true to resize it",
        ));
    };
    let size = libc::winsize {
        ws_row: p.rows,
        ws_col: p.cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    if unsafe { libc::ioctl(m.as_raw_fd(), libc::TIOCSWINSZ as _, &size) } < 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(json!({}))
}

#[cfg(test)]
mod tests {
    use super::cpu_bandwidth;

    #[test]
    fn cpu_bandwidth_is_cpus_times_the_period() {
        // One vCPU: quota equals the 100 ms period.
        assert_eq!(cpu_bandwidth(1.0), (100_000, 100_000));
        // Fractional caps scale the quota.
        assert_eq!(cpu_bandwidth(0.5), (50_000, 100_000));
        assert_eq!(cpu_bandwidth(2.5), (250_000, 100_000));
        // Several vCPUs: quota above a single period is allowed.
        assert_eq!(cpu_bandwidth(8.0), (800_000, 100_000));
        // A tiny cap is floored at the kernel's 1 ms minimum quota.
        assert_eq!(cpu_bandwidth(0.0001), (1_000, 100_000));
    }
}
