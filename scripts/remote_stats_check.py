#!/usr/bin/env python3
"""Check the remote `stats` op (docs/remote.md) in the built app's
libturbokod.dylib, driven from Python as the Swift host drives it: the
shim's sampler is a Rust thread and runs `ps`, which a test suite (a Mojo
binary) doesn't prove works under a non-Mojo host. A scratch HOME under
tmp/remote_stats_check, with a `limits.json` such as the relay writes.

    make app && scripts/remote_stats_check.py
"""
import ctypes, json, os, resource, shutil, socket, sys, threading, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORK = os.path.join(ROOT, "tmp", "remote_stats_check")
DEADLINE = time.time() + 30


def watchdog():
    while True:
        rss_mb = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / (1 << 20)
        if rss_mb > 200 or time.time() > DEADLINE:
            print(f"WATCHDOG: rss={rss_mb:.0f}MB, stopping", flush=True)
            os._exit(9)
        time.sleep(0.5)


def main():
    threading.Thread(target=watchdog, daemon=True).start()
    shutil.rmtree(WORK, ignore_errors=True)
    home = os.path.join(WORK, "home")
    claude = os.path.join(home, ".config/turbokod/claude")
    os.makedirs(claude)
    os.environ["HOME"] = home
    limits = {"at": int(time.time()) - 60, "limits": [
        {"kind": "five_hour", "utilization": 0.25, "resets_at": int(time.time()) + 3600, "status": "allowed"}]}
    with open(os.path.join(claude, "limits.json"), "w") as f:
        json.dump(limits, f)

    lib = ctypes.CDLL(os.path.join(ROOT, ".build/TurboKod.app/Contents/Frameworks/libturbokod.dylib"))
    wake_type = ctypes.CFUNCTYPE(None)
    lib.tk_remote_listen.argtypes, lib.tk_remote_listen.restype = [wake_type], ctypes.c_int32
    lib.tk_remote_poll.argtypes, lib.tk_remote_poll.restype = [ctypes.c_int64, ctypes.c_int64], ctypes.c_int64
    woken = threading.Event()
    on_wake = wake_type(woken.set)
    assert lib.tk_remote_listen(on_wake) == 0, "can't listen"
    done = threading.Event()

    no_desktops = (ctypes.c_int64 * 1)()

    def host():
        # The host's main thread: answers whenever the shim wakes it.
        while not done.is_set():
            if woken.wait(0.05):
                woken.clear()
                lib.tk_remote_poll(ctypes.addressof(no_desktops), 0)

    threading.Thread(target=host, daemon=True).start()
    client = socket.socket(socket.AF_UNIX)
    client.connect(os.path.join(home, ".config/turbokod/remote/remote.sock"))
    lines = client.makefile("r")

    def ask(id):
        started = time.time()
        client.sendall((json.dumps({"id": id, "op": "stats"}) + "\n").encode())
        answer = json.loads(lines.readline())
        assert answer["ok"], answer
        return answer["result"], time.time() - started

    first, took = ask(1)
    assert took < 0.5, f"the first answer waited {took:.2f}s"
    assert first["claude"] == limits, first
    stats = first
    for id in range(2, 40):
        if stats.get("cpu") is not None:
            break
        time.sleep(0.25)
        stats, took = ask(id)
        assert took < 0.5, f"an answer waited {took:.2f}s"
    assert stats["ready"] and stats["cpu"] is not None, stats
    assert 0 <= stats["cpu"] <= 100 and stats["cores"] > 0, stats
    root = [disk for disk in stats["disks"] if disk["path"] == "/"]
    assert root and 0 <= root[0]["free"] <= root[0]["total"] and root[0]["name"] not in ("", "/"), stats["disks"]
    assert stats["top"] and all(p["name"] and "/" not in p["name"] for p in stats["top"]), stats["top"]
    done.set()
    print(f"remote stats: ok (cpu {stats['cpu']}%, {root[0]['name']} {root[0]['free'] / 1e9:.0f} GB free, "
          f"top {stats['top'][0]['name']} {stats['top'][0]['cpu']}%)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
