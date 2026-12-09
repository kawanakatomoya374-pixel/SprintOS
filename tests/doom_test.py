#!/usr/bin/env python3
"""Doom on Sprint OS: boot the image (init=doomboot) with a SprintFS disk that holds /doom.wad, wait for the client to draw, press keys through the
QEMU monitor, and check the serial log and screendumps.  usage: doom_test.py IMAGE WAD [OUTDIR]"""
import os, re, socket, subprocess, sys, tempfile, time
IMG, WAD = sys.argv[1], sys.argv[2]
OUT = sys.argv[3] if len(sys.argv) > 3 else tempfile.mkdtemp()
SP = os.environ.get("SPRINT", "build/sprint")
os.makedirs(OUT, exist_ok=True)
fsimg, ser, mon = os.path.join(OUT, "fs.img"), os.path.join(OUT, "serial.log"), os.path.join(OUT, "mon.sock")
size = (os.path.getsize(WAD) // (1 << 20)) + 8
def tool(*a):
    r = subprocess.run([SP, "run", "--allow-read=/", "--allow-write=" + OUT, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
    return r
if os.path.exists(fsimg): os.remove(fsimg)
tool("mkfs", str(size)); tool("put", WAD, "/doom.wad")
for f in (ser, mon):
    if os.path.exists(f): os.remove(f)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "256", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0",
                      "-drive", "format=raw,file=" + fsimg + ",if=ide,index=1", "-display", "none", "-vga", "std", "-no-reboot",
                      "-serial", "file:" + ser, "-monitor", "unix:" + mon + ",server,nowait"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what, flush=True)
    if not c: fails.append(what)
def log(): return open(ser, errors="replace").read() if os.path.exists(ser) else ""
def wait_for(s, t):
    t0 = time.time()
    while time.time() - t0 < t:
        if s in log(): return True
        time.sleep(0.5)
    return False
s = None
try:
    for _ in range(40):
        if os.path.exists(mon):
            try:
                s = socket.socket(socket.AF_UNIX); s.connect(mon); break
            except OSError: s = None
        time.sleep(0.25)
    s.settimeout(5); time.sleep(0.5)
    try: s.recv(4096)
    except Exception: pass
    def cmd(c):
        s.sendall((c + "\n").encode()); time.sleep(0.15)
        try: return s.recv(65536)
        except Exception: return b""
    def shot(name):
        p = os.path.join(OUT, name + ".ppm"); cmd("screendump " + p); time.sleep(0.6); return p
    check(wait_for("[doom] WAD:", 90), "the boot program started the Doom client")
    check(wait_for("[doom] WAD:", 120), "the client opened the WAD through the file server")
    check(wait_for("[doom] level ready", 240), "E1M1 loaded from the WAD (textures, flats, sprites)")
    check(wait_for("[doom] fps", 120), "the client draws frames")
    shot("a0")
    for k, n in (("up", 40), ("right", 12), ("up", 40), ("spc", 2)):
        cmd("sendkey " + k)
        for _ in range(n - 1): cmd("sendkey " + k)
    shot("a1")
    time.sleep(3)
    shot("a2")
    fps = re.findall(r"\[doom\] fps (\d+)", log())
    print("fps samples:", fps)
    pos = re.findall(r"pos (-?\d+),(-?\d+) ang (\d+)", log())
    check(len(set(pos)) > 3 and pos[-1][:2] != pos[0][:2], "keys sent through the monitor move and turn the player")
    check(bool(fps) and max(map(int, fps)) >= 5, "at least 5 frames a second under QEMU (no KVM)")
finally:
    if s: 
        try: s.sendall(b"quit\n")
        except Exception: pass
    q.kill()
print(log()[-1500:])
sys.exit(1 if fails else 0)
