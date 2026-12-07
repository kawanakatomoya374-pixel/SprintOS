#!/usr/bin/env python3
"""The `media` module (FFmpeg built into the user processes). Boot a SprintOS image (init=mediatest) on QEMU with a disk that holds /clip.mp4 (MPEG-4 video + AAC audio): the test program
decodes it and prints the number of video frames, the audio length and the colour sums of the first picture; the host's ffmpeg decodes the same file and the numbers must agree."""
import os, subprocess, sys, time
IMG = sys.argv[1]
OUT = os.path.join(os.path.dirname(IMG), "shots")
os.makedirs(OUT, exist_ok=True)
ser, fsimg, clip = os.path.join(OUT, "media.log"), os.path.join(OUT, "media.img"), os.path.join(OUT, "clip.mp4")
SP = os.path.join(os.path.dirname(os.path.dirname(IMG)), "sprint")
fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=10:duration=2", "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
                "-c:v", "mpeg4", "-q:v", "5", "-c:a", "aac", "-shortest", clip], check=True)
if os.path.exists(fsimg): os.remove(fsimg)
def tool(*a):
    return subprocess.run([SP, "run", "--max-heap", "1000000000", "--allow-read=" + OUT, "--allow-write=" + OUT, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
tool("mkfs", "8"); tool("put", clip, "/clip.mp4")
if os.path.exists(ser): os.remove(ser)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "512", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-drive", "format=raw,file=" + fsimg + ",if=ide,index=1",
                      "-display", "none", "-no-reboot", "-serial", "file:" + ser], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    log = lambda: open(ser, errors="replace").read() if os.path.exists(ser) else ""
    for _ in range(600):
        if "[mediatest] done" in log() or "rror" in log(): break
        time.sleep(0.2)
finally:
    q.terminate()
    try: q.wait(10)
    except Exception: q.kill()
L = log()
for l in L.splitlines():
    if "[mediatest]" in l: print("  ", l)
import re
m = re.search(r"video frames (\d+) first-frame-RGB-sums (\d+)/(\d+)/(\d+) audio-bytes (\d+)", L)
check(m is not None, "mediatest decoded the clip")
if m:
    frames, r, g, b, abytes = map(int, m.groups())
    probe = subprocess.run(["ffprobe", "-v", "error", "-count_frames", "-select_streams", "v:0", "-show_entries", "stream=nb_read_frames", "-of", "csv=p=0", clip], capture_output=True, text=True).stdout.strip()
    check(frames == int(probe), "the number of video frames (%d) is the host's (%s)" % (frames, probe))
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", clip, "-f", "rawvideo", "-pix_fmt", "rgba", "-frames:v", "1", "-"], capture_output=True).stdout
    hr = sum(raw[0::4]); hg = sum(raw[1::4]); hb = sum(raw[2::4])
    near = lambda a, b: abs(a - b) <= 0.01 * max(a, b, 1)
    check(near(r, hr) and near(g, hg) and near(b, hb), "the first picture's colour sums (%d/%d/%d) match the host's (%d/%d/%d) within 1%%" % (r, g, b, hr, hg, hb))
    araw = subprocess.run(["ffmpeg", "-v", "error", "-i", clip, "-f", "s16le", "-ac", "2", "-ar", "48000", "-"], capture_output=True).stdout
    check(abs(abytes - len(araw)) <= 8192, "the audio is %d bytes (the host's ffmpeg gets %d)" % (abytes, len(araw)))
sys.exit(1 if fails else 0)
