#!/usr/bin/env python3
"""How much do the kernel's shared locks cost? Four workers allocate and free physical pages (shared-memory segments); the kernel counts how often each lock was taken and how many
pause loops the waiters spent. Prints the time and the counters for 1, 2 and 4 CPUs.   usage: lockbench.py OSB   (OSB = build/os)"""
import os, re, subprocess, sys
OSB = sys.argv[1]
SP = os.environ.get("SPRINT", "build/sprint")
img = os.path.join(OSB, "lockbench.img")
subprocess.run([SP, "run", "--allow-read=" + OSB, "--allow-write=" + OSB, "os/boot/sprintboot.sp", os.path.join(OSB, "kernel32.elf"), img, "init=lockbench"], check=True, capture_output=True)
shots = os.path.join(OSB, "shots"); os.makedirs(shots, exist_ok=True)
res = {}
for cpus in [int(c) for c in (sys.argv[2].split(",") if len(sys.argv) > 2 else ["1", "2", "4"])]:
    ser = os.path.join(shots, "lockbench%d.log" % cpus)
    if os.path.exists(ser): os.remove(ser)
    try:
        subprocess.run(["qemu-system-x86_64", "-m", "512", "-smp", str(cpus), "-drive", "format=raw,file=" + img, "-display", "none", "-no-reboot", "-serial", "file:" + ser,
                        "-device", "isa-debug-exit,iobase=0xf4,iosize=4"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300)
    except subprocess.TimeoutExpired:
        pass
    L = open(ser, errors="replace").read()
    m = re.search(r"lockbench: .* took (\d+) ms", L)
    locks = re.findall(r"lockbench: lock (\w+) taken (\d+) spins (\d+)", L)
    res[cpus] = (int(m.group(1)) if m else None, locks)
    print("%d cpus: %s ms" % (cpus, res[cpus][0]))
    for n, a, s in locks: print("   %-10s taken %9s  spins %12s  (%.1f per take)" % (n, a, s, int(s) / max(1, int(a))))
