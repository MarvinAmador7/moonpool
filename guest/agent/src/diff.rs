//! One change in a workspace, as `ws.diff` lists it and `ws.export` packs it.

use moonpool_proto::msg::ChangeKind;
use std::path::PathBuf;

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
