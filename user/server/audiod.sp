# audiod: the sound server. A user process that owns the AC'97 controller (os/drivers/ac97.sp: PCM out, 48000 Hz, 16 bit, stereo), works from its interrupt and
# takes PCM from clients through shared memory.
#
# Protocol (messages, fields separated by TAB):
#   "info"                          -> "ok<TAB>48000<TAB>2<TAB>16"  or "err<TAB>why"  (the one format the device plays: clients convert to it)
#   "pcm<TAB>seg<TAB>off<TAB>n"     play n bytes at offset off of the shared segment seg; the answer "ok" comes when all of them are queued for the DMA
#                                   (so a client that sends its next block after each answer keeps the device fed without ever running far ahead)
#   "volume<TAB>0..100<TAB>1|0"     the volume and whether it is muted (answer "done")
#   "pos"                           -> "ok<TAB>bytes played so far" (what a video player keeps its pictures in step with)
#   "quit"
import io
import ipc
import psys
import uio
import ac97

func log(t):
    print("[audiod] " .. t)
    io.flush()

let dev = ac97.AC97()
let problem = dev.open()
let irq_gsi = -1
if problem != nil:
    log("no sound: " .. problem)
else:
    let line = dev.irq_line()
    for g in [line, 16, 17, 18, 19]:
        try:
            irq_gsi = ipc.irq_register(g, true)
            if irq_gsi >= 0:
                break
        catch e:
            log("interrupt " .. to_string(g) .. ": " .. e.message)
    log("AC'97 ready, interrupt " .. to_string(irq_gsi))
ipc.register("audio")

let segs = {}           # id -> [address, size]
let pending = []        # [address, bytes left, client]

func seg_of(id):
    if not (id in segs):
        let s = ipc.shm_open(id)
        segs[id] = [s[0], s[1]]
    return segs[id]

# queue what the controller has room for; clients whose block is in answer "ok"
func pump():
    while len(pending) > 0:
        let p = pending[0]
        let took = dev.queue(p[0], p[1])
        p[0] += took
        p[1] -= took
        if p[1] > 0:
            return nil                   # no room: the next interrupt (a buffer played) comes back here
        ipc.send(p[2], "ok")
        pending.remove_at(0)

let running = true
while running:
    io.flush()
    let m = ipc.recv_from()
    let src = m[0]
    let q = m[1].split("\t")
    if src == 0:
        dev.irq()
        ipc.irq_ack(to_int(q[1]))
        pump()
    elif q[0] == "info":
        if problem != nil:
            ipc.send(src, "err\t" .. problem)
        else:
            ipc.send(src, "ok\t48000\t2\t16")
    elif q[0] == "pcm":
        if problem != nil:
            ipc.send(src, "err\t" .. problem)
        else:
            let s = seg_of(to_int(q[1]))
            let off = to_int(q[2])
            let n = to_int(q[3])
            if off < 0 or n < 0 or off + n > s[1]:
                ipc.send(src, "err\tout of the segment")
            else:
                pending.append([s[0] + off, n, src])
                pump()
    elif q[0] == "volume":                     # volume<TAB>0..100<TAB>1 when muted
        if problem == nil:
            dev.set_volume(to_int(q[1]), len(q) > 2 and q[2] == "1")
        ipc.send(src, "done")
    elif q[0] == "pos":
        ipc.send(src, "ok\t" .. to_string(dev.played() if problem == nil else 0))
    elif q[0] == "quit":
        ipc.send(src, "ok")
        running = false
log("bye")
