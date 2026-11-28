//! mpkrun: one Moonpool guest on libkrun's HVF backend.
//!
//!   mpkrun --kernel Image --initrd initramfs.cpio --disk disk.img --sock agent.sock --ctl ctl.sock
//!          [--cpus 4] [--mem-mib 4096] [--cmdline "..."] [--console console.log]
//!          [--balloon default|replace] [--direct-io] [--log error|warn|info|debug]
//!
//! `--sock`: the unix socket that reaches the guest agent's vsock port 1 (libkrun listens on it).
//! `--ctl`: a unix socket taking one line per connection and answering one JSON line:
//!   stats | pause | resume | park PATH [sparse] [nocache] | wake PATH [shared] [anonholes]
//! `park` and `wake` need the libkrun patch in ../libkrun-park-wake.patch.

use std::fs::File;
use std::io::{BufRead, BufReader, Write};
use std::os::fd::AsFd;
use std::os::unix::net::UnixListener;
use std::time::Instant;

use krun::{
    BalloonDevice, BlockDevice, ConsoleDevice, DiskFormat, FreePageReportingMode, KernelFormat, LogLevel, LogOptions, LogStyle,
    MmioDeviceManager, Payload, RngDevice, TermSize, TsiFlags, VmmBuilder, VmmHandle, VsockDevice,
};

fn arg(args: &[String], name: &str) -> Option<String> {
    args.iter().position(|a| a == name).and_then(|i| args.get(i + 1).cloned())
}

/// phys_footprint and resident size of this process, in bytes.
fn footprint() -> (u64, u64) {
    // struct rusage_info_v4 is 296 bytes; ri_resident_size is at 80, ri_phys_footprint at 72.
    let mut buf = [0u64; 64];
    unsafe extern "C" {
        fn proc_pid_rusage(pid: i32, flavor: i32, buffer: *mut u64) -> i32;
    }
    // SAFETY: the buffer is larger than rusage_info_v4.
    let rc = unsafe { proc_pid_rusage(std::process::id() as i32, 4, buf.as_mut_ptr()) };
    if rc != 0 {
        return (0, 0);
    }
    // ri_uuid[16], then u64 fields: user_time, system_time, pkg_idle_wkups, interrupt_wkups,
    // pageins, wired_size, resident_size, phys_footprint, ...
    (buf[2 + 7], buf[2 + 6])
}

fn err_json(e: &dyn std::fmt::Debug) -> String {
    format!("{{\"error\":\"{}\"}}", format!("{e:?}").replace(['"', '\\'], "'"))
}

fn serve_ctl(path: String, handle: VmmHandle, started: Instant) {
    let _ = std::fs::remove_file(&path);
    let listener = UnixListener::bind(&path).expect("bind ctl socket");
    for conn in listener.incoming() {
        let Ok(mut conn) = conn else { continue };
        let mut line = String::new();
        if BufReader::new(&conn).read_line(&mut line).is_err() {
            continue;
        }
        let words: Vec<&str> = line.split_whitespace().collect();
        let t0 = Instant::now();
        let answer = match words.as_slice() {
            ["stats"] => {
                let (fp, rss) = footprint();
                format!(
                    "{{\"footprintBytes\":{fp},\"residentBytes\":{rss},\"upMs\":{}}}",
                    started.elapsed().as_millis()
                )
            }
            ["pause"] => match handle.pause() {
                Ok(()) => "{\"queued\":true}".to_string(),
                Err(e) => err_json(&e),
            },
            ["resume"] => match handle.resume() {
                Ok(()) => "{\"queued\":true}".to_string(),
                Err(e) => err_json(&e),
            },
            #[cfg(feature = "parkwake")]
            ["park", file, opts @ ..] => {
                match handle.park(file, opts.contains(&"sparse"), opts.contains(&"nocache")) {
                    Ok(json) => json,
                    Err(e) => err_json(&e),
                }
            }
            #[cfg(feature = "parkwake")]
            ["wake", file, opts @ ..] => match handle.wake(file, opts.contains(&"shared"), opts.contains(&"anonholes")) {
                Ok(json) => json,
                Err(e) => err_json(&e),
            },
            _ => "{\"error\":\"unknown command\"}".to_string(),
        };
        let (fp, rss) = footprint();
        let _ = writeln!(
            conn,
            "{{\"ctlMs\":{:.3},\"footprintAfter\":{fp},\"residentAfter\":{rss},\"result\":{answer}}}",
            t0.elapsed().as_secs_f64() * 1000.0
        );
    }
}

fn main() {
    let started = Instant::now();
    let args: Vec<String> = std::env::args().collect();
    let need = |n: &str| arg(&args, n).unwrap_or_else(|| panic!("missing {n}"));
    let kernel = need("--kernel");
    let initrd = need("--initrd");
    let disk = need("--disk");
    let sock = need("--sock");
    let ctl = need("--ctl");
    let cpus: u8 = arg(&args, "--cpus").map_or(4, |s| s.parse().unwrap());
    let mem_mib: u32 = arg(&args, "--mem-mib").map_or(4096, |s| s.parse().unwrap());
    let cmdline = arg(&args, "--cmdline")
        .unwrap_or_else(|| "console=hvc0 quiet panic=-1 init_on_free=1".to_string());
    let console_path = arg(&args, "--console").unwrap_or_else(|| "/dev/null".to_string());

    if let Some(level) = arg(&args, "--log") {
        let level = match level.as_str() {
            "debug" => LogLevel::Debug,
            "info" => LogLevel::Info,
            "warn" => LogLevel::Warn,
            _ => LogLevel::Error,
        };
        let _ = krun::init_log(None, level, LogStyle::Never, LogOptions::empty());
    }

    let console_file: &'static File = Box::leak(Box::new(
        File::options().append(true).create(true).open(&console_path).expect("open console log"),
    ));

    let mut devices = MmioDeviceManager::new();
    let mut cb = ConsoleDevice::builder();
    cb.add_inout_port("console", None, Some(console_file.as_fd()), Some(&TermSize { cols: 120, rows: 40 }))
        .expect("console port");
    devices.add(cb.build().expect("console"));

    let mut blk = BlockDevice::new("root", &disk, DiskFormat::Raw).expect("block device");
    if args.iter().any(|a| a == "--direct-io") {
        blk.set_direct_io(true);
    }
    devices.add(blk);

    let _ = std::fs::remove_file(&sock);
    let mut vsock = VsockDevice::new(3, TsiFlags::empty()).expect("vsock");
    vsock.add_unix_port(1, &sock, true);
    devices.add(vsock);

    devices.add(RngDevice::new().expect("rng"));
    // --balloon default|replace: virtio-balloon with free page reporting. "replace" has libkrun
    // swap the reported pages for fresh memory, which is what gives them back to macOS.
    if let Some(mode) = arg(&args, "--balloon") {
        let mut balloon = BalloonDevice::new().expect("balloon");
        if mode == "replace" {
            balloon.set_free_page_reporting_mode(FreePageReportingMode::Replace);
        }
        devices.add(balloon);
    }

    let payload = Payload::load_external(&kernel, KernelFormat::Raw, Some(&initrd), &cmdline)
        .expect("payload");
    let vmm = VmmBuilder::new()
        .vcpus(cpus)
        .unwrap()
        .ram_mib(mem_mib)
        .unwrap()
        .payload(payload)
        .devices(devices)
        .build()
        .expect("build vmm");
    let handle = vmm.handle().expect("vmm handle");
    std::thread::spawn(move || serve_ctl(ctl, handle, started));
    eprintln!("mpkrun: built in {:.1} ms, running", started.elapsed().as_secs_f64() * 1000.0);
    vmm.run();
}
