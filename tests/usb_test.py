#!/usr/bin/env python3
"""The USB stack. Boot a SprintOS image (init=usbtest) on QEMU with a USB host controller (argv[2]: qemu-xhci | ich9-usb-ehci1 | piix3-usb-uhci | pci-ohci), a
keyboard, a mouse and a USB disk: usbd (ring 3) finds the controller on the PCI bus, enumerates the devices, reads a block of the disk, and reports the keys
and mouse moves the test sends through the QEMU monitor."""
import os, socket, subprocess, sys, time
IMG = sys.argv[1]
CTRL = sys.argv[2] if len(sys.argv) > 2 else "qemu-xhci"
OUT = os.path.join(os.path.dirname(IMG), "shots")
os.makedirs(OUT, exist_ok=True)
ser, mon, disk = os.path.join(OUT, "usb-%s.log" % CTRL), os.path.join(OUT, "usb-%s.mon" % CTRL), os.path.join(OUT, "usbdisk.img")
for f in (ser, mon):
    if os.path.exists(f): os.remove(f)
data = bytearray((i * 7 + 3) & 255 for i in range(1 << 20))
data[0:16] = b"SPRINT-USB-TEST!"
open(disk, "wb").write(data)
exp = 0
for i in range(4096):
    exp = (exp + data[i] * (i % 251 + 1)) % 1000003
fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
args = ["qemu-system-x86_64", "-m", "256", "-smp", "2", "-drive", "format=raw,file=" + IMG, "-display", "none", "-no-reboot", "-serial", "file:" + ser,
        "-monitor", "unix:" + mon + ",server,nowait", "-device", CTRL + ",id=hc",
        "-drive", "if=none,id=usbdisk,format=raw,file=" + disk, "-device", "usb-kbd,bus=hc.0", "-device", "usb-mouse,bus=hc.0", "-device", "usb-storage,bus=hc.0,drive=usbdisk"]
q = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def log(): return open(ser, errors="replace").read() if os.path.exists(ser) else ""
def hmp(c):
    s = socket.socket(socket.AF_UNIX); s.connect(mon); s.settimeout(1)
    try: s.recv(4096)
    except Exception: pass
    s.sendall((c + "\n").encode()); time.sleep(0.3)
    try: s.recv(4096)
    except Exception: pass
    s.close()
try:
    for _ in range(300):
        if "[usbtest] read" in log() or "[usbtest] no usbd" in log(): break
        time.sleep(0.2)
    time.sleep(1)
    for k in ("a", "b", "shift-c"):
        hmp("sendkey " + k); time.sleep(0.4)
    hmp("mouse_move 20 -10"); time.sleep(0.4)
    hmp("mouse_button 1"); time.sleep(0.4); hmp("mouse_button 0")
    for _ in range(300):
        if "[usbtest] done" in log(): break
        time.sleep(0.2)
finally:
    q.terminate()
    try: q.wait(10)
    except Exception: q.kill()
L = log()
check("[usbd] " in L and ("hc" or True), "usbd started")
check(" ports" in L, "usbd found the host controller")
check("[keyboard]" in L, "a keyboard was enumerated (HID boot interface)")
check("[mouse]" in L, "a mouse was enumerated")
check("[storage]" in L, "a mass storage device was enumerated")
check("storage: 2048 blocks of 512 bytes" in L, "READ CAPACITY: 1 MiB disk")
check("read 4096 bytes: 83 80 82 73 78 84 45 85 83 66 45 84 69 83 84 33 sum %d" % exp in L, "READ(10) returned the disk's data (checksum matches)")
check("key 4 down" in L and "key 4 up" in L, "the key 'a' (HID usage 4) came through")
check("key 5 down" in L, "the key 'b' came through")
check("mouse 20 -10" in L, "the mouse move came through")
check("buttons 1" in L, "the mouse button came through")
check("[usbtest] done" in L, "usbtest finished")
sys.exit(1 if fails else 0)
