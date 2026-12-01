//! One change in a workspace, as `ws.diff` lists it and `ws.export` packs it.

use moonpool_proto::msg::ChangeKind;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

pub struct Entry {
    /// Relative to the workspace root.
    pub path: PathBuf,
    pub kind: ChangeKind,
    pub bytes: u64,
    /// Where the new content is, for added and modified entries.
    pub src: Option<PathBuf>,
    /// File type bits of the new entry (`S_IFMT`), 0 for deletions.
    pub fmt: libc::mode_t,
}

/// How a path is reported losslessly: its display string, and, only when the
/// path is not valid UTF-8, base64 of its raw bytes so the exact name can
/// still be recovered. For a UTF-8 path the display string is the path itself
/// and there are no bytes; otherwise the string is lossy (U+FFFD for the bad
/// bytes) and the base64 carries the original. Feeds `Change::path_bytes` and
/// the manifest's `deletedBytes`.
pub fn path_repr(path: &Path) -> (String, Option<String>) {
    match path.to_str() {
        Some(s) => (s.to_owned(), None),
        None => (
            path.to_string_lossy().into_owned(),
            Some(base64_encode(path.as_os_str().as_bytes())),
        ),
    }
}

/// Standard base64 (with padding). The inverse of `sys::base64_decode`.
pub fn base64_encode(data: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
    for chunk in data.chunks(3) {
        let b1 = *chunk.get(1).unwrap_or(&0) as u32;
        let b2 = *chunk.get(2).unwrap_or(&0) as u32;
        let n = ((chunk[0] as u32) << 16) | (b1 << 8) | b2;
        out.push(T[(n >> 18) as usize & 63] as char);
        out.push(T[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 {
            T[(n >> 6) as usize & 63] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            T[n as usize & 63] as char
        } else {
            '='
        });
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::OsStr;

    #[test]
    fn base64_matches_a_known_vector() {
        assert_eq!(base64_encode(b""), "");
        assert_eq!(base64_encode(b"f"), "Zg==");
        assert_eq!(base64_encode(b"fo"), "Zm8=");
        assert_eq!(base64_encode(b"foo"), "Zm9v");
        assert_eq!(base64_encode(b"foob"), "Zm9vYg==");
        // The bytes of the non-UTF-8 path "a\xffb".
        assert_eq!(base64_encode(b"a\xffb"), "Yf9i");
    }

    #[test]
    fn path_repr_only_adds_bytes_for_non_utf8() {
        let (s, b) = path_repr(Path::new("src/a.ts"));
        assert_eq!(s, "src/a.ts");
        assert!(b.is_none());
        let bad = PathBuf::from(OsStr::from_bytes(b"a\xffb"));
        let (s, b) = path_repr(&bad);
        assert!(s.contains('\u{fffd}'));
        assert_eq!(b.as_deref(), Some("Yf9i"));
    }
}
