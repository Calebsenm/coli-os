//! Account lookup, supplementary groups, OpenSSH `authorized_keys` matching
//! (with ownership/mode checks), and password checking via ColiOS's
//! `/usr/sbin/unix_chkpwd` helper.

use std::fs;
use std::io::Write;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use russh::keys::PublicKey;

use crate::config::{PermitRootLogin, SshdConfig};

#[derive(Debug, Clone)]
pub struct UserAccount {
    pub name: String,
    pub uid: u32,
    pub gid: u32,
    pub groups: Vec<u32>,
    pub home: PathBuf,
    pub shell: PathBuf,
}

pub fn lookup_supplementary_groups(username: &str, primary_gid: u32) -> Vec<u32> {
    let mut gids = vec![primary_gid];
    let Ok(contents) = fs::read_to_string("/etc/group") else {
        return gids;
    };
    for line in contents.lines() {
        let mut fields = line.split(':');
        let Some(_name) = fields.next() else {
            continue;
        };
        let Some(_pw) = fields.next() else {
            continue;
        };
        let Some(gid_str) = fields.next() else {
            continue;
        };
        let Some(members) = fields.next() else {
            continue;
        };
        let Ok(gid) = gid_str.parse::<u32>() else {
            continue;
        };
        if members.split(',').any(|m| m.trim() == username) && !gids.contains(&gid) {
            gids.push(gid);
        }
    }
    gids
}

pub fn lookup_user(username: &str) -> Option<UserAccount> {
    if username.is_empty() || username.contains(':') || username.contains('\0') {
        return None;
    }
    let contents = fs::read_to_string("/etc/passwd").ok()?;
    for line in contents.lines() {
        let mut fields = line.split(':');
        let name = fields.next()?;
        if name != username {
            continue;
        }
        let _pw = fields.next()?;
        let uid = fields.next()?.parse::<u32>().ok()?;
        let gid = fields.next()?.parse::<u32>().ok()?;
        let _gecos = fields.next()?;
        let home = fields.next()?;
        let shell = fields.next()?;
        let groups = lookup_supplementary_groups(name, gid);
        return Some(UserAccount {
            name: name.to_string(),
            uid,
            gid,
            groups,
            home: PathBuf::from(home),
            shell: if shell.is_empty() {
                PathBuf::from("/bin/sh")
            } else {
                PathBuf::from(shell)
            },
        });
    }
    None
}

pub fn root_allowed(cfg: &SshdConfig, is_password: bool) -> bool {
    match cfg.permit_root_login {
        PermitRootLogin::No => false,
        PermitRootLogin::ProhibitPassword => !is_password,
        PermitRootLogin::Yes => true,
    }
}

pub fn authorized_keys_path(cfg: &SshdConfig, user: &UserAccount) -> PathBuf {
    let raw = cfg.authorized_keys_file.replace("%u", &user.name);
    let p = Path::new(&raw);
    if p.is_absolute() {
        p.to_path_buf()
    } else {
        user.home.join(p)
    }
}

/// Ensure a file or directory is owned by `owner_uid` (or root) and is neither
/// group- nor world-writable, rejecting symlinks on the target path.
fn check_strict_perms(path: &Path, owner_uid: u32, expect_dir: bool) -> bool {
    let Ok(meta) = fs::symlink_metadata(path) else {
        return false;
    };
    let ft = meta.file_type();
    if ft.is_symlink() {
        return false;
    }
    if expect_dir && !ft.is_dir() {
        return false;
    }
    if !expect_dir && !ft.is_file() {
        return false;
    }
    let uid = meta.uid();
    if uid != owner_uid && uid != 0 {
        return false;
    }
    if (meta.mode() & 0o022) != 0 {
        return false;
    }
    true
}

pub fn is_key_authorized(cfg: &SshdConfig, user: &UserAccount, presented: &PublicKey) -> bool {
    if !cfg.pubkey_authentication {
        return false;
    }
    if user.uid == 0 && !root_allowed(cfg, false) {
        return false;
    }
    let path = authorized_keys_path(cfg, user);
    if let Some(parent) = path.parent() {
        if !check_strict_perms(parent, user.uid, true) {
            eprintln!(
                "colios-sshd: refusing {} (bad parent perms/owner)",
                path.display()
            );
            return false;
        }
    }
    if !check_strict_perms(&path, user.uid, false) {
        return false;
    }
    let Ok(contents) = fs::read_to_string(&path) else {
        return false;
    };
    let presented_bytes = presented.key_data();
    for raw_line in contents.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Ok(parsed) = PublicKey::from_openssh(line) {
            if parsed.key_data() == presented_bytes {
                return true;
            }
        }
    }
    false
}

fn chkpwd_helper() -> Option<&'static str> {
    if Path::new("/usr/sbin/unix_chkpwd").is_file() {
        Some("/usr/sbin/unix_chkpwd")
    } else if Path::new("/sbin/unix_chkpwd").is_file() {
        Some("/sbin/unix_chkpwd")
    } else {
        None
    }
}

fn run_chkpwd(helper: &str, username: &str, mode: &str, password: Option<&str>) -> bool {
    let Ok(mut child) = Command::new(helper)
        .arg(username)
        .arg(mode)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    else {
        return false;
    };
    if let Some(pw) = password {
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(pw.as_bytes());
            let _ = stdin.write_all(&[0u8]);
        }
    } else {
        drop(child.stdin.take());
    }
    child.wait().map(|s| s.success()).unwrap_or(false)
}

/// Verify a user's password and expiry via ColiOS's `/usr/sbin/unix_chkpwd`.
/// Keeps `colios-sshd` statically linked against musl (no direct glibc/PAM dep).
pub fn verify_password(cfg: &SshdConfig, user: Option<&UserAccount>, username: &str, password: &str) -> bool {
    if !cfg.password_authentication || password.is_empty() {
        return false;
    }
    let Some(helper) = chkpwd_helper() else {
        return false;
    };
    let Some(acct) = user else {
        // Equalize work with unknown users to reduce username timing leaks.
        let _ = run_chkpwd(helper, username, "nonull", Some(password));
        return false;
    };
    if acct.uid == 0 && !root_allowed(cfg, true) {
        return false;
    }
    if !run_chkpwd(helper, &acct.name, "nonull", Some(password)) {
        return false;
    }
    run_chkpwd(helper, &acct.name, "chkexpiry", None)
}
