#!/usr/bin/env python3
"""Run one Linux C program on SprintOS (init=lxone: fsd, netd, linuxd, then /bin/prog) and print what it wrote to the serial port.
usage: lxrun.py <lxone image> <source.c> [compiler flags...]   (static-pie musl-gcc, -O2, -pthread)"""
import os, subprocess, sys, tempfile, time
IMG, SRC = sys.argv[1], sys.argv[2]
FLAGS = sys.argv[3:]
SP = os.environ.get("SPRINT", "build/sprint")
OUT = os.path.join(os.path.dirname(IMG), "shots"); os.makedirs(OUT, exist_ok=True)
tmp = tempfile.mkdtemp()
r = subprocess.run(["musl-gcc", "-static-pie", "-O2", "-pthread", "-o", os.path.join(tmp, "prog"), SRC] + FLAGS, capture_output=True, text=True)
if r.returncode != 0: print(r.stderr); sys.exit(2)
fsimg = os.path.join(tmp, "fs.img")
def tool(*a): return subprocess.run([SP, "run", "--allow-read=" + tmp, "--allow-write=" + tmp, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
tool("mkfs", "16"); tool("mkdir", "/bin"); tool("put", os.path.join(tmp, "prog"), "/bin/prog")
ser = os.path.join(OUT, "lxrun.log")
if os.path.exists(ser): os.remove(ser)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "512", "-smp", os.environ.get("SMP", "2"), "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-drive", "format=raw,file=" + fsimg + ",if=ide,index=1",
                      "-display", "none", "-no-reboot", "-serial", "file:" + ser], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
t0 = time.time()
while time.time() - t0 < float(os.environ.get("LX_TIMEOUT", "600")) and q.poll() is None:
    if "lxone: done" in (open(ser, errors="replace").read() if os.path.exists(ser) else ""): break
    time.sleep(1)
q.kill()
for l in open(ser, errors="replace").read().splitlines():
    if not l.startswith("[kernel]") and not l.startswith("[netd]") and not l.startswith("[fsd]") and not l.startswith("[linuxd]"): print(l)
