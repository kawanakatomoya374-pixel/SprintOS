#!/usr/bin/env python3
"""The desktop's menus and settings. Boot the SprintOS desktop on a virtio GPU with a SprintFS disk, drive it through QEMU's monitor:
a right click on the bare desktop opens the desktop menu (and its first entry opens a Terminal), a click on the taskbar's Start button opens the Start menu
(and Settings opens the settings window), a change of the theme there is saved as JSON on the disk; a second boot on the same disk loads it and the desktop is light."""
import os, re, socket, subprocess, sys, tempfile, time
IMG = sys.argv[1]
SP = os.environ.get("SPRINT", "build/sprint")
OUT = os.path.join(os.path.dirname(IMG), "shots")
os.makedirs(OUT, exist_ok=True)
tmp = tempfile.mkdtemp()
fsimg = os.path.join(tmp, "fs.img")
fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
def tool(*a):
    return subprocess.run([SP, "run", "--allow-read=" + tmp, "--allow-write=" + tmp, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
tool("mkfs", "64")
# a Linux program on the disk for the Shell window: the host's dash with the libraries it needs, at the same paths
made = set()
def put_real(binpath):
    real = os.path.realpath(binpath)
    deps = [real]
    for line in subprocess.run(["ldd", real], capture_output=True, text=True).stdout.splitlines():
        parts = line.split()
        if "=>" in line and len(parts) >= 3 and parts[2].startswith("/"): deps.append(parts[2])
        elif parts and parts[0].startswith("/"): deps.append(parts[0])
    for d in deps:
        guest = "/usr/bin/" + os.path.basename(binpath) if d == real else d
        if guest in made: continue
        made.add(guest)
        parent = ""
        for comp in os.path.dirname(guest).strip("/").split("/"):
            parent += "/" + comp
            if parent not in made: made.add(parent); tool("mkdir", parent)
        import shutil
        shutil.copy(os.path.realpath(d), os.path.join(tmp, "dep")); tool("put", os.path.join(tmp, "dep"), guest)
import shutil
for b in ("dash", "stty"):
    if shutil.which(b): put_real(shutil.which(b))
tool("mkdir", "/etc")
open(os.path.join(tmp, "dbg.json"), "w").write('{"debug":true}\n')
tool("put", os.path.join(tmp, "dbg.json"), "/etc/sprintos.json")

def boot(tag, actions):
    """boot once; actions(c, log, shot) drives the monitor; returns (serial log text)"""
    ser, mon = os.path.join(OUT, "gui%s.log" % tag), os.path.join(OUT, "gui%smon.sock" % tag)
    for f in (ser, mon):
        if os.path.exists(f): os.remove(f)
    q = subprocess.Popen(["qemu-system-x86_64", "-m", "512", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-drive", "format=raw,file=" + fsimg + ",if=ide,index=1",
                          "-vga", "none", "-device", "virtio-vga", "-display", "none", "-no-reboot", "-serial", "file:" + ser, "-monitor", "unix:" + mon + ",server,nowait"],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(100):
            if os.path.exists(mon): break
            time.sleep(0.1)
        s = socket.socket(socket.AF_UNIX); s.connect(mon); time.sleep(0.5)
        log = lambda: open(ser, errors="replace").read()
        def c(x, t=0.3):
            s.send((x + "\n").encode()); time.sleep(t)
        def shot(name):
            p = os.path.join(OUT, "gui%s_%s.ppm" % (tag, name))
            if os.path.exists(p): os.remove(p)
            c("screendump " + p, 1.5)
            d = open(p, "rb").read(); parts = d.split(b"\n", 3)
            w, h = map(int, parts[1].split()); px = parts[3]
            return lambda x, y: tuple(px[3 * (y * w + x): 3 * (y * w + x) + 3]), w, h
        for _ in range(500):
            if "[guid] ready" in log(): break
            time.sleep(0.2)
        time.sleep(1)
        actions(c, log, shot)
        return log()
    finally:
        q.kill(); q.wait()

def move(c, dx, dy):
    while dx != 0 or dy != 0:
        sx = max(-100, min(100, dx)); sy = max(-100, min(100, dy))
        c("mouse_move %d %d" % (sx, sy), 0.06); dx -= sx; dy -= sy
def goto(c, x, y):
    move(c, -3000, -3000)                    # the pointer stops at the corner of the screen
    move(c, x, y)
def click(c, b=1):
    c("mouse_button %d" % b, 0.1); c("mouse_button 0", 0.3)
DARK_FIELD, LIGHT_FIELD = (24, 26, 32), (248, 249, 252)

def first(c, log, shot):
    # the pointer starts at the middle of the screen: a right click on the bare desktop
    click(c, 2)
    at, w, h = shot("rclick")
    check(at(643, 420) == DARK_FIELD, "a right click on the desktop opens a menu (the menu's own colour %s at the pointer)" % (at(643, 420),))
    c("sendkey down"); c("sendkey ret", 1.0)
    check("[guid] open Terminal" in log(), "the desktop menu's first entry opens a Terminal")
    S = 2 if shot("probe")[1] >= 1200 else 1          # the desktop's automatic scale
    # a right click on the second icon of the dock (Notes): its menu's first entry opens it
    goto(c, 276 - 14 * S, 768)             # (the dock is centred: each program in it moves the icons half an icon width)
    click(c, 2)
    at, w, h = shot("iconmenu")
    check(at(280 - 14 * S, 740) in (DARK_FIELD, (85, 91, 107)), "a right click on a dock icon opens its menu (%s)" % (at(280 - 14 * S, 740),))
    c("sendkey down"); c("sendkey ret", 1.0)
    check("[guid] open Notes" in log(), "the dock menu's Open opens the program")
    # a right click on the title bar of the window in front (the Notes): the window menu; Maximize covers the screen
    goto(c, 800, 124)
    click(c, 2)
    at, w, h = shot("winmenu")
    check(at(803, 134) == DARK_FIELD, "a right click on a window's title bar opens the window menu (%s)" % (at(803, 134),))
    c("sendkey down"); c("sendkey ret", 1.0)
    at, w, h = shot("maximized")
    check(at(w - 40, h - 90) == (44, 48, 58), "Maximize makes the window cover the desktop (%s at the lower right)" % (at(w - 40, h - 80),))
    # Files from the Start menu; a right click on the empty part of its list: New folder
    goto(c, 30, 12)                                   # the logo at the left end of the menu bar opens the Start menu
    click(c, 1)
    c("sendkey down", 0.15); c("sendkey right", 0.3)               # Accessories > (Terminal)
    c("sendkey down", 0.15); c("sendkey ret", 1.5)                 # Files
    check("[guid] open Files" in log(), "Files opens from the Start menu's Accessories submenu")
    goto(c, 368, 444)
    click(c, 2)
    for _ in range(2): c("sendkey down", 0.15)          # New file, New folder
    c("sendkey ret", 1.5)
    check("[guid] created /home/user/New folder" in log(), "the Files list's menu creates a folder")
    def start_button():
        goto(c, 30, 12)
        click(c, 1)
    # the Recent submenu: the program just started is on top of it
    start_button()
    for _ in range(3): c("sendkey down", 0.15)                     # Accessories, System, Recent
    c("sendkey right", 0.3); c("sendkey ret", 1.5)
    check(log().count("[guid] open Files") == 2, "the Start menu's Recent submenu lists the last program and starts it again")
    # Search: type a name, Enter starts the first match
    start_button()
    for _ in range(4): c("sendkey down", 0.15)                     # ... Search...
    c("sendkey ret", 1.5)
    check("[guid] open Search" in log(), "Search opens from the Start menu")
    for ch in "paint": c("sendkey " + ch, 0.15)
    c("sendkey ret", 1.5)
    check("[guid] open Paint" in log(), "typing a name in Search and pressing Enter starts that program")
    # the Shell: a Linux program (dash) on a pseudo terminal in a window
    def wait_log(text, seconds):
        for _ in range(int(seconds * 5)):
            if text in log(): return True
            time.sleep(0.2)
        return False
    def screen():
        ms = re.findall(r"terminal 0 (\d+)x(\d+): ([^\n]*)", log())
        return ms[-1] if ms else None
    def wait_screen(sub, seconds):
        for _ in range(int(seconds * 5)):
            sc = screen()
            if sc and sub in sc[2]: return True
            time.sleep(0.2)
        return False
    start_button()
    c("sendkey down", 0.15); c("sendkey right", 0.3)
    for _ in range(8): c("sendkey down", 0.15)                     # Terminal ... Calculator ... Demo, Shell
    c("sendkey ret", 1.0)
    check(wait_log("Shell is pty 0", 90), "the Shell starts the Linux layer and a program on a pseudo terminal")
    check(wait_screen("sprint$", 60), "the Shell window shows dash's prompt (%s)" % ((screen() or ["", "", ""])[2][:60],))
    for ch in ("e", "c", "h", "o", "spc", "h", "i", "ret"): c("sendkey " + ch, 0.2)
    check(wait_screen("|hi|", 30), "typing a command in the Shell window runs it: the output is on the screen")
    sc = screen()
    for ch in ("s", "t", "t", "y", "spc", "s", "i", "z", "e", "ret"): c("sendkey " + ch, 0.2)
    check(sc is not None and wait_screen("|%s %s|" % (sc[1], sc[0]), 30), "stty size in the Shell reports the window's size, %s rows %s columns" % (sc[1] if sc else "?", sc[0] if sc else "?"))
    # the logo at the left end of the menu bar
    goto(c, 30, 12)
    click(c, 1)
    for _ in range(20):                      # (after the Shell the desktop can take a while to answer: look until the menu is there)
        at, w, h = shot("start")
        if at(3, 24 + 60) == DARK_FIELD: break
        time.sleep(0.5)
    check(at(3, 24 + 60) == DARK_FIELD, "the logo in the menu bar opens the Start menu below it (%s)" % (at(3, 84),))
    c("sendkey down", 0.15); c("sendkey down", 0.15); c("sendkey right", 0.3)    # System >
    c("sendkey down", 0.15); c("sendkey ret", 1.5)                               # (System), Settings
    check(wait_log("[guid] open Settings", 30), "Settings opens from the Start menu's System submenu")
    # the theme is a radio group: its selected item has a green dot (THEME.ok); the item below it is "Light": click there
    time.sleep(1)
    for _ in range(20):                      # (the window may still be drawn: look until the radio group is there)
        px = shot("settings")
        at, w, h = px
        S = 2 if w >= 1200 else 1                # the desktop's automatic scale
        dots = [(x, y) for y in range(100, h - 40) for x in range(100, w - 100) if at(x, y) == (76, 195, 138)]
        top = min(y for x, y in dots) if dots else 0
        dots = [(x, y) for x, y in dots if y < top + 12 * S]      # the first radio group (the theme); the size group is below it
        if len(dots) > 5: break
        time.sleep(0.5)
    check(len(dots) > 5, "the Settings window shows the theme radio group (%d dot pixels)" % len(dots))
    if dots:
        cx = sum(x for x, y in dots) // len(dots); cy = sum(y for x, y in dots) // len(dots)
        # the pointer is at the logo now: move it to the "Light" item
        goto(c, cx + 12, cy + 14 * S)
        click(c, 1)
    time.sleep(1)
    time.sleep(1)
    check('settingssaved:{"theme":"light"' in log().replace(" ", ""), "choosing Light saves the settings as JSON on the disk")

L1 = boot("1", first)
cat = tool("cat", "/etc/sprintos.json").stdout
check('"theme"' in cat and "light" in cat, "the host reads /etc/sprintos.json from the disk: %s" % cat.strip())

def second(c, log, shot):
    at, w, h = shot("after")
    # the menu bar is the panel colour: white in the light theme
    check(at(w // 2, 6) == (255, 255, 255), "the second boot loads the settings: the menu bar is light (%s)" % (at(w // 2, 6),))
# the settings file written on the host: light theme, UTC+9 and a 12-hour clock
open(os.path.join(tmp, "cfg.json"), "w").write('{"theme":"light","wallpaper":2,"scale":0,"tz":9,"h24":false}\n')
tool("rm", "/etc/sprintos.json"); tool("put", os.path.join(tmp, "cfg.json"), "/etc/sprintos.json")
L2 = boot("2", second)
check(re.search(r"clock face: \d{1,2}:\d\d (AM|PM) \(UTC\+9, 12-hour\)", L2) is not None, "the clock follows the settings (UTC offset and 12-hour face): %s" % (re.search(r"clock face: [^\n]*", L2) or [""])[0])
check('"tz":9' in L2.replace(" ", "") and '"h24":false' in L2.replace(" ", "") and '"wallpaper":2' in L2.replace(" ", ""), "the second boot loaded theme, wallpaper, UTC offset and clock face from the file")
check("clean" in tool("fsck").stdout, "fsck on the host: the volume is clean")
sys.exit(1 if fails else 0)
