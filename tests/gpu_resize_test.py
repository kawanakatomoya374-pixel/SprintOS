#!/usr/bin/env python3
"""The desktop follows the host display's size. QEMU runs virtio-vga with a VNC display; a small RFB client asks for another desktop size (SetDesktopSize of the
ExtendedDesktopSize extension), QEMU tells the guest through the virtio-gpu event bit, gpud makes the screen again and guid lays the desktop out at the new size.
Checked twice (a bigger and a smaller screen) with the host's screendump and the serial log."""
import os, socket, struct, subprocess, sys, time
IMG = sys.argv[1]
OUT = os.path.join(os.path.dirname(IMG), "shots")
os.makedirs(OUT, exist_ok=True)
ser, mon, shot = os.path.join(OUT, "gpuresize.log"), os.path.join(OUT, "gpuresizemon.sock"), os.path.join(OUT, "gpuresize.ppm")
for f in (ser, mon, shot):
    if os.path.exists(f): os.remove(f)
fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
PORT = 5933   # VNC display :33
q = subprocess.Popen(["qemu-system-x86_64", "-m", "512", "-smp", "2", "-drive", "format=raw,file=" + IMG, "-vga", "none", "-device", "virtio-vga,edid=on,xres=1024,yres=768",
                      "-display", "none", "-vnc", "127.0.0.1:33", "-no-reboot", "-serial", "file:" + ser, "-monitor", "unix:" + mon + ",server,nowait"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def log(): return open(ser, errors="replace").read() if os.path.exists(ser) else ""
def rfb_connect():
    for _ in range(50):
        try:
            s = socket.create_connection(("127.0.0.1", PORT), timeout=5); break
        except OSError: time.sleep(0.2)
    s.recv(12); s.send(b"RFB 003.008\n")
    n = s.recv(1)[0]; s.recv(n); s.send(b"\x01")            # security: none
    s.recv(4)                                                # SecurityResult
    s.send(b"\x01")                                          # ClientInit: shared
    hdr = s.recv(24); nl = struct.unpack(">I", hdr[20:24])[0]; s.recv(nl)
    s.send(struct.pack(">BxH", 2, 2) + struct.pack(">ii", -308, 0))      # SetEncodings: ExtendedDesktopSize, Raw
    return s
def set_size(s, w, h):
    # SetDesktopSize: type 251, pad, width, height, number of screens, pad, then one screen {id, x, y, w, h, flags}
    s.send(struct.pack(">BxHHBx", 251, w, h, 1) + struct.pack(">IHHHHI", 1, 0, 0, w, h, 0))
def drain(s):
    s.settimeout(0.3)
    try:
        while s.recv(65536): pass
    except OSError: pass
def ppm_size(path):
    d = open(path, "rb").read(); parts = d.split(b"\n", 3); w, h = map(int, parts[1].split()); return w, h, parts[3]
try:
    for _ in range(100):
        if os.path.exists(mon): break
        time.sleep(0.1)
    m = socket.socket(socket.AF_UNIX); m.connect(mon); time.sleep(0.5)
    for _ in range(600):
        if "[guid] ready" in log(): break
        time.sleep(0.2)
    check("[guid] ready" in log(), "the desktop is up on the virtio GPU (1024x768)")
    check("[guid] screen 1024x768" in log(), "its first size is 1024x768")
    if "[guid] ready" not in log():
        raise SystemExit(1)
    s = rfb_connect()
    for (w, h) in ((1280, 800), (800, 600)):
        set_size(s, w, h); drain(s)
        want = "[guid] screen %dx%d" % (w, h)
        for _ in range(150):
            if want in log(): break
            time.sleep(0.2); drain(s)
        L = log()
        check("[gpud] display resized to %dx%d" % (w, h) in L, "gpud noticed the host asking for %dx%d and made the screen again" % (w, h))
        check(want in L, "guid laid the desktop out at %dx%d" % (w, h))
        time.sleep(1.5)
        m.send(("screendump " + shot + "\n").encode()); time.sleep(1.5)
        sw, sh, px = ppm_size(shot)
        check((sw, sh) == (w, h), "the host's screen is %dx%d" % (sw, sh))
        check(len(set(px[20::997])) > 20, "and shows the desktop (not blank)")
        def at(x, y): i = 3 * (y * sw + x); return tuple(px[i:i + 3])
        check(sum(at(sw // 2, sh - 10)) > 0 or sum(at(sw // 2, sh - 20)) > 0, "the dock is at the bottom of the new screen")
    check("FAILED" not in log() and "Error" not in log(), "no failure in the serial log")
finally:
    q.kill()
    open(os.path.join(OUT, "gpuresize_tail.log"), "w").write(log()[-3000:])
sys.exit(1 if fails else 0)
