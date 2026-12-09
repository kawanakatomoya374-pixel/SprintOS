# vgl: encoders for VirGL command buffers (the 3D command stream QEMU's virtio-gpu-gl executes with the host's OpenGL), after virgl_protocol.h of the Mesa project.
# Every function returns an array of 32-bit words to append to a command list; vgpu.Gpu.submit3d(ctx, words) sends the list. Pure computation: no hardware access.
const CMD_CREATE_OBJECT = 1
const CMD_BIND_OBJECT = 2
const CMD_SET_FRAMEBUFFER_STATE = 5
const CMD_CLEAR = 7

export const OBJ_SURFACE = 8
export const FMT_B8G8R8A8 = 1
export const FMT_B8G8R8X8 = 2
export const BIND_RENDER_TARGET = 2
export const BIND_SAMPLER_VIEW = 8
export const BIND_SCANOUT = 1 << 18
export const CLEAR_COLOR0 = 4

func header(cmd, obj, n):
    return cmd | (obj << 8) | (n << 16)

# the bits of an IEEE-754 single for a number (colours: 0.0 to 1.0)
export func fbits(x):
    if x == 0:
        return 0
    let sign = 0
    let m = x
    if m < 0:
        sign = 1 << 31
        m = 0 - m
    let e = 0
    while m >= 2:
        m = m / 2
        e += 1
    while m < 1:
        m = m * 2
        e -= 1
    let frac = to_int((m - 1) * 8388608 + 0.5)
    if frac >= 8388608:
        frac = 0
        e += 1
    return sign | ((e + 127) << 23) | frac

# a surface object on a resource, so it can be rendered to
export func create_surface(handle, res, fmt):
    return [header(CMD_CREATE_OBJECT, OBJ_SURFACE, 5), handle, res, fmt, 0, 0]

# the framebuffer: one colour buffer (a surface handle), no depth
export func set_framebuffer(cbuf):
    return [header(CMD_SET_FRAMEBUFFER_STATE, 0, 3), 1, 0, cbuf]

export func clear_color(r, g, b, a):
    return [header(CMD_CLEAR, 0, 8), CLEAR_COLOR0, fbits(r), fbits(g), fbits(b), fbits(a), 0, 0, 0]

# ---- state objects, shaders, vertex buffers, textures and draws: what a textured quad needs (the encodings follow virgl_encode.c / virgl_protocol.h) ----
const CMD_SET_VIEWPORT_STATE = 4
const CMD_SET_VERTEX_BUFFERS = 6
const CMD_DRAW_VBO = 8
const CMD_SET_SAMPLER_VIEWS = 10
const CMD_BIND_SAMPLER_STATES = 18
const CMD_BIND_SHADER = 31
export const OBJ_BLEND = 1
export const OBJ_RASTERIZER = 2
export const OBJ_DSA = 3
export const OBJ_SHADER = 4
export const OBJ_VERTEX_ELEMENTS = 5
export const OBJ_SAMPLER_VIEW = 6
export const OBJ_SAMPLER_STATE = 7
export const SHADER_VERTEX = 0
export const SHADER_FRAGMENT = 1
export const FMT_R32G32_FLOAT = 29
export const FMT_R32G32B32A32_FLOAT = 31
export const FMT_R8_UNORM = 64
export const TARGET_BUFFER = 0
export const TARGET_2D = 2
export const BIND_VERTEX_BUFFER = 1 << 4
export const PRIM_TRIANGLES = 4
export const PRIM_TRIANGLE_STRIP = 5

# blend: off (the source replaces what is there); with `alpha` true the usual source-alpha blending
export func create_blend(handle, alpha):
    let rt0 = 0xF << 27
    if alpha:
        rt0 = 1 | (3 << 4) | (0x13 << 9) | (3 << 17) | (0x13 << 22) | (0xF << 27)      # ADD, SRC_ALPHA, INV_SRC_ALPHA for colour and alpha
    let w = [header(CMD_CREATE_OBJECT, OBJ_BLEND, 11), handle, 0, 0, rt0]
    for i in range(7):
        w.append(0)
    return w

# depth and stencil tests off
export func create_dsa(handle):
    return [header(CMD_CREATE_OBJECT, OBJ_DSA, 5), handle, 0, 0, 0, 0]

# fill, no culling, depth clip on
export func create_rasterizer(handle):
    return [header(CMD_CREATE_OBJECT, OBJ_RASTERIZER, 9), handle, 2, fbits(1.0), 0, 0, fbits(1.0), 0, 0, 0]

export func bind_object(type, handle):
    return [header(CMD_BIND_OBJECT, type, 1), handle]

# a shader from TGSI text
export func create_shader(handle, type, text):
    let n = len(text) + 1
    let words = (n + 3) // 4
    let out = [header(CMD_CREATE_OBJECT, OBJ_SHADER, 5 + words), handle, type, n, 300, 0]
    let bytes = []
    for cp in text.codepoints():
        bytes.append(cp)
    bytes.append(0)
    while len(bytes) % 4 != 0:
        bytes.append(0)
    for i in range(words):
        out.append(bytes[4 * i] | (bytes[4 * i + 1] << 8) | (bytes[4 * i + 2] << 16) | (bytes[4 * i + 3] << 24))
    return out

export func bind_shader(handle, type):
    return [header(CMD_BIND_SHADER, 0, 2), handle, type]

# vertex elements: each [offset, vertex buffer index, format]
export func create_vertex_elements(handle, elems):
    let out = [header(CMD_CREATE_OBJECT, OBJ_VERTEX_ELEMENTS, 1 + 4 * len(elems)), handle]
    for e in elems:
        out.append(e[0])
        out.append(0)
        out.append(e[1])
        out.append(e[2])
    return out

export func set_vertex_buffer(stride, offset, res):
    return [header(CMD_SET_VERTEX_BUFFERS, 0, 3), stride, offset, res]

# the whole w x h surface, y pointing down on the screen
export func set_viewport(w, h):
    return [header(CMD_SET_VIEWPORT_STATE, 0, 7), 0, fbits(w / 2.0), fbits(0.0 - h / 2.0), fbits(0.5), fbits(w / 2.0), fbits(h / 2.0), fbits(0.5)]

export func create_sampler_view(handle, res, fmt):
    return [header(CMD_CREATE_OBJECT, OBJ_SAMPLER_VIEW, 6), handle, res, fmt, 0, 0, 0 | (1 << 3) | (2 << 6) | (3 << 9)]

# clamp to the edge; filter 0 nearest, 1 linear
export func create_sampler_state(handle, filter):
    return [header(CMD_CREATE_OBJECT, OBJ_SAMPLER_STATE, 9), handle, 2 | (2 << 3) | (2 << 6) | (filter << 9) | (2 << 11) | (filter << 13), 0, 0, 0, 0, 0, 0, 0]

export func set_sampler_view(shader_type, slot, view):
    return [header(CMD_SET_SAMPLER_VIEWS, 0, 3), shader_type, slot, view]

export func bind_sampler_state(shader_type, slot, state):
    return [header(CMD_BIND_SAMPLER_STATES, 0, 3), shader_type, slot, state]

export func draw(mode, start, count):
    return [header(CMD_DRAW_VBO, 0, 12), start, count, mode, 0, 1, 0, 0, 0, 0, 0, count - 1, 0]

# the shaders of a textured quad: positions pass through, the colour is the texel
export const VS_QUAD = "VERT\nDCL IN[0]\nDCL IN[1]\nDCL OUT[0], POSITION\nDCL OUT[1], GENERIC[0]\n  0: MOV OUT[0], IN[0]\n  1: MOV OUT[1], IN[1]\n  2: END\n"
export const FS_QUAD = "FRAG\nDCL IN[0], GENERIC[0], PERSPECTIVE\nDCL OUT[0], COLOR\nDCL SAMP[0]\nDCL SVIEW[0], 2D, FLOAT\n  0: TEX OUT[0], IN[0], SAMP[0], 2D\n  1: END\n"
# the same, but texels of the colour key (magenta, 1 0 1) are not drawn: the desktop leaves holes where a program's own picture (a game's buffer drawn first) is to show
export const FS_KEYED = "FRAG\nDCL IN[0], GENERIC[0], PERSPECTIVE\nDCL OUT[0], COLOR\nDCL SAMP[0]\nDCL SVIEW[0], 2D, FLOAT\nDCL TEMP[0..1]\nIMM[0] FLT32 { 1.0000, 0.0000, 1.0000, 0.0000}\n  0: TEX TEMP[0], IN[0], SAMP[0], 2D\n  1: SEQ TEMP[1], TEMP[0], IMM[0]\n  2: MUL TEMP[1].x, TEMP[1].xxxx, TEMP[1].yyyy\n  3: MUL TEMP[1].x, TEMP[1].xxxx, TEMP[1].zzzz\n  4: KILL_IF -TEMP[1].xxxx\n  5: MOV OUT[0], TEMP[0]\n  6: END\n"

# a window layer: the texel with its own alpha, times the alpha (0..1) the layer carries in the third texture coordinate
export const FS_LAYER = "FRAG\nDCL IN[0], GENERIC[0], PERSPECTIVE\nDCL OUT[0], COLOR\nDCL SAMP[0]\nDCL SVIEW[0], 2D, FLOAT\nDCL TEMP[0]\n  0: TEX TEMP[0], IN[0], SAMP[0], 2D\n  1: MUL TEMP[0].w, TEMP[0].wwww, IN[0].zzzz\n  2: MOV OUT[0], TEMP[0]\n  3: END\n"
