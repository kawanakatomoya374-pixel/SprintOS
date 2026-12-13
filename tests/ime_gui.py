"""Japanese input in Firefox on SprintOS (a manual test, ~12 minutes under TCG): boots the desktop with the Firefox data disk, waits for Firefox, opens the
address bar (Ctrl+L), turns the input method on (Ctrl+Space), types "nihongo", converts (Space) and commits (Enter). Screenshots go to OUTDIR.
usage: ime_gui.py SPRINTOS.img FIREFOX_DISK.img OUTDIR [WAIT_SECONDS]"""
import subprocess, socket, time, os, sys
img, disk, out = sys.argv[1:4]
wait = int(sys.argv[4]) if len(sys.argv) > 4 else 480
os.makedirs(out, exist_ok=True)
mon = os.path.join(out, "mon.sock")
if os.path.exists(mon): os.remove(mon)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "3072", "-smp", "4", "-vga", "std", "-display", "none", "-monitor", "unix:%s,server,nowait" % mon,
                      "-serial", "file:" + os.path.join(out, "ser.log"), "-drive", "file=%s,format=raw,if=ide,index=0" % img,
                      "-drive", "file=%s,format=raw,if=none,id=d1" % disk, "-device", "virtio-blk-pci,drive=d1"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(3)
s = socket.socket(socket.AF_UNIX); s.connect(mon)
def c(x, t=0.4): s.send((x + "\n").encode()); time.sleep(t)
def shot(n): c("screendump %s/%s.ppm" % (out, n), 2.5)
def keys(*ks):
    for k in ks: c("sendkey " + k, 0.6)
t0 = time.time()
while time.time() - t0 < wait:
    time.sleep(30)
    shot("wait")
shot("before")
for i in range(12): c("mouse_move -120 -120", 0.15)      # into the corner, then onto the Firefox page, and a click gives the window the keyboard
for i in range(3): c("mouse_move 123 41", 0.15)       # onto the address bar
if os.environ.get("MODE") == "stages":               # which input makes Firefox grey out? one kind of input at a time, a look every 30 s
    def watch(tag, n=5):
        for i in range(n):
            time.sleep(30); shot("%s%d" % (tag, i))
    c("mouse_button 1", 0.3); c("mouse_button 0", 0.5)
    keys("ctrl-l"); keys("a"); keys("b"); keys("c")
    for i in range(10):
        time.sleep(15); shot("typed%d" % i)
    q.kill(); print("done"); sys.exit(0)
c("mouse_button 1", 0.3); c("mouse_button 0", 0.5); time.sleep(3); shot("clicked")
keys("ctrl-l"); time.sleep(3)
c("mouse_move 0 250", 0.5)                          # park the pointer on the page: a tab tooltip would hide the address bar text
if os.environ.get("MODE") == "ascii":              # only plain text, then look for minutes
    for ch in "hello": keys(ch)
    for i in range(1, 8):
        time.sleep(40); shot("ascii%d" % i)
    q.kill(); print("done"); sys.exit(0)
keys("x"); time.sleep(10); shot("ascii")      # plain text first: it must reach the address bar with the input method off
keys("ctrl-spc") if False else c("sendkey ctrl-spc", 1.0)
time.sleep(int(os.environ.get("DICT_WAIT", "5"))); shot("ime_on")   # DICT_WAIT: seconds for the big dictionary to load (minutes under TCG)
for ch in os.environ.get("WORD", "nihongo"): keys(ch)
time.sleep(8); shot("preedit")
keys("spc"); time.sleep(8); shot("converted")
keys("ret"); time.sleep(45); shot("committed")
for i in range(1, 7):                               # Firefox is slow under TCG: look again for a few minutes
    time.sleep(60); shot("later%d" % i)
q.kill()
print("done")
