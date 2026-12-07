#!/usr/bin/env python3
"""The sound server. Boot a SprintOS image (init=audiotest) on QEMU with an AC'97 card and the wav audio backend: audiod (ring 3) finds the card on the PCI bus,
sets up the buffer list in DMA memory and plays what audiotest sends (one second of 440 Hz, one of 880 Hz) from the card's interrupt. The test reads the wav file
QEMU wrote and checks the length and the pitch of each second (by counting zero crossings)."""
import os, subprocess, sys, time, wave, struct
IMG = sys.argv[1]
OUT = os.path.join(os.path.dirname(IMG), "shots")
os.makedirs(OUT, exist_ok=True)
ser, wav = os.path.join(OUT, "audio.log"), os.path.join(OUT, "audio.wav")
for f in (ser, wav):
    if os.path.exists(f): os.remove(f)
fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what)
    if not c: fails.append(what)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "256", "-smp", "2", "-drive", "format=raw,file=" + IMG, "-display", "none", "-no-reboot", "-serial", "file:" + ser,
                      "-audiodev", "wav,id=snd0,path=" + wav, "-device", "AC97,audiodev=snd0"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    log = lambda: open(ser, errors="replace").read() if os.path.exists(ser) else ""
    for _ in range(400):
        if "[audiotest] done" in log() or "no sound" in log(): break
        time.sleep(0.2)
    time.sleep(1)
finally:
    q.terminate()
    try: q.wait(10)
    except Exception: q.kill()
L = log()
check("[audiod] AC'97 ready" in L, "audiod (a user process) found the AC'97 card, reset the codec and set up the buffer list")
check("[audiotest] done" in L, "audiotest played both tones (queued all bytes, asked for the position)")
ok = os.path.exists(wav) and os.path.getsize(wav) > 44
check(ok, "QEMU's wav backend wrote a file")
if ok:
    w = wave.open(wav)
    rate, ch, n = w.getframerate(), w.getnchannels(), w.getnframes()
    d = struct.unpack("<%dh" % (n * ch), w.readframes(n))
    left = d[0::ch]
    print("   wav: %d Hz, %d channels, %d frames" % (rate, ch, n))
    def crossings(a):
        return sum(1 for i in range(1, len(a)) if (a[i - 1] < 0) != (a[i] < 0))
    # find the first loud sample, then look at the next two seconds
    start = next((i for i, v in enumerate(left) if abs(v) > 3000), None)
    check(start is not None, "the file holds sound")
    if start is not None:
        s1 = left[start + rate // 10: start + rate - rate // 10]
        s2 = left[start + rate + rate // 10: start + 2 * rate - rate // 10]
        f1 = crossings(s1) / 2 / (len(s1) / rate)
        f2 = crossings(s2) / 2 / (len(s2) / rate)
        print("   pitch of the first second: %.0f Hz, of the second: %.0f Hz" % (f1, f2))
        check(abs(f1 - 440) < 15, "the first second is 440 Hz")
        check(abs(f2 - 880) < 30, "the second second is 880 Hz")
sys.exit(1 if fails else 0)
