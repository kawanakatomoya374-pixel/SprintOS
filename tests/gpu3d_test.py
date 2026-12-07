#!/usr/bin/env python3
"""The desktop through the GPU (VirGL). QEMU runs with `-device virtio-vga-gl -display gtk,gl=on` on a virtual X server (Xvfb; the host's OpenGL is llvmpipe here): gpud sets up a 3D
context, the screen memory becomes a texture and a vertex + fragment shader (TGSI) draws it into the scanout surface on every flush. Two images are tried:
  sprintos-gputest.img: draws a checkerboard texture as a quad (quad3d) and reads the surface back: the corner is the clear colour, the two blocks below the corner are red and green;
  sprintos.img: the desktop, which sends "verify3d" every few seconds in debug mode: every sampled pixel of what the GPU drew must equal the desktop's own memory."""
import json, os, re, subprocess, sys, time
GPUTEST, DESK = sys.argv[1], sys.argv[2]
OUT = os.path.join(os.path.dirname(DESK), "shots")
os.makedirs(OUT, exist_ok=True)
SP = os.path.join(os.path.dirname(os.path.dirname(DESK)), "sprint")
fails = []
if os.path.exists(os.path.join(OUT, "gpu3d_qemu.log")): os.remove(os.path.join(OUT, "gpu3d_qemu.log"))
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
def run_gl(img, seconds, disk=None, stop=None):
    subprocess.run(["pkill", "-f", "Xvfb :77"]); time.sleep(0.5)
    xv = subprocess.Popen(["Xvfb", ":77", "-screen", "0", "1400x900x24"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); time.sleep(1)
    ser = os.path.join(OUT, "gpu3d.log")
    if os.path.exists(ser): os.remove(ser)
    args = ["qemu-system-x86_64", "-m", "512", "-smp", "2", "-drive", "format=raw,file=" + img + ",if=ide,index=0"]
    if disk: args += ["-drive", "format=raw,file=" + disk + ",if=ide,index=1"]
    args += ["-vga", "none", "-device", "virtio-vga-gl", "-display", "gtk,gl=on", "-no-reboot", "-serial", "file:" + ser]
    q = subprocess.Popen(args, env=dict(os.environ, DISPLAY=":77"), stdout=subprocess.DEVNULL, stderr=open(os.path.join(OUT, "gpu3d_qemu.log"), "a"))
    t0 = time.time()
    try:
        while time.time() - t0 < seconds:
            time.sleep(1)
            L = open(ser, errors="replace").read() if os.path.exists(ser) else ""
            if "[gputest] done" in L or (stop is None and L.count("verify3d:") >= 3) or (stop is not None and stop in L): break
    finally:
        q.kill(); xv.kill()
    return open(ser, errors="replace").read()
L = run_gl(GPUTEST, 120)
open(os.path.join(OUT, "gpu3d_gputest.log"), "w").write(L)
m = re.search(r"quad3d readback ok: corner (\d+) centre-left (\d+) centre-right (\d+)", L)
check(m is not None, "the checkerboard quad was drawn and read back")
if m:
    corner, left, right = map(int, m.groups())
    check(corner == 76, "outside the quad the surface has the clear colour (%d)" % corner)
    check(left == 0xFF0000 and right == 0x00FF00, "inside it the texture shows through the shaders, upright: red then green (%06x, %06x)" % (left, right))
m = re.search(r"layers: ok (\d+) (\d+) (\d+) (\d+) (\d+)", L)
edge = re.search(r"layers: ok (?:\d+ ){5}(\d+) (\d+)", L)
check(m is not None, "window layers were composed and probed")
if m:
    a, b, c, d, e = [int(x) for x in m.groups()]
    check(a == 0x0000FF, "a layer alone: the blue one is opaque (%06x)" % a)
    rr, gg, bb = (b >> 16) & 255, (b >> 8) & 255, b & 255
    check(abs(rr - 128) <= 3 and abs(bb - 127) <= 3 and gg == 0, "a layer at alpha 128 over it blends: red and blue half each (%06x)" % b)
    check(((c >> 16) & 255) in range(rr - 3, rr + 4) and (c >> 8) & 255 == 0, "the transparent half of the green layer lets the lower layers show (%06x, was %06x)" % (c, b))
    check(d == 0x00FF00, "its opaque half covers what is below (%06x)" % d)
    check(e == 0x333333, "outside every layer the surface has the clear colour (%06x)" % e)
    if edge: print("     (near the top left corner of the half transparent layer: %06x %06x)" % (int(edge.group(1)), int(edge.group(2))))
fsimg = os.path.join(OUT, "g3.img")
if os.path.exists(fsimg): os.remove(fsimg)
def tool(*a): return subprocess.run([SP, "run", "--max-heap", "1000000000", "--allow-read=" + OUT, "--allow-write=" + OUT, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
open(os.path.join(OUT, "g3.json"), "w").write(json.dumps({"debug": True, "dragtest": True, "autostart": "Terminal"}))
tool("mkfs", "8"); tool("mkdir", "/etc"); tool("put", os.path.join(OUT, "g3.json"), "/etc/sprintos.json")
L = run_gl(DESK, 90, fsimg)
moved = re.findall(r"window moved to (\d+),(\d+)", L)
check(len(set(moved)) >= 3, "a window is moved by changing where the GPU puts it (%s)" % (moved[:4],))
drawn = re.findall(r"layers drawn: (\d) base, (\d+) windows, (\d) top \(a window moved\)", L)
check(len(drawn) >= 3 and sum(1 for d in drawn if d[0] == "0" and d[1] == "0" and d[2] == "0") >= 3, "moving it draws no layer again (%s)" % (drawn[:4],))
check("the desktop is shown through the GPU (VirGL textured quad): on" in L, "gpud shows the desktop through the GPU when the card has VirGL")
v = re.findall(r"verify3d: (\d+) of (\d+)", L)
check(len(v) >= 2 and all(a == b and int(b) > 100 for a, b in v), "what the GPU drew equals the desktop's memory at every sampled pixel (%s)" % (v[:3],))
# a third run: the desktop minimises, restores and maximises its top window by itself (animtest) and plays the animations on the GPU
open(os.path.join(OUT, "g3.json"), "w").write(json.dumps({"debug": True, "animtest": True, "autostart": "Terminal"}))
fsimg2 = os.path.join(OUT, "g4.img")
if os.path.exists(fsimg2): os.remove(fsimg2)
def tool2(*a): return subprocess.run([SP, "run", "--max-heap", "1000000000", "--allow-read=" + OUT, "--allow-write=" + OUT, "tools/sprintfs.sp", fsimg2] + list(a), capture_output=True, text=True)
tool2("mkfs", "8"); tool2("mkdir", "/etc"); tool2("put", os.path.join(OUT, "g3.json"), "/etc/sprintos.json")
L = run_gl(DESK, 300, fsimg2, "animation test step 8")
for kind in ("open", "minimise", "restore", "resize", "close"):
    fr = re.findall(r"animation " + kind + r"(?: \([^)]*\))?: (\d+),(\d+) (\d+)x(\d+) alpha (\d+)", L)
    need = 3          # (a frame takes long on the host renderer: the short animations show one picture or two)
    check(len(set(fr)) >= need, "the %s animation shows %d or more pictures (%d, e.g. %s)" % (kind, need, len(set(fr)), fr[:2]))
sys.exit(1 if fails else 0)
