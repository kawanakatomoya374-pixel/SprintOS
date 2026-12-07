# mediatest: decodes /clip.mp4 from the disk with the `media` module (FFmpeg) and prints what it found: the format, the number of video frames and audio samples, the checksum of the
# first video frame (the QEMU test os-media-test compares these numbers with what the host's ffmpeg decodes).
import psys as sys
import fsclient
import typed
import media

func say(s):
    print("[mediatest] " .. s)

let srv = sys.spawn("fsd")
let fs = fsclient.connect()
let data = fs.read_bytes("/clip.mp4")
say("file " .. to_string(len(data)) .. " bytes")
let h = media.open(data, 640, 360)
let info = media.info(h)
say("names " .. media.names(h))
say("info " .. info.map(v => to_string(v)).join(" "))
let vbuf = typed.u8(info[7] * info[8] * 4)
let abuf = typed.u8(65536)
let frames = 0
let abytes = 0
let first = 0
let t0 = sys.ms()
while true:
    let r = media.next(h, vbuf, abuf)
    if r[0] == 0:
        break
    if r[0] == 1:
        if frames == 0:
            let sr = 0
            let sg = 0
            let sb = 0
            for i in range(r[2] // 4):
                sr += vbuf[4 * i]
                sg += vbuf[4 * i + 1]
                sb += vbuf[4 * i + 2]
            first = to_string(sr) .. "/" .. to_string(sg) .. "/" .. to_string(sb)
        frames += 1
    else:
        abytes += r[2]
say("video frames " .. to_string(frames) .. " first-frame-RGB-sums " .. to_string(first) .. " audio-bytes " .. to_string(abytes) .. " in " .. to_string(sys.ms() - t0) .. " ms")
media.close(h)
say("done")
sys.exit(0)
