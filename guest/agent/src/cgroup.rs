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
        for c in ["+memory", "+io", "+pids"] {
            let _ = fs::write(format!("{dir}/cgroup.subtree_control"), c);
        }
    }
    Ok(())
}

/// Stops or resumes every exec. Returns once the kernel reports the state,
/// or after a second.
pub fn freeze_all(freeze: bool) {
    let _ = fs::write(format!("{ROOT}/cgroup.freeze"), if freeze { "1" } else { "0" });
    let want = if freeze { "frozen 1" } else { "frozen 0" };
    for _ in 0..1000 {
        match fs::read_to_string(format!("{ROOT}/cgroup.events")) {
            Ok(ev) if !ev.lines().any(|l| l == want) => std::thread::sleep(Duration::from_millis(1)),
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
