//! flathead stub: the ELF launcher of an ELF-mode flathead file.
//!
//! The file is   stub | pad | blobs... | "\n" | index | footer   (see
//! posix/flathead.sh for the format). This program only has to:
//!   1. find itself (/proc/self/exe) and read the footer and index,
//!   2. copy the `busybox` entry into a memfd (or an O_TMPFILE as fallback),
//!   3. exec it as `sh -c <flathead.sh entry> ARGV0 args...`, with
//!      FLATHEAD_SELF (real path of this file) and FLATHEAD_ARGV0 (the name
//!      we were started under) added to the environment.
//! Passthrough: started as `busybox` (a symlink name), or with
//! FLATHEAD_AS=busybox, it execs the embedded busybox directly with
//! argv[0]="busybox" (multi-call mode) and the original arguments; the
//! script is not involved. The shell inside uses this to reach applets.
//! No libc, no allocator: raw syscalls and mmap'd buffers.
#![no_std]
#![no_main]

use core::arch::asm;
use core::ptr::{null, null_mut};

// ------------------------------------------------------------- syscalls --

#[cfg(target_arch = "x86_64")]
mod nr {
    pub const READ: usize = 0;
    pub const WRITE: usize = 1;
    pub const CLOSE: usize = 3;
    pub const LSEEK: usize = 8;
    pub const MMAP: usize = 9;
    pub const PREAD64: usize = 17;
    pub const FCNTL: usize = 72;
    pub const EXIT_GROUP: usize = 231;
    pub const OPENAT: usize = 257;
    pub const READLINKAT: usize = 267;
    pub const MEMFD_CREATE: usize = 319;
    pub const EXECVEAT: usize = 322;
}
#[cfg(target_arch = "aarch64")]
mod nr {
    pub const READ: usize = 63;
    pub const WRITE: usize = 64;
    pub const CLOSE: usize = 57;
    pub const LSEEK: usize = 62;
    pub const MMAP: usize = 222;
    pub const PREAD64: usize = 67;
    pub const FCNTL: usize = 25;
    pub const EXIT_GROUP: usize = 94;
    pub const OPENAT: usize = 56;
    pub const READLINKAT: usize = 78;
    pub const MEMFD_CREATE: usize = 279;
    pub const EXECVEAT: usize = 281;
}
#[cfg(target_arch = "x86_64")]
const O_TMPFILE: usize = 0o20000000 | 0o200000; // __O_TMPFILE | O_DIRECTORY
#[cfg(target_arch = "aarch64")]
const O_TMPFILE: usize = 0o20000000 | 0o40000;

const AT_FDCWD: isize = -100;
const O_RDONLY: usize = 0;
const O_RDWR: usize = 2;
const O_CLOEXEC: usize = 0o2000000;
const AT_EMPTY_PATH: usize = 0x1000;
const EINVAL: isize = 22;

#[cfg(target_arch = "x86_64")]
#[inline(always)]
unsafe fn sc(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) -> isize {
    let ret: isize;
    asm!("syscall", inlateout("rax") n as isize => ret,
         in("rdi") a, in("rsi") b, in("rdx") c, in("r10") d, in("r8") e, in("r9") f,
         lateout("rcx") _, lateout("r11") _, options(nostack));
    ret
}
#[cfg(target_arch = "aarch64")]
#[inline(always)]
unsafe fn sc(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) -> isize {
    let ret: isize;
    asm!("svc 0", in("x8") n, inlateout("x0") a as isize => ret,
         in("x1") b, in("x2") c, in("x3") d, in("x4") e, in("x5") f, options(nostack));
    ret
}

// ------------------------------------------- entry point & libc stand-ins --

#[cfg(target_arch = "x86_64")]
#[unsafe(naked)]
#[no_mangle]
pub unsafe extern "C" fn _start() -> ! {
    core::arch::naked_asm!("mov rdi, rsp", "and rsp, -16", "call {m}", m = sym start)
}
#[cfg(target_arch = "aarch64")]
#[unsafe(naked)]
#[no_mangle]
pub unsafe extern "C" fn _start() -> ! {
    core::arch::naked_asm!("mov x0, sp", "bl {m}", m = sym start)
}

// The compiler may emit calls to these; volatile keeps them from turning back
// into calls to themselves.
use core::ffi::c_void;
#[no_mangle]
pub unsafe extern "C" fn memcpy(d: *mut c_void, s: *const c_void, n: usize) -> *mut c_void {
    let (dp, sp) = (d as *mut u8, s as *const u8);
    let mut i = 0;
    while i < n { core::ptr::write_volatile(dp.add(i), core::ptr::read_volatile(sp.add(i))); i += 1; }
    d
}
#[no_mangle]
pub unsafe extern "C" fn memmove(d: *mut c_void, s: *const c_void, n: usize) -> *mut c_void {
    if (d as usize) <= (s as usize) { return memcpy(d, s, n); }
    let (dp, sp) = (d as *mut u8, s as *const u8);
    let mut i = n;
    while i > 0 { i -= 1; core::ptr::write_volatile(dp.add(i), core::ptr::read_volatile(sp.add(i))); }
    d
}
#[no_mangle]
pub unsafe extern "C" fn memset(d: *mut c_void, c: i32, n: usize) -> *mut c_void {
    let dp = d as *mut u8;
    let mut i = 0;
    while i < n { core::ptr::write_volatile(dp.add(i), c as u8); i += 1; }
    d
}
#[no_mangle]
pub unsafe extern "C" fn memcmp(a: *const c_void, b: *const c_void, n: usize) -> i32 {
    let (ap, bp) = (a as *const u8, b as *const u8);
    let mut i = 0;
    while i < n {
        let (x, y) = (core::ptr::read_volatile(ap.add(i)), core::ptr::read_volatile(bp.add(i)));
        if x != y { return x as i32 - y as i32; }
        i += 1;
    }
    0
}
#[no_mangle]
pub unsafe extern "C" fn bcmp(a: *const c_void, b: *const c_void, n: usize) -> i32 { memcmp(a, b, n) }

#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! { die(b"internal error\n", 70) }

// -------------------------------------------------------------- helpers --

fn die(msg: &[u8], code: usize) -> ! {
    unsafe {
        sc(nr::WRITE, 2, b"flathead: ".as_ptr() as usize, 10, 0, 0, 0);
        sc(nr::WRITE, 2, msg.as_ptr() as usize, msg.len(), 0, 0, 0);
        loop { sc(nr::EXIT_GROUP, code, 0, 0, 0, 0, 0); }
    }
}

unsafe fn cstrlen(p: *const u8) -> usize { let mut n = 0; while core::ptr::read_volatile(p.add(n)) != 0 { n += 1; } n }

/// Anonymous zeroed memory.
unsafe fn alloc(n: usize) -> *mut u8 {
    let r = sc(nr::MMAP, 0, n.max(1), 3, 0x22, usize::MAX, 0); // PROT_RW, MAP_PRIVATE|ANON
    if r < 0 && r > -4096 { die(b"out of memory\n", 70); }
    r as *mut u8
}

unsafe fn pread_full(fd: usize, buf: *mut u8, n: usize, off: usize) -> bool {
    let mut got = 0;
    while got < n {
        let r = sc(nr::PREAD64, fd, buf.add(got) as usize, n - got, off + got, 0, 0);
        if r <= 0 { return false; }
        got += r as usize;
    }
    true
}
unsafe fn write_full(fd: usize, buf: *const u8, n: usize) -> bool {
    let mut put = 0;
    while put < n {
        let r = sc(nr::WRITE, fd, buf.add(put) as usize, n - put, 0, 0, 0);
        if r <= 0 { return false; }
        put += r as usize;
    }
    true
}

fn num(s: &[u8]) -> Option<usize> {
    if s.is_empty() { return None; }
    let mut v: usize = 0;
    for &c in s {
        if !c.is_ascii_digit() { return None; }
        v = v.checked_mul(10)?.checked_add((c - b'0') as usize)?;
    }
    Some(v)
}

struct Blob { blk: usize, len: usize }

/// Find the `busybox` and `flathead.sh` entries in the index lines `idx`.
fn find_entries(idx: &[u8]) -> (Option<Blob>, Option<Blob>) {
    let (mut bb, mut sh) = (None, None);
    for line in idx.split(|&c| c == b'\n') {
        let mut f = line.split(|&c| c == b' ');
        let (name, _ty, _mode, blk, len) = (f.next(), f.next(), f.next(), f.next(), f.next());
        if let (Some(name), Some(blk), Some(len)) = (name, blk, len) {
            if let (Some(blk), Some(len)) = (num(blk), num(len)) {
                if name == b"busybox" { bb = Some(Blob { blk, len }); }
                if name == b"flathead.sh" { sh = Some(Blob { blk, len }); }
            }
        }
    }
    (bb, sh)
}

// ----------------------------------------------------------------- main --

const TAIL: usize = 256 * 1024;
const SEALS: usize = 1 | 2 | 4 | 8; // SEAL, SHRINK, GROW, WRITE

struct Run { argv: *const *const u8, envp: *const *const u8 }

/// Try to exec the blob (in `fd`, fully written, still writable) via execveat.
/// Returns only on failure.
unsafe fn try_exec(fd: usize, r: &Run) {
    // Writers make exec fail with ETXTBSY: seal a memfd, or reopen an O_TMPFILE read-only.
    sc(nr::FCNTL, fd, 1033, SEALS, 0, 0, 0); // F_ADD_SEALS (ignored if not sealable)
    let mut p = *b"/proc/self/fd/\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0";
    let mut digits = [0u8; 20]; let mut n = 0; let mut v = fd;
    loop { digits[n] = b'0' + (v % 10) as u8; n += 1; v /= 10; if v == 0 { break; } }
    let mut o = 14;
    while n > 0 { n -= 1; p[o] = digits[n]; o += 1; }
    let ro = sc(nr::OPENAT, AT_FDCWD as usize, p.as_ptr() as usize, O_RDONLY | O_CLOEXEC, 0, 0, 0);
    let efd = if ro >= 0 { ro as usize } else { fd };
    sc(nr::EXECVEAT, efd, b"\0".as_ptr() as usize, r.argv as usize, r.envp as usize, AT_EMPTY_PATH, 0);
    if ro >= 0 { sc(nr::CLOSE, efd, 0, 0, 0, 0, 0); }
}

#[no_mangle]
unsafe extern "C" fn start(sp: *const usize) -> ! {
    let argc = *sp;
    let argv = sp.add(1) as *const *const u8;
    let envp = argv.add(argc + 1);

    // 1. who am I
    let selfp = alloc(4097);
    let n = sc(nr::READLINKAT, AT_FDCWD as usize, b"/proc/self/exe\0".as_ptr() as usize, selfp as usize, 4096, 0, 0);
    let mut self_len = if n > 0 { n as usize } else { 0 };
    if self_len == 0 && argc > 0 {
        let a0 = *argv; let l = cstrlen(a0);
        if l > 0 && l < 4096 && (0..l).any(|i| *a0.add(i) == b'/') { memcpy(selfp as *mut c_void, a0 as *const c_void, l); self_len = l; }
    }
    if self_len == 0 { die(b"cannot locate myself (is /proc mounted?)\n", 127); }
    let sfd = sc(nr::OPENAT, AT_FDCWD as usize, selfp as usize, O_RDONLY | O_CLOEXEC, 0, 0, 0);
    if sfd < 0 { die(b"cannot open myself\n", 126); }
    let sfd = sfd as usize;
    let size = sc(nr::LSEEK, sfd, 0, 2, 0, 0, 0);
    if size <= 0 { die(b"cannot size myself\n", 126); }
    let size = size as usize;

    // 2. footer + index
    let tn = if size < TAIL { size } else { TAIL };
    let tbuf = alloc(tn);
    if !pread_full(sfd, tbuf, tn, size - tn) { die(b"cannot read myself\n", 126); }
    let t = core::slice::from_raw_parts(tbuf, tn);
    if t.last() != Some(&b'\n') { die(b"no payload\n", 127); }
    let body = &t[..tn - 1];
    let fstart = body.iter().rposition(|&c| c == b'\n').map_or(0, |i| i + 1);
    let footer = &body[fstart..];
    let pre = b"FLATHEAD-SH 1 ";
    if footer.len() < pre.len() || &footer[..pre.len()] != pre { die(b"no payload\n", 127); }
    let mut fl = footer[pre.len()..].split(|&c| c == b' ');
    let (_llen, nidx) = (fl.next(), fl.next().and_then(num));
    let nidx = match nidx { Some(v) => v, None => die(b"corrupt footer\n", 126) };
    let mut istart = fstart;
    let mut k = 0;
    while k < nidx {
        if istart == 0 { die(b"index too large\n", 126); }
        // istart-1 is the '\n' ending the previous line; find its start
        istart = t[..istart - 1].iter().rposition(|&c| c == b'\n').map_or(0, |i| i + 1);
        k += 1;
    }
    let idx = if fstart > istart { &t[istart..fstart - 1] } else { &t[0..0] };
    let (bb, sh) = find_entries(idx);
    let bb = match bb { Some(b) => b, None => die(b"no busybox entry\n", 127) };

    // 3. argv and envp. Passthrough mode?
    let a0: *const u8 = if argc > 0 { *argv } else { b"flathead\0".as_ptr() };
    let l0 = cstrlen(a0);
    let a0s = core::slice::from_raw_parts(a0, l0);
    let base = &a0s[a0s.iter().rposition(|&c| c == b'/').map_or(0, |i| i + 1)..];
    let mut ne = 0; while !(*envp.add(ne)).is_null() { ne += 1; }
    let nenv = alloc((ne + 3) * 8) as *mut *const u8;
    let mut o = 0;
    let mut pass = base == b"busybox";
    let mut e = 0;
    while e < ne {
        let s = *envp.add(e);
        let sl = core::slice::from_raw_parts(s, cstrlen(s));
        if sl == b"FLATHEAD_AS=busybox" { pass = true; }
        let ours = sl.starts_with(b"FLATHEAD_AS=") || sl.starts_with(b"FLATHEAD_SELF=") || sl.starts_with(b"FLATHEAD_ARGV0=");
        if !ours { *nenv.add(o) = s; o += 1; }
        e += 1;
    }
    let nargv = alloc((argc + 5) * 8) as *mut *const u8;
    if pass {
        *nargv.add(0) = if base == b"busybox" { a0 } else { b"busybox\0".as_ptr() };
        let mut i = 1;
        while i < argc { *nargv.add(i) = *argv.add(i); i += 1; }
        *nargv.add(argc.max(1)) = null();
        *nenv.add(o) = null();
    } else {
        let sh = match sh { Some(b) => b, None => die(b"no flathead.sh entry\n", 127) };
        if sh.len > 120 * 1024 { die(b"flathead.sh too large for sh -c\n", 126); }
        let script = alloc(sh.len + 1);
        if !pread_full(sfd, script, sh.len, sh.blk * 512) { die(b"cannot read flathead.sh\n", 126); }
        *nargv.add(0) = b"sh\0".as_ptr();
        *nargv.add(1) = b"-c\0".as_ptr();
        *nargv.add(2) = script;
        *nargv.add(3) = a0;
        let mut i = 1;
        while i < argc { *nargv.add(3 + i) = *argv.add(i); i += 1; }
        *nargv.add(3 + argc.max(1)) = null();
        let v1 = alloc(14 + self_len + 1);
        memcpy(v1 as *mut c_void, b"FLATHEAD_SELF=".as_ptr() as *const c_void, 14);
        memcpy(v1.add(14) as *mut c_void, selfp as *const c_void, self_len);
        let v2 = alloc(15 + l0 + 1);
        memcpy(v2 as *mut c_void, b"FLATHEAD_ARGV0=".as_ptr() as *const c_void, 15);
        memcpy(v2.add(15) as *mut c_void, a0 as *const c_void, l0);
        *nenv.add(o) = v1; *nenv.add(o + 1) = v2; *nenv.add(o + 2) = null();
    }
    let run = Run { argv: nargv as *const *const u8, envp: nenv as *const *const u8 };

    // 4. busybox -> memfd, exec. Fallback: unlinked temp file in a writable dir.
    let bbuf = alloc(64 * 1024);
    let mut fill = |fd: usize| -> bool {
        let mut done = 0;
        while done < bb.len {
            let c = if bb.len - done < 65536 { bb.len - done } else { 65536 };
            if !pread_full(sfd, bbuf, c, bb.blk * 512 + done) || !write_full(fd, bbuf, c) { return false; }
            done += c;
        }
        true
    };
    // MFD_CLOEXEC|MFD_ALLOW_SEALING|MFD_EXEC, then without MFD_EXEC for kernels < 6.3
    let mut m = sc(nr::MEMFD_CREATE, b"flathead\0".as_ptr() as usize, 1 | 2 | 0x10, 0, 0, 0, 0);
    if m == -EINVAL { m = sc(nr::MEMFD_CREATE, b"flathead\0".as_ptr() as usize, 1 | 2, 0, 0, 0, 0); }
    if m >= 0 {
        if fill(m as usize) { try_exec(m as usize, &run); }
        sc(nr::CLOSE, m as usize, 0, 0, 0, 0, 0);
    }
    let dirs: [&[u8]; 4] = [b"/dev/shm\0", b"/tmp\0", b"/var/tmp\0", b"/run\0"];
    for d in dirs.iter() {
        let t = sc(nr::OPENAT, AT_FDCWD as usize, d.as_ptr() as usize, O_TMPFILE | O_RDWR | O_CLOEXEC, 0o700, 0, 0);
        if t < 0 { continue; }
        if fill(t as usize) { try_exec(t as usize, &run); }
        sc(nr::CLOSE, t as usize, 0, 0, 0, 0, 0);
    }
    let _ = null_mut::<u8>();
    die(b"cannot execute the embedded busybox (memfd and temp files both failed)\n", 126)
}
