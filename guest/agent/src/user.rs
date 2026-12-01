//! Who an exec runs as, from the rootfs's own `/etc/passwd` and `/etc/group`.

use crate::conn::{Fail, R};

pub const DEFAULT_UID: u32 = 1000;

#[derive(Debug, Clone)]
pub struct User {
    pub uid: u32,
    pub gid: u32,
    pub groups: Vec<u32>,
    pub name: String,
    pub home: String,
    pub shell: String,
}

struct Passwd {
    name: String,
    uid: u32,
    gid: u32,
    home: String,
    shell: String,
}

fn passwd() -> Vec<Passwd> {
    let text = crate::files::read_in_root("/etc/passwd", 1 << 20).unwrap_or_default();
    String::from_utf8_lossy(&text)
        .lines()
        .filter_map(|l| {
            let f: Vec<&str> = l.split(':').collect();
            if f.len() < 7 {
                return None;
            }
            Some(Passwd {
                name: f[0].to_string(),
                uid: f[2].parse().ok()?,
                gid: f[3].parse().ok()?,
                home: f[5].to_string(),
                shell: f[6].to_string(),
            })
        })
        .collect()
}

fn groups_of(name: &str, primary: u32) -> Vec<u32> {
    let text = crate::files::read_in_root("/etc/group", 1 << 20).unwrap_or_default();
    let mut out = vec![primary];
    for l in String::from_utf8_lossy(&text).lines() {
        let f: Vec<&str> = l.split(':').collect();
        if f.len() < 4 {
            continue;
        }
        let Ok(gid) = f[2].parse::<u32>() else {
            continue;
        };
        if f[3].split(',').any(|m| m == name) && !out.contains(&gid) && out.len() < 32 {
            out.push(gid);
        }
    }
    out
}

fn from_entry(p: &Passwd) -> User {
    User {
        uid: p.uid,
        gid: p.gid,
        groups: groups_of(&p.name, p.gid),
        name: p.name.clone(),
        home: if p.home.is_empty() {
            "/".into()
        } else {
            p.home.clone()
        },
        shell: if p.shell.is_empty() {
            "/bin/sh".into()
        } else {
            p.shell.clone()
        },
    }
}

fn numeric(uid: u32, gid: Option<u32>, db: &[Passwd]) -> User {
    match db.iter().find(|p| p.uid == uid) {
        Some(p) => {
            let mut u = from_entry(p);
            if let Some(g) = gid {
                u.gid = g;
                u.groups = vec![g];
            }
            u
        }
        None => {
            let gid = gid.unwrap_or(uid);
            User {
                uid,
                gid,
                groups: vec![gid],
                name: uid.to_string(),
                home: "/".into(),
                shell: "/bin/sh".into(),
            }
        }
    }
}

/// `None` is the default: uid 1000, with the name, group, home and shell
/// the rootfs gives it if it has such a user. Root only when asked.
pub fn resolve(spec: Option<&str>) -> R<User> {
    let db = passwd();
    let Some(spec) = spec.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(numeric(DEFAULT_UID, None, &db));
    };
    let (who, group) = match spec.split_once(':') {
        Some((w, g)) => (w, Some(g)),
        None => (spec, None),
    };
    let gid = match group {
        None => None,
        Some(g) => Some(g.parse::<u32>().map_err(|_| {
            Fail::bad(format!(
                "user '{spec}': the group must be a number, as in '1000:1000'"
            ))
        })?),
    };
    if let Ok(uid) = who.parse::<u32>() {
        return Ok(numeric(uid, gid, &db));
    }
    if let Some(p) = db.iter().find(|p| p.name == who) {
        let mut u = from_entry(p);
        if let Some(g) = gid {
            u.gid = g;
            u.groups = vec![g];
        }
        return Ok(u);
    }
    if who == "root" {
        return Ok(numeric(0, gid, &db));
    }
    let known: Vec<&str> = db.iter().map(|p| p.name.as_str()).take(20).collect();
    Err(Fail::not_found(format!(
        "user '{who}' is not in this rootfs's /etc/passwd; it has: {}. Use one of them, a numeric uid, or omit 'user' for uid {DEFAULT_UID}",
        if known.is_empty() { "no users".to_string() } else { known.join(", ") }
    )))
}
