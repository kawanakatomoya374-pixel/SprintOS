#!/usr/bin/env python3
"""mc-classic-c in a desktop window, drawn by the GPU (virgl) through Mesa, with the keyboard and mouse of the desktop: the desktop (autostart "Minecraft") starts the game in the Linux layer, the game
shares a window with guid (/dev/shm/glwin0), QEMU's monitor types a key and moves/clicks the mouse and the program's own log shows what it received. Needs the disk of os-egl-test (Mesa) and a clone of
github.com/degradka/mc-classic-c ($MC_SRC, version folder c0.30). usage: mc_gui_test.py sprintos.img"""
import os, re, socket, struct, subprocess, sys, tempfile, time, wave
IMG = sys.argv[1]
SP = os.environ.get("SPRINT", "build/sprint")
OUT = os.path.join(os.path.dirname(IMG), "shots"); os.makedirs(OUT, exist_ok=True)
tmp = tempfile.mkdtemp(); fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
MC = os.environ.get("MC_SRC", "/tmp/mcsrc/c0.30")
here = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tests", "linux", "mcgl")
check(subprocess.run([os.path.join(here, "build.sh"), os.path.join(MC, "src"), os.path.join(tmp, "mc")], capture_output=True).returncode == 0, "mc-classic-c builds against the EGL shim")
fsimg = os.path.join(OUT, "egl_disk.img")
check(os.path.exists(fsimg), "the Mesa disk exists (run make os-egl-test, then os-mc-gpu-test, first)")
def tool(*a): return subprocess.run([SP, "run", "--max-heap", "8589934592", "--allow-read=" + tmp, "--allow-write=" + tmp, "--allow-read=" + OUT, "--allow-write=" + OUT, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
tool("rm", "/mc"); tool("put", os.path.join(tmp, "mc"), "/mc")
tool("mkdir", "/etc"); tool("rm", "/etc/sprintos.json")
DBG = os.environ.get("MC_DEBUG", "true")        # "beat": linuxd's heartbeat with the system call profile (MC_WAIT seconds more, for the third beat)
open(os.path.join(tmp, "s.json"), "w").write('{"debug":%s,"autostart":"Minecraft"}\n' % (DBG if DBG == "true" else '"' + DBG + '"')); tool("put", os.path.join(tmp, "s.json"), "/etc/sprintos.json")
subprocess.run(["pkill", "-f", "Xvfb :77"]); time.sleep(0.5)
xv = subprocess.Popen(["Xvfb", ":77", "-screen", "0", "1400x900x24"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); time.sleep(1)
ser = os.path.join(OUT, "mcgui.log"); mon = os.path.join(OUT, "mcgui.sock"); wav = os.path.join(OUT, "mcgui.wav")
for f in (ser, mon, wav):
    if os.path.exists(f): os.remove(f)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "2048", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-drive", "format=raw,file=" + fsimg + ",if=none,id=d1,cache=unsafe", "-device", "virtio-blk-pci,drive=d1",
                      "-vga", "none", "-device", "virtio-vga-gl", "-display", "gtk,gl=on", "-no-reboot", "-serial", "file:" + ser, "-monitor", "unix:" + mon + ",server,nowait", "-audiodev", "wav,id=snd0,path=" + wav, "-device", "AC97,audiodev=snd0"], env=dict(os.environ, DISPLAY=":77"), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def log(): return open(ser, errors="replace").read() if os.path.exists(ser) else ""
def wait(text, secs):
    t0 = time.time()
    while text not in log() and time.time() - t0 < secs: time.sleep(1)
    return text in log()
try:
    time.sleep(3); s = socket.socket(socket.AF_UNIX); s.connect(mon)
    def c(x, t=0.2): s.send((x + "\n").encode()); time.sleep(t)
    check(wait("ready after", 180), "the desktop is up")
    check(wait("game window /dev/shm/glwin0", 400), "the game started in the Linux layer and shares a window with guid")
    check(wait("game window: frame", 120), "the window receives the game's pictures")
    c("mouse_move 5 5", 0.5)
    c("mouse_button 1", 0.3); c("mouse_button 0", 0.5)
    c("sendkey w 600", 1.5)
    c("mouse_move 60 0", 0.3); c("mouse_move -30 10", 1.0)
    time.sleep(2 + int(os.environ.get("MC_WAIT", "0")))
    t1 = time.time()
    while time.time() - t1 < 120 and not (re.search(r"holes [1-9]\d* of", log()) and "[gpud] probe" in log()): time.sleep(2)       # (the desktop checks its picture every five seconds)
    L = log()
    import re
    m = re.findall(r"game window: frame (\d+), (\d+) colours in the samples, (mouse \w+)", L)
    g = re.findall(r"game window: frame (\d+), drawn by the GPU from resource (\d+), (mouse \w+)", L)
    if g:
        check(True, "the game draws into a buffer object of the GPU (resource %s): the desktop never copies its pixels" % g[-1][1])
        v = re.findall(r"holes (\d+) of (\d+) show a program's picture", L)
        check(bool(v) and any(int(a) > 20 and a == b for a, b in v), "the GPU shows the program's picture in every sampled hole of the desktop (%s)" % (v[-2:],))
        pr = re.findall(r"probe \d+,\d+,\d+,\d+ -> (\d+),(\d+)", L)
        top, bottom = (int(pr[-1][0]), int(pr[-1][1])) if pr else (0, 0)
        check(bool(pr) and (top & 255) > 200 and (bottom & 255) < 120, "the picture is upright: sky (blue) at the top (%06x), dark at the bottom (%06x)" % (top, bottom))
        check(g[-1][2] == "mouse captured", "the game captured the mouse")
    else:
        check(bool(m) and max(int(x[1]) for x in m) > 30, "the pictures are a scene (%s)" % (m[-1:],))
        check(bool(m) and m[-1][2] == "mouse captured", "the game captured the mouse")
    check("glshim: event 1 17 1" in L and "glshim: event 1 17 0" in L, "a key goes down and up in the game (scan code 17 = W)")
    check("glshim: event 3 0 1" in L and "glshim: event 3 0 0" in L, "the left button goes down and up in the game")
    check("glshim: event 2 60 0" in L or "glshim: event 2 " in L, "relative mouse movement reaches the game")
    time.sleep(1)
finally:
    q.terminate()
    try: q.wait(10)
    except Exception: q.kill()
    xv.kill()
ok = os.path.exists(wav) and os.path.getsize(wav) > 44
check(ok, "the sound card wrote a wav file")
if ok:
    w = wave.open(wav); n = w.getnframes(); ch = w.getnchannels(); rate = w.getframerate()
    d = struct.unpack("<%dh" % (n * ch), w.readframes(n))[0::ch]
    start = next((i for i, v in enumerate(d) if abs(v) > 500), None)
    check(start is not None, "the game's sound path carries sound (a test tone from its audio backend: /dev/sprintaudio, linuxd, audiod, the AC'97 card)")
    if start is not None:
        seg = d[start + rate // 10: start + rate // 10 + rate // 4]
        cross = sum(1 for i in range(1, len(seg)) if (seg[i - 1] < 0) != (seg[i] < 0))
        f = cross / 2 / (len(seg) / rate)
        gaps = 0; run = 0                                           # silence inside the tone: blocks that were padded would leave holes
        for v in d[start:start + rate // 3]:
            if abs(v) < 30: run += 1
            else:
                if run > 100: gaps += 1
                run = 0
        check(gaps == 0, "the tone has no holes (%d gaps)" % gaps)
        print("   pitch %.0f Hz" % f)
        check(abs(f - 440) < 25, "the tone is 440 Hz: the 44.1 to 48 kHz conversion and the card's clock agree")
print("\n".join(l for l in log().splitlines() if "glshim: per" in l or "game window" in l or "prof:" in l or "xing:" in l or "gc:" in l or "verify3d" in l or "probe" in l)[-3500:])
sys.exit(1 if fails else 0)
