//! Workspaces: a directory managed as a stack of overlayfs layers, with
//! transactions, branches and an undo log. guest/README.md has the
//! semantics; this comment has the mechanism.
//!
//! On disk, under `/.moonpool/ws/<id>/` (which execs see as an empty,
//! unreadable directory):
//!
//! ```text
//! meta.json            the log: every transaction, its parent, state, layer
//! l/<n>/u, l/<n>/w     layer n: overlay upper and work directories
//! trash/<k>/<n>/...    layers dropped by rollback or merged by commit,
//!                      deleted once no mount holds them
//! ```
//!
//! Mounts, for a workspace at `/work/repo`:
//!
//! - a *hub*: an empty directory bind-mounted on `/mnt/root/work/repo` and
//!   made shared. Every exec's mount namespace holds a slave copy of it.
//! - the *head*: one overlay mounted on the hub. Its upper is the head
//!   transaction's layer; its lowers are the layers of that transaction's
//!   ancestors and, last, the base directory itself (held by an `O_PATH`
//!   descriptor taken before the hub covered it).
//! - one overlay per live branch under `/run/mp/br/<ws>/<tx>`, which a
//!   branch's exec binds over the workspace path in its own namespace.
//!
//! Changing the head never unmounts anything a process is using: the new
//! overlay is attached *beneath* the current one (`MOVE_MOUNT_BENEATH`) and
//! the current one is then detached lazily. Both steps propagate to every
//! exec namespace, so a path looked up from `/` reaches the old head or the
//! new one, never a hole. Each upper directory is the upper of at most one
//! overlay at a time.

use crate::conn::{Fail, R};
use crate::diff::{self, Entry};
use crate::files::{self, ROOT};
use crate::sys::{self, Overlay};
use moonpool_proto::msg::{Change, TxInfo, TxKind, TxRef, TxState, WsParams};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs;
use std::io;
use std::os::fd::{AsRawFd, OwnedFd};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

/// The agent's own view of `/.moonpool` on the rootfs.
pub const STORE: &str = "/run/mp/store";
/// Where branch overlays are mounted. A shared mount, so dropping a branch
/// also drops the copies exec namespaces hold.
pub const BRANCHES: &str = "/run/mp/br";
/// The empty directory every hub is a bind mount of.
pub const HUB: &str = "/run/mp/hub";

const MAX_BRANCHES: u32 = 64;
/// Overlayfs takes at most 500 lower layers.
const MAX_DEPTH: usize = 400;

#[derive(Serialize, Deserialize, Clone, Debug)]
struct Tx {
    id: u64,
    name: String,
    parent: Option<u64>,
    at: u64,
    kind: TxKind,
    state: TxState,
    /// The layer that holds this transaction's changes. `None` once it was
    /// rolled back, or committed and merged into its parent.
    layer: Option<u64>,
    /// Frozen when the transaction closed; counted live while it is open.
    changed: u64,
}

#[derive(Serialize, Deserialize, Debug)]
struct Meta {
    id: String,
    path: String,
    base: String,
    head: u64,
    next_tx: u64,
    next_layer: u64,
    next_trash: u64,
    txs: Vec<Tx>,
}

struct Ws {
    meta: Meta,
    dir: PathBuf,
    /// The base directory, under the hub.
    base_fd: OwnedFd,
    /// Trash groups not yet deleted: each a directory of dropped layers.
    trash: Vec<PathBuf>,
}

#[derive(Default)]
struct Table {
    list: Vec<Ws>,
    next_id: u64,
}

static TABLE: Mutex<Table> = Mutex::new(Table { list: Vec::new(), next_id: 1 });

fn table() -> MutexGuard<'static, Table> {
    TABLE.lock().unwrap_or_else(|e| e.into_inner())
}

fn ms_since(t0: f64) -> f64 {
    sys::round3(sys::mono_ms() - t0)
}

impl Ws {
    fn mount_path(&self) -> String {
        format!("{ROOT}{}", self.meta.path)
    }
    fn layer_dir(&self, n: u64) -> PathBuf {
        self.dir.join("l").join(n.to_string())
    }
    fn upper(&self, n: u64) -> PathBuf {
        self.layer_dir(n).join("u")
    }
    fn base_path(&self) -> String {
        format!("/proc/self/fd/{}", self.base_fd.as_raw_fd())
    }
    fn branch_mount(&self, tx: u64) -> String {
        format!("{BRANCHES}/{}/{tx}", self.meta.id)
    }

    fn tx(&self, id: u64) -> Option<&Tx> {
        self.meta.txs.iter().find(|t| t.id == id)
    }
    fn tx_mut(&mut self, id: u64) -> Option<&mut Tx> {
        self.meta.txs.iter_mut().find(|t| t.id == id)
    }
    fn head(&self) -> &Tx {
        // The head always exists; fall back to the last record rather than panic.
        self.tx(self.meta.head).unwrap_or_else(|| self.meta.txs.last().expect("a workspace has a root transaction"))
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

    /// The layers under `id`'s view, top first.
    fn layers(&self, id: u64) -> Vec<u64> {
        self.lineage(id).iter().filter_map(|t| t.layer).collect()
    }

    fn is_live(t: &Tx) -> bool {
        t.layer.is_some() && t.state != TxState::RolledBack
    }

    /// Live branches whose lower layers include `id`'s layer.
    fn branches_over(&self, id: u64, except: &[u64]) -> Vec<&Tx> {
        self.meta
            .txs
            .iter()
            .filter(|b| b.kind == TxKind::Branch && Ws::is_live(b) && !except.contains(&b.id))
            .filter(|b| b.parent.is_some_and(|p| self.lineage(p).iter().any(|t| t.id == id)))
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
            let live: Vec<String> =
                self.meta.txs.iter().filter(|t| Ws::is_live(t)).map(|t| format!("{} '{}'", t.id, t.name)).collect();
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
        let tmp = self.dir.join("meta.json.tmp");
        fs::write(&tmp, serde_json::to_vec(&self.meta).map_err(io::Error::other)?)?;
        fs::rename(&tmp, self.dir.join("meta.json"))
    }

    /// Makes an empty layer. Its upper directory gets the base directory's
    /// owner and mode, because the overlay's root takes them from the upper.
    fn new_layer(&mut self) -> io::Result<u64> {
        let n = self.meta.next_layer;
        self.meta.next_layer += 1;
        let dir = self.layer_dir(n);
        fs::create_dir_all(dir.join("w"))?;
        fs::create_dir_all(dir.join("u"))?;
        let st = sys::fstat(self.base_fd.as_raw_fd())?;
        let u = sys::cpath(dir.join("u"))?;
        unsafe {
            libc::chown(u.as_ptr(), st.st_uid, st.st_gid);
            libc::chmod(u.as_ptr(), st.st_mode & 0o7777);
        }
        Ok(n)
    }

    fn new_tx(&mut self, name: Option<String>, parent: Option<u64>, kind: TxKind) -> io::Result<u64> {
        let layer = self.new_layer()?;
        let id = self.meta.next_tx;
        self.meta.next_tx += 1;
        let name = name.filter(|n| !n.is_empty()).unwrap_or_else(|| match kind {
            TxKind::Tx => format!("tx-{id}"),
            TxKind::Branch => format!("branch-{id}"),
        });
        self.meta.txs.push(Tx { id, name, parent, at: sys::wall_ms(), kind, state: TxState::Open, layer: Some(layer), changed: 0 });
        Ok(id)
    }

    /// A detached overlay over `layers` (top first; the first is the upper)
    /// and the base.
    fn overlay(&self, layers: &[u64]) -> io::Result<OwnedFd> {
        let Some((top, rest)) = layers.split_first() else {
            return Err(io::Error::other("no layer to mount"));
        };
        if rest.len() > MAX_DEPTH {
            return Err(io::Error::other(format!(
                "{} nested transactions is past the limit of {MAX_DEPTH}; commit some (commit merges a transaction into its parent)",
                rest.len()
            )));
        }
        let mut lowers: Vec<String> = rest.iter().map(|n| self.upper(*n).to_string_lossy().into_owned()).collect();
        lowers.push(self.base_path());
        let dir = self.layer_dir(*top);
        sys::overlay(&Overlay {
            lowers: &lowers,
            upper: &dir.join("u").to_string_lossy(),
            work: &dir.join("w").to_string_lossy(),
            exclusive: false,
        })
    }

    /// Makes `layers` the head. `first` is true when no head is mounted yet.
    fn switch_head(&self, layers: &[u64], first: bool) -> io::Result<()> {
        let at = self.mount_path();
        let mnt = sys::ctx(self.overlay(layers), || format!("mount workspace {}", self.meta.id))?;
        if first {
            return sys::attach(&mnt, &at, false);
        }
        match sys::attach(&mnt, &at, true) {
            Ok(()) => sys::ctx(sys::umount(&at, libc::MNT_DETACH), || format!("detach the old head of {}", self.meta.id)),
            Err(e) => {
                // No mount-beneath: detach, then attach. For an instant the
                // path shows the empty hub.
                crate::log(&format!("ws {}: mount beneath failed ({e}); switching in two steps", self.meta.id));
                sys::umount(&at, libc::MNT_DETACH)?;
                sys::attach(&mnt, &at, false)
            }
        }
    }

    fn mount_branch(&self, tx: &Tx) -> io::Result<()> {
        let at = self.branch_mount(tx.id);
        fs::create_dir_all(&at)?;
        let mut layers = vec![tx.layer.ok_or_else(|| io::Error::other("branch has no layer"))?];
        if let Some(p) = tx.parent {
            layers.extend(self.layers(p));
        }
        let mnt = self.overlay(&layers)?;
        sys::attach(&mnt, &at, false)
    }

    fn unmount_branch(&self, id: u64) {
        let at = self.branch_mount(id);
        let _ = sys::umount(&at, libc::MNT_DETACH);
        let _ = fs::remove_dir(&at);
    }

    /// Moves layers out of the stack into a trash group, to be deleted when
    /// nothing holds them.
    fn trash_layers(&mut self, layers: &[u64]) -> io::Result<()> {
        if layers.is_empty() {
            return Ok(());
        }
        let group = self.dir.join("trash").join(self.meta.next_trash.to_string());
        self.meta.next_trash += 1;
        fs::create_dir_all(&group)?;
        for n in layers {
            fs::rename(self.layer_dir(*n), group.join(n.to_string()))?;
        }
        self.trash.push(group);
        Ok(())
    }

    /// Deletes the trash groups no mount holds any more.
    fn gc(&mut self) {
        self.trash.retain(|group| {
            let Ok(rd) = fs::read_dir(group) else { return false };
            if rd.flatten().any(|layer| held(&layer.path())) {
                return true;
            }
            // Off this thread: deleting a large layer takes time the
            // caller of rollback should not wait for.
            let group = group.clone();
            let _ = std::thread::Builder::new().spawn(move || {
                if let Err(e) = fs::remove_dir_all(&group) {
                    crate::log(&format!("ws: cannot delete {}: {e}", group.display()));
                }
            });
            false
        });
    }

    /// Whether `tx`'s layer can become the head's upper again: no branch
    /// reads it, and no overlay from before a `begin` still has it as its
    /// upper (a process that kept a working directory there keeps that
    /// overlay alive). If not, the head continues in a new layer above it.
    fn can_reopen(&self, tx: u64, dropping: &[u64]) -> bool {
        self.branches_over(tx, dropping).is_empty()
            && self.tx(tx).and_then(|t| t.layer).is_some_and(|l| !held(&self.layer_dir(l)))
    }

    fn changed_of(&self, t: &Tx) -> u64 {
        match (t.state, t.layer) {
            (TxState::Open, Some(l)) => diff::count(&self.upper(l)),
            _ => t.changed,
        }
    }

    fn info(&self, t: &Tx) -> TxInfo {
        TxInfo { id: t.id, name: t.name.clone(), parent: t.parent, at: t.at, changed: self.changed_of(t), kind: t.kind, state: t.state }
    }

    /// The directory stacks for a walk: the layers of `top`'s lineage down
    /// to and including `bottom`, and everything under that.
    fn stacks(&self, top: u64, bottom: u64) -> (Vec<PathBuf>, Vec<PathBuf>) {
        let mut ups = Vec::new();
        let mut lows = Vec::new();
        let mut below = false;
        for t in self.lineage(top) {
            if let Some(l) = t.layer {
                if below { lows.push(self.upper(l)) } else { ups.push(self.upper(l)) }
            }
            if t.id == bottom {
                below = true;
            }
        }
        lows.push(PathBuf::from(self.base_path()));
        (ups, lows)
    }
}

/// Whether a live overlay still has this layer as its upper. A layer is
/// held while an overlay that writes to it is alive, and a process keeps a
/// detached overlay alive through a working directory or an open file.
/// The kernel knows, and says so when asked for a second overlay on the
/// same upper with `index=on`: EBUSY. The probe mount is never attached.
fn held(layer: &Path) -> bool {
    let empty = format!("{STORE}/empty");
    let probe = sys::overlay(&Overlay {
        lowers: std::slice::from_ref(&empty),
        upper: &layer.join("u").to_string_lossy(),
        work: &layer.join("w").to_string_lossy(),
        exclusive: true,
    });
    matches!(probe, Err(e) if sys::errno_in(&e) == libc::EBUSY)
}

// ---- setup -----------------------------------------------------------------

/// A name for the base's content, so a patch is only applied to the base it
/// was made from: the commit `HEAD` points at, when the base is a git
/// checkout. Git is the durable history (SPEC §3.5); nothing else is hashed.
fn base_name(base: &str) -> String {
    let read = |p: &str| sys::read_trim(format!("{base}/.git/{p}"));
    let Some(head) = read("HEAD") else { return "none".into() };
    let sha = match head.strip_prefix("ref: ") {
        None => Some(head.clone()),
        Some(r) => read(r).or_else(|| {
            read("packed-refs")?.lines().find_map(|l| l.strip_suffix(r).map(|s| s.trim().to_string()))
        }),
    };
    match sha {
        Some(s) if s.len() >= 40 && s.bytes().all(|b| b.is_ascii_hexdigit()) => format!("git:{s}"),
        _ => "none".into(),
    }
}

fn mount_hub(ws: &Ws) -> io::Result<()> {
    // Through the descriptor, so the bind lands on the base directory
    // itself whatever is in the path.
    sys::mount(Some(HUB), &ws.base_path(), None, libc::MS_BIND, None)?;
    sys::mount(None, &ws.mount_path(), None, libc::MS_SHARED, None)
}

/// Called once at boot, after the rootfs is mounted: remounts every
/// workspace the disk already has (after a reboot, or in a VM cloned from
/// this one's disk).
pub fn reopen_all() {
    let _ = fs::create_dir_all(format!("{STORE}/ws"));
    let _ = fs::create_dir_all(format!("{STORE}/empty"));
    let Ok(rd) = fs::read_dir(format!("{STORE}/ws")) else { return };
    let mut t = table();
    for e in rd.flatten() {
        let dir = e.path();
        match reopen(&dir) {
            Ok(ws) => {
                if let Some(n) = ws.meta.id.strip_prefix('w').and_then(|n| n.parse::<u64>().ok()) {
                    t.next_id = t.next_id.max(n + 1);
                }
                t.list.push(ws);
            }
            Err(e) => crate::log(&format!("ws: cannot reopen {}: {e}", dir.display())),
        }
    }
}

fn reopen(dir: &Path) -> io::Result<Ws> {
    let meta: Meta = serde_json::from_slice(&fs::read(dir.join("meta.json"))?).map_err(io::Error::other)?;
    let root = files::root_fd()?;
    let base_fd = files::open_in(root.as_raw_fd(), &meta.path, libc::O_PATH | libc::O_DIRECTORY)?;
    // Nothing from before the boot holds a dropped layer.
    let _ = fs::remove_dir_all(dir.join("trash"));
    let ws = Ws { meta, dir: dir.to_path_buf(), base_fd, trash: Vec::new() };
    mount_hub(&ws)?;
    ws.switch_head(&ws.layers(ws.meta.head), true)?;
    for b in ws.meta.txs.iter().filter(|b| b.kind == TxKind::Branch && Ws::is_live(b)) {
        if let Err(e) = ws.mount_branch(b) {
            crate::log(&format!("ws {}: cannot remount branch {}: {e}", ws.meta.id, b.id));
        }
    }
    Ok(ws)
}

fn normalize(path: &str) -> R<String> {
    if !path.starts_with('/') {
        return Err(Fail::bad(format!("workspace path '{path}' must be absolute, e.g. /work/repo")));
    }
    let parts = files::components(path)?;
    if parts.is_empty() {
        return Err(Fail::bad("the root directory cannot be a workspace; give a directory such as /work/repo"));
    }
    Ok(format!("/{}", parts.join("/")))
}

fn nested(a: &str, b: &str) -> bool {
    a == b || a.starts_with(&format!("{b}/")) || b.starts_with(&format!("{a}/"))
}

// ---- requests --------------------------------------------------------------

/// `ws.open {path}` → `{ws, base, path, head}`. Opening a path twice gives
/// the same workspace.
pub fn open(path: &str, t0: f64) -> R<Value> {
    let want = normalize(path)?;
    let mut t = table();
    let reply = |ws: &Ws, created: bool, t0: f64| {
        json!({ "ws": ws.meta.id, "base": ws.meta.base, "path": ws.meta.path,
                "head": ws.meta.head, "created": created, "ms": ms_since(t0) })
    };
    if let Some(ws) = t.list.iter().find(|w| w.meta.path == want) {
        return Ok(reply(ws, false, t0));
    }
    let root = files::root_fd()?;
    let open_base = || files::open_in(root.as_raw_fd(), &want, libc::O_PATH | libc::O_DIRECTORY);
    let base_fd = match open_base() {
        Ok(fd) => fd,
        Err(e) if e.raw_os_error() == Some(libc::ENOENT) => {
            // A new, empty workspace, owned by the default exec user.
            let parts = files::components(&want)?;
            let dir = files::ensure_dir(root.as_raw_fd(), &parts)?;
            let st = sys::fstat(dir.as_raw_fd())?;
            if st.st_uid == 0 {
                let p = sys::cstr(format!("/proc/self/fd/{}", dir.as_raw_fd()))?;
                unsafe { libc::chown(p.as_ptr(), crate::user::DEFAULT_UID, crate::user::DEFAULT_UID) };
            }
            open_base()?
        }
        Err(e) if e.raw_os_error() == Some(libc::ENOTDIR) => {
            return Err(Fail::bad(format!("{want} is not a directory; a workspace is a directory")))
        }
        Err(e) => return Err(Fail::new("io", format!("cannot open {want}: {e}"))),
    };
    // The real path, with symlinks resolved, is the one that gets mounted.
    let real = sys::fd_path(base_fd.as_raw_fd())?;
    let path = match real.strip_prefix(ROOT) {
        Some(p) if p.starts_with('/') => p.to_string(),
        _ => return Err(Fail::bad(format!("{want} resolves outside the root filesystem"))),
    };
    for reserved in ["/.moonpool", "/proc", "/sys", "/dev", "/run"] {
        if nested(&path, reserved) && path.len() >= reserved.len() {
            return Err(Fail::bad(format!("{path} is inside {reserved}, which cannot hold a workspace")));
        }
    }
    if let Some(ws) = t.list.iter().find(|w| w.meta.path == path) {
        return Ok(reply(ws, false, t0));
    }
    if let Some(other) = t.list.iter().find(|w| nested(&w.meta.path, &path)) {
        return Err(Fail::new(
            "exists",
            format!("{path} overlaps workspace {} at {}; workspaces cannot nest. Use that workspace, or a directory outside it", other.meta.id, other.meta.path),
        ));
    }
    let id = format!("w{}", t.next_id);
    t.next_id += 1;
    let dir = PathBuf::from(format!("{STORE}/ws/{id}"));
    fs::create_dir_all(&dir)?;
    let base = base_name(&format!("/proc/self/fd/{}", base_fd.as_raw_fd()));
    let mut ws = Ws {
        meta: Meta { id, path, base, head: 0, next_tx: 1, next_layer: 1, next_trash: 1, txs: Vec::new() },
        dir,
        base_fd,
        trash: Vec::new(),
    };
    let setup = (|| -> io::Result<()> {
        ws.meta.head = ws.new_tx(Some("open".into()), None, TxKind::Tx)?;
        mount_hub(&ws)?;
        ws.switch_head(&ws.layers(ws.meta.head), true)?;
        ws.save()
    })();
    if let Err(e) = setup {
        let _ = sys::umount(&ws.mount_path(), libc::MNT_DETACH);
        let _ = sys::umount(&ws.mount_path(), libc::MNT_DETACH);
        let _ = fs::remove_dir_all(&ws.dir);
        return Err(Fail::new("io", format!("cannot set up a workspace at {}: {e}", ws.meta.path)));
    }
    let v = reply(&ws, true, t0);
    t.list.push(ws);
    Ok(v)
}

fn with<T>(id: &str, f: impl FnOnce(&mut Ws) -> R<T>) -> R<T> {
    let mut t = table();
    let known: Vec<String> = t.list.iter().map(|w| format!("{} ({})", w.meta.id, w.meta.path)).collect();
    let Some(ws) = t.list.iter_mut().find(|w| w.meta.id == id) else {
        return Err(Fail::not_found(format!(
            "no workspace '{id}'; open one with ws.open {{path}}. Open now: {}",
            if known.is_empty() { "none".into() } else { known.join(", ") }
        )));
    };
    f(ws)
}

/// `ws.begin {ws, name}` → `{tx, name, parent}`. Pushes a layer: from now
/// on writes land in the new transaction, and the parent's layer is only
/// read.
pub fn begin(p: &WsParams, t0: f64) -> R<Value> {
    with(&p.ws, |ws| {
        let parent = ws.meta.head;
        let id = ws.new_tx(p.name.clone(), Some(parent), TxKind::Tx)?;
        if let Err(e) = ws.switch_head(&ws.layers(id), false) {
            let layer = ws.meta.txs.pop().and_then(|t| t.layer);
            if let Some(l) = layer {
                let _ = fs::remove_dir_all(ws.layer_dir(l));
            }
            return Err(e.into());
        }
        ws.meta.head = id;
        ws.save()?;
        let name = ws.head().name.clone();
        Ok(json!({ "tx": id, "name": name, "parent": parent, "ms": ms_since(t0) }))
    })
}

/// Moves what `src` (an upper directory) holds into `dst`, the upper
/// directly under it, so that `dst` alone shows what the two showed
/// together. Renames only; both are on the same filesystem.
fn merge_down(src: &Path, dst: &Path) -> io::Result<()> {
    for e in fs::read_dir(src)? {
        let e = e?;
        let (s, d) = (e.path(), dst.join(e.file_name()));
        let st = sys::lstat(&s)?;
        let below = sys::lstat(&d).ok();
        if sys::is_dir(&st) && !sys::is_opaque(&s) && below.as_ref().is_some_and(sys::is_dir) {
            // Both have the directory and they merge: go in, then carry the
            // newer attributes over.
            merge_down(&s, &d)?;
            let dc = sys::cpath(&d)?;
            unsafe {
                libc::chown(dc.as_ptr(), st.st_uid, st.st_gid);
                libc::chmod(dc.as_ptr(), st.st_mode & 0o7777);
            }
            fs::remove_dir(&s)?;
            continue;
        }
        // Anything else replaces what is below: a file, a whiteout, or a
        // directory that hides the lower one (overlayfs made it opaque).
        match below {
            Some(b) if sys::is_dir(&b) => fs::remove_dir_all(&d)?,
            Some(_) if sys::is_dir(&st) => fs::remove_file(&d)?,
            _ => {}
        }
        fs::rename(&s, &d)?;
    }
    Ok(())
}

/// `ws.commit {ws, tx?, flatten?}` → `{tx, flattened, head, changed}`.
/// Closes the head transaction: its changes now belong to its parent.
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
            return Err(Fail::state(format!("transaction {} '{}' is already {:?}", t.id, t.name, t.state).to_lowercase()));
        }
        if t.id != ws.meta.head {
            let head = ws.head();
            return Err(Fail::state(format!(
                "transaction {} '{}' has open transactions inside it; commit or roll back the innermost first: {} '{}'",
                t.id, t.name, head.id, head.name
            )));
        }
        let (Some(parent), Some(layer)) = (t.parent, t.layer) else {
            return Err(Fail::state(format!(
                "'{}' is the workspace's root transaction and has nothing to be committed into; its changes are already the workspace's state. Use ws.begin to start a transaction",
                t.name
            )));
        };
        let changed = diff::count(&ws.upper(layer));
        let parent_layer = ws.tx(parent).and_then(|t| t.layer);
        let mut flattened = false;
        if let (Some(pl), true, true) = (parent_layer, p.flatten != Some(false), ws.can_reopen(parent, &[])) {
            // Nothing may write while the files move between layers.
            crate::cgroup::freeze_all(true);
            let merged = merge_down(&ws.upper(layer), &ws.upper(pl))
                .and_then(|_| ws.switch_head(&ws.layers(parent), false));
            crate::cgroup::freeze_all(false);
            sys::ctx(merged, || format!("merge '{}' into its parent", t.name))?;
            ws.trash_layers(&[layer])?;
            ws.meta.head = parent;
            flattened = true;
        }
        if let Some(rec) = ws.tx_mut(t.id) {
            rec.state = TxState::Committed;
            rec.changed = changed;
            if flattened {
                rec.layer = None;
            }
        }
        ws.save()?;
        ws.gc();
        Ok(json!({ "tx": t.id, "name": t.name, "flattened": flattened, "head": ws.meta.head,
                   "changed": changed, "ms": ms_since(t0) }))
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
                "transaction {} '{}' is {} and has no layer left to drop{}",
                t.id,
                t.name,
                if t.state == TxState::Committed { "committed" } else { "already rolled back" },
                match (t.state, t.parent.and_then(|p| ws.tx(p))) {
                    (TxState::Committed, Some(p)) => format!("; its changes are part of {} '{}', roll back to that", p.id, p.name),
                    _ => String::new(),
                }
            )));
        }
        let on_trunk = ws.lineage(ws.meta.head).iter().any(|x| x.id == t.id);
        if t.kind == TxKind::Tx && !on_trunk {
            return Err(Fail::state(format!("transaction {} '{}' is not part of the current head", t.id, t.name)));
        }
        // Everything begun inside it goes with it.
        let dropped: Vec<Tx> = ws
            .meta
            .txs
            .iter()
            .filter(|x| Ws::is_live(x) && ws.lineage(x.id).iter().any(|a| a.id == t.id))
            .cloned()
            .collect();
        let ids: Vec<u64> = dropped.iter().map(|x| x.id).collect();
        let counts: Vec<u64> = dropped.iter().map(|x| ws.changed_of(x)).collect();

        if t.kind == TxKind::Tx {
            let new_head = match t.parent {
                // Undoing the root: start again from the base.
                None => ws.new_tx(Some("open".into()), None, TxKind::Tx)?,
                Some(parent) => {
                    if ws.can_reopen(parent, &ids) {
                        parent
                    } else {
                        // A branch reads the parent's layer, or an old
                        // overlay still writes to it, so it cannot be the
                        // upper again. Carry on in a fresh layer.
                        let name = ws.tx(parent).map(|x| format!("{}+", x.name.trim_end_matches('+')));
                        ws.new_tx(name, Some(parent), TxKind::Tx)?
                    }
                }
            };
            ws.switch_head(&ws.layers(new_head), false)?;
            ws.meta.head = new_head;
        }
        for x in dropped.iter().filter(|x| x.kind == TxKind::Branch) {
            ws.unmount_branch(x.id);
        }
        let layers: Vec<u64> = dropped.iter().filter_map(|x| x.layer).collect();
        ws.trash_layers(&layers)?;
        for (x, n) in dropped.iter().zip(&counts) {
            if let Some(rec) = ws.tx_mut(x.id) {
                rec.state = TxState::RolledBack;
                rec.layer = None;
                rec.changed = *n;
            }
        }
        ws.save()?;
        ws.gc();
        let list: Vec<Value> = dropped
            .iter()
            .zip(&counts)
            .map(|(x, n)| json!({ "id": x.id, "name": x.name, "kind": x.kind, "changed": n }))
            .collect();
        let head = ws.head();
        Ok(json!({ "dropped": list, "head": head.id, "headName": head.name,
                   "pendingDelete": ws.trash.len(), "ms": ms_since(t0) }))
    })
}

/// `ws.branch {ws, count, name? | names?}` → `{branches: [{id, name}], trunk}`.
/// Each branch is a sibling layer over the state at this moment. The head
/// moves to a sibling layer too (`trunk`), so that state stays fixed.
pub fn branch(p: &WsParams, t0: f64) -> R<Value> {
    with(&p.ws, |ws| {
        let count = p.names.as_ref().map(|n| n.len() as u32).or(p.count).unwrap_or(1);
        if count == 0 || count > MAX_BRANCHES {
            return Err(Fail::bad(format!("ws.branch count must be 1 to {MAX_BRANCHES}, got {count}")));
        }
        let parent = ws.meta.head;
        let trunk = ws.new_tx(Some("trunk".into()), Some(parent), TxKind::Tx)?;
        ws.switch_head(&ws.layers(trunk), false)?;
        ws.meta.head = trunk;
        let mut out = Vec::new();
        for i in 0..count {
            let name = match (&p.names, &p.name) {
                (Some(names), _) => names.get(i as usize).cloned(),
                (None, Some(prefix)) => Some(format!("{prefix}-{}", i + 1)),
                (None, None) => None,
            };
            let id = ws.new_tx(name, Some(parent), TxKind::Branch)?;
            let rec = ws.tx(id).cloned().ok_or_else(|| Fail::new("io", "branch record lost"))?;
            ws.mount_branch(&rec)?;
            out.push(json!({ "id": id, "name": rec.name }));
        }
        ws.save()?;
        Ok(json!({ "branches": out, "trunk": trunk, "parent": parent, "ms": ms_since(t0) }))
    })
}

/// `ws.log {ws}` → `{log: [{id, name, parent, at, changed, kind, state}], head}`.
pub fn log(p: &WsParams, t0: f64) -> R<Value> {
    with(&p.ws, |ws| {
        ws.gc();
        let log: Vec<TxInfo> = ws.meta.txs.iter().map(|t| ws.info(t)).collect();
        Ok(json!({ "log": log, "head": ws.meta.head, "path": ws.meta.path, "base": ws.meta.base,
                   "pendingDelete": ws.trash.len(), "ms": ms_since(t0) }))
    })
}

/// The stacks to walk for a request: `tx`'s changes alone, or with
/// `through`, everything from `through`'s begin to `tx`'s state.
fn stacks_for(ws: &Ws, tx: Option<&TxRef>, through: Option<&TxRef>) -> R<(Vec<PathBuf>, Vec<PathBuf>)> {
    let top = match tx {
        Some(r) => ws.find(r)?.clone(),
        None => ws.head().clone(),
    };
    if !Ws::is_live(&top) {
        return Err(Fail::state(format!(
            "transaction {} '{}' is {:?}: its layer is gone, so there is nothing to read. ws.log shows the live ones",
            top.id, top.name, top.state
        )));
    }
    let bottom = match through {
        None => top.id,
        Some(r) => {
            let b = ws.find(r)?;
            if !ws.lineage(top.id).iter().any(|x| x.id == b.id) || !Ws::is_live(b) {
                return Err(Fail::state(format!(
                    "transaction {} '{}' is not a live ancestor of {} '{}'",
                    b.id, b.name, top.id, top.name
                )));
            }
            b.id
        }
    };
    Ok(ws.stacks(top.id, bottom))
}

fn changes(ups: &[PathBuf], lows: &[PathBuf], limit: usize) -> Value {
    let mut list: Vec<Change> = Vec::new();
    let (mut total, mut size, mut bytes) = (0u64, 0usize, 0u64);
    diff::walk(ups, lows, &mut |e: Entry| {
        total += 1;
        bytes += e.bytes;
        // One answer is one frame: stop collecting well under 1 MiB.
        if list.len() < limit && size < 900_000 {
            let path = e.path.to_string_lossy().into_owned();
            size += path.len() + 48;
            list.push(Change { path, kind: e.kind, bytes: e.bytes });
        }
    });
    let truncated = total as usize > list.len();
    json!({ "changes": list, "total": total, "bytes": bytes, "truncated": truncated })
}

/// `ws.diff {ws, tx?, limit?}` → `{changes: [{path, kind, bytes}], total, truncated}`:
/// what `tx` (default: the head) changed.
pub fn diff(p: &WsParams, t0: f64) -> R<Value> {
    with(&p.ws, |ws| {
        let (ups, lows) = stacks_for(ws, p.tx.as_ref(), None)?;
        let mut v = changes(&ups, &lows, p.limit.unwrap_or(2000));
        v["ms"] = json!(ms_since(t0));
        Ok(v)
    })
}

/// `ws.changedSince {ws, tx}` → the same shape: everything changed since
/// `tx` began, up to the head.
pub fn changed_since(p: &WsParams, t0: f64) -> R<Value> {
    with(&p.ws, |ws| {
        let Some(since) = p.tx.as_ref().or(p.since.as_ref()) else {
            return Err(Fail::bad("ws.changedSince needs 'tx': the transaction to measure from, by id or name"));
        };
        let (ups, lows) = stacks_for(ws, None, Some(since))?;
        let mut v = changes(&ups, &lows, p.limit.unwrap_or(2000));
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
        let since = p.since.clone().unwrap_or(TxRef::Id(root));
        let (ups, lows) = stacks_for(ws, p.tx.as_ref(), Some(&since))?;
        let mut out = Vec::new();
        diff::walk(&ups, &lows, &mut |e| out.push(e));
        Ok((ws.meta.base.clone(), out))
    })
}

/// Where `ws.apply` writes: the head's mount, or a branch's.
pub fn apply_target(p: &WsParams) -> R<(String, String)> {
    with(&p.ws, |ws| match &p.branch {
        None => Ok((ws.meta.base.clone(), ws.mount_path())),
        Some(r) => {
            let b = ws.find(r)?;
            if b.kind != TxKind::Branch || !Ws::is_live(b) {
                return Err(Fail::state(format!("{} '{}' is not a live branch", b.id, b.name)));
            }
            Ok((ws.meta.base.clone(), ws.branch_mount(b.id)))
        }
    })
}

/// What an exec with `ws` (and maybe `branch`) needs to know.
pub struct ExecView {
    /// The workspace path inside the rootfs.
    pub path: String,
    /// The branch overlay to bind over it, for a branch's exec.
    pub branch_mount: Option<String>,
    pub tx: u64,
}

pub fn exec_view(ws_id: &str, branch: Option<&TxRef>) -> R<ExecView> {
    with(ws_id, |ws| match branch {
        None => Ok(ExecView { path: ws.meta.path.clone(), branch_mount: None, tx: ws.meta.head }),
        Some(r) => {
            let b = ws.find(r)?;
            if b.kind != TxKind::Branch {
                return Err(Fail::state(format!(
                    "{} '{}' is a transaction, not a branch; an exec with only 'ws' already runs in the head transaction",
                    b.id, b.name
                )));
            }
            if !Ws::is_live(b) {
                return Err(Fail::state(format!("branch {} '{}' was dropped", b.id, b.name)));
            }
            Ok(ExecView { path: ws.meta.path.clone(), branch_mount: Some(ws.branch_mount(b.id)), tx: b.id })
        }
    })
}

/// Entries in the layer of the transaction an exec ran in: the head's as it
/// is now, or the branch's.
pub fn changed_after_exec(ws_id: &str, view: &ExecView) -> Option<u64> {
    with(ws_id, |ws| {
        let id = if view.branch_mount.is_some() { view.tx } else { ws.meta.head };
        let t = ws.tx(id).ok_or_else(|| Fail::not_found(""))?;
        Ok(ws.changed_of(t))
    })
    .ok()
}

/// Runs after an exec ends: the process that held a dropped layer may be
/// the one that just went.
pub fn gc_all() {
    let mut t = table();
    for ws in t.list.iter_mut().filter(|w| !w.trash.is_empty()) {
        ws.gc();
    }
}

/// Whether the kernel accepts the two overlay features this agent turns
/// off, for `stats`.
pub fn overlay_features() -> Value {
    let p = |n: &str| sys::read_trim(format!("/sys/module/overlay/parameters/{n}"));
    json!({ "redirectDir": { "kernelDefault": p("redirect_dir"), "used": "off" },
            "metacopy": { "kernelDefault": p("metacopy"), "used": "off" },
            "index": { "kernelDefault": p("index"), "used": "off" } })
}

