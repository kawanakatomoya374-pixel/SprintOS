#!/usr/bin/env python3
"""Guard pages and reserves on the Linux layer (what a JVM's stack banging and heap reservation rest on): tests/linux/guard.c on a one-program disk (init=lxone)."""
import os, subprocess, sys, tempfile, time
IMG = sys.argv[1]
SP = os.environ.get("SPRINT", "build/sprint")
OUT = os.path.join(os.path.dirname(IMG), "shots"); os.makedirs(OUT, exist_ok=True)
fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what, flush=True)
    if not c: fails.append(what)
tmp = tempfile.mkdtemp()
r = subprocess.run(["musl-gcc", "-static-pie", "-O1", "-pthread", "-o", os.path.join(tmp, "guard"), "tests/linux/guard.c"], capture_output=True, text=True)
check(r.returncode == 0, "musl-gcc builds guard")
fsimg = os.path.join(tmp, "fs.img")
def tool(*a): return subprocess.run([SP, "run", "--allow-read=" + tmp, "--allow-write=" + tmp, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
tool("mkfs", "16"); tool("mkdir", "/bin"); tool("put", os.path.join(tmp, "guard"), "/bin/prog")
ser = os.path.join(OUT, "guard.log")
if os.path.exists(ser): os.remove(ser)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "512", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-drive", "format=raw,file=" + fsimg + ",if=ide,index=1",
                      "-display", "none", "-no-reboot", "-serial", "file:" + ser], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
t0 = time.time()
while time.time() - t0 < float(os.environ.get("GUARD_TIMEOUT", "240")) and q.poll() is None:
    if "lxone: done" in (open(ser, errors="replace").read() if os.path.exists(ser) else ""): break
    time.sleep(1)
q.kill()
L = open(ser, errors="replace").read()
check("write to a PROT_NONE page raised SIGSEGV hits=1 addr_ok=1" in L, "a write to a PROT_NONE page raises SIGSEGV with the right address")
check("read of a PROT_NONE page raised SIGSEGV hits=2" in L, "a read of a PROT_NONE page raises SIGSEGV")
check("after mprotect back to RW the page works: 2" in L, "mprotect back to read-write works")
check("reserved PROT_NONE range raised SIGSEGV hits=3" in L, "a PROT_NONE reservation (MAP_NORESERVE) raises SIGSEGV")
check("committed part of the reserve works: 7" in L, "a committed part of the reservation works")
check("stack overflow on a thread stack raised SIGSEGV" in L, "stack overflow into the guard of a thread's stack raises SIGSEGV")
check("guard: done" in L, "the program finishes")
sys.exit(1 if fails else 0)
