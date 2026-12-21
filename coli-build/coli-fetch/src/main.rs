//! coli-info: basic info about ColiOS.
//! Reads /etc/os-release and /proc/sys/kernel/*, /proc/meminfo, /proc/uptime.
//! Where /proc is incomplete (hk does not yet expose sys/kernel/*,
//! cpuinfo nor uptime), uses uname(2) as fallback for host/kernel,
//! sysinfo(2) for uptime and CPUID for the CPU brand.

use std::collections::HashMap;
use std::env;
use std::fs;

fn read_trim(path: &str) -> Option<String> {
    let s = fs::read_to_string(path).ok()?;
    let s = s.trim().to_string();
    if s.is_empty() { None } else { Some(s) }
}

/// uname(2) data: fallback when /proc/sys/kernel/* are missing.
struct UnameInfo {
    sysname: String,
    nodename: String,
    release: String,
    version: String,
    machine: String,
}

fn c_string_field<const N: usize>(field: &[libc::c_char; N]) -> String {
    // SAFETY: the utsname field is a C array terminated by NUL
    // (or fully initialized); the pointer points to that valid memory.
    unsafe { std::ffi::CStr::from_ptr(field.as_ptr()) }
        .to_string_lossy()
        .trim()
        .to_string()
}

fn uname_info() -> Option<UnameInfo> {
    let mut uts: libc::utsname = unsafe { std::mem::zeroed() };
    // SAFETY: uts is valid memory for the kernel to write the struct.
    if unsafe { libc::uname(&mut uts) } != 0 {
        return None;
    }
    Some(UnameInfo {
        sysname: c_string_field(&uts.sysname),
        nodename: c_string_field(&uts.nodename),
        release: c_string_field(&uts.release),
        version: c_string_field(&uts.version),
        machine: c_string_field(&uts.machine),
    })
}

fn sysinfo_uptime_secs() -> Option<u64> {
    let mut info: libc::sysinfo = unsafe { std::mem::zeroed() };
    // SAFETY: info is valid memory; sysinfo(2) fills it on success.
    let rc = unsafe { libc::syscall(libc::SYS_sysinfo, &mut info as *mut libc::sysinfo) };
    if rc != 0 || info.uptime < 0 {
        return None;
    }
    Some(info.uptime as u64)
}

/// CPU commercial brand via CPUID (leafs 0x80000002..=4), when
/// /proc/cpuinfo does not exist.
#[cfg(target_arch = "x86_64")]
fn cpuid_brand() -> Option<String> {
    use std::arch::x86_64::__cpuid_count;
    // SAFETY: CPUID only reads registers; the brand leafs are defined
    // by the architecture in x86_64.
    unsafe {
        if __cpuid_count(0x8000_0000, 0).eax < 0x8000_0004 {
            return None;
        }
        let mut bytes = [0u8; 48];
        for (i, leaf) in [0x8000_0002u32, 0x8000_0003, 0x8000_0004]
            .iter()
            .enumerate()
        {
            let r = __cpuid_count(*leaf, 0);
            for (j, v) in [r.eax, r.ebx, r.ecx, r.edx].iter().enumerate() {
                let off = i * 16 + j * 4;
                bytes[off..off + 4].copy_from_slice(&v.to_le_bytes());
            }
        }
        let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
        let s = String::from_utf8_lossy(&bytes[..end]).trim().to_string();
        if s.is_empty() {
            None
        } else {
            Some(s)
        }
    }
}

#[cfg(not(target_arch = "x86_64"))]
fn cpuid_brand() -> Option<String> {
    None
}

fn parse_os_release() -> HashMap<String, String> {
    let mut map = HashMap::new();
    if let Ok(text) = fs::read_to_string("/etc/os-release") {
        for line in text.lines() {
            if let Some((k, v)) = line.split_once('=') {
                map.insert(
                    k.trim().to_string(),
                    v.trim().trim_matches('"').to_string(),
                );
            }
        }
    }
    map
}

fn first_value_after(path: &str, prefix: &str) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix(prefix) {
            let value = rest.trim().to_string();
            if !value.is_empty() {
                return Some(value);
            }
        }
    }
    None
}

fn kib_to_mib(kib: u64) -> String {
    format!("{} MiB", kib / 1024)
}

fn uptime_secs() -> u64 {
    if let Some(secs) = read_trim("/proc/uptime")
        .and_then(|raw| raw.split_whitespace().next()?.parse::<f64>().ok())
        .filter(|s| *s > 0.0)
    {
        return secs as u64;
    }
    sysinfo_uptime_secs().unwrap_or(0)
}

fn format_uptime() -> String {
    let total = uptime_secs();
    let d = total / 86400;
    let h = (total % 86400) / 3600;
    let m = (total % 3600) / 60;
    let s = total % 60;
    if d > 0 {
        format!("{d}d {h}h {m}m")
    } else if h > 0 {
        format!("{h}h {m}m {s}s")
    } else {
        format!("{m}m {s}s")
    }
}

fn main() {
    let os = parse_os_release();
    let pretty = os
        .get("PRETTY_NAME")
        .or_else(|| os.get("NAME"))
        .cloned()
        .unwrap_or_else(|| "ColiOS".to_string());
    let vendor = os.get("VENDOR_NAME").cloned();
    let version = os.get("VERSION_ID").cloned().unwrap_or_default();

    let uts = uname_info();
    let host = uts
        .as_ref()
        .map(|u| u.nodename.clone())
        .filter(|s| !s.is_empty())
        .or_else(|| read_trim("/proc/sys/kernel/hostname"))
        .or_else(|| read_trim("/etc/hostname"))
        .or_else(|| env::var("HOSTNAME").ok())
        .unwrap_or_else(|| "unknown".to_string());
    let kernel = match &uts {
        Some(u) => [u.sysname.as_str(), u.release.as_str(), u.version.as_str()]
            .iter()
            .filter(|s| !s.is_empty())
            .copied()
            .collect::<Vec<_>>()
            .join(" "),
        None => String::new(),
    };
    let kernel = if kernel.is_empty() {
        let osrelease = read_trim("/proc/sys/kernel/osrelease").unwrap_or_default();
        let kernel_version = read_trim("/proc/sys/kernel/version").unwrap_or_default();
        let ostype = read_trim("/proc/sys/kernel/ostype").unwrap_or_default();
        [ostype, osrelease, kernel_version]
            .iter()
            .filter(|s| !s.is_empty())
            .cloned()
            .collect::<Vec<_>>()
            .join(" ")
    } else {
        kernel
    };
    let cpu_base = first_value_after("/proc/cpuinfo", "model name")
        .or_else(|| first_value_after("/proc/cpuinfo", "Model"))
        .or_else(cpuid_brand)
        .unwrap_or_else(|| {
            uts.as_ref()
                .map(|u| u.machine.clone())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "unknown".to_string())
        });
    let cpu_cores = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1);
    let cpu = if cpu_cores > 1 {
        format!("{cpu_base} ×{cpu_cores}")
    } else {
        cpu_base
    };
    let mem_total = first_value_after("/proc/meminfo", "MemTotal:")
        .and_then(|s| s.split_whitespace().next()?.parse::<u64>().ok());
    let mem_avail = first_value_after("/proc/meminfo", "MemAvailable:")
        .and_then(|s| s.split_whitespace().next()?.parse::<u64>().ok());
    let shell = env::var("SHELL")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "login shell".to_string());

    // Reference illustration palette: cyan/turquoise -> violet -> magenta -> blue.
    // Disabled via NO_COLOR or TERM=dumb.
    let color = env::var_os("NO_COLOR").is_none()
        && env::var("TERM").map(|t| t != "dumb").unwrap_or(true);
    let paint = |code: &str, text: &str| -> String {
        if color {
            format!("\u{1b}[{code}m{text}\u{1b}[0m")
        } else {
            text.to_string()
        }
    };
    let label = |text: &str| paint("1;36", text);

    let logo = r##":::...                              .                                      
 .::::::..                         ::.                                     
  .:::::-:::-:                    :::.                                     
    :::::::--::--.               .::::.                                    
    .:::--:::::-----:           .::::::                                    
     .::::::---:::=--=+:        .:::::--                                   
       .::::::::--::====+=.    .::::-:-+                                   
       ..::::::::::--=====+=:  .:::::-=+.                                  
         .:::::::------=====++-.::::-==+:       -+:                          
           ..:::::::::-========++-:-====-     -+++++++:                    
            .::::::::::--========++=====-  .=+++++++++++:                  
             ...:::::::---========+++====---=+++*******++=:.               
               .::::::::::-==========--------=*********+::::-==-:          
                  ..::::::::-=========------=**++++-.             .==:     
                   .:::::-::::-========-----++++=.                     :-. 
                      .::::::-::--====------=++-                           
                          .::::--------------=:                            
                         :-------------------                              
                       :-------------------.                               
                     .-----------------::                                  
                    :--------------:..                                     
                  :-----=.......                                           
                .----+**+                                                  
              :==++****+.                                                  
           .-=+**++*+=+:                                                   
         :=+=:+*=.++.:.                                                    
      .==:  :+-  --                                                        
           :.   .                                                          "##;
    // True Color by anatomical zones with gradients (geometry intact):
    // wings turquoise/cyan, body lilac->violet, head violet, throat
    // purple->magenta, peak blue with golden accent and tail violet->blue.
    fn mix(a: (u8, u8, u8), b: (u8, u8, u8), t: f32) -> (u8, u8, u8) {
        let t = t.clamp(0.0, 1.0);
        (
            (a.0 as f32 + (b.0 as f32 - a.0 as f32) * t).round() as u8,
            (a.1 as f32 + (b.1 as f32 - a.1 as f32) * t).round() as u8,
            (a.2 as f32 + (b.2 as f32 - a.2 as f32) * t).round() as u8,
        )
    }
    fn ramp(rgb: (u8, u8, u8)) -> String {
        format!("38;2;{};{};{}", rgb.0, rgb.1, rgb.2)
    }
    let logo_color = |row: usize, col: usize| -> String {
        const TURQ: (u8, u8, u8) = (65, 215, 220);
        const CYAN: (u8, u8, u8) = (75, 225, 240);
        const AZUL: (u8, u8, u8) = (50, 125, 230);
        const VIOLETA: (u8, u8, u8) = (145, 75, 220);
        const MORADO: (u8, u8, u8) = (110, 55, 190);
        const LILA: (u8, u8, u8) = (175, 145, 225);
        const MAGENTA: (u8, u8, u8) = (200, 80, 220);
        const DORADO: (u8, u8, u8) = (255, 205, 90);
        let rf = row as f32;
        let cf = col as f32;
        // Anatomical zones over the exact geometry (rows 0-27, cols 0-74):
        // - far wing: upper-right cluster (rows 0-7, col>=32)
        // - main wing: upper-left mass up to its diagonal edge
        // - head: right part of the body (rows 8-14, col>=36), small throat
        //   purple below (rows 12-15, col 40-46)
        // - peak: from col 47 (rows 9-10) / col 44 (11-14), golden tip
        // - body: lilac->violet (rows 9-21); turquoise patch rows 19-21
        // - tail: violet->blue from row 22
        let rgb = if row == 8 && col == 38 {
            (255, 255, 255) // eye: '=' existing on the base of the peak, in white
        } else if (row == 9 && col >= 46)
            || (row == 10 && col >= 43)
            || ((11..=12).contains(&row) && col >= 45)
            || (row == 13 && col >= 66)
            || (row == 14 && col >= 70)
        {
            if col >= 70 {
                DORADO // golden accent on the tip of the peak
            } else {
                mix(AZUL, (120, 200, 255), (cf - 44.0) / 26.0)
            }
        } else if row <= 7 && col >= 32 {
            mix(CYAN, TURQ, rf / 7.0) // far wing: cyan -> turquoise
        } else if (12..=15).contains(&row) && (40..47).contains(&col) {
            mix(MORADO, MAGENTA, (rf - 12.0) / 3.0) // small throat
        } else if (8..=14).contains(&row) && col >= 36 {
            mix(VIOLETA, MORADO, (cf - 36.0) / 11.0) // head
        } else if (19..=21).contains(&row) && (20..30).contains(&col) {
            mix(TURQ, CYAN, cf / 30.0) // turquoise patch on the tail
        } else if row >= 22 {
            mix(VIOLETA, AZUL, (rf - 22.0) / 5.0) // tail violet -> blue
        } else if row <= 8 || (row <= 12 && col <= 20 + (row - 9) * 4) {
            if row <= 1 {
                mix(VIOLETA, TURQ, cf / 24.0) // top edge of the main wing
            } else {
                mix(TURQ, CYAN, (cf + rf) / 44.0) // main wing by diagonal
            }
        } else {
            mix(LILA, VIOLETA, (rf - 9.0) / 12.0) // back, chest and body
        };
        ramp(rgb)
    };
    for (row, line) in logo.lines().enumerate() {
        let mut out = String::new();
        for (col, ch) in line.chars().enumerate() {
            if ch == ' ' {
                out.push(ch);
            } else {
                out.push_str(&paint(&logo_color(row, col), &ch.to_string()));
            }
        }
        println!("{out}");
    }
    println!();
    let title = if version.is_empty() {
        pretty.clone()
    } else {
        format!("{pretty} ({version})")
    };
    println!("{}", paint("1;95", &title));
    if let Some(vendor) = vendor {
        println!("{} {vendor}", label("Vendor:"));
    }
    println!("{} {host}", label("Host:"));
    println!(
        "{} {}",
        label("Kernel:"),
        if kernel.is_empty() { "unknown".to_string() } else { kernel }
    );
    println!("{} {}", label("Uptime:"), format_uptime());
    println!("{} {shell}", label("Shell:"));
    println!("{} {cpu}", label("CPU:"));
    match (mem_total, mem_avail) {
        (Some(t), Some(a)) => println!(
            "{} {} / {} available",
            label("Memory:"),
            kib_to_mib(a),
            kib_to_mib(t)
        ),
        (Some(t), None) => println!("{} {}", label("Memory:"), kib_to_mib(t)),
        _ => println!("{} unknown", label("Memory:")),
    }
}
