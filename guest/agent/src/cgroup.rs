//! One cgroup per exec, under `/sys/fs/cgroup/mp`. The cgroup is how an
//! exec is killed (`cgroup.kill` reaches every process in it, whatever
//! process group or session it moved to; the idea is shuru's) and where its
//! cost is read from.

use std::fs;
use std::io;
use std::os::fd::OwnedFd;
use std::path::PathBuf;
use std::time::Duration;

const MOUNT: &str = "/sys/fs/cgroup";
const ROOT: &str = "/sys/fs/cgroup/mp";

/// Mounts cgroup v2 and turns on the controllers the cost figures need.
/// A missing controller only loses its figure.
pub fn init() -> io::Result<()> {
    fs::create_dir_all(MOUNT)?;
    crate::sys::mount(
        Some("cgroup2"),
        MOUNT,
        Some("cgroup2"),
        libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC,
        None,
    )?;
    fs::create_dir_all(ROOT)?;
    for dir in [MOUNT, ROOT] {
        for c in ["+memory", "+io", "+pids", "+cpu"] {
            let _ = fs::write(format!("{dir}/cgroup.subtree_control"), c);
        }
    }
    Ok(())
}

/// Stops or resumes every exec. Returns once the kernel reports the state,
/// or after a second.
pub fn freeze_all(freeze: bool) {
    let _ = fs::write(
        format!("{ROOT}/cgroup.freeze"),
        if freeze { "1" } else { "0" },
    );
    let want = if freeze { "frozen 1" } else { "frozen 0" };
    for _ in 0..1000 {
        match fs::read_to_string(format!("{ROOT}/cgroup.events")) {
            Ok(ev) if !ev.lines().any(|l| l == want) => {
                std::thread::sleep(Duration::from_millis(1))
            }
            _ => return,
        }
    }
}

/// Kills every exec.
pub fn kill_all() {
    let _ = fs::write(format!("{ROOT}/cgroup.kill"), "1");
}

pub struct Cgroup {
    dir: PathBuf,
}

#[derive(Default)]
pub struct Usage {
    pub cpu_ms: f64,
    pub peak_rss_mb: f64,
    pub disk_written_mb: f64,
}

impl Cgroup {
    pub fn create(name: &str) -> io::Result<Cgroup> {
        let dir = PathBuf::from(ROOT).join(name);
        fs::create_dir(&dir)?;
        Ok(Cgroup { dir })
    }

    /// The directory, for `clone3(CLONE_INTO_CGROUP)`.
    pub fn fd(&self) -> io::Result<OwnedFd> {
        Ok(fs::File::open(&self.dir)?.into())
    }

    pub fn kill(&self) {
        let _ = fs::write(self.dir.join("cgroup.kill"), "1");
    }

    /// Caps the cgroup's memory (bytes), the processes it may hold, and/or its
    /// CPU bandwidth (`cpu.max` as `(quota, period)` microseconds: the cgroup
    /// may run `quota` out of every `period`). Set before the exec is cloned
    /// into it. The `memory`, `pids` and `cpu` controllers are turned on in
    /// `init`; a write that still fails (an old kernel, or a controller the
    /// host did not delegate) loses only that limit, as elsewhere here.
    pub fn set_limits(
        &self,
        memory_max_bytes: Option<u64>,
        pids_max: Option<i64>,
        cpu_max: Option<(u64, u64)>,
    ) {
        if let Some(bytes) = memory_max_bytes {
            let _ = fs::write(self.dir.join("memory.max"), bytes.to_string());
        }
        if let Some(n) = pids_max {
            let _ = fs::write(self.dir.join("pids.max"), n.to_string());
        }
        if let Some((quota, period)) = cpu_max {
            let _ = fs::write(self.dir.join("cpu.max"), format!("{quota} {period}"));
        }
    }

    fn populated(&self) -> bool {
        match fs::read_to_string(self.dir.join("cgroup.events")) {
            Ok(ev) => !ev.lines().any(|l| l == "populated 0"),
            Err(_) => false,
        }
    }

    /// Waits until no process is left in it.
    pub fn wait_empty(&self, limit: Duration) -> bool {
        let step = Duration::from_micros(200);
        let mut waited = Duration::ZERO;
        while self.populated() {
            if waited >= limit {
                return false;
            }
            std::thread::sleep(step);
            waited += step;
        }
        true
    }

    pub fn usage(&self) -> Usage {
        let mut u = Usage::default();
        if let Ok(s) = fs::read_to_string(self.dir.join("cpu.stat")) {
            for l in s.lines() {
                if let Some(v) = l.strip_prefix("usage_usec ") {
                    u.cpu_ms = v.trim().parse::<f64>().unwrap_or(0.0) / 1000.0;
                }
            }
        }
        if let Some(v) = crate::sys::read_trim(self.dir.join("memory.peak")) {
            u.peak_rss_mb = v.parse::<f64>().unwrap_or(0.0) / (1024.0 * 1024.0);
        }
        if let Ok(s) = fs::read_to_string(self.dir.join("io.stat")) {
            let mut bytes = 0u64;
            for field in s.split_whitespace() {
                if let Some(v) = field.strip_prefix("wbytes=") {
                    bytes += v.parse::<u64>().unwrap_or(0);
                }
            }
            u.disk_written_mb = bytes as f64 / (1024.0 * 1024.0);
        }
        u
    }
}

impl Drop for Cgroup {
    fn drop(&mut self) {
        // rmdir fails while a process is left; kill and give it a moment.
        if fs::remove_dir(&self.dir).is_err() {
            self.kill();
            self.wait_empty(Duration::from_millis(500));
            let _ = fs::remove_dir(&self.dir);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::AsRawFd;
    use std::path::Path;

    const CLONE_INTO_CGROUP: u64 = 0x2_0000_0000;

    /// A cgroup with the `memory` and `pids` controllers, as a child of the
    /// cgroup2 root, or `None` when this environment can't give us one (not
    /// root, no cgroup2, or the controllers aren't delegated). The real exec
    /// cgroups hang off `mp`, which `init` sets up the same way; here we make
    /// our own so the test needs no booted guest.
    fn try_cgroup(name: &str) -> Option<Cgroup> {
        if unsafe { libc::geteuid() } != 0 {
            return None;
        }
        if !Path::new("/sys/fs/cgroup/cgroup.controllers").exists() {
            return None; // not a cgroup v2 host
        }
        // Children of the root can have these controllers only if the root
        // delegates them; systemd usually has, and this is a no-op if so.
        let _ = fs::write(
            "/sys/fs/cgroup/cgroup.subtree_control",
            "+memory +pids +cpu",
        );
        let dir = PathBuf::from(MOUNT).join(name);
        let _ = fs::remove_dir(&dir);
        fs::create_dir(&dir).ok()?;
        let cg = Cgroup { dir };
        if !cg.dir.join("memory.max").exists() || !cg.dir.join("pids.max").exists() {
            return None; // controllers not available to us; Drop cleans up
        }
        Some(cg)
    }

    /// Clones `child` straight into the cgroup, as `exec::start` does, and
    /// returns its pid. `child` runs in the new process and must not return.
    unsafe fn spawn_into(cg: &Cgroup, child: unsafe fn() -> !) -> libc::pid_t {
        let fd = cg.fd().expect("cgroup fd");
        let mut args: libc::clone_args = std::mem::zeroed();
        args.flags = CLONE_INTO_CGROUP;
        args.exit_signal = libc::SIGCHLD as u64;
        args.cgroup = fd.as_raw_fd() as u64;
        let pid = libc::syscall(
            libc::SYS_clone3,
            &args as *const libc::clone_args,
            std::mem::size_of::<libc::clone_args>(),
        );
        if pid == 0 {
            child();
        }
        pid as libc::pid_t
    }

    /// Faults far more memory than the cap allows; the cgroup OOM killer
    /// should take it before it finishes. Only raw syscalls: it is a forked
    /// copy of a multi-threaded test process.
    unsafe fn hog_memory() -> ! {
        let len = 1usize << 30; // 1 GiB
        let p = libc::mmap(
            std::ptr::null_mut(),
            len,
            libc::PROT_READ | libc::PROT_WRITE,
            libc::MAP_PRIVATE | libc::MAP_ANONYMOUS,
            -1,
            0,
        );
        if p == libc::MAP_FAILED {
            libc::_exit(2);
        }
        let base = p as *mut u8;
        let mut off = 0usize;
        while off < len {
            *base.add(off) = 1;
            off += 4096;
        }
        libc::_exit(0) // survived: the cap did not bite
    }

    /// Exits 0 only if a second process is refused (the `pids.max` cap bit).
    unsafe fn fork_once() -> ! {
        match libc::fork() {
            0 => libc::_exit(0),
            r if r < 0 => {
                let e = *libc::__errno_location();
                libc::_exit(if e == libc::EAGAIN { 0 } else { 3 })
            }
            r => {
                let mut s = 0;
                libc::waitpid(r, &mut s, 0);
                libc::_exit(1) // the fork was allowed: the cap did not bite
            }
        }
    }

    fn wait(pid: libc::pid_t) -> libc::c_int {
        let mut status = 0;
        unsafe { libc::waitpid(pid, &mut status, 0) };
        status
    }

    #[test]
    fn set_limits_writes_the_cgroup_files() {
        let Some(cg) = try_cgroup("mp-test-write") else {
            return;
        };
        cg.set_limits(Some(128 << 20), Some(42), None);
        assert_eq!(
            crate::sys::read_trim(cg.dir.join("memory.max")).as_deref(),
            Some("134217728")
        );
        assert_eq!(
            crate::sys::read_trim(cg.dir.join("pids.max")).as_deref(),
            Some("42")
        );
        // No limit set: the files keep their "max" default.
        let Some(none) = try_cgroup("mp-test-none") else {
            return;
        };
        none.set_limits(None, None, None);
        assert_eq!(
            crate::sys::read_trim(none.dir.join("memory.max")).as_deref(),
            Some("max")
        );
        assert_eq!(
            crate::sys::read_trim(none.dir.join("pids.max")).as_deref(),
            Some("max")
        );
    }

    #[test]
    fn cpu_limit_writes_cpu_max() {
        let Some(cg) = try_cgroup("mp-test-cpu") else {
            return;
        };
        // The `cpu` controller may not be delegated here; if so, cpu.max is
        // absent and there is nothing to assert (set_limits loses only that
        // limit, as in production).
        if !cg.dir.join("cpu.max").exists() {
            return;
        }
        // One vCPU of bandwidth: quota equals the period.
        cg.set_limits(None, None, Some((100_000, 100_000)));
        assert_eq!(
            crate::sys::read_trim(cg.dir.join("cpu.max")).as_deref(),
            Some("100000 100000")
        );
        // Half a vCPU: quota is half the period.
        cg.set_limits(None, None, Some((50_000, 100_000)));
        assert_eq!(
            crate::sys::read_trim(cg.dir.join("cpu.max")).as_deref(),
            Some("50000 100000")
        );
        // Two vCPUs: quota above a single period is allowed.
        cg.set_limits(None, None, Some((200_000, 100_000)));
        assert_eq!(
            crate::sys::read_trim(cg.dir.join("cpu.max")).as_deref(),
            Some("200000 100000")
        );
    }

    #[test]
    fn memory_limit_kills_an_exec_that_exceeds_it() {
        let Some(cg) = try_cgroup("mp-test-mem") else {
            return;
        };
        cg.set_limits(Some(64 << 20), None, None);
        let _ = fs::write(cg.dir.join("memory.swap.max"), "0"); // no swap to hide behind
        let pid = unsafe { spawn_into(&cg, hog_memory) };
        assert!(
            pid > 0,
            "clone3 failed: {}",
            std::io::Error::last_os_error()
        );
        let status = wait(pid);
        assert!(
            libc::WIFSIGNALED(status),
            "the hog was not killed (status {status:#x})"
        );
        assert_eq!(libc::WTERMSIG(status), libc::SIGKILL);
    }

    #[test]
    fn pids_limit_caps_process_creation() {
        let Some(cg) = try_cgroup("mp-test-pids") else {
            return;
        };
        cg.set_limits(None, Some(1), None); // the exec itself is the one allowed pid
        let pid = unsafe { spawn_into(&cg, fork_once) };
        assert!(
            pid > 0,
            "clone3 failed: {}",
            std::io::Error::last_os_error()
        );
        let status = wait(pid);
        assert!(
            libc::WIFEXITED(status),
            "process was signalled (status {status:#x})"
        );
        assert_eq!(
            libc::WEXITSTATUS(status),
            0,
            "a second process was not refused"
        );
    }
}
