//! Minimal Unix98 PTY helper using `/dev/ptmx` and `devpts` (`/dev/pts/*`).

use std::ffi::CStr;
use std::fs::File;
use std::io;
use std::os::unix::io::{AsRawFd, FromRawFd, RawFd};

pub struct PtyPair {
    pub master: File,
    pub slave_fd: RawFd,
}

impl Drop for PtyPair {
    fn drop(&mut self) {
        if self.slave_fd >= 0 {
            unsafe {
                libc::close(self.slave_fd);
            }
        }
    }
}

impl PtyPair {
    /// Take ownership of the master end without running `Drop` (which
    /// would close `slave_fd` while the child still needs its copy).
    /// The caller closes `slave_fd` itself once the child has dup2'ed it.
    pub fn into_master(self) -> File {
        let this = std::mem::ManuallyDrop::new(self);
        // SAFETY: ownership of the `master` field transfers to the
        // returned File; ManuallyDrop prevents a double drop.
        unsafe { std::ptr::read(&this.master) }
    }
}

/// Duplicate a file descriptor with `O_CLOEXEC` set so child processes never
/// inherit the PTY master end.
pub fn dup_cloexec(fd: RawFd) -> io::Result<File> {
    let dup_fd = unsafe { libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 0) };
    if dup_fd < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(unsafe { File::from_raw_fd(dup_fd) })
}

pub fn open_pty(cols: u32, rows: u32) -> io::Result<PtyPair> {
    unsafe {
        let master_fd = libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC);
        if master_fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let master = File::from_raw_fd(master_fd);

        if libc::grantpt(master_fd) != 0 {
            return Err(io::Error::last_os_error());
        }
        if libc::unlockpt(master_fd) != 0 {
            return Err(io::Error::last_os_error());
        }
        let name_ptr = libc::ptsname(master_fd);
        if name_ptr.is_null() {
            return Err(io::Error::last_os_error());
        }
        let slave_name = CStr::from_ptr(name_ptr).to_owned();
        let slave_fd = libc::open(
            slave_name.as_ptr(),
            libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC,
        );
        if slave_fd < 0 {
            return Err(io::Error::last_os_error());
        }

        let ws = libc::winsize {
            ws_row: rows.min(u16::MAX as u32) as u16,
            ws_col: cols.min(u16::MAX as u32) as u16,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        libc::ioctl(master_fd, libc::TIOCSWINSZ, &ws);

        Ok(PtyPair { master, slave_fd })
    }
}

pub fn set_window_size(master: &File, cols: u32, rows: u32) {
    let ws = libc::winsize {
        ws_row: rows.min(u16::MAX as u32) as u16,
        ws_col: cols.min(u16::MAX as u32) as u16,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    unsafe {
        libc::ioctl(master.as_raw_fd(), libc::TIOCSWINSZ, &ws);
    }
}

/// Set up controlling terminal and stdio for the child process (`pre_exec`).
pub unsafe fn setup_child_pty(slave_fd: RawFd) -> io::Result<()> {
    if libc::setsid() < 0 {
        return Err(io::Error::last_os_error());
    }
    if libc::ioctl(slave_fd, libc::TIOCSCTTY, 0) < 0 {
        return Err(io::Error::last_os_error());
    }
    for target in [libc::STDIN_FILENO, libc::STDOUT_FILENO, libc::STDERR_FILENO] {
        if libc::dup2(slave_fd, target) < 0 {
            return Err(io::Error::last_os_error());
        }
    }
    if slave_fd > libc::STDERR_FILENO {
        libc::close(slave_fd);
    }
    Ok(())
}
