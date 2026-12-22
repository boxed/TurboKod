//! The login keychain's lock, for the phone (docs/remote.md: `keychain`,
//! `unlock_keychain`). macOS can lock it with the screen, and then Claude
//! and `git push` (through ssh-agent) in the app's terminals can't get at
//! their keys. Unlocking happens here, in the app's own process, so in the
//! GUI login's security session that the app, its tmux server and the
//! user's ssh-agent share, not in the phone's SSH session.
//!
//! Security.framework is loaded with `dlopen` on first use, so nothing that
//! links the shim (the test suites, `tk-tui`) needs `-framework Security`.
//! The calls are the old keychain API, deprecated but the only one with a
//! lock: `SecKeychainGetStatus` and `SecKeychainUnlock`.
//!
//! There are two locks. The keychain file's is the one above; the other is
//! the user's keybag, which encrypts the data protection keychain, where
//! Apple's ssh keeps key passphrases (`UseKeychain`). The keybag locks with
//! the screen while the file stays unlocked, so the file's status alone
//! says all is well when `git push` can't sign. The password unlocks both.
//! Only MobileKeyBag, a private framework, tells (`tk_keybag_locked`).

use std::ffi::{c_char, c_int, c_void};
use std::sync::OnceLock;

type SecKeychainRef = *const c_void;
type GetStatus = unsafe extern "C" fn(SecKeychainRef, *mut u32) -> i32;
type Unlock = unsafe extern "C" fn(SecKeychainRef, u32, *const c_void, u8) -> i32;
type Open = unsafe extern "C" fn(*const c_char, *mut SecKeychainRef) -> i32;
type Release = unsafe extern "C" fn(*const c_void);

struct Security {
    get_status: GetStatus,
    unlock: Unlock,
    open: Open,
    release: Release,
}

/// `kSecUnlockStateStatus`.
const UNLOCKED: u32 = 1;
/// `errSecNotAvailable`: no Security.framework (not a Mac).
const NOT_AVAILABLE: i32 = -25291;

fn security() -> Option<&'static Security> {
    static SEC: OnceLock<Option<Security>> = OnceLock::new();
    SEC.get_or_init(|| unsafe {
        let h = libc::dlopen(
            c"/System/Library/Frameworks/Security.framework/Security".as_ptr(),
            libc::RTLD_LAZY,
        );
        if h.is_null() {
            return None;
        }
        let sym = |name: &std::ffi::CStr| libc::dlsym(h, name.as_ptr());
        let (g, u, o) = (sym(c"SecKeychainGetStatus"), sym(c"SecKeychainUnlock"), sym(c"SecKeychainOpen"));
        let r = sym(c"CFRelease");
        if g.is_null() || u.is_null() || o.is_null() || r.is_null() {
            return None;
        }
        Some(Security {
            get_status: std::mem::transmute::<*mut c_void, GetStatus>(g),
            unlock: std::mem::transmute::<*mut c_void, Unlock>(u),
            open: std::mem::transmute::<*mut c_void, Open>(o),
            release: std::mem::transmute::<*mut c_void, Release>(r),
        })
    })
    .as_ref()
}

/// The login keychain: `Library/Keychains/login.keychain-db` in the
/// user's home as the password database has it, not `$HOME` (which the
/// test suites point elsewhere).
fn login_keychain() -> Option<Vec<u8>> {
    unsafe {
        let pw = libc::getpwuid(libc::getuid());
        if pw.is_null() || (*pw).pw_dir.is_null() {
            return None;
        }
        let mut p = std::ffi::CStr::from_ptr((*pw).pw_dir).to_bytes().to_vec();
        p.extend_from_slice(b"/Library/Keychains/login.keychain-db");
        Some(p)
    }
}

/// The keychain at `path` (`len` bytes), or the login keychain when `len`
/// is 0: run `f` with it. Opening by path doesn't touch the search list.
unsafe fn with_keychain(sec: &Security, path: *const u8, len: isize, f: impl FnOnce(SecKeychainRef) -> i32) -> i32 {
    let mut p = if path.is_null() || len <= 0 {
        match login_keychain() {
            Some(p) => p,
            None => return NOT_AVAILABLE,
        }
    } else {
        std::slice::from_raw_parts(path, len as usize).to_vec()
    };
    p.push(0);
    let mut kc: SecKeychainRef = std::ptr::null();
    let rc = (sec.open)(p.as_ptr() as *const c_char, &mut kc);
    if rc != 0 || kc.is_null() {
        return if rc != 0 { rc } else { NOT_AVAILABLE };
    }
    let out = f(kc);
    (sec.release)(kc);
    out
}

/// Whether the keychain (see `with_keychain`) is locked: 1 locked,
/// 0 unlocked, or a negative OSStatus when that can't be told.
///
/// # Safety
/// `path` must point to `len` readable bytes (or be null with `len` 0).
#[no_mangle]
pub unsafe extern "C" fn tk_keychain_locked(path: *const u8, len: isize) -> c_int {
    let Some(sec) = security() else { return NOT_AVAILABLE };
    let mut status: u32 = 0;
    let rc = with_keychain(sec, path, len, |kc| (sec.get_status)(kc, &mut status));
    if rc != 0 {
        return rc;
    }
    if status & UNLOCKED != 0 { 0 } else { 1 }
}

/// Whether the user's keybag is locked (it locks with the screen): 1 locked
/// or locking, 0 unlocked or without a lock, negative when macOS won't say.
#[no_mangle]
pub extern "C" fn tk_keybag_locked() -> c_int {
    type LockState = unsafe extern "C" fn(*const c_void) -> c_int;
    static STATE: OnceLock<Option<LockState>> = OnceLock::new();
    let state = STATE.get_or_init(|| unsafe {
        let h = libc::dlopen(
            c"/System/Library/PrivateFrameworks/MobileKeyBag.framework/MobileKeyBag".as_ptr(),
            libc::RTLD_LAZY,
        );
        if h.is_null() {
            return None;
        }
        let f = libc::dlsym(h, c"MKBGetDeviceLockState".as_ptr());
        if f.is_null() {
            return None;
        }
        Some(std::mem::transmute::<*mut c_void, LockState>(f))
    });
    let Some(state) = state else { return NOT_AVAILABLE };
    // 0 unlocked, 1 locked, 2 locking, 3 no passcode.
    match unsafe { state(std::ptr::null()) } {
        0 | 3 => 0,
        1 | 2 => 1,
        _ => NOT_AVAILABLE,
    }
}

/// Unlock the keychain (see `with_keychain`) with the password `pw`
/// (`pw_len` bytes, UTF-8): 0, or the OSStatus (`errSecAuthFailed`,
/// -25293, for a wrong password). Never shows a dialog.
///
/// # Safety
/// `path` must point to `len` readable bytes (or be null with `len` 0),
/// and `pw` to `pw_len`.
#[no_mangle]
pub unsafe extern "C" fn tk_keychain_unlock(path: *const u8, len: isize, pw: *const u8, pw_len: isize) -> c_int {
    let Some(sec) = security() else { return NOT_AVAILABLE };
    if pw.is_null() || pw_len < 0 {
        return NOT_AVAILABLE;
    }
    with_keychain(sec, path, len, |kc| (sec.unlock)(kc, pw_len as u32, pw as *const c_void, 1))
}
