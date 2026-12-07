# audiotest: starts the sound server and plays one second of a 440 Hz tone, then a second of a 880 Hz tone, through it (the QEMU test os-audio-test runs this as the init
# program and reads the wav file QEMU's audio backend wrote).
import psys as sys
import ipc
import io
import math
import typed

func say(s):
    print("[audiotest] " .. s)
    io.flush()

let audiod = sys.spawn("audiod")
let pid = nil
for i in range(200):
    pid = ipc.lookup("audio")
    if pid != nil:
        break
    sys.sleep_ms(10)
ipc.send(pid, "info")
let r = ipc.recv().split("\t")
if r[0] != "ok":
    say("no sound: " .. r.join(" "))
    ipc.send(pid, "quit")
    sys.wait(audiod)
    sys.exit(1)
let rate = to_int(r[1])
let frames = rate                      # one second per tone
let seg = ipc.shm_create(frames * 4)
let samples = []
let total = 0
for tone in [440, 880]:
    let buf = typed.u8(frames * 4)
    for i in range(frames):
        let v = to_int(math.sin(6.283185307179586 * tone * i / rate) * 12000)
        let u = v & 0xFFFF
        buf[4 * i] = u & 255
        buf[4 * i + 1] = u >> 8
        buf[4 * i + 2] = u & 255
        buf[4 * i + 3] = u >> 8
    ipc.shm_put(seg[1], 0, buf)
    ipc.send(pid, "pcm\t" .. to_string(seg[0]) .. "\t0\t" .. to_string(frames * 4))
    let a = ipc.recv()
    total += frames * 4
say("queued " .. to_string(total) .. " bytes")
sys.sleep_ms(1500)
ipc.send(pid, "pos")
say("played " .. ipc.recv())
say("done")
ipc.send(pid, "quit")
sys.wait(audiod)
