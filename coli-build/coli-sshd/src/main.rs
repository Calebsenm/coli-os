//! `colios-sshd` — minimal SSH server for ColiOS backed by `russh`.
//!
//! Features:
//! - Reads `/etc/ssh/sshd_config` (safe defaults: root login disabled, key auth on).
//! - Atomically generates `/var/lib/ssh/ssh_host_ed25519_key` on first start
//!   (dir 0700, file 0600 from creation) — host keys are never baked into the ISO.
//! - Public key auth via `<home>/.ssh/authorized_keys` (strict owner/perm check).
//! - Optional password auth for non-root users via `/usr/sbin/unix_chkpwd`
//!   (password + account expiry).
//! - Drops supplementary groups (`setgroups`), `gid`, and `uid` before spawning.
//! - Supports `exec` and interactive `shell` (Unix98 PTY via `/dev/ptmx` + `devpts`
//!   with `O_CLOEXEC`, falling back to pipes if PTY allocation fails).
//! - Writes `/run/sshd.pid` and handles `SIGTERM`/`SIGINT` cleanly.

mod auth;
mod config;
mod pty;

use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::net::SocketAddr;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::os::unix::io::AsRawFd;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command as StdCommand, Stdio};
use std::sync::Arc;
use std::time::Duration;

use russh::keys::ssh_key::LineEnding;
use russh::keys::{Algorithm, HashAlg, PrivateKey};
use russh::server::{Auth, ChannelOpenHandle, Handler, Msg, Server, Session, VerifiedPublicKey};
use russh::{Channel, ChannelId, Pty};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::process::Command as TokioCommand;
use tokio::sync::mpsc;

use crate::auth::{is_key_authorized, lookup_user, verify_password, UserAccount};
use crate::config::SshdConfig;

const PID_FILE: &str = "/run/sshd.pid";

struct PidFileGuard {
    path: &'static str,
    pid: u32,
}

impl PidFileGuard {
    fn create(path: &'static str) -> Option<Self> {
        let pid = std::process::id();
        if let Some(parent) = Path::new(path).parent() {
            let _ = fs::create_dir_all(parent);
        }
        fs::write(path, format!("{pid}\n")).ok()?;
        Some(Self { path, pid })
    }
}

impl Drop for PidFileGuard {
    fn drop(&mut self) {
        if let Ok(contents) = fs::read_to_string(self.path) {
            if contents.trim() == self.pid.to_string() {
                let _ = fs::remove_file(self.path);
            }
        }
    }
}

struct PtyRequest {
    term: String,
    cols: u32,
    rows: u32,
}

struct RunningSession {
    stdin_tx: Option<mpsc::Sender<Vec<u8>>>,
    master_fd: Option<Arc<fs::File>>,
    child_pid: u32,
}

impl RunningSession {
    fn close_stdin(&mut self) {
        self.stdin_tx.take();
    }

    fn terminate_child(&mut self) {
        self.stdin_tx.take();
        if self.child_pid > 0 {
            unsafe {
                libc::kill(self.child_pid as i32, libc::SIGHUP);
            }
            self.child_pid = 0;
        }
    }
}

struct SshClientHandler {
    cfg: Arc<SshdConfig>,
    peer: Option<SocketAddr>,
    user: Option<UserAccount>,
    auth_failures: u32,
    pty_req: HashMap<ChannelId, PtyRequest>,
    running: HashMap<ChannelId, RunningSession>,
}

impl Drop for SshClientHandler {
    fn drop(&mut self) {
        for run in self.running.values_mut() {
            run.terminate_child();
        }
    }
}

struct ColiSshServer {
    cfg: Arc<SshdConfig>,
}

impl Server for ColiSshServer {
    type Handler = SshClientHandler;

    fn new_client(&mut self, peer: Option<SocketAddr>) -> Self::Handler {
        SshClientHandler {
            cfg: self.cfg.clone(),
            peer,
            user: None,
            auth_failures: 0,
            pty_req: HashMap::new(),
            running: HashMap::new(),
        }
    }
}

fn ensure_host_key(path: &Path) -> Result<PrivateKey, String> {
    if path.exists() {
        let pem = fs::read_to_string(path)
            .map_err(|e| format!("failed to read host key {}: {e}", path.display()))?;
        let key = PrivateKey::from_openssh(&pem)
            .map_err(|e| format!("failed to parse host key {}: {e}", path.display()))?;
        return Ok(key);
    }

    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create {}: {e}", parent.display()))?;
        let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
    }

    let mut rng = rand::rng();
    let key = PrivateKey::random(&mut rng, Algorithm::Ed25519)
        .map_err(|e| format!("failed to generate ed25519 host key: {e}"))?;
    let pem = key
        .to_openssh(LineEnding::LF)
        .map_err(|e| format!("failed to encode ed25519 host key: {e}"))?;

    // Create with mode 0600 atomically (no 0644 umask window).
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .map_err(|e| format!("failed to create host key {}: {e}", path.display()))?;
    file.write_all(pem.as_bytes())
        .map_err(|e| format!("failed to write host key {}: {e}", path.display()))?;
    let _ = file.sync_all();

    let fp = key.public_key().fingerprint(HashAlg::Sha256);
    eprintln!("colios-sshd: generated host key {} ({fp})", path.display());
    Ok(key)
}

fn drop_privileges_pre_exec(uid: u32, gid: u32, groups: &[u32]) -> io::Result<()> {
    // Manual runs as the target user (dev on a high port) cannot call
    // setgroups/setgid/setuid at all; only drop when actually root.
    unsafe {
        let euid = libc::geteuid();
        if euid != 0 {
            return if uid == euid {
                Ok(())
            } else {
                Err(io::Error::from_raw_os_error(libc::EPERM))
            };
        }
    }
    unsafe {
        if !groups.is_empty() && libc::setgroups(groups.len(), groups.as_ptr()) != 0 {
            return Err(io::Error::last_os_error());
        }
        if libc::setgid(gid) != 0 {
            return Err(io::Error::last_os_error());
        }
        if libc::setuid(uid) != 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

impl SshClientHandler {
    fn reject_auth(&mut self) -> Result<Auth, russh::Error> {
        self.auth_failures += 1;
        if self.auth_failures >= self.cfg.max_auth_tries {
            return Err(russh::Error::Disconnect);
        }
        Ok(Auth::reject())
    }

    fn spawn_command(
        &mut self,
        channel: ChannelId,
        session: &mut Session,
        exec_cmd: Option<String>,
    ) -> Result<(), russh::Error> {
        let Some(user) = self.user.clone() else {
            return session.channel_failure(channel);
        };
        let pty_req = self.pty_req.remove(&channel);
        let handle = session.handle();
        let (stdin_tx, mut stdin_rx) = mpsc::channel::<Vec<u8>>(64);

        let term = pty_req
            .as_ref()
            .map(|p| p.term.clone())
            .unwrap_or_else(|| "xterm".to_string());
        let path_env = if user.uid == 0 {
            "/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin"
        } else {
            "/usr/local/bin:/bin:/usr/bin"
        };

        // Prefer a real Unix98 PTY when requested by the client.
        if let Some(req) = pty_req {
            if let Ok(pair) = pty::open_pty(req.cols, req.rows) {
                let slave_fd = pair.slave_fd;
                let master_write = pty::dup_cloexec(pair.master.as_raw_fd()).ok();
                let master_file = Arc::new(pair.into_master());
                let mut cmd = StdCommand::new(&user.shell);
                if let Some(command_line) = exec_cmd.as_deref() {
                    cmd.arg("-c").arg(command_line);
                } else {
                    cmd.arg("-l");
                }
                cmd.current_dir(&user.home)
                    .env_clear()
                    .env("HOME", &user.home)
                    .env("USER", &user.name)
                    .env("LOGNAME", &user.name)
                    .env("SHELL", &user.shell)
                    .env("PATH", path_env)
                    .env("TERM", &term);
                let uid = user.uid;
                let gid = user.gid;
                let groups = user.groups.clone();
                unsafe {
                    cmd.pre_exec(move || {
                        pty::setup_child_pty(slave_fd)?;
                        drop_privileges_pre_exec(uid, gid, &groups)?;
                        Ok(())
                    });
                }
                match cmd.spawn() {
                    Ok(mut child) => {
                        let child_pid = child.id();
                        let master_read = master_file.clone();
                        self.running.insert(
                            channel,
                            RunningSession {
                                stdin_tx: Some(stdin_tx),
                                master_fd: Some(master_file),
                                child_pid,
                            },
                        );
                        if let Some(mut writer) = master_write {
                            tokio::task::spawn_blocking(move || {
                                while let Some(bytes) = stdin_rx.blocking_recv() {
                                    if writer.write_all(&bytes).is_err() {
                                        break;
                                    }
                                    let _ = writer.flush();
                                }
                            });
                        }
                        let handle_out = handle.clone();
                        let rt = tokio::runtime::Handle::current();
                        tokio::task::spawn_blocking(move || {
                            use std::io::Read;
                            let Ok(mut reader) = master_read.try_clone() else {
                                return;
                            };
                            let mut buf = [0u8; 4096];
                            loop {
                                match reader.read(&mut buf) {
                                    Ok(0) => break,
                                    Ok(n) => {
                                        let data = buf[..n].to_vec();
                                        if rt.block_on(handle_out.data(channel, data)).is_err() {
                                            break;
                                        }
                                    }
                                    Err(_) => break,
                                }
                            }
                            let code = child
                                .wait()
                                .ok()
                                .and_then(|s| s.code())
                                .unwrap_or(1) as u32;
                            let _ = rt.block_on(handle_out.exit_status_request(channel, code));
                            let _ = rt.block_on(handle_out.eof(channel));
                            let _ = rt.block_on(handle_out.close(channel));
                        });
                        unsafe {
                            libc::close(slave_fd);
                        }
                        return session.channel_success(channel);
                    }
                    Err(e) => {
                        unsafe {
                            libc::close(slave_fd);
                        }
                        eprintln!("colios-sshd: pty spawn failed, falling back to pipes: {e}");
                    }
                }
            }
        }

        // Pipe fallback (always works for `exec` and environments without devpts).
        let mut cmd = TokioCommand::new(&user.shell);
        if let Some(command_line) = exec_cmd {
            cmd.arg("-c").arg(command_line);
        } else {
            cmd.arg("-l");
        }
        cmd.current_dir(&user.home)
            .env_clear()
            .env("HOME", &user.home)
            .env("USER", &user.name)
            .env("LOGNAME", &user.name)
            .env("SHELL", &user.shell)
            .env("PATH", path_env)
            .env("TERM", &term)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let uid = user.uid;
        let gid = user.gid;
        let groups = user.groups.clone();
        unsafe {
            cmd.pre_exec(move || drop_privileges_pre_exec(uid, gid, &groups));
        }

        match cmd.spawn() {
            Ok(mut child) => {
                let child_pid = child.id().unwrap_or(0);
                self.running.insert(
                    channel,
                    RunningSession {
                        stdin_tx: Some(stdin_tx),
                        master_fd: None,
                        child_pid,
                    },
                );
                if let Some(mut child_stdin) = child.stdin.take() {
                    tokio::spawn(async move {
                        while let Some(bytes) = stdin_rx.recv().await {
                            if child_stdin.write_all(&bytes).await.is_err() {
                                break;
                            }
                        }
                    });
                }
                let handle_stdout = handle.clone();
                let stdout_task = child.stdout.take().map(|mut stdout| {
                    tokio::spawn(async move {
                        let mut buf = [0u8; 4096];
                        while let Ok(n) = stdout.read(&mut buf).await {
                            if n == 0 {
                                break;
                            }
                            if handle_stdout
                                .data(channel, buf[..n].to_vec())
                                .await
                                .is_err()
                            {
                                break;
                            }
                        }
                    })
                });
                let handle_stderr = handle.clone();
                let stderr_task = child.stderr.take().map(|mut stderr| {
                    tokio::spawn(async move {
                        let mut buf = [0u8; 4096];
                        while let Ok(n) = stderr.read(&mut buf).await {
                            if n == 0 {
                                break;
                            }
                            if handle_stderr
                                .extended_data(channel, 1, buf[..n].to_vec())
                                .await
                                .is_err()
                            {
                                break;
                            }
                        }
                    })
                });
                tokio::spawn(async move {
                    let status = child.wait().await;
                    if let Some(t) = stdout_task {
                        let _ = t.await;
                    }
                    if let Some(t) = stderr_task {
                        let _ = t.await;
                    }
                    let code = status.ok().and_then(|s| s.code()).unwrap_or(1) as u32;
                    let _ = handle.exit_status_request(channel, code).await;
                    let _ = handle.eof(channel).await;
                    let _ = handle.close(channel).await;
                });
                session.channel_success(channel)
            }
            Err(e) => {
                eprintln!("colios-sshd: spawn failed for '{}': {e}", user.name);
                session.channel_failure(channel)
            }
        }
    }
}

impl Handler for SshClientHandler {
    type Error = russh::Error;

    async fn auth_publickey(
        &mut self,
        user: &str,
        key: VerifiedPublicKey<'_>,
    ) -> Result<Auth, Self::Error> {
        let Some(acct) = lookup_user(user) else {
            return self.reject_auth();
        };
        if is_key_authorized(&self.cfg, &acct, key.public_key) {
            eprintln!(
                "colios-sshd: accepted publickey for '{}' from {:?}",
                acct.name, self.peer
            );
            self.user = Some(acct);
            Ok(Auth::Accept)
        } else {
            self.reject_auth()
        }
    }

    async fn auth_password(&mut self, user: &str, password: &str) -> Result<Auth, Self::Error> {
        let acct = lookup_user(user);
        if verify_password(&self.cfg, acct.as_ref(), user, password) {
            if let Some(a) = acct {
                eprintln!(
                    "colios-sshd: accepted password for '{}' from {:?}",
                    a.name, self.peer
                );
                self.user = Some(a);
                return Ok(Auth::Accept);
            }
        }
        self.reject_auth()
    }

    async fn channel_open_session(
        &mut self,
        _channel: Channel<Msg>,
        reply: ChannelOpenHandle,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        let _ = reply.accept().await;
        Ok(())
    }

    async fn pty_request(
        &mut self,
        channel: ChannelId,
        term: &str,
        col_width: u32,
        row_height: u32,
        _pix_width: u32,
        _pix_height: u32,
        _modes: &[(Pty, u32)],
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        self.pty_req.insert(
            channel,
            PtyRequest {
                term: term.to_string(),
                cols: col_width.max(20),
                rows: row_height.max(5),
            },
        );
        session.channel_success(channel)
    }

    async fn window_change_request(
        &mut self,
        channel: ChannelId,
        col_width: u32,
        row_height: u32,
        _pix_width: u32,
        _pix_height: u32,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        if let Some(run) = self.running.get(&channel) {
            if let Some(master) = &run.master_fd {
                pty::set_window_size(master, col_width, row_height);
            }
        }
        Ok(())
    }

    async fn shell_request(
        &mut self,
        channel: ChannelId,
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        self.spawn_command(channel, session, None)
    }

    async fn exec_request(
        &mut self,
        channel: ChannelId,
        data: &[u8],
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        let cmd = String::from_utf8_lossy(data).into_owned();
        self.spawn_command(channel, session, Some(cmd))
    }

    async fn data(
        &mut self,
        channel: ChannelId,
        data: &[u8],
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        if let Some(run) = self.running.get(&channel) {
            if let Some(tx) = &run.stdin_tx {
                let _ = tx.send(data.to_vec()).await;
            }
        }
        Ok(())
    }

    async fn channel_eof(
        &mut self,
        channel: ChannelId,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        // Only close stdin; keep master_fd for window resize and let stdout drain.
        if let Some(run) = self.running.get_mut(&channel) {
            run.close_stdin();
        }
        Ok(())
    }

    async fn channel_close(
        &mut self,
        channel: ChannelId,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        if let Some(mut run) = self.running.remove(&channel) {
            run.terminate_child();
        }
        Ok(())
    }
}

fn parse_args() -> (String, bool) {
    let mut cfg_path = "/etc/ssh/sshd_config".to_string();
    let mut keygen_only = false;
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--config" | "-f" => {
                if let Some(v) = args.next() {
                    cfg_path = v;
                }
            }
            "--keygen" => keygen_only = true,
            "--help" | "-h" => {
                println!("Usage: colios-sshd [--config PATH] [--keygen]");
                std::process::exit(0);
            }
            other => {
                eprintln!("colios-sshd: unknown argument '{other}'");
                std::process::exit(2);
            }
        }
    }
    (cfg_path, keygen_only)
}

async fn wait_for_shutdown() {
    use tokio::signal::unix::{signal, SignalKind};
    let mut sigterm = signal(SignalKind::terminate()).ok();
    let mut sigint = signal(SignalKind::interrupt()).ok();
    tokio::select! {
        _ = async {
            if let Some(s) = sigterm.as_mut() { s.recv().await; } else { std::future::pending::<()>().await; }
        } => {}
        _ = async {
            if let Some(s) = sigint.as_mut() { s.recv().await; } else { std::future::pending::<()>().await; }
        } => {}
    }
}

#[tokio::main]
async fn main() {
    let (cfg_path, keygen_only) = parse_args();
    let cfg = match SshdConfig::load(&cfg_path) {
        Ok(c) => Arc::new(c),
        Err(e) => {
            eprintln!("colios-sshd: config error: {e}");
            std::process::exit(1);
        }
    };

    let host_key = match ensure_host_key(&cfg.host_key) {
        Ok(k) => k,
        Err(e) => {
            eprintln!("colios-sshd: {e}");
            std::process::exit(1);
        }
    };
    if keygen_only {
        return;
    }

    let mut ssh_cfg = russh::server::Config::default();
    ssh_cfg.auth_rejection_time = Duration::from_secs(2);
    ssh_cfg.inactivity_timeout = Some(Duration::from_secs(3600));
    ssh_cfg.keys.push(host_key);

    let bind = cfg.bind_addr();
    let listener = match TcpListener::bind(&bind).await {
        Ok(l) => l,
        Err(e) => {
            eprintln!("colios-sshd: failed to bind {bind}: {e}");
            std::process::exit(1);
        }
    };
    let _pid_guard = PidFileGuard::create(PID_FILE);
    eprintln!(
        "colios-sshd: listening on {bind} (root={:?}, pubkey={}, password={}, max_auth_tries={})",
        cfg.permit_root_login,
        cfg.pubkey_authentication,
        cfg.password_authentication,
        cfg.max_auth_tries
    );

    let mut server = ColiSshServer { cfg };
    tokio::select! {
        res = server.run_on_socket(Arc::new(ssh_cfg), &listener) => {
            if let Err(e) = res {
                eprintln!("colios-sshd: server error: {e}");
                std::process::exit(1);
            }
        }
        _ = wait_for_shutdown() => {
            eprintln!("colios-sshd: shutting down cleanly");
        }
    }
}
