#!/usr/bin/env python3
"""The virtio_gpu DRM render node for Linux programs (/dev/dri/renderD128, linuxd + gpud). tests/linux/drmtest.c (glibc, raw virtgpu ioctls) runs under init=lxrun
on QEMU with `-device virtio-vga-gl` (Xvfb :77): version, caps, buffer + mmap, transfer round trip and a GPU clear submitted with EXECBUFFER."""
import os, shutil, subprocess, sys, tempfile, time
IMG = sys.argv[1]
SP = os.environ.get("SPRINT", "build/sprint")
OUT = os.path.join(os.path.dirname(IMG), "shots"); os.makedirs(OUT, exist_ok=True)
tmp = tempfile.mkdtemp(); fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tests", "linux", "drmtest.c")
check(subprocess.run(["gcc", "-O2", "-pie", "-fPIE", "-o", os.path.join(tmp, "drmtest"), src], capture_output=True).returncode == 0, "gcc builds drmtest")
fsimg = os.path.join(tmp, "fs.img")
def tool(*a): return subprocess.run([SP, "run", "--allow-read=" + tmp, "--allow-write=" + tmp, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
tool("mkfs", "32"); tool("mkdir", "/bin"); tool("mkdir", "/lib64"); tool("mkdir", "/lib"); tool("mkdir", "/lib/x86_64-linux-gnu")
for host, guest in (("/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2", "/lib64/ld-linux-x86-64.so.2"), ("/lib/x86_64-linux-gnu/libc.so.6", "/lib/x86_64-linux-gnu/libc.so.6")):
    shutil.copy(os.path.realpath(host), os.path.join(tmp, "dep")); tool("put", os.path.join(tmp, "dep"), guest)
tool("put", os.path.join(tmp, "drmtest"), "/bin/drmtest")
open(os.path.join(tmp, "run.list"), "w").write("/bin/drmtest\t/bin/drmtest\n"); tool("put", os.path.join(tmp, "run.list"), "/run.list")
subprocess.run(["pkill", "-f", "Xvfb :77"]); time.sleep(0.5)
xv = subprocess.Popen(["Xvfb", ":77", "-screen", "0", "1400x900x24"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); time.sleep(1)
ser = os.path.join(OUT, "drm.log")
if os.path.exists(ser): os.remove(ser)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "512", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-drive", "format=raw,file=" + fsimg + ",if=ide,index=1",
                      "-vga", "none", "-device", "virtio-vga-gl", "-display", "gtk,gl=on", "-no-reboot", "-serial", "file:" + ser], env=dict(os.environ, DISPLAY=":77"), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
t0 = time.time()
try:
    while time.time() - t0 < 240 and q.poll() is None:
        time.sleep(1)
        L = open(ser, errors="replace").read() if os.path.exists(ser) else ""
        if "lxrun: done" in L: break
finally: q.kill(); xv.kill()
L = open(ser, errors="replace").read()
print(L[-3000:])
check("DRM version = 0: 0.1.0" in L and "name=virtio_gpu" in L, "DRM_IOCTL_VERSION answers virtio_gpu")
check("DRM cap PRIME = 0 value 3" in L, "PRIME capability is 3")
check("DRM create A = 0" in L and "DRM mmap A = ok" in L, "a buffer object is created and mapped")
check("DRM roundtrip mismatches = 0" in L, "data goes to the host and comes back")
check("4096 of 4096 pixels are green" in L, "a GPU clear submitted with EXECBUFFER is read back")
check("DRM get_caps id=1 ret=0" in L and "DRM get_caps id=2 ret=0" in L, "both VirGL capsets are returned")
check("DRM done" in L, "the program finished")
sys.exit(1 if fails else 0)
