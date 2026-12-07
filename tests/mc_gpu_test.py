#!/usr/bin/env python3
"""mc-classic-c (Minecraft Classic in C, github.com/degradka/mc-classic-c, c0.30) on the GPU: built against a GLFW/GLEW/GLU shim (tests/linux/mcgl) that makes a desktop OpenGL context with Mesa's EGL
on the DRM render node (virgl, QEMU virtio-vga-gl on Xvfb :77) and renders into a framebuffer object. The disk of os-egl-test (Mesa on it) gets the game and its resources; the frame number
MC_FRAMES (60) is written to /out.ppm and checked. usage: mc_gpu_test.py IMG"""
import os, re, shutil, subprocess, sys, tempfile, time
IMG = sys.argv[1]
SP = os.environ.get("SPRINT", "build/sprint")
OUT = os.path.join(os.path.dirname(IMG), "shots"); os.makedirs(OUT, exist_ok=True)
tmp = tempfile.mkdtemp(); fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
MC = os.environ.get("MC_SRC", "/tmp/mcsrc/c0.30")       # a clone of github.com/degradka/mc-classic-c, version folder c0.30
check(os.path.isdir(MC), "mc-classic-c sources at " + MC)
here = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tests", "linux", "mcgl")
check(subprocess.run([os.path.join(here, "build.sh"), os.path.join(MC, "src"), os.path.join(tmp, "mc")], capture_output=True).returncode == 0, "mc-classic-c builds against the EGL shim")
fsimg = os.path.join(OUT, "egl_disk.img")      # the disk of os-egl-test (Mesa on it)
check(os.path.exists(fsimg), "the Mesa disk exists (run make os-egl-test first)")
def tool(*a): return subprocess.run([SP, "run", "--max-heap", "8589934592", "--allow-read=" + tmp, "--allow-write=" + tmp, "--allow-read=" + OUT, "--allow-write=" + OUT, "--allow-read=" + MC, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
for p in ("/mc", "/out.ppm", "/run.list"): tool("rm", p)
made = set()
tool("put", os.path.join(tmp, "mc"), "/mc")
for root, dirs, fl in os.walk(os.path.join(MC, "resources")):
    guest = "/resources" + root[len(os.path.join(MC, "resources")):]
    parent = ""
    for comp in guest.strip("/").split("/"):
        parent += "/" + comp
        if parent not in made: made.add(parent); tool("mkdir", parent)
    for f in fl:
        if os.path.exists(fsimg): tool("put", os.path.join(root, f), guest + "/" + f)
frames = os.environ.get("MC_FRAMES", "60")
open(os.path.join(tmp, "run.list"), "w").write("/mc\tENV:GLSHIM_FRAMES=" + frames + "\tENV:GLSHIM_OUT=/out.ppm\n"); tool("put", os.path.join(tmp, "run.list"), "/run.list")
subprocess.run(["pkill", "-f", "Xvfb :77"]); time.sleep(0.5)
xv = subprocess.Popen(["Xvfb", ":77", "-screen", "0", "1400x900x24"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); time.sleep(1)
ser = os.path.join(OUT, "mcgpu.log")
if os.path.exists(ser): os.remove(ser)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "2048", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-drive", "format=raw,file=" + fsimg + ",if=none,id=d1,cache=unsafe", "-device", "virtio-blk-pci,drive=d1",
                      "-vga", "none", "-device", "virtio-vga-gl", "-display", "gtk,gl=on", "-no-reboot", "-serial", "file:" + ser], env=dict(os.environ, DISPLAY=":77"), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
t0 = time.time()
try:
    while time.time() - t0 < 1500 and q.poll() is None:
        time.sleep(2)
        L = open(ser, errors="replace").read() if os.path.exists(ser) else ""
        if "lxrun: done" in L: break
finally: q.kill(); xv.kill()
time.sleep(1)
L = open(ser, errors="replace").read()
print("\n".join(l for l in L.splitlines() if "glshim" in l or "lxrun" in l or "mc" in l.lower())[-3000:])
check("glshim: virgl" in L.lower() or "virgl" in L, "mc runs on the virgl GPU through Mesa")
m = re.search(r"glshim: frame (\d+) checksum (\d+), ([\d.]+) fps", L)
check(m is not None, "mc-classic-c draws %s frames" % frames)
if m: print("frames:", m.group(1), "fps:", m.group(3))
r = tool("get", "/out.ppm", os.path.join(OUT, "mcgpu.ppm"))
ok = os.path.exists(os.path.join(OUT, "mcgpu.ppm"))
check(ok, "the last frame was written to the disk")
if ok:
    data = open(os.path.join(OUT, "mcgpu.ppm"), "rb").read()
    hdr_end = data.index(b"255\n") + 4
    px = data[hdr_end:]
    colours = len(set(px[i:i + 3] for i in range(0, len(px), 3 * 7)))
    check(colours > 60, "the picture is a scene, not a clear colour (%d distinct colours)" % colours)
sys.exit(1 if fails else 0)
