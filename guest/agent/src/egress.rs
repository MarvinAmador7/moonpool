//! The loopback egress forwarder (SPEC §2, §5.1 mode 1).
//!
//! The guest has no network device, only `lo`. A tool that should reach an
//! API is given a base URL on `http://127.0.0.1:3128/<capability>`; this
//! module accepts those TCP connections and relays each one, byte for byte,
//! to the helper's broker on host vsock port 3.
//!
//! It parses nothing and decides nothing. Policy, credentials and limits are
//! on the host (§5.2, rule 1): a guest that replaces this forwarder, or dials
//! vsock port 3 itself, reaches the same broker with the same rules.
//!
//! It holds no randomness and no state besides its sockets. The listening
//! socket survives a snapshot and a restore; connections that were open do
//! not (§4.1), and each relay ends when its vsock end is reset.

use crate::log;
use std::io;
use std::net::{Ipv4Addr, Shutdown, SocketAddrV4, TcpListener, TcpStream};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;

pub const LISTEN_PORT: u16 = 3128;
/// The host's broker.
pub const HOST_PORT: u32 = 3;
const HOST_CID: u32 = 2;
/// Relays at once. Each is two small threads of PID 1; the host has its own cap.
const MAX_RELAYS: usize = 128;
const BUF: usize = 64 * 1024;

static RELAYS: AtomicUsize = AtomicUsize::new(0);

/// Brings `lo` up. The kernel gives it 127.0.0.1 by itself.
fn loopback_up() -> io::Result<()> {
    #[repr(C)]
    struct IfReq {
        name: [u8; 16],
        flags: libc::c_short,
        pad: [u8; 22],
    }
    unsafe {
        let fd = libc::socket(libc::AF_INET, libc::SOCK_DGRAM | libc::SOCK_CLOEXEC, 0);
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let fd = OwnedFd::from_raw_fd(fd);
        let mut req = IfReq {
            name: [0; 16],
            flags: 0,
            pad: [0; 22],
        };
        req.name[..2].copy_from_slice(b"lo");
        if libc::ioctl(fd.as_raw_fd(), libc::SIOCGIFFLAGS as _, &mut req) < 0 {
            return Err(io::Error::last_os_error());
        }
        req.flags |= (libc::IFF_UP | libc::IFF_RUNNING) as libc::c_short;
        if libc::ioctl(fd.as_raw_fd(), libc::SIOCSIFFLAGS as _, &req) < 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

fn dial_host() -> io::Result<OwnedFd> {
    unsafe {
        let fd = libc::socket(libc::AF_VSOCK, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0);
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let fd = OwnedFd::from_raw_fd(fd);
        let mut addr: libc::sockaddr_vm = std::mem::zeroed();
        addr.svm_family = libc::AF_VSOCK as libc::sa_family_t;
        addr.svm_port = HOST_PORT;
        addr.svm_cid = HOST_CID;
        let len = std::mem::size_of::<libc::sockaddr_vm>() as libc::socklen_t;
        if libc::connect(
            fd.as_raw_fd(),
            &addr as *const _ as *const libc::sockaddr,
            len,
        ) < 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(fd)
    }
}

fn read(fd: RawFd, buf: &mut [u8]) -> isize {
    loop {
        let n = unsafe { libc::read(fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len()) };
        if n < 0 && io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
            continue;
        }
        return n;
    }
}

fn write_all(fd: RawFd, mut data: &[u8]) -> bool {
    while !data.is_empty() {
        // MSG_NOSIGNAL: a peer that went away is an error here, not a signal to PID 1.
        let n = unsafe {
            libc::send(
                fd,
                data.as_ptr() as *const libc::c_void,
                data.len(),
                libc::MSG_NOSIGNAL,
            )
        };
        if n < 0 {
            if io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            return false;
        }
        data = &data[n as usize..];
    }
    true
}

fn shut(fd: RawFd, how: libc::c_int) {
    unsafe { libc::shutdown(fd, how) };
}

/// Copies `from` to `to` until `from` ends. True when it ended cleanly.
fn pump(from: RawFd, to: RawFd) -> bool {
    let mut buf = vec![0u8; BUF];
    loop {
        let n = read(from, &mut buf);
        if n == 0 {
            return true;
        }
        if n < 0 || !write_all(to, &buf[..n as usize]) {
            return false;
        }
    }
}

fn relay(client: TcpStream, host: OwnedFd) {
    let client = Arc::new(client);
    let host = Arc::new(host);
    let host_done = Arc::new(AtomicBool::new(false));
    let up_done = Arc::new(AtomicBool::new(false));

    // Host to client, on a second thread. When the host is done there is
    // nothing more to relay: the client gets end of stream.
    let down = {
        let (client, host, host_done, up_done) = (
            client.clone(),
            host.clone(),
            host_done.clone(),
            up_done.clone(),
        );
        std::thread::Builder::new()
            .stack_size(128 * 1024)
            .spawn(move || {
                pump(host.as_raw_fd(), client.as_raw_fd());
                host_done.store(true, Ordering::SeqCst);
                let _ = client.shutdown(Shutdown::Write);
                shut(host.as_raw_fd(), libc::SHUT_RD);
                // A client that neither closes nor sends must not hold a relay for ever.
                for _ in 0..50 {
                    if up_done.load(Ordering::SeqCst) {
                        return;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(100));
                }
                let _ = client.shutdown(Shutdown::Both);
            })
    };
    let Ok(down) = down else {
        return;
    };

    // Client to host, on this thread.
    let clean = pump(client.as_raw_fd(), host.as_raw_fd());
    if clean && !host_done.load(Ordering::SeqCst) {
        // The client finished sending and may still be waiting for an answer.
        shut(host.as_raw_fd(), libc::SHUT_WR);
    } else if host_done.load(Ordering::SeqCst) {
        // The host answered and closed while the client was still sending
        // (a refusal, usually). Read what the client has left for a moment,
        // so closing does not reset the connection under the answer.
        let tv = libc::timeval {
            tv_sec: 2,
            tv_usec: 0,
        };
        unsafe {
            libc::setsockopt(
                client.as_raw_fd(),
                libc::SOL_SOCKET,
                libc::SO_RCVTIMEO,
                &tv as *const _ as *const libc::c_void,
                std::mem::size_of::<libc::timeval>() as libc::socklen_t,
            );
        }
        let mut sink = vec![0u8; BUF];
        let mut left: usize = 64 << 20;
        while left > 0 {
            let n = read(client.as_raw_fd(), &mut sink);
            if n <= 0 {
                break;
            }
            left -= (n as usize).min(left);
        }
    } else {
        // An error on either side: end both directions.
        shut(host.as_raw_fd(), libc::SHUT_RDWR);
        let _ = client.shutdown(Shutdown::Both);
    }
    up_done.store(true, Ordering::SeqCst);
    let _ = down.join();
}

/// Starts the forwarder. Failure is logged and leaves the guest without
/// egress, which is its state without a policy anyway.
pub fn start() {
    if let Err(e) = loopback_up() {
        log(&format!("egress: cannot bring lo up: {e}; no forwarder"));
        return;
    }
    let listener = match TcpListener::bind(SocketAddrV4::new(Ipv4Addr::LOCALHOST, LISTEN_PORT)) {
        Ok(l) => l,
        Err(e) => {
            log(&format!(
                "egress: cannot listen on 127.0.0.1:{LISTEN_PORT}: {e}; no forwarder"
            ));
            return;
        }
    };
    let spawned = std::thread::Builder::new()
        .stack_size(128 * 1024)
        .spawn(move || loop {
            let client = match listener.accept() {
                Ok((c, _)) => c,
                Err(_) => {
                    // Out of descriptors, most likely. Do not spin.
                    std::thread::sleep(std::time::Duration::from_millis(50));
                    continue;
                }
            };
            if RELAYS.load(Ordering::SeqCst) >= MAX_RELAYS {
                continue; // dropping it closes it
            }
            let _ = client.set_nodelay(true);
            RELAYS.fetch_add(1, Ordering::SeqCst);
            let started = std::thread::Builder::new()
                .stack_size(128 * 1024)
                .spawn(move || {
                    let _ = std::panic::catch_unwind(move || {
                        // No host listener (a helper without a broker) or a refusal
                        // ends here: the client sees the connection close.
                        if let Ok(host) = dial_host() {
                            relay(client, host);
                        }
                    });
                    RELAYS.fetch_sub(1, Ordering::SeqCst);
                });
            if started.is_err() {
                RELAYS.fetch_sub(1, Ordering::SeqCst);
            }
        });
    if let Err(e) = spawned {
        log(&format!("egress: cannot start the forwarder thread: {e}"));
    }
}
