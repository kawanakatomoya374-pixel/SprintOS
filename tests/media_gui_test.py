#!/usr/bin/env python3
"""The desktop's media windows. Boots the desktop (sprintos.img) on QEMU with a disk holding pictures and a clip, opens a window through the `autostart` / `open` settings and looks at what
the screen shows: the image viewer with a JPEG, a WebP, a PNG; the video player with an MPEG-4 + AAC clip, whose sound goes through audiod and the AC'97 card into a wav file (a 440 Hz tone)."""
import json, os, socket, subprocess, sys, time, wave, struct
from PIL import Image
IMG = sys.argv[1]
OUT = os.path.join(os.path.dirname(IMG), "shots")
os.makedirs(OUT, exist_ok=True)
SP = os.path.join(os.path.dirname(os.path.dirname(IMG)), "sprint")
fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
def run(*a, **k): return subprocess.run(list(a), check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, **k)
# the media files
pic = Image.new("RGB", (300, 200))
px = pic.load()
for x in range(300):
    for y in range(200): px[x, y] = (x % 256, y % 256, (x + y) % 256)
pic.save(OUT + "/a.jpg", quality=90); pic.save(OUT + "/a.png"); pic.save(OUT + "/a.webp", quality=85)
run("ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=3", "-f", "lavfi", "-i", "sine=frequency=440:duration=3",
    "-c:v", "mpeg4", "-q:v", "5", "-c:a", "aac", "-shortest", OUT + "/clip.mp4")
def tool(fsimg, *a):
    return subprocess.run([SP, "run", "--max-heap", "1000000000", "--allow-read=" + OUT, "--allow-write=" + OUT, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
def session(name, autostart, open_path, wait_for, audio=False, settle=2.0):
    fsimg = OUT + "/mg_%s.img" % name
    if os.path.exists(fsimg): os.remove(fsimg)
    tool(fsimg, "mkfs", "8")
    for f in ("a.jpg", "a.png", "a.webp", "clip.mp4"): tool(fsimg, "put", OUT + "/" + f, "/" + f)
    tool(fsimg, "mkdir", "/etc")
    open(OUT + "/mg.json", "w").write(json.dumps({"debug": True, "autostart": autostart, "open": open_path}))
    tool(fsimg, "put", OUT + "/mg.json", "/etc/sprintos.json")
    ser, mon, shot, wav = OUT + "/mg_%s.log" % name, OUT + "/mg_%s.sock" % name, OUT + "/mg_%s.ppm" % name, OUT + "/mg_%s.wav" % name
    for f in (ser, mon, shot, wav):
        if os.path.exists(f): os.remove(f)
    args = ["qemu-system-x86_64", "-m", "768", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-drive", "format=raw,file=" + fsimg + ",if=ide,index=1",
            "-vga", "none", "-device", "virtio-vga", "-display", "none", "-no-reboot", "-serial", "file:" + ser, "-monitor", "unix:" + mon + ",server,nowait"]
    if audio: args += ["-audiodev", "wav,id=snd0,path=" + wav, "-device", "AC97,audiodev=snd0"]
    q = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        time.sleep(2); s = socket.socket(socket.AF_UNIX); s.connect(mon)
        log = lambda: open(ser, errors="replace").read() if os.path.exists(ser) else ""
        t0 = time.time()
        while wait_for not in log() and time.time() - t0 < 90: time.sleep(0.5)
        time.sleep(settle)
        s.send(("screendump " + shot + "\n").encode()); time.sleep(2)
    finally:
        q.terminate()
        try: q.wait(10)
        except Exception: q.kill()
    L = log()
    img = Image.open(shot).convert("RGB") if os.path.exists(shot) else None
    return L, img, wav
def colourful(img, box):
    c = img.crop(box).resize((32, 32)).getcolors(1024)
    return len(c) if c else 99
# 1. the image viewer: JPEG, WebP (FFmpeg) and PNG (Sprint's decoder)
for name, path in (("jpg", "/a.jpg"), ("webp", "/a.webp"), ("png", "/a.png")):
    L, img, _ = session(name, "Images", path, "media: image " + path)
    check("media: image " + path in L, "the image viewer showed %s (%s)" % (path, [l for l in L.splitlines() if "media: image" in l][:1]))
    if img: check(colourful(img, (460, 120, 820, 420)) > 50, "the picture area of the window holds a colourful picture (%s)" % name)
# 2. the video player with sound
L, img, wav = session("video", "Video", "/clip.mp4", "media: playing /clip.mp4", audio=True, settle=6.0)
check("media: playing /clip.mp4" in L, "the video player opened the clip")
if img: check(colourful(img, (460, 120, 820, 420)) > 30, "the video area shows a picture (not black)")
time.sleep(0)
ok = os.path.exists(wav) and os.path.getsize(wav) > 44
check(ok, "the sound card wrote a wav file")
if ok:
    w = wave.open(wav); n = w.getnframes(); ch = w.getnchannels(); rate = w.getframerate()
    d = struct.unpack("<%dh" % (n * ch), w.readframes(n))[0::ch]
    start = next((i for i, v in enumerate(d) if abs(v) > 500), None)
    check(start is not None, "the file holds sound")
    if start is not None:
        seg = d[start + rate // 10: start + rate // 2]
        cross = sum(1 for i in range(1, len(seg)) if (seg[i - 1] < 0) != (seg[i] < 0))
        f = cross / 2 / (len(seg) / rate)
        print("   pitch %.0f Hz" % f)
        check(abs(f - 440) < 20, "the sound is the clip's 440 Hz tone")
sys.exit(1 if fails else 0)
