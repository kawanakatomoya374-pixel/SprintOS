# mediaui: the image viewer, the audio player and the video player of the desktop (guid). Pictures of JPEG / WebP / anything FFmpeg knows come from the `media` module, PNG / BMP / GIF
# from the image decoders written in Sprint (stdlib/image.sp), WAV from stdlib/wav.sp; sound goes to audiod (the AC'97 driver) as 48 kHz stereo blocks in shared memory, and the
# video player keeps its pictures in step with the sound by asking audiod how much has been played.
#
#   let ui = mediaui.install({desk: desk, log: log, place: place, disk: disk_conn})
#   ui.open_image(ic), ui.open_audio(ic), ui.open_video(ic)           window openers (the desktop's icons)
#   ui.mediad_message(text), ui.media_server()                        what mediad sent (guid's main loop passes it on)
import gui
import gfx
import ipc
import media
import image
import psys
import typed

const AUDIO_SLOT = 65536
const AUDIO_RING = 786432            # bytes of the sound ring: decoded blocks follow each other in it, so several can go to audiod in one message
const VIDEO_SLOTS = 8
const BYTES_PER_MS = 192            # 48000 Hz * 2 channels * 2 bytes

func lower(s):
    return s.lower()

func ext_of(name):
    let i = -1
    let k = 0
    for c in name.codepoints():
        if c == 46:
            i = k
        k += 1
    return name.slice(i + 1, len(name)).lower() if i >= 0 else ""

func has_ext(name, exts):
    return exts.contains(ext_of(name))

func imin(a, b):
    return a if a < b else b

func fit(w, h, mw, mh):
    let sc = 1.0
    if w > mw:
        sc = mw / w
    if h * sc > mh:
        sc = mh / h
    return [imax_(2, to_int(w * sc)), imax_(2, to_int(h * sc))]

func imax_(a, b):
    return a if a > b else b

# a canvas holding w x h pixels that are B, G, R, 0 in a typed.u8 (what swscale writes) or already in a shared segment at `va`
func canvas_from_bgr0(buf, w, h):
    let c = gfx.canvas(w, h, 0)
    let seg = ipc.shm_create(w * h * 4)
    ipc.shm_put(seg[1], 0, buf)
    ipc.shm_to_canvas(seg[1], c)
    ipc.shm_close(seg[1])
    return c

export func install(ctx):
    let desk = ctx.desk
    let log = ctx.log
    let ui = {}

    # ---- a list of the files of the disk (folders to walk into, files of the kinds the window wants) ----
    func browser(exts, on_file, rows):
        let st = {cwd: "/"}
        let list = gui.listbox([], nil, rows)
        let where = gui.label("/")
        func refresh():
            let items = []
            if st.cwd != "/":
                items.append("..")
            let names = []
            try:
                for e in ctx.disk().listdir(st.cwd):
                    if e.kind == "d" or e.kind == "dir":
                        names.append("/" .. e.name)
                    elif has_ext(e.name, exts):
                        names.append(e.name)
            catch e:
                log("media: cannot list " .. st.cwd .. ": " .. e.message)
            names.sort((x, y) => x < y)
            for n in names:
                items.append(n.slice(1, len(n)) .. "/" if n.starts_with("/") else n)
            list.items = items
            list.selected = -1
            list.top = 0
            list.dirty()
            where.set_text(st.cwd)
        func pick(l):
            if l.selected < 0:
                return nil
            let name = l.items[l.selected]
            if name == "..":
                let parts = st.cwd.split("/")
                parts.remove_at(len(parts) - 1)
                st.cwd = parts.join("/")
                if st.cwd == "":
                    st.cwd = "/"
                refresh()
            elif name.ends_with("/"):
                st.cwd = (st.cwd if st.cwd == "/" else st.cwd .. "/") .. name.slice(0, len(name) - 1)
                refresh()
            else:
                on_file((st.cwd if st.cwd == "/" else st.cwd .. "/") .. name)
        list.on_select = pick
        refresh()
        return {list: list, where: where, refresh: refresh}

    # ---- the image viewer ----
    func open_image(ic = nil):
        let p = ctx.place()
        const FW = 360
        const FH = 300
        let view = gui.ImageView(gfx.canvas(FW, FH, 0x202020), 1)
        let info = gui.label("Pick a picture (JPEG, PNG, WebP, GIF, BMP ...)", 1, 0)
        let st = {frames: nil, idx: 0, due: 0, timer: false}
        func tick(a):
            if st.frames != nil and len(st.frames) > 1 and view.app != nil and psys.ms() >= st.due:
                st.idx = (st.idx + 1) % len(st.frames)
                let f = st.frames[st.idx]
                view.set_image(f.canvas)
                view.dirty()
                st.due = psys.ms() + (f.delay_ms if f.delay_ms > 0 else 100)
        func show_path(path):
            let t0 = psys.ms()
            let data = ctx.disk().read_bytes(path)
            let ext = ext_of(path)
            let frames = []
            let w = 0
            let h = 0
            try:
                if ext == "png" or ext == "bmp" or ext == "gif":
                    let im = image.decode(data)
                    w = im.width
                    h = im.height
                    let box = fit(w, h, FW, FH)
                    let src_frames = im.frames if "frames" in im else [{rgba: im.rgba, delay_ms: 0}]
                    for f in src_frames:
                        let out = typed.u8(box[0] * box[1] * 4)
                        media.scale(f.rgba, w, h, out, box[0], box[1])
                        frames.append({canvas: canvas_from_bgr0(out, box[0], box[1]), delay_ms: f.delay_ms})
                else:
                    let m = media.open(data, FW, FH)
                    let mi = media.info(m)
                    w = mi[1]
                    h = mi[2]
                    let seg = ipc.shm_create(mi[7] * mi[8] * 4)
                    let got = false
                    let tries = 0
                    while not got and tries < 200:
                        let r = media.next(m, seg[1], seg[1])
                        tries += 1
                        if r[0] == 1:
                            let c = gfx.canvas(mi[7], mi[8], 0)
                            ipc.shm_to_canvas(seg[1], c)
                            frames.append({canvas: c, delay_ms: 0})
                            got = true
                        elif r[0] == 0:
                            break
                    ipc.shm_close(seg[1])
                    media.close(m)
            catch e:
                info.set_text("Cannot show " .. path .. ": " .. e.message)
                log("media: cannot show " .. path .. ": " .. e.message)
                return nil
            if len(frames) == 0:
                info.set_text("Nothing to show in " .. path)
                return nil
            if len(frames) > 1 and not st.timer:
                st.timer = true
                desk.every(20, tick)                  # (only an animation needs the 50 ticks a second)
            st.frames = frames
            st.idx = 0
            st.due = psys.ms() + frames[0].delay_ms
            view.set_image(frames[0].canvas)
            view.dirty()
            info.set_text(path .. "  " .. to_string(w) .. "x" .. to_string(h) .. ("  " .. to_string(len(frames)) .. " frames" if len(frames) > 1 else "") .. "  " .. to_string(psys.ms() - t0) .. " ms")
            log("media: image " .. path .. " " .. to_string(w) .. "x" .. to_string(h))
        let b = browser(["png", "jpg", "jpeg", "bmp", "gif", "webp", "tif", "tiff", "ico"], show_path, 14)
        let left = gui.column([b.where, b.list], 4, 4)
        desk.open_window("Image viewer", p[0], p[1], 600, 360, gui.row([left, gui.column([view, info], 4, 4)], 4, 6))
        log("open Image viewer")
        let first = ctx.autoopen()
        if first != "":
            show_path(first)

    # ---- the player (audio and video): a window that talks to mediad, the media server (it decodes, keeps time and plays the sound; here only a picture is copied per frame) ----
    let media_pid = nil
    let active = nil              # the player that opened the file mediad is playing now
    func media_server():
        if media_pid == nil:
            media_pid = ipc.lookup("media")
        return media_pid
    # what mediad sends: the answer to "open", "frame", "pos", "end"
    func mediad_message(text):
        let pl = active
        if pl == nil:
            return nil
        let q = text.split("\t")
        if q[0] == "ok":
            pl.out_w = to_int(q[1])
            pl.out_h = to_int(q[2])
            pl.duration = to_int(q[3])
            if to_int(q[6]) != 0:
                pl.segid = to_int(q[6])
                pl.seg = ipc.shm_open(pl.segid)
                pl.canvas = gfx.canvas(pl.out_w, pl.out_h, 0)
                if pl.gpu_view:
                    ctx.video_size(pl.view, pl.out_w, pl.out_h)
            pl.playing = true
            pl.status.set_text(pl.path .. "  " .. q[7])
            log("media: playing " .. pl.path .. " " .. q[7])
        elif q[0] == "err":
            pl.status.set_text("Cannot play " .. pl.path .. ": " .. q[1])
            log("media: cannot play " .. pl.path .. ": " .. q[1])
        elif q[0] == "frame":
            if pl.seg != nil and pl.view != nil and pl.gpu_view:
                ctx.video_frame(pl.view, pl.segid, to_int(q[1]) * pl.out_w * pl.out_h * 4)
            elif pl.seg != nil and pl.view != nil:
                ipc.shm_to_canvas(pl.seg[0], pl.canvas, to_int(q[1]) * pl.out_w * pl.out_h * 4)
                pl.view.set_image(pl.canvas)
                pl.view.dirty()
        elif q[0] == "pos":
            if pl.duration > 0:
                pl.bar.set_value(imin(1000, to_int(q[1]) * 1000 // pl.duration))
        elif q[0] == "end":
            pl.playing = false
            pl.status.set_text(pl.path .. "  (finished)")
            log("media: finished " .. pl.path)
    ui.mediad_message = mediad_message
    ui.media_server = media_server

    func open_player(title, video):
        let p = ctx.place()
        const VW = 400
        const VH = 225
        let pl = {playing: false, seg: nil, canvas: nil, out_w: 0, out_h: 0, duration: 0, path: "", status: gui.label("Pick a file", 1, 0), bar: gui.progress(0, 1000), view: nil, paused: false}
        pl.view = nil
        pl.gpu_view = false
        pl.segid = 0
        if video:
            pl.view = ctx.video_view(VW, VH) if "video_view" in ctx else nil
            pl.gpu_view = pl.view != nil
            if pl.view == nil:
                pl.view = gui.ImageView(gfx.canvas(VW, VH, 0x000000), 1)
        func send(line):
            let srv = media_server()
            if srv != nil:
                ipc.send(srv, line)
        func start(path):
            if media_server() == nil:
                pl.status.set_text("No media server")
                return nil
            active = pl
            pl.path = path
            pl.seg = nil
            pl.paused = false
            send("open\t" .. path .. "\t" .. to_string(VW) .. "\t" .. to_string(VH))
        func toggle(w):
            if active != pl or not pl.playing:
                return nil
            pl.paused = not pl.paused
            send("pause" if pl.paused else "resume")
        func rewind(w):
            if active == pl:
                send("seek\t0")
                pl.paused = false
                send("resume")
                pl.playing = true
        func stop_play(w):
            if active == pl:
                send("stop")
                pl.playing = false
        let kinds = ["mp4", "mkv", "webm", "avi", "mov", "m4v", "flv", "mpg", "mpeg", "ts", "wmv", "ogv", "gif"] if video else ["mp3", "wav", "ogg", "oga", "opus", "flac", "m4a", "aac", "wma", "aiff", "mp2", "ac3"]
        let b = browser(kinds, start, 12)
        let controls = gui.row([gui.button("Play / Pause", toggle), gui.button("Restart", rewind), gui.button("Stop", stop_play)], 4, 2)
        let kids = []
        if video:
            kids.append(pl.view)
        kids.append(pl.bar)
        kids.append(controls)
        kids.append(pl.status)
        let left = gui.column([b.where, b.list], 4, 4)
        desk.open_window(title, p[0], p[1], 660 if video else 420, 330 if video else 300, gui.row([left, gui.column(kids, 4, 4)], 4, 6))
        log("open " .. title)
        let first = ctx.autoopen()
        if first != "":
            start(first)

    func open_audio(ic = nil):
        open_player("Audio player", false)
    func open_video(ic = nil):
        open_player("Video player", true)
    ui.open_image = open_image
    ui.open_audio = open_audio
    ui.open_video = open_video
    return ui
