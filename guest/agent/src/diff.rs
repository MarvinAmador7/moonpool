//! What changed in a workspace, read from overlay upper directories.
//!
//! The walk is given two stacks of layer directories, each top first:
//! `ups`, the layers whose changes are wanted (one for `diff`, several for
//! `changedSince` and `export`), and `lows`, everything beneath them down to
//! the base directory. Both are resolved the way overlayfs resolves a name:
//! the top layer that has it wins, a whiteout (character device 0/0) hides
//! everything under it, and an opaque directory hides the directories under
//! it. So:
//!
//! - a whiteout over something the lower stack has is `deleted`;
//! - a file is `modified` if the lower stack has the name, else `added`;
//! - a directory is `added` if the lower stack has none there, and is not
//!   reported when it only merges with a lower one;
//! - an opaque directory over a lower one was deleted and made again: what
//!   the lower one held and the new one doesn't is `deleted`.
//!
//! This depends on `redirect_dir=off` and `metacopy=off` (see `sys::overlay`).

use crate::sys;
use moonpool_proto::msg::ChangeKind;
use std::collections::BTreeSet;
use std::ffi::{OsStr, OsString};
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

enum Found {
    Absent,
    Whiteout,
    File(PathBuf, libc::stat),
    /// The directories that merge at this name, top first.
    Dir(Vec<PathBuf>),
}

/// Resolves `name` in a stack of directories. The flag is true if the
/// result hides whatever lies under this stack.
fn lookup(dirs: &[PathBuf], name: &OsStr) -> (Found, bool) {
    let mut merged: Vec<PathBuf> = Vec::new();
    for d in dirs {
        let p = d.join(name);
        let Ok(st) = sys::lstat(&p) else { continue };
        if sys::is_dir(&st) {
            let opaque = sys::is_opaque(&p);
            merged.push(p);
            if opaque {
                return (Found::Dir(merged), true);
            }
            continue;
        }
        // A whiteout or a file ends the search. Under directories already
        // found it only stops the merge.
        if !merged.is_empty() {
            return (Found::Dir(merged), true);
        }
        if sys::is_whiteout(&st) {
            return (Found::Whiteout, true);
        }
        return (Found::File(p, st), true);
    }
    if merged.is_empty() {
        (Found::Absent, false)
    } else {
        (Found::Dir(merged), false)
    }
}

fn names(dirs: &[PathBuf]) -> BTreeSet<OsString> {
    let mut out = BTreeSet::new();
    for d in dirs {
        if let Ok(rd) = std::fs::read_dir(d) {
            for e in rd.flatten() {
                out.insert(e.file_name());
            }
        }
    }
    out
}

/// Calls `emit` for every change, in path order.
pub fn walk(ups: &[PathBuf], lows: &[PathBuf], emit: &mut dyn FnMut(Entry)) {
    walk_dir(Path::new(""), ups, lows, false, emit);
}

fn walk_dir(rel: &Path, ups: &[PathBuf], lows: &[PathBuf], replaced: bool, emit: &mut dyn FnMut(Entry)) {
    let upper_names = names(ups);
    for name in &upper_names {
        let (up, hides) = lookup(ups, name);
        let low = if lows.is_empty() { Found::Absent } else { lookup(lows, name).0 };
        let path = rel.join(name);
        match up {
            Found::Absent => {}
            Found::Whiteout => {
                if matches!(low, Found::File(..) | Found::Dir(..)) {
                    emit(Entry { path, kind: ChangeKind::Deleted, bytes: 0, src: None, fmt: 0 });
                }
            }
            Found::File(src, st) => {
                let fmt = st.st_mode & libc::S_IFMT;
                let kind = match low {
                    Found::File(..) | Found::Dir(..) => ChangeKind::Modified,
                    _ => ChangeKind::Added,
                };
                let bytes = if fmt == libc::S_IFREG || fmt == libc::S_IFLNK { st.st_size as u64 } else { 0 };
                emit(Entry { path, kind, bytes, src: Some(src), fmt });
            }
            Found::Dir(dirs) => match low {
                Found::Dir(low_dirs) => walk_dir(&path, &dirs, &low_dirs, replaced || hides, emit),
                other => {
                    let kind = if matches!(other, Found::File(..)) { ChangeKind::Modified } else { ChangeKind::Added };
                    emit(Entry { path: path.clone(), kind, bytes: 0, src: Some(dirs[0].clone()), fmt: libc::S_IFDIR });
                    walk_dir(&path, &dirs, &[], false, emit);
                }
            },
        }
    }
    if replaced {
        for name in names(lows) {
            if upper_names.contains(&name) {
                continue;
            }
            if matches!(lookup(lows, &name).0, Found::File(..) | Found::Dir(..)) {
                emit(Entry { path: rel.join(&name), kind: ChangeKind::Deleted, bytes: 0, src: None, fmt: 0 });
            }
        }
    }
}

/// Entries in one upper directory that are not directories: files written
/// and names deleted. Cheap (no lower lookups), used for `changed` counts.
pub fn count(upper: &Path) -> u64 {
    let mut n = 0;
    let mut stack = vec![upper.to_path_buf()];
    while let Some(d) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&d) else { continue };
        for e in rd.flatten() {
            match e.file_type() {
                Ok(t) if t.is_dir() => stack.push(e.path()),
                _ => n += 1,
            }
        }
    }
    n
}
