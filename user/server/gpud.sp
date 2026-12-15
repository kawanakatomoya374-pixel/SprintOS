# gpud: the GPU driver server. A user process (not part of the kernel) that drives a VirtIO-GPU (QEMU's virtio-vga / virtio-gpu-pci, 2D mode) with the
# registers and DMA memory the kernel lets it have, and serves other processes over messages as "gpu". It follows the 2D path of C-OS's virtio_gpu.c: a
# resource backed by guest memory, SET_SCANOUT, TRANSFER_TO_HOST_2D + RESOURCE_FLUSH to show a rectangle, and the cursor queue for a hardware pointer.
#
# Protocol (tab separated; "ok..." / "err<TAB>KIND<TAB>message" replies):
#   info                          -> ok<TAB>width<TAB>height<TAB>pitch<TAB>segment   the screen's pixel memory (0xXXRRGGBB words) as a shared segment
#   flush<TAB>x<TAB>y<TAB>w<TAB>h    (no reply) copy the rectangle to the host and show it
#   cursor_image<TAB>segment<TAB>hot_x<TAB>hot_y   a 24x24 canvas (0xFF00FF = transparent) shared by the client becomes the pointer image
#   cursor_move<TAB>x<TAB>y          (no reply)
#   quit
# The driver itself is os/drivers/vgpu.sp (it needs only uio); this file is the message loop around it.
import io
import ipc
import psys
import uio
import vgpu
import vgl

func caps_text(cs):
    let out = []
    for c in cs:
        out.append(to_string(c[0]) .. "v" .. to_string(c[1]))
    return out.join(",")

func log(s):
    print("[gpud] " .. s)
    io.flush()

let gpu = vgpu.Gpu()
let problem = gpu.open()
if problem != nil:
    log("no GPU: " .. problem)
else:
    log("VirtIO-GPU ready: " .. to_string(gpu.w) .. "x" .. to_string(gpu.h) .. ", control queue " .. to_string(gpu.ctrl.size) .. ", cursor queue " .. ("yes" if gpu.curq != nil else "no") .. ", EDID " .. (to_string(gpu.edid_w) .. "x" .. to_string(gpu.edid_h) .. " " .. (gpu.edid_name ?? "") if gpu.edid != nil else "none") .. ", scanouts " .. to_string(gpu.scanouts) .. ", 3D " .. ("VirGL, capsets " .. caps_text(gpu.capsets) if gpu.virgl else "no"))
if problem == nil and gpu.virgl:
    # with 3D the desktop goes through the GPU as well: its pixels are a texture, a shader draws them into the scanout surface
    let ok3 = gpu.setup3d()
    log("the desktop is shown through the GPU (VirGL textured quad): " .. ("on" if ok3 else "off, 2D"))
ipc.register("gpu")
let next_ctx = 100                # rendering contexts of Linux programs
let next_res = 100                # and their resources
let res_blocks = {}
let caps_cache = {}              # the answers of gcaps: key id/ver -> [segment, bytes]
let seg_cache = {}               # segments of other processes opened for layer_blit
let running = true
let watchers = []                 # processes that want to hear when the display changes size ("watch")
let pend = nil                    # the size the host asked for that has to stay the same for one more look before it is taken (a window being dragged asks for many)
let next_look = 0

# the host display (a window of the host) has another size: the screen is made again at that size and the watchers are told
func do_resize(w, h):
    let free = gpu.resize(w, h)
    if free == nil:
        log("resize to " .. to_string(w) .. "x" .. to_string(h) .. " FAILED")
        return nil
    for b in free:
        ipc.shm_close(b[1])
    log("display resized to " .. to_string(gpu.w) .. "x" .. to_string(gpu.h) .. (", 3D" if gpu.on3d else ", 2D"))
    for pid in watchers:
        ipc.send(pid, "resized\t" .. to_string(gpu.w) .. "\t" .. to_string(gpu.h) .. "\t" .. to_string(gpu.w * 4) .. "\t" .. to_string(gpu.blk[0]) .. "\t" .. ("1" if gpu.on3d else "0"))

func look_at_display():
    let ev = gpu.events()
    if ev == 0 and pend == nil:
        return nil
    let sz = gpu.display_size()
    if sz == nil or (sz[0] == gpu.w and sz[1] == gpu.h):
        pend = nil
        return nil
    if pend != nil and pend[0] == sz[0] and pend[1] == sz[1]:
        pend = nil
        do_resize(sz[0], sz[1])
    else:
        pend = sz

while running:
    io.flush()
    let m = nil
    if problem == nil:
        let nowms = psys.ms()
        if nowms >= next_look:
            next_look = nowms + 250
            look_at_display()
        m = ipc.recv_from(true, 250)
        if m == nil:
            continue
    else:
        m = ipc.recv_from()
    let src = m[0]
    let q = m[1].split("\t")
    let op = q[0]
    try:
        if op == "quit":
            ipc.send(src, "ok")
            running = false
        elif problem != nil:
            if op == "info":
                ipc.send(src, "err\tENODEV\t" .. problem)
        elif op == "watch":
            if not watchers.contains(src):
                watchers.append(src)
        elif op == "edid":
            if gpu.edid == nil:
                ipc.send(src, "err\tENODEV\tno EDID")
            else:
                ipc.send(src, "ok\t" .. to_string(gpu.edid_w) .. "\t" .. to_string(gpu.edid_h) .. "\t" .. (gpu.edid_name ?? "") .. "\t" .. to_string(gpu.scanouts))
        elif op == "events":
            ipc.send(src, "ok\t" .. to_string(gpu.events()))
        elif op == "info":
            ipc.send(src, "ok\t" .. to_string(gpu.w) .. "\t" .. to_string(gpu.h) .. "\t" .. to_string(gpu.w * 4) .. "\t" .. to_string(gpu.blk[0]) .. "\t" .. ("1" if gpu.on3d else "0"))
        elif op == "clear3d":
            # a test of the 3D path: a rendering context, a render-target resource shown on the scanout, cleared to the colour (r g b in 0..255)
            if not gpu.virgl:
                ipc.send(src, "err\tENOSYS\tno VirGL")
            else:
                let ok = gpu.ctx_create(1, "sprint")
                ok = ok and gpu.res3d(3, 2, vgl.FMT_B8G8R8X8, vgl.BIND_RENDER_TARGET | vgl.BIND_SCANOUT, gpu.w, gpu.h)
                ok = ok and gpu.ctx_attach(1, 3)
                let back = gpu.backing(3, gpu.w * gpu.h * 4)
                let words = vgl.create_surface(4, 3, vgl.FMT_B8G8R8X8)
                for w in vgl.set_framebuffer(4):
                    words.append(w)
                for w in vgl.clear_color(to_int(q[1]) / 255.0, to_int(q[2]) / 255.0, to_int(q[3]) / 255.0, 1.0):
                    words.append(w)
                ok = ok and gpu.submit3d(1, words)
                ok = ok and gpu.scanout_res(3, gpu.w, gpu.h)
                if ok and back != nil:
                    let rb = gpu.read3d(1, 3, gpu.w, gpu.h)
                    log("clear3d readback " .. ("ok" if rb else "failed") .. ": pixel " .. to_string(gpu.pixel(back, 10, 10)))
                log("clear3d " .. ("done" if ok else "failed"))
                ipc.send(src, "ok" if ok else "err\tEIO\t3D command failed")
        elif op == "quad3d":
            # a test of textured drawing: a 64 x 64 checkerboard texture is drawn as a quad over the screen through a vertex and a fragment shader (TGSI text)
            if not gpu.virgl:
                ipc.send(src, "err\tENOSYS\tno VirGL")
            else:
                let W = gpu.w
                let H = gpu.h
                let ok = gpu.ctx_create(2, "sprint")
                ok = ok and gpu.res3d(13, vgl.TARGET_2D, vgl.FMT_B8G8R8X8, vgl.BIND_RENDER_TARGET | vgl.BIND_SCANOUT | vgl.BIND_SAMPLER_VIEW, W, H, 1)
                ok = ok and gpu.res3d(15, vgl.TARGET_2D, vgl.FMT_B8G8R8X8, vgl.BIND_SAMPLER_VIEW, 64, 64, 1)
                ok = ok and gpu.res3d(16, vgl.TARGET_BUFFER, vgl.FMT_R8_UNORM, vgl.BIND_VERTEX_BUFFER, 128, 1)
                for r in [13, 15, 16]:
                    ok = ok and gpu.ctx_attach(2, r)
                let back = gpu.backing(13, W * H * 4)
                let tex = gpu.backing(15, 64 * 64 * 4)
                let vbo = gpu.backing(16, 128)
                for y in range(64):
                    for x in range(64):
                        uio.poke32(tex[1] + 4 * (y * 64 + x), 0xFF0000 if ((x // 8) + (y // 8)) % 2 == 0 else 0x00FF00)
                # four vertices of a strip: position (x, y, z, w) in clip space, then the texture coordinate; the quad covers the middle of the screen
                let verts = [-0.5, 0.5, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.5, 0.5, 0.0, 1.0, 1.0, 0.0, 0.0, 0.0, -0.5, -0.5, 0.0, 1.0, 0.0, 1.0, 0.0, 0.0, 0.5, -0.5, 0.0, 1.0, 1.0, 1.0, 0.0, 0.0]
                for i in range(len(verts)):
                    uio.poke32(vbo[1] + 4 * i, vgl.fbits(verts[i]))
                ok = ok and gpu.write3d(2, 15, 64, 64, 64 * 4)
                ok = ok and gpu.write3d(2, 16, 128, 1, 128)
                let words = vgl.create_surface(4, 13, vgl.FMT_B8G8R8X8)
                let seq = [vgl.set_framebuffer(4), vgl.clear_color(0.0, 0.0, 0.3, 1.0), vgl.create_blend(10, false), vgl.bind_object(vgl.OBJ_BLEND, 10), vgl.create_dsa(11), vgl.bind_object(vgl.OBJ_DSA, 11),
                           vgl.create_rasterizer(12), vgl.bind_object(vgl.OBJ_RASTERIZER, 12), vgl.create_shader(13, vgl.SHADER_VERTEX, vgl.VS_QUAD), vgl.bind_shader(13, vgl.SHADER_VERTEX),
                           vgl.create_shader(14, vgl.SHADER_FRAGMENT, vgl.FS_QUAD), vgl.bind_shader(14, vgl.SHADER_FRAGMENT),
                           vgl.create_vertex_elements(15, [[0, 0, vgl.FMT_R32G32B32A32_FLOAT], [16, 0, vgl.FMT_R32G32B32A32_FLOAT]]), vgl.bind_object(vgl.OBJ_VERTEX_ELEMENTS, 15),
                           vgl.set_vertex_buffer(32, 0, 16), vgl.set_viewport(W, H), vgl.create_sampler_view(16, 15, vgl.FMT_B8G8R8X8), vgl.create_sampler_state(17, 0),
                           vgl.set_sampler_view(vgl.SHADER_FRAGMENT, 0, 16), vgl.bind_sampler_state(vgl.SHADER_FRAGMENT, 0, 17), vgl.draw(vgl.PRIM_TRIANGLE_STRIP, 0, 4)]
                for part in seq:
                    for w in part:
                        words.append(w)
                ok = ok and gpu.submit3d(2, words)
                ok = ok and gpu.scanout_res(13, W, H)
                if ok and back != nil:
                    let rb = gpu.read3d(2, 13, W, H)
                    log("quad3d readback " .. ("ok" if rb else "failed") .. ": corner " .. to_string(gpu.pixel(back, 5, 5)) .. " centre-left " .. to_string(gpu.pixel(back, W // 2 - W // 4 + 4, H // 2 - H // 4 + 4)) .. " centre-right " .. to_string(gpu.pixel(back, W // 2 - W // 4 + 12 * W // 128 * 2, H // 2 - H // 4 + 4)))
                log("quad3d " .. ("done" if ok else "failed"))
                ipc.send(src, "ok" if ok else "err\tEIO\t3D command failed")
        elif op == "flush":
            if gpu.on3d:
                gpu.flush3d(to_int(q[1]), to_int(q[2]), to_int(q[3]), to_int(q[4]))
            else:
                gpu.flush(to_int(q[1]), to_int(q[2]), to_int(q[3]), to_int(q[4]))
        elif op == "gctx":
            # a rendering context for a Linux program (its DRM file): -> ok<TAB>context id
            if not gpu.virgl:
                ipc.send(src, "err\tENODEV\tno VirGL")
            else:
                next_ctx += 1
                ipc.send(src, "ok\t" .. to_string(next_ctx) if gpu.ctx_create(next_ctx, "linux") else "err\tEIO\tcontext")
        elif op == "gctx_free":
            # (it used to answer without doing anything: every Linux program that used the GPU left its context behind on the host, and after about 160 of them new
            # contexts failed and Mesa crashed in the next program)
            let okd = gpu.ctx_destroy(to_int(q[1]))
            ipc.send(src, "ok" if okd else "err\tEIO\tcontext destroy")
        elif op == "gres":
            # gres ctx target format bind width height depth array last_level nsamples flags bytes -> ok<TAB>resource id<TAB>segment<TAB>bytes (the segment is the memory behind the resource)
            let ctx = to_int(q[1])
            next_res += 1
            let res = next_res
            let bytes = to_int(q[12])
            bytes = (bytes + 4095) // 4096 * 4096 if bytes > 0 else 4096
            let ok = gpu.res3d_full(res, to_int(q[2]), to_int(q[3]), to_int(q[4]), to_int(q[5]), to_int(q[6]), to_int(q[7]), to_int(q[8]), to_int(q[9]), to_int(q[10]), to_int(q[11]))
            let blk = nil
            if ok:
                blk = gpu.backing(res, bytes)
            ok = ok and blk != nil and gpu.ctx_attach(ctx, res)
            if ok:
                res_blocks[res] = blk
                ipc.send(src, "ok\t" .. to_string(res) .. "\t" .. to_string(blk[0]) .. "\t" .. to_string(bytes))
            else:
                ipc.send(src, "err\tEIO\tresource")
        elif op == "gimport":
            ipc.send(src, "ok" if gpu.ctx_attach(to_int(q[1]), to_int(q[2])) else "err\tEIO\tattach")
        elif op == "gfree":
            let res = to_int(q[2])
            gpu.ctx_detach(to_int(q[1]), res)
            gpu.res_unref(res)
            let blk = res_blocks[res]
            if blk != nil:
                ipc.shm_close(blk[1])         # (the host forgot the resource and its backing; the memory behind it was never given back: about 160 Mesa programs used it all up)
            res_blocks[res] = nil
            ipc.send(src, "ok")
        elif op == "gexec":
            # gexec ctx segment bytes: the command buffer is at the start of the shared segment
            let seg = ipc.shm_open(to_int(q[2]))
            let ok = gpu.submit3d_async(to_int(q[1]), seg[0], to_int(q[3]))
            ipc.shm_close(seg[0])
            ipc.send(src, "ok" if ok else "err\tEIO\texec")
        elif op == "layer_new":
            # layer_new id w h -> ok<TAB>segment: a texture with alpha for a window; the client fills the shared memory and announces it with layer_up
            let old = gpu.layer_free(to_int(q[1]))
            if old != nil:
                ipc.shm_close(old[1])
            let blk = gpu.layer_new(to_int(q[1]), to_int(q[2]), to_int(q[3]), len(q) > 4 and q[4] == "x")
            log("layer " .. q[1] .. " " .. q[2] .. "x" .. q[3] .. ": " .. ("ok" if blk != nil else "FAILED"))
            ipc.send(src, ("layer\t" .. to_string(blk[0])) if blk != nil else "layer\t0")
        elif op == "layer_up":
            let oku = gpu.layer_up(to_int(q[1]), to_int(q[2]), to_int(q[3]), to_int(q[4]), to_int(q[5]))
            if not oku:
                log("layer_up " .. q[1] .. " FAILED")
        elif op == "layer_blit":
            # layer_blit id segment offset: the layer's picture is taken from a shared segment of another process (a video frame)
            let sg = seg_cache[q[2]]
            if sg == nil:
                sg = ipc.shm_open(to_int(q[2]))
                seg_cache[q[2]] = sg
            gpu.layer_blit(to_int(q[1]), sg[0] + to_int(q[3]))
        elif op == "layer_free":
            let old = gpu.layer_free(to_int(q[1]))
            if old != nil:
                ipc.shm_close(old[1])
        elif op == "compose":
            # compose kind,id,x,y,w,h,alpha,flip kind,id,... (bottom first); (no reply)
            let es = []
            for t in q.slice(1, len(q)):
                let f = t.split(",")
                es.append([f[0], to_int(f[1]), to_int(f[2]), to_int(f[3]), to_int(f[4]), to_int(f[5]), to_int(f[6]), f[7] == "1"])
            let okc = gpu.compose(es)
            log("compose of " .. to_string(len(es)) .. " entries: " .. ("ok" if okc else "FAILED"))
        elif op == "surface":
            # surface res x y w h flip: a program's buffer object (resource number) is shown in that rectangle of the screen, under the desktop's colour-key holes; (no reply)
            gpu.set_surface(to_int(q[1]), to_int(q[2]), to_int(q[3]), to_int(q[4]), to_int(q[5]), q[6] == "1")
        elif op == "nosurface":
            gpu.set_surface(nil, 0, 0, 0, 0, false)
        elif op == "gsync":
            # everything submitted so far has been run by the host
            ipc.send(src, "ok" if gpu.sync() else "err\tEIO\tsync")
        elif op == "gxfer":
            # gxfer ctx res dir x y z w h d level stride layer_stride offset   (dir 1: to the host, 0: from it)
            let ctx = to_int(q[1])
            let res = to_int(q[2])
            let ok = gpu.xfer3d(ctx, res, q[3] == "1", to_int(q[4]), to_int(q[5]), to_int(q[6]), to_int(q[7]), to_int(q[8]), to_int(q[9]), to_int(q[10]), to_int(q[11]), to_int(q[12]), to_int(q[13]))
            ipc.send(src, "ok" if ok else "err\tEIO\ttransfer")
        elif op == "gcaps":
            # gcaps id ver -> ok<TAB>segment<TAB>bytes. The answer for an (id, ver) never changes, so the segment is made once and handed out again: one per request
            # was never closed, and after about 160 programs had asked (every Mesa program does, once) shm_create failed and this server died.
            let key = q[1] .. "/" .. q[2]
            let hit = caps_cache[key]
            if hit != nil:
                ipc.send(src, ("ok\t" .. to_string(hit[0]) .. "\t" .. to_string(hit[1])) if hit[1] > 0 else ("err\tEINVAL\tcapset " .. to_string(hit[1])))
            else:
                let seg = ipc.shm_create(8192)
                let n = gpu.capset(to_int(q[1]), to_int(q[2]), seg[1], 8192)
                if n <= 0:
                    log("gcaps id " .. q[1] .. " ver " .. q[2] .. " -> " .. to_string(n))
                    ipc.shm_close(seg[1])
                    caps_cache[key] = ["", n]           # (the refusal does not change either, and a segment made for it each time is what ran the server out of them)
                    ipc.send(src, "err\tEINVAL\tcapset " .. to_string(n))
                else:
                    caps_cache[key] = [seg[0], n]
                    ipc.send(src, "ok\t" .. to_string(seg[0]) .. "\t" .. to_string(n))
        elif (op == "probe" or op == "verify3d") and not gpu.on3d:
            ipc.send(src, "err\tENOSYS\tthe desktop is not shown through 3D")       # (a 2D card has nothing to read back)
        elif op == "probe":
            # probe x y ... : pixels of the scanout surface read back (a test aid): ok<TAB>0xRRGGBB<TAB>...
            let px = gpu.probe(q.slice(1, len(q)))
            log("probe " .. q.slice(1, len(q)).join(",") .. " -> " .. px.join(","))
            ipc.send(src, "ok\t" .. px.join("\t"))
        elif op == "verify3d":
            gpu.first_bad = nil
            let v = gpu.verify3d()
            if gpu.first_bad != nil:
                log("verify3d: first difference at " .. to_string(gpu.first_bad[0]) .. "," .. to_string(gpu.first_bad[1]) .. ": got " .. to_string(gpu.first_bad[2]) .. " want " .. to_string(gpu.first_bad[3]))
            log("verify3d: " .. to_string(v[0]) .. " of " .. to_string(v[1]) .. " sampled pixels of the GPU's picture equal the desktop's; holes " .. to_string(v[3]) .. " of " .. to_string(v[2]) .. " show a program's picture")
            ipc.send(src, "ok\t" .. to_string(v[0]) .. "\t" .. to_string(v[1]))
        elif op == "cursor_image":
            let seg = ipc.shm_open(to_int(q[1]))
            let good = gpu.set_cursor_image(seg[0], to_int(q[2]), to_int(q[3]))
            ipc.shm_close(seg[0])
            ipc.send(src, "ok" if good else "err\tEIO\tcursor image failed")
        elif op == "cursor_move":
            gpu.cursor_move(to_int(q[1]), to_int(q[2]))
    catch err:
        # one request that goes wrong must not take the whole GPU server (and with it every program that draws) down: say so, and answer the caller unless the request has no reply
        log("request " .. op .. " failed: " .. to_string(err))
        if op != "flush" and op != "compose" and op != "surface" and op != "nosurface" and op != "layer_up" and op != "layer_blit" and op != "layer_free" and op != "cursor_move":
            ipc.send(src, "err\tEIO\tinternal error")

log("bye")
