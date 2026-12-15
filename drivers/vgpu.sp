# vgpu: a VirtIO-GPU driver (QEMU's virtio-vga / virtio-gpu-pci), 2D path: a resource backed by guest memory, SET_SCANOUT, TRANSFER_TO_HOST_2D +
# RESOURCE_FLUSH to show a rectangle, and the cursor queue for a hardware pointer. It follows the 2D path of C-OS's virtio_gpu.c.
# Needs only uio, pci and virtio (it knows nothing about SprintOS: the server around it, gpud, does the messages).
#
#   let gpu = Gpu()
#   gpu.open()            -> nil, or a text saying why there is no GPU
#   gpu.w, gpu.h          the screen's size;  gpu.blk[0] the shared-memory segment id of its pixel memory (0xXXRRGGBB words), gpu.blk[1] its address
#   gpu.flush(x, y, w, h)               copy the rectangle to the host and show it
#   gpu.set_cursor_image(addr, hx, hy)  a 24x24 canvas of 0xRRGGBB words (0xFF00FF = transparent) becomes the pointer;  gpu.cursor_move(x, y)
import uio
import pci
import virtio
import vgl
import str

const VIRTIO_VENDOR = 0x1AF4
const GPU_DEVICE = 0x1050          # 0x1040 + virtio device id 16

const CMD_GET_DISPLAY_INFO = 0x100
const CMD_RESOURCE_CREATE_2D = 0x101
const CMD_SET_SCANOUT = 0x103
const CMD_RESOURCE_FLUSH = 0x104
const CMD_TRANSFER_TO_HOST_2D = 0x105
const CMD_ATTACH_BACKING = 0x106
const CMD_GET_CAPSET_INFO = 0x108
const CMD_GET_CAPSET = 0x109
const CMD_RESOURCE_UNREF = 0x102
const CMD_CTX_DETACH_RESOURCE = 0x203
const CMD_CTX_CREATE = 0x200
const CMD_CTX_DESTROY = 0x201
const CMD_RESOURCE_CREATE_3D = 0x204
const CMD_SUBMIT_3D = 0x207
const CMD_CTX_ATTACH_RESOURCE = 0x202
const CMD_TRANSFER_FROM_HOST_3D = 0x206
const CMD_TRANSFER_TO_HOST_3D = 0x205
const CMD_UPDATE_CURSOR = 0x300
const CMD_MOVE_CURSOR = 0x301
const RESP_OK = 0x1100
const RESP_OK_DISPLAY_INFO = 0x1101
const RESP_OK_CAPSET_INFO = 0x1102
const F_VIRGL = 1
const F_EDID = 2
const CMD_GET_EDID = 0x10A
const RESP_OK_EDID = 0x1104
const EVENT_DISPLAY = 1
const FMT_B8G8R8A8 = 1
const FMT_B8G8R8X8 = 2
const RES_SCREEN = 1
const RES_CURSOR = 2

export class Gpu:
    let vio = nil
    let ctrl = nil
    let curq = nil
    let w = 0
    let h = 0
    let blk = nil
    let big = nil                    # 128 KiB: a command buffer of any size goes here (request at 0, reply at 120 KiB)
    let on3d = false                 # the desktop is shown through the 3D path
    let back3 = nil
    let cursor_blk = nil
    let cursor_ready = false
    let cursor_x = 0
    let cursor_y = 0
    let cursor_hot = nil
    let virgl = false                # the device offers the 3D (VirGL) command set and we accepted it
    let has_ext = false              # the last stack has a program's own picture in it
    let first_bad = nil              # the first sampled pixel of verify3d that differed [x, y, got, want]
    let surf = nil                   # [sampler view] of the program's picture drawn under the desktop
    let surf_rect = nil
    let layers = {}                  # id -> {res, view, w, h, blk}
    let views = {}                   # resource -> sampler view of the programs' pictures
    let vbo = nil
    let abig = nil                   # the buffers of submit3d_async
    let apos = 0
    let apend = 0
    let edid = nil                   # the monitor's EDID block (128 bytes) of scanout 0, nil when the device has none
    let edid_w = 0                   # the preferred mode in it (0 when there is no EDID)
    let edid_h = 0
    let edid_name = nil              # the monitor name descriptor
    let scanouts = 1
    let capsets = nil                # [[capset id, max version, max size], ...] (id 1 = VIRGL, 2 = VIRGL2)
    func init(self):
        self.cursor_hot = [0, 0]
    func start_cmd(self, q, type):
        let r = q.req_va()
        for i in range(0, 24, 4):
            uio.poke32(r + i, 0)
        uio.poke32(r, type)
        return r
    # sends a command on the control queue and checks for a plain OK
    func command(self, req_len):
        if not self.ctrl.submit(req_len, 24):
            return false
        return uio.peek32(self.ctrl.resp_va()) == RESP_OK
    func open(self):
        let bdf = pci.find(VIRTIO_VENDOR, GPU_DEVICE)
        if bdf == nil:
            return "no VirtIO-GPU on the PCI bus"
        self.vio = virtio.Virtio(bdf)
        if not self.vio.begin(F_VIRGL | F_EDID):
            return "feature negotiation failed"
        self.ctrl = virtio.Queue(self.vio, 0, 64)
        try:
            self.curq = virtio.Queue(self.vio, 1, 16)
        catch e:
            self.curq = nil
        self.vio.ready()
        self.virgl = (self.vio.features & F_VIRGL) != 0
        self.capsets = []
        # the display's size
        let w = 1024
        let h = 768
        let r = self.start_cmd(self.ctrl, CMD_GET_DISPLAY_INFO)
        if self.ctrl.submit(24, 24 + 16 * 24) and uio.peek32(self.ctrl.resp_va()) == RESP_OK_DISPLAY_INFO:
            let pm = self.ctrl.resp_va() + 24
            if uio.peek32(pm + 16) != 0 and uio.peek32(pm + 8) != 0 and uio.peek32(pm + 12) != 0:
                w = uio.peek32(pm + 8)
                h = uio.peek32(pm + 12)
        let blk = self.make_screen(w, h)
        if type(blk) == "string":
            return blk
        self.w = w
        self.h = h
        self.blk = blk
        if self.vio.devcfg != 0:
            self.scanouts = uio.peek32(self.vio.devcfg + 8)
        if (self.vio.features & F_EDID) != 0:
            self.read_edid(0)
        if self.virgl:
            self.read_capsets()
        return nil
    # a pixel memory of w x h, the 2D screen resource over it, and the scanout pointed at it: the memory block, or a text saying what failed
    func make_screen(self, w, h):
        let blk = uio.dma_alloc(w * h * 4)
        # RESOURCE_CREATE_2D
        let r = self.start_cmd(self.ctrl, CMD_RESOURCE_CREATE_2D)
        uio.poke32(r + 24, RES_SCREEN)
        uio.poke32(r + 28, FMT_B8G8R8X8)
        uio.poke32(r + 32, w)
        uio.poke32(r + 36, h)
        if not self.command(40):
            return "RESOURCE_CREATE_2D failed"
        # RESOURCE_ATTACH_BACKING: one contiguous entry
        r = self.start_cmd(self.ctrl, CMD_ATTACH_BACKING)
        uio.poke32(r + 24, RES_SCREEN)
        uio.poke32(r + 28, 1)
        uio.poke64(r + 32, blk[2])
        uio.poke32(r + 40, w * h * 4)
        uio.poke32(r + 44, 0)
        if not self.command(48):
            return "RESOURCE_ATTACH_BACKING failed"
        # SET_SCANOUT
        r = self.start_cmd(self.ctrl, CMD_SET_SCANOUT)
        uio.poke32(r + 24, 0)
        uio.poke32(r + 28, 0)
        uio.poke32(r + 32, w)
        uio.poke32(r + 36, h)
        uio.poke32(r + 40, 0)
        uio.poke32(r + 44, RES_SCREEN)
        if not self.command(48):
            return "SET_SCANOUT failed"
        return blk
    # the host display has another size: everything that depends on the screen's size is made again (the screen resource and its memory, with 3D the scanout surface,
    # the desktop texture and the layers). Returns the memory blocks to let go of ([old screen memory, layer memory ...]), or nil when it failed
    func resize(self, w, h):
        let free = []
        let was3d = self.on3d
        let r = self.start_cmd(self.ctrl, CMD_SET_SCANOUT)          # the scanout off while the surfaces change
        uio.poke32(r + 24, 0)
        uio.poke32(r + 28, 0)
        uio.poke32(r + 32, 0)
        uio.poke32(r + 36, 0)
        uio.poke32(r + 40, 0)
        uio.poke32(r + 44, 0)
        self.command(48)
        if was3d:
            for id in self.layers_ids():
                let l = self.layers[id]
                self.layers[id] = nil
                self.ctx_detach(1, l.res)
                self.res_unref(l.res)
                free.append(l.blk)
            self.layers = {}
            self.views = {}
            self.surf = nil
            self.surf_rect = nil
            self.has_ext = false
            for res in [3, 4, 6]:
                self.ctx_detach(1, res)
                self.res_unref(res)
            let c = self.ctx_cmd(CMD_CTX_DESTROY, 1)
            self.command(24)
            self.on3d = false
            self.back3 = nil
            self.vbo = nil
        self.res_unref(RES_SCREEN)
        free.append(self.blk)
        let blk = self.make_screen(w, h)
        if type(blk) == "string":
            return nil
        self.w = w
        self.h = h
        self.blk = blk
        if was3d and not self.setup3d():
            return nil
        return free
    func layers_ids(self):
        let ids = []
        for id in self.layers:
            ids.append(id)
        return ids
    # GET_EDID: the monitor's identity and its preferred mode (the first detailed timing descriptor, bytes 54..71)
    func read_edid(self, scanout):
        let r = self.start_cmd(self.ctrl, CMD_GET_EDID)
        uio.poke32(r + 24, scanout)
        uio.poke32(r + 28, 0)
        if not self.ctrl.submit(32, 24 + 8 + 1024):
            return false
        let rp = self.ctrl.resp_va()
        if uio.peek32(rp) != RESP_OK_EDID:
            return false
        let n = uio.peek32(rp + 24)
        if n < 128 or n > 1024:
            return false
        let b = uio.mem_get(rp + 32, 128)
        if b[0] != 0 or b[1] != 255 or b[7] != 0:        # the 8-byte header 00 FF FF FF FF FF FF 00
            return false
        self.edid = b
        if b[54] != 0 or b[55] != 0:                      # a detailed timing descriptor (its pixel clock is not 0)
            self.edid_w = b[56] | ((b[58] & 0xF0) << 4)
            self.edid_h = b[59] | ((b[61] & 0xF0) << 4)
        for off in [54, 72, 90, 108]:
            if b[off] == 0 and b[off + 1] == 0 and b[off + 3] == 0xFC:      # a monitor name descriptor: text up to the newline
                let name = []
                for i in range(13):
                    let c = b[off + 5 + i]
                    if c == 10 or c == 0:
                        break
                    name.append(c)
                self.edid_name = str.from_bytes(name).trim()
        return true
    # the device's event bits (VIRTIO_GPU_EVENT_DISPLAY: the display changed, e.g. the host window was resized); they are acknowledged here
    func events(self):
        if self.vio.devcfg == 0:
            return 0
        let e = uio.peek32(self.vio.devcfg)
        if e != 0:
            uio.poke32(self.vio.devcfg + 4, e)
        return e
    # the size the host display asks for now (GET_DISPLAY_INFO of scanout 0): [w, h] or nil when it is off
    func display_size(self):
        let r = self.start_cmd(self.ctrl, CMD_GET_DISPLAY_INFO)
        if self.ctrl.submit(24, 24 + 16 * 24) and uio.peek32(self.ctrl.resp_va()) == RESP_OK_DISPLAY_INFO:
            let pm = self.ctrl.resp_va() + 24
            if uio.peek32(pm + 16) != 0 and uio.peek32(pm + 8) != 0 and uio.peek32(pm + 12) != 0:
                return [uio.peek32(pm + 8), uio.peek32(pm + 12)]
        return nil
    # GET_CAPSET_INFO for index 0, 1, 2 ...: the 3D command sets the host renderer speaks
    func read_capsets(self):
        for i in range(8):
            let r = self.start_cmd(self.ctrl, CMD_GET_CAPSET_INFO)
            uio.poke32(r + 24, i)
            uio.poke32(r + 28, 0)
            if not self.ctrl.submit(32, 40):
                return nil
            let rp = self.ctrl.resp_va()
            if uio.peek32(rp) != RESP_OK_CAPSET_INFO:
                return nil
            if uio.peek32(rp + 24) == 0:
                return nil
            self.capsets.append([uio.peek32(rp + 24), uio.peek32(rp + 28), uio.peek32(rp + 32)])
    # ---- 3D (VirGL): a rendering context, 3D resources, and command buffers the host renderer executes ----
    # a control command that belongs to a rendering context (the context id sits in the header)
    func ctx_cmd(self, type, ctx):
        let r = self.start_cmd(self.ctrl, type)
        uio.poke32(r + 16, ctx)
        return r
    func ctx_create(self, ctx, name):
        let r = self.ctx_cmd(CMD_CTX_CREATE, ctx)
        uio.poke32(r + 24, len(name))
        uio.poke32(r + 28, 0)
        let i = 0
        for cp in name.codepoints():
            uio.poke8(r + 32 + i, cp)
            i += 1
        uio.poke8(r + 32 + i, 0)
        return self.command(96)
    # the host forgets a rendering context (its resources are detached by the caller first)
    func ctx_destroy(self, ctx):
        let r = self.ctx_cmd(CMD_CTX_DESTROY, ctx)
        return self.command(24)
    # a 3D resource (target 2 = 2D texture): bind bits 2 render target, 8 sampler view, 1 << 18 scanout, ... as in virgl_protocol.h; format 2 = B8G8R8X8, 1 = B8G8R8A8
    func res3d(self, id, target, fmt, bind, w, h, flags = 0):
        let r = self.start_cmd(self.ctrl, CMD_RESOURCE_CREATE_3D)
        uio.poke32(r + 24, id)
        uio.poke32(r + 28, target)
        uio.poke32(r + 32, fmt)
        uio.poke32(r + 36, bind)
        uio.poke32(r + 40, w)
        uio.poke32(r + 44, h)
        uio.poke32(r + 48, 1)
        uio.poke32(r + 52, 1)
        uio.poke32(r + 56, 0)
        uio.poke32(r + 60, 0)
        uio.poke32(r + 64, flags)                                 # bit 0: row 0 is the top (otherwise OpenGL's bottom-up order)
        return self.command(72)
    # a 3D resource with every field (what DRM_IOCTL_VIRTGPU_RESOURCE_CREATE passes)
    func res3d_full(self, id, target, fmt, bind, w, h, d, array, last_level, nsamples, flags):
        let r = self.start_cmd(self.ctrl, CMD_RESOURCE_CREATE_3D)
        uio.poke32(r + 24, id)
        uio.poke32(r + 28, target)
        uio.poke32(r + 32, fmt)
        uio.poke32(r + 36, bind)
        uio.poke32(r + 40, w)
        uio.poke32(r + 44, h)
        uio.poke32(r + 48, d)
        uio.poke32(r + 52, array)
        uio.poke32(r + 56, last_level)
        uio.poke32(r + 60, nsamples)
        uio.poke32(r + 64, flags)
        return self.command(72)
    # TRANSFER_TO_HOST_3D (to) or TRANSFER_FROM_HOST_3D with every field
    func xfer3d(self, ctx, res, to_host, x, y, z, w, h, d, level, stride, layer_stride, offset):
        let r = self.ctx_cmd(CMD_TRANSFER_TO_HOST_3D if to_host else CMD_TRANSFER_FROM_HOST_3D, ctx)
        uio.poke32(r + 24, x)
        uio.poke32(r + 28, y)
        uio.poke32(r + 32, z)
        uio.poke32(r + 36, w)
        uio.poke32(r + 40, h)
        uio.poke32(r + 44, d)
        uio.poke64(r + 48, offset)
        uio.poke32(r + 56, res)
        uio.poke32(r + 60, level)
        uio.poke32(r + 64, stride)
        uio.poke32(r + 68, layer_stride)
        return self.command(72)
    func ctx_attach(self, ctx, res):
        let r = self.ctx_cmd(CMD_CTX_ATTACH_RESOURCE, ctx)
        uio.poke32(r + 24, res)
        uio.poke32(r + 28, 0)
        return self.command(32)
    # guest memory behind a resource (one contiguous block), so the host can copy pixels in and out; returns the block ([segment id, address, bus address])
    func backing(self, res, bytes):
        let blk = uio.dma_alloc(bytes)
        let r = self.start_cmd(self.ctrl, CMD_ATTACH_BACKING)
        uio.poke32(r + 24, res)
        uio.poke32(r + 28, 1)
        uio.poke64(r + 32, blk[2])
        uio.poke32(r + 40, bytes)
        uio.poke32(r + 44, 0)
        if not self.command(48):
            return nil
        return blk
    # the host's copy of a 3D resource (a w x h box) into its backing memory (rows of w pixels)
    func read3d(self, ctx, res, w, h):
        let r = self.ctx_cmd(CMD_TRANSFER_FROM_HOST_3D, ctx)
        uio.poke32(r + 24, 0)
        uio.poke32(r + 28, 0)
        uio.poke32(r + 32, 0)
        uio.poke32(r + 36, w)
        uio.poke32(r + 40, h)
        uio.poke32(r + 44, 1)
        uio.poke64(r + 48, 0)
        uio.poke32(r + 56, res)
        uio.poke32(r + 60, 0)
        uio.poke32(r + 64, w * 4)
        uio.poke32(r + 68, 0)
        return self.command(72)
    # the guest memory behind a resource into the host's copy: the box (x, y, w, h), starting at byte `offset` of the memory, rows of `stride` bytes (for a buffer: h is 1, w the bytes)
    func write3d(self, ctx, res, w, h, stride, x = 0, y = 0, offset = 0):
        let r = self.ctx_cmd(CMD_TRANSFER_TO_HOST_3D, ctx)
        uio.poke32(r + 24, x)
        uio.poke32(r + 28, y)
        uio.poke32(r + 32, 0)
        uio.poke32(r + 36, w)
        uio.poke32(r + 40, h)
        uio.poke32(r + 44, 1)
        uio.poke64(r + 48, offset)
        uio.poke32(r + 56, res)
        uio.poke32(r + 60, 0)
        uio.poke32(r + 64, stride)
        uio.poke32(r + 68, 0)
        return self.command(72)
    # an existing block of guest memory ([segment id, address, bus address]) as the memory behind a resource too
    func backing_of(self, res, blk, bytes):
        let r = self.start_cmd(self.ctrl, CMD_ATTACH_BACKING)
        uio.poke32(r + 24, res)
        uio.poke32(r + 28, 1)
        uio.poke64(r + 32, blk[2])
        uio.poke32(r + 40, bytes)
        uio.poke32(r + 44, 0)
        return self.command(48)
    # ---- the desktop shown through the GPU: the screen memory is a texture, a quad with it is drawn (vertex + fragment shader) into the scanout surface ----
    # resources: 3 the scanout surface, 4 the texture (backed by the screen memory the desktop draws in), 6 the vertex buffer of the quad
    func setup3d(self):
        let W = self.w
        let H = self.h
        let ok = self.ctx_create(1, "sprint")
        ok = ok and self.res3d(3, vgl.TARGET_2D, vgl.FMT_B8G8R8X8, vgl.BIND_RENDER_TARGET | vgl.BIND_SCANOUT | vgl.BIND_SAMPLER_VIEW, W, H, 1)
        ok = ok and self.res3d(4, vgl.TARGET_2D, vgl.FMT_B8G8R8X8, vgl.BIND_SAMPLER_VIEW, W, H, 1)
        ok = ok and self.res3d(6, vgl.TARGET_BUFFER, vgl.FMT_R8_UNORM, vgl.BIND_VERTEX_BUFFER, 16384, 1)
        for r in [3, 4, 6]:
            ok = ok and self.ctx_attach(1, r)
        ok = ok and self.backing_of(4, self.blk, W * H * 4)
        let vbo = self.backing(6, 16384)
        self.vbo = vbo
        if not ok or vbo == nil:
            return false
        # the whole screen as a strip of two triangles: clip-space position, then the texture coordinate
        let verts = [-1.0, 1.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 0.0, 1.0, 1.0, 0.0, 0.0, 0.0, -1.0, -1.0, 0.0, 1.0, 0.0, 1.0, 0.0, 0.0, 1.0, -1.0, 0.0, 1.0, 1.0, 1.0, 0.0, 0.0]
        for i in range(len(verts)):
            uio.poke32(vbo[1] + 4 * i, vgl.fbits(verts[i]))
        ok = ok and self.write3d(1, 6, 16384, 1, 16384)
        let words = vgl.create_surface(4, 3, vgl.FMT_B8G8R8X8)
        let seq = [vgl.create_blend(10, false), vgl.bind_object(vgl.OBJ_BLEND, 10), vgl.create_dsa(11), vgl.bind_object(vgl.OBJ_DSA, 11), vgl.create_rasterizer(12),
                   vgl.bind_object(vgl.OBJ_RASTERIZER, 12), vgl.create_shader(13, vgl.SHADER_VERTEX, vgl.VS_QUAD), vgl.bind_shader(13, vgl.SHADER_VERTEX),
                   vgl.create_shader(14, vgl.SHADER_FRAGMENT, vgl.FS_QUAD), vgl.bind_shader(14, vgl.SHADER_FRAGMENT), vgl.create_shader(20, vgl.SHADER_FRAGMENT, vgl.FS_KEYED), vgl.create_shader(22, vgl.SHADER_FRAGMENT, vgl.FS_LAYER), vgl.create_blend(21, true),
                   vgl.create_vertex_elements(15, [[0, 0, vgl.FMT_R32G32B32A32_FLOAT], [16, 0, vgl.FMT_R32G32B32A32_FLOAT]]), vgl.bind_object(vgl.OBJ_VERTEX_ELEMENTS, 15),
                   vgl.set_vertex_buffer(32, 0, 6), vgl.set_viewport(W, H), vgl.create_sampler_view(16, 4, vgl.FMT_B8G8R8X8), vgl.create_sampler_state(17, 0),
                   vgl.set_sampler_view(vgl.SHADER_FRAGMENT, 0, 16), vgl.bind_sampler_state(vgl.SHADER_FRAGMENT, 0, 17)]
        for part in seq:
            for w in part:
                words.append(w)
        ok = ok and self.submit3d(1, words)
        ok = ok and self.write3d(1, 4, W, H, W * 4)
        ok = ok and self.draw3d()
        ok = ok and self.scanout_res(3, W, H)
        self.on3d = ok
        return ok
    func draw3d(self):
        let words = vgl.set_framebuffer(4)
        let parts = []
        if self.surf != nil:
            # a program's own picture first (its buffer object, sampled by the GPU as it is), then the desktop over it with holes (the colour key) where the picture shows
            parts = [vgl.bind_shader(14, vgl.SHADER_FRAGMENT), vgl.set_sampler_view(vgl.SHADER_FRAGMENT, 0, self.surf[0]), vgl.draw(vgl.PRIM_TRIANGLE_STRIP, 4, 4),
                     vgl.bind_shader(20, vgl.SHADER_FRAGMENT), vgl.set_sampler_view(vgl.SHADER_FRAGMENT, 0, 16), vgl.draw(vgl.PRIM_TRIANGLE_STRIP, 0, 4)]
        else:
            parts = [vgl.bind_shader(14, vgl.SHADER_FRAGMENT), vgl.set_sampler_view(vgl.SHADER_FRAGMENT, 0, 16), vgl.draw(vgl.PRIM_TRIANGLE_STRIP, 0, 4)]
        for part in parts:
            for w in part:
                words.append(w)
        return self.submit3d(1, words)
    # a program's buffer object (resource `res`, B8G8R8X8, `flip`: the rows are bottom first) is shown in the rectangle x y w h of the screen, under the desktop; nil res: no longer
    func set_surface(self, res, x, y, w, h, flip):
        let old = self.surf_rect
        if res == nil or res == 0:
            self.surf = nil
            self.surf_rect = nil
        else:
            if not (res in self.views):
                if not self.ctx_attach(1, res):
                    return false
                let handle = 30 + len(self.views)
                if not self.submit3d(1, vgl.create_sampler_view(handle, res, vgl.FMT_B8G8R8X8)):
                    return false
                self.views[res] = handle
            self.surf = [self.views[res]]
            self.surf_rect = [x, y, w, h]
            let x0 = -1.0 + 2.0 * x / self.w
            let x1 = -1.0 + 2.0 * (x + w) / self.w
            let y0 = -1.0 + 2.0 * y / self.h
            let y1 = -1.0 + 2.0 * (y + h) / self.h
            let v0 = 1.0 if flip else 0.0
            let v1 = 0.0 if flip else 1.0
            let verts = [x0, y0, 0.0, 1.0, 0.0, v0, 0.0, 0.0, x1, y0, 0.0, 1.0, 1.0, v0, 0.0, 0.0, x0, y1, 0.0, 1.0, 0.0, v1, 0.0, 0.0, x1, y1, 0.0, 1.0, 1.0, v1, 0.0, 0.0]
            for i in range(len(verts)):
                uio.poke32(self.vbo[1] + 128 + 4 * i, vgl.fbits(verts[i]))
            if not self.write3d(1, 6, 16384, 1, 16384):
                return false
        if not self.draw3d():
            return false
        # what changed on the screen: the old and the new rectangle
        let r = self.surf_rect if self.surf_rect != nil else old
        if r == nil:
            return true
        let rx = r[0]
        let ry = r[1]
        let rw = r[2]
        let rh = r[3]
        if old != nil and self.surf_rect != nil:
            rx = old[0] if old[0] < rx else rx
            ry = old[1] if old[1] < ry else ry
            rw = (old[0] + old[2] if old[0] + old[2] > r[0] + r[2] else r[0] + r[2]) - rx
            rh = (old[1] + old[3] if old[1] + old[3] > r[1] + r[3] else r[1] + r[3]) - ry
        elif old != nil:
            rx = old[0]
            ry = old[1]
            rw = old[2]
            rh = old[3]
        return self.flush3d_only(rx, ry, rw, rh)
    # ---- window layers: textures with an alpha channel the desktop's windows are drawn into; the GPU stacks them (placement, order and alpha are cheap to change) ----
    # a layer texture of w x h pixels (B8G8R8A8); returns the DMA block the client fills (and then announces with layer_up)
    func layer_new(self, id, w, h, opaque = false):
        if id in self.layers:
            self.layer_free(id)
        let res = 300 + id
        let fmt = vgl.FMT_B8G8R8X8 if opaque else vgl.FMT_B8G8R8A8
        let ok = self.res3d(res, vgl.TARGET_2D, fmt, vgl.BIND_SAMPLER_VIEW, w, h, 1)
        ok = ok and self.ctx_attach(1, res)
        let blk = uio.dma_alloc(w * h * 4)
        ok = ok and blk != nil and self.backing_of(res, blk, w * h * 4)
        ok = ok and self.submit3d(1, vgl.create_sampler_view(100 + id, res, fmt))
        if not ok:
            return nil
        self.layers[id] = {res: res, view: 100 + id, w: w, h: h, blk: blk}
        return blk
    func layer_free(self, id):
        let l = self.layers[id]
        if l == nil:
            return nil
        self.layers[id] = nil
        self.ctx_detach(1, l.res)
        self.res_unref(l.res)                            # (the host forgets the texture and its backing)
        return l.blk                                     # (the caller lets go of the memory)
    # the layer's whole picture comes from memory at `va` (a decoded video frame: B, G, R, 0 words) and goes to the texture
    func layer_blit(self, id, va):
        let l = self.layers[id]
        if l == nil:
            return false
        uio.memcpy(l.blk[1], va, l.w * l.h * 4)
        return self.layer_up(id, 0, 0, l.w, l.h)
    # the pixels of a rectangle of the layer's memory go to the texture
    func layer_up(self, id, x, y, w, h):
        let l = self.layers[id]
        if l == nil:
            return false
        if x < 0:
            w += x
            x = 0
        if y < 0:
            h += y
            y = 0
        if x + w > l.w:
            w = l.w - x
        if y + h > l.h:
            h = l.h - y
        if w <= 0 or h <= 0:
            return true
        return self.write3d(1, l.res, w, h, l.w * 4, x, y, y * l.w * 4 + x * 4)
    # the stack, bottom first: entries [kind, id, x, y, w, h, alpha 0..255, flip]; kind "L": a layer, "R": a program's buffer object (resource number); drawn into the scanout surface, then flushed
    func compose(self, entries):
        if len(entries) > 120:
            entries = entries.slice(0, 120)
        self.has_ext = false
        for e in entries:
            if e[0] == "R" or e[1] >= 5000:
                self.has_ext = true
        let words = vgl.set_framebuffer(4)
        let parts = [vgl.clear_color(0.2, 0.2, 0.2, 1.0), vgl.bind_object(vgl.OBJ_BLEND, 21), vgl.bind_shader(22, vgl.SHADER_FRAGMENT)]
        let k = 0
        for e in entries:
            let view = nil
            if e[0] == "L":
                let l = self.layers[e[1]]
                if l == nil:
                    continue
                view = l.view
            else:
                if not (e[1] in self.views):
                    if not self.ctx_attach(1, e[1]):
                        continue
                    let handle = 30 + len(self.views)
                    if not self.submit3d(1, vgl.create_sampler_view(handle, e[1], vgl.FMT_B8G8R8X8)):
                        continue
                    self.views[e[1]] = handle
                view = self.views[e[1]]
            let x = e[2]
            let y = e[3]
            let w = e[4]
            let h = e[5]
            let a = e[6] / 255.0
            let x0 = -1.0 + 2.0 * x / self.w
            let x1 = -1.0 + 2.0 * (x + w) / self.w
            let y0 = -1.0 + 2.0 * y / self.h
            let y1 = -1.0 + 2.0 * (y + h) / self.h
            let v0 = 1.0 if e[7] else 0.0
            let v1 = 0.0 if e[7] else 1.0
            let verts = [x0, y0, 0.0, 1.0, 0.0, v0, a, 0.0, x1, y0, 0.0, 1.0, 1.0, v0, a, 0.0, x0, y1, 0.0, 1.0, 0.0, v1, a, 0.0, x1, y1, 0.0, 1.0, 1.0, v1, a, 0.0]
            for i in range(32):
                uio.poke32(self.vbo[1] + 256 + 128 * k + 4 * i, vgl.fbits(verts[i]))
            parts.append(vgl.set_sampler_view(vgl.SHADER_FRAGMENT, 0, view))
            parts.append(vgl.draw(vgl.PRIM_TRIANGLE_STRIP, 8 + 4 * k, 4))
            k += 1
        if not self.write3d(1, 6, 256 + 128 * k, 1, 16384):
            return false
        for part in parts:
            for w in part:
                words.append(w)
        # (the desktop's own state is restored for the legacy path)
        for part in [vgl.bind_object(vgl.OBJ_BLEND, 10), vgl.bind_shader(14, vgl.SHADER_FRAGMENT), vgl.set_sampler_view(vgl.SHADER_FRAGMENT, 0, 16)]:
            for w in part:
                words.append(w)
        if not self.submit3d(1, words):
            return false
        return self.flush3d_only(0, 0, self.w, self.h)
    # the scanout surface is flushed (the quads were drawn already)
    func flush3d_only(self, x, y, w, h):
        if x < 0:
            w += x
            x = 0
        if y < 0:
            h += y
            y = 0
        if x + w > self.w:
            w = self.w - x
        if y + h > self.h:
            h = self.h - y
        if w <= 0 or h <= 0:
            return true
        let r = self.start_cmd(self.ctrl, CMD_RESOURCE_FLUSH)
        uio.poke32(r + 24, x)
        uio.poke32(r + 28, y)
        uio.poke32(r + 32, w)
        uio.poke32(r + 36, h)
        uio.poke32(r + 40, 3)
        uio.poke32(r + 44, 0)
        return self.command(48)
    # show the rectangle: the new pixels go to the texture, the quad is drawn again, the scanout surface is flushed
    func flush3d(self, x, y, w, h):
        if x < 0:
            w += x
            x = 0
        if y < 0:
            h += y
            y = 0
        if x >= self.w or y >= self.h:
            return nil
        if x + w > self.w:
            w = self.w - x
        if y + h > self.h:
            h = self.h - y
        if w <= 0 or h <= 0:
            return nil
        if not self.write3d(1, 4, w, h, self.w * 4, x, y, y * self.w * 4 + x * 4):
            return nil
        if not self.draw3d():
            return nil
        let r = self.start_cmd(self.ctrl, CMD_RESOURCE_FLUSH)
        uio.poke32(r + 24, x)
        uio.poke32(r + 28, y)
        uio.poke32(r + 32, w)
        uio.poke32(r + 36, h)
        uio.poke32(r + 40, 3)
        uio.poke32(r + 44, 0)
        self.command(48)
    # a check: the scanout surface read back must equal the screen memory (samples on a grid); returns [equal, sampled]
    func verify3d(self):
        if self.back3 == nil:
            self.back3 = self.backing(3, self.w * self.h * 4)
        if self.back3 == nil or not self.read3d(1, 3, self.w, self.h):
            return [0, 0]
        let same = 0
        let n = 0
        let keyed = 0
        let shown = 0
        for y in range(3, self.h, 37):
            for x in range(5, self.w, 41):
                let want = uio.peek32(self.blk[1] + 4 * (y * self.w + x)) & 0xffffff
                let got = uio.peek32(self.back3[1] + 4 * (y * self.w + x)) & 0xffffff
                if want == 0xFF00FF and (self.surf != nil or self.has_ext):
                    keyed += 1                                   # a hole of the desktop: the program's picture must show here (and not be the key itself)
                    if got != 0xFF00FF:
                        shown += 1
                else:
                    n += 1
                    if got == want:
                        same += 1
                    elif self.first_bad == nil:
                        self.first_bad = [x, y, got, want]
        return [same, n, keyed, shown]
    # the pixels (0xRRGGBB as text) of the scanout surface at the given "x", "y", "x", "y"... of the GPU's own picture
    func probe(self, xy):
        if self.back3 == nil:
            self.back3 = self.backing(3, self.w * self.h * 4)
        let out = []
        if self.back3 == nil or not self.read3d(1, 3, self.w, self.h):
            return out
        for i in range(0, len(xy) - 1, 2):
            let x = to_int(xy[i])
            let y = to_int(xy[i + 1])
            out.append(to_string(uio.peek32(self.back3[1] + 4 * (y * self.w + x)) & 0xffffff))
        return out
    func pixel(self, blk, x, y):
        return uio.peek32(blk[1] + 4 * (y * self.w + x)) & 0xffffff
    # a command buffer: `words` is an array of 32-bit words (virgl commands, made by os/drivers/vgl.sp)
    func submit3d(self, ctx, words):
        let r = self.ctx_cmd(CMD_SUBMIT_3D, ctx)
        uio.poke32(r + 24, len(words) * 4)
        uio.poke32(r + 28, 0)
        for i in range(len(words)):
            uio.poke32(r + 32 + 4 * i, words[i])
        return self.command(32 + 4 * len(words))
    # ---- for Linux programs (the DRM node of linuxd): command buffers of any size, capsets, freeing ----
    func big_block(self):
        if self.big == nil:
            self.big = uio.dma_alloc(131072)
        return self.big
    # the same without waiting for the host (4 buffers in flight): the host works while the caller goes on; sync() waits for everything posted
    func submit3d_async(self, ctx, addr, nbytes):
        if nbytes > 120000:
            return false
        if self.abig == nil:
            self.abig = [uio.dma_alloc(131072), uio.dma_alloc(131072), uio.dma_alloc(131072), uio.dma_alloc(131072)]
        if self.apend >= 4:
            self.ctrl.wait_idle()
            self.apend = 0
        let k = self.apos % 4
        self.apos += 1
        self.apend += 1
        let b = self.abig[k]
        for i in range(0, 24, 4):
            uio.poke32(b[1] + i, 0)
        uio.poke32(b[1], CMD_SUBMIT_3D)
        uio.poke32(b[1] + 16, ctx)
        uio.poke32(b[1] + 24, nbytes)
        uio.poke32(b[1] + 28, 0)
        uio.memcpy(b[1] + 32, addr, nbytes)
        self.ctrl.post(1 + k, 32 + nbytes, 24, b[2], b[2] + 122880)
        return true
    func sync(self):
        self.apend = 0
        return self.ctrl.wait_idle()
    # a command buffer of `nbytes` bytes already in memory at `addr` (up to 120000 bytes)
    func submit3d_mem(self, ctx, addr, nbytes):
        if nbytes > 120000:
            return false
        let b = self.big_block()
        for i in range(0, 24, 4):
            uio.poke32(b[1] + i, 0)
        uio.poke32(b[1], CMD_SUBMIT_3D)
        uio.poke32(b[1] + 16, ctx)
        uio.poke32(b[1] + 24, nbytes)
        uio.poke32(b[1] + 28, 0)
        uio.memcpy(b[1] + 32, addr, nbytes)
        if not self.ctrl.submit(32 + nbytes, 24, b[2], b[2] + 122880):
            return false
        return uio.peek32(b[1] + 122880) == RESP_OK
    # the capset `id` of version `ver` into memory at `addr` (at most `max` bytes); returns the number of bytes, or -1
    func capset(self, id, ver, addr, max):
        let b = self.big_block()
        for i in range(0, 24, 4):
            uio.poke32(b[1] + i, 0)
        uio.poke32(b[1], CMD_GET_CAPSET)
        uio.poke32(b[1] + 24, id)
        uio.poke32(b[1] + 28, ver)
        let want = 24
        for c in self.capsets:
            if c[0] == id:
                want = 24 + c[2]
        if want > 8192:
            return -2
        if not self.ctrl.submit(32, want, b[2], b[2] + 122880):
            return -3
        if uio.peek32(b[1] + 122880) != 0x1103:                       # RESP_OK_CAPSET
            return -1000 - uio.peek32(b[1] + 122880)
        let n = want - 24
        if n > max:
            n = max
        uio.memcpy(addr, b[1] + 122880 + 24, n)
        return n
    func ctx_detach(self, ctx, res):
        let r = self.ctx_cmd(CMD_CTX_DETACH_RESOURCE, ctx)
        uio.poke32(r + 24, res)
        uio.poke32(r + 28, 0)
        return self.command(32)
    func res_unref(self, res):
        let r = self.start_cmd(self.ctrl, CMD_RESOURCE_UNREF)
        uio.poke32(r + 24, res)
        uio.poke32(r + 28, 0)
        return self.command(32)
    # shows a 3D resource (instead of the 2D screen resource) on scanout 0
    func scanout_res(self, res, w, h):
        let r = self.start_cmd(self.ctrl, CMD_SET_SCANOUT)
        uio.poke32(r + 24, 0)
        uio.poke32(r + 28, 0)
        uio.poke32(r + 32, w)
        uio.poke32(r + 36, h)
        uio.poke32(r + 40, 0)
        uio.poke32(r + 44, res)
        if not self.command(48):
            return false
        r = self.start_cmd(self.ctrl, CMD_RESOURCE_FLUSH)
        uio.poke32(r + 24, 0)
        uio.poke32(r + 28, 0)
        uio.poke32(r + 32, w)
        uio.poke32(r + 36, h)
        uio.poke32(r + 40, res)
        uio.poke32(r + 44, 0)
        return self.command(48)
    func flush(self, x, y, w, h):
        if x < 0:
            w += x
            x = 0
        if y < 0:
            h += y
            y = 0
        if x >= self.w or y >= self.h:
            return nil
        if x + w > self.w:
            w = self.w - x
        if y + h > self.h:
            h = self.h - y
        if w <= 0 or h <= 0:
            return nil
        let r = self.start_cmd(self.ctrl, CMD_TRANSFER_TO_HOST_2D)
        uio.poke32(r + 24, x)
        uio.poke32(r + 28, y)
        uio.poke32(r + 32, w)
        uio.poke32(r + 36, h)
        uio.poke64(r + 40, y * self.w * 4 + x * 4)
        uio.poke32(r + 48, RES_SCREEN)
        uio.poke32(r + 52, 0)
        if not self.command(56):
            return nil
        r = self.start_cmd(self.ctrl, CMD_RESOURCE_FLUSH)
        uio.poke32(r + 24, x)
        uio.poke32(r + 28, y)
        uio.poke32(r + 32, w)
        uio.poke32(r + 36, h)
        uio.poke32(r + 40, RES_SCREEN)
        uio.poke32(r + 44, 0)
        self.command(48)
    # ---- the hardware cursor ----
    func cursor_cmd(self, type, res):
        if self.curq == nil:
            return nil
        let r = self.start_cmd(self.curq, type)
        uio.poke32(r + 24, 0)                     # scanout 0
        uio.poke32(r + 28, self.cursor_x)
        uio.poke32(r + 32, self.cursor_y)
        uio.poke32(r + 36, 0)
        uio.poke32(r + 40, res)
        uio.poke32(r + 44, self.cursor_hot[0])
        uio.poke32(r + 48, self.cursor_hot[1])
        uio.poke32(r + 52, 0)
        self.curq.submit(56, 0)
    # the pointer image: a 24x24 canvas of 0xRRGGBB words, 0xFF00FF transparent, placed into a 64x64 ARGB resource
    func set_cursor_image(self, src_va, hot_x, hot_y):
        if self.curq == nil:
            return false
        if self.cursor_blk == nil:
            self.cursor_blk = uio.dma_alloc(64 * 64 * 4)
            let r = self.start_cmd(self.ctrl, CMD_RESOURCE_CREATE_2D)
            uio.poke32(r + 24, RES_CURSOR)
            uio.poke32(r + 28, FMT_B8G8R8A8)
            uio.poke32(r + 32, 64)
            uio.poke32(r + 36, 64)
            if not self.command(40):
                return false
            r = self.start_cmd(self.ctrl, CMD_ATTACH_BACKING)
            uio.poke32(r + 24, RES_CURSOR)
            uio.poke32(r + 28, 1)
            uio.poke64(r + 32, self.cursor_blk[2])
            uio.poke32(r + 40, 64 * 64 * 4)
            uio.poke32(r + 44, 0)
            if not self.command(48):
                return false
        let base = self.cursor_blk[1]
        for i in range(64 * 64):
            uio.poke32(base + 4 * i, 0)
        for y in range(24):
            for x in range(24):
                let px = uio.peek32(src_va + 4 * (y * 24 + x)) & 0xFFFFFF
                if px != 0xFF00FF:
                    uio.poke32(base + 4 * (y * 64 + x), 0xFF000000 | px)
        let r2 = self.start_cmd(self.ctrl, CMD_TRANSFER_TO_HOST_2D)
        uio.poke32(r2 + 24, 0)
        uio.poke32(r2 + 28, 0)
        uio.poke32(r2 + 32, 64)
        uio.poke32(r2 + 36, 64)
        uio.poke64(r2 + 40, 0)
        uio.poke32(r2 + 48, RES_CURSOR)
        uio.poke32(r2 + 52, 0)
        if not self.command(56):
            return false
        self.cursor_hot = [hot_x, hot_y]
        self.cursor_ready = true
        self.cursor_cmd(CMD_UPDATE_CURSOR, RES_CURSOR)
        return true
    func cursor_move(self, x, y):
        self.cursor_x = x
        self.cursor_y = y
        if self.cursor_ready:
            self.cursor_cmd(CMD_MOVE_CURSOR, RES_CURSOR)
