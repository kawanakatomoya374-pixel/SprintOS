# doom: the Sprint rewrite of DOOM as a Sprint OS GUI client. It reads the WAD from the file server (fsd), draws the 320x200 picture
# (doubled) into a window of guid, and takes keys through guid's raw key events (win.raw(true)).
# The game itself lives in the modules doom_*.sp (examples/doom, GPL-2.0-or-later, derived from id Software's DOOM source).
import guiclient
import fsclient
import psys
import typed
import doom_wad as wad
import doom_data as data
import doom_level as level
import doom_render as render
import doom_info as info
import doom_game as game
import io
import ipc
import math

func log(s):
    print("[doom] " .. s)
    io.flush()

const WADPATH = "/doom.wad"
const SCALE = 2
const W = 320 * SCALE
const H = 200 * SCALE

class FsReader:
    let fsc = nil
    let path = ""
    let bytes_read = 0
    func init(self, fsc, path):
        self.fsc = fsc
        self.path = path
    func read(self, off, n):
        self.bytes_read = self.bytes_read + n
        return self.fsc.read_bytes(self.path, off, n)

let t0 = psys.ms()
let fsc = fsclient.connect()
let reader = FsReader(fsc, WADPATH)
let w = wad.Wad(reader)
log("WAD: " .. to_string(w.n) .. " lumps")
let d = data.Data(w)
let lvl = level.Level()
lvl.load(w, d, "E1M1")
let rnd = render.Renderer(d)
rnd.set_level(lvl)
let g = game.Game(lvl, d)
log("level ready in " .. to_string(psys.ms() - t0) .. " ms, " .. to_string(reader.bytes_read) .. " bytes read from the WAD")

let conn = guiclient.connect()
let win = conn.open_window("DOOM", W, H)
win.raw(true)
let seg = win.seg[1]
# palette as B, G, R, 0 bytes
let pb = typed.u8(256)
let pg = typed.u8(256)
let pr = typed.u8(256)
for i in range(256):
    pr[i] = d.playpal[i * 3]
    pg[i] = d.playpal[i * 3 + 1]
    pb[i] = d.playpal[i * 3 + 2]
let rowbuf = typed.u8(W * 4 * SCALE)
let fb = rnd.fb

func present():
    let stride = W * 4
    for y in range(200):
        let o = 0
        let base = y * 320
        for x in range(320):
            let v = fb[base + x]
            let b = pb[v]
            let gg = pg[v]
            let r = pr[v]
            rowbuf[o] = b
            rowbuf[o + 1] = gg
            rowbuf[o + 2] = r
            rowbuf[o + 4] = b
            rowbuf[o + 5] = gg
            rowbuf[o + 6] = r
            rowbuf[stride + o] = b
            rowbuf[stride + o + 1] = gg
            rowbuf[stride + o + 2] = r
            rowbuf[stride + o + 4] = b
            rowbuf[stride + o + 5] = gg
            rowbuf[stride + o + 6] = r
            o = o + 8
        ipc.shm_put(seg, y * 2 * stride, rowbuf)
    conn.send("present\t" .. to_string(win.id))

let keys = {}
let cmd = game.Cmd()
let running = true
let frames = 0
let last_tic = psys.ms()
let fps_t = psys.ms()
let fps_n = 0
let run_ticks = 0
while running:
    for e in win.poll():
        if e.type == "scan":
            keys[to_string(e.code)] = e.down
        elif e.type == "close":
            running = false
    if keys["1"] == true:
        running = false
    # 35 tics a second
    let now = psys.ms()
    let nt = 0
    while now - last_tic >= 28 and nt < 4:
        last_tic += 28
        nt += 1
        let run = keys["42"] == true or keys["54"] == true
        let fwd = 0
        let side = 0
        let turn = 0.0
        if keys["328"] == true or keys["17"] == true:
            fwd = fwd + (50 if run else 25)
        if keys["336"] == true or keys["31"] == true:
            fwd = fwd - (50 if run else 25)
        if keys["30"] == true:
            side = side - (40 if run else 24)
        if keys["32"] == true:
            side = side + (40 if run else 24)
        if keys["331"] == true:
            turn = turn + (0.1222 if run else 0.0611)
        if keys["333"] == true:
            turn = turn - (0.1222 if run else 0.0611)
        cmd.forward = fwd
        cmd.side = side
        cmd.turn = turn
        cmd.use = keys["57"] == true or keys["18"] == true
        g.tick(cmd)
        run_ticks += 1
    if now - last_tic >= 28 * 4:
        last_tic = now
    let p = g.player
    rnd.render(p.x, p.y, g.viewz, p.angle)
    rnd.draw_things(g.things, info.SPRNAMES)
    present()
    frames += 1
    fps_n += 1
    if now - fps_t >= 2000:
        log("fps " .. to_string(fps_n * 1000 // (now - fps_t)) .. " tics " .. to_string(run_ticks) .. " pos " .. to_string(math.floor(p.x)) .. "," .. to_string(math.floor(p.y)) .. " ang " .. to_string(math.floor(p.angle * 100)))
        fps_n = 0
        fps_t = now
    let spent = psys.ms() - now
    if spent < 10:
        psys.sleep_ms(10 - spent)
win.close()
log("bye")
