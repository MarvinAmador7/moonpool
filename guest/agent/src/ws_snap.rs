//! Workspaces on btrfs: a directory tree that stays where it is, with
//! transactions kept as snapshots. guest/README.md has the semantics; this
//! comment has the mechanism.
//!
//! A workspace lives in a btrfs subvolume, its *volume*. The volume is the
//! workspace directory itself, or a directory above it when the image put
//! one there (`/work` for `/work/repo`, so a package cache next to the
//! project shares the subvolume and hard links between them work). The
//! tree is never mounted, moved or replaced: a process keeps its working
//! directory, its open files and its file watches through every operation.
//!
//! On disk, under `/.moonpool/ws/<id>/` (which execs see as an empty,
//! unreadable directory):
//!
//! ```text
//! meta.json      the log: every transaction, its parent, state, snapshot
//! s/t<n>         read-only snapshot of the volume taken when transaction n began
//! s/g<n>         read-only snapshot taken by a `ws.branch` call
//! s/b<n>         branch n: a writable snapshot of its g snapshot
//! ```
//!
//! - **begin** takes a snapshot. **commit** deletes it.
//! - **diff** asks btrfs which inodes were written after the snapshot was
//!   made (`btrfs::touched_since`), finds their paths, and compares those
//!   entries with the snapshot. Its cost follows what changed, not the size
//!   of the tree.
//! - **rollback** computes the same difference and undoes it in place with
//!   ordinary file operations: names the snapshot lacks are removed, names
//!   it has are recreated sharing the snapshot's blocks, and a file that is
//!   still the same inode gets its old bytes back without being replaced.
//!   Every exec is frozen while that runs. The intent is written to
//!   `meta.json` first and the rollback is repeatable, so one interrupted by
//!   a power cut is finished at the next boot.
//! - a **branch**'s exec has `s/b<n>` bound over the volume in its own mount
//!   namespace.

use crate::btrfs::{self, Touched};
use crate::conn::{Fail, R};
use crate::diff::Entry;
use crate::files::{self, ROOT};
use crate::sys;
use crate::tree;
use moonpool_proto::msg::{Change, ChangeKind, TxInfo, TxKind, TxRef, TxState, WsParams};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashMap};
use std::fs;
use std::io;
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::fs::DirEntryExt;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

/// The agent's own view of `/.moonpool` on the rootfs.
pub const STORE: &str = "/run/mp/store";

/// What an exec with `ws` (and maybe `branch`) needs to know.
pub struct ExecView {
    /// The workspace path inside the rootfs; for a branch, its volume.
    pub path: String,
    /// The branch's snapshot to bind over it, for a branch's exec.
    pub branch_mount: Option<String>,
    /// A branch's `cpusEach`, the CPU cap (in vCPUs) to put on this exec's
    /// cgroup. `None` for a non-branch exec or a branch with no cap.
    pub cpus_each: Option<f64>,
    pub tx: u64,
}

const MAX_BRANCHES: u32 = 64;
/// Open transactions nested inside one another. Each holds a snapshot.
const MAX_DEPTH: usize = 400;
/// `begin` and `branch` are refused with less than this free: a snapshot
/// pins every block it shares, so space freed by deleting files does not
/// come back until the snapshot goes.
const MIN_FREE: u64 = 128 << 20;
/// A file that holds space for rollback to use when the disk is full.
const BALLAST: u64 = 64 << 20;

#[derive(Serialize, Deserialize, Clone, Debug)]
struct Tx {
    id: u64,
    name: String,
    parent: Option<u64>,
    at: u64,
    kind: TxKind,
    state: TxState,
    /// A transaction: the snapshot taken when it began. A branch: its
    /// writable snapshot. `None` once it was committed or rolled back.
    snap: Option<String>,
    /// A branch: the read-only snapshot it was made from.
    group: Option<String>,
    /// A branch: the CPU cap (in vCPUs) its execs get, from `ws.branch`'s
    /// `cpusEach`. `None` for a transaction, or a branch with no cap.
    #[serde(default)]
    cpus_each: Option<f64>,
    /// Frozen when the transaction closed; counted live while it is open.
    changed: u64,
}

#[derive(Serialize, Deserialize, Debug)]
struct Meta {
    id: String,
    /// The workspace directory.
    path: String,
    /// The subvolume that holds it.
    volume: String,
    base: String,
    head: u64,
    next_tx: u64,
    txs: Vec<Tx>,
    /// A rollback to this transaction was started and has not finished.
    #[serde(default)]
    rolling_back: Option<u64>,
}

struct Ws {
    meta: Meta,
    dir: PathBuf,
}

#[derive(Default)]
struct Table {
    list: Vec<Ws>,
    next_id: u64,
}

static TABLE: Mutex<Table> = Mutex::new(Table {
    list: Vec::new(),
    next_id: 1,
});

fn table() -> MutexGuard<'static, Table> {
    TABLE.lock().unwrap_or_else(|e| e.into_inner())
}

fn ms_since(t0: f64) -> f64 {
    sys::round3(sys::mono_ms() - t0)
}

fn enospc(e: &io::Error) -> bool {
    matches!(e.raw_os_error(), Some(libc::ENOSPC | libc::EDQUOT))
}

// ---- trees and their differences ---------------------------------------------

/// A subvolume: the live volume, or a snapshot of it.
struct Tree {
    root: PathBuf,
    fd: OwnedFd,
}

impl Tree {
    fn open(root: PathBuf) -> io::Result<Tree> {
        let fd = sys::ctx(btrfs::open_dir(&root), || {
            format!("open {}", root.display())
        })?;
        Ok(Tree { root, fd })
    }
    fn at(&self, rel: &Path) -> PathBuf {
        if rel.as_os_str().is_empty() {
            self.root.clone()
        } else {
            self.root.join(rel)
        }
    }
}

struct Raw {
    /// Relative to the volume.
    path: PathBuf,
    kind: ChangeKind,
    bytes: u64,
    fmt: libc::mode_t,
    /// A modified entry that is the same inode on both sides: it can be
    /// reverted in place.
    same_ino: bool,
}

#[derive(Default)]
struct Delta {
    changes: Vec<Raw>,
    /// Directories both sides have, as the same inode, whose entries or
    /// attributes changed.
    dirs: Vec<PathBuf>,
    touched: usize,
    /// Stop listing once there are more changes than this (0: no bound).
    cap: usize,
    over: bool,
}

/// Names in a directory with their inode numbers and whether each is a directory.
fn listing(dir: &Path) -> HashMap<std::ffi::OsString, (u64, bool)> {
    let mut out = HashMap::new();
    if let Ok(rd) = fs::read_dir(dir) {
        for e in rd.flatten() {
            let is_dir = e.file_type().is_ok_and(|t| t.is_dir());
            out.insert(e.file_name(), (e.ino(), is_dir));
        }
    }
    out
}

impl Delta {
    fn push(&mut self, path: PathBuf, kind: ChangeKind, st: Option<&libc::stat>, same_ino: bool) {
        let (bytes, fmt) = st.map_or((0, 0), |s| (tree::bytes(s), tree::fmt(s)));
        if self.cap > 0 && self.changes.len() >= self.cap {
            self.over = true;
            return;
        }
        self.changes.push(Raw {
            path,
            kind,
            bytes,
            fmt,
            same_ino,
        });
    }

    /// `rel` exists only in the newer tree: it and everything in it was added.
    fn added(&mut self, newer: &Tree, rel: PathBuf) {
        let Ok(st) = sys::lstat(&newer.at(&rel)) else {
            return;
        };
        self.push(rel.clone(), ChangeKind::Added, Some(&st), false);
        if sys::is_dir(&st) && !self.over {
            let mut names: Vec<_> = listing(&newer.at(&rel)).into_keys().collect();
            names.sort();
            for name in names {
                self.added(newer, rel.join(name));
            }
        }
    }

    /// The two trees have different inodes at `rel`: compare what they show.
    fn compare(&mut self, newer: &Tree, older: &Tree, rel: PathBuf) {
        let (a, b) = (newer.at(&rel), older.at(&rel));
        let (Ok(sa), Ok(sb)) = (sys::lstat(&a), sys::lstat(&b)) else {
            return;
        };
        if tree::fmt(&sa) != tree::fmt(&sb) {
            self.push(rel.clone(), ChangeKind::Modified, Some(&sa), false);
            if sys::is_dir(&sa) {
                for name in listing(&a).into_keys() {
                    self.added(newer, rel.join(name));
                }
            }
            return;
        }
        if sys::is_dir(&sa) {
            self.names(newer, older, &rel);
        } else if !tree::same_content(&a, &sa, &b, &sb) {
            self.push(rel, ChangeKind::Modified, Some(&sa), false);
        }
    }

    /// Compares the entries of a directory both trees have at `rel`.
    fn names(&mut self, newer: &Tree, older: &Tree, rel: &Path) {
        let (new, old) = (listing(&newer.at(rel)), listing(&older.at(rel)));
        for (name, (ino, _)) in &new {
            match old.get(name) {
                None => self.added(newer, rel.join(name)),
                Some((o, _)) if o == ino => {}
                Some(_) => self.compare(newer, older, rel.join(name)),
            }
        }
        for name in old.keys().filter(|n| !new.contains_key(*n)) {
            self.push(rel.join(name), ChangeKind::Deleted, None, false);
        }
    }

    /// An inode that both trees have at `rel` and that was written since.
    fn same_inode(
        &mut self,
        newer: &Tree,
        older: &Tree,
        rel: PathBuf,
        sa: &libc::stat,
        sb: &libc::stat,
        t: &Touched,
    ) {
        if sys::is_dir(sa) {
            self.names(newer, older, &rel);
            self.dirs.push(rel);
            return;
        }
        let changed = !tree::same_meta(sa, sb)
            // The same size and time, but new data extents: rewritten, and the time put back.
            || (tree::fmt(sa) == libc::S_IFREG && t.new_data);
        if changed {
            self.push(rel, ChangeKind::Modified, Some(sa), true);
        }
    }
}

/// What differs between `newer` and `older`, where `older` is a snapshot of
/// an earlier state of the same subvolume, made in transaction `since`.
fn delta(newer: &Tree, older: &Tree, since: u64) -> io::Result<Delta> {
    delta_within(newer, older, since, usize::MAX)?
        .ok_or_else(|| io::Error::other("unbounded search stopped"))
}

/// As `delta`, but `None` when more than `limit` inodes were written since
/// or more than `limit` entries changed: the cost of the answer is then
/// bounded by `limit`.
fn delta_within(newer: &Tree, older: &Tree, since: u64, limit: usize) -> io::Result<Option<Delta>> {
    let Some(touched) = btrfs::touched_since(newer.fd.as_raw_fd(), since, limit)? else {
        return Ok(None);
    };
    let touched: Vec<(u64, Touched)> = touched.into_iter().collect();
    let part = |inodes: &[(u64, Touched)]| {
        let mut d = Delta {
            cap: if limit == usize::MAX { 0 } else { limit },
            ..Delta::default()
        };
        for (ino, t) in inodes {
            if d.over {
                break;
            }
            for rel in btrfs::paths_of(newer.fd.as_raw_fd(), *ino) {
                // Gone again, or the name now holds another inode: skip.
                let Ok(sa) = sys::lstat(&newer.at(&rel)) else {
                    continue;
                };
                if sa.st_ino != *ino {
                    continue;
                }
                // The older tree lacks the name or has another inode there: the
                // directory above changed too, and reports it.
                let Ok(sb) = sys::lstat(&older.at(&rel)) else {
                    continue;
                };
                if sb.st_ino != *ino || tree::fmt(&sa) != tree::fmt(&sb) {
                    continue;
                }
                d.same_inode(newer, older, rel, &sa, &sb, t);
            }
        }
        d
    };
    // Each inode costs a path lookup and two stats; a large set (a reinstall
    // of node_modules touches every file in it) is split over the CPUs.
    let workers = if touched.len() < 4096 {
        1
    } else {
        std::thread::available_parallelism()
            .map_or(1, |n| n.get())
            .min(8)
    };
    let mut d = Delta {
        touched: touched.len(),
        ..Delta::default()
    };
    if workers == 1 {
        let one = part(&touched);
        d.over = one.over;
        d.changes = one.changes;
        d.dirs = one.dirs;
    } else {
        let parts: Vec<Option<Delta>> = std::thread::scope(|s| {
            let hs: Vec<_> = touched
                .chunks(touched.len().div_ceil(workers))
                .map(|c| s.spawn(|| part(c)))
                .collect();
            hs.into_iter().map(|h| h.join().ok()).collect()
        });
        if parts.iter().any(|p| p.is_none()) {
            return Err(io::Error::other("a diff worker failed"));
        }
        for p in parts.into_iter().flatten() {
            d.over |= p.over;
            d.changes.extend(p.changes);
            d.dirs.extend(p.dirs);
        }
    }
    d.changes.sort_by(|a, b| a.path.cmp(&b.path));
    d.changes.dedup_by(|a, b| a.path == b.path);
    d.dirs.sort();
    d.dirs.dedup();
    if d.over {
        return Ok(None);
    }
    Ok(Some(d))
}

#[derive(Default, Serialize)]
struct Counts {
    removed: u64,
    restored: u64,
    linked: u64,
    reverted: u64,
    touched: usize,
}

/// Recreates entries of the snapshot in the live tree.
struct Restore<'a> {
    live: &'a Tree,
    snap: &'a Tree,
    /// Files with several links that were recreated: snapshot inode → live path.
    made: HashMap<u64, PathBuf>,
    counts: &'a mut Counts,
}

impl Restore<'_> {
    fn entry(&mut self, rel: &Path) -> io::Result<()> {
        let (src, dst) = (self.snap.at(rel), self.live.at(rel));
        let st = sys::lstat(&src)?;
        if sys::is_dir(&st) {
            fs::create_dir(&dst)?;
            let mut names: Vec<_> = listing(&src).into_keys().collect();
            names.sort();
            for name in names {
                self.entry(&rel.join(name))?;
            }
            self.counts.restored += 1;
            return tree::copy_meta(&st, &dst, Some(&src));
        }
        if tree::fmt(&st) == libc::S_IFREG && st.st_nlink > 1 {
            // Another name of this file may still be there (the snapshot
            // kept inode numbers), or was recreated a moment ago: link to it.
            let other = self.made.get(&st.st_ino).cloned().or_else(|| {
                btrfs::paths_of(self.live.fd.as_raw_fd(), st.st_ino)
                    .into_iter()
                    .map(|p| self.live.at(&p))
                    .find(|p| sys::lstat(p).is_ok_and(|s| s.st_ino == st.st_ino))
            });
            if let Some(other) = other {
                if fs::hard_link(&other, &dst).is_ok() {
                    self.counts.linked += 1;
                    return Ok(());
                }
            }
            self.made.insert(st.st_ino, dst.clone());
        }
        self.counts.restored += 1;
        tree::clone_new(&src, &dst, &st)
    }
}

/// Makes the live tree equal to the snapshot, in place. Repeatable: run
/// again after an interruption, it finishes the job.
fn revert(live: &Tree, snap: &Tree) -> io::Result<Counts> {
    btrfs::syncfs(live.fd.as_raw_fd())?;
    let d = delta(live, snap, btrfs::created_at(snap.fd.as_raw_fd())?)?;
    let mut counts = Counts {
        touched: d.touched,
        ..Counts::default()
    };
    let mut restore: Vec<&Path> = Vec::new();
    let mut in_place: Vec<&Path> = Vec::new();
    let mut parents: BTreeSet<&Path> = d.dirs.iter().map(|p| p.as_path()).collect();
    // 1. Remove what the snapshot does not have at that name. Removals come
    //    first because they are what frees space on a full disk.
    let mut gone: Option<&Path> = None;
    for c in &d.changes {
        if gone.is_some_and(|g| c.path.starts_with(g)) {
            continue;
        }
        if let Some(p) = c.path.parent() {
            parents.insert(p);
        }
        match (c.kind, c.same_ino) {
            (ChangeKind::Modified, true) => in_place.push(&c.path),
            (ChangeKind::Deleted, _) => restore.push(&c.path),
            (kind, _) => {
                counts.removed += tree::remove(&live.at(&c.path))?;
                gone = Some(&c.path);
                if kind == ChangeKind::Modified {
                    restore.push(&c.path);
                }
            }
        }
    }
    // 2. Recreate what the snapshot has and the live tree lost, parents first.
    let mut r = Restore {
        live,
        snap,
        made: HashMap::new(),
        counts: &mut counts,
    };
    for rel in restore {
        match r.entry(rel) {
            Ok(()) => {}
            // Left there by an interrupted run of this same step.
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
                tree::remove(&live.at(rel))?;
                r.entry(rel)?;
            }
            Err(e) => return Err(e),
        }
    }
    // 3. Files that are still the same inode get their bytes back in place.
    for rel in in_place {
        let (src, dst) = (snap.at(rel), live.at(rel));
        let st = sys::lstat(&src)?;
        if tree::fmt(&st) == libc::S_IFREG {
            tree::clone_over(&src, &dst, &st)?;
        }
        tree::copy_meta(&st, &dst, Some(&src))?;
        counts.reverted += 1;
    }
    // 4. Directory modes and times, deepest first.
    for rel in parents.iter().rev() {
        if let (Ok(st), Ok(now)) = (sys::lstat(&snap.at(rel)), sys::lstat(&live.at(rel))) {
            if sys::is_dir(&st) && sys::is_dir(&now) {
                tree::copy_meta(&st, &live.at(rel), None)?;
            }
        }
    }
    btrfs::syncfs(live.fd.as_raw_fd())?;
    Ok(counts)
}

// ---- the ballast ---------------------------------------------------------------

fn ballast_path() -> PathBuf {
    PathBuf::from(format!("{STORE}/ballast"))
}

/// Keeps `BALLAST` bytes allocated for rollback to free when it needs room.
fn ballast_ensure() {
    let path = ballast_path();
    if fs::metadata(&path).is_ok_and(|m| m.len() == BALLAST) {
        return;
    }
    let Ok(dir) = btrfs::open_dir(Path::new(STORE)) else {
        return;
    };
    if btrfs::available(dir.as_raw_fd()) < MIN_FREE + BALLAST {
        return;
    }
    let _ = fs::remove_file(&path);
    if let Ok(f) = fs::File::create(&path) {
        if unsafe { libc::posix_fallocate(f.as_raw_fd(), 0, BALLAST as libc::off_t) } != 0 {
            let _ = fs::remove_file(&path);
        }
    }
}

fn ballast_release() {
    if fs::remove_file(ballast_path()).is_ok() {
        crate::log("ws: the disk is full; released the reserve to finish a rollback");
        if let Ok(dir) = btrfs::open_dir(Path::new(STORE)) {
            let _ = btrfs::syncfs(dir.as_raw_fd());
        }
    }
}

/// Runs `f`, which must be repeatable, again after making room when the
/// disk is full: the reserve is released, and space freed by deletions
/// becomes usable once the filesystem has committed them.
fn with_room<T>(what: &str, mut f: impl FnMut() -> io::Result<T>) -> io::Result<T> {
    let mut tries = 0;
    loop {
        match f() {
            Err(e) if enospc(&e) && tries < 20 => {
                tries += 1;
                crate::log(&format!(
                    "ws: {what}: no space ({e}); making room, try {tries}"
                ));
                ballast_release();
                if let Ok(dir) = btrfs::open_dir(Path::new(STORE)) {
                    let _ = btrfs::syncfs(dir.as_raw_fd());
                }
                std::thread::sleep(std::time::Duration::from_millis(50 * tries));
            }
            other => return other,
        }
    }
}

// ---- a workspace ----------------------------------------------------------------

impl Ws {
    fn snaps(&self) -> PathBuf {
        self.dir.join("s")
    }
    fn live(&self) -> io::Result<Tree> {
        Tree::open(PathBuf::from(format!("{ROOT}{}", self.meta.volume)))
    }
    fn snap(&self, name: &str) -> io::Result<Tree> {
        Tree::open(self.snaps().join(name))
    }
    /// The workspace directory inside its volume: empty when they are the same.
    fn scope(&self) -> &Path {
        Path::new(
            self.meta
                .path
                .strip_prefix(&self.meta.volume)
                .unwrap_or("")
                .trim_start_matches('/'),
        )
    }

    fn tx(&self, id: u64) -> Option<&Tx> {
        self.meta.txs.iter().find(|t| t.id == id)
    }
    fn tx_mut(&mut self, id: u64) -> Option<&mut Tx> {
        self.meta.txs.iter_mut().find(|t| t.id == id)
    }
    fn head(&self) -> &Tx {
        self.tx(self.meta.head).unwrap_or_else(|| {
            self.meta
                .txs
                .last()
                .expect("a workspace has a root transaction")
        })
    }
    fn is_live(t: &Tx) -> bool {
        t.state == TxState::Open && t.snap.is_some()
    }

    /// `id` and its ancestors, nearest first.
    fn lineage(&self, id: u64) -> Vec<&Tx> {
        let mut out = Vec::new();
        let mut cur = self.tx(id);
        while let Some(t) = cur {
            out.push(t);
            if out.len() > self.meta.txs.len() {
                break;
            }
            cur = t.parent.and_then(|p| self.tx(p));
        }
        out
    }

    /// The open transactions from the head down to the root, head first.
    fn trunk(&self) -> Vec<&Tx> {
        self.lineage(self.meta.head)
            .into_iter()
            .filter(|t| Ws::is_live(t) && t.kind == TxKind::Tx)
            .collect()
    }

    fn find(&self, r: &TxRef) -> R<&Tx> {
        let found = match r {
            TxRef::Id(id) => self.tx(*id),
            // The newest live one of that name, else the newest of any state.
            TxRef::Name(n) => self
                .meta
                .txs
                .iter()
                .rev()
                .find(|t| &t.name == n && Ws::is_live(t))
                .or_else(|| self.meta.txs.iter().rev().find(|t| &t.name == n)),
        };
        found.ok_or_else(|| {
            let live: Vec<String> = self
                .meta
                .txs
                .iter()
                .filter(|t| Ws::is_live(t))
                .map(|t| format!("{} '{}'", t.id, t.name))
                .collect();
            Fail::not_found(format!(
                "workspace {} has no transaction {}; live ones: {}. ws.log lists all of them",
                self.meta.id,
                match r {
                    TxRef::Id(i) => i.to_string(),
                    TxRef::Name(n) => format!("'{n}'"),
                },
                live.join(", ")
            ))
        })
    }

    fn save(&self) -> io::Result<()> {
        tree::write_durable(
            &self.dir.join("meta.json"),
            &serde_json::to_vec(&self.meta).map_err(io::Error::other)?,
        )
    }

    fn take_snapshot(&self, of: &Tree, name: &str, readonly: bool) -> io::Result<()> {
        let parent = btrfs::open_dir(&self.snaps())?;
        sys::ctx(
            btrfs::snapshot(of.fd.as_raw_fd(), parent.as_raw_fd(), name, readonly),
            || format!("snapshot {} as {name}", of.root.display()),
        )
    }

    fn drop_snapshot(&self, name: &str) {
        let Ok(parent) = btrfs::open_dir(&self.snaps()) else {
            return;
        };
        if let Err(e) = btrfs::subvol_delete(parent.as_raw_fd(), name) {
            if e.raw_os_error() != Some(libc::ENOENT) {
                crate::log(&format!(
                    "ws {}: cannot delete snapshot {name}: {e}",
                    self.meta.id
                ));
            }
        }
    }

    /// Deletes every snapshot no live transaction names.
    fn drop_orphans(&self) {
        let mut wanted: BTreeSet<&str> = BTreeSet::new();
        for t in self.meta.txs.iter().filter(|t| Ws::is_live(t)) {
            wanted.extend(t.snap.as_deref());
            wanted.extend(t.group.as_deref());
        }
        let Ok(rd) = fs::read_dir(self.snaps()) else {
            return;
        };
        for e in rd.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if !wanted.contains(name.as_str()) {
                self.drop_snapshot(&name);
            }
        }
    }

    fn room(&self) -> R<()> {
        let free = self
            .live()
            .map(|t| btrfs::available(t.fd.as_raw_fd()))
            .unwrap_or(0);
        if free < MIN_FREE {
            return Err(Fail::new(
                "noSpace",
                format!(
                    "the disk has {} MiB free and a transaction needs {} MiB: while its snapshot exists, deleting files frees nothing. Commit or roll back open transactions, or drop branches (ws.log lists them)",
                    free >> 20,
                    MIN_FREE >> 20
                ),
            ));
        }
        Ok(())
    }

    /// The two trees whose difference is what transaction `t` changed: its
    /// state now (or when the transaction inside it began, or the branch),
    /// and the snapshot from when it began.
    fn span(&self, t: &Tx) -> io::Result<(Tree, Tree)> {
        let gone = || io::Error::other("the transaction has no snapshot");
        match t.kind {
            TxKind::Branch => Ok((
                self.snap(t.snap.as_deref().ok_or_else(gone)?)?,
                self.snap(t.group.as_deref().ok_or_else(gone)?)?,
            )),
            TxKind::Tx => {
                let trunk = self.trunk();
                let inner = trunk
                    .iter()
                    .position(|x| x.id == t.id)
                    .and_then(|i| i.checked_sub(1))
                    .map(|i| trunk[i]);
                let newer = match inner.and_then(|c| c.snap.as_deref()) {
                    Some(s) => self.snap(s)?,
                    None => self.live()?,
                };
                Ok((newer, self.snap(t.snap.as_deref().ok_or_else(gone)?)?))
            }
        }
    }

    /// The changes between two trees that are inside the workspace
    /// directory, with paths relative to it.
    fn changes(&self, newer: &Tree, older: &Tree) -> io::Result<Vec<Entry>> {
        let d = delta(newer, older, btrfs::created_at(older.fd.as_raw_fd())?)?;
        let scope = self.scope();
        Ok(d.changes
            .into_iter()
            .filter_map(|c| {
                let path = c.path.strip_prefix(scope).ok()?.to_path_buf();
                if path.as_os_str().is_empty() {
                    return None;
                }
                let src = (c.kind != ChangeKind::Deleted).then(|| newer.at(&c.path));
                Some(Entry {
                    path,
                    kind: c.kind,
                    bytes: c.bytes,
                    src,
                    fmt: c.fmt,
                })
            })
            .collect())
    }

    /// Files written and names deleted by `t`, as `changed` reports them.
    fn changed_of(&self, t: &Tx) -> u64 {
        if !Ws::is_live(t) {
            return t.changed;
        }
        let count = || -> io::Result<u64> {
            let (newer, older) = self.span(t)?;
            Ok(self
                .changes(&newer, &older)?
                .iter()
                .filter(|e| e.fmt != libc::S_IFDIR)
                .count() as u64)
        };
        count().unwrap_or(t.changed)
    }

    /// `changed_of` for a live transaction, or `None` when it has written
    /// more than `limit` inodes: counting then costs more than an exit
    /// event should (`ws.diff` gives the full answer).
    fn changed_within(&self, t: &Tx, limit: usize) -> Option<u64> {
        if !Ws::is_live(t) {
            return Some(t.changed);
        }
        let (newer, older) = self.span(t).ok()?;
        let d = delta_within(
            &newer,
            &older,
            btrfs::created_at(older.fd.as_raw_fd()).ok()?,
            limit,
        )
        .ok()??;
        let scope = self.scope();
        Some(
            d.changes
                .iter()
                .filter(|c| {
                    c.fmt != libc::S_IFDIR
                        && c.path
                            .strip_prefix(scope)
                            .is_ok_and(|p| !p.as_os_str().is_empty())
                })
                .count() as u64,
        )
    }

    fn sync(&self) {
        if let Ok(t) = self.live() {
            let _ = btrfs::syncfs(t.fd.as_raw_fd());
        }
    }

    fn info(&self, t: &Tx) -> TxInfo {
        TxInfo {
            id: t.id,
            name: t.name.clone(),
            parent: t.parent,
            at: t.at,
            changed: self.changed_of(t),
            kind: t.kind,
            state: t.state,
        }
    }

    fn new_tx(
        &mut self,
        name: Option<String>,
        parent: Option<u64>,
        kind: TxKind,
        snap: String,
        group: Option<String>,
        cpus_each: Option<f64>,
    ) -> u64 {
        let id = self.meta.next_tx;
        self.meta.next_tx += 1;
        let name = name
            .filter(|n| !n.is_empty())
            .unwrap_or_else(|| match kind {
                TxKind::Tx => format!("tx-{id}"),
                TxKind::Branch => format!("branch-{id}"),
            });
        self.meta.txs.push(Tx {
            id,
            name,
            parent,
            at: sys::wall_ms(),
            kind,
            state: TxState::Open,
            snap: Some(snap),
            group,
            cpus_each,
            changed: 0,
        });
        id
    }

    /// Everything live that was begun inside `t`, `t` included.
    fn inside(&self, t: u64) -> Vec<Tx> {
        self.meta
            .txs
            .iter()
            .filter(|x| Ws::is_live(x) && self.lineage(x.id).iter().any(|a| a.id == t))
            .cloned()
            .collect()
    }

    /// Reverts the live tree to the snapshot of transaction `to` and closes
    /// it and everything begun inside it. `counts` has `changed` for the
    /// records, when it was measured. Used by `ws.rollback` and, after an
    /// interruption, at boot.
    fn finish_rollback(&mut self, to: u64, counts: &HashMap<u64, u64>) -> io::Result<Counts> {
        let Some(target) = self.tx(to).cloned() else {
            return Err(io::Error::other(format!("no transaction {to}")));
        };
        let dropped = self.inside(to);
        let mut done = Counts::default();
        // No snapshot: an earlier run got as far as deleting it, so the tree is already reverted.
        if let Some(Ok(snap)) = target.snap.as_deref().map(|s| self.snap(s)) {
            let live = self.live()?;
            crate::cgroup::freeze_all(true);
            let res = with_room("rollback", || revert(&live, &snap));
            crate::cgroup::freeze_all(false);
            done = sys::ctx(res, || format!("roll back '{}'", target.name))?;
        }
        // The snapshots go before the log is written: on a full disk they
        // are what holds the space the log needs.
        let root = target.parent.is_none();
        let mut groups: BTreeSet<String> = BTreeSet::new();
        for x in dropped.iter().rev() {
            groups.extend(x.group.clone());
            if !(root && x.id == to) {
                if let Some(s) = &x.snap {
                    self.drop_snapshot(s);
                }
            }
        }
        for x in &dropped {
            if let Some(rec) = self.tx_mut(x.id) {
                rec.state = TxState::RolledBack;
                rec.snap = None;
                rec.group = None;
                rec.changed = counts.get(&x.id).copied().unwrap_or(rec.changed);
            }
        }
        for g in groups {
            if !self
                .meta
                .txs
                .iter()
                .any(|t| Ws::is_live(t) && t.group.as_deref() == Some(g.as_str()))
            {
                self.drop_snapshot(&g);
            }
        }
        if target.kind == TxKind::Tx {
            self.meta.head = match (target.parent, target.snap) {
                (Some(parent), _) => parent,
                // Undoing the root: start again from the same base snapshot.
                (None, Some(snap)) => {
                    self.new_tx(Some("open".into()), None, TxKind::Tx, snap, None, None)
                }
                (None, None) => self.meta.head,
            };
        }
        self.meta.rolling_back = None;
        self.sync();
        with_room("write the log", || self.save())?;
        ballast_ensure();
        Ok(done)
    }
}

// ---- setup -----------------------------------------------------------------------

/// A name for the base's content, so a patch is only applied to the base it
/// was made from: the commit `HEAD` points at, when the base is a git
/// checkout. Git is the durable history (SPEC §3.5); nothing else is hashed.
fn base_name(base: &str) -> String {
    let read = |p: &str| sys::read_trim(format!("{base}/.git/{p}"));
    let Some(head) = read("HEAD") else {
        return "none".into();
    };
    let sha = match head.strip_prefix("ref: ") {
        None => Some(head.clone()),
        Some(r) => read(r).or_else(|| {
            read("packed-refs")?
                .lines()
                .find_map(|l| l.strip_suffix(r).map(|s| s.trim().to_string()))
        }),
    };
    match sha {
        Some(s) if s.len() >= 40 && s.bytes().all(|b| b.is_ascii_hexdigit()) => format!("git:{s}"),
        _ => "none".into(),
    }
}

/// Called once at boot, after the rootfs is mounted: loads every workspace
/// the disk has (after a reboot, or in a VM cloned from this one's disk),
/// finishes a rollback that was interrupted and deletes snapshots the log
/// does not name.
pub fn reopen_all() {
    let _ = fs::create_dir_all(format!("{STORE}/ws"));
    let Ok(rd) = fs::read_dir(format!("{STORE}/ws")) else {
        return;
    };
    let mut t = table();
    for e in rd.flatten() {
        let dir = e.path();
        let meta: Meta = match fs::read(dir.join("meta.json"))
            .map_err(io::Error::other)
            .and_then(|b| serde_json::from_slice(&b).map_err(io::Error::other))
        {
            Ok(m) => m,
            Err(err) => {
                // Never finished being opened: it has no log, so nothing refers to it.
                crate::log(&format!(
                    "ws: {} has no readable log ({err}); removing it",
                    dir.display()
                ));
                let ws = Ws {
                    meta: Meta {
                        id: String::new(),
                        path: String::new(),
                        volume: String::new(),
                        base: String::new(),
                        head: 0,
                        next_tx: 1,
                        txs: Vec::new(),
                        rolling_back: None,
                    },
                    dir: dir.clone(),
                };
                ws.drop_orphans();
                let _ = fs::remove_dir_all(&dir);
                continue;
            }
        };
        let mut ws = Ws { meta, dir };
        if let Some(to) = ws.meta.rolling_back {
            crate::log(&format!(
                "ws {}: finishing the rollback of transaction {to} that was interrupted",
                ws.meta.id
            ));
            if let Err(e) = ws.finish_rollback(to, &HashMap::new()) {
                crate::log(&format!(
                    "ws {}: cannot finish the rollback: {e}",
                    ws.meta.id
                ));
            }
        }
        ws.drop_orphans();
        if let Some(n) = ws
            .meta
            .id
            .strip_prefix('w')
            .and_then(|n| n.parse::<u64>().ok())
        {
            t.next_id = t.next_id.max(n + 1);
        }
        t.list.push(ws);
    }
    if !t.list.is_empty() {
        ballast_ensure();
    }
}

fn normalize(path: &str) -> R<String> {
    if !path.starts_with('/') {
        return Err(Fail::bad(format!(
            "workspace path '{path}' must be absolute, e.g. /work/repo"
        )));
    }
    let parts = files::components(path)?;
    if parts.is_empty() {
        return Err(Fail::bad(
            "the root directory cannot be a workspace; give a directory such as /work/repo",
        ));
    }
    Ok(format!("/{}", parts.join("/")))
}

fn nested(a: &str, b: &str) -> bool {
    a == b || a.starts_with(&format!("{b}/")) || b.starts_with(&format!("{a}/"))
}

/// The subvolume that holds `path` (inside the rootfs), unless that is the
/// filesystem's top one.
fn volume_of(path: &str) -> Option<String> {
    let mut cur = path.to_string();
    while !cur.is_empty() {
        // A part that does not exist yet is in the subvolume of the nearest part that does.
        if sys::lstat(Path::new(&format!("{ROOT}{cur}")))
            .is_ok_and(|st| st.st_ino == btrfs::SUBVOL_ROOT_INO)
        {
            return Some(cur);
        }
        cur.truncate(cur.rfind('/')?);
    }
    None
}

/// Copies the children of `src` into `dst`, sharing blocks and keeping
/// hard links between them.
fn clone_children(src: &Path, dst: &Path, links: &mut HashMap<u64, PathBuf>) -> io::Result<()> {
    for e in fs::read_dir(src)? {
        let e = e?;
        let (s, d) = (e.path(), dst.join(e.file_name()));
        let st = sys::lstat(&s)?;
        if sys::is_dir(&st) {
            fs::create_dir(&d)?;
            clone_children(&s, &d, links)?;
            tree::copy_meta(&st, &d, Some(&s))?;
        } else if st.st_nlink > 1
            && links
                .get(&st.st_ino)
                .is_some_and(|first| fs::hard_link(first, &d).is_ok())
        {
        } else {
            tree::clone_new(&s, &d, &st)?;
            if st.st_nlink > 1 {
                links.insert(st.st_ino, d);
            }
        }
    }
    Ok(())
}

/// Makes the directory at `path` a subvolume of its own. A missing or empty
/// directory is created as one; a directory with content is copied into a
/// new subvolume (sharing its blocks), which then takes its name.
fn make_volume(path: &str) -> R<()> {
    let root = files::root_fd()?;
    let parts = files::components(path)?;
    let (name, up) = parts
        .split_last()
        .ok_or_else(|| Fail::bad("the root directory cannot be a workspace"))?;
    let parent_fd = files::ensure_dir(root.as_raw_fd(), up)?;
    let parent = PathBuf::from(sys::fd_path(parent_fd.as_raw_fd())?);
    let parent_dir = btrfs::open_dir(&parent)?;
    if !btrfs::is_btrfs(parent_dir.as_raw_fd()) {
        return Err(Fail::bad(format!(
            "{path} is not on the root disk; a workspace is a directory on it"
        )));
    }
    let full = parent.join(name);
    let old = match sys::lstat(&full) {
        Ok(st) if sys::is_dir(&st) => Some(st),
        Ok(_) => {
            return Err(Fail::bad(format!(
                "{path} is not a directory; a workspace is a directory"
            )))
        }
        Err(_) => None,
    };
    let fresh = format!(".{name}.mp-new");
    let fresh_path = parent.join(&fresh);
    let _ = btrfs::subvol_delete(parent_dir.as_raw_fd(), &fresh);
    btrfs::subvol_create(parent_dir.as_raw_fd(), &fresh)?;
    let built = (|| -> io::Result<()> {
        match &old {
            None => {
                // A new, empty workspace, owned by the default exec user.
                let c = sys::cpath(&fresh_path)?;
                unsafe {
                    libc::chown(
                        c.as_ptr(),
                        crate::user::DEFAULT_UID,
                        crate::user::DEFAULT_UID,
                    )
                };
                fs::rename(&fresh_path, &full)
            }
            Some(st) => {
                clone_children(&full, &fresh_path, &mut HashMap::new())?;
                tree::copy_meta(st, &fresh_path, Some(&full))?;
                btrfs::syncfs(parent_dir.as_raw_fd())?;
                // Two renames: for an instant the name is missing. Processes
                // inside the old directory stay in it; it is deleted below.
                let aside = parent.join(format!(".{name}.mp-old"));
                tree::remove(&aside)?;
                fs::rename(&full, &aside)?;
                fs::rename(&fresh_path, &full)?;
                let _ = std::thread::Builder::new().spawn(move || {
                    let _ = tree::remove(&aside);
                });
                Ok(())
            }
        }
    })();
    if let Err(e) = built {
        let _ = tree::remove(&fresh_path);
        let _ = btrfs::subvol_delete(parent_dir.as_raw_fd(), &fresh);
        return Err(Fail::new(
            "io",
            format!("cannot make {path} a subvolume: {e}"),
        ));
    }
    Ok(())
}

// ---- requests --------------------------------------------------------------------

/// `ws.open {path}` → `{ws, base, path, volume, head}`. Opening a path
/// twice gives the same workspace.
pub fn open(path: &str, t0: f64) -> R<Value> {
    let want = normalize(path)?;
    let mut t = table();
    let reply = |ws: &Ws, created: bool, t0: f64| {
        json!({ "ws": ws.meta.id, "base": ws.meta.base, "path": ws.meta.path, "volume": ws.meta.volume,
                "head": ws.meta.head, "created": created, "ms": ms_since(t0) })
    };
    if let Some(ws) = t.list.iter().find(|w| w.meta.path == want) {
        return Ok(reply(ws, false, t0));
    }
    let root = files::root_fd()?;
    let resolve = || -> io::Result<String> {
        let fd = files::open_in(root.as_raw_fd(), &want, libc::O_PATH | libc::O_DIRECTORY)?;
        // The real path, with symlinks resolved.
        let real = sys::fd_path(fd.as_raw_fd())?;
        match real.strip_prefix(ROOT) {
            Some(p) if p.starts_with('/') => Ok(p.to_string()),
            _ => Err(io::Error::other(format!(
                "{want} resolves outside the root filesystem"
            ))),
        }
    };
    let mut path = match resolve() {
        Ok(p) => p,
        Err(e) if e.raw_os_error() == Some(libc::ENOENT) => want.clone(),
        Err(e) if e.raw_os_error() == Some(libc::ENOTDIR) => {
            return Err(Fail::bad(format!(
                "{want} is not a directory; a workspace is a directory"
            )))
        }
        Err(e) => return Err(Fail::new("io", format!("cannot open {want}: {e}"))),
    };
    for reserved in ["/.moonpool", "/proc", "/sys", "/dev", "/run"] {
        if nested(&path, reserved) && path.len() >= reserved.len() {
            return Err(Fail::bad(format!(
                "{path} is inside {reserved}, which cannot hold a workspace"
            )));
        }
    }
    if let Some(ws) = t.list.iter().find(|w| w.meta.path == path) {
        return Ok(reply(ws, false, t0));
    }
    let volume = match volume_of(&path) {
        Some(v) => {
            if resolve().is_err() {
                // A new, empty workspace inside an existing subvolume, owned by the default exec user.
                let dir = files::ensure_dir(root.as_raw_fd(), &files::components(&path)?)?;
                let c = sys::cstr(format!("/proc/self/fd/{}", dir.as_raw_fd()))?;
                unsafe {
                    libc::chown(
                        c.as_ptr(),
                        crate::user::DEFAULT_UID,
                        crate::user::DEFAULT_UID,
                    )
                };
                path =
                    resolve().map_err(|e| Fail::new("io", format!("cannot open {want}: {e}")))?;
            }
            v
        }
        None => {
            make_volume(&path)?;
            path = resolve().map_err(|e| Fail::new("io", format!("cannot open {want}: {e}")))?;
            path.clone()
        }
    };
    if let Some(other) = t.list.iter().find(|w| nested(&w.meta.volume, &volume)) {
        return Err(Fail::new(
            "exists",
            format!(
                "{path} is in the same subvolume ({volume}) as workspace {} at {}; a transaction covers the whole subvolume, so it holds one workspace. Use that workspace, or a directory outside {volume}",
                other.meta.id, other.meta.path
            ),
        ));
    }
    let id = format!("w{}", t.next_id);
    t.next_id += 1;
    let dir = PathBuf::from(format!("{STORE}/ws/{id}"));
    let base = base_name(&format!("{ROOT}{path}"));
    let mut ws = Ws {
        meta: Meta {
            id,
            path,
            volume,
            base,
            head: 0,
            next_tx: 1,
            txs: Vec::new(),
            rolling_back: None,
        },
        dir,
    };
    let setup = (|| -> io::Result<()> {
        fs::create_dir_all(ws.snaps())?;
        ballast_ensure();
        ws.take_snapshot(&ws.live()?, "t1", true)?;
        ws.meta.head = ws.new_tx(
            Some("open".into()),
            None,
            TxKind::Tx,
            "t1".into(),
            None,
            None,
        );
        ws.save()
    })();
    if let Err(e) = setup {
        ws.drop_snapshot("t1");
        let _ = fs::remove_dir_all(&ws.dir);
        return Err(Fail::new(
            if enospc(&e) { "noSpace" } else { "io" },
            format!("cannot set up a workspace at {}: {e}", ws.meta.path),
        ));
    }
    let v = reply(&ws, true, t0);
    t.list.push(ws);
    Ok(v)
}

fn with<T>(id: &str, f: impl FnOnce(&mut Ws) -> R<T>) -> R<T> {
    let mut t = table();
    let known: Vec<String> = t
        .list
        .iter()
        .map(|w| format!("{} ({})", w.meta.id, w.meta.path))
        .collect();
    let Some(ws) = t.list.iter_mut().find(|w| w.meta.id == id) else {
        return Err(Fail::not_found(format!(
            "no workspace '{id}'; open one with ws.open {{path}}. Open now: {}",
            if known.is_empty() {
                "none".into()
            } else {
                known.join(", ")
            }
        )));
    };
    f(ws)
}

/// `ws.begin {ws, name}` → `{tx, name, parent}`. Takes a snapshot: the
/// state to return to if this transaction is rolled back.
pub fn begin(p: &WsParams, t0: f64) -> R<Value> {
    with(&p.ws, |ws| {
        if ws.trunk().len() >= MAX_DEPTH {
            return Err(Fail::state(format!(
                "{MAX_DEPTH} transactions are open inside one another; commit some (commit closes a transaction and keeps its changes)"
            )));
        }
        ws.room()?;
        let parent = ws.meta.head;
        let snap = format!("t{}", ws.meta.next_tx);
        ws.take_snapshot(&ws.live()?, &snap, true)?;
        let id = ws.new_tx(
            p.name.clone(),
            Some(parent),
            TxKind::Tx,
            snap.clone(),
            None,
            None,
        );
        ws.meta.head = id;
        if let Err(e) = ws.save() {
            ws.meta.txs.pop();
            ws.meta.head = parent;
            ws.meta.next_tx = id;
            ws.drop_snapshot(&snap);
            return Err(Fail::new(
                if enospc(&e) { "noSpace" } else { "io" },
                format!("cannot record the transaction: {e}"),
            ));
        }
        let name = ws.head().name.clone();
        Ok(json!({ "tx": id, "name": name, "parent": parent, "ms": ms_since(t0) }))
    })
}

/// `ws.commit {ws, tx?}` → `{tx, flattened, head, changed}`. Closes the
/// head transaction: its changes now belong to its parent.
pub fn commit(p: &WsParams, t0: f64) -> R<Value> {
    with(&p.ws, |ws| {
        let t = match &p.tx {
            Some(r) => ws.find(r)?.clone(),
            None => ws.head().clone(),
        };
        if t.kind == TxKind::Branch {
            return Err(Fail::state(format!(
                "'{}' is a branch; a branch is not committed. To keep its work: ws.export {{tx: {}}} and ws.apply the patch to the head, then drop the branch with ws.rollback {{to: {}}}",
                t.name, t.id, t.id
            )));
        }
        if t.state != TxState::Open {
            return Err(Fail::state(
                format!("transaction {} '{}' is already {:?}", t.id, t.name, t.state)
                    .to_lowercase(),
            ));
        }
        if t.id != ws.meta.head {
            let head = ws.head();
            return Err(Fail::state(format!(
                "transaction {} '{}' has open transactions inside it; commit or roll back the innermost first: {} '{}'",
                t.id, t.name, head.id, head.name
            )));
        }
        let (Some(parent), Some(snap)) = (t.parent, t.snap.clone()) else {
            return Err(Fail::state(format!(
                "'{}' is the workspace's root transaction and has nothing to be committed into; its changes are already the workspace's state. Use ws.begin to start a transaction",
                t.name
            )));
        };
        ws.sync();
        let changed = ws.changed_of(&t);
        if let Some(rec) = ws.tx_mut(t.id) {
            rec.state = TxState::Committed;
            rec.changed = changed;
            rec.snap = None;
        }
        ws.meta.head = parent;
        // The snapshot goes first when the log cannot be written for lack of space.
        if let Err(e) = ws.save() {
            if !enospc(&e) {
                return Err(e.into());
            }
            ws.drop_snapshot(&snap);
            with_room("write the log", || ws.save())?;
        }
        ws.drop_snapshot(&snap);
        Ok(
            json!({ "tx": t.id, "name": t.name, "flattened": true, "head": ws.meta.head,
                   "changed": changed, "ms": ms_since(t0) }),
        )
    })
}

/// `ws.rollback {ws, to?}` → `{dropped, head}`. Undoes transaction `to`
/// (default: the head) and every transaction and branch begun inside it.
pub fn rollback(p: &WsParams, t0: f64) -> R<Value> {
    with(&p.ws, |ws| {
        let t = match &p.to {
            Some(r) => ws.find(r)?.clone(),
            None => ws.head().clone(),
        };
        if !Ws::is_live(&t) {
            return Err(Fail::state(format!(
                "transaction {} '{}' is {} and has no snapshot left to return to{}",
                t.id,
                t.name,
                if t.state == TxState::Committed {
                    "committed"
                } else {
                    "already rolled back"
                },
                match (t.state, t.parent.and_then(|p| ws.tx(p))) {
                    (TxState::Committed, Some(p)) => format!(
                        "; its changes are part of {} '{}', roll back to that",
                        p.id, p.name
                    ),
                    _ => String::new(),
                }
            )));
        }
        let dropped = ws.inside(t.id);
        ws.sync();
        let counts: HashMap<u64, u64> = dropped.iter().map(|x| (x.id, ws.changed_of(x))).collect();
        let done = if t.kind == TxKind::Branch {
            // A branch is its own tree: dropping it is deleting it.
            if let Some(rec) = ws.tx_mut(t.id) {
                rec.state = TxState::RolledBack;
                rec.snap = None;
                rec.group = None;
                rec.changed = counts.get(&t.id).copied().unwrap_or(0);
            }
            let saved = ws.save();
            ws.drop_orphans();
            if saved.is_err() {
                with_room("write the log", || ws.save())?;
            }
            Counts::default()
        } else {
            ws.meta.rolling_back = Some(t.id);
            // On a full disk the intent cannot be written before the reserve is released.
            with_room("record the rollback", || ws.save())?;
            ws.finish_rollback(t.id, &counts)?
        };
        let list: Vec<Value> = dropped
            .iter()
            .map(|x| json!({ "id": x.id, "name": x.name, "kind": x.kind, "changed": counts.get(&x.id).copied().unwrap_or(0) }))
            .collect();
        let head = ws.head();
        Ok(
            json!({ "dropped": list, "head": head.id, "headName": head.name, "pendingDelete": 0,
                   "undone": done, "ms": ms_since(t0) }),
        )
    })
}

/// `ws.branch {ws, count, name? | names?}` → `{branches: [{id, name}]}`.
/// Each branch is a writable snapshot of the state at this moment.
pub fn branch(p: &WsParams, t0: f64) -> R<Value> {
    with(&p.ws, |ws| {
        let count = p
            .names
            .as_ref()
            .map(|n| n.len() as u32)
            .or(p.count)
            .unwrap_or(1);
        if count == 0 || count > MAX_BRANCHES {
            return Err(Fail::bad(format!(
                "ws.branch count must be 1 to {MAX_BRANCHES}, got {count}"
            )));
        }
        if let Some(c) = p.cpus_each {
            if !c.is_finite() || c <= 0.0 {
                return Err(Fail::bad(format!("ws.branch cpusEach must be a positive number of vCPUs (fractional is fine), got {c}")));
            }
        }
        ws.room()?;
        let parent = ws.meta.head;
        // One read-only snapshot, then the branches from it: they start
        // identical even while processes write to the head.
        let group = format!("g{}", ws.meta.next_tx);
        ws.take_snapshot(&ws.live()?, &group, true)?;
        let made = (|| -> io::Result<Vec<Value>> {
            let from = ws.snap(&group)?;
            let mut out = Vec::new();
            for i in 0..count {
                let name = match (&p.names, &p.name) {
                    (Some(names), _) => names.get(i as usize).cloned(),
                    (None, Some(prefix)) => Some(format!("{prefix}-{}", i + 1)),
                    (None, None) => None,
                };
                let snap = format!("b{}", ws.meta.next_tx);
                ws.take_snapshot(&from, &snap, false)?;
                let id = ws.new_tx(
                    name,
                    Some(parent),
                    TxKind::Branch,
                    snap,
                    Some(group.clone()),
                    p.cpus_each,
                );
                out.push(json!({ "id": id, "name": ws.tx(id).map(|t| t.name.clone()) }));
            }
            ws.save()?;
            Ok(out)
        })();
        match made {
            Ok(out) => Ok(
                json!({ "branches": out, "trunk": parent, "parent": parent, "ms": ms_since(t0) }),
            ),
            Err(e) => {
                ws.meta
                    .txs
                    .retain(|t| t.group.as_deref() != Some(group.as_str()));
                ws.drop_orphans();
                Err(Fail::new(
                    if enospc(&e) { "noSpace" } else { "io" },
                    format!("cannot make the branches: {e}"),
                ))
            }
        }
    })
}

/// `ws.log {ws}` → `{log: [{id, name, parent, at, changed, kind, state}], head}`.
pub fn log(p: &WsParams, t0: f64) -> R<Value> {
    with(&p.ws, |ws| {
        ws.sync();
        let log: Vec<TxInfo> = ws.meta.txs.iter().map(|t| ws.info(t)).collect();
        Ok(
            json!({ "log": log, "head": ws.meta.head, "path": ws.meta.path, "volume": ws.meta.volume,
                   "base": ws.meta.base, "pendingDelete": 0, "ms": ms_since(t0) }),
        )
    })
}

/// The trees for a request: `tx`'s changes alone, or with `through`,
/// everything from `through`'s begin to `tx`'s state.
fn trees_for(ws: &Ws, tx: Option<&TxRef>, through: Option<&TxRef>) -> R<(Tree, Tree)> {
    let top = match tx {
        Some(r) => ws.find(r)?.clone(),
        None => ws.head().clone(),
    };
    if !Ws::is_live(&top) {
        return Err(Fail::state(format!(
            "transaction {} '{}' is {:?}: its snapshot is gone, so there is nothing to compare with. ws.log shows the live ones",
            top.id, top.name, top.state
        )));
    }
    let (newer, own) = ws.span(&top)?;
    let Some(r) = through else {
        return Ok((newer, own));
    };
    let b = ws.find(r)?;
    if b.id == top.id {
        return Ok((newer, own));
    }
    let ancestor = ws.lineage(top.id).iter().any(|x| x.id == b.id);
    match (
        ancestor && Ws::is_live(b) && b.kind == TxKind::Tx,
        b.snap.as_deref(),
    ) {
        (true, Some(s)) => Ok((newer, ws.snap(s)?)),
        _ => Err(Fail::state(format!(
            "transaction {} '{}' is not a live ancestor of {} '{}'",
            b.id, b.name, top.id, top.name
        ))),
    }
}

fn changes_json(entries: Vec<Entry>, limit: usize) -> Value {
    let mut list: Vec<Change> = Vec::new();
    let (mut total, mut size, mut bytes) = (0u64, 0usize, 0u64);
    for e in entries {
        total += 1;
        bytes += e.bytes;
        // One answer is one frame: stop collecting well under 1 MiB.
        if list.len() < limit && size < 900_000 {
            let (path, path_bytes) = crate::diff::path_repr(&e.path);
            size += path.len() + 48;
            list.push(Change {
                path,
                kind: e.kind,
                bytes: e.bytes,
                path_bytes,
            });
        }
    }
    let truncated = total as usize > list.len();
    json!({ "changes": list, "total": total, "bytes": bytes, "truncated": truncated })
}

/// `ws.diff {ws, tx?, limit?}` → `{changes: [{path, kind, bytes}], total, truncated}`:
/// what `tx` (default: the head) changed.
pub fn diff(p: &WsParams, t0: f64) -> R<Value> {
    with(&p.ws, |ws| {
        ws.sync();
        let (newer, older) = trees_for(ws, p.tx.as_ref(), None)?;
        let mut v = changes_json(ws.changes(&newer, &older)?, p.limit.unwrap_or(2000));
        v["ms"] = json!(ms_since(t0));
        Ok(v)
    })
}

/// `ws.changedSince {ws, tx}` → the same shape: everything changed since
/// `tx` began, up to the head.
pub fn changed_since(p: &WsParams, t0: f64) -> R<Value> {
    with(&p.ws, |ws| {
        let Some(since) = p.tx.as_ref().or(p.since.as_ref()) else {
            return Err(Fail::bad(
                "ws.changedSince needs 'tx': the transaction to measure from, by id or name",
            ));
        };
        ws.sync();
        let (newer, older) = trees_for(ws, None, Some(since))?;
        let mut v = changes_json(ws.changes(&newer, &older)?, p.limit.unwrap_or(2000));
        v["ms"] = json!(ms_since(t0));
        Ok(v)
    })
}

/// What `ws.export` needs: the changes, with the files to read them from.
/// `tx` picks the state to export (default: the head; may be a branch) and
/// `since` the transaction to start from (default: the base, so the patch
/// applies to a pristine copy of the base).
pub fn export_entries(p: &WsParams) -> R<(String, Vec<Entry>)> {
    with(&p.ws, |ws| {
        let top = match &p.tx {
            Some(r) => ws.find(r)?.id,
            None => ws.meta.head,
        };
        let root = ws.lineage(top).last().map_or(top, |t| t.id);
        // After the root was rolled back, the lineage ends at a closed record: the live root has the base.
        let root = if ws.tx(root).is_some_and(Ws::is_live) {
            root
        } else {
            ws.trunk().last().map_or(root, |t| t.id)
        };
        let since = p.since.clone().unwrap_or(TxRef::Id(root));
        ws.sync();
        let (newer, older) = trees_for(ws, p.tx.as_ref(), Some(&since))?;
        Ok((ws.meta.base.clone(), ws.changes(&newer, &older)?))
    })
}

/// Where `ws.apply` writes: the workspace directory, or a branch's copy of it.
pub fn apply_target(p: &WsParams) -> R<(String, String)> {
    with(&p.ws, |ws| match &p.branch {
        None => Ok((ws.meta.base.clone(), format!("{ROOT}{}", ws.meta.path))),
        Some(r) => {
            let b = ws.find(r)?;
            match (b.kind, Ws::is_live(b), b.snap.as_deref()) {
                (TxKind::Branch, true, Some(s)) => Ok((
                    ws.meta.base.clone(),
                    ws.snaps()
                        .join(s)
                        .join(ws.scope())
                        .to_string_lossy()
                        .into_owned(),
                )),
                _ => Err(Fail::state(format!(
                    "{} '{}' is not a live branch",
                    b.id, b.name
                ))),
            }
        }
    })
}

/// An exit event counts the transaction's changes only while it has written
/// at most this many inodes and changed at most this many entries; past it
/// the event has no `changed`.
const EXIT_COUNT_LIMIT: usize = 20_000;

pub fn exec_view(ws_id: &str, branch: Option<&TxRef>) -> R<ExecView> {
    with(ws_id, |ws| match branch {
        None => Ok(ExecView {
            path: ws.meta.path.clone(),
            branch_mount: None,
            cpus_each: None,
            tx: ws.meta.head,
        }),
        Some(r) => {
            let b = ws.find(r)?;
            if b.kind != TxKind::Branch {
                return Err(Fail::state(format!(
                    "{} '{}' is a transaction, not a branch; an exec with only 'ws' already runs in the head transaction",
                    b.id, b.name
                )));
            }
            match (Ws::is_live(b), b.snap.as_deref()) {
                // The branch covers the whole volume, so that is where it is bound.
                (true, Some(s)) => Ok(ExecView {
                    path: ws.meta.volume.clone(),
                    branch_mount: Some(ws.snaps().join(s).to_string_lossy().into_owned()),
                    cpus_each: b.cpus_each,
                    tx: b.id,
                }),
                _ => Err(Fail::state(format!(
                    "branch {} '{}' was dropped",
                    b.id, b.name
                ))),
            }
        }
    })
}

/// Files the transaction an exec ran in has changed so far: the head's as
/// it is now, or the branch's.
pub fn changed_after_exec(ws_id: &str, view: &ExecView) -> Option<u64> {
    with(ws_id, |ws| {
        let id = if view.branch_mount.is_some() {
            view.tx
        } else {
            ws.meta.head
        };
        let t = ws.tx(id).ok_or_else(|| Fail::not_found(""))?.clone();
        ws.sync();
        Ok(ws.changed_within(&t, EXIT_COUNT_LIMIT))
    })
    .ok()
    .flatten()
}
