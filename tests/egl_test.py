#!/usr/bin/env python3
"""Mesa's own EGL/GBM/GLES on the DRM render node: tests/linux/eglgl.c opens /dev/dri/renderD128, makes a GBM device, an EGL display and a surfaceless GLES2 context
(the host distribution's Mesa: libEGL, libgbm, libgallium with the virtio_gpu driver, libGLESv2 ... with their libraries at the same paths) and clears a framebuffer object on the GPU.
usage: egl_test.py IMG   (QEMU virtio-vga-gl on Xvfb :77; a big disk: the driver needs LLVM)"""
import os, shutil, subprocess, sys, tempfile, time
IMG = sys.argv[1]
SP = os.environ.get("SPRINT", "build/sprint")
OUT = os.path.join(os.path.dirname(IMG), "shots"); os.makedirs(OUT, exist_ok=True)
tmp = tempfile.mkdtemp(); fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tests", "linux", "eglgl.c")
check(subprocess.run(["gcc", "-O2", "-pie", "-fPIE", "-o", os.path.join(tmp, "eglgl"), src, "-ldl"], capture_output=True).returncode == 0 and subprocess.run(["gcc", "-O2", "-pie", "-fPIE", "-o", os.path.join(tmp, "eglwin"), src.replace("eglgl.c", "eglwin.c"), "-ldl"], capture_output=True).returncode == 0, "gcc builds eglgl and eglwin")
fsimg = os.path.join(OUT, "egl_disk.img")      # kept between runs (the libraries take minutes to copy): delete it to rebuild
fresh = not os.path.exists(fsimg)
def tool(*a): return subprocess.run([SP, "run", "--max-heap", "8589934592", "--allow-read=" + tmp, "--allow-read=/usr", "--allow-read=/lib", "--allow-write=" + tmp, "--allow-read=" + OUT, "--allow-write=" + OUT, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
L64 = "/usr/lib/x86_64-linux-gnu"
roots = [L64 + "/libEGL.so.1", L64 + "/libEGL_mesa.so.0", L64 + "/libgbm.so.1", L64 + "/gbm/dri_gbm.so", L64 + "/libGLESv2.so.2", L64 + "/libGLdispatch.so.0", L64 + "/dri/libdril_dri.so"] + \
        [os.path.join(L64, f) for f in os.listdir(L64) if f.startswith("libgallium")]
files = {}                                           # guest path -> host file
def add(guest, host): files.setdefault(guest, os.path.realpath(host))
def closure(path):
    for line in subprocess.run(["ldd", os.path.realpath(path)], capture_output=True, text=True).stdout.splitlines():
        p = line.split()
        if "=>" in line and len(p) >= 3 and p[2].startswith("/"): add(p[2], p[2])
        elif p and p[0].startswith("/"): add(p[0], p[0])
for r in roots:
    add(r, r); closure(r)
add("/lib64/ld-linux-x86-64.so.2", "/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2")
add(L64 + "/dri/virtio_gpu_dri.so", L64 + "/dri/libdril_dri.so")
add("/usr/share/glvnd/egl_vendor.d/50_mesa.json", "/usr/share/glvnd/egl_vendor.d/50_mesa.json")
print("%d files, %d MB" % (len(files), sum(os.path.getsize(h) for h in files.values()) >> 20)); sys.stdout.flush()
made = set()
if fresh: tool("mkfs", "480")
for guest, host in (sorted(files.items()) if fresh else []):
    parent = ""
    for comp in os.path.dirname(guest).strip("/").split("/"):
        parent += "/" + comp
        if parent not in made: made.add(parent); tool("mkdir", parent)
    tool("put", host, guest)
tool("rm", "/eglgl"); tool("put", os.path.join(tmp, "eglgl"), "/eglgl"); tool("rm", "/eglwin"); tool("put", os.path.join(tmp, "eglwin"), "/eglwin"); tool("rm", "/run.list")
open(os.path.join(tmp, "run.list"), "w").write("VERBOSE:paths\n/eglgl\t/eglgl\tENV:LIBGL_DEBUG=verbose\tENV:EGL_LOG_LEVEL=debug\n/eglwin\t/eglwin\tENV:LIBGL_DEBUG=verbose\n"); tool("put", os.path.join(tmp, "run.list"), "/run.list")
subprocess.run(["pkill", "-f", "Xvfb :77"]); time.sleep(0.5)
xv = subprocess.Popen(["Xvfb", ":77", "-screen", "0", "1400x900x24"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); time.sleep(1)
ser = os.path.join(OUT, "egl.log")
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
L = open(ser, errors="replace").read()
print("\n".join(l for l in L.splitlines() if "WIN" in l or "EGL" in l or "GL " in l or "MESA" in l or "libEGL" in l or "failed" in l)[-4000:])
check("EGL gbm device ok" in L, "Mesa's GBM opens the render node")
check("EGL display" in L and "initialize 1" in L, "eglInitialize works on the GBM display")
check("EGL context ok" in L and "make current (surfaceless) 1" in L, "a surfaceless GLES2 context is made current")
check("EGL gl clear: 4096 of 4096 pixels are green" in L, "a GL clear on the GPU is read back through Mesa")
check("window surface ok" in L and "WIN make current 1" in L, "an EGL window surface on a GBM surface works")
import re as _re
res = set(_re.findall(r"WIN frame \d+: .* resource (\d+) size", L))
check(len(res) >= 1 and "0" not in res and "WIN done" in L, "the front buffers are virtio-gpu resources (%s)" % sorted(res))
sys.exit(1 if fails else 0)
