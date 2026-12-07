#!/usr/bin/env python3
"""The video player's picture as a layer of its own on the GPU (QEMU virtio-vga-gl on Xvfb): mediad decodes an MPEG-4 clip into shared memory, gpud copies each frame into a texture and the desktop is composed with
the video under the window layer's hole. guid logs the frames it drew this way and gpud reads pixels of the screen back at the video's place: they must be colourful, not black, and not the colour key."""
import json, os, re, subprocess, sys, time
IMG = sys.argv[1]
OUT = os.path.join(os.path.dirname(IMG), "shots"); os.makedirs(OUT, exist_ok=True)
SP = os.path.join(os.path.dirname(os.path.dirname(IMG)), "sprint")
fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=8", "-f", "lavfi", "-i", "sine=frequency=440:duration=8", "-c:v", "mpeg4", "-q:v", "5", "-c:a", "aac", "-shortest", OUT + "/vclip.mp4"], check=True)
fsimg = OUT + "/vg.img"
if os.path.exists(fsimg): os.remove(fsimg)
def tool(*a): return subprocess.run([SP, "run", "--max-heap", "1000000000", "--allow-read=" + OUT, "--allow-write=" + OUT, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
tool("mkfs", "8"); tool("put", OUT + "/vclip.mp4", "/clip.mp4"); tool("mkdir", "/etc")
open(OUT + "/vg.json", "w").write(json.dumps({"debug": True, "autostart": "Video", "open": "/clip.mp4"})); tool("put", OUT + "/vg.json", "/etc/sprintos.json")
subprocess.run(["pkill", "-f", "Xvfb :77"]); time.sleep(0.5)
xv = subprocess.Popen(["Xvfb", ":77", "-screen", "0", "1400x900x24"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); time.sleep(1)
ser = OUT + "/vg.log"
if os.path.exists(ser): os.remove(ser)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "768", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-drive", "format=raw,file=" + fsimg + ",if=ide,index=1", "-vga", "none", "-device", "virtio-vga-gl", "-display", "gtk,gl=on", "-no-reboot", "-serial", "file:" + ser],
                     env=dict(os.environ, DISPLAY=":77"), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
t0 = time.time()
try:
    while time.time() - t0 < 150:
        time.sleep(2)
        L = open(ser, errors="replace").read() if os.path.exists(ser) else ""
        if "video frame 20 " in L and L.count("[gpud] probe") >= 4: break
finally: q.kill(); xv.kill()
L = open(ser, errors="replace").read()
check("media: playing /clip.mp4" in L, "the video player opened the clip")
check("drawn by the GPU from layer" in L, "frames reach the GPU as a layer of their own (%s)" % (re.findall(r"video frame \d+ drawn by the GPU from layer \d+", L)[-1:],))
pr = re.findall(r"\[gpud\] probe (\d+),(\d+),(\d+),(\d+),(\d+),(\d+) -> (\d+),(\d+),(\d+)", L)
later = [p for p in pr if any(int(v) != 0 for v in p[6:])]          # (the first probe is made before the first frame has arrived)
vals = set(int(v) for p in later for v in p[6:])
check(len(later) >= 2 and len(vals) >= 3 and 0xFF00FF not in vals, "the screen shows the video at its place: %d probes, colours %s" % (len(pr), sorted("%06x" % v for v in vals)[:6]))
sys.exit(1 if fails else 0)
