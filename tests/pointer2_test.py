"""The second pointer: F9 turns it on, the arrow keys move it, Alt clicks at it. Boots the desktop on QEMU, moves the pointer onto the Terminal icon of the dock with the
keyboard only and checks that the Terminal opens (guid logs "open Terminal")."""
import os, socket, subprocess, sys, time
IMG = sys.argv[1] if len(sys.argv) > 1 else "build/os/sprintos.img"
ser = "/tmp/pointer2.log"; mon = "/tmp/pointer2.sock"
for f in (ser, mon):
    if os.path.exists(f): os.remove(f)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "512", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-vga", "none", "-device", "virtio-vga", "-display", "none",
                      "-no-reboot", "-serial", "file:" + ser, "-monitor", "unix:" + mon + ",server,nowait"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
fails = 0
def check(ok, what):
    global fails
    print(("ok   " if ok else "FAIL ") + what)
    if not ok: fails += 1
try:
    time.sleep(2); s = socket.socket(socket.AF_UNIX); s.connect(mon)
    def c(x, t=0.15): s.send((x + "\n").encode()); time.sleep(t)
    def log(): return open(ser, errors="replace").read()
    t0 = time.time()
    while "ready after" not in log() and time.time() - t0 < 120: time.sleep(1)
    check("ready after" in log(), "the desktop is up")
    time.sleep(2)
    check("open Terminal" not in log(), "nothing is open yet")
    c("sendkey f9", 1)
    for i in range(28): c("sendkey left", 0.12)
    for i in range(23): c("sendkey down", 0.12)
    c("sendkey alt", 3.0)
    check("open Terminal" in log(), "arrow keys carried the second pointer onto the Terminal icon of the dock, Alt clicked it")
finally:
    q.kill()
sys.exit(1 if fails else 0)
