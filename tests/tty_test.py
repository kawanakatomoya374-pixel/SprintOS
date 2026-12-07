#!/usr/bin/env python3
"""Interactive Linux programs in the Shell window: less, nano and vi draw whole screens (cursor addressing, scrolling regions, the alternate screen, colours) and read single keys.
The desktop boots on a virtio GPU with a SprintFS disk holding the host's dash, less, nano and vim with their libraries and the terminfo entry; the Shell is opened from the
Start menu and the programs are driven through QEMU's monitor. What the emulator shows is read from the log (guid writes each terminal's screen there when the setting debug is on)."""
import os, re, socket, subprocess, sys, tempfile, time
IMG = sys.argv[1]
SP = os.environ.get("SPRINT", "build/sprint")
OUT = os.path.join(os.path.dirname(IMG), "shots")
os.makedirs(OUT, exist_ok=True)
tmp = tempfile.mkdtemp()
fsimg = os.path.join(tmp, "fs.img")
fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
def tool(*a):
    return subprocess.run([SP, "run", "--allow-read=" + tmp, "--allow-write=" + tmp, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
tool("mkfs", "64")
# a Linux program on the disk for the Shell window: the host's dash with the libraries it needs, at the same paths
made = set()
def put_real(binpath):
    real = os.path.realpath(binpath)
    deps = [real]
    for line in subprocess.run(["ldd", real], capture_output=True, text=True).stdout.splitlines():
        parts = line.split()
        if "=>" in line and len(parts) >= 3 and parts[2].startswith("/"): deps.append(parts[2])
        elif parts and parts[0].startswith("/"): deps.append(parts[0])
    for d in deps:
        guest = "/usr/bin/" + os.path.basename(binpath) if d == real else d
        if guest in made: continue
        made.add(guest)
        parent = ""
        for comp in os.path.dirname(guest).strip("/").split("/"):
            parent += "/" + comp
            if parent not in made: made.add(parent); tool("mkdir", parent)
        import shutil
        shutil.copy(os.path.realpath(d), os.path.join(tmp, "dep")); tool("put", os.path.join(tmp, "dep"), guest)
import shutil
for b in ("dash", "stty", "less", "nano", "vi"):
    if shutil.which(b): put_real(shutil.which(b))
tool("mkdir", "/etc")
open(os.path.join(tmp, "t"), "w").write("".join("line %d: the quick brown fox jumps over the lazy dog\n" % i for i in range(1, 101)))
tool("put", os.path.join(tmp, "t"), "/t")
for ti in ("xterm-256color", "xterm"):
    for base in ("/usr/share/terminfo/x", "/lib/terminfo/x", "/etc/terminfo/x"):
        f = os.path.join(base, ti)
        if os.path.exists(f):
            for comp in base.strip("/").split("/"):
                pass
            parent = ""
            for comp in base.strip("/").split("/"):
                parent += "/" + comp
                if parent not in made: made.add(parent); tool("mkdir", parent)
            shutil.copy(os.path.realpath(f), os.path.join(tmp, "ti")); tool("put", os.path.join(tmp, "ti"), base + "/" + ti)
open(os.path.join(tmp, "dbg.json"), "w").write('{"debug":true}\n')
tool("put", os.path.join(tmp, "dbg.json"), "/etc/sprintos.json")

def boot(tag, actions):
    """boot once; actions(c, log, shot) drives the monitor; returns (serial log text)"""
    ser, mon = os.path.join(OUT, "gui%s.log" % tag), os.path.join(OUT, "gui%smon.sock" % tag)
    for f in (ser, mon):
        if os.path.exists(f): os.remove(f)
    q = subprocess.Popen(["qemu-system-x86_64", "-m", "512", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-drive", "format=raw,file=" + fsimg + ",if=ide,index=1",
                          "-vga", "none", "-device", "virtio-vga", "-display", "none", "-no-reboot", "-serial", "file:" + ser, "-monitor", "unix:" + mon + ",server,nowait"],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(100):
            if os.path.exists(mon): break
            time.sleep(0.1)
        s = socket.socket(socket.AF_UNIX); s.connect(mon); time.sleep(0.5)
        log = lambda: open(ser, errors="replace").read()
        def c(x, t=0.3):
            s.send((x + "\n").encode()); time.sleep(t)
        def shot(name):
            p = os.path.join(OUT, "gui%s_%s.ppm" % (tag, name))
            if os.path.exists(p): os.remove(p)
            c("screendump " + p, 1.5)
            d = open(p, "rb").read(); parts = d.split(b"\n", 3)
            w, h = map(int, parts[1].split()); px = parts[3]
            return lambda x, y: tuple(px[3 * (y * w + x): 3 * (y * w + x) + 3]), w, h
        for _ in range(500):
            if "[guid] ready" in log(): break
            time.sleep(0.2)
        time.sleep(1)
        actions(c, log, shot)
        return log()
    finally:
        q.kill(); q.wait()

def move(c, dx, dy):
    while dx != 0 or dy != 0:
        sx = max(-100, min(100, dx)); sy = max(-100, min(100, dy))
        c("mouse_move %d %d" % (sx, sy), 0.06); dx -= sx; dy -= sy
def click(c, b=1):
    c("mouse_button %d" % b, 0.1); c("mouse_button 0", 0.3)
DARK_FIELD, LIGHT_FIELD = (24, 26, 32), (248, 249, 252)


def run(c, log, shot):
    def wait_log(text, seconds):
        for _ in range(int(seconds * 5)):
            if text in log(): return True
            time.sleep(0.2)
        return False
    def screen():
        ms = re.findall(r"terminal 0 (\d+)x(\d+): ([^\n]*)", log())
        return ms[-1][2] if ms else ""
    def wait_screen(pred, seconds):
        for _ in range(int(seconds * 5)):
            if pred(screen()): return True
            time.sleep(0.2)
        return False
    def typ(text):
        names = {" ": "spc", "-": "minus", ".": "dot", "/": "slash", ":": "shift-semicolon"}
        for ch in text:
            k = names.get(ch, ("shift-" + ch.lower()) if ch.isupper() else ch)
            c("sendkey " + k, 0.2)
    # the Shell, from the Start menu
    move(c, -1500, 900); move(c, 20, -10); click(c, 1)
    c("sendkey down", 0.15); c("sendkey right", 0.3)
    for _ in range(7): c("sendkey down", 0.15)
    c("sendkey ret", 1.0)
    check(wait_screen(lambda s: "sprint$" in s, 120), "the Shell is up: dash's prompt (%s)" % (screen()[:50],))
    # less: a page of the file, space for the next page, q to leave (the alternate screen is given back)
    typ("less t"); c("sendkey ret", 0.5)
    check(wait_screen(lambda s: "|line 1: " in s or s.startswith("line 1: "), 90) and wait_screen(lambda s: "|line 29: " in s, 5), "less shows the first screen of the file (lines 1 to 29)")
    c("sendkey spc", 0.5)
    check(wait_screen(lambda s: "|line 30: " in s or s.startswith("line 30: "), 60), "space in less shows the next page")
    c("sendkey q", 0.5)
    check(wait_screen(lambda s: "sprint$ less t" in s and "line 30:" not in s, 60), "q leaves less: the shell screen comes back (the alternate screen is restored)")
    # nano: the whole screen with its help line, typing, Ctrl+X and answering "no" to the question
    typ("nano t"); c("sendkey ret", 0.5)
    check(wait_screen(lambda s: "GNU nano" in s and "^X Exit" in s, 120), "nano draws its title bar and help line (%s)" % (screen()[:60],))
    typ("hello")
    check(wait_screen(lambda s: "helloline 1:" in s, 30), "text typed in nano is inserted at the cursor")
    c("sendkey ctrl-x", 0.5)
    check(wait_screen(lambda s: "Save modified buffer" in s, 30), "Ctrl+X in nano asks whether to save")
    c("sendkey n", 0.5)
    check(wait_screen(lambda s: "sprint$ nano t" in s and "GNU nano" not in s, 60), "answering n leaves nano")
    # vi: the file, and :q
    typ("vi -u NONE t"); c("sendkey ret", 0.5)
    check(wait_screen(lambda s: "line 1: " in s and "100 lines" in s, 120), "vi shows the file with its status line (%s)" % (screen()[-60:],))
    typ(":q"); c("sendkey ret", 0.5)
    check(wait_screen(lambda s: "sprint$ vi -u NONE t" in s and "100 lines" not in s, 60), ":q leaves vi")
    check("status 101" not in log() and "error[" not in log(), "guid did not fail while the programs ran")

L = boot("1", run)
sys.exit(1 if fails else 0)
