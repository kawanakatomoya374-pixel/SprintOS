"""USB keyboard and mouse in the desktop. Boots the desktop (guid, inputd, usbd) on QEMU with an xHCI controller, a USB keyboard and a USB mouse (QEMU's monitor feeds the PS/2 devices too, so
both paths deliver; the test checks that the USB path saw the events). The mouse is moved to the bottom left corner and then right in small steps with a click at each, until the click lands
on the Terminal icon of the dock (guid logs "open Terminal")."""
import json, os, socket, subprocess, sys, time
IMG = sys.argv[1] if len(sys.argv) > 1 else "build/os/sprintos.img"
ser = "/tmp/usbinput.log"; qmp = "/tmp/usbinput.sock"
for f in (ser, qmp):
    if os.path.exists(f): os.remove(f)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "512", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-vga", "none", "-device", "virtio-vga", "-display", "none",
                      "-no-reboot", "-serial", "file:" + ser, "-monitor", "unix:" + qmp + ",server,nowait", "-device", "qemu-xhci,id=xhci",
                      "-device", "usb-mouse,bus=xhci.0", "-device", "usb-kbd,bus=xhci.0"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
fails = 0
def check(ok, what):
    global fails
    print(("ok   " if ok else "FAIL ") + what)
    if not ok: fails += 1
try:
    time.sleep(2); s = socket.socket(socket.AF_UNIX); s.connect(qmp); s.settimeout(2)
    def send(o, t=0.1):
        s.send((json.dumps(o) + "\n").encode()); time.sleep(t)
        try: s.recv(65536)
        except Exception: pass
    def hmp(c, t=0.12):
        s.send((c + "\n").encode()); time.sleep(t)
        try: s.recv(65536)
        except Exception: pass
    def rel(dx, dy): hmp("mouse_move %d %d" % (dx, dy))
    def btn(down): hmp("mouse_button %d" % (1 if down else 0))
    def log(): return open(ser, errors="replace").read()
    t0 = time.time()
    while "ready after" not in log() and time.time() - t0 < 120: time.sleep(1)
    check("ready after" in log(), "the desktop is up")
    time.sleep(3)
    check("device" in log() and "[mouse]" in log() and "[keyboard]" in log(), "usbd found the USB mouse and keyboard")
    check("open Terminal" not in log(), "nothing is open yet")
    for i in range(12): rel(-127, 0)
    for i in range(8): rel(0, 127)
    hit = False
    for i in range(80):
        rel(10, 0); btn(True); btn(False)
        time.sleep(0.15)
        if "open Terminal" in log(): hit = True; break
    check(hit, "the USB mouse moved the pointer onto the Terminal icon and a click opened the Terminal")
    hmp("sendkey a", 0.5)
    time.sleep(1)
    check("[usbd] key 4 down" in log(), "the USB keyboard's key reached usbd")
    check("[usbd] mouse " in log(), "the USB mouse's reports reached usbd")
finally:
    q.kill()
sys.exit(1 if fails else 0)
