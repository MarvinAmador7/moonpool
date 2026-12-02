//! moonpool-agent: PID 1 of a Moonpool guest (SPEC §3.5).
//!
//! It runs from an initramfs that holds nothing else, mounts `/dev/vda` as
//! the rootfs, and serves the helper on vsock port 1. Commands run inside
//! the rootfs; the agent itself never enters it.

#[cfg(target_os = "linux")]
mod btrfs;
#[cfg(target_os = "linux")]
mod cgroup;
#[cfg(target_os = "linux")]
mod conn;
#[cfg(target_os = "linux")]
mod diff;
#[cfg(target_os = "linux")]
mod egress;
#[cfg(target_os = "linux")]
mod exec;
#[cfg(target_os = "linux")]
mod files;
#[cfg(target_os = "linux")]
mod patch;
#[cfg(target_os = "linux")]
mod restore;
#[cfg(target_os = "linux")]
mod sys;
#[cfg(target_os = "linux")]
mod tree;
#[cfg(target_os = "linux")]
mod user;
#[cfg(target_os = "linux")]
mod ws;
#[cfg(target_os = "linux")]
#[cfg(target_os = "linux")]
mod ws_snap;

#[cfg(not(target_os = "linux"))]
fn main() {
    eprintln!(
        "moonpool-agent runs only as PID 1 of a Linux guest; build it with scripts/build-guest.sh"
    );
    std::process::exit(2);
}

#[cfg(target_os = "linux")]
fn main() {
    agent::run()
}

/// A line on the guest console.
#[cfg(target_os = "linux")]
pub fn log(msg: &str) {
    eprintln!("moonpool-agent: {msg}");
}

#[cfg(target_os = "linux")]
mod agent {
    use crate::conn::{Conn, Fail, R};
    use crate::files::{self, ROOT};
    use crate::{cgroup, egress, exec, log, patch, restore, sys, ws};
    use moonpool_proto::frame::FrameType;
    use moonpool_proto::msg::{self, HandshakeParams, HelloParams, HelloResult, Request, PROTOCOL};
    use serde::de::DeserializeOwned;
    use serde_json::{json, Value};
    use std::fs;
    use std::io::{self, Write};
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::sync::{Mutex, OnceLock};

    const AGENT: &str = concat!("moonpool-agent ", env!("CARGO_PKG_VERSION"));
    const DISK: &str = "/dev/vda";

    const RNDADDENTROPY: libc::c_ulong = 0x4008_5203;
    const RNDRESEEDCRNG: libc::c_ulong = 0x5207;
    const FIFREEZE: libc::c_ulong = 0xC004_5877;
    const FITHAW: libc::c_ulong = 0xC004_5878;

    static GENERATION: AtomicU64 = AtomicU64::new(0);
    /// Set by `fs.freeze`, cleared by `fs.thaw` or `handshake`. A snapshot
    /// is taken in between, so a restored VM wakes with it set and refuses
    /// work until the helper has reseeded it (§4.4).
    static FROZEN: AtomicBool = AtomicBool::new(false);
    static BOOT_MS: OnceLock<f64> = OnceLock::new();
    static ROOTFS_ERROR: OnceLock<String> = OnceLock::new();
    /// Serializes freeze, thaw, handshake and shutdown.
    static LIFECYCLE: Mutex<()> = Mutex::new(());

    fn mkdir(path: &str, mode: u32) {
        if let Ok(p) = sys::cstr(path) {
            unsafe { libc::mkdir(p.as_ptr(), mode as libc::mode_t) };
        }
    }

    fn try_mount(src: &str, target: &str, fstype: &str, flags: libc::c_ulong, data: Option<&str>) {
        if let Err(e) = sys::mount(Some(src), target, Some(fstype), flags, data) {
            if e.raw_os_error() != Some(libc::EBUSY) {
                log(&format!("{e}"));
            }
        }
    }

    /// Makes sure descriptors 0 to 2 are open, on the console if there is
    /// one. An initramfs with only `/init` has no `/dev/console` when the
    /// kernel starts us, so we start with none.
    fn stdio() {
        unsafe {
            let mut fd = libc::open(c"/dev/console".as_ptr(), libc::O_RDWR | libc::O_NOCTTY);
            if fd < 0 {
                fd = libc::open(c"/dev/null".as_ptr(), libc::O_RDWR);
            }
            if fd < 0 {
                return;
            }
            for target in 0..3 {
                if fd != target {
                    libc::dup2(fd, target);
                }
            }
            if fd > 2 {
                libc::close(fd);
            }
        }
    }

    /// Whether the device holds a btrfs filesystem: its superblock, at 64 KiB,
    /// has the magic `_BHRfS_M` at byte 64.
    fn is_btrfs(device: &str) -> bool {
        use std::io::{Read, Seek, SeekFrom};
        let mut magic = [0u8; 8];
        fs::File::open(device)
            .and_then(|mut f| {
                f.seek(SeekFrom::Start(0x10040))
                    .and_then(|_| f.read_exact(&mut magic))
            })
            .is_ok_and(|_| &magic == b"_BHRfS_M")
    }

    fn mount_rootfs() -> io::Result<()> {
        // The disk is a built-in virtio device and is normally there
        // already; allow for a slow probe.
        let t0 = sys::mono_ms();
        while fs::metadata(DISK).is_err() {
            if sys::mono_ms() - t0 > 1000.0 {
                return Err(io::Error::other(format!(
                    "{DISK} did not appear: this VM has no root disk attached"
                )));
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        // discard: blocks the guest frees are freed in the host's sparse
        // image too. noatime: reading a file writes nothing.
        let btrfs = is_btrfs(DISK);
        if btrfs {
            // discard=async: freed blocks are returned to the host in batches, off the write path.
            sys::mount(
                Some(DISK),
                ROOT,
                Some("btrfs"),
                libc::MS_NOATIME,
                Some("discard=async"),
            )?;
        } else {
            sys::mount(
                Some(DISK),
                ROOT,
                Some("ext4"),
                libc::MS_NOATIME,
                Some("discard"),
            )?;
        }
        ws::use_snapshots(btrfs);
        for (dir, mode) in [
            ("proc", 0o555),
            ("sys", 0o555),
            ("dev", 0o755),
            ("run", 0o755),
            ("tmp", 0o1777),
            (".moonpool", 0o700),
        ] {
            let p = format!("{ROOT}/{dir}");
            if fs::symlink_metadata(&p).is_err() {
                mkdir(&p, mode);
                if mode == 0o1777 {
                    if let Ok(c) = sys::cstr(&p) {
                        unsafe { libc::chmod(c.as_ptr(), 0o1777) };
                    }
                }
            }
        }
        // What every exec sees besides the disk: the agent's /dev, a /sys
        // and a fresh /run. Each exec mounts its own /proc.
        sys::mount(
            Some("/dev"),
            &format!("{ROOT}/dev"),
            None,
            libc::MS_BIND | libc::MS_REC,
            None,
        )?;
        let nsx = libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC;
        try_mount("sysfs", &format!("{ROOT}/sys"), "sysfs", nsx, None);
        try_mount(
            "tmpfs",
            &format!("{ROOT}/run"),
            "tmpfs",
            libc::MS_NOSUID | libc::MS_NODEV,
            Some("mode=755"),
        );

        // The workspace store: the agent reaches it under /run/mp/store,
        // and execs find an empty directory they cannot read in its place.
        for d in ["/run/mp", ws::STORE] {
            mkdir(d, 0o700);
        }
        sys::mount(
            Some(&format!("{ROOT}/.moonpool")),
            ws::STORE,
            None,
            libc::MS_BIND,
            None,
        )?;
        sys::mount(
            Some("tmpfs"),
            &format!("{ROOT}/.moonpool"),
            Some("tmpfs"),
            libc::MS_RDONLY | nsx,
            Some("size=4k,mode=000"),
        )?;
        Ok(())
    }

    fn boot() {
        for d in ["/dev", "/proc", "/sys", "/run", "/mnt", ROOT] {
            mkdir(d, 0o755);
        }
        try_mount(
            "devtmpfs",
            "/dev",
            "devtmpfs",
            libc::MS_NOSUID,
            Some("mode=755"),
        );
        stdio();
        let nsx = libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC;
        try_mount("proc", "/proc", "proc", nsx, None);
        try_mount("sysfs", "/sys", "sysfs", nsx, None);
        try_mount(
            "tmpfs",
            "/run",
            "tmpfs",
            libc::MS_NOSUID | libc::MS_NODEV,
            Some("mode=755"),
        );
        mkdir("/dev/pts", 0o755);
        mkdir("/dev/shm", 0o1777);
        try_mount(
            "devpts",
            "/dev/pts",
            "devpts",
            libc::MS_NOSUID | libc::MS_NOEXEC,
            Some("gid=5,mode=620,ptmxmode=666"),
        );
        try_mount(
            "tmpfs",
            "/dev/shm",
            "tmpfs",
            libc::MS_NOSUID | libc::MS_NODEV,
            Some("mode=1777"),
        );
        if let Err(e) = cgroup::init() {
            log(&format!("cgroup v2: {e}"));
        }
        unsafe { libc::sethostname(c"moonpool".as_ptr(), 8) };
        match mount_rootfs() {
            Ok(()) => ws::reopen_all(),
            Err(e) => {
                log(&format!("rootfs: {e}"));
                let _ = ROOTFS_ERROR.set(e.to_string());
            }
        }
    }

    /// PID 1 inherits every orphan. Execs report through a pipe, not their
    /// wait status, so one thread can reap everything.
    fn start_reaper() {
        unsafe {
            let mut set: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut set);
            libc::sigaddset(&mut set, libc::SIGCHLD);
            // Blocked here, before any thread exists, so all inherit it.
            libc::sigprocmask(libc::SIG_BLOCK, &set, std::ptr::null_mut());
            std::thread::spawn(move || loop {
                let mut sig: libc::c_int = 0;
                libc::sigwait(&set, &mut sig);
                while libc::waitpid(-1, std::ptr::null_mut(), libc::WNOHANG) > 0 {}
            });
        }
    }

    fn listen() -> io::Result<OwnedFd> {
        unsafe {
            let fd = libc::socket(libc::AF_VSOCK, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0);
            if fd < 0 {
                return Err(io::Error::last_os_error());
            }
            let fd = OwnedFd::from_raw_fd(fd);
            let mut addr: libc::sockaddr_vm = std::mem::zeroed();
            addr.svm_family = libc::AF_VSOCK as libc::sa_family_t;
            addr.svm_port = msg::CONTROL_PORT;
            addr.svm_cid = libc::VMADDR_CID_ANY;
            let len = std::mem::size_of::<libc::sockaddr_vm>() as libc::socklen_t;
            if libc::bind(
                fd.as_raw_fd(),
                &addr as *const _ as *const libc::sockaddr,
                len,
            ) < 0
                || libc::listen(fd.as_raw_fd(), 128) < 0
            {
                return Err(io::Error::last_os_error());
            }
            Ok(fd)
        }
    }

    pub fn run() -> ! {
        if unsafe { libc::getpid() } != 1 {
            eprintln!(
                "moonpool-agent must be PID 1 of a Moonpool guest (the /init of its initramfs)"
            );
            std::process::exit(2);
        }
        boot();
        start_reaper();
        // Before the control port answers, so the first exec can already use it.
        egress::start();
        let listener = match listen() {
            Ok(l) => l,
            Err(e) => {
                log(&format!(
                    "cannot listen on vsock port {}: {e}; powering off",
                    msg::CONTROL_PORT
                ));
                power_off();
            }
        };
        let _ = BOOT_MS.set(sys::round3(sys::boot_clock_ms()));
        log(&format!(
            "listening, {} ms after kernel start",
            BOOT_MS.get().copied().unwrap_or(0.0)
        ));
        loop {
            let mut addr: libc::sockaddr_vm = unsafe { std::mem::zeroed() };
            let mut len = std::mem::size_of::<libc::sockaddr_vm>() as libc::socklen_t;
            let fd = unsafe {
                libc::accept4(
                    listener.as_raw_fd(),
                    &mut addr as *mut _ as *mut libc::sockaddr,
                    &mut len,
                    libc::SOCK_CLOEXEC,
                )
            };
            if fd < 0 {
                continue;
            }
            let fd = unsafe { OwnedFd::from_raw_fd(fd) };
            // Only the host. Another guest cannot reach us on this
            // transport, but the rule costs one comparison.
            if addr.svm_cid != msg::HOST_CID {
                continue;
            }
            let spawned = std::thread::Builder::new()
                .stack_size(512 * 1024)
                .spawn(move || {
                    // A bug in one request ends that connection, not PID 1.
                    let _ = std::panic::catch_unwind(move || {
                        if let Ok(conn) = Conn::new(fd) {
                            serve(conn);
                        }
                    });
                });
            if let Err(e) = spawned {
                log(&format!("cannot start a thread for a connection: {e}"));
            }
        }
    }

    fn params<T: DeserializeOwned + Default>(req: &Request) -> R<T> {
        if req.params.is_null() {
            return Ok(T::default());
        }
        serde_json::from_value(req.params.clone())
            .map_err(|e| Fail::bad(format!("{} params: {e}", req.method)))
    }

    /// Requests in order on one connection. A streaming request takes the
    /// connection with it.
    fn serve(mut conn: Conn) {
        let mut buf = Vec::new();
        loop {
            match conn.read(&mut buf) {
                Ok(Some(FrameType::Json)) => {}
                // End of stream, a bad frame, or data nobody asked for.
                _ => return,
            }
            let t0 = sys::mono_ms();
            let req = match msg::parse_request(&buf) {
                Ok(r) => r,
                Err(e) => {
                    let _ = conn.fail(&Value::Null, &Fail::bad(e));
                    return;
                }
            };
            let streaming = matches!(
                req.method.as_str(),
                "exec.start" | "copy.in" | "copy.out" | "ws.export" | "ws.apply"
            );
            let res = dispatch(&mut conn, &req, t0);
            let sent = match res {
                Ok(Some(v)) => conn.ok(&req.id, v),
                Ok(None) => Ok(()),
                Err(f) => conn.fail(&req.id, &f),
            };
            if streaming || sent.is_err() {
                linger(&mut conn);
                return;
            }
        }
    }

    /// Lets the peer read our last frame before the socket closes, even if
    /// it is still sending: stop writing, then read until it stops too.
    fn linger(conn: &mut Conn) {
        let fd = conn.r.as_raw_fd();
        let tv = libc::timeval {
            tv_sec: 2,
            tv_usec: 0,
        };
        unsafe {
            libc::shutdown(fd, libc::SHUT_WR);
            libc::setsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_RCVTIMEO,
                &tv as *const _ as *const libc::c_void,
                std::mem::size_of::<libc::timeval>() as libc::socklen_t,
            );
        }
        let mut sink = [0u8; 65536];
        let mut left = 64 << 20;
        while left > 0 {
            match io::Read::read(&mut conn.r, &mut sink) {
                Ok(n) if n > 0 => left -= n.min(left),
                _ => break,
            }
        }
    }

    const UNGATED: [&str; 6] = ["hello", "ping", "stats", "handshake", "fs.thaw", "shutdown"];

    fn dispatch(conn: &mut Conn, req: &Request, t0: f64) -> R<Option<Value>> {
        let ms = || sys::round3(sys::mono_ms() - t0);
        let m = req.method.as_str();
        if FROZEN.load(Ordering::SeqCst) && !UNGATED.contains(&m) {
            return Err(Fail::new(
                "unavailable",
                format!("the guest is frozen for a snapshot, so '{m}' is refused. After a restore send 'handshake'; if no snapshot was restored send 'fs.thaw'"),
            ));
        }
        let needs_rootfs = m.starts_with("ws.")
            || m.starts_with("exec.")
            || m.starts_with("copy.")
            || m.starts_with("fs.");
        if needs_rootfs {
            if let Some(e) = ROOTFS_ERROR.get() {
                return Err(Fail::new(
                    "no_rootfs",
                    format!("'{m}' needs the root disk, and it is not mounted: {e}"),
                ));
            }
        }
        let v = match m {
            "hello" => {
                let p: HelloParams = params(req)?;
                if let Some(r) = p.protocol {
                    if r.min > PROTOCOL || r.max < PROTOCOL {
                        return Err(Fail::new(
                            "unsupported_protocol",
                            format!("this agent speaks protocol {PROTOCOL}; the helper offered {}..{}. Boot the VM with the initramfs that ships with this helper", r.min, r.max),
                        ));
                    }
                }
                let res = HelloResult {
                    agent: AGENT.into(),
                    protocol: PROTOCOL,
                    generation: GENERATION.load(Ordering::SeqCst),
                    boot_ms: BOOT_MS.get().copied().unwrap_or(0.0),
                    frozen: FROZEN.load(Ordering::SeqCst),
                    rootfs: ROOTFS_ERROR.get().is_none(),
                    rootfs_error: ROOTFS_ERROR.get().cloned(),
                    ms: ms(),
                };
                serde_json::to_value(res).map_err(|e| Fail::new("io", e.to_string()))?
            }
            "ping" => json!({ "ms": ms() }),
            "stats" => {
                let mut v = stats();
                v["ms"] = json!(ms());
                v
            }
            "mem.compact" => {
                // Advisory, best-effort kernel memory compaction (SPEC §6): the helper
                // issues this before squeezing an idle VM down, so freed pages coalesce
                // and the balloon can hand more back. We write our own /proc, not the
                // rootfs, and take no lock: the write can block until compaction finishes,
                // and must never wedge a concurrent freeze, park, stop or handshake (those
                // take LIFECYCLE; this does not). A failure (not supported, denied, absent)
                // is reported but is never an error that disrupts anything. We do not drop
                // caches: that would evict the warm page cache and slow the next command.
                const COMPACT_MEMORY: &str = "/proc/sys/vm/compact_memory";
                match fs::write(COMPACT_MEMORY, "1") {
                    Ok(()) => json!({ "compacted": true, "ms": ms() }),
                    Err(e) => json!({ "compacted": false, "error": e.to_string(), "ms": ms() }),
                }
            }
            "shutdown" => {
                let _g = LIFECYCLE.lock();
                conn.ok(&req.id, json!({ "ms": ms() }))?;
                conn.shutdown();
                cgroup::kill_all();
                unsafe { libc::sync() };
                // Freezing flushes the journal, so the image is clean even
                // though the filesystem is never unmounted.
                let _ = freeze_fs(true);
                power_off();
            }
            "fs.freeze" => {
                let _g = LIFECYCLE.lock();
                if !FROZEN.load(Ordering::SeqCst) {
                    cgroup::freeze_all(true);
                    unsafe { libc::sync() };
                    if let Err(e) = freeze_fs(true) {
                        cgroup::freeze_all(false);
                        return Err(Fail::new("io", format!("cannot freeze the root filesystem: {e}")));
                    }
                    FROZEN.store(true, Ordering::SeqCst);
                }
                json!({ "frozen": true, "ms": ms() })
            }
            "fs.thaw" => {
                let _g = LIFECYCLE.lock();
                if FROZEN.load(Ordering::SeqCst) {
                    freeze_fs(false).map_err(|e| Fail::new("io", format!("cannot thaw the root filesystem: {e}")))?;
                    cgroup::freeze_all(false);
                    FROZEN.store(false, Ordering::SeqCst);
                }
                json!({ "frozen": false, "ms": ms() })
            }
            "handshake" => {
                let p: HandshakeParams = params(req)?;
                let mut v = handshake(&p)?;
                v["ms"] = json!(ms());
                v
            }
            "exec.start" => {
                exec::start(conn, &req.id, params(req)?, t0)?;
                return Ok(None);
            }
            "exec.signal" | "exec.resize" => {
                return Err(Fail::state(format!("'{m}' goes on the connection of the exec it is for, after exec.start")))
            }
            "copy.in" => {
                files::copy_in(conn, &req.id, params(req)?, t0)?;
                return Ok(None);
            }
            "copy.out" => {
                files::copy_out(conn, &req.id, params(req)?, t0)?;
                return Ok(None);
            }
            "ws.open" => {
                let p: msg::WsOpen = params(req)?;
                if p.path.is_empty() {
                    return Err(Fail::bad("ws.open needs 'path', the directory to manage, e.g. /work/repo"));
                }
                ws::open(&p.path, t0)?
            }
            "ws.begin" => ws::begin(&params(req)?, t0)?,
            "ws.commit" => ws::commit(&params(req)?, t0)?,
            "ws.rollback" => ws::rollback(&params(req)?, t0)?,
            "ws.diff" => ws::diff(&params(req)?, t0)?,
            "ws.log" => ws::log(&params(req)?, t0)?,
            "ws.changedSince" => ws::changed_since(&params(req)?, t0)?,
            "ws.branch" => ws::branch(&params(req)?, t0)?,
            "ws.export" => {
                patch::export(conn, &req.id, params(req)?, t0)?;
                return Ok(None);
            }
            "ws.apply" => {
                patch::apply(conn, &req.id, params(req)?, t0)?;
                return Ok(None);
            }
            other => {
                return Err(Fail::new(
                    "unknown_method",
                    format!("'{other}' is not a method of this agent. Methods: hello, ping, stats, mem.compact, shutdown, fs.freeze, fs.thaw, handshake, exec.start, copy.in, copy.out, ws.open, ws.begin, ws.commit, ws.rollback, ws.diff, ws.log, ws.changedSince, ws.branch, ws.export, ws.apply"),
                ))
            }
        };
        Ok(Some(v))
    }

    fn power_off() -> ! {
        unsafe {
            libc::reboot(libc::RB_POWER_OFF);
            // Not reached unless the kernel refused.
            loop {
                libc::pause();
            }
        }
    }

    fn freeze_fs(freeze: bool) -> io::Result<()> {
        let dir = fs::File::open(ROOT)?;
        let req = if freeze { FIFREEZE } else { FITHAW };
        if unsafe { libc::ioctl(dir.as_raw_fd(), req as _, 0) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    fn stats() -> Value {
        let meminfo = fs::read_to_string("/proc/meminfo").unwrap_or_default();
        let kb = |key: &str| -> u64 {
            meminfo
                .lines()
                .find_map(|l| {
                    l.strip_prefix(key)?
                        .strip_prefix(':')?
                        .split_whitespace()
                        .next()?
                        .parse()
                        .ok()
                })
                .unwrap_or(0)
        };
        let load: Vec<f64> = fs::read_to_string("/proc/loadavg")
            .unwrap_or_default()
            .split_whitespace()
            .take(3)
            .filter_map(|x| x.parse().ok())
            .collect();
        let mut disk = json!(null);
        if ROOTFS_ERROR.get().is_none() {
            if let Ok(p) = sys::cstr(ROOT) {
                let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
                if unsafe { libc::statvfs(p.as_ptr(), &mut st) } == 0 {
                    let bs = st.f_frsize as u64;
                    // btrfs allocates inodes dynamically and reports f_files == 0; there is no inode
                    // budget to run out of, so report null rather than a 0 that reads as exhaustion.
                    let inodes_free = if st.f_files == 0 {
                        json!(null)
                    } else {
                        json!(st.f_ffree as u64)
                    };
                    disk = json!({ "totalBytes": st.f_blocks as u64 * bs, "freeBytes": st.f_bfree as u64 * bs,
                                   "availBytes": st.f_bavail as u64 * bs, "inodesFree": inodes_free });
                }
            }
        }
        json!({
            "mem": { "totalKb": kb("MemTotal"), "availableKb": kb("MemAvailable"), "freeKb": kb("MemFree") },
            "load": load,
            "disk": disk,
            "execs": exec::running(),
            "uptimeMs": sys::round3(sys::boot_clock_ms()),
            "generation": GENERATION.load(Ordering::SeqCst),
            "frozen": FROZEN.load(Ordering::SeqCst),
            "workspaces": ws::mechanism(),
        })
    }

    fn uuid() -> String {
        let mut b = [0u8; 16];
        unsafe { libc::getrandom(b.as_mut_ptr() as *mut libc::c_void, 16, 0) };
        b[6] = (b[6] & 0x0f) | 0x40;
        b[8] = (b[8] & 0x3f) | 0x80;
        let h: String = b.iter().map(|x| format!("{x:02x}")).collect();
        format!(
            "{}-{}-{}-{}-{}",
            &h[0..8],
            &h[8..12],
            &h[12..16],
            &h[16..20],
            &h[20..32]
        )
    }

    /// SPEC §4.4, the full post-restore handshake. Steps 1 to 3 fix identity
    /// (entropy, clock, hostname/machine-id/boot_id), step 4 is a no-op today
    /// (nothing the agent itself holds carries a duplicated random stream; see
    /// below), step 5 runs the restore hooks and the generation notices
    /// (`restore`), and step 6 thaws and replies.
    fn handshake(p: &HandshakeParams) -> R<Value> {
        let _g = LIFECYCLE.lock();
        // 1. New entropy, then re-key the generator. Fatal if either fails:
        // a fork that shares its parent's random stream must not run.
        let entropy = sys::base64_decode(&p.entropy).filter(|e| e.len() >= 32 && e.len() <= 512).ok_or_else(|| {
            Fail::bad("handshake needs 'entropy': base64 of 64 bytes (32 to 512 accepted) from the host's generator")
        })?;
        #[repr(C)]
        struct PoolInfo {
            entropy_count: libc::c_int,
            buf_size: libc::c_int,
            buf: [u8; 512],
        }
        let mut info = PoolInfo {
            entropy_count: (entropy.len() * 8) as libc::c_int,
            buf_size: entropy.len() as libc::c_int,
            buf: [0; 512],
        };
        info.buf[..entropy.len()].copy_from_slice(&entropy);
        let urandom = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open("/dev/urandom")?;
        for (name, r) in [
            ("RNDADDENTROPY", unsafe {
                libc::ioctl(urandom.as_raw_fd(), RNDADDENTROPY as _, &info)
            }),
            ("RNDRESEEDCRNG", unsafe {
                libc::ioctl(urandom.as_raw_fd(), RNDRESEEDCRNG as _, 0)
            }),
        ] {
            if r < 0 {
                return Err(Fail::new(
                    "handshake_failed",
                    format!("{name} failed: {}. This VM's random generator was not reseeded; destroy the VM", io::Error::last_os_error()),
                ));
            }
        }
        // 2. The clock stopped at the snapshot.
        if let Some(ms) = p.wall_clock.filter(|ms| *ms > 0.0) {
            let t = libc::timespec {
                tv_sec: (ms / 1000.0) as _,
                tv_nsec: ((ms % 1000.0) * 1e6) as libc::c_long,
            };
            if unsafe { libc::clock_settime(libc::CLOCK_REALTIME, &t) } < 0 {
                return Err(Fail::new(
                    "handshake_failed",
                    format!("clock_settime failed: {}", io::Error::last_os_error()),
                ));
            }
        }
        // 6, first half: the filesystem must take writes for step 3.
        let was_frozen = FROZEN.load(Ordering::SeqCst);
        if was_frozen {
            freeze_fs(false).map_err(|e| {
                Fail::new(
                    "handshake_failed",
                    format!("cannot thaw the root filesystem: {e}"),
                )
            })?;
        }
        // 3. Identity.
        if let Some(idn) = &p.identity {
            if let Some(h) = idn
                .hostname
                .as_deref()
                .filter(|h| !h.is_empty() && h.len() <= 64)
            {
                unsafe { libc::sethostname(h.as_ptr() as *const libc::c_char, h.len()) };
                let _ = write_in_root("/etc/hostname", format!("{h}\n").as_bytes());
            }
            if let Some(id) = idn.machine_id.as_deref().filter(|m| !m.is_empty()) {
                let _ = write_in_root("/etc/machine-id", format!("{}\n", id.trim()).as_bytes());
            }
        }
        let is_restore = p.fork || p.generation > 0;
        if is_restore {
            // boot_id cannot be regenerated; a fresh value is bound over it
            // here and in every exec's /proc.
            let target = "/proc/sys/kernel/random/boot_id";
            let _ = sys::umount(target, libc::MNT_DETACH);
            if fs::write(exec::BOOT_ID, format!("{}\n", uuid())).is_ok() {
                let _ = sys::mount(Some(exec::BOOT_ID), target, None, libc::MS_BIND, None);
            }
        }
        // 4. Kill and restart anything the agent itself started that holds
        // randomness. There is nothing to do: the only thing the agent spawns
        // is its loopback egress forwarder, which holds no randomness (it
        // relays bytes and its CA and keys live host-side, §5.1), and its open
        // connections do not survive a restore anyway (§4.1). Every other
        // random stream belongs to a workload process, handled by step 5's
        // hooks or by the caller's fork-safe guarantee (§4.4).
        //
        // 5. Restore hooks, then the generation notices. Identity is fixed and
        // the filesystem is thawed (step 6's first half), so hooks can run and
        // the notice file can be written; this is before the reply, per the
        // step order. Never fatal: a failing hook or notice is reported, not a
        // handshake failure.
        let restore = restore::run(p.generation, is_restore);
        // 6, second half.
        if was_frozen {
            cgroup::freeze_all(false);
            FROZEN.store(false, Ordering::SeqCst);
        }
        GENERATION.store(p.generation, Ordering::SeqCst);
        Ok(json!({ "generation": p.generation, "restore": restore }))
    }

    fn write_in_root(path: &str, data: &[u8]) -> io::Result<()> {
        let root = files::root_fd()?;
        let rel = sys::cstr(path.trim_start_matches('/'))?;
        let fd = sys::openat2(
            root.as_raw_fd(),
            &rel,
            libc::O_WRONLY | libc::O_CREAT | libc::O_TRUNC,
            0o644,
            sys::RESOLVE_IN_ROOT,
        )?;
        fs::File::from(fd).write_all(data)
    }
}
