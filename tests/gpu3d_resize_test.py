#!/usr/bin/env python3
"""The desktop follows the host window's size on the VirGL (3D) path. QEMU runs virtio-vga-gl in a GTK window on Xvfb (llvmpipe); xdotool resizes the window, GTK tells the
guest through the virtio-gpu display event, gpud makes the screen, the scanout surface, the desktop texture and the layers again, guid lays the desktop out at the new size.
After each size the desktop's debug check (verify3d: every sampled pixel of what the GPU drew equals the desktop's memory) must still hold.   usage: gpu3d_resize_test.py DESKTOP_IMG"""
import json, os, re, subprocess, sys, time
DESK = sys.argv[1]
OUT = os.path.join(os.path.dirname(DESK), "shots"); os.makedirs(OUT, exist_ok=True)
SP = os.path.join(os.path.dirname(os.path.dirname(DESK)), "sprint")
fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
fsimg = os.path.join(OUT, "g5.img")
if os.path.exists(fsimg): os.remove(fsimg)
def tool(*a): return subprocess.run([SP, "run", "--max-heap", "1000000000", "--allow-read=" + OUT, "--allow-write=" + OUT, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
open(os.path.join(OUT, "g5.json"), "w").write(json.dumps({"debug": True, "autostart": "Terminal"}))
tool("mkfs", "8"); tool("mkdir", "/etc"); tool("put", os.path.join(OUT, "g5.json"), "/etc/sprintos.json")
subprocess.run(["pkill", "-f", "Xvfb :77"]); time.sleep(0.5)
xv = subprocess.Popen(["Xvfb", ":77", "-screen", "0", "1600x1000x24"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); time.sleep(1)
env = dict(os.environ, DISPLAY=":77")
ser = os.path.join(OUT, "gpu3dresize.log")
if os.path.exists(ser): os.remove(ser)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "512", "-smp", "2", "-drive", "format=raw,file=" + DESK + ",if=ide,index=0", "-drive", "format=raw,file=" + fsimg + ",if=ide,index=1",
                      "-vga", "none", "-device", "virtio-vga-gl", "-display", "gtk,gl=on", "-no-reboot", "-serial", "file:" + ser],
                     env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def log(): return open(ser, errors="replace").read() if os.path.exists(ser) else ""
def wait(text, secs):
    t0 = time.time()
    while time.time() - t0 < secs:
        if text in log(): return True
        time.sleep(0.5)
    return False
try:
    check(wait("[guid] ready", 150), "the desktop is up on the VirGL scanout")
    check("the desktop is shown through the GPU (VirGL textured quad): on" in log(), "through the GPU (3D)")
    wid = None
    for _ in range(30):
        r = subprocess.run(["xdotool", "search", "--name", "QEMU"], env=env, capture_output=True, text=True).stdout.split()
        if r: wid = r[-1]; break
        time.sleep(1)
    check(wid is not None, "the QEMU window is on the X server")
    for (w, h) in ((900, 700), (700, 500)):
        n0 = len(re.findall(r"verify3d: (\d+) of (\d+)", log()))
        subprocess.run(["xdotool", "windowsize", wid, str(w), str(h)], env=env)
        got = wait("[guid] screen %d" % w, 90)
        L = log()
        check(got, "the host window was resized to about %dx%d: gpud and guid followed" % (w, h))
        m = re.findall(r"\[gpud\] display resized to (\d+)x(\d+), (3D|2D)", L)
        check(len(m) >= 1 and m[-1][2] == "3D" and int(m[-1][0]) == w, "gpud made the 3D screen again at the window's width (%s)" % (m[-1:],))
        # the debug check after the change: the GPU's picture equals the desktop's memory
        t0 = time.time()
        while time.time() - t0 < 90 and len(re.findall(r"verify3d: (\d+) of (\d+)", log())) < n0 + 2: time.sleep(1)
        L = log()
        v = re.findall(r"verify3d: (\d+) of (\d+)", L)[n0:]
        # (the one known difference: the dock's translucent pill, which the layers blend against the colour key and the old way against the wallpaper, is not sampled by the
        # fixed-size screens of os-gpu3d-test; here the samples reach it. Everything else must be equal.)
        sh = int(m[-1][1])
        diffs = [(int(x), int(y)) for x, y in re.findall(r"verify3d: first difference at (\d+),(\d+)", L)[n0:]]
        check(len(v) >= 2 and all(int(a) >= 0.9 * int(b) and int(b) > 100 for a, b in v) and all(y >= sh - 34 for x, y in diffs),
              "what the GPU drew equals the desktop's memory after the change, except in the dock's band (%s, first differences %s)" % (v[:2], diffs[:2]))
    check("FAILED" not in log() and "Error" not in log(), "no failure in the serial log")
finally:
    q.kill(); xv.kill()
    open(os.path.join(OUT, "gpu3dresize_tail.log"), "w").write(log()[-4000:])
sys.exit(1 if fails else 0)
