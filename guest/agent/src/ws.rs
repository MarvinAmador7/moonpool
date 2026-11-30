//! Workspaces: a directory with transactions, branches and an undo log.
//! guest/README.md has the semantics.
//!
//! They are btrfs snapshots (`ws_snap`), so they need a btrfs root disk.
//! On any other filesystem the VM runs, and every `ws.*` call is refused.

use crate::conn::{Fail, R};
use crate::diff::Entry;
use crate::ws_snap;
use moonpool_proto::msg::{TxRef, WsParams};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};

pub use crate::ws_snap::{ExecView, STORE};

static BTRFS: AtomicBool = AtomicBool::new(false);

/// Called once the root disk is mounted, before `reopen_all`.
pub fn use_snapshots(yes: bool) {
    BTRFS.store(yes, Ordering::SeqCst);
}

fn need() -> R<()> {
    if BTRFS.load(Ordering::SeqCst) {
        Ok(())
    } else {
        Err(Fail::state("workspaces need a btrfs root disk, and this VM's is not one; build the template with scripts/build-template.sh"))
    }
}

pub fn reopen_all() {
    if need().is_ok() {
        ws_snap::reopen_all()
    }
}
pub fn open(path: &str, t0: f64) -> R<Value> {
    need()?;
    ws_snap::open(path, t0)
}
pub fn begin(p: &WsParams, t0: f64) -> R<Value> {
    need()?;
    ws_snap::begin(p, t0)
}
pub fn commit(p: &WsParams, t0: f64) -> R<Value> {
    need()?;
    ws_snap::commit(p, t0)
}
pub fn rollback(p: &WsParams, t0: f64) -> R<Value> {
    need()?;
    ws_snap::rollback(p, t0)
}
pub fn branch(p: &WsParams, t0: f64) -> R<Value> {
    need()?;
    ws_snap::branch(p, t0)
}
pub fn log(p: &WsParams, t0: f64) -> R<Value> {
    need()?;
    ws_snap::log(p, t0)
}
pub fn diff(p: &WsParams, t0: f64) -> R<Value> {
    need()?;
    ws_snap::diff(p, t0)
}
pub fn changed_since(p: &WsParams, t0: f64) -> R<Value> {
    need()?;
    ws_snap::changed_since(p, t0)
}
pub fn export_entries(p: &WsParams) -> R<(String, Vec<Entry>)> {
    need()?;
    ws_snap::export_entries(p)
}
pub fn apply_target(p: &WsParams) -> R<(String, String)> {
    need()?;
    ws_snap::apply_target(p)
}
pub fn exec_view(ws_id: &str, branch: Option<&TxRef>) -> R<ExecView> {
    need()?;
    ws_snap::exec_view(ws_id, branch)
}
pub fn changed_after_exec(ws_id: &str, view: &ExecView) -> Option<u64> {
    ws_snap::changed_after_exec(ws_id, view)
}

/// How workspaces are kept on this disk, for `stats`.
pub fn mechanism() -> Value {
    if need().is_ok() {
        json!({ "kind": "snapshots", "filesystem": "btrfs" })
    } else {
        json!({ "kind": "none" })
    }
}
