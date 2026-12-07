# mediad: the media server. A user process that decodes audio and video (the `media` module: FFmpeg) so that the desktop never waits for a decoder, keeps time, sends the
# sound to audiod (the AC'97 card) and hands finished pictures to the desktop through shared memory.
#
# Protocol (messages, fields separated by TAB):
#   "open<TAB>path<TAB>max_w<TAB>max_h"   open and start playing -> "ok<TAB>out_w<TAB>out_h<TAB>duration_ms<TAB>has_audio<TAB>has_video<TAB>segment id<TAB>names" or "err<TAB>why"
#   "pause" / "resume" / "stop" / "seek<TAB>ms" / "quit"
# To the client that opened: "frame<TAB>slot<TAB>pts_ms" (the picture is slot `slot` of the segment: out_w * out_h words B, G, R, 0) when a picture is due,
# "pos<TAB>ms" about four times a second, "end" when the file is played. One file at a time.
import io
import ipc
import psys
import fsclient
import typed
import media

const AUDIO_SLOT = 65536
const AUDIO_RING = 786432
const VIDEO_SLOTS = 8
const VQ_MAX = 5
const AQ_MAX = 24

func log(t):
    print("[mediad] " .. t)
    io.flush()

let fs = nil
let audio = nil
let st = nil                 # the open file: see open_file()
let client = 0
let running = true

func audio_pid():
    if audio == nil:
        audio = ipc.lookup("audio")
    return audio

func close_file():
    if st != nil:
        media.close(st.h)
        if st.vseg != nil:
            ipc.shm_close(st.vseg[1])
        if st.aseg != nil:
            ipc.shm_close(st.aseg[1])
        st = nil

func open_file(path, mw, mh):
    close_file()
    if fs == nil:
        fs = fsclient.connect(3000)
    let data = fs.read_bytes(path)
    let h = media.open(data, mw, mh)
    let info = media.info(h)
    st = {h: h, info: info, vseg: nil, aseg: nil, vq: [], aq: [], aoff: 0, vslot: 0, eof: false, paused: false, t0: psys.ms(), sent: 0, acked: true, primed: false, ended: false,
          last_pos: 0, base_pts: -1, pause_at: 0, path: path}
    if info[9] == 1:
        st.vseg = ipc.shm_create(info[7] * info[8] * 4 * VIDEO_SLOTS)
    if info[4] == 1 and audio_pid() != nil:
        st.aseg = ipc.shm_create(AUDIO_RING)
    log("playing " .. path .. " " .. media.names(h))
    return media.names(h)

# where playback is, in ms of the file
func clock():
    return (st.pause_at if st.paused else psys.ms()) - st.t0

func decode(budget_ms):
    let t_end = psys.ms() + budget_ms
    while psys.ms() < t_end and not st.eof:
        if len(st.aq) >= AQ_MAX or len(st.vq) >= VQ_MAX:
            break
        let vaddr = 0
        if st.vseg != nil:
            vaddr = st.vseg[1] + st.info[7] * st.info[8] * 4 * st.vslot
        let aaddr = 0
        if st.aseg != nil:
            aaddr = st.aseg[1] + st.aoff
        let r = media.next(st.h, vaddr, aaddr)
        if r[0] == 0:
            st.eof = true
        elif r[0] == 1:
            if st.vseg != nil:
                st.vq.append({slot: st.vslot, pts: r[1]})
                st.vslot = (st.vslot + 1) % VIDEO_SLOTS
        elif r[0] == 2:
            if st.aseg != nil:
                if st.base_pts < 0:
                    st.base_pts = r[1]
                st.aq.append({off: st.aoff, bytes: r[2]})
                st.aoff += r[2]
                if st.aoff + AUDIO_SLOT > AUDIO_RING:
                    st.aoff = 0

func step():
    if st == nil:
        return nil
    if not st.paused:
        decode(12)
    let srv = audio_pid()
    # sound: blocks that follow each other in the ring go to audiod in one message, the next when it has queued the last one
    if not st.primed and st.aseg != nil:
        let have = 0
        for b in st.aq:
            have += b.bytes
        if have >= 57600 or st.eof or len(st.vq) >= VQ_MAX:
            st.primed = true
    if srv != nil and st.aseg != nil and st.acked and st.primed and len(st.aq) > 0 and not st.paused:
        let blk = st.aq[0]
        st.aq.remove_at(0)
        let total = blk.bytes
        while len(st.aq) > 0 and st.aq[0].off == blk.off + total:
            total += st.aq[0].bytes
            st.aq.remove_at(0)
        if st.sent == 0 and st.base_pts >= 0:
            st.t0 = psys.ms() - st.base_pts          # pictures and sound begin together
        ipc.send(srv, "pcm\t" .. to_string(st.aseg[0]) .. "\t" .. to_string(blk.off) .. "\t" .. to_string(total))
        st.acked = false
        st.sent += total
    if st.paused:
        return nil
    let now = clock()
    if st.aseg == nil or st.sent > 0 or st.eof:
        while len(st.vq) > 0 and st.vq[0].pts <= now:
            let f = st.vq[0]
            st.vq.remove_at(0)
            if len(st.vq) > 0 and st.vq[0].pts <= now:
                continue                                  # late: the newer picture will do
            ipc.send(client, "frame\t" .. to_string(f.slot) .. "\t" .. to_string(f.pts))
    if psys.ms() - st.last_pos >= 250:
        st.last_pos = psys.ms()
        ipc.send(client, "pos\t" .. to_string(imax(0, now)))
    if st.eof and len(st.aq) == 0 and len(st.vq) == 0 and st.acked and not st.ended:
        st.ended = true
        ipc.send(client, "end")
        log("finished " .. st.path)

func imax(a, b):
    return a if a > b else b

# how long the loop may sleep: until the next picture is due, or a little when there is more to decode
func wait_ms():
    if st == nil or st.paused or st.ended:
        return 0                                           # nothing to do until a message comes
    if not st.eof and (len(st.aq) < AQ_MAX and len(st.vq) < VQ_MAX):
        return 1
    if len(st.vq) > 0 and (st.aseg == nil or st.sent > 0 or st.eof):
        return imax(1, st.vq[0].pts - clock())
    return 10

ipc.register("media")
log("ready")
while running:
    io.flush()
    let m = ipc.recv_from(true, wait_ms())
    if m != nil:
        let src = m[0]
        let q = m[1].split("\t")
        if src == audio and audio != nil:
            if q[0] == "ok" and st != nil:
                st.acked = true
        elif q[0] == "open":
            try:
                client = src
                let names = open_file(q[1], to_int(q[2]), to_int(q[3]))
                ipc.send(src, "ok\t" .. to_string(st.info[7]) .. "\t" .. to_string(st.info[8]) .. "\t" .. to_string(st.info[0]) .. "\t" .. to_string(st.info[4]) .. "\t" .. to_string(st.info[9]) .. "\t" .. to_string(st.vseg[0] if st.vseg != nil else 0) .. "\t" .. names)
            catch e:
                close_file()
                ipc.send(src, "err\t" .. e.message)
        elif q[0] == "pause" and st != nil and not st.paused:
            st.paused = true
            st.pause_at = psys.ms()
        elif q[0] == "resume" and st != nil and st.paused:
            st.t0 += psys.ms() - st.pause_at
            st.paused = false
        elif q[0] == "seek" and st != nil:
            media.seek(st.h, to_int(q[1]))
            st.aq = []
            st.vq = []
            st.eof = false
            st.ended = false
            st.primed = false
            st.sent = 0
            st.acked = true
            st.base_pts = -1
            st.t0 = psys.ms() - to_int(q[1])
        elif q[0] == "stop":
            close_file()
        elif q[0] == "quit":
            close_file()
            ipc.send(src, "ok")
            running = false
    step()
log("bye")
