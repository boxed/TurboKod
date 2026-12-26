"""A scratch Mac for the iOS end-to-end test: a user-level sshd on
127.0.0.1:2222 (scratch host key, scratch authorized key, ForceCommand
putting sessions in a scratch HOME), the real `tk` script in that HOME, a
headless TurboKod (libturbokod.dylib via ctypes) answering its remote socket,
and a tmux session tagged as the project's. Everything under tmp/ios_e2e.

Writes tmp/ios_e2e/env.sh (TK_E2E_* for the test) and serves until
tmp/ios_e2e/stop appears or the deadline passes. RSS + time capped. Run by
scripts/ios_e2e.sh (`make ios-e2e`)."""
import base64, ctypes, json, os, pwd, re, resource, shutil, signal, subprocess, sys, threading, time

# The test checks this text and renders it: a long line, to wrap.
HELLO = ('def hi(name):\n'
         '    return greeting_for(name, "hi", punctuation="!", language="sv")  # ä ✓\n')
root_repo = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../.."))
# Scratch state goes under the checkout's tmp/, like every scratch dir here.
here = os.path.join(root_repo, "tmp", "ios_e2e")
os.makedirs(here, exist_ok=True)
work = os.path.join(here, "work")
shutil.rmtree(work, ignore_errors=True)
home = os.path.join(work, "home")
os.makedirs(home)
tmux_tmp = os.path.join(work, "tmux")
os.makedirs(tmux_tmp)
os.environ["HOME"] = home
os.environ["TMUX_TMPDIR"] = tmux_tmp
# A chat's Claude is a script (tests/fixtures/fake_claude.py), never the real one.
os.environ["TK_CLAUDE"] = os.path.join(root_repo, "tests/fixtures/fake_claude.py")
stop_file = os.path.join(here, "stop")
if os.path.exists(stop_file):
    os.remove(stop_file)

DEADLINE = time.time() + float(os.environ.get("E2E_SECONDS", "600"))
children = []
def cleanup():
    relay = os.path.join(root_repo, ".build/TurboKod.app/Contents/MacOS/tk-claude")
    chats = os.path.join(home, ".config/turbokod/claude")
    for name in os.listdir(chats) if os.path.isdir(chats) else []:
        subprocess.run([relay, "stop", os.path.join(chats, name)], capture_output=True)
    for p in children:
        p.terminate()
    if shutil.which("tmux"):
        subprocess.run(["tmux", "-S", tsock, "kill-server"], capture_output=True)
def watchdog():
    while True:
        rss_mb = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / (1 << 20)
        if rss_mb > 200 or time.time() > DEADLINE:
            print(f"WATCHDOG: rss={rss_mb:.0f}MB, stopping", flush=True)
            cleanup()
            os._exit(9)
        time.sleep(0.5)
threading.Thread(target=watchdog, daemon=True).start()

# The project.
repo = os.path.join(work, "proj")
os.makedirs(repo)
def git(*a): subprocess.run(["git", "-C", repo, *a], check=True, capture_output=True)
git("init", "-q", "-b", "main")
git("config", "user.email", "t@example.com"); git("config", "user.name", "T")
open(os.path.join(repo, "hello.py"), "w").write(HELLO)
# Two more files, open on the scratch Mac (hello.py stays closed).
open(os.path.join(repo, "util.py"), "w").write("def double(x):\n    return 2 * x\n")
open(os.path.join(repo, "notes.md"), "w").write("# Notes\n\nNothing yet.\n")
os.makedirs(os.path.join(repo, "src", "greeter"))
open(os.path.join(repo, "src", "greeter", "greetings.py"), "w").write(
    "def greeting_for(name, word, punctuation):\n    return f\"{word} {name}{punctuation}\"\n")
git("add", "."); git("commit", "-qm", "init")
repo = os.path.realpath(repo)
# Another checkout, not open: the phone finds it with `browse` and opens it.
other = os.path.join(home, "Code", "other")
os.makedirs(other)
subprocess.run(["git", "-C", other, "init", "-q", "-b", "main"], check=True, capture_output=True)
other = os.path.realpath(other)

# A task's first terminal runs `true`, not a real Claude.
os.makedirs(os.path.join(home, ".config/turbokod"))
json.dump({"task_command": "true"}, open(os.path.join(home, ".config/turbokod/config.json"), "w"))

# The real `tk` script, as the app generates it.
swift = open(os.path.join(root_repo, "app/swift/TurboKod.swift")).read()
m = re.search(r'private static func tkScript\(bundlePath: String\) -> String \{.*?return """\n(.*?)\n\s*"""', swift, re.S)
body = m.group(1)
indent = min(len(l) - len(l.lstrip()) for l in body.splitlines() if l.strip())
script = "\n".join(l[indent:] for l in body.splitlines()).replace("\\(q)", os.path.join(root_repo, ".build/TurboKod.app")) + "\n"
script = script.replace("\\\\", "\\")
os.makedirs(os.path.join(home, ".local/bin"))
tk = os.path.join(home, ".local/bin/tk")
open(tk, "w").write(script)
os.chmod(tk, 0o755)

# sshd.
keys = os.path.join(work, "keys")
os.makedirs(keys)
subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", f"{keys}/host"], check=True)


def make_client_key(path):
    """A P-256 key CryptoKit can read. ssh-keygen drops leading zero bytes
    from the private number, so one key in 256 is shorter than the 32 bytes
    CryptoKit insists on: make another."""
    while True:
        subprocess.run(["ssh-keygen", "-q", "-t", "ecdsa", "-b", "256", "-m", "PKCS8", "-N", "", "-f", path], check=True)
        lines = open(path).read().splitlines()
        der = base64.b64decode("".join(line for line in lines if not line.startswith("-----")))
        # ECPrivateKey: version 1, then the number as an octet string.
        if b"\x02\x01\x01\x04\x20" in der:
            return
        os.remove(path)
        os.remove(path + ".pub")


make_client_key(f"{keys}/client")
shutil.copy(f"{keys}/client.pub", f"{keys}/authorized_keys")
# The command goes to the user's login shell, as sshd itself does: the
# phone's commands must work under fish or zsh, not only sh.
login_shell = pwd.getpwuid(os.getuid()).pw_shell
wrapper = os.path.join(work, "session.sh")
open(wrapper, "w").write(f"""#!/bin/sh
export HOME='{home}' TMUX_TMPDIR='{tmux_tmp}'
cd "$HOME"
exec {login_shell} -c "$SSH_ORIGINAL_COMMAND"
""")
os.chmod(wrapper, 0o755)
conf = os.path.join(work, "sshd_config")
open(conf, "w").write(f"""Port 2222
ListenAddress 127.0.0.1
HostKey {keys}/host
AuthorizedKeysFile {keys}/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
PidFile {work}/sshd.pid
ForceCommand {wrapper}
LogLevel VERBOSE
# The reconnect test logs in with a wrong key on purpose; OpenSSH 9.8+
# would then refuse 127.0.0.1 for a while.
PerSourcePenalties no
""")
sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", conf],
                        stderr=open(os.path.join(work, "sshd.log"), "w"))
children.append(sshd)

# tmux: a project's terminal session, as a terminal pane makes it.
tsock = os.path.join(tmux_tmp, f"tmux-{os.getuid()}", "default")
os.makedirs(os.path.dirname(tsock), mode=0o700)
subprocess.run(["tmux", "-S", tsock, "new-session", "-d", "-s", "proj-shell", "-x", "80", "-y", "24",
                "-e", "PS1=$ ", "/bin/sh"], check=True)
for opt, val in [("@tk_project", repo), ("@tk_cmd", ""), ("status", "off"), ("window-size", "latest")]:
    subprocess.run(["tmux", "-S", tsock, "set-option", "-t", "proj-shell", opt, val], check=True)

# The headless TurboKod.
lib = ctypes.CDLL(os.path.join(root_repo, ".build/TurboKod.app/Contents/Frameworks/libturbokod.dylib"))
I = ctypes.c_int64
WAKE = ctypes.CFUNCTYPE(None)
for name, args, res in [
    ("tk_desktop_new", [], I), ("tk_desktop_open_project", [I, I, I], None),
    ("tk_desktop_open_file", [I, I, I, I, I], None),
    ("tk_desktop_tick", [I, I, I], None), ("tk_remote_listen", [WAKE], ctypes.c_int32),
    ("tk_remote_poll", [I, I], I), ("tk_remote_close", [], None),
    ("tk_remote_take_open", [ctypes.c_void_p, I], I),
    ("tk_desktop_focused_file", [I, I, I], I),
    ("tk_task_registry_new", [], I), ("tk_desktop_set_task_registry", [I, I], None),
    ("tk_task_registry_take", [I, I, I], I), ("tk_desktop_project", [I, I, I], I),
    ("tk_desktop_take_attention", [I], ctypes.c_int32),
]:
    f = getattr(lib, name); f.argtypes = args; f.restype = res
# The tasks' registry, as the app shares one among its windows.
registry = lib.tk_task_registry_new()
def new_desktop(path_buf, n):
    d = lib.tk_desktop_new()
    lib.tk_desktop_set_task_registry(d, registry)
    lib.tk_desktop_open_project(d, path_buf, n)
    return d
def project_of(d):
    pbuf = ctypes.create_string_buffer(4096)
    return pbuf.raw[:lib.tk_desktop_project(d, ctypes.addressof(pbuf), 4096)].decode()
h = lib.tk_desktop_new()
lib.tk_desktop_set_task_registry(h, registry)
b = repo.encode()
lib.tk_desktop_open_project(h, ctypes.cast(ctypes.c_char_p(b), ctypes.c_void_p).value, len(b))
for name in ("util.py", "notes.md"):
    f = os.path.join(repo, name).encode()
    lib.tk_desktop_open_file(h, ctypes.cast(ctypes.c_char_p(f), ctypes.c_void_p).value, len(f), 120, 40)
# What the native app's Handoff offers: the focused file, notes.md.
fbuf = ctypes.create_string_buffer(4096)
n = lib.tk_desktop_focused_file(h, ctypes.addressof(fbuf), 4096)
focused = json.loads(fbuf.raw[:n])
assert focused == {"path": os.path.join(repo, "notes.md"), "row": 0}, focused
desks = [h]
woken = threading.Event()
@WAKE
def on_wake():
    woken.set()
assert lib.tk_remote_listen(on_wake) == 0

pub_host = open(f"{keys}/host.pub").read().strip()
pem = open(f"{keys}/client").read()
with open(os.path.join(here, "env.sh"), "w") as f:
    q = lambda s: "'" + s.replace("'", "'\\''") + "'"
    f.write(f"export TEST_RUNNER_TK_E2E_KEY={q(pem)}\n")
    f.write(f"export TEST_RUNNER_TK_E2E_HOSTKEY={q(pub_host)}\n")
    f.write(f"export TEST_RUNNER_TK_E2E_PROJECT={q(repo)}\n")
    f.write(f"export TEST_RUNNER_TK_E2E_OTHER={q(other)}\n")
    f.write(f"export TEST_RUNNER_TK_E2E_USER={q(os.environ.get('USER', ''))}\n")
print("READY", flush=True)

served = 0
while not os.path.exists(stop_file):
    if woken.wait(0.05):
        woken.clear()
        handles = (I * len(desks))(*desks)
        served += lib.tk_remote_poll(ctypes.addressof(handles), len(desks))
        # What the app does with `open_project`: a window, here a Desktop.
        buf = ctypes.create_string_buffer(4096)
        while (n := lib.tk_remote_take_open(buf, 4096)) >= 0:
            desks.append(new_desktop(ctypes.addressof(buf), n))
    # What the app does with a task's `show` (a phone's `new_task` ends
    # in one): a window for the task, unless one has it.
    tbuf = ctypes.create_string_buffer(4096)
    while (n := lib.tk_task_registry_take(registry, ctypes.addressof(tbuf), 4096)) > 0:
        op, _, path = tbuf.raw[:n].decode().partition("\n")
        if op == "show" and not any(project_of(d) == path for d in desks):
            b = path.encode()
            desks.append(new_desktop(ctypes.cast(ctypes.c_char_p(b), ctypes.c_void_p).value, len(b)))
    for d in desks:
        lib.tk_desktop_tick(d, 120, 40)
        # The app drains pings every tick; nobody looks at this Mac, so
        # they stay unseen.
        lib.tk_desktop_take_attention(d)
print("served", served, "requests", flush=True)
lib.tk_remote_close()
cleanup()
os._exit(0)
