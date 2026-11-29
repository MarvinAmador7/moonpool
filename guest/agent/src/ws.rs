//! Workspaces: a directory with transactions, branches and an undo log.
//! guest/README.md has the semantics.
//!
//! Two mechanisms implement them, chosen by the root disk's filesystem:
//! snapshots on btrfs (`ws_snap`), and overlayfs layers on ext4
//! (`ws_overlay`), which is the older one and stays until every template
//! has moved to btrfs.

use crate::conn::R;
use crate::diff::Entry;
use crate::{ws_overlay, ws_snap};
use moonpool_proto::msg::{TxRef, WsParams};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};

pub use crate::ws_overlay::{ExecView, BRANCHES, HUB, STORE};

static SNAPSHOTS: AtomicBool = AtomicBool::new(false);

/// Called once the root disk is mounted, before `reopen_all`.
pub fn use_snapshots(yes: bool) {
    SNAPSHOTS.store(yes, Ordering::SeqCst);
}

fn snap() -> bool {
    SNAPSHOTS.load(Ordering::SeqCst)
}

macro_rules! pick {
    ($f:ident ( $($a:expr),* )) => {
        if snap() { ws_snap::$f($($a),*) } else { ws_overlay::$f($($a),*) }
    };
}

pub fn reopen_all() {
    pick!(reopen_all())
}
pub fn open(path: &str, t0: f64) -> R<Value> {
    pick!(open(path, t0))
}
pub fn begin(p: &WsParams, t0: f64) -> R<Value> {
    pick!(begin(p, t0))
}
pub fn commit(p: &WsParams, t0: f64) -> R<Value> {
    pick!(commit(p, t0))
}
pub fn rollback(p: &WsParams, t0: f64) -> R<Value> {
    pick!(rollback(p, t0))
}
pub fn branch(p: &WsParams, t0: f64) -> R<Value> {
    pick!(branch(p, t0))
}
pub fn log(p: &WsParams, t0: f64) -> R<Value> {
    pick!(log(p, t0))
}
pub fn diff(p: &WsParams, t0: f64) -> R<Value> {
    pick!(diff(p, t0))
}
pub fn changed_since(p: &WsParams, t0: f64) -> R<Value> {
    pick!(changed_since(p, t0))
}
pub fn export_entries(p: &WsParams) -> R<(String, Vec<Entry>)> {
    pick!(export_entries(p))
}
pub fn apply_target(p: &WsParams) -> R<(String, String)> {
    pick!(apply_target(p))
}
pub fn exec_view(ws_id: &str, branch: Option<&TxRef>) -> R<ExecView> {
    pick!(exec_view(ws_id, branch))
}
pub fn changed_after_exec(ws_id: &str, view: &ExecView) -> Option<u64> {
    pick!(changed_after_exec(ws_id, view))
}

/// Runs after an exec ends.
pub fn gc_all() {
    if !snap() {
        ws_overlay::gc_all();
    }
}

/// How workspaces are kept on this disk, for `stats`.
pub fn mechanism() -> Value {
    if snap() {
        json!({ "kind": "snapshots", "filesystem": "btrfs" })
    } else {
        json!({ "kind": "layers", "filesystem": "ext4", "overlay": ws_overlay::overlay_features() })
    }
}
