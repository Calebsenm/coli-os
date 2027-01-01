//! Minimal OpenSSH-style configuration parser for `/etc/ssh/sshd_config`.

use std::fs;
use std::path::PathBuf;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PermitRootLogin {
    No,
    ProhibitPassword,
    Yes,
}

#[derive(Debug, Clone)]
pub struct SshdConfig {
    pub listen_address: String,
    pub port: u16,
    pub host_key: PathBuf,
    pub permit_root_login: PermitRootLogin,
    pub pubkey_authentication: bool,
    pub password_authentication: bool,
    pub authorized_keys_file: String,
    pub max_auth_tries: u32,
}

impl Default for SshdConfig {
    fn default() -> Self {
        Self {
            listen_address: "0.0.0.0".to_string(),
            port: 22,
            host_key: PathBuf::from("/var/lib/ssh/ssh_host_ed25519_key"),
            permit_root_login: PermitRootLogin::No,
            pubkey_authentication: true,
            password_authentication: false,
            authorized_keys_file: ".ssh/authorized_keys".to_string(),
            max_auth_tries: 6,
        }
    }
}

fn parse_bool(value: &str) -> Option<bool> {
    match value.to_ascii_lowercase().as_str() {
        "yes" | "true" | "1" => Some(true),
        "no" | "false" | "0" => Some(false),
        _ => None,
    }
}

impl SshdConfig {
    pub fn load(path: &str) -> Result<Self, String> {
        let Ok(contents) = fs::read_to_string(path) else {
            // Fall back to safe defaults if config file does not exist.
            return Ok(Self::default());
        };
        Self::parse(&contents, path)
    }

    pub fn parse(contents: &str, source: &str) -> Result<Self, String> {
        let mut cfg = Self::default();
        for (idx, raw_line) in contents.lines().enumerate() {
            let line = raw_line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let mut parts = line.split_whitespace();
            let Some(key) = parts.next() else {
                continue;
            };
            let rest = parts.collect::<Vec<_>>().join(" ");
            if rest.is_empty() {
                return Err(format!("{source}:{}: missing value for '{key}'", idx + 1));
            }
            match key.to_ascii_lowercase().as_str() {
                "listenaddress" => cfg.listen_address = rest,
                "port" => {
                    cfg.port = rest
                        .parse::<u16>()
                        .map_err(|_| format!("{source}:{}: invalid port '{rest}'", idx + 1))?;
                }
                "hostkey" => cfg.host_key = PathBuf::from(rest),
                "permitrootlogin" => {
                    cfg.permit_root_login = match rest.to_ascii_lowercase().as_str() {
                        "no" => PermitRootLogin::No,
                        "prohibit-password" | "without-password" => {
                            PermitRootLogin::ProhibitPassword
                        }
                        "yes" => PermitRootLogin::Yes,
                        _ => {
                            return Err(format!(
                                "{source}:{}: invalid PermitRootLogin '{rest}'",
                                idx + 1
                            ));
                        }
                    };
                }
                "pubkeyauthentication" => {
                    cfg.pubkey_authentication = parse_bool(&rest).ok_or_else(|| {
                        format!(
                            "{source}:{}: invalid PubkeyAuthentication '{rest}'",
                            idx + 1
                        )
                    })?;
                }
                "passwordauthentication" => {
                    cfg.password_authentication = parse_bool(&rest).ok_or_else(|| {
                        format!(
                            "{source}:{}: invalid PasswordAuthentication '{rest}'",
                            idx + 1
                        )
                    })?;
                }
                "authorizedkeysfile" => cfg.authorized_keys_file = rest,
                "maxauthtries" => {
                    let tries = rest.parse::<u32>().map_err(|_| {
                        format!("{source}:{}: invalid MaxAuthTries '{rest}'", idx + 1)
                    })?;
                    cfg.max_auth_tries = tries.max(1);
                }
                // Ignore unsupported OpenSSH directives gracefully.
                _ => {}
            }
        }
        Ok(cfg)
    }

    pub fn bind_addr(&self) -> String {
        if self.listen_address.contains(':') && !self.listen_address.starts_with('[') {
            format!("[{}]:{}", self.listen_address, self.port)
        } else {
            format!("{}:{}", self.listen_address, self.port)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_valid_config_and_preserves_hash_in_values() {
        let cfg = SshdConfig::parse(
            "\
# comment
Port 2222
ListenAddress ::1
PermitRootLogin prohibit-password
PasswordAuthentication yes
MaxAuthTries 3
HostKey /var/lib/ssh/key#1
",
            "test",
        )
        .expect("parse config");
        assert_eq!(cfg.port, 2222);
        assert_eq!(cfg.bind_addr(), "[::1]:2222");
        assert_eq!(cfg.permit_root_login, PermitRootLogin::ProhibitPassword);
        assert!(cfg.password_authentication);
        assert_eq!(cfg.max_auth_tries, 3);
        assert_eq!(cfg.host_key, PathBuf::from("/var/lib/ssh/key#1"));
    }

    #[test]
    fn rejects_invalid_port() {
        assert!(SshdConfig::parse("Port notanumber", "test").is_err());
    }
}
