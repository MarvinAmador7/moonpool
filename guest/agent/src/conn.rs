//! One vsock connection: frames in, frames out, and the error type every
//! request handler returns.

use moonpool_proto::frame::{self, FrameError, FrameType};
use moonpool_proto::msg::Response;
use serde_json::Value;
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, OwnedFd};
use std::sync::{Arc, Mutex};

/// A refusal: a stable code for programs and a message that says what was
/// refused and what to do instead (SPEC §3.4, "errors teach").
#[derive(Debug)]
pub struct Fail {
    pub code: &'static str,
    pub msg: String,
}

impl Fail {
    pub fn new(code: &'static str, msg: impl Into<String>) -> Fail {
        Fail {
            code,
            msg: msg.into(),
        }
    }
    pub fn bad(msg: impl Into<String>) -> Fail {
        Fail::new("bad_request", msg)
    }
    pub fn state(msg: impl Into<String>) -> Fail {
        Fail::new("invalid_state", msg)
    }
    pub fn not_found(msg: impl Into<String>) -> Fail {
        Fail::new("not_found", msg)
    }
}

impl From<io::Error> for Fail {
    fn from(e: io::Error) -> Fail {
        Fail::new("io", e.to_string())
    }
}

pub type R<T> = Result<T, Fail>;

pub type Writer = Arc<Mutex<File>>;

pub fn send(w: &Writer, ty: FrameType, payload: &[u8]) -> io::Result<()> {
    let mut g = w.lock().unwrap_or_else(|e| e.into_inner());
    frame::write_frame(&mut *g, ty, payload)
}

pub fn send_json(w: &Writer, v: &impl serde::Serialize) -> io::Result<()> {
    let bytes = serde_json::to_vec(v).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    send(w, FrameType::Json, &bytes)
}

pub struct Conn {
    pub r: File,
    pub w: Writer,
}

impl Conn {
    pub fn new(fd: OwnedFd) -> io::Result<Conn> {
        let r = File::from(fd.try_clone()?);
        Ok(Conn {
            r,
            w: Arc::new(Mutex::new(File::from(fd))),
        })
    }

    pub fn read(&mut self, payload: &mut Vec<u8>) -> Result<Option<FrameType>, FrameError> {
        frame::read_frame(&mut self.r, payload)
    }

    pub fn ok(&self, id: &Value, result: Value) -> io::Result<()> {
        send(
            &self.w,
            FrameType::Json,
            &Response::ok(id.clone(), result).to_bytes(),
        )
    }

    pub fn fail(&self, id: &Value, f: &Fail) -> io::Result<()> {
        send(
            &self.w,
            FrameType::Json,
            &Response::err(id.clone(), f.code, f.msg.clone()).to_bytes(),
        )
    }

    /// Ends the connection in both directions; a thread blocked reading it
    /// wakes with end of stream.
    pub fn shutdown(&self) {
        unsafe { libc::shutdown(self.r.as_raw_fd(), libc::SHUT_RDWR) };
    }
}

/// Type-4 frames as a byte stream to write. Call `finish` at the end.
pub struct DataWriter {
    w: Writer,
    buf: Vec<u8>,
    pub total: u64,
}

const CHUNK: usize = 256 * 1024;

impl DataWriter {
    pub fn new(w: Writer) -> DataWriter {
        DataWriter {
            w,
            buf: Vec::with_capacity(CHUNK),
            total: 0,
        }
    }
    pub fn finish(&mut self) -> io::Result<()> {
        self.flush()
    }
}

impl Write for DataWriter {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        let room = CHUNK - self.buf.len();
        let n = data.len().min(room);
        self.buf.extend_from_slice(&data[..n]);
        self.total += n as u64;
        if self.buf.len() == CHUNK {
            self.flush()?;
        }
        Ok(n)
    }
    fn flush(&mut self) -> io::Result<()> {
        if !self.buf.is_empty() {
            send(&self.w, FrameType::Data, &self.buf)?;
            self.buf.clear();
        }
        Ok(())
    }
}

/// Type-4 frames as a byte stream to read. An empty frame is the end; so is
/// reaching `limit` bytes, when one was given.
pub struct DataReader<'a> {
    conn: &'a mut Conn,
    buf: Vec<u8>,
    pos: usize,
    done: bool,
    left: Option<u64>,
    pub total: u64,
}

impl<'a> DataReader<'a> {
    pub fn new(conn: &'a mut Conn, limit: Option<u64>) -> DataReader<'a> {
        DataReader {
            conn,
            buf: Vec::new(),
            pos: 0,
            done: limit == Some(0),
            left: limit,
            total: 0,
        }
    }

    /// Reads and drops what is left of the stream, so the answer is not
    /// written while the peer is still sending.
    pub fn drain(&mut self) -> io::Result<()> {
        let mut sink = [0u8; 8192];
        while self.read(&mut sink)? > 0 {}
        Ok(())
    }
}

impl Read for DataReader<'_> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        while self.pos == self.buf.len() {
            if self.done {
                return Ok(0);
            }
            match self.conn.read(&mut self.buf) {
                Ok(Some(FrameType::Data)) => {
                    self.pos = 0;
                    if self.buf.is_empty() {
                        self.done = true;
                    }
                }
                Ok(Some(other)) => {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!("expected a type-4 data frame, got type {}", other as u8),
                    ))
                }
                Ok(None) => return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "the connection closed before the data ended (send an empty type-4 frame last)",
                )),
                Err(e) => return Err(e.into()),
            }
        }
        let mut n = out.len().min(self.buf.len() - self.pos);
        if let Some(left) = self.left {
            n = n.min(left as usize);
        }
        out[..n].copy_from_slice(&self.buf[self.pos..self.pos + n]);
        self.pos += n;
        self.total += n as u64;
        if let Some(left) = self.left.as_mut() {
            *left -= n as u64;
            if *left == 0 {
                // Whatever else the frame held is not ours.
                self.done = true;
                self.pos = self.buf.len();
            }
        }
        Ok(n)
    }
}
