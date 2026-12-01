//! Framing, the same on the helper socket (SPEC §3.2) and on vsock (§3.5):
//!
//! ```text
//! u32 length (big-endian) | u8 type | payload
//! ```
//!
//! `length` counts the type byte and the payload and may not exceed 1 MiB.
//! A frame with a zero length, a length over the limit or an unknown type is
//! an error, and the caller closes the connection. Nothing here panics or
//! allocates more than one frame, whatever the input.

use std::fmt;
use std::io::{self, Read, Write};

/// Largest value of the length field: the type byte plus the payload.
pub const MAX_FRAME_LEN: usize = 1 << 20;
/// Largest payload of one frame.
pub const MAX_PAYLOAD: usize = MAX_FRAME_LEN - 1;
/// Length field plus type byte.
pub const HEADER_LEN: usize = 5;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum FrameType {
    /// A JSON request, response or event.
    Json = 0,
    /// Bytes for the process's stdin. An empty one closes stdin.
    Stdin = 1,
    Stdout = 2,
    Stderr = 3,
    /// Copy or patch data.
    Data = 4,
}

impl FrameType {
    pub fn from_u8(b: u8) -> Option<FrameType> {
        Some(match b {
            0 => FrameType::Json,
            1 => FrameType::Stdin,
            2 => FrameType::Stdout,
            3 => FrameType::Stderr,
            4 => FrameType::Data,
            _ => return None,
        })
    }
}

#[derive(Debug)]
pub enum FrameError {
    Io(io::Error),
    /// The length field was 0 or over `MAX_FRAME_LEN`.
    BadLength(u32),
    UnknownType(u8),
    /// The stream ended inside a frame.
    Truncated,
    /// A payload handed to the encoder was over `MAX_PAYLOAD`.
    TooLarge(usize),
}

impl fmt::Display for FrameError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FrameError::Io(e) => write!(f, "frame i/o: {e}"),
            FrameError::BadLength(n) => {
                write!(f, "frame length {n} is outside 1..={MAX_FRAME_LEN}")
            }
            FrameError::UnknownType(t) => write!(f, "unknown frame type {t}"),
            FrameError::Truncated => write!(f, "stream ended inside a frame"),
            FrameError::TooLarge(n) => {
                write!(
                    f,
                    "payload of {n} bytes is over the {MAX_PAYLOAD} byte limit"
                )
            }
        }
    }
}

impl std::error::Error for FrameError {}

impl From<io::Error> for FrameError {
    fn from(e: io::Error) -> Self {
        FrameError::Io(e)
    }
}

impl From<FrameError> for io::Error {
    fn from(e: FrameError) -> Self {
        match e {
            FrameError::Io(e) => e,
            FrameError::Truncated => io::Error::new(io::ErrorKind::UnexpectedEof, e.to_string()),
            other => io::Error::new(io::ErrorKind::InvalidData, other.to_string()),
        }
    }
}

/// Checks a header and returns the frame's type and payload length.
pub fn parse_header(h: &[u8; HEADER_LEN]) -> Result<(FrameType, usize), FrameError> {
    let len = u32::from_be_bytes([h[0], h[1], h[2], h[3]]);
    if len == 0 || len as usize > MAX_FRAME_LEN {
        return Err(FrameError::BadLength(len));
    }
    let ty = FrameType::from_u8(h[4]).ok_or(FrameError::UnknownType(h[4]))?;
    Ok((ty, len as usize - 1))
}

/// The header for a payload of `len` bytes.
pub fn header(ty: FrameType, len: usize) -> Result<[u8; HEADER_LEN], FrameError> {
    if len > MAX_PAYLOAD {
        return Err(FrameError::TooLarge(len));
    }
    let n = (len as u32 + 1).to_be_bytes();
    Ok([n[0], n[1], n[2], n[3], ty as u8])
}

/// One whole frame as bytes.
pub fn encode(ty: FrameType, payload: &[u8]) -> Result<Vec<u8>, FrameError> {
    let h = header(ty, payload.len())?;
    let mut out = Vec::with_capacity(HEADER_LEN + payload.len());
    out.extend_from_slice(&h);
    out.extend_from_slice(payload);
    Ok(out)
}

/// Writes one frame with a single `write_all`, so frames from several
/// threads don't interleave as long as each call holds the writer.
pub fn write_frame<W: Write>(w: &mut W, ty: FrameType, payload: &[u8]) -> io::Result<()> {
    let buf = encode(ty, payload)?;
    w.write_all(&buf)
}

/// Reads one frame into `payload` (cleared first). `Ok(None)` is a clean end
/// of stream on a frame boundary.
pub fn read_frame<R: Read>(
    r: &mut R,
    payload: &mut Vec<u8>,
) -> Result<Option<FrameType>, FrameError> {
    payload.clear();
    let mut h = [0u8; HEADER_LEN];
    let mut got = 0;
    while got < HEADER_LEN {
        match r.read(&mut h[got..]) {
            Ok(0) if got == 0 => return Ok(None),
            Ok(0) => return Err(FrameError::Truncated),
            Ok(n) => got += n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(FrameError::Io(e)),
        }
    }
    let (ty, len) = parse_header(&h)?;
    // Grow as the bytes arrive: a peer that announces 1 MiB and sends
    // nothing costs no memory.
    let mut limited = r.take(len as u64);
    match limited.read_to_end(payload) {
        Ok(n) if n == len => Ok(Some(ty)),
        Ok(_) => Err(FrameError::Truncated),
        Err(e) => Err(FrameError::Io(e)),
    }
}

/// Incremental decoder for callers that get bytes in arbitrary pieces.
#[derive(Default)]
pub struct Decoder {
    buf: Vec<u8>,
    failed: bool,
}

impl Decoder {
    pub fn new() -> Decoder {
        Decoder::default()
    }

    pub fn push(&mut self, bytes: &[u8]) {
        if !self.failed {
            self.buf.extend_from_slice(bytes);
        }
    }

    /// The next whole frame, `Ok(None)` if more bytes are needed. After an
    /// error every later call returns `Truncated`: the stream is dead.
    pub fn next_frame(&mut self) -> Result<Option<(FrameType, Vec<u8>)>, FrameError> {
        if self.failed {
            return Err(FrameError::Truncated);
        }
        if self.buf.len() < HEADER_LEN {
            return Ok(None);
        }
        let mut h = [0u8; HEADER_LEN];
        h.copy_from_slice(&self.buf[..HEADER_LEN]);
        let (ty, len) = match parse_header(&h) {
            Ok(v) => v,
            Err(e) => {
                self.failed = true;
                self.buf = Vec::new();
                return Err(e);
            }
        };
        if self.buf.len() < HEADER_LEN + len {
            return Ok(None);
        }
        let payload = self.buf[HEADER_LEN..HEADER_LEN + len].to_vec();
        self.buf.drain(..HEADER_LEN + len);
        Ok(Some((ty, payload)))
    }

    /// Bytes held that don't make a whole frame yet.
    pub fn pending(&self) -> usize {
        self.buf.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn read_all(bytes: &[u8]) -> Result<Vec<(FrameType, Vec<u8>)>, FrameError> {
        let mut c = Cursor::new(bytes);
        let mut out = Vec::new();
        let mut p = Vec::new();
        while let Some(ty) = read_frame(&mut c, &mut p)? {
            out.push((ty, p.clone()));
        }
        Ok(out)
    }

    #[test]
    fn round_trip_every_type() {
        let mut wire = Vec::new();
        for (i, ty) in [
            FrameType::Json,
            FrameType::Stdin,
            FrameType::Stdout,
            FrameType::Stderr,
            FrameType::Data,
        ]
        .into_iter()
        .enumerate()
        {
            write_frame(&mut wire, ty, &vec![i as u8; i * 7]).unwrap();
        }
        let frames = read_all(&wire).unwrap();
        assert_eq!(frames.len(), 5);
        for (i, (ty, p)) in frames.iter().enumerate() {
            assert_eq!(*ty as u8, i as u8);
            assert_eq!(p, &vec![i as u8; i * 7]);
        }
    }

    #[test]
    fn empty_payload_is_a_frame() {
        let wire = encode(FrameType::Stdin, b"").unwrap();
        assert_eq!(wire, [0, 0, 0, 1, 1]);
        assert_eq!(read_all(&wire).unwrap(), vec![(FrameType::Stdin, vec![])]);
    }

    #[test]
    fn binary_payload_survives() {
        let payload: Vec<u8> = (0..=255u8).cycle().take(70_000).collect();
        let wire = encode(FrameType::Stdout, &payload).unwrap();
        assert_eq!(read_all(&wire).unwrap()[0].1, payload);
    }

    #[test]
    fn largest_frame_is_accepted_and_one_more_is_not() {
        let payload = vec![0xabu8; MAX_PAYLOAD];
        let wire = encode(FrameType::Data, &payload).unwrap();
        assert_eq!(&wire[..4], &(MAX_FRAME_LEN as u32).to_be_bytes());
        assert_eq!(read_all(&wire).unwrap()[0].1.len(), MAX_PAYLOAD);

        assert!(matches!(
            encode(FrameType::Data, &vec![0u8; MAX_PAYLOAD + 1]),
            Err(FrameError::TooLarge(_))
        ));
        let mut sink = Vec::new();
        assert!(write_frame(&mut sink, FrameType::Data, &vec![0u8; MAX_PAYLOAD + 1]).is_err());
        assert!(sink.is_empty());
    }

    #[test]
    fn oversized_length_is_rejected_before_any_payload_is_read() {
        let mut wire = ((MAX_FRAME_LEN as u32) + 1).to_be_bytes().to_vec();
        wire.push(0);
        assert!(
            matches!(read_all(&wire), Err(FrameError::BadLength(n)) if n as usize == MAX_FRAME_LEN + 1)
        );
        let wire = [0xff, 0xff, 0xff, 0xff, 0];
        assert!(matches!(
            read_all(&wire),
            Err(FrameError::BadLength(u32::MAX))
        ));
    }

    #[test]
    fn zero_length_is_rejected() {
        assert!(matches!(
            read_all(&[0, 0, 0, 0, 0]),
            Err(FrameError::BadLength(0))
        ));
    }

    #[test]
    fn unknown_type_is_rejected() {
        for t in [5u8, 6, 0x7f, 0xff] {
            let wire = [0, 0, 0, 1, t];
            assert!(matches!(read_all(&wire), Err(FrameError::UnknownType(x)) if x == t));
        }
    }

    #[test]
    fn truncation_is_an_error_everywhere_but_the_boundary() {
        let wire = encode(FrameType::Json, b"{\"a\":1}").unwrap();
        assert!(read_all(&[]).unwrap().is_empty());
        for cut in 1..wire.len() {
            assert!(
                matches!(read_all(&wire[..cut]), Err(FrameError::Truncated)),
                "cut at {cut}"
            );
        }
        let mut two = wire.clone();
        two.extend_from_slice(&wire[..3]);
        assert!(matches!(read_all(&two), Err(FrameError::Truncated)));
    }

    #[test]
    fn a_huge_announced_length_with_no_data_allocates_nothing() {
        let wire = [0x00, 0x10, 0x00, 0x00, 4]; // 1 MiB announced, nothing sent
        let mut c = Cursor::new(&wire[..]);
        let mut p = Vec::new();
        assert!(matches!(
            read_frame(&mut c, &mut p),
            Err(FrameError::Truncated)
        ));
        assert!(p.capacity() < 4096);
    }

    #[test]
    fn decoder_handles_any_split() {
        let mut wire = Vec::new();
        write_frame(&mut wire, FrameType::Json, b"{}").unwrap();
        write_frame(&mut wire, FrameType::Stdin, b"").unwrap();
        write_frame(&mut wire, FrameType::Data, &[9u8; 300]).unwrap();
        for step in 1..=wire.len() {
            let mut d = Decoder::new();
            let mut got = Vec::new();
            for chunk in wire.chunks(step) {
                d.push(chunk);
                while let Some(f) = d.next_frame().unwrap() {
                    got.push(f);
                }
            }
            assert_eq!(got.len(), 3, "step {step}");
            assert_eq!(got[2].1, vec![9u8; 300]);
            assert_eq!(d.pending(), 0);
        }
    }

    #[test]
    fn decoder_stays_dead_after_an_error() {
        let mut d = Decoder::new();
        d.push(&[0, 0, 0, 2, 9, 0]);
        assert!(matches!(d.next_frame(), Err(FrameError::UnknownType(9))));
        d.push(&encode(FrameType::Json, b"{}").unwrap());
        assert!(d.next_frame().is_err());
        assert_eq!(d.pending(), 0);
    }

    /// A cheap fuzz: no input may panic, hang or yield an over-long payload.
    #[test]
    fn random_bytes_never_panic() {
        let mut seed = 0x9e37_79b9_7f4a_7c15u64;
        let mut next = move || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        for round in 0..20_000 {
            let len = (next() % 64) as usize;
            let mut bytes: Vec<u8> = (0..len).map(|_| next() as u8).collect();
            // Half the rounds get a plausible header so payload paths run too.
            if round % 2 == 0 && bytes.len() >= HEADER_LEN {
                bytes[0] = 0;
                bytes[1] = 0;
                bytes[2] = 0;
                bytes[3] %= 40;
                bytes[4] %= 6;
            }
            if let Ok(frames) = read_all(&bytes) {
                for (_, p) in frames {
                    assert!(p.len() <= MAX_PAYLOAD);
                }
            }
            let mut d = Decoder::new();
            d.push(&bytes);
            while let Ok(Some((_, p))) = d.next_frame() {
                assert!(p.len() <= MAX_PAYLOAD);
            }
        }
    }
}
