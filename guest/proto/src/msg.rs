//! JSON messages carried in type-0 frames (SPEC §3.5).
//!
//! A request is `{id, method, params}`. The answer is `{id, result}` or
//! `{id, error: {code, message}}`. Streaming methods then send data frames
//! and finish with an event, `{event: "exit" | "end", ...}`.
//!
//! Unknown fields are ignored and missing ones take their defaults, so
//! either side can be the newer one.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

/// The protocol version this crate speaks.
pub const PROTOCOL: u32 = 1;

/// vsock port the agent listens on.
pub const CONTROL_PORT: u32 = 1;
/// The host's CID. The agent accepts no other peer.
pub const HOST_CID: u32 = 2;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Request {
    /// Echoed in the answer. Any JSON value.
    #[serde(default)]
    pub id: Value,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ErrorBody {
    /// Stable, for programs: `bad_request`, `unknown_method`, `unavailable`,
    /// `not_found`, `exists`, `invalid_state`, `no_rootfs`, `exec_failed`,
    /// `handshake_failed`, `unsupported_protocol`, `io`.
    pub code: String,
    /// For the model: what was refused and what to do instead.
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Response {
    #[serde(default)]
    pub id: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<ErrorBody>,
}

impl Response {
    pub fn ok(id: Value, result: Value) -> Response {
        Response {
            id,
            result: Some(result),
            error: None,
        }
    }
    pub fn err(id: Value, code: &str, message: impl Into<String>) -> Response {
        Response {
            id,
            result: None,
            error: Some(ErrorBody {
                code: code.to_string(),
                message: message.into(),
            }),
        }
    }
    pub fn to_bytes(&self) -> Vec<u8> {
        serde_json::to_vec(self).unwrap_or_else(|_| b"{}".to_vec())
    }
}

/// Parses a request frame. Never panics; the error is a message for the peer.
pub fn parse_request(payload: &[u8]) -> Result<Request, String> {
    serde_json::from_slice::<Request>(payload).map_err(|e| format!("not a request: {e}"))
}

// ---- hello, handshake ------------------------------------------------------

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
pub struct ProtocolRange {
    pub min: u32,
    pub max: u32,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct HelloParams {
    pub protocol: Option<ProtocolRange>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HelloResult {
    pub agent: String,
    pub protocol: u32,
    pub generation: u64,
    /// Kernel start to the agent listening, in milliseconds.
    pub boot_ms: f64,
    /// True between `fs.freeze` and `handshake` or `fs.thaw`.
    pub frozen: bool,
    /// False if `/dev/vda` could not be mounted; `rootfs_error` says why.
    pub rootfs: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rootfs_error: Option<String>,
    pub ms: f64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Identity {
    pub hostname: Option<String>,
    pub machine_id: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct HandshakeParams {
    pub generation: u64,
    pub fork: bool,
    /// Base64 (standard alphabet), 64 bytes from the host's generator.
    pub entropy: String,
    /// Host wall clock, milliseconds since the Unix epoch.
    pub wall_clock: Option<f64>,
    pub identity: Option<Identity>,
}

// ---- exec ------------------------------------------------------------------

/// `tty: true` or `tty: {cols, rows}`.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
#[serde(untagged)]
pub enum Tty {
    On(bool),
    Size { cols: u16, rows: u16 },
}

impl Tty {
    pub fn size(&self) -> Option<(u16, u16)> {
        match *self {
            Tty::On(false) => None,
            Tty::On(true) => Some((80, 24)),
            Tty::Size { cols, rows } => Some((cols, rows)),
        }
    }
}

/// A transaction or branch, by id or by the name the agent gave it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(untagged)]
pub enum TxRef {
    Id(u64),
    Name(String),
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct ExecStart {
    pub argv: Vec<String>,
    pub env: BTreeMap<String, String>,
    pub cwd: Option<String>,
    /// A name, `uid` or `uid:gid`. Absent: uid 1000. `"root"` must be asked for.
    pub user: Option<String>,
    pub tty: Option<Tty>,
    /// Whether stdin frames will follow. False gives the process `/dev/null`.
    pub stdin: bool,
    pub timeout_ms: Option<u64>,
    /// Per stream. Absent or 0: no cap.
    pub output_cap_bytes: Option<u64>,
    pub ws: Option<String>,
    pub branch: Option<TxRef>,
    /// Cap the exec's cgroup memory, in MiB. Absent: no limit. Written to `memory.max`.
    pub memory_mb: Option<u64>,
    /// Cap the processes the exec's cgroup may hold. Absent: no limit. Written to `pids.max`.
    pub max_pids: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(untagged)]
pub enum SignalSpec {
    Number(i32),
    Name(String),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecSignal {
    pub signal: SignalSpec,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct ExecResize {
    pub cols: u16,
    pub rows: u16,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq)]
pub struct StreamBytes {
    pub stdout: u64,
    pub stderr: u64,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Cost {
    pub wall_ms: f64,
    pub cpu_ms: f64,
    pub peak_rss_mb: f64,
    pub disk_written_mb: f64,
}

/// The last frame of an exec.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExitEvent {
    /// Always `"exit"`.
    pub event: String,
    pub code: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub signal: Option<String>,
    pub timed_out: bool,
    /// What the process wrote, sent or not, so the helper can detect loss.
    pub bytes: StreamBytes,
    /// Bytes cut by `outputCapBytes`.
    pub truncated: StreamBytes,
    pub cost: Cost,
    /// With `ws`: entries in the transaction's layer after this exec.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub changed: Option<u64>,
    pub ms: f64,
}

// ---- files -----------------------------------------------------------------

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct CopyIn {
    pub path: String,
    pub mode: Option<u32>,
    /// Bytes that follow. Absent: an empty type-4 frame ends the data.
    pub size: Option<u64>,
    /// Absent: the owner of the directory the file lands in.
    pub uid: Option<u32>,
    pub gid: Option<u32>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct CopyOut {
    pub path: String,
}

// ---- workspaces ------------------------------------------------------------

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct WsOpen {
    pub path: String,
}

/// Parameters shared by the `ws.*` methods; each uses the fields it needs.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct WsParams {
    pub ws: String,
    /// begin: the intent. branch: a prefix for the branch names.
    pub name: Option<String>,
    /// branch: one name per branch, instead of `name`.
    pub names: Option<Vec<String>>,
    /// commit, diff, changedSince, export: which transaction or branch.
    pub tx: Option<TxRef>,
    /// rollback: the transaction to undo, with everything after it.
    pub to: Option<TxRef>,
    /// export: leave out what was changed before this transaction began.
    pub since: Option<TxRef>,
    /// apply: write into this branch instead of the head.
    pub branch: Option<TxRef>,
    /// branch: how many.
    pub count: Option<u32>,
    /// branch: cap the CPU each branch's execs may use, as a number of vCPUs
    /// (cpu bandwidth, fractional allowed). Absent: no cap. Recorded on each
    /// branch; every exec bound to it gets this cap on its cgroup `cpu.max`.
    #[serde(rename = "cpusEach")]
    pub cpus_each: Option<f64>,
    /// diff, changedSince: most entries to return.
    pub limit: Option<usize>,
    /// commit: `false` keeps the layer instead of merging it into the parent.
    pub flatten: Option<bool>,
    /// apply: skip the check that the patch was made against the same base.
    pub force: Option<bool>,
    /// apply: workspace-relative path prefixes the patch may not touch, so a clean-room verify keeps
    /// the template's tools, runner and config instead of the attempt's (SPEC §3.4). A prefix
    /// protects that entry and everything under it; entries under one are neither written nor deleted.
    pub protected: Vec<String>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum ChangeKind {
    Added,
    Modified,
    Deleted,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Change {
    /// Relative to the workspace path.
    pub path: String,
    pub kind: ChangeKind,
    /// Size of the new file; 0 for directories and deletions.
    pub bytes: u64,
    /// Set only when `path` is not valid UTF-8: base64 (standard alphabet)
    /// of the path's raw bytes, so the exact name can still be recovered
    /// (`path` is then a lossy rendering, with U+FFFD for the bad bytes). A
    /// consumer that only reads `path` is unaffected; one that needs the
    /// exact bytes reads this. Absent for a UTF-8 path.
    #[serde(rename = "pathBytes", default, skip_serializing_if = "Option::is_none")]
    pub path_bytes: Option<String>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum TxKind {
    Tx,
    Branch,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum TxState {
    Open,
    Committed,
    RolledBack,
}

/// One node of the undo tree, as `ws.log` returns it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TxInfo {
    pub id: u64,
    pub name: String,
    pub parent: Option<u64>,
    /// Milliseconds since the Unix epoch, by the guest clock.
    pub at: u64,
    pub changed: u64,
    pub kind: TxKind,
    pub state: TxState,
}

/// A path carried losslessly beside a lossy string list: the entry's index
/// in that list and base64 (standard alphabet) of its raw bytes. Present only
/// for a path that is not valid UTF-8.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct RawPath {
    /// Index into the list this refers to (`Manifest::deleted`).
    pub index: u64,
    /// Base64 (standard alphabet) of the path's raw bytes.
    pub path_bytes: String,
}

/// Head of a patch stream (`ws.export`, `ws.apply`).
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct Manifest {
    pub base: String,
    pub deleted: Vec<String>,
    /// For each `deleted` entry whose path is not valid UTF-8, its index and
    /// the base64 of its raw bytes, so a deletion of a non-UTF-8 path still
    /// round-trips through apply. Empty (and omitted from the JSON) when every
    /// deleted path is UTF-8, so an older reader sees the unchanged list.
    #[serde(rename = "deletedBytes", skip_serializing_if = "Vec::is_empty")]
    pub deleted_bytes: Vec<RawPath>,
    /// Tar members that follow.
    pub entries: u64,
    /// Sum of the file sizes in the tar.
    pub bytes: u64,
}

/// A patch stream starts with these 8 bytes, then a `u32` big-endian manifest
/// length, the manifest as JSON, and a tar archive of the changed files.
pub const PATCH_MAGIC: &[u8; 8] = b"MPPATCH1";

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn request_defaults() {
        let r = parse_request(br#"{"method":"ping"}"#).unwrap();
        assert_eq!(r.method, "ping");
        assert!(r.id.is_null());
        assert!(r.params.is_null());
        let r =
            parse_request(br#"{"id":"a-1","method":"x","params":{"k":1},"extra":true}"#).unwrap();
        assert_eq!(r.id, json!("a-1"));
    }

    #[test]
    fn malformed_requests_are_errors_not_panics() {
        for bad in [
            &b""[..],
            b"{",
            b"null",
            b"[]",
            b"42",
            b"{\"id\":1}",
            b"{\"method\":5}",
            b"\xff\xfe\x00",
            b"{\"method\":\"a\",\"method\":\"b\"}",
        ] {
            assert!(parse_request(bad).is_err(), "{:?}", bad);
        }
        // Deep nesting hits serde_json's recursion limit, not the stack.
        let deep = "[".repeat(100_000);
        assert!(parse_request(deep.as_bytes()).is_err());
        let deep = format!("{{\"method\":\"m\",\"params\":{}", "[".repeat(100_000));
        assert!(parse_request(deep.as_bytes()).is_err());
    }

    #[test]
    fn exec_start_parses_spec_shape() {
        let v = json!({"argv":["bun","test"],"env":{"A":"1"},"cwd":"/work","tty":{"cols":120,"rows":40},
                       "stdin":true,"timeoutMs":5000,"outputCapBytes":1024,"ws":"w1","branch":"try-a"});
        let e: ExecStart = serde_json::from_value(v).unwrap();
        assert_eq!(e.argv, ["bun", "test"]);
        assert_eq!(e.tty.unwrap().size(), Some((120, 40)));
        assert_eq!(e.timeout_ms, Some(5000));
        assert_eq!(e.branch, Some(TxRef::Name("try-a".into())));
        let e: ExecStart =
            serde_json::from_value(json!({"argv":["true"],"tty":true,"branch":3})).unwrap();
        assert_eq!(e.tty.unwrap().size(), Some((80, 24)));
        assert_eq!(e.branch, Some(TxRef::Id(3)));
        assert!(!e.stdin);
        assert!(serde_json::from_value::<ExecStart>(json!({"argv":"true"})).is_err());
        assert!(serde_json::from_value::<ExecStart>(json!({"argv":[1]})).is_err());
    }

    #[test]
    fn exit_event_shape() {
        let e = ExitEvent {
            event: "exit".into(),
            code: Some(0),
            signal: None,
            timed_out: false,
            bytes: StreamBytes {
                stdout: 5,
                stderr: 0,
            },
            truncated: StreamBytes::default(),
            cost: Cost {
                wall_ms: 1.5,
                cpu_ms: 0.5,
                peak_rss_mb: 2.0,
                disk_written_mb: 0.0,
            },
            changed: None,
            ms: 1.5,
        };
        let v = serde_json::to_value(&e).unwrap();
        assert_eq!(v["event"], "exit");
        assert_eq!(v["timedOut"], false);
        assert_eq!(v["bytes"]["stdout"], 5);
        assert_eq!(v["cost"]["peakRssMb"], 2.0);
        assert!(v.get("signal").is_none());
        assert!(v.get("changed").is_none());
    }

    #[test]
    fn responses() {
        let ok = Response::ok(json!(7), json!({"ms": 0.1}));
        assert_eq!(
            String::from_utf8(ok.to_bytes()).unwrap(),
            r#"{"id":7,"result":{"ms":0.1}}"#
        );
        let err = Response::err(json!(7), "unavailable", "frozen");
        let v: Value = serde_json::from_slice(&err.to_bytes()).unwrap();
        assert_eq!(v["error"]["code"], "unavailable");
        assert!(v.get("result").is_none());
    }

    #[test]
    fn ws_shapes() {
        let c = Change {
            path: "src/a.ts".into(),
            kind: ChangeKind::Modified,
            bytes: 10,
            path_bytes: None,
        };
        // A UTF-8 path leaves pathBytes out entirely.
        assert_eq!(
            serde_json::to_string(&c).unwrap(),
            r#"{"path":"src/a.ts","kind":"modified","bytes":10}"#
        );
        // A non-UTF-8 path keeps a lossy `path` and adds base64 `pathBytes`.
        let c = Change {
            path: "a\u{fffd}b".into(),
            kind: ChangeKind::Added,
            bytes: 1,
            path_bytes: Some("Yf9i".into()),
        };
        let j = serde_json::to_string(&c).unwrap();
        assert_eq!(
            j,
            r#"{"path":"a�b","kind":"added","bytes":1,"pathBytes":"Yf9i"}"#
        );
        let t = TxInfo {
            id: 2,
            name: "try".into(),
            parent: Some(1),
            at: 5,
            changed: 3,
            kind: TxKind::Branch,
            state: TxState::RolledBack,
        };
        let v = serde_json::to_value(&t).unwrap();
        assert_eq!(v["kind"], "branch");
        assert_eq!(v["state"], "rolledBack");
        let p: WsParams =
            serde_json::from_value(json!({"ws":"w1","to":"try","count":8,"cpusEach":1.5})).unwrap();
        assert_eq!(p.to, Some(TxRef::Name("try".into())));
        assert_eq!(p.count, Some(8));
        assert_eq!(p.cpus_each, Some(1.5));
        // Absent cpusEach stays None (no cap).
        let p: WsParams = serde_json::from_value(json!({"ws":"w1","count":8})).unwrap();
        assert_eq!(p.cpus_each, None);
        let m: Manifest =
            serde_json::from_str(r#"{"base":"git:abc","deleted":["x"],"entries":2,"bytes":9}"#)
                .unwrap();
        assert_eq!(m.deleted, ["x"]);
        // A manifest with no non-UTF-8 deletions omits deletedBytes.
        assert!(!serde_json::to_string(&m).unwrap().contains("deletedBytes"));
        // deletedBytes carries the raw bytes of a non-UTF-8 deletion, and round-trips.
        let raw = r#"{"base":"none","deleted":["a�b"],"deletedBytes":[{"index":0,"pathBytes":"Yf9i"}],"entries":0,"bytes":0}"#;
        let m2: Manifest = serde_json::from_str(raw).unwrap();
        assert_eq!(
            m2.deleted_bytes,
            [RawPath {
                index: 0,
                path_bytes: "Yf9i".into()
            }]
        );
        let back: Manifest = serde_json::from_slice(&serde_json::to_vec(&m2).unwrap()).unwrap();
        assert_eq!(back, m2);
    }
}
