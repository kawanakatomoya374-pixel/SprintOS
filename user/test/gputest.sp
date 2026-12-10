# gputest: starts the GPU driver server and draws test bands through it (the QEMU test os-gpu-test runs this as the init program).
import psys as sys
import ipc
import uio
import io
import gfx

func say(s):
    print("[gputest] " .. s)
    io.flush()

let gpud = sys.spawn("gpud")
let pid = nil
for i in range(200):
    pid = ipc.lookup("gpu")
    if pid != nil:
        break
    sys.sleep_ms(10)
ipc.send(pid, "info")
let r = ipc.recv().split("\t")
if r[0] != "ok":
    say("no gpu: " .. r.join(" "))
    ipc.send(pid, "quit")
    sys.wait(gpud)
    sys.exit(1)
let w = to_int(r[1])
let h = to_int(r[2])
let seg = ipc.shm_open(to_int(r[4]))
ipc.send(pid, "edid")
let ed = ipc.recv().split("\t")
say("edid " .. ed.join(" "))
ipc.send(pid, "events")
say("events " .. ipc.recv().split("\t").join(" "))
say("screen " .. to_string(w) .. "x" .. to_string(h) .. " pitch " .. r[3])
let colors = [0xff0000, 0x00ff00, 0x0000ff, 0xffff00]
for y in range(h):
    let c = colors[y * 4 // h]
    for x in range(w):
        uio.poke32(seg[0] + 4 * (y * w + x), c)
ipc.send(pid, "flush\t0\t0\t" .. to_string(w) .. "\t" .. to_string(h))
# a pointer image: a white arrow-ish block with a transparent corner
let cur = gfx.canvas(24, 24, 0xFF00FF)
cur.fill_rect(0, 0, 12, 18, 0xffffff)
cur.rect(0, 0, 12, 18, 0x000000)
let cs = ipc.shm_create(24 * 24 * 4)
ipc.canvas_to_shm(cur, cs[1])
ipc.send(pid, "cursor_image\t" .. to_string(cs[0]) .. "\t0\t0")
say("cursor image: " .. ipc.recv())
ipc.send(pid, "cursor_move\t300\t200")
# a rectangle flush after a partial update
for y in range(100, 140):
    for x in range(500, 700):
        uio.poke32(seg[0] + 4 * (y * w + x), 0xffffff)
ipc.send(pid, "flush\t500\t100\t200\t40")
say("drawn")
sys.sleep_ms(4000)
# window layers (before clear3d, which makes the rendering context anew)
# window layers: three textures with alpha stacked by the GPU (a blue one, a red one at half alpha, a green one with a transparent hole), the scanout read back with probe
func make_layer(id, lw, lh, fill):
    ipc.send(pid, "layer_new\t" .. to_string(id) .. "\t" .. to_string(lw) .. "\t" .. to_string(lh))
    let a = ipc.recv_from()[1].split("\t")
    if a[0] != "layer" or a[1] == "0":
        say("layer " .. to_string(id) .. ": " .. a.join(" "))
        return nil
    let ls = ipc.shm_open(to_int(a[1]))
    for y in range(lh):
        for x in range(lw):
            uio.poke32(ls[0] + 4 * (y * lw + x), fill(x, y))
    ipc.send(pid, "layer_up\t" .. to_string(id) .. "\t0\t0\t" .. to_string(lw) .. "\t" .. to_string(lh))
make_layer(1, 400, 300, (x, y) => 0xFF0000FF)                               # opaque blue
make_layer(2, 200, 150, (x, y) => 0xFFFF0000)                               # opaque red, placed at alpha 128
make_layer(3, 100, 100, (x, y) => 0x0000FF00 if x < 50 else 0xFF00FF00)       # green: the left half has alpha 0
ipc.send(pid, "compose")
sys.sleep_ms(500)
ipc.send(pid, "probe\t10\t10")
say("empty stack: " .. ipc.recv_from()[1].replace("\t", " "))
ipc.send(pid, "compose\tL,1,100,100,400,300,255,0")
sys.sleep_ms(500)
ipc.send(pid, "probe\t110\t110\t10\t10")
say("one layer: " .. ipc.recv_from()[1].replace("\t", " "))
ipc.send(pid, "compose\tL,1,100,100,400,300,255,0\tL,2,200,150,200,150,128,0\tL,3,260,200,100,100,255,0")
sys.sleep_ms(1500)
ipc.send(pid, "probe\t110\t110\t240\t260\t280\t260\t340\t260\t10\t10\t210\t160\t205\t155")
say("layers: " .. ipc.recv_from()[1].replace("\t", " "))
func shape(x0, y0, x1, y1, step):
    let pr = ["probe"]
    for gy in range(y0, y1, step):
        for gx in range(x0, x1, step):
            pr.append(to_string(gx))
            pr.append(to_string(gy))
    ipc.send(pid, pr.join("\t"))
    let rp = ipc.recv_from()[1].split("\t")
    let n = (x1 - x0 + step - 1) // step
    let i = 1
    for gy in range(y0, y1, step):
        let line = ""
        for c in range(n):
            let v = to_int(rp[i])
            i += 1
            line = line .. ("." if v == 0x333333 else ("B" if v == 0x0000FF else ("G" if v == 0x00FF00 else ("R" if (v >> 16) & 255 > 100 else "?"))))
        say("shape y=" .. to_string(gy) .. " " .. line)
shape(90, 90, 410, 410, 20)
let grid = ["probe"]
for gy in range(20, 460, 40):
    for gx in range(20, 620, 40):
        grid.append(to_string(gx))
        grid.append(to_string(gy))
ipc.send(pid, grid.join("\t"))
let gp = ipc.recv_from()[1].split("\t")
for row in range(11):
    let line = ""
    for col in range(15):
        let v = to_int(gp[1 + row * 15 + col])
        line = line .. (" " .. to_string((v >> 16) & 255) .. "," .. to_string((v >> 8) & 255) .. "," .. to_string(v & 255))
    say("map y=" .. to_string(20 + row * 40) .. line)
ipc.send(pid, "clear3d\t255\t0\t255")
let c3 = ipc.recv_from()
say("3d: " .. c3[1].replace("\t", " "))
if c3[1] == "ok":
    sys.sleep_ms(1500)
    ipc.send(pid, "quad3d")
    let q3 = ipc.recv_from()
    say("quad: " .. q3[1].replace("\t", " "))
    sys.sleep_ms(6000)                   # time to look at the screen
ipc.send(pid, "quit")
sys.wait(gpud)
say("done")
