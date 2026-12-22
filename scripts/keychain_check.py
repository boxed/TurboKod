"""Checks the shim's keychain lock calls (`tk_keychain_locked`,
`tk_keychain_unlock`; docs/remote.md) on a scratch keychain under
tmp/keychain_check, through the built libturbokod.dylib: locked after a
lock, a wrong password refused with errSecAuthFailed and leaving it
locked, the right one unlocking it. The user's own keychains are never
opened, and the keychain search list is checked to be what it was (and
put back if creating the scratch keychain added to it).

    python3 scripts/keychain_check.py
"""
import ctypes, os, shutil, subprocess, sys

root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
work = os.path.join(root, "tmp", "keychain_check")
shutil.rmtree(work, ignore_errors=True)
os.makedirs(work)
path = os.path.join(work, "scratch.keychain-db").encode()
password = b"scratch-pw"

def search_list():
    out = subprocess.run(["security", "list-keychains", "-d", "user"], capture_output=True, text=True, check=True).stdout
    return [l.strip().strip('"') for l in out.splitlines() if l.strip()]

sec = ctypes.CDLL("/System/Library/Frameworks/Security.framework/Security")
sec.SecKeychainCreate.argtypes = [ctypes.c_char_p, ctypes.c_uint32, ctypes.c_char_p, ctypes.c_bool,
                                  ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
sec.SecKeychainLock.argtypes = [ctypes.c_void_p]
sec.SecKeychainDelete.argtypes = [ctypes.c_void_p]
lib = ctypes.CDLL(os.path.join(root, ".build/TurboKod.app/Contents/Frameworks/libturbokod.dylib"))
lib.tk_keychain_locked.argtypes = [ctypes.c_char_p, ctypes.c_ssize_t]
lib.tk_keychain_unlock.argtypes = [ctypes.c_char_p, ctypes.c_ssize_t, ctypes.c_char_p, ctypes.c_ssize_t]

before = search_list()
kc = ctypes.c_void_p()
assert sec.SecKeychainCreate(path, len(password), password, False, None, ctypes.byref(kc)) == 0
failures = []
try:
    if search_list() != before:
        subprocess.run(["security", "list-keychains", "-d", "user", "-s", *before], check=True)
        print("note: creating it added it to the search list; put back")
    assert sec.SecKeychainLock(kc) == 0
    def check(what, got, want):
        print(("ok  " if got == want else "FAIL"), what, got)
        if got != want:
            failures.append(what)
    check("locked after a lock", lib.tk_keychain_locked(path, len(path)), 1)
    check("wrong password refused", lib.tk_keychain_unlock(path, len(path), b"nope", 4), -25293)
    check("still locked", lib.tk_keychain_locked(path, len(path)), 1)
    check("right password unlocks", lib.tk_keychain_unlock(path, len(path), password, len(password)), 0)
    check("unlocked", lib.tk_keychain_locked(path, len(path)), 0)
    login = lib.tk_keychain_locked(None, 0)
    check("the login keychain's state is known", login in (0, 1), True)
    check("the keybag's state is known", lib.tk_keybag_locked() in (0, 1), True)
    print("     login keychain locked:", login, " keybag locked:", lib.tk_keybag_locked())
finally:
    sec.SecKeychainDelete(kc)
    if search_list() != before:
        subprocess.run(["security", "list-keychains", "-d", "user", "-s", *before], check=True)
    check_after = search_list() == before
    print(("ok  " if check_after else "FAIL"), "search list as it was")
    shutil.rmtree(work, ignore_errors=True)
sys.exit(1 if failures or not check_after else 0)
