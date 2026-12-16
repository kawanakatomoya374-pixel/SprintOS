# Sprint OS: guid, the GUI server, a ring-3 process. It owns the framebuffer (mapped by the kernel), reads keyboard and
# mouse events through the input system call, draws the window system (wm) with its built-in applications, and serves
# other processes over messages (name "gui", see guiclient.sp): a client draws into a buffer it shares with guid, guid frames
# the window and sends the pointer and keyboard events back. The kernel knows nothing about windows.
import gdev
import ipc
import fsclient
import io
import json
import gui
import gfx
import guiplus as gp
import proc
import vfs
import wm
import shellx
import chatui
import aimodels
import psys
import urtc as rtc
import clockfmt
import vt
import vtterm
import sslcore
import sys as lang
import uinput
import mediaui
import ime
import str
import hash

func log(s):
    print("[guid] " .. s)
    io.flush()

# the display: the GPU server (gpud, a VirtIO-GPU) if the machine has one, else the kernel's framebuffer
let gpu = nil
let lay_on = false                # the GPU composes the desktop from layers (a picture of its own for each window): VirGL 3D
let lay = {}                      # layer id -> {canvas, va, w, h}
let lay_frames = {}               # layer id of a window -> its Frame
let lay_ids = []                  # the keys of lay_frames
let lay_was = false               # the last picture was drawn through the layers
let lay_next = 10
let lay_sig = ""
let lay_stale = true              # every layer must be drawn again (the desktop was drawn the old way for a while)
let vid_views = []                # the video players' views that the GPU draws as layers of their own
let lay_shadow = true             # the GPU draws the effects: a soft shadow under each window, inactive windows a little translucent, animations
let lay_anim = {}                 # layer id of a window -> the animation it plays {t0, dur, from, to, a0, a1, kind}
let lay_last = {}                 # layer id -> [visible, state, x, y, w, h] as of the last stack
let lay_ghosts = []               # windows that were closed and fade out: {id, rect, t0}
let lay_busy = false              # an animation is running (the frame tick stays at 20 ms)
let icon_i = 0                    # desktop icons placed so far
let xdisp = nil
let programs = {}                 # the openers of the programs by their menu label
let lay_testwin = nil
let lay_tick = 0
let lay_t0 = 0                    # when the last layered picture was started
let lay_prev = 0                  # and the one before (the pictures of an animation come this far apart)
let lay_cycle = 0                 # the step of the animation test
let lay_force = false             # a program's own picture changed: compose again
let held = []                     # messages that came while the GPU server was asked something
let info = nil
let gpu_pid = nil
let fb_va = 0                    # where the GPU's pixel memory is mapped here
for i in range(20):
    gpu_pid = ipc.lookup("gpu")
    if gpu_pid != nil:
        break
    psys.sleep_ms(50)
if gpu_pid != nil:
    io.flush()
    ipc.send(gpu_pid, "info")
    while true:
        let m = ipc.recv_from()
        if m[0] != gpu_pid:
            continue
        let r = m[1].split("\t")
        if r[0] == "ok":
            let seg = ipc.shm_open(to_int(r[4]))
            fb_va = seg[0]
            gdev.fb_use(seg[0], to_int(r[1]), to_int(r[2]), to_int(r[3]))
            info = [to_int(r[1]), to_int(r[2])]
            gpu = gpu_pid
            lay_on = len(r) > 5 and r[5] == "1"
            log("display: VirtIO-GPU through gpud")
        else:
            log("no GPU (" .. r[2] .. "): using the kernel framebuffer")
        break
if info == nil:
    info = gdev.fb_map()
if info == nil:
    log("no framebuffer")
    psys.exit(1)
let W = info[0]
let H = info[1]
if gpu != nil:
    ipc.send(gpu_pid, "watch")        # (no reply: gpud tells when the host display changes its size)
log("screen " .. to_string(W) .. "x" .. to_string(H))

let fs = vfs.FS()
let kernel = proc.Kernel(fs)
let shell = proc.Shell(kernel)
fs.mkdir("/home/user", true)
fs.mkdir("/etc", true)
fs.write("/etc/motd", "Welcome to Sprint OS.\nEverything you see - the drivers, the shell and this desktop - is written in Sprint.")
fs.write("/home/user/hello.txt", "Hello, world!")
fs.chdir("/home/user")

func hw_uname(sys, args):
    sys.print("SprintOS 0.2 x86_64 (Sprint " .. sys_version() .. ")")

func sys_version():
    return lang.version

func hw_free(sys, args):
    let m = gdev.mem_info()
    sys.print("total " .. to_string(m[0] // 1048576) .. " MiB, free " .. to_string(m[1] // 1048576) .. " MiB")

func hw_uptime(sys, args):
    sys.print("up " .. to_string(psys.ms() // 1000) .. " s")

func hw_date(sys, args):
    sys.print(rtc.date_text())

func hw_poweroff(sys, args):
    log("poweroff")
    gdev.poweroff()

func hw_reboot(sys, args):
    log("reboot")
    gdev.reboot()

func hw_motd(sys, args):
    for l in fs.read("/etc/motd").split("\n"):
        sys.print(l)

shell.install("uname", hw_uname)
shell.install("free", hw_free)
shell.install("uptime", hw_uptime)
shell.install("date", hw_date)
shell.install("poweroff", hw_poweroff)
shell.install("reboot", hw_reboot)
shell.install("motd", hw_motd)

# the disk: the file system server (fsd) is another process; these commands talk to it over messages
let disk = nil
func disk_conn():
    if disk == nil:
        disk = fsclient.connect(1500)
    return disk

func disk_path(args, i, default):
    return args[i] if len(args) > i else default

func hw_dls(sys, args):
    try:
        for e in disk_conn().listdir(disk_path(args, 0, "/")):
            sys.print(("d " if e.kind == "dir" else "- ") .. to_string(e.size) .. "\t" .. e.name)
    catch e:
        sys.print("dls: " .. e.message)

func hw_dcat(sys, args):
    try:
        for l in disk_conn().read_file(disk_path(args, 0, "/")).split("\n"):
            sys.print(l)
    catch e:
        sys.print("dcat: " .. e.message)

func hw_dput(sys, args):
    if len(args) < 2:
        sys.print("usage: dput PATH TEXT...")
        return nil
    try:
        disk_conn().write_file(args[0], args.slice(1, len(args)).join(" ") .. "\n")
        disk_conn().sync()
        sys.print("wrote " .. args[0])
    catch e:
        sys.print("dput: " .. e.message)

shell.install("dls", hw_dls)
shell.install("dcat", hw_dcat)
shell.install("dput", hw_dput)

# ---- settings read before the desktop exists: the UI scale decides its size ------------------------------------------------------
# The settings are one JSON object kept on the disk (/etc/sprintos.json, through fsd); a missing or broken file leaves the defaults.
const SETTINGS_PATH = "/etc/sprintos.json"
const SKK_DICT_PATH = "/usr/share/skk/SKK-JISYO.L"     # a big SKK dictionary in UTF-8 (optional; the built-in few hundred words work without it)
const WALLPAPERS = [["Ocean", 0x1d2b53, 0x2a7f9e], ["Sunset", 0x4a1942, 0xe9724c], ["Forest", 0x10331f, 0x4f9d5d], ["Graphite", 0x20232a, 0x4a5060]]
const AUTOSTARTS = ["(nothing)", "Terminal", "Files", "Notes", "System", "Paint", "Calendar", "Calculator", "Images", "Audio", "Video", "Linux display", "Minecraft", "Settings"]
# keys that can click for the second pointer (Fn: a few keyboards report it, so AltGr answers to it too)
const MC_KEYS = ["Alt", "AltGr", "LCtrl", "RCtrl", "Menu", "Fn", "None"]
let settings = {ai_think: 1, ai_lmodel: "", ai_ctx: 8192, ai_npred: 512, ai_engine: "api", ai_base: "", ai_model: "", ai_key: "", ai_local: "", ai_memory: "", ai_compact: true, lock_hash: "", lock_boot: false, lock_idle: 0, aihist: 0, aitest: "", store: "", storetest: "", theme: "dark", wallpaper: 0, scale: 0, tz: 0, h24: true, debug: false, autostart: "", open: "", volume: 90, mute: false, speed: 2, dbl: 400, mc: false, dragtest: false, animtest: false, mc_step: 8, mc_left: "Alt", mc_right: "Fn"}          # scale 0 = automatic; tz = hours from UTC; h24 = 24-hour clock

func load_settings():
    try:
        let v = json.parse(disk_conn().read_file(SETTINGS_PATH))
        if type(v) == "table":
            if "theme" in v and (v.theme == "dark" or v.theme == "light"):
                settings.theme = v.theme
            if "wallpaper" in v and type(v.wallpaper) == "int" and v.wallpaper >= 0 and v.wallpaper < len(WALLPAPERS):
                settings.wallpaper = v.wallpaper
            if "scale" in v and type(v.scale) == "int" and v.scale >= 0 and v.scale <= 4:
                settings.scale = v.scale
            if "storetest" in v and type(v.storetest) == "string":
                settings.storetest = v.storetest          # a test aid: the store installs this app by itself when the catalog arrives and starts it
            for k in ["ai_base", "ai_model", "ai_key", "ai_local", "aitest", "ai_memory", "lock_hash"]:
                if k in v and type(v[k]) == "string":
                    settings[k] = v[k]
            if "ai_compact" in v and type(v.ai_compact) == "bool":
                settings.ai_compact = v.ai_compact
            if "aihist" in v and type(v.aihist) == "int":
                settings.aihist = v.aihist
            if "lock_idle" in v and type(v.lock_idle) == "int" and v.lock_idle >= 0 and v.lock_idle <= 240:
                settings.lock_idle = v.lock_idle
            if "lock_boot" in v and type(v.lock_boot) == "bool":
                settings.lock_boot = v.lock_boot
            if "ai_think" in v and type(v.ai_think) == "int" and v.ai_think >= 0 and v.ai_think <= 3:
                settings.ai_think = v.ai_think
            if "ai_lmodel" in v and type(v.ai_lmodel) == "string":
                settings.ai_lmodel = v.ai_lmodel
            if "ai_ctx" in v and type(v.ai_ctx) == "int" and v.ai_ctx >= 2048 and v.ai_ctx <= 65536:
                settings.ai_ctx = v.ai_ctx
            if "ai_npred" in v and type(v.ai_npred) == "int" and v.ai_npred >= 16 and v.ai_npred <= 8192:
                settings.ai_npred = v.ai_npred
            if "ai_engine" in v and (v.ai_engine == "api" or v.ai_engine == "local"):
                settings.ai_engine = v.ai_engine
            if "store" in v and type(v.store) == "string":
                settings.store = v.store                  # the C-OS app store's address ("" = GitHub Pages; http://host:port/path/ for a mirror)
            if "tz" in v and type(v.tz) == "int" and v.tz >= -12 and v.tz <= 14:
                settings.tz = v.tz
            if "h24" in v and type(v.h24) == "bool":
                settings.h24 = v.h24
            if "animtest" in v and v.animtest == true:
                settings.animtest = true               # a test aid: the desktop minimises, restores and maximises its top window by itself
            if "dragtest" in v and v.dragtest == true:
                settings.dragtest = true               # a test aid: the top window is moved by the desktop itself once a second
            if "debug" in v and (v.debug == "beat" or v.debug == "prof" or v.debug == "trace"):
                settings.debug = v.debug
            elif "debug" in v and v.debug == true:
                settings.debug = true                  # a test aid: the screens of the terminal windows are written to the log
            if "mc" in v and type(v.mc) == "bool":
                settings.mc = v.mc                       # the second pointer (arrow keys move it, a modifier key clicks)
            if "mc_step" in v and type(v.mc_step) == "int" and v.mc_step >= 1 and v.mc_step <= 64:
                settings.mc_step = v.mc_step
            if "mc_left" in v and v.mc_left in MC_KEYS:
                settings.mc_left = v.mc_left
            if "mc_right" in v and v.mc_right in MC_KEYS:
                settings.mc_right = v.mc_right
            if "volume" in v and type(v.volume) == "int" and v.volume >= 0 and v.volume <= 100:
                settings.volume = v.volume
            if "mute" in v and type(v.mute) == "bool":
                settings.mute = v.mute
            if "speed" in v and type(v.speed) == "int" and v.speed >= 1 and v.speed <= 4:
                settings.speed = v.speed
            if "dbl" in v and type(v.dbl) == "int" and v.dbl >= 150 and v.dbl <= 900:
                settings.dbl = v.dbl
            if "open" in v and type(v.open) == "string":
                settings.open = v.open
            if "autostart" in v and type(v.autostart) == "string":
                settings.autostart = v.autostart       # a program (by its menu label) opened when the desktop is up
            log("settings loaded: " .. json.stringify(settings))
    catch e:
        log("settings: defaults (" .. e.message .. ")")
load_settings()

# The desktop is drawn at W/S x H/S and shown S times larger (every pixel S x S): text, menus, icons and windows all grow by the same whole number.
# Automatic: 2 on a screen 1200 or more pixels wide, 1 below.
let S = settings.scale if settings.scale >= 1 else 1          # scale 0 = automatic = 1x (the Settings window picks 2x / 3x)
log("UI scale " .. to_string(S) .. " (logical screen " .. to_string(W // S) .. "x" .. to_string(H // S) .. ")")

let desk = wm.Desktop(W // S, H // S)
desk.show_cursor = false          # the pointer is drawn by hw, straight onto the framebuffer

func take_autoopen():                  # settings.open: a file the first media window opens by itself (a test aid)
    let v = settings.open
    settings.open = ""
    return v

let audio_pid_cache = nil
func audio_pid():
    if audio_pid_cache == nil:
        audio_pid_cache = ipc.lookup("audio")
    return audio_pid_cache

let media_ui = mediaui.install({video_view: (w, h) => make_video_view(w, h), video_size: (v, w, h) => video_size(v, w, h), video_frame: (v, sg, off) => video_frame(v, sg, off), desk: desk, log: s => log(s), place: () => place(), disk: () => disk_conn(), autoopen: () => take_autoopen()})

# ---- the second pointer -----------------------------------------------------------------------------------------------------------
# Arrow keys move a second pointer, drawn on the desktop; a click key (settings: Alt for the left button, Fn for the right) presses a mouse button AT the second
# pointer while it is held, so holding it and moving drags. The real pointer, with its own buttons, goes on working. F9 turns the mode on and off.
func imax(a, b):
    return a if a > b else b
func imin(a, b):
    return a if a < b else b

let mc = {x: 0, y: 0, shown: nil, held: {}, nheld: 0, dirty: false, last_ms: -10000, last_btn: 0, last_x: 0, last_y: 0, count: 0}
func mc_reset():
    mc.held = {}
    mc.nheld = 0
    if mc.shown != nil:
        desk.add_damage(mc.shown[0], mc.shown[1], mc.shown[2], mc.shown[3])
        mc.shown = nil
    mc.dirty = true
    if settings.mc and mc.x == 0 and mc.y == 0:
        mc.x = desk.width // 2
        mc.y = desk.height // 2

func mc_matches(name, which):                      # does the modifier key `name` act as the click key `which` ("Alt", "Fn" ...)?
    return name == which or (which == "Fn" and name == "AltGr")

func mc_button_event(kind, button):
    let ev = {type: kind, x: mc.x, y: mc.y, button: button, mods: ""}
    if kind == "mouse_down":
        let now = psys.ms()                            # two presses close together at one place are a double click
        if button == mc.last_btn and now - mc.last_ms < 400 and mc.last_x == mc.x and mc.last_y == mc.y:
            mc.count += 1
        else:
            mc.count = 1
        mc.last_ms = now
        mc.last_btn = button
        mc.last_x = mc.x
        mc.last_y = mc.y
        ev.clicks = mc.count
    return ev

# an input event of the real devices: true when the second pointer used it up
func mc_filter(e, out):
    if e.type == "key" and e.key == "F9":
        settings.mc = not settings.mc
        mc_reset()
        save_settings()
        return true
    if not settings.mc:
        return false
    if e.type == "modkey":
        for pair in [[settings.mc_left, 1], [settings.mc_right, 3]]:
            if pair[0] != "None" and mc_matches(e.name, pair[0]):
                if e.down and not (pair[1] in mc.held):
                    log("second pointer: button " .. to_string(pair[1]) .. " at " .. to_string(mc.x) .. "," .. to_string(mc.y))
                    mc.held[pair[1]] = true
                    mc.nheld += 1
                    mc.dirty = true
                    out.append({type: "mouse_move", x: mc.x, y: mc.y})
                    out.append(mc_button_event("mouse_down", pair[1]))
                elif not e.down and (pair[1] in mc.held):
                    mc.held[pair[1]] = nil
                    mc.nheld -= 1
                    mc.dirty = true
                    out.append(mc_button_event("mouse_up", pair[1]))
                return true
        return true if e.name == "Alt" or e.name == "AltGr" else false      # (not handed on as a key: it only changed the modifiers)
    if e.type == "key":
        let name = e.key
        let big = false
        for pre in ["Alt+", "Ctrl+", "Shift+"]:
            while name.starts_with(pre):
                if pre == "Shift+":
                    big = true
                name = name.slice(len(pre), len(name))
        let step = settings.mc_step * (8 if big else 1)
        let dx = 0
        let dy = 0
        if name == "Left":
            dx = -step
        elif name == "Right":
            dx = step
        elif name == "Up":
            dy = -step
        elif name == "Down":
            dy = step
        else:
            return false
        mc.x = imax(0, imin(desk.width - 1, mc.x + dx))
        mc.y = imax(0, imin(desk.height - 1, mc.y + dy))
        mc.dirty = true
        out.append({type: "mouse_move", x: mc.x, y: mc.y})
        return true
    return false

# draw the second pointer over what the desktop just drew (the area it left has been marked stale, so the desktop paints over it first)
func mc_draw():
    if not settings.mc:
        return nil
    let c = desk.canvas
    gui.draw_cursor(c, "arrow", mc.x, mc.y)
    c.fill_rect(mc.x + 11, mc.y + 13, 7, 7, 0xFF8800 if mc.nheld == 0 else 0xFFEE22)
    mc.shown = [mc.x - 2, mc.y - 2, mc.x + 22, mc.y + 26]

# ---- applications ------------------------------------------------------------------------------
let win_n = 0
func place():
    win_n += 1
    return [40 + (win_n % 6) * 28, 30 + (win_n % 6) * 24]

func func_log_cmd(line, out):
    log("$ " .. line .. " => " .. out.replace("\n", "|"))

func term_clear(term):
    term.clear()
    return ""

func cmd_apps():
    let names = []
    for k, v in programs:
        names.append(k)
    names.sort()
    return "Programs (run NAME):\n" .. names.join(", ")

func cmd_run(a):
    if len(a) == 0:
        return "usage: run PROGRAM  (see: apps)"
    let name = a.join(" ")
    if name in programs:
        launch(name)
        return "started " .. name
    for c in cos_apps():
        if c[0] == name:
            cos_launch(c[1])
            return "started " .. c[1]
    return "run: no such program: " .. name

func cmd_cosapp(a):
    store_open()
    return "C-OS Apps opened (the store downloads and installs signed packs)"

func cmd_df():
    let f = disk_conn().statfs()
    let used = f.blocks - f.free_blocks
    return "Filesystem      Blocks      Used      Free\n/dev/disk    " .. to_string(f.blocks) .. "  " .. to_string(used) .. "  " .. to_string(f.free_blocks) .. "  (4 KiB blocks)"

func open_terminal(ic = nil):
    let p = place()
    let term = wm.Terminal(shell, 520, 300)
    let shx = shellx.ShellX(shell)
    term.shell = shx
    shx.add("clear", (a, inp) => term_clear(term))
    shx.add("apps", (a, inp) => cmd_apps())
    shx.add("run", (a, inp) => cmd_run(a))
    shx.add("cosapp", (a, inp) => cmd_cosapp(a))
    shx.add("df", (a, inp) => cmd_df())
    shx.add("ver", (a, inp) => "SprintOS 0.2 / Sprint " .. lang.version)
    shx.add("lsblk", (a, inp) => cmd_df())
    shx.add("dmesg", (a, inp) => "see the serial log")
    term.print_line("Welcome to Sprint OS - type help (pipes, redirects, 60+ commands; apps / run NAME to start programs)")
    term.on_command = func_log_cmd
    desk.open_window("Terminal", p[0], p[1], 540, 330, term)
    log("open Terminal")
    return term

func open_notes(ic = nil, path = "/home/user/hello.txt"):
    let p = place()
    let ta = gui.textarea(fs.read(path) if fs.is_file(path) else "", 12)
    ta.set_flex(1)
    let status = gui.label(path)
    func save(b):
        fs.write(path, ta.text)
        status.set_text("saved " .. path)
        log("saved " .. path)
    let box = gui.column([gui.row([gui.button("Save", save), status], 6, 0), ta], 4, 4)
    desk.open_window("Notes", p[0], p[1], 460, 300, box)
    log("open Notes")

func open_files(ic = nil):
    let p = place()
    let cwd = "/home/user"
    let list = gp.FileList(0, 0, 340, 200, [], nil)
    list.set_flex(1)
    let path_label = gui.label(cwd)
    let count_label = gui.label("", 1, 0)
    func refresh():
        let names = fs.ls(cwd)
        let items = []
        if cwd != "/":
            items.append("..")
        for n in names:
            items.append(n .. ("/" if fs.is_dir(vfs.join(cwd, n)) else ""))
        list.items = items
        list.selected = -1
        list.dirty()
        path_label.set_text(cwd)
        count_label.set_text(to_string(len(names)) .. " items")
    func activate(l):
        let name = l.items[l.selected]
        if name == "..":
            cwd = vfs.dirname(cwd)
        elif name.ends_with("/"):
            cwd = vfs.join(cwd, name.slice(0, len(name) - 1))
        else:
            open_notes(nil, vfs.join(cwd, name))
        refresh()
    list.on_select = activate
    # right click on a file or folder: open, copy its path, delete; anywhere: new file / new folder
    func row_name(l):
        let i = l.row_at(l.app.ctx_y)
        if i < 0 or l.items[i] == "..":
            return nil
        let n = l.items[i]
        return n.slice(0, len(n) - 1) if n.ends_with("/") else n
    func unique(base):
        let n = base
        let k = 1
        while fs.exists(vfs.join(cwd, n)):
            k += 1
            n = base .. " (" .. to_string(k) .. ")"
        return n
    func open_path(path):
        if fs.is_dir(path):
            cwd = path
            refresh()
        else:
            open_notes(nil, path)
    func set_clip(a, text):
        a.clipboard = text
    func delete_path(path):
        fs.rm(path, true)
        log("deleted " .. path)
        refresh()
    func new_entry(name, folder):
        if folder:
            fs.mkdir(vfs.join(cwd, name))
        else:
            fs.write(vfs.join(cwd, name), "")
        log("created " .. vfs.join(cwd, name))
        refresh()
    func file_menu(l):
        let name = row_name(l)
        let es = []
        if name != nil:
            let path = vfs.join(cwd, name)
            es.append(["Open", a => open_path(path)])
            es.append(["Copy path", a => set_clip(a, path)])
            es.append(["Delete", a => delete_path(path)])
            es.append("-")
        es.append(["New file", a => new_entry(unique("untitled.txt"), false)])
        es.append(["New folder", a => new_entry(unique("New folder"), true)])
        return es
    list.context = file_menu
    refresh()
    func go_up(b):
        cwd = vfs.dirname(cwd)
        refresh()
    func go_home(b):
        cwd = "/home/user"
        refresh()
    func go_root(b):
        cwd = "/"
        refresh()
    let bar = gui.row([gui.button("Up", go_up), gui.button("Home", go_home), gui.button("/", go_root), path_label], 4, 2)
    desk.open_window("Files", p[0], p[1], 360, 300, gui.column([bar, list, count_label], 4, 6))
    log("open Files")

func open_monitor(ic = nil):
    let p = place()
    let up = gui.label("")
    let mem = gui.label("")
    let bar = gui.progress(0, 100)
    let procs = gui.label("")
    let hist = []
    let ch = gp.chart("area", [{name: "free MiB", values: [0, 0]}], [], 280, 110)
    let box = gui.column([up, mem, bar, procs, ch], 4, 6)
    let f = desk.open_window("System", p[0], p[1], 310, 270, box)
    func update():
        let m = gdev.mem_info()
        let used = (m[0] - m[1]) * 100 // m[0]
        up.set_text("uptime " .. to_string(psys.ms() // 1000) .. " s    " .. rtc.date_text())
        mem.set_text("memory " .. to_string((m[0] - m[1]) // 1048576) .. " / " .. to_string(m[0] // 1048576) .. " MiB")
        bar.set_value(used)
        procs.set_text("processes " .. to_string(len(kernel.ps())))
        hist.append(m[1] // 1048576)
        if len(hist) > 40:
            hist.remove_at(0)
        if len(hist) >= 2:
            ch.set_series([{name: "free MiB", values: hist.copy()}])
    update()
    func tick(a):
        if desk.wins.contains(f):
            update()
    desk.every(1000, tick)
    log("open System")

func open_paint(ic = nil):
    let p = place()
    let color = 0x1e90ff
    let down = false
    let last = [0, 0]
    func on_ptr(v, kind, x, y, button):
        if kind == "down":
            down = true
            last = [x, y]
            v.canvas.fill_circle(x, y, 2, color)
        elif kind == "move" and down:
            v.canvas.line(last[0], last[1], x, y, color)
            v.canvas.fill_circle(x, y, 2, color)
            last = [x, y]
        elif kind == "up":
            down = false
        v.dirty()
    let view = gp.canvas_view(300, 200, nil, 0xffffff)
    view.on_pointer = on_ptr
    func pick(w):
        color = w.color()
    func wipe(b):
        view.clear()
        view.dirty()
    let picker = gp.color_picker(color, pick)
    let clear = gui.button("Clear", wipe)
    desk.open_window("Paint", p[0], p[1], 330, 450, gui.column([view, picker, clear], 4, 4))
    log("open Paint")

func open_calendar(ic = nil):
    let p = place()
    let t = rtc.now()
    desk.open_window("Calendar", p[0], p[1], 230, 220, gp.calendar(t[0], t[1], t[2]))
    log("open Calendar")

func open_calculator(ic = nil):
    let p = place()
    let state = {acc: 0.0, cur: "0", op: "", fresh: true}
    let disp = gui.label("0", 2)
    func show_cur():
        disp.set_text(state.cur)
    func apply():
        let b = to_float(state.cur)
        if state.op == "+":
            state.acc = state.acc + b
        elif state.op == "-":
            state.acc = state.acc - b
        elif state.op == "*":
            state.acc = state.acc * b
        elif state.op == "/":
            state.acc = state.acc / b if b != 0.0 else 0.0
        else:
            state.acc = b
    func fmt(v):
        let t = to_string(v)
        if t.ends_with(".0"):
            t = t.slice(0, len(t) - 2)
        return t
    func press(k):
        if k == "C":
            state.acc = 0.0
            state.cur = "0"
            state.op = ""
            state.fresh = true
        elif k == "+" or k == "-" or k == "*" or k == "/" or k == "=":
            if not state.fresh or state.op == "":
                apply()
            state.cur = fmt(state.acc)
            state.op = "" if k == "=" else k
            state.fresh = true
        elif k == ".":
            if state.fresh:
                state.cur = "0."
                state.fresh = false
            elif not ("." in state.cur):
                state.cur = state.cur .. "."
        else:
            if state.fresh or state.cur == "0":
                state.cur = k
            else:
                state.cur = state.cur .. k
            state.fresh = false
        show_cur()
    let btns = []
    for k in ["7", "8", "9", "/", "4", "5", "6", "*", "1", "2", "3", "-", "0", ".", "=", "+"]:
        let key = k
        btns.append(gui.button(key, w => press(key)))
    btns.append(gui.button("C", w => press("C")))
    desk.open_window("Calculator", p[0], p[1], 200, 240, gui.column([disp, gui.grid(4, btns, 4, 4)], 4, 8))
    log("open Calculator")

func open_about(ic = nil):
    let p = place()
    let txt = gui.label("Sprint OS\n\nThe kernel, the drivers and this desktop\nare written in Sprint; the desktop runs\nin ring 3 as its own Sprint VM.", 1, 0)
    desk.open_window("About", p[0], p[1], 260, 140, gui.column([txt], 4, 8))
    log("open About")


# ---- windows of other processes (the GUI protocol) ---------------------------------------------------------
# A client process draws into a shared buffer; this widget shows a copy of it and turns its own events into messages for the client.
class RemoteView extends gui.Widget:
    let win = nil
    override func init(self, win):
        super(0, 0, win.w, win.h)
        self.win = win
        self.focusable = true
    override func draw_self(self, c, ax, ay):
        c.blit(self.win.canvas, ax, ay)
    func ptr(self, kind, px, py, button):
        send_event(self.win, "ptr\t" .. kind .. "\t" .. to_string(px - self.abs_x()) .. "\t" .. to_string(py - self.abs_y()) .. "\t" .. to_string(button))
    override func on_mouse_down(self, px, py, button):
        self.pressed = true
        self.ptr("down", px, py, button)
    override func on_drag(self, px, py):
        if self.pressed:
            self.ptr("move", px, py, 1)
    override func on_mouse_up(self, px, py, button, inside):
        if self.pressed:
            self.pressed = false
            self.ptr("up", px, py, button)
    override func on_key(self, k):
        send_event(self.win, "key\t" .. k)
    override func on_text(self, s):
        send_event(self.win, "text\t" .. s)

let remote = {}        # window id -> {id, pid, w, h, canvas, seg, view, frame}
let next_win = 1

func send_event(win, text):
    ipc.send(win.pid, "ev\t" .. to_string(win.id) .. "\t" .. text)

func remote_open(src, q):
    let w = to_int(q[2])
    let h = to_int(q[3])
    if w < 8 or h < 8 or w > 2000 or h > 2000:
        return "err\tEINVAL\tbad window size"
    let seg = ipc.shm_open(to_int(q[4]))
    if seg[1] < w * h * 4:
        return "err\tEINVAL\tbuffer too small"
    let win = {id: next_win, pid: src, w: w, h: h, canvas: gfx.canvas(w, h, 0x000000), seg: seg, view: nil, frame: nil, raw: false}
    next_win += 1
    ipc.shm_to_canvas(seg[0], win.canvas)
    win.view = RemoteView(win)
    let p = place()
    win.frame = desk.open_window(q[1], p[0], p[1], w + 12, h + 34, win.view)
    func closed(f):
        send_event(win, "close")
        ipc.shm_close(seg[0])
        remote[to_string(win.id)] = nil
        log("window " .. to_string(win.id) .. " closed")
        return true
    win.frame.on_close = closed
    desk.set_focus(win.view)                   # the new window gets the keys at once
    remote[to_string(win.id)] = win
    log("window " .. to_string(win.id) .. " of pid " .. to_string(src) .. " opened (" .. to_string(w) .. "x" .. to_string(h) .. ")")
    return "ok\t" .. to_string(win.id)

# one message from a client; the answer for requests that have one
func serve(src, text):
    let q = text.split("\t")
    if q[0] == "open":
        ipc.send(src, remote_open(src, q))
        return nil
    let win = remote[q[1]] if len(q) > 1 and q[1] in remote else nil
    if win == nil or win.pid != src:
        return nil
    if q[0] == "present":
        ipc.shm_to_canvas(win.seg[0], win.canvas)
        win.view.dirty()
    elif q[0] == "title":
        win.frame.title = q[2]
        desk.redraw()
    elif q[0] == "raw":
        win.raw = len(q) > 2 and q[2] == "1"      # key down / up events (scan codes) of the focused window, for games
    elif q[0] == "close":
        ipc.shm_close(win.seg[0])
        remote[q[1]] = nil
        desk.close_frame(win.frame)

func pump_clients():
    while true:
        let m = ipc.recv_from(false)
        if m == nil:
            return nil
        serve(m[0], m[1])

func open_demo(ic = nil):
    log("open Demo")
    psys.spawn("gdemo")

func open_explorer(ic = nil):
    log("open Explorer")
    psys.spawn("filemgr")
# ---- settings, the Start menu and the desktop menu ----------------------------------------------------------------------------
func apply_settings():
    gui.set_theme(settings.theme)
    let w = WALLPAPERS[settings.wallpaper]
    desk.set_wallpaper(w[1], w[2])

let input_pid = nil
func apply_sound():
    let a = audio_pid()
    if a != nil:
        ipc.send(a, "volume\t" .. to_string(settings.volume) .. "\t" .. ("1" if settings.mute else "0"))

func apply_input():
    if input_pid != nil:
        ipc.send(input_pid, "speed\t" .. to_string(settings.speed))
        ipc.send(input_pid, "dbl\t" .. to_string(settings.dbl))

func save_settings():
    try:
        try:
            disk_conn().mkdir("/etc")                  # (a new disk has no /etc yet; an existing one answers EEXIST)
        catch e:
            pass
        disk_conn().write_file(SETTINGS_PATH, json.stringify(settings) .. "\n")
        disk_conn().sync()
        log("settings saved: " .. json.stringify(settings))
    catch e:
        log("settings not saved: " .. e.message)

func show_clock():
    desk.set_clock(clockfmt.clock(rtc.now(), settings.tz, settings.h24))

func open_settings(ic = nil):
    let p = place()
    func on_theme(w):
        settings.theme = "dark" if w.selected == 0 else "light"
        apply_settings()
        save_settings()
    func on_wall(w):
        settings.wallpaper = w.selected
        apply_settings()
        save_settings()
    func on_scale(w):
        settings.scale = w.selected                  # 0 auto, 1..3 = 1x..3x
        save_settings()
        log("UI scale " .. to_string(settings.scale) .. " takes effect at the next start")
    func on_h24(w):
        settings.h24 = w.checked
        show_clock()
        save_settings()
    func on_tz(w):
        settings.tz = w.value
        show_clock()
        save_settings()
    let names = []
    for w in WALLPAPERS:
        names.append(w[0])
    let mem = gdev.mem_info()
    let look = gui.column([gui.label("Theme"), gui.radio(["Dark", "Light"], 0 if settings.theme == "dark" else 1, on_theme),
                           gui.label("Desktop background"), gui.dropdown(names, settings.wallpaper, on_wall)], 4, 8)
    let display = gui.column([gui.label("Size of everything (next start)"), gui.radio(["Automatic", "1x", "2x", "3x"], settings.scale if settings.scale <= 3 else 0, on_scale),
                              gui.separator(),
                              gui.label("Screen " .. to_string(W) .. "x" .. to_string(H) .. ", drawn at " .. to_string(W // S) .. "x" .. to_string(H // S) .. " (x" .. to_string(S) .. ")", 1, 0),
                              gui.label("Display: " .. ("VirtIO-GPU" if gpu != nil else "framebuffer"), 1, 0)], 4, 8)
    let time = gui.column([gui.checkbox("24-hour clock", settings.h24, on_h24), gui.label("Hours from UTC (the clock chip keeps UTC)"),
                           gui.spinner(settings.tz, -12, 14, 1, on_tz), gui.separator(), gui.label("Now: " .. rtc.date_text() .. " UTC", 1, 0)], 4, 8)
    let about = gui.column([gui.label("Sprint OS", 2), gui.label("Sprint " .. lang.version, 1, 0), gui.label("Memory " .. to_string(mem[0] // 1048576) .. " MiB, free " .. to_string(mem[1] // 1048576) .. " MiB", 1, 0),
                            gui.label("Up " .. to_string(psys.ms() // 1000) .. " s", 1, 0), gui.label("The kernel, the drivers and this desktop are written in Sprint.", 1, 0)], 4, 8)
    func on_mc(w):
        settings.mc = w.checked
        mc_reset()
        save_settings()
    func on_mc_step(w):
        settings.mc_step = w.value
        save_settings()
    func on_mc_left(w):
        settings.mc_left = MC_KEYS[w.selected]
        save_settings()
    func on_mc_right(w):
        settings.mc_right = MC_KEYS[w.selected]
        save_settings()
    let pointer = gui.column([gui.checkbox("Second pointer (F9 turns it on and off)", settings.mc, on_mc),
                              gui.label("Arrow keys move it (Shift: eight times as far); holding a click key presses, letting go releases: hold and move to drag.", 1, 0),
                              gui.label("Distance of one arrow key press (pixels)"), gui.spinner(settings.mc_step, 1, 64, 1, on_mc_step),
                              gui.label("Left click key"), gui.dropdown(MC_KEYS, MC_KEYS.index_of(settings.mc_left), on_mc_left),
                              gui.label("Right click key"), gui.dropdown(MC_KEYS, MC_KEYS.index_of(settings.mc_right), on_mc_right)], 4, 8)
    func on_volume(w):
        settings.volume = w.value
        apply_sound()
        save_settings()
    func on_mute(w):
        settings.mute = w.checked
        apply_sound()
        save_settings()
    func on_speed(w):
        settings.speed = w.selected + 1
        apply_input()
        save_settings()
    func on_dbl(w):
        settings.dbl = w.value
        apply_input()
        save_settings()
    func on_autostart(w):
        settings.autostart = "" if w.selected == 0 else AUTOSTARTS[w.selected]
        save_settings()
    let sound = gui.column([gui.label("Volume"), gui.slider(0, 100, settings.volume, on_volume), gui.checkbox("Mute", settings.mute, on_mute),
                            gui.label("Sound card: " .. ("AC'97 (audiod)" if audio_pid() != nil else "none"), 1, 0)], 4, 8)
    let mouse = gui.column([gui.label("Pointer speed"), gui.radio(["Slow", "Normal", "Fast", "Very fast"], settings.speed - 1, on_speed),
                            gui.label("Double click time (ms)"), gui.spinner(settings.dbl, 150, 900, 50, on_dbl), gui.separator(),
                            gui.label("The second pointer is on the Pointer tab.", 1, 0)], 4, 8)
    let startup = gui.column([gui.label("Open at start"), gui.dropdown(AUTOSTARTS, AUTOSTARTS.index_of(settings.autostart) if settings.autostart in AUTOSTARTS else 0, on_autostart),
                              gui.label("The program opens by itself when the desktop is up.", 1, 0)], 4, 8)
    let lockpw = gui.input("", "New password (empty = none)")
    lockpw.password = true
    let lockst = gui.label("Password: " .. ("set" if settings.lock_hash != "" else "none"), 1, 0)
    func on_lockpw(w):
        settings.lock_hash = lock_hash_of(lockpw.text.trim()) if lockpw.text.trim() != "" else ""
        if settings.lock_hash == "":
            settings.lock_boot = false
        lockpw.set_text("")
        lockst.set_text("Password: " .. ("set" if settings.lock_hash != "" else "none"))
        save_settings()
    func on_lockboot(w):
        settings.lock_boot = w.checked and settings.lock_hash != ""
        save_settings()
    func on_lockidle(w):
        settings.lock_idle = w.value
        save_settings()
    let lock = gui.column([gui.label("Lock screen (Start > Lock, or Ctrl+Alt+L)", 1, 0), lockpw, gui.row([gui.button("Set password", on_lockpw), gui.button("Lock now", lock_now)], 6, 0), lockst,
                           gui.checkbox("Lock at start (needs a password)", settings.lock_boot, on_lockboot),
                           gui.label("Lock after this many idle minutes (0 = never; needs a password)", 1, 0), gui.spinner(settings.lock_idle, 0, 240, 1, on_lockidle)], 4, 8)
    let pages = [look, display, sound, mouse, pointer, startup, lock, time, about]
    let scrolled = []
    for pg in pages:
        scrolled.append(gui.scroll(pg, 0, 0))
    desk.open_window("Settings", p[0], p[1], 520, 370, gp.SideTabs(["Appearance", "Display", "Sound", "Mouse", "Pointer", "Startup", "Lock", "Time", "System"], scrolled))
    log("open Settings")

func power_off(app):
    log("poweroff")
    gdev.poweroff()

func restart(app):
    log("reboot")
    gdev.reboot()

# ---- the Shell: a Linux program (dash ...) on a pseudo terminal, in a window ---------------------------------------------------------------------
# The Linux layer (netd + linuxd) starts the first time a Shell is opened. Each window is a session: linuxd runs the program with a pseudo terminal's slave as its stdin / stdout /
# stderr ("ptyrun"), sends what it writes as "pty_out <n> <hex>" and the end as "pty_hup <n>"; the keys typed go back as "ptyin", a changed window as "ptysize".
let linux_pid = nil
let ptys = {}                   # pty number -> session
let pty_waiting = []            # sessions waiting for the answer to their "ptyrun", oldest first
const SHELLS = ["/usr/bin/dash", "/bin/dash", "/bin/sh", "/usr/bin/bash", "/bin/bash", "/usr/bin/sh"]

func linux_service():
    if linux_pid != nil:
        return linux_pid
    linux_pid = ipc.lookup("linux")
    if linux_pid == nil:
        log("starting the Linux layer")
        if ipc.lookup("net") == nil:
            psys.spawn("netd")
            for i in range(200):
                if ipc.lookup("net") != nil:
                    break
                psys.sleep_ms(20)
        psys.spawn("linuxd")
        for i in range(400):
            linux_pid = ipc.lookup("linux")
            if linux_pid != nil:
                break
            psys.sleep_ms(20)
    if linux_pid != nil and settings.debug:
        ipc.send(linux_pid, "verbose\t" .. (settings.debug if type(settings.debug) == "string" else "true"))        # "beat" / "prof" pick a profile; (a test aid: the Linux layer logs what it does; its "ok" answer is ignored)
    return linux_pid

func find_shell():
    for p in SHELLS:
        try:
            if disk_conn().exists(p):
                return p
        catch e:
            pass
    return nil

func hex_of(b):
    return sslcore.hex(sslcore.from_str(b) if type(b) == "string" else b)

func open_shell(ic = nil, first = nil):
    let p = place()
    let sh = find_shell()
    if sh == nil:
        let msg = gui.label("No Linux shell on the disk.\nInstall a Linux pack (C-OS Apps) first.", 1, 0)
        desk.open_window("Shell", p[0], p[1], 300, 100, gui.column([msg], 4, 8))
        log("open Shell: no shell found")
        return nil
    let svc = linux_service()
    if svc == nil:
        log("open Shell: the Linux layer did not start")
        return nil
    let ses = {n: -1, queue: [], term: nil, frame: nil, last: ""}
    func send(b):
        let h = hex_of(b)
        if ses.n < 0:
            ses.queue.append(h)
        else:
            ipc.send(svc, "ptyin\t" .. to_string(ses.n) .. "\t" .. h)
    func resized(c, r):
        if ses.n >= 0:
            ipc.send(svc, "ptysize\t" .. to_string(ses.n) .. "\t" .. to_string(r) .. "\t" .. to_string(c))
    let term = vtterm.PtyTerminal(520, 300, send, resized)
    ses.term = term
    func closing(f):
        if ses.n >= 0:
            ipc.send(svc, "ptyclose\t" .. to_string(ses.n))
            ptys[ses.n] = nil
        else:
            pty_waiting = pty_waiting.filter(x => x != ses)
        term.close()
        return true
    if first != nil:
        send(first .. "\n")                      # typed for the user as soon as the shell is up
    ses.frame = desk.open_window("Shell", p[0], p[1], 540, 330, term)
    ses.frame.on_close = closing
    desk.set_focus(term)                       # typing goes to the program at once
    let env = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=/root", "TERM=xterm-256color", "LANG=C.UTF-8", "SHELL=" .. sh, "PS1=sprint$ ",
               "COLUMNS=" .. to_string(term.cols), "LINES=" .. to_string(term.rows)]
    pty_waiting.append(ses)
    ipc.send(svc, "ptyrun\t" .. to_string(term.rows) .. "\t" .. to_string(term.cols) .. "\t/\t" .. sh .. "\t" .. sh .. "\x1f-i\t" .. env.join("\x1f"))
    log("open Shell: " .. sh)

# C-OS programs (*.c-os, ELF with int 0x80): started through sp-cosrun, the Ring 3 compatibility layer on the Linux layer
const COS_DIRS = ["/cos", "/usr/share/sp-test", "/usr/share/cos", "/opt/cos", "/bin", "/usr/bin"]
const COS_RUNNERS = ["/usr/bin/sp-cosrun", "/bin/sp-cosrun"]

func cos_apps():
    let out = []
    let seen = {}
    let dirs = COS_DIRS + []
    try:
        for e in disk_conn().listdir("/apps"):
            if e.kind == "dir":
                dirs.append("/apps/" .. e.name)
    catch e:
        pass
    for d in dirs:
        try:
            for e in disk_conn().listdir(d):
                if e.kind != "dir" and e.name.ends_with(".c-os") and not (e.name in seen):
                    seen[e.name] = true
                    out.append([e.name.slice(0, len(e.name) - 5), d .. "/" .. e.name])
        catch e:
            pass
    out.sort((a, b) => a[0] < b[0])
    return out

func cos_launch(path):
    let runner = nil
    for r in COS_RUNNERS:
        try:
            if disk_conn().exists(r):
                runner = r
                break
        catch e:
            pass
    if runner == nil:
        log("C-OS program " .. path .. ": no sp-cosrun on the disk")
        return nil
    let svc = linux_service()
    if svc == nil:
        log("C-OS program " .. path .. ": the Linux layer did not start")
        return nil
    ipc.send(svc, "run\t" .. runner .. "\t" .. runner .. "\x1f" .. path .. "\tHOME=/root\x1fPATH=/usr/bin:/bin:/usr/sbin:/sbin\x1fCOS_SCREEN=" .. to_string(W // S - 8) .. "x" .. to_string(H // S - 40))
    log("start C-OS program " .. path)

func cos_opener(path):
    return a => cos_launch(path)

# C-OS Studio, the standard IDE: a C-OS program (/bin/studio.c-os, with the TinyCC compiler /bin/tcc.c-os and the SDK in /system/sdk), run through sp-cosrun; one window
func studio_open(ic = nil):
    cos_launch("/bin/studio.c-os")

# the C-OS app store: the Linux layer (it owns the network) downloads the signed catalog and the packs; C-OS programs land in /apps/<id> and are started through sp-cosrun
let store = nil
func store_say(t):
    if store != nil:
        store.status.set_text(t)

const PACK_PROBES = {"gcc": "gcc --version", "java17": "java -version", "java8": "java -version", "lua": "lua -v", "tools": "git --version", "w3m": "w3m -v", "localai-runtime": "ls /usr/bin | head"}

# what an installed pack remembers (written when it was installed): [root, exec, args]
func installed_info(id):
    try:
        let t = disk_conn().read_file("/etc/cosapps.d/" .. id).split("\t")
        return [t[0], t[1], t[2] if len(t) > 2 else ""]
    catch e:
        return nil

func save_info(id, info):
    try:
        if not disk_conn().exists("/etc/cosapps.d"):
            disk_conn().mkdir("/etc/cosapps.d")
        disk_conn().write_file("/etc/cosapps.d/" .. id, info.join("\t"))
        disk_conn().sync()
    catch e:
        log("cannot save the pack info: " .. to_string(e))

func linux_path(p):
    return p.slice(6, len(p)) if p.starts_with("/linux/") else p

# C-OS programs start through sp-cosrun; a Linux program with a window runs on its own X server in the Linux display; the rest open a Shell
func run_pack(id, info):
    let ex = info[1]
    let args = info[2].split(",") if info[2] != "" else []
    if ex.ends_with(".c-os") and not ex.ends_with("Linux.c-os") and not ex.ends_with("Terminal.c-os") and not ex.starts_with("/linux/"):
        cos_launch(info[0] .. "/" .. ex if not ex.starts_with("/") else ex)
    elif ex.ends_with("Linux.c-os") and len(args) > 0:
        let cmd = linux_path(args[0])
        let rest = args.slice(1, len(args)).map(x => linux_path(x))
        let script = "#!/bin/dash\nexport HOME=/root DISPLAY=:1 XDG_RUNTIME_DIR=/tmp GDK_BACKEND=x11 LIBGL_ALWAYS_SOFTWARE=1 NO_AT_BRIDGE=1\nmkdir -p /tmp/.X11-unix /dev/shm /root\nrm -f /dev/shm/Xvfb_screen0 /tmp/.X1-lock /tmp/.X11-unix/X1\n/usr/bin/Xvfb :1 -screen 0 620x360x24 -fbdir /dev/shm -nolisten tcp -fp built-ins -extension MIT-SHM >/tmp/Xvfb.log 2>&1 &\nsleep 4\nexec " .. cmd .. " " .. rest.join(" ") .. "\n"
        try:
            disk_conn().write_file("/etc/xstart-pack.sh", script)
            disk_conn().sync()
        catch e:
            log("cannot write the X start script: " .. to_string(e))
            return nil
        if xdisp != nil:
            store_say("Close the Linux display first (one at a time)")
        else:
            open_xdisplay(nil, "/etc/xstart-pack.sh")
    elif ex.ends_with("Terminal.c-os") and len(args) > 0:
        open_shell(nil, args.map(x => linux_path(x)).join(" "))
    else:
        open_shell(nil, PACK_PROBES[id] if id in PACK_PROBES else "echo installed; ls /usr/bin | head -20")

func store_open(ic = nil):
    if store != nil:
        desk.activate(store.frame)
        return nil
    let p = place()
    let list = gui.listbox([], nil, 12)
    let status = gui.label("Press Refresh to read the catalog")
    store = {list: list, status: status, apps: [], frame: nil, busy: false, installed: {}}
    func refresh(b):
        let svc = linux_service()
        if svc == nil:
            store_say("The Linux layer did not start")
            return nil
        store_say("Reading the catalog ...")
        ipc.send(svc, "cosapp\tlist\t" .. settings.store)
    func chosen():
        let i = list.selected
        if i < 0 or i >= len(store.apps):
            return nil
        return store.apps[i]
    func install(b):
        let a = chosen()
        if a == nil or store.busy:
            return nil
        let svc = linux_service()
        store.busy = true
        store_say("Installing " .. a[1] .. " (the Linux layer is busy meanwhile) ...")
        ipc.send(svc, "cosapp\tinstall\t" .. settings.store .. "\t" .. a[0])
    func run(b):
        let a = chosen()
        if a == nil:
            return nil
        let info = store.installed[a[0]]
        if info == nil:
            info = installed_info(a[0])
        if info == nil:
            store_say("Install " .. a[1] .. " first")
            return nil
        store_say("Starting " .. a[1] .. " ...")
        run_pack(a[0], info)
    let bar = gui.row([gui.button("Refresh", refresh), gui.button("Install", install), gui.button("Run", run)], 6, 0)
    store.frame = desk.open_window("C-OS Apps", p[0], p[1], 460, 300, gui.column([bar, list, status], 4, 4))
    func closing(f):
        store = nil
        return true
    store.frame.on_close = closing
    refresh(nil)
    log("open C-OS Apps")

func mib(n):
    return to_string(n // 1048576) .. " MiB" if n >= 1048576 else to_string(n // 1024) .. " KiB"

func store_message(q):
    if store == nil:
        return nil
    if q[0] == "cosapp_list":
        store.apps = []
        let items = []
        if len(q) > 1 and q[1] != "":
            for line in q[1].split("\n"):
                let f = line.split("|")
                store.apps.append(f)
                items.append(f[1] .. "  " .. f[2] .. "   " .. mib(to_int(f[3])))
        store.list.items = items
        store.list.selected = -1
        store.list.dirty()
        store_say(to_string(len(items)) .. " apps (signed catalog verified)")
        if settings.storetest != "":
            let tid = settings.storetest
            settings.storetest = ""
            store.test_run = tid
            store.busy = true
            store_say("Installing " .. tid .. " ...")
            ipc.send(linux_pid, "cosapp\tinstall\t" .. settings.store .. "\t" .. tid)
    elif q[0] == "cosapp_progress":
        store_say("Downloading " .. q[1] .. ": " .. q[2] .. " / " .. q[3])
    elif q[0] == "cosapp_done":
        store.busy = false
        let info = [q[2], q[3], q[5] if len(q) > 5 else ""]
        store.installed[q[1]] = info
        save_info(q[1], info)
        if q[3].ends_with(".c-os") and q[2] != "" and not q[3].starts_with("/"):
            let nm = q[3].slice(0, len(q[3]) - 5)
            if not (nm in programs):
                program(nm, cos_opener(q[2] .. "/" .. q[3]))
                desk.add_icon(nm, 8 + 70 * (icon_i // 8), 8 + 56 * (icon_i % 8), icon_opener(nm))
                icon_i += 1
        if store.test_run == q[1]:
            run_pack(q[1], [q[2], q[3], q[5] if len(q) > 5 else ""])
        store_say("Installed " .. q[1] .. " in " .. q[2] .. " (" .. q[4] .. " files)")
    elif q[0] == "cosapp_err":
        store.busy = false
        store_say("Error: " .. (q[1] if len(q) > 1 else "?"))

class XSink:
    let finished = false
    let id = nil
    func feed(self, b):
        if settings.debug:
            let t = []
            for c in b:
                t.append(str.from_codepoint(c) if c >= 32 and c < 127 else " ")
            log("sp-xinput: " .. t.join(""))

# ---- AI chat (all Ring3): a chat window for beginners. Two engines: "api" (an OpenAI-compatible service such as Groq: the Linux layer owns the network and
# POSTs /etc/ai.req, see linuxd ai_run) and "local" (a command of the Linux layer, by default llama.cpp's llama-cli, reads /etc/ai.prompt and writes /etc/ai.out).
const AI_BASE = "https://api.groq.com/openai/v1"
const AI_MODEL = "openai/gpt-oss-20b"
const AI_SYSTEM = "You are a friendly assistant inside SprintOS. Answer briefly and clearly, in the language of the question."
let chat = nil

# the 256-character memory (settings.ai_memory) is told to the assistant in every conversation
func ai_system():
    let base = AI_SYSTEM .. ai_think_prompt()
    if settings.ai_memory == "":
        return base
    return base .. " Remember this about the user: " .. settings.ai_memory

func ai_say(t):
    if chat != nil:
        chat.view.set_notice(t)

# a sign of life while the model works: the seconds, and for the local engine the tokens written so far (about 4 bytes each) and the tail of its thoughts
func ai_live_poll(a):
    if chat == nil or not chat.busy:
        return nil
    let now = psys.ms()
    if chat.since == nil:
        chat.since = now
    let head = "(" .. to_string((now - chat.since) // 1000) .. " s"
    let body = ""
    if chat.ses != nil and chat.out != nil and chat.out != "":
        try:
            let raw = disk_conn().read_file(chat.out)
            let keep = []
            for l in raw.split("\n"):
                if not (l.starts_with("llama_completion:") or l.starts_with("llama_perf") or l.starts_with("[sp-ai]")):
                    keep.append(l)
            let t = keep.join("\n").replace("[end of text]", "")
            let b = t.find("<think>")
            if b >= 0 and t.find("</think>") < 0:
                t = t.slice(b + 7, len(t))
            head = head .. ", ~" .. to_string(len(t) // 4) .. " tokens"
            t = t.trim()
            body = t if len(t) <= 600 else utf8_tail(t, 600)
        catch e:
            if chat.live_logged != "err":
                chat.live_logged = "err"
                log("AI live: " .. to_string(e))
    try:
        chat.view.set_live(head .. ")", body)
    catch e:
        log("AI live view: " .. to_string(e))
    if body != "" and chat.live_logged != true:
        chat.live_logged = true
        log("AI live: " .. head .. ") " .. (body if len(body) <= 60 else body.slice(0, 60)))

func ai_show(who, text):
    chat.view.add_msg("user" if who == "You" else "assistant", text)

func ai_idle():
    chat.busy = false
    chat.since = nil
    chat.live_logged = false
    chat.view.set_live("", "")
    chat.view.set_busy(false)

func ai_new(v):
    if chat == nil or chat.busy:
        return nil
    chat.msgs = []
    chat.id = 0
    chat.mem_note = ""
    chat.mem_lines = []
    chat.view.clear()
    ai_say("")

func ai_local_prompt():
    let t = [ai_system(), ""]
    for m in chat.msgs:
        t.append(("User: " if m.role == "user" else "Assistant: ") .. m.content)
    t.append("Assistant:")
    return t.join("\n")

# ---- automatic compaction ----------------------------------------------------------------------------------------------------------
# When the conversation outgrows the window, everything but the last three messages becomes one "memory" message made of
#   - a digest: what the user said (each line kept, long ones cut in the middle) and the first words of each answer; it needs no model, so a small
#     local model loses nothing the user stated, and it costs no extra answer time or memory;
#   - a note (online engine only): a structured memory note (facts, decisions, names/numbers/dates, preferences, open tasks) that the model merges with the
#     earlier note, so facts survive repeated compactions.
# (measured with gpt-oss-20b on a 72-message test conversation: a free-form summary kept 7 of 12 facts, the structured note 10, the digest 12 at a sixth of the size)
const MEM_HEAD = "[Memory of the earlier conversation]"
const ASK_NOTE = "Merge the new excerpt into the earlier memory note (if there is one; otherwise write the note from the excerpt). Keep EVERY entry of the earlier note unless it is contradicted. Sections: USER FACTS, DECISIONS, NAMES/NUMBERS/DATES (copy identifiers, numbers, dates and names exactly), PREFERENCES, OPEN TASKS. Terse lines, no small talk, at most 200 words. Output only the note."
const DIGEST_MAX = 2800

func ai_is_memory(m):
    return m.role == "user" and m.content.starts_with(MEM_HEAD)

func ai_cut_mid(t, n):
    t = t.replace("\n", " ")
    if len(t) <= n:
        return t
    return utf8_cut(t, n * 2 // 3) .. " ... " .. utf8_tail(t, n // 3)

# the last n bytes of t, starting on a character boundary
func utf8_tail(t, n):
    let i = len(t) - n
    while i < len(t) and (t[i] & 192) == 128:
        i += 1
    return t.slice(i, len(t))

# digest lines of some messages: ["U", text] / ["A", text]
func ai_digest(msgs):
    let out = []
    for m in msgs:
        if ai_is_memory(m):
            continue
        if m.role == "user":
            out.append(["U", ai_cut_mid(m.content, 240)])
        elif m.content != "Understood.":
            out.append(["A", utf8_cut(m.content.replace("\n", " "), 70)])
    return out

func ai_digest_size(lines):
    let n = 0
    for l in lines:
        n += len(l[1]) + 4
    return n

# keep the digest within DIGEST_MAX: the oldest answers go first, then the oldest user lines
func ai_digest_trim(lines):
    while ai_digest_size(lines) > DIGEST_MAX and len(lines) > 1:
        let at = -1
        for i in range(len(lines)):
            if lines[i][0] == "A":
                at = i
                break
        lines.remove_at(at if at >= 0 else 0)
    return lines

func ai_digest_text(lines):
    let t = []
    for l in lines:
        t.append(("User: " if l[0] == "U" else "Assistant: ") .. l[1])
    return t.join("\n")

func ai_memory_message(note, lines):
    let t = MEM_HEAD .. "\n"
    if note != "":
        t = t .. note .. "\n\n"
    return t .. "What was said earlier (shortened):\n" .. ai_digest_text(lines)

func ai_fail():
    ai_compact_abort()
    ai_idle()

# the size of the conversation (bytes) against the window: about two bytes per token, compact beyond 60 % of it
func ai_should_compact():
    if len(chat.msgs) < 5:
        return nil
    let total = 0
    for m in chat.msgs:
        total += len(m.content) + 24
    return total > settings.ai_ctx * 12 // 10

func ai_restore_memory(m):
    let body = m.content.slice(len(MEM_HEAD) + 1, len(m.content))
    let k = body.find("What was said earlier (shortened):\n")
    chat.mem_note = (body.slice(0, k) if k >= 0 else body).trim()
    chat.mem_lines = []
    if k >= 0:
        for l in body.slice(k + 35, len(body)).split("\n"):
            if l.starts_with("User: "):
                chat.mem_lines.append(["U", l.slice(6, len(l))])
            elif l.starts_with("Assistant: "):
                chat.mem_lines.append(["A", l.slice(11, len(l))])

func ai_compact_start(svc):
    let n = len(chat.msgs)
    let old = chat.msgs.slice(0, n - 3)
    chat.real = chat.msgs
    if len(chat.mem_lines) == 0 and len(old) > 0 and ai_is_memory(old[0]):
        ai_restore_memory(old[0])                  # a saved conversation that was compacted before
    let prev_note = chat.mem_note
    let fresh = ai_digest(old)
    chat.mem_lines = ai_digest_trim(chat.mem_lines + fresh)
    if settings.ai_engine == "local":
        ai_compact_finish("")
        return nil
    chat.compacting = true
    ai_say("Compacting the earlier conversation ...")
    let ask = ("[Earlier memory note]\n" .. prev_note .. "\n\n" if prev_note != "" else "") .. "[New excerpt]\n" .. ai_digest_text(fresh) .. "\n\n" .. ASK_NOTE
    chat.msgs = [{role: "user", content: ask}]
    ai_dispatch(svc)

# the conversation becomes: memory message, "Understood.", the last three messages; then the pending question is sent
func ai_compact_finish(note):
    let real = chat.real
    let n = len(real)
    chat.mem_note = note
    chat.msgs = [{role: "user", content: ai_memory_message(note, chat.mem_lines)}, {role: "assistant", content: "Understood."}] + real.slice(n - 3, n)
    chat.compacting = false
    chat.real = nil
    chat.busy = true
    chat.view.set_busy(true)
    log("AI compacted " .. to_string(n - 3) .. " messages (" .. ("note + digest" if note != "" else "digest") .. ")")
    ai_say("Compacted " .. to_string(n - 3) .. " messages (" .. ("note + digest" if note != "" else "digest") .. ")")
    let svc = linux_service()
    if svc == nil:
        ai_idle()
        return nil
    ai_dispatch(svc)

# the note could not be made: the digest alone is enough, go on
func ai_compact_recover():
    if chat != nil and chat.compacting:
        ai_compact_finish(chat.mem_note)
        return true
    return false

func ai_compact_abort():
    if chat != nil and chat.compacting:
        chat.msgs = chat.real
        chat.compacting = false
        chat.real = nil

func ai_compacted(note):
    ai_compact_finish(note)

func ai_send(v, text):
    if chat == nil or chat.busy:
        return nil
    text = text.trim()
    if text == "":
        return nil
    let svc = linux_service()
    if svc == nil:
        ai_say("The Linux layer did not start")
        return nil
    chat.msgs.append({role: "user", content: text})
    ai_show("You", text)
    chat.busy = true
    chat.view.set_busy(true)
    ai_say("")
    if settings.ai_compact and ai_should_compact():
        ai_compact_start(svc)
        return nil
    ai_dispatch(svc)

# send chat.msgs to the engine (the answer comes back through ai_message / ai_local_done)
func ai_dispatch(svc):
    if settings.ai_engine == "local":
        ai_local_start(svc)
        return nil
    let msgs = [{role: "system", content: ai_system()}] + chat.msgs
    let mname = settings.ai_model if settings.ai_model != "" else AI_MODEL
    let req = {model: mname, messages: msgs, max_tokens: 1024 + 1024 * settings.ai_think}
    if mname.find("gpt-oss") >= 0:
        req.reasoning_effort = ["low", "low", "medium", "high"][settings.ai_think]
    elif mname.find("qwen3") >= 0:
        req.reasoning_effort = "none" if settings.ai_think == 0 else "default"
    try:
        disk_conn().write_file("/etc/ai.req", json.stringify(req))
    catch e:
        ai_fail()
        ai_say("Cannot write the request: " .. e.message)
        return nil
    ipc.send(svc, "ai\tchat\t" .. (settings.ai_base if settings.ai_base != "" else AI_BASE) .. "\t" .. settings.ai_key)

const AI_DIR = "/opt/ai"
const CTX_CHOICES = [8192, 16384, 32768, 65536]

func last_part(s, sep):
    let parts = s.split(sep)
    return parts[len(parts) - 1]

func ai_model(id):
    for m in aimodels.MODELS:
        if m[0] == id:
            return m
    return nil

func ai_model_path(m):
    return AI_DIR .. "/models/" .. last_part(m[4], "/")

func ai_installed(m):
    try:
        return disk_conn().stat(ai_model_path(m)).size == m[5]
    catch e:
        return false

func ai_mkdirs():
    for d in [AI_DIR, AI_DIR .. "/models"]:
        try:
            disk_conn().mkdir(d)
        catch e:
            pass

# the prompt of a model: its own chat template around the conversation; [text, stop text]
func ai_build_prompt(tmpl, msgs):
    let sys = ai_system()
    let t = ""
    if tmpl == "chatml" or tmpl == "qwen3":
        t = "<|im_start|>system\n" .. sys .. "<|im_end|>\n"
        for m in msgs:
            t = t .. "<|im_start|>" .. m.role .. "\n" .. m.content .. "<|im_end|>\n"
        t = t .. "<|im_start|>assistant\n" .. ("<think>\n\n</think>\n\n" if tmpl == "qwen3" and settings.ai_think == 0 else "")
        return [t, "<|im_end|>"]
    if tmpl == "llama3":
        t = "<|start_header_id|>system<|end_header_id|>\n\n" .. sys .. "<|eot_id|>"
        for m in msgs:
            t = t .. "<|start_header_id|>" .. m.role .. "<|end_header_id|>\n\n" .. m.content .. "<|eot_id|>"
        return [t .. "<|start_header_id|>assistant<|end_header_id|>\n\n", "<|eot_id|>"]
    if tmpl == "gemma":
        let first = true
        for m in msgs:
            t = t .. "<start_of_turn>" .. ("user" if m.role == "user" else "model") .. "\n" .. ((sys .. "\n\n") if first and m.role == "user" else "") .. m.content .. "<end_of_turn>\n"
            first = false
        return [t .. "<start_of_turn>model\n", "<end_of_turn>"]
    if tmpl == "bitnet":
        t = "System: " .. sys .. "<|eot_id|>"
        for m in msgs:
            t = t .. ("User: " if m.role == "user" else "Assistant: ") .. m.content .. "<|eot_id|>"
        return [t .. "Assistant: ", "<|eot_id|>"]
    if tmpl == "falcon3":
        t = "<|system|>\n" .. sys .. "\n"
        for m in msgs:
            t = t .. ("<|user|>\n" if m.role == "user" else "<|assistant|>\n") .. m.content .. "\n"
        return [t .. "<|assistant|>\n", "<|endoftext|>"]
    t = sys .. "\n\n"
    for m in msgs:
        t = t .. ("User: " if m.role == "user" else "Assistant: ") .. m.content .. "\n"
    return [t .. "Assistant:", "\nUser:"]

# the oldest messages go first when the conversation is longer than the context can hold (about two characters per token)
func ai_fit_msgs(ctx):
    let limit = ctx * 2 - 800
    let total = 0
    let keep = []
    let i = len(chat.msgs) - 1
    while i >= 0:
        total += len(chat.msgs[i].content) + 24
        if total > limit and len(keep) > 0:
            break
        keep.insert(0, chat.msgs[i])
        i -= 1
    return keep

func ai_local_start(svc):
    let sh = find_shell()
    let custom = settings.ai_local != ""
    let m = ai_model(settings.ai_lmodel)
    if not custom and (m == nil or not ai_installed(m)):
        ai_fail()
        ai_say("Choose a local model first: Settings > Local models ...")
        ai_models_open(nil)
        return nil
    let env = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin:/opt/ai/bin", "HOME=/root", "LANG=C.UTF-8", "LD_LIBRARY_PATH=/opt/ai/bin"]
    let ses = {n: -1, queue: [], term: XSink(), frame: nil, last: "", sink: true}
    ses.done = ai_local_done
    chat.ses = ses
    ai_mkdirs()
    if custom:
        try:
            disk_conn().write_file("/etc/ai.prompt", ai_local_prompt())
            disk_conn().write_file("/etc/ai.out", "")
        catch e:
            ai_fail()
            ai_say("Cannot write the prompt: " .. e.message)
            return nil
        if sh == nil:
            ai_fail()
            ai_say("No Linux shell on the disk (install a Linux pack from C-OS Apps)")
            return nil
        chat.out = "/etc/ai.out"
        pty_waiting.append(ses)
        ipc.send(svc, "ptyrun\t24\t80\t/\t" .. sh .. "\t" .. sh .. "\x1f-c\x1f" .. settings.ai_local .. " > /etc/ai.out 2>/etc/ai.err\t" .. env.join("\x1f"))
        return nil
    let ctx = settings.ai_ctx
    let pr = ai_build_prompt(m[7], ai_fit_msgs(ctx))
    try:
        disk_conn().write_file(AI_DIR .. "/prompt.txt", pr[0])
    catch e:
        ai_fail()
        ai_say("Cannot write the prompt: " .. e.message)
        return nil
    chat.out = AI_DIR .. "/out.txt"
    chat.model = m
    pty_waiting.append(ses)
    let npred = settings.ai_npred * [1, 2, 4, 8][settings.ai_think]        # thinking models need room for their thoughts
    ipc.send(svc, "ptyrun\t24\t80\t/\t" .. AI_DIR .. "/bin/sp-ai\t" .. AI_DIR .. "/bin/sp-ai\x1f" .. ai_model_path(m) .. "\x1f" .. AI_DIR .. "/prompt.txt\x1f" .. chat.out .. "\x1f" .. to_string(ctx) .. "\x1f" .. to_string(npred) .. "\x1f" .. pr[1] .. "\t" .. env.join("\x1f"))

# what the model wrote, without llama.cpp's own lines
func ai_clean(raw):
    let keep = []
    for l in raw.split("\n"):
        if l.starts_with("llama_completion:") or l.starts_with("llama_perf") or l.starts_with("[sp-ai]"):
            continue
        keep.append(l)
    return ai_strip_think(keep.join("\n").replace("[end of text]", ""))

func ai_local_done():
    if chat == nil:
        return nil
    let out = ""
    try:
        out = ai_clean(disk_conn().read_file(chat.out))
    catch e:
        out = ""
    ai_idle()
    if out == "":
        ai_compact_abort()
        let why = ""
        try:
            let lg = disk_conn().read_file(chat.out .. ".log") if chat.out != "/etc/ai.out" else disk_conn().read_file("/etc/ai.err")
            let ls = lg.trim().split("\n")
            why = ls[len(ls) - 1]
            for l in ls:
                if l.find("error") >= 0 or l.find("not enough") >= 0:
                    why = l
        catch e:
            why = ""
        ai_say("The local model gave no answer" .. (": " .. why.slice(0, 140) if why != "" else " (is /opt/ai/bin/sp-ai installed?)"))
        return nil
    if chat.compacting:
        ai_compacted(out)
        return nil
    chat.msgs.append({role: "assistant", content: out})
    ai_show("AI", out)
    ai_commit()
    try:
        let lg = disk_conn().read_file(chat.out .. ".log").split("\n")[0]
        ai_say(lg.replace("[sp-ai] ", "") if lg.starts_with("[sp-ai]") else "")
    catch e:
        ai_say("")

# ---- local models: the list, the download (linuxd) and the check of the hash (sp-ai --verify, native) ----
let mdl = nil

func mdl_say(t):
    if mdl != nil:
        mdl.status.set_text(t)

func mdl_items():
    let items = []
    for m in aimodels.MODELS:
        let mark = "[ready] " if ai_installed(m) else "        "
        let cur = " *" if m[0] == settings.ai_lmodel else ""
        items.append(mark .. m[1] .. "  " .. m[2] .. " " .. m[3] .. "  " .. mib(m[5]) .. cur)
    return items

func mdl_refresh():
    if mdl == nil:
        return nil
    mdl.list.items = mdl_items()
    mdl.list.dirty()

func mdl_use(m):
    settings.ai_lmodel = m[0]
    settings.ai_engine = "local"
    save_settings()
    mdl_refresh()
    ai_sync_view()
    mdl_say("Using " .. m[1] .. " (context " .. to_string(settings.ai_ctx // 1024) .. "K)")

func ai_models_open(b):
    if mdl != nil:
        desk.activate(mdl.frame)
        return nil
    let p = place()
    let list = gui.listbox(mdl_items(), nil, 13)
    let status = gui.label("1-bit / 1.58-bit models (0.5B-8B) and 4-bit models (up to 2B). Pick one and press Download.", 1, 440)
    mdl = {list: list, status: status, frame: nil, busy: false, cur: nil}
    func chosen():
        let i = list.selected
        if i < 0 or i >= len(aimodels.MODELS):
            return nil
        return aimodels.MODELS[i]
    func download(w):
        let m = chosen()
        if m == nil or mdl.busy:
            return nil
        if ai_installed(m):
            mdl_use(m)
            return nil
        let svc = linux_service()
        if svc == nil:
            mdl_say("The Linux layer did not start")
            return nil
        ai_mkdirs()
        mdl.busy = true
        mdl.cur = m
        mdl_say("Downloading " .. m[1] .. " (the Linux layer is busy meanwhile) ...")
        ipc.send(svc, "ai\tpull\t" .. m[4] .. "\t" .. ai_model_path(m) .. "\t" .. to_string(m[5]))
    func use(w):
        let m = chosen()
        if m == nil:
            return nil
        if not ai_installed(m):
            mdl_say("Download " .. m[1] .. " first")
            return nil
        mdl_use(m)
    func remove(w):
        let m = chosen()
        if m == nil or mdl.busy:
            return nil
        for f in [ai_model_path(m), ai_model_path(m) .. ".part"]:
            try:
                disk_conn().unlink(f)
            catch e:
                pass
        mdl_refresh()
        mdl_say("Deleted " .. m[1])
    func ctx_changed(w):
        settings.ai_ctx = CTX_CHOICES[w.selected]
        save_settings()
        mdl_say("Context: " .. to_string(settings.ai_ctx // 1024) .. "K tokens (cut down automatically when the memory is short)")
    let cur = 0
    for i in range(len(CTX_CHOICES)):
        if CTX_CHOICES[i] == settings.ai_ctx:
            cur = i
    let ctxdd = gui.dropdown(["Context 8K (default)", "Context 16K", "Context 32K", "Context 64K"], cur, ctx_changed)
    let bar = gui.row([gui.button("Download", download), gui.button("Use", use), gui.button("Delete", remove), ctxdd], 6, 0)
    let col = gui.column([list, bar, status], 6, 6)
    col.set_size(480, 330)
    mdl.frame = desk.open_window("Local models", p[0], p[1], 480, 356, col)
    func closing(f):
        mdl = nil
        return true
    mdl.frame.on_close = closing

func mdl_message(q):
    if mdl == nil:
        return nil
    if q[0] == "ai_pull":
        let done = to_int(q[1])
        let total = to_int(q[2])
        mdl_say("Downloading " .. mdl.cur[1] .. ": " .. to_string(done // 1048576) .. " / " .. to_string(total // 1048576) .. " MiB (" .. to_string(done * 100 // imax(total, 1)) .. "%)")
    elif q[0] == "ai_pull_err":
        mdl.busy = false
        mdl_say("Download failed: " .. (q[1] if len(q) > 1 else "?"))
    elif q[0] == "ai_pulled":
        mdl_say("Checking " .. mdl.cur[1] .. " (SHA-256) ...")
        let sh = find_shell()
        let svc = linux_service()
        if sh == nil or svc == nil:
            mdl.busy = false
            mdl_say("Downloaded, but there is no Linux shell to check the hash")
            return nil
        let ses = {n: -1, queue: [], term: XSink(), frame: nil, last: "", sink: true}
        ses.done = mdl_verified
        pty_waiting.append(ses)
        let cmd = AI_DIR .. "/bin/sp-ai --verify " .. ai_model_path(mdl.cur) .. " " .. mdl.cur[6] .. " > " .. AI_DIR .. "/verify.txt; echo rc=$? >> " .. AI_DIR .. "/verify.txt"
        ipc.send(svc, "ptyrun\t24\t80\t/\t" .. sh .. "\t" .. sh .. "\x1f-c\x1f" .. cmd .. "\tPATH=/usr/bin:/bin")

func mdl_verified():
    if mdl == nil:
        return nil
    mdl.busy = false
    let t = ""
    try:
        t = disk_conn().read_file(AI_DIR .. "/verify.txt")
    catch e:
        t = ""
    let m = mdl.cur
    if t.find("rc=0") >= 0:
        mdl_refresh()
        mdl_use(m)
        mdl_say("Ready: " .. m[1] .. " (hash verified). Use the chat to talk to it.")
    else:
        try:
            disk_conn().unlink(ai_model_path(m))
        catch e:
            pass
        mdl_refresh()
        mdl_say("The file is not the expected one (hash differs); it was deleted. Press Download to try again.")

# the answer of an OpenAI-compatible service: choices[0].message.content
func ai_reply_text(raw):
    let v = nil
    try:
        v = json.parse(raw)
    catch e:
        return [false, "The answer is not JSON: " .. raw.slice(0, 160)]
    if type(v) == "table" and "error" in v:
        let er = v.error
        return [false, (er.message if type(er) == "table" and "message" in er else to_string(er))]
    try:
        let c = v.choices[0].message.content
        return [true, c if type(c) == "string" else to_string(c)]
    catch e:
        return [false, "Unexpected answer: " .. raw.slice(0, 160)]

func ai_message(q):
    if chat == nil:
        return nil
    ai_idle()
    if q[0] == "ai_err":
        if ai_compact_recover():
            return nil
        ai_say("Error: " .. (q[1] if len(q) > 1 else "?"))
        return nil
    let raw = ""
    try:
        raw = disk_conn().read_file("/etc/ai.resp")
    catch e:
        ai_say("Cannot read the answer: " .. e.message)
        return nil
    let r = ai_reply_text(raw)
    if not r[0]:
        if ai_compact_recover():
            return nil
        ai_say("Error (HTTP " .. (q[1] if len(q) > 1 else "?") .. "): " .. r[1])
        return nil
    let answer = ai_strip_think(r[1])
    if chat.compacting:
        ai_compacted(answer)
        return nil
    chat.msgs.append({role: "assistant", content: answer})
    ai_show("AI", answer)
    ai_commit()
    ai_say("")

func ai_settings(b):
    let p = place()
    let eng = gui.dropdown(["Online (API key)", "Local (llama.cpp)"], 0 if settings.ai_engine == "api" else 1)
    let base = gui.input(settings.ai_base if settings.ai_base != "" else AI_BASE)
    let model = gui.input(settings.ai_model if settings.ai_model != "" else AI_MODEL)
    let key = gui.input(settings.ai_key, "API key (for example a Groq key)")
    let local = gui.input(settings.ai_local, "(empty: the model chosen in Local models)")
    let comp = gui.checkbox("Compact long conversations automatically", settings.ai_compact)
    let note = gui.label("The key is kept on this computer only (/etc/sprintos.json) and sent only to the service above.", 1, 300)
    let frame = nil
    func save(w):
        settings.ai_engine = "api" if eng.selected == 0 else "local"
        settings.ai_base = base.text.trim()
        settings.ai_model = model.text.trim()
        settings.ai_key = key.text.trim()
        settings.ai_local = local.text.trim()
        settings.ai_compact = comp.checked
        save_settings()
        ai_say("Saved: " .. ("online" if settings.ai_engine == "api" else "local"))
        desk.close_frame(frame)
    let grid = gui.grid(2, [gui.label("Engine"), eng, gui.label("Service URL"), base, gui.label("Model"), model, gui.label("API key"), key, gui.label("Own command"), local], 4, 4)
    frame = desk.open_window("AI settings", p[0], p[1], 460, 250, gui.column([grid, comp, note, gui.row([gui.button("Save", save), gui.button("Local models ...", ai_models_open)], 6, 0)], 6, 6))

const AI_API_MODELS = [["openai/gpt-oss-20b", "GPT-OSS 20B"], ["openai/gpt-oss-120b", "GPT-OSS 120B"], ["qwen/qwen3-32b", "Qwen3 32B"], ["llama-3.3-70b-versatile", "Llama 3.3 70B"]]

func ai_model_items():
    let items = []
    for a in AI_API_MODELS:
        items.append(["api:" .. a[0], a[1], "Online (API key)", true])
    for m in aimodels.MODELS:
        items.append(["local:" .. m[0], m[1], "Local " .. m[2] .. " " .. m[3] .. "  " .. mib(m[5]) .. ("  ready" if ai_installed(m) else "  tap to download"), ai_installed(m)])
    return items

func ai_current_key():
    if settings.ai_engine == "local":
        return "local:" .. settings.ai_lmodel
    return "api:" .. (settings.ai_model if settings.ai_model != "" else AI_MODEL)

func ai_current_name():
    let k = ai_current_key()
    for it in ai_model_items():
        if it[0] == k:
            return it[1]
    return "Choose a model" if settings.ai_engine == "local" else k.slice(4, len(k))

# models with their own thinking mode (the slider sets the effort they are given): gpt-oss and qwen3 (online), the qwen3-based local models
func ai_think_native():
    if settings.ai_engine == "local":
        let m = ai_model(settings.ai_lmodel)
        return m != nil and m[7] == "qwen3"
    let n = settings.ai_model if settings.ai_model != "" else AI_MODEL
    return n.find("gpt-oss") >= 0 or n.find("qwen3") >= 0

# every other model can be made to think by asking it to write its reasoning between <think> and </think> first (the tags are hidden when the answer is shown)
func ai_think_on():
    return true

func ai_think_prompt():
    if settings.ai_think == 0 or ai_think_native():
        return ""
    let how = ["", "Think briefly first.", "Think step by step first, writing out each calculation.", "Think step by step first, writing out each calculation, then check your result once more before answering."][settings.ai_think]
    return " Before answering, write your reasoning between <think> and </think>. " .. how .. " After </think> give only the final answer."

# the answer without the thoughts
func ai_strip_think(t):
    let e = t.find("</think>")
    if e >= 0:
        t = t.slice(e + 8, len(t))
    else:
        let b = t.find("<think>")
        if b >= 0:
            t = "(the model ran out of room while thinking) " .. t.slice(b + 7, len(t)).trim()
    return t.trim()

func ai_sync_view():
    if chat == nil:
        return nil
    let v = chat.view
    v.title = "SprintOS AI"
    v.model_items = ai_model_items()
    v.model_key = ai_current_key()
    v.title = ai_current_name()
    v.think_enabled = ai_think_on()
    v.think_index = settings.ai_think
    v.ctx_index = 0
    for i in range(len(CTX_CHOICES)):
        if CTX_CHOICES[i] == settings.ai_ctx:
            v.ctx_index = i
    v.dirty()

func ai_pick_model(v, key):
    let id = key.slice(key.find(":") + 1, len(key))
    if key.starts_with("api:"):
        settings.ai_model = id
        settings.ai_engine = "api"
        save_settings()
        ai_sync_view()
        ai_say("")
        if settings.ai_key == "":
            ai_say("This model is online: enter your API key in Settings")
        return nil
    let m = ai_model(id)
    if m == nil:
        return nil
    if not ai_installed(m):
        ai_say(m[1] .. " is not on this computer yet: press Download")
        ai_models_open(nil)
        return nil
    settings.ai_lmodel = id
    settings.ai_engine = "local"
    save_settings()
    ai_sync_view()
    ai_say("")

# ---- conversation history (/etc/ai.history on the disk) and the 256-character memory ------------------------------------------------
const AI_HIST = "/etc/ai.history"
const AI_HIST_MAX = 20

# cut s to at most n bytes without splitting a UTF-8 character
func utf8_cut(s, n):
    if len(s) <= n:
        return s
    let i = n
    while i > 0 and (s[i] & 192) == 128:
        i -= 1
    return s.slice(0, i)

func hist_load():
    try:
        let v = json.parse(disk_conn().read_file(AI_HIST))
        if type(v) == "table" and "chats" in v and type(v.chats) == "array":
            return v.chats
    catch e:
        pass
    return []

func hist_store(chats):
    try:
        try:
            disk_conn().mkdir("/etc")
        catch e:
            pass
        disk_conn().write_file(AI_HIST, json.stringify({chats: chats}))
        disk_conn().sync()
    catch e:
        log("history not saved: " .. e.message)

# the conversation is saved after every answer (the newest AI_HIST_MAX conversations are kept)
func ai_commit():
    if chat == nil or len(chat.msgs) == 0:
        return nil
    let chats = hist_load()
    if chat.id == 0:
        let top = 0
        for c in chats:
            if c.id > top:
                top = c.id
        chat.id = top + 1
    let title = "Chat"
    for m in chat.msgs:
        if m.role == "user":
            title = utf8_cut(m.content.replace("\n", " "), 48)
            break
    let msgs = []
    for m in chat.msgs:
        msgs.append({role: m.role, content: utf8_cut(m.content, 6000)})
    let out = []
    for c in chats:
        if c.id != chat.id:
            out.append(c)
    out.append({id: chat.id, title: title, msgs: msgs})
    while len(out) > AI_HIST_MAX:
        out.remove_at(0)
    hist_store(out)
    log("AI history saved: " .. to_string(len(out)) .. " chats, " .. to_string(len(chat.msgs)) .. " messages")

func ai_load_chat(c):
    chat.msgs = []
    chat.id = c.id
    chat.mem_note = ""
    chat.mem_lines = []
    chat.view.clear()
    for m in c.msgs:
        chat.msgs.append({role: m.role, content: m.content})
        ai_show("You" if m.role == "user" else "AI", m.content)
    ai_say("Opened: " .. c.title)

func ai_history_open(b):
    let chats = hist_load()
    let items = []
    let ids = []
    let i = len(chats) - 1
    while i >= 0:
        items.append(chats[i].title .. "  (" .. to_string(len(chats[i].msgs)) .. ")")
        ids.append(i)
        i -= 1
    let p = place()
    let lb = gui.listbox(items if len(items) > 0 else ["(no saved conversations yet)"], nil, 9)
    lb.set_size(330, 100)
    let frame = nil
    func pick():
        if len(items) == 0 or lb.selected < 0:
            return nil
        return chats[ids[lb.selected]]
    func open_it(w):
        let c = pick()
        if c == nil or chat == nil:
            return nil
        if chat.busy:
            ai_say("Wait for the answer first")
            return nil
        ai_load_chat(c)
        desk.close_frame(frame)
    func del_it(w):
        let c = pick()
        if c == nil:
            return nil
        let keep = []
        for x in chats:
            if x.id != c.id:
                keep.append(x)
        hist_store(keep)
        if chat != nil and chat.id == c.id:
            chat.id = 0
        desk.close_frame(frame)
        ai_history_open(b)
    func del_all(w):
        hist_store([])
        if chat != nil:
            chat.id = 0
        desk.close_frame(frame)
    frame = desk.open_window("Chat history", p[0], p[1], 360, 210, gui.column([lb, gui.row([gui.button("Open", open_it), gui.button("Delete", del_it), gui.button("Delete all", del_all)], 6, 0)], 6, 6))

func ai_memory_open(b):
    let p = place()
    let ta = gui.textarea(settings.ai_memory, 5)
    ta.max_len = 256
    let count = gui.label(to_string(settings.ai_memory.char_count()) .. " / 256 characters", 1, 0)
    func changed(w):
        count.set_text(to_string(ta.text.char_count()) .. " / 256 characters")
    ta.on_change = changed
    let frame = nil
    func save(w):
        settings.ai_memory = ta.text.trim()
        save_settings()
        ai_say("Memory saved (" .. to_string(settings.ai_memory.char_count()) .. " characters): the assistant sees it in every chat")
        desk.close_frame(frame)
    func clear(w):
        ta.set_text("")
    frame = desk.open_window("Memory", p[0], p[1], 360, 220, gui.column([gui.label("Things the assistant should always remember (for example your name or how you like answers). At most 256 characters.", 1, 340), ta, count,
                                                                         gui.row([gui.button("Save", save), gui.button("Clear", clear)], 6, 0)], 6, 6))

func ai_open(ic = nil):
    if chat != nil:
        desk.activate(chat.frame)
        return nil
    let p = place()
    let lm = ai_model(settings.ai_lmodel)
    let view = chatui.ChatView(ai_send, "SprintOS AI" .. ((" - " .. lm[1]) if settings.ai_engine == "local" and lm != nil else ""))
    view.on_new = ai_new
    view.on_model = ai_pick_model
    view.ctx_labels = ["8K", "16K", "32K", "64K"]
    view.think_labels = ["Off", "Low", "Medium", "High"]
    func on_ctx(vv, i):
        settings.ai_ctx = CTX_CHOICES[i]
        save_settings()
        ai_say("Context " .. vv.ctx_labels[i] .. " tokens (cut down automatically when the memory is short)")
    func on_think(vv, i):
        settings.ai_think = i
        save_settings()
        ai_say("Thinking: " .. vv.think_labels[i] .. ("" if ai_think_native() or i == 0 else " (this model is asked to think in writing first)"))
    view.on_ctx = on_ctx
    view.on_think = on_think
    view.on_settings = ai_settings
    view.on_memory = ai_memory_open
    view.on_history = ai_history_open
    view.suggestions = ["Explain what SprintOS is", "Teach me a few terminal commands", "Write a short poem about the sea"]
    chat = {view: view, msgs: [], busy: false, frame: nil, ses: nil, id: 0, compacting: false, real: nil, mem_note: "", mem_lines: [], since: nil, live_logged: false, out: ""}
    ai_sync_view()
    view.set_size(560, 420)
    chat.frame = desk.open_window("AI Chat", p[0], p[1], 560, 446, view)
    func closing(f):
        chat = nil
        return true
    chat.frame.on_close = closing
    desk.set_focus(view.composer)
    if settings.ai_engine == "api" and settings.ai_key == "" and settings.ai_base == "":
        ai_say("Press Settings and enter your API key (for example from Groq) to start")
    if settings.aihist > 0:                       # a test aid: open this saved conversation first
        for c in hist_load():
            if c.id == settings.aihist:
                ai_load_chat(c)
    if settings.aitest != "":
        let t = settings.aitest
        settings.aitest = ""
        ai_send(view, t)
    log("open AI Chat")

desk.every(400, a => (chat.view.tick() if chat != nil else nil))
desk.every(1000, ai_live_poll)

# messages from the Linux layer
func linux_message(text):
    let q = text.split("\t")
    if q[0].starts_with("cosapp_"):
        store_message(q)
    elif q[0] == "ai_done" or q[0] == "ai_err":
        ai_message(q)
    elif q[0] == "ai_pull" or q[0] == "ai_pulled" or q[0] == "ai_pull_err":
        mdl_message(q)
    elif q[0] == "shmseg":
        xdisplay_message(q)
    elif q[0] == "ok" and len(q) > 2:
        if len(pty_waiting) > 0:
            let ses = pty_waiting[0]
            pty_waiting.remove_at(0)
            ses.n = to_int(q[1])
            ptys[ses.n] = ses
            for h in ses.queue:
                ipc.send(linux_pid, "ptyin\t" .. q[1] .. "\t" .. h)
            ses.queue = []
            log("Shell is pty " .. q[1] .. ", pid " .. q[2])
    elif q[0] == "err":
        if len(pty_waiting) > 0:
            let ses2 = pty_waiting[0]
            pty_waiting.remove_at(0)
            ses2.term.feed("\r\n[cannot start: " .. (q[1] if len(q) > 1 else "?") .. "]\r\n")
            ses2.term.finished = true
    elif q[0] == "pty_out" and len(q) > 2:
        let ses3 = ptys[to_int(q[1])]
        if ses3 != nil:
            ses3.term.feed(sslcore.unhex(q[2]))
    elif q[0] == "pty_hup":
        let ses4 = ptys[to_int(q[1])]
        if ses4 != nil:
            ses4.term.finished = true
            ses4.term.feed("\r\n[process finished]\r\n")
            if ses4.done != nil:
                ptys[to_int(q[1])] = nil
                ses4.done()


# ---- the Linux display: an X server (Xvfb) in the Linux layer keeps its screen in a shared file; guid shows it in a window ----
# /etc/xstart.sh starts the X server (-fbdir /dev/shm) and the programs; the window copies the screen (XWD header, then 32-bit pixels) every few frames.
const XSCREEN = "/dev/shm/Xvfb_screen0"
let glwins = []                 # the game windows (GLView)

func be32(b, o):
    return (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]

# gui key names -> X keysyms
const XKEYS = {Enter: 0xff0d, Backspace: 0xff08, Tab: 0xff09, Escape: 0xff1b, Left: 0xff51, Up: 0xff52, Right: 0xff53, Down: 0xff54, Home: 0xff50, End: 0xff57,
               PageUp: 0xff55, PageDown: 0xff56, Delete: 0xffff, Insert: 0xff63, Space: 0x20,
               F1: 0xffbe, F2: 0xffbf, F3: 0xffc0, F4: 0xffc1, F5: 0xffc2, F6: 0xffc3, F7: 0xffc4, F8: 0xffc5, F9: 0xffc6, F10: 0xffc7, F11: 0xffc8, F12: 0xffc9}

# sp-xinput (a Linux program on a pseudo terminal) takes one command per line; the output of its terminal is dropped
class XView extends gui.Widget:
    let canvas = nil
    let send = nil                     # function(line)
    let lx = -1
    let ly = -1
    let sw = 0
    let sh = 0
    let im = nil                       # the Japanese input method (Ctrl+Space or Alt+` turns it on and off)
    let dict_size = 0                  # bytes of the big dictionary still to come (0: none)
    let dict_off = 0
    let dict_tried = false             # the big dictionary is read once, when the input method is first turned on
    let skip_space = false             # the Space key that the input method took arrives once more as text
    override func init(self, w, h, send):
        super(0, 0, w, h)
        self.focusable = true
        self.send = send
        self.im = ime.Ime()
    override func draw_self(self, c, ax, ay):
        c.fill_rect(ax, ay, self.w, self.h, 0x000000)
        if self.canvas != nil:
            c.blit(self.canvas, ax, ay)
        if self.im.on:
            let pe = self.im.preedit()
            let label = "あ" if not self.im.katakana else "ア"
            if self.dict_size > 0:
                label = label .. " 辞書 " .. to_string(self.dict_off * 100 // self.dict_size) .. "%"
            c.fill_rect(ax, ay + self.h - 18, self.w, 18, 0x20304a)
            c.text(ax + 6, ay + self.h - 15, label .. " " .. pe, 0xffffff)
    func inside(self, x, y):
        return self.canvas != nil and x >= 0 and y >= 0 and x < self.sw and y < self.sh
    func move_to(self, x, y):
        if (x != self.lx or y != self.ly) and self.inside(x, y):
            self.lx = x
            self.ly = y
            if settings.debug:
                log("X pointer " .. to_string(x) .. "," .. to_string(y))
            self.send("m " .. to_string(x) .. " " .. to_string(y))
    # the pointer moves without a button: the widget has no hook for it, so each frame looks where the pointer is
    override func on_tick(self, ms):
        if self.im.loading():
            self.im.load_step(300)             # a slice per frame: the desktop keeps running while the dictionary loads
            if not self.im.loading() and self.dict_size > 0:
                self.dict_next()
        if self.app != nil:
            self.move_to(self.app.mx - self.abs_x(), self.app.my - self.abs_y())
    func load_dict(self):
        if self.dict_tried:
            return nil
        self.dict_tried = true
        try:
            self.dict_size = disk_conn().stat(SKK_DICT_PATH).size
            self.dict_off = 0
            log("ime: loading " .. SKK_DICT_PATH .. " (" .. to_string(self.dict_size) .. " bytes)")
            self.dict_next()
        catch e:
            self.dict_size = 0
            log("ime: no big dictionary (" .. e.message .. ")")
    # the next piece of the dictionary file, cut at its last newline (a read of the whole file would split a Japanese character at a chunk border)
    func dict_next(self):
        let n = self.dict_size - self.dict_off
        if n <= 0:
            self.dict_size = 0
            log("ime: dictionary loaded, " .. to_string(self.im.size()) .. " readings")
            return nil
        if n > 65536:
            n = 65536
        try:
            let b = disk_conn().read_bytes(SKK_DICT_PATH, self.dict_off, n)
            let end = len(b)
            if self.dict_off + n < self.dict_size:
                let e = len(b) - 1
                while e >= 0 and b[e] != 10:
                    e = e - 1
                if e >= 0:
                    end = e + 1
            self.im.load_start(str.from_bytes(b.slice(0, end)))
            self.dict_off = self.dict_off + end
        catch e:
            self.dict_size = 0
            self.im.lines = nil
            log("ime: dictionary stopped (" .. e.message .. ")")
    override func on_mouse_down(self, px, py, button):
        self.pressed = true
        self.move_to(px - self.abs_x(), py - self.abs_y())
        self.send("b " .. to_string(button) .. " 1")
    override func on_drag(self, px, py):
        self.move_to(px - self.abs_x(), py - self.abs_y())
    override func on_mouse_up(self, px, py, button, inside):
        if self.pressed:
            self.pressed = false
            self.move_to(px - self.abs_x(), py - self.abs_y())
            self.send("b " .. to_string(button) .. " 0")
    override func on_wheel(self, dy):
        let b = 4 if dy < 0 else 5
        self.send("b " .. to_string(b) .. " 1")
        self.send("b " .. to_string(b) .. " 0")
        return true
    func tap(self, sym, mods):
        for m in mods:
            self.send("k " .. to_string(m) .. " 1")
        self.send("k " .. to_string(sym) .. " 1")
        self.send("k " .. to_string(sym) .. " 0")
        for m in mods:
            self.send("k " .. to_string(m) .. " 0")
    # text from the input method (or the keyboard) into the X program: ASCII as key taps, anything else as a Unicode character
    func put_text(self, s):
        for cp in s.codepoints():
            if cp >= 32 and cp < 127:
                self.tap(cp, [])
            elif cp >= 128:
                self.send("t " .. to_string(cp))
    override func on_text(self, s):
        if self.skip_space and s == " ":
            self.skip_space = false
            return nil
        self.skip_space = false
        for ch in s.codepoints():
            let one = str.from_codepoint(ch)
            let r = self.im.text(one) if self.im.on else nil
            if r == nil:
                if ch >= 32 and ch < 127:
                    self.tap(ch, [])
            else:
                self.put_text(r)
    override func on_key(self, k):
        if k == "Ctrl+Space" or k == "Alt+`":
            self.put_text(self.im.commit())
            self.im.on = not self.im.on
            if self.im.on:
                self.load_dict()
            return nil
        if self.im.on and not self.im.empty():
            let r = self.im.key(k)
            if r != nil:
                self.put_text(r)
                if k == "Space":
                    self.skip_space = true
                if k == "Space" or k == "Enter" or k == "Backspace" or k == "Escape" or k == "Tab":
                    return nil
        let mods = []
        let base = k
        let more = true
        while more:
            more = false
            if base.starts_with("Ctrl+") and len(base) > 5:
                mods.append(0xffe3)
                base = base.slice(5, len(base))
                more = true
            elif base.starts_with("Alt+") and len(base) > 4:
                mods.append(0xffe9)
                base = base.slice(4, len(base))
                more = true
            elif base.starts_with("Shift+") and len(base) > 6:
                mods.append(0xffe1)
                base = base.slice(6, len(base))
                more = true
        if base in XKEYS:
            self.tap(XKEYS[base], mods)
        elif len(mods) > 0 and base.char_count() == 1:
            for cp in base.codepoints():
                self.tap(cp, mods)

# Minecraft Classic (mc-classic-c, /mc and /resources on the disk): drawn by the GPU through Mesa in the Linux layer, shown in a game window
func open_minecraft(ic = nil):
    for v in glwins:
        if v.frame != nil:
            desk.activate(v.frame)
            return nil
    let svc = linux_service()
    if svc == nil:
        log("open Minecraft: the Linux layer did not start")
        return nil
    ipc.send(svc, "run\t/mc\t\tHOME=/root\x1fGLSHIM_WIN=/dev/shm/glwin0\x1fPATH=/usr/bin:/bin" .. ("\x1fGLSHIM_DEBUG=1\x1fGLSHIM_BEEP=1" if settings.debug else ""))
    log("starting Minecraft")

func open_xdisplay(ic = nil, script = "/etc/xstart.sh"):
    if xdisp != nil:
        return nil
    let svc = linux_service()
    if svc == nil:
        log("open Linux display: the Linux layer did not start")
        return nil
    let p = place()
    let helper = {n: -1, queue: [], term: XSink(), frame: nil, last: "", sink: true}
    func xsend(line):
        if settings.debug and not line.starts_with("m "):
            log("xsend " .. line)
        let hx = hex_of(line .. "\n")
        if helper.n < 0:
            helper.queue.append(hx)
        else:
            ipc.send(svc, "ptyin\t" .. to_string(helper.n) .. "\t" .. hx)
    let view = XView(640, 480, xsend)
    xdisp = {view: view, seg: nil, off: 0, asked: 0, frame: nil, n: 0, w: 0, h: 0, helper: helper}
    xdisp.frame = desk.open_window("Linux display", p[0], p[1], 652, 514, view)
    func closing(f):
        if helper.n >= 0:
            ipc.send(svc, "ptyclose\t" .. to_string(helper.n))
            ptys[helper.n] = nil
        else:
            pty_waiting = pty_waiting.filter(x => x != helper)
        if xdisp.seg != nil:
            ipc.shm_close(xdisp.seg[0])
        xdisp = nil
        return true
    xdisp.frame.on_close = closing
    ipc.send(svc, "run\t/usr/bin/dash\t/usr/bin/dash\x1f" .. script .. "\tHOME=/root\x1fPATH=/usr/bin:/bin:/usr/sbin:/sbin")
    pty_waiting.append(helper)
    ipc.send(svc, "ptyrun\t24\t80\t/\t/usr/bin/sp-xinput\t/usr/bin/sp-xinput\tDISPLAY=:1\x1fPATH=/usr/bin:/bin")
    log("open Linux display")

# a frame tick: find the screen segment, then copy the screen into the window
func xdisplay_tick(now):
    let d = xdisp
    if d == nil:
        return nil
    if d.seg == nil:
        if now - d.asked >= 1000:
            d.asked = now
            ipc.send(linux_pid, "shmfile\t" .. XSCREEN)
        return nil
    d.n += 1
    if d.n % 3 == 0:
        ipc.shm_to_canvas(d.seg[0], d.view.canvas, d.off)
        d.view.dirty()

func xdisplay_message(q):
    let d = xdisp
    if d == nil or d.seg != nil:
        return nil
    if to_int(q[1]) == 0:
        d.n += 1
        if d.n % 30 == 1:
            log("Linux display: no screen yet")
        return nil
    let seg = ipc.shm_open(to_int(q[1]))
    let hdr = ipc.shm_bytes(seg[0], 0, 100)
    let w = be32(hdr, 16)
    let h = be32(hdr, 20)
    let off = be32(hdr, 0) + be32(hdr, 76) * 12
    if w < 8 or h < 8 or w > 2000 or h > 2000 or seg[1] < off + w * h * 4 or be32(hdr, 44) != 32:
        ipc.shm_close(seg[0])                       # the file is not (yet) a screen
        return nil
    d.seg = seg
    d.off = off
    d.w = w
    d.h = h
    d.view.canvas = gfx.canvas(w, h, 0x000000)
    d.view.sw = w
    d.view.sh = h
    d.frame.w = w + 12
    d.frame.h = h + 34
    d.frame.relayout()
    desk.redraw()
    log("Linux display " .. to_string(w) .. "x" .. to_string(h))

# ---- game windows: a Linux program (mc-classic-c through tests/linux/mcgl) shares a window with guid in a file mapping /dev/shm/glwin*: the program writes its pictures (0x00RRGGBB words from byte 16384),
# guid writes the keyboard and mouse events into a ring (64-bit fields: 0 magic, 8 width, 16 height, 24 flags (1 mouse captured, 2 closed by the program, 4 closed by the user), 32 frame counter, 40 events written, 48 events read; events of
# four fields from 64: 1 key (scan code | extended << 8, down), 2 relative mouse (dx, dy), 3 button (0 left, 1 right, 2 middle; down), 4 wheel, 5 character, 6 pointer position)
const GLW_PIX = 16384
const GLW_TITLE = 12288            # the window's title: a NUL-terminated string (up to 100 bytes) in the shared file

func glw_title(va):
    let b = ipc.shm_bytes(va, GLW_TITLE, 100)
    let n = 0
    while n < len(b) and b[n] != 0:
        n += 1
    if n == 0:
        return ""
    return sslcore.to_text(b.slice(0, n))

class GLView extends gui.Widget:
    let seg = nil
    let canvas = nil
    let sw = 0
    let sh = 0
    let seen = -1
    let frame = nil
    let captured = false
    let px = -1
    let py = -1
    let alive = true
    let res = 0
    let placed = nil
    let flip = false
    let title_seen = ""
    override func init(self, seg):
        super(0, 0, 640, 360)
        self.seg = seg
        self.focusable = true
    func put(self, t, a, b):
        let va = self.seg[0]
        let n = ipc.shm_get(va, 40)
        let o = 64 + (n % 256) * 32
        ipc.shm_set(va, o, t)
        ipc.shm_set(va, o + 8, a)
        ipc.shm_set(va, o + 16, b)
        ipc.shm_set(va, 40, n + 1)
    override func draw_self(self, c, ax, ay):
        if self.res != 0:
            c.fill_rect(ax, ay, self.w, self.h, 0xFF00FF)            # the colour key: the GPU shows the program's own picture here
            return nil
        c.fill_rect(ax, ay, self.w, self.h, 0x000000)
        if self.canvas != nil:
            c.blit(self.canvas, ax, ay)
    # the program's picture is a buffer object the GPU draws under the desktop: tell gpud where
    func place_surface(self, force):
        let r = [self.abs_x() * S, self.abs_y() * S, self.sw * S, self.sh * S, self.res]
        if not force and self.placed != nil and self.placed[0] == r[0] and self.placed[1] == r[1] and self.placed[2] == r[2] and self.placed[3] == r[3] and self.placed[4] == r[4]:
            return nil
        self.placed = r
        if gpu != nil and not lay_on:
            ipc.send(gpu, "surface\t" .. to_string(self.res) .. "\t" .. to_string(r[0]) .. "\t" .. to_string(r[1]) .. "\t" .. to_string(r[2]) .. "\t" .. to_string(r[3]) .. "\t" .. ("1" if self.flip else "0"))
    func capture(self, on):
        if on == self.captured:
            return nil
        self.captured = on
        if input_pid != nil:
            if on and self.frame != nil:
                let x = (self.abs_x() + 4) * S
                let y = (self.abs_y() + 4) * S
                ipc.send(input_pid, "lock\t" .. to_string(x) .. "\t" .. to_string(y) .. "\t" .. to_string(x + (self.sw - 8) * S) .. "\t" .. to_string(y + (self.sh - 8) * S))
            else:
                ipc.send(input_pid, "lock\toff")
    override func on_tick(self, ms):
        let va = self.seg[0]
        if ipc.shm_get(va, 0) != 0x57474C53:
            return nil
        let w = ipc.shm_get(va, 8)
        let h = ipc.shm_get(va, 16)
        if w < 8 or h < 8 or w > 2000 or h > 2000:
            return nil
        if self.canvas == nil or w != self.sw or h != self.sh:
            self.canvas = gfx.canvas(w, h, 0x000000)
            self.sw = w
            self.sh = h
            if self.frame != nil:
                self.frame.w = w + 12
                self.frame.h = h + 34
                self.frame.relayout()
                desk.redraw()
        let tt = glw_title(va)
        if tt != "" and tt != self.title_seen and self.frame != nil:
            self.title_seen = tt
            self.frame.title = tt
            desk.redraw()
        let flags = ipc.shm_get(va, 24)
        if flags & 2 != 0 and self.alive:
            self.alive = false
            self.capture(false)
            if self.frame != nil:
                desk.close_frame(self.frame)
            return nil
        self.capture(flags & 1 != 0)
        let n = ipc.shm_get(va, 32)
        let res = ipc.shm_get(va, 56) if gpu != nil else 0       # the program draws into a buffer object of the GPU (a virtio-gpu resource): no copy at all
        if res != self.res:
            self.res = res
            self.dirty()
            desk.redraw()
        if res != 0:
            if n != self.seen:
                self.seen = n
                lay_force = true
                self.place_surface(true)
                if settings.debug and n % 30 == 0:
                    log("game window: frame " .. to_string(n) .. ", drawn by the GPU from resource " .. to_string(res) .. ", " .. ("mouse captured" if self.captured else "mouse free"))
                if settings.debug and n % 60 == 0 and gpu != nil:       # (a test aid: gpud reads the scanout surface back at the top and the bottom of the picture and logs the pixels)
                    let cx = (self.abs_x() + self.sw // 2) * S
                    ipc.send(gpu, "probe\t" .. to_string(cx) .. "\t" .. to_string((self.abs_y() + 10) * S) .. "\t" .. to_string(cx) .. "\t" .. to_string((self.abs_y() + self.sh - 12) * S))
            else:
                self.place_surface(false)
        elif n != self.seen:
            self.seen = n
            ipc.shm_to_canvas(va, self.canvas, GLW_PIX)
            self.dirty()
            if settings.debug and n % 30 == 0 and self.res == 0:
                let seen = {}
                for k in range(0, 4096, 7):
                    seen[ipc.shm_get(va, GLW_PIX + (k * 331 % (w * h)) * 4) & 0xFFFFFF] = true
                log("game window: frame " .. to_string(n) .. ", " .. to_string(len(seen)) .. " colours in the samples, " .. ("mouse captured" if self.captured else "mouse free"))
        if not self.captured and self.app != nil:
            let x = self.app.mx - self.abs_x()
            let y = self.app.my - self.abs_y()
            if x != self.px or y != self.py:
                self.px = x
                self.py = y
                self.put(6, x, y)
    override func on_mouse_down(self, x, y, button):
        self.pressed = true
        self.put(3, 0 if button == 1 else (1 if button == 3 else 2), 1)
    override func on_mouse_up(self, x, y, button, inside):
        if self.pressed:
            self.pressed = false
            self.put(3, 0 if button == 1 else (1 if button == 3 else 2), 0)
    override func on_wheel(self, dy):
        self.put(4, -dy if dy != 0 else 0, 0)
        return true
    override func on_text(self, s):
        for cp in s.codepoints():
            self.put(5, cp, 0)
    override func on_key(self, k):
        return true
    func scan(self, code, ext, down):
        self.put(1, code | (256 if ext else 0), 1 if down else 0)
    func rel(self, dx, dy):
        if self.captured:
            self.put(2, dx, dy)

func glwin_message(q):
    # "glwin <segment> <bytes> <path>": a program made a game window
    let seg = ipc.shm_open(to_int(q[1]))
    let view = GLView(seg)
    let p = place()
    view.frame = desk.open_window("Game", p[0], p[1], 652, 394, view)
    let fr = view.frame
    func closing(f):
        view.capture(false)
        if view.res != 0 and gpu != nil:
            ipc.send(gpu, "nosurface")
        if view.alive:
            ipc.shm_set(seg[0], 24, ipc.shm_get(seg[0], 24) | 4)
        view.alive = false
        glwins = glwins.filter(x => x != view)
        ipc.shm_close(seg[0])
        return true
    fr.on_close = closing
    glwins.append(view)
    log("game window " .. q[3])

# raw keyboard and mouse movement go to the focused game window
func glwin_input(e):
    if e.type == "scan":
        for k in remote:
            let win = remote[k]
            if win.raw and win.view != nil and win.view.app != nil and win.view.app.focus == win.view:
                send_event(win, "scan\t" .. to_string(e.code | (256 if e.ext else 0)) .. "\t" .. ("1" if e.down else "0"))
    for v in glwins:
        if v.frame != nil and v.app != nil and v.app.focus == v:
            if e.type == "scan":
                v.scan(e.code, e.ext, e.down)
            else:
                v.rel(e.dx, e.dy)

# a test aid ("debug": true in /etc/sprintos.json): the screen of each terminal window, written to the log when it changes
func debug_screens(a):
    if settings.animtest and lay_on and lay_was:
        lay_tick += 1
        if lay_tick % 3 != 0 or lay_busy:
            return nil                             # (a step every three seconds, and only when the animation before it is over: the host's renderer may be slow)
        lay_cycle += 1
        let step = lay_cycle % 8
        let tw = desk.top()
        if step == 1 and tw != nil:
            lay_testwin = tw
            desk.minimize(tw)
        elif step == 2 and lay_testwin != nil:
            desk.activate(lay_testwin)
        elif tw != nil and (step == 3 or step == 4):
            desk.toggle_max(tw)
        elif step == 5 and tw != nil:
            desk.close_frame(tw)
        elif step == 6:
            programs["Terminal"](nil)
        log("animation test step " .. to_string(lay_cycle))
        return nil                                 # (the check below would draw the desktop without effects right now and the animation would never start)
    if settings.dragtest and lay_on and lay_was:
        let tf = desk.top()
        if tf != nil and tf.state == "normal":
            tf.mode = "move"
            tf.grab = [10, 5]
            tf.on_drag(tf.x + 10 + (24 if tf.x < 300 else -270), tf.y + 5)
            tf.mode = ""
            log("window moved to " .. to_string(tf.x) .. "," .. to_string(tf.y))
    if gpu != nil and psys.ms() % 5000 < 1100:
        if lay_on and lay_was:
            # the desktop drawn the old way (all in one picture) into the screen memory, without showing it: the GPU's layered picture (without the shadows, which the old way does not know) must equal it
            lay_shadow = false
            lay_force = true
            lay_frame()
            desk.redraw()
            desk.draw()
            gdev.present_scaled(desk.canvas, 0, 0, W // S, H // S, S)
            ipc.send(gpu, "verify3d")
            lay_shadow = true
            lay_force = true
            lay_stale = true
        else:
            ipc.send(gpu, "verify3d")                    # (a test aid: gpud compares the GPU's picture with the desktop's and logs it)
    let nums = []
    for n in ptys:
        nums.append(n)
    for n in nums:
        let s = ptys[n]
        if "sink" in s:
            continue
        let d = vt.dump(s.term.id)
        if d != s.last:
            s.last = d
            log("terminal " .. to_string(n) .. " " .. to_string(s.term.cols) .. "x" .. to_string(s.term.rows) .. ": " .. d.replace("\n", "|"))

# Every program the menus and the icons start goes through launch(), which keeps the "Recent" list.
let recent = []
func launch(label):
    let keep = [label]
    for r in recent:
        if r != label and len(keep) < 5:
            keep.append(r)
    recent = keep
    programs[label](nil)

# registers a program and gives back what an icon calls
func program(label, opener):
    programs[label] = opener
    return ic => launch(label)

func entry(label):
    return [label, a => launch(label)]

func recent_entry(label):
    return [label, a => launch(label)]

# the Search window: type to filter the programs, Enter (or a click) starts the first (or the clicked) one
func open_search(ic = nil):
    let p = place()
    let names = []
    for k in programs:
        names.append(k)
    names.sort()
    let q = gui.input("", "Search programs")
    let list = gui.listbox(names.copy(), nil, 8)
    list.set_flex(1)
    let frame = nil
    func refresh(w):
        let t = q.text.lower()
        let items = []
        for n in names:
            if t == "" or n.lower().contains(t):
                items.append(n)
        list.items = items
        list.selected = -1
        list.dirty()
    func start(label):
        desk.close_frame(frame)
        launch(label)
    func picked(l):
        if l.selected >= 0 and l.selected < len(l.items):
            start(l.items[l.selected])
    func submit(w):
        if len(list.items) > 0:
            start(list.items[0])
    q.on_change = refresh
    q.on_submit = submit
    list.on_select = picked
    frame = desk.open_window("Search", p[0], p[1], 260, 220, gui.column([q, list], 4, 6))
    desk.set_focus(q)
    log("open Search")

# the Start menu is built each time it opens (the Recent list changes)
func cos_menu():
    let es = []
    for a in cos_apps():
        es.append([a[0], cos_opener(a[1])])
    if len(es) == 0:
        return [["(no C-OS programs found)", nil]]
    return es
# ---- lock screen -------------------------------------------------------------------------------------------------------------------
# A full-screen modal: it covers the desktop and takes every mouse and key event; the password (if one is set) is kept as a salted-by-name SHA-256 in settings.lock_hash.
const SEG = {"0": "abcdef", "1": "bc", "2": "abdeg", "3": "abcdg", "4": "bcfg", "5": "acdfg", "6": "acdefg", "7": "abc", "8": "abcdefg", "9": "abcdfg"}
let locked = false

func lock_hash_of(pw):
    let d = hash.sha256("sprintos-lock:" .. pw)
    let hx = "0123456789abcdef"
    let out = ""
    for b in d:
        out = out .. hx.slice(b // 16, b // 16 + 1) .. hx.slice(b % 16, b % 16 + 1)
    return out

# one seven-segment digit, sz pixels high
func lock_digit(c, x, y, sz, ch, col):
    let t = imax(3, sz // 9)
    let w = sz * 55 // 100
    let h2 = (sz - 3 * t) // 2
    let on = SEG[ch]
    let segs = {a: [x + t, y, w - 2 * t, t], b: [x + w - t, y + t, t, h2], c: [x + w - t, y + 2 * t + h2, t, h2], d: [x + t, y + sz - t, w - 2 * t, t],
                e: [x, y + 2 * t + h2, t, h2], f: [x, y + t, t, h2], g: [x + t, y + t + h2, w - 2 * t, t]}
    for k in ["a", "b", "c", "d", "e", "f", "g"]:
        if on.find(k) >= 0:
            let r = segs[k]
            c.fill_round_rect(r[0], r[1], r[2], r[3], t // 2, col)

class LockView extends gui.Widget:
    let input = nil
    let msg = ""
    let tries = 0
    override func init(self, w, h):
        super(0, 0, w, h)
        let f = gui.input("", "Password")
        f.password = true
        f.w = 220
        f.x = (w - 220) // 2
        f.y = h // 2 + 70
        f.on_submit = w2 => self.try_unlock()
        self.input = f
        self.add(f)
    func try_unlock(self):
        let pw = self.input.text
        if settings.lock_hash == "" or lock_hash_of(pw) == settings.lock_hash:
            locked = false
            log("screen unlocked")
            desk.close_modal()
            return nil
        self.tries += 1
        log("screen unlock failed")
        self.msg = "Wrong password"
        self.input.set_text("")
        self.dirty()
    override func draw_self(self, c, ax, ay):
        let top = 0x0b1730
        let bot = 0x1f3f73
        for i in range(0, self.h, 4):
            let t = i * 255 // self.h
            let r = ((top >> 16) & 255) * (255 - t) // 255 + ((bot >> 16) & 255) * t // 255
            let g = ((top >> 8) & 255) * (255 - t) // 255 + ((bot >> 8) & 255) * t // 255
            let b = (top & 255) * (255 - t) // 255 + (bot & 255) * t // 255
            c.fill_rect(ax, ay + i, self.w, 4, (r << 16) | (g << 8) | b)
        let clock = clockfmt.clock(rtc.now(), settings.tz, settings.h24)
        let sz = imin(self.h // 4, 120)
        let dw = sz * 55 // 100 + sz // 6
        let n = 0
        for i in range(len(clock)):
            let ch = clock.slice(i, i + 1)
            if ch in SEG:
                n += 1
        let total = n * dw + (sz // 4 if len(clock) > n else 0)
        let x = ax + (self.w - total) // 2
        let y = ay + self.h // 2 - sz - 50
        for i in range(len(clock)):
            let ch = clock.slice(i, i + 1)
            if ch in SEG:
                lock_digit(c, x, y, sz, ch, 0xffffff)
                x += dw
            elif ch == ":":
                c.fill_circle(x + 2, y + sz // 3, 3, 0xffffff)
                c.fill_circle(x + 2, y + 2 * sz // 3, 3, 0xffffff)
                x += sz // 8
        let d = rtc.date_text().slice(0, 10)
        c.text(ax + (self.w - c.text_width(d)) // 2, y + sz + 14, d, 0xc8d4ea)
        c.fill_circle(ax + self.w // 2, ay + self.h // 2 + 22, 22, 0xd97757)
        c.text(ax + self.w // 2 - 3, ay + self.h // 2 + 18, "S", 0xffffff)
        let hint = "Locked" if settings.lock_hash != "" else "Press Enter to unlock"
        c.text(ax + (self.w - c.text_width(hint)) // 2, ay + self.h // 2 + 50, hint, 0xc8d4ea)
        if self.msg != "":
            c.text(ax + (self.w - c.text_width(self.msg)) // 2, ay + self.h // 2 + 100, self.msg, 0xff8a80)
        if settings.lock_hash == "":
            self.input.visible = false
    override func on_key(self, k):
        if settings.lock_hash == "" and k == "Enter":
            self.try_unlock()

func lock_open():
    if desk.popup != nil:
        desk.popup.close()
    let v = LockView(W // S, H // S)
    locked = true
    desk.open_modal(v, w => lock_open())
    desk.set_focus(v.input if settings.lock_hash != "" else v)
    log("screen locked")

func lock_now(a = nil):
    if not locked:
        lock_open()

# automatic lock: no mouse or key event for settings.lock_idle minutes (only with a password)
func lock_watch(a):
    if settings.lock_idle > 0 and settings.lock_hash != "" and not locked and desk.now - desk.last_ev >= settings.lock_idle * 60000:
        lock_open()

desk.every(5000, lock_watch)
desk.bind("Ctrl+Alt+L", lock_now)
desk.bind("Alt+Ctrl+L", lock_now)
if settings.lock_boot and settings.lock_hash != "":
    desk.after(600, lock_now)

func make_start(d):
    let rec = []
    for r in recent:
        rec.append(recent_entry(r))
    if len(rec) == 0:
        rec = [["(none yet)", nil]]
    return [["Accessories", [entry("Terminal"), entry("C-OS Studio"), entry("Files"), entry("Notes"), entry("Paint"), entry("Calendar"), entry("Calculator"), entry("Explorer"), entry("Demo"), entry("Shell")]],
            ["System", [entry("System"), entry("Settings"), entry("About")]],
            ["C-OS Apps", [["Store ...", a => store_open()], "-"] + cos_menu()],
            ["Recent", rec],
            "-",
            ["Search...", a => open_search()],
            "-",
            ["Lock", lock_now], ["Restart", restart], ["Power off", power_off]]

if settings.debug:
    desk.every(1000, debug_screens)
desk.set_start_menu(make_start)
desk.set_desktop_menu([entry("Terminal"), entry("Files"), entry("Notes"), "-", entry("Settings"), entry("About")])
const TITLES = {"C-OS Studio": ["C-OS Studio"], "Minecraft": ["Game"], "Images": ["Image viewer"], "Audio": ["Audio player"], "Video": ["Video player"], "System": ["System"], "Paint": ["Paint"]}
for item in [["Terminal", open_terminal], ["Notes", open_notes], ["Files", open_files], ["System", open_monitor], ["Paint", open_paint], ["Calendar", open_calendar], ["Calculator", open_calculator], ["Images", w => media_ui.open_image(w)], ["Audio", w => media_ui.open_audio(w)], ["Video", w => media_ui.open_video(w)],
             ["About", open_about], ["Demo", open_demo], ["Explorer", open_explorer], ["Shell", open_shell], ["Linux display", open_xdisplay], ["Minecraft", open_minecraft], ["Settings", open_settings], ["C-OS Apps", store_open], ["AI Chat", ai_open], ["C-OS Studio", studio_open]]:
    desk.add_app(item[0], program(item[0], item[1]), TITLES[item[0]] if item[0] in TITLES else nil)

func icon_opener(label):
    return ic => launch(label)

# Windows-style desktop: the programs as icons down the left edge (double click starts one)
for item in ["Terminal", "Files", "Notes", "Paint", "Calculator", "Calendar", "Settings", "C-OS Apps", "System", "Explorer", "Images", "Audio", "Video"]:
    let per = (desk.height - 38) // 56
    if per < 1:
        per = 1
    desk.add_icon(item, 8 + (icon_i // per) * 70, 8 + (icon_i % per) * 56, icon_opener(item))
    icon_i += 1
# the C-OS programs found on the disk: registered like the others (Start menu, recent list) and put on the desktop too
for a in cos_apps():
    if a[0] == "sp-cosrun":
        continue
    program(a[0], cos_opener(a[1]))
    let per2 = (desk.height - 38) // 56
    if per2 < 1:
        per2 = 1
    desk.add_icon(a[0], 8 + (icon_i // per2) * 70, 8 + (icon_i % per2) * 56, icon_opener(a[0]))
    icon_i += 1
apply_settings()

ipc.register("gui")
show_clock()
log("clock face: " .. clockfmt.clock(rtc.now(), settings.tz, settings.h24) .. " (UTC" .. ("+" if settings.tz >= 0 else "") .. to_string(settings.tz) .. (", 24-hour" if settings.h24 else ", 12-hour") .. ")")
func update_clock(a):
    show_clock()
desk.every(5000, update_clock)

# ---- the pointer ---------------------------------------------------------------------------------
let cursor_cache = {}
let cursor_now = ""
let cursor_seg = nil
func set_pointer(name):
    if name == cursor_now:
        return nil
    cursor_now = name
    if not (name in cursor_cache):
        let c = gfx.canvas(24, 24, 0xFF00FF)
        gui.draw_cursor(c, name, 8, 8)
        cursor_cache[name] = c
    if gpu != nil:
        if cursor_seg == nil:
            cursor_seg = ipc.shm_create(24 * 24 * 4)
        ipc.canvas_to_shm(cursor_cache[name], cursor_seg[1])
        ipc.send(gpu, "cursor_image\t" .. to_string(cursor_seg[0]) .. "\t8\t8")
    else:
        gdev.cursor_image(cursor_cache[name], 8, 8)

func cursor_to(x, y):
    if gpu != nil:
        ipc.send(gpu, "cursor_move\t" .. to_string(x) .. "\t" .. to_string(y))
    else:
        gdev.cursor_move(x, y)

# a rectangle of the logical desktop: its pixels are repeated S times each way on the screen
func show(rx, ry, rw, rh):
    gdev.present_scaled(desk.canvas, rx, ry, rw, rh, S)
    if gpu != nil:
        ipc.send(gpu, "flush\t" .. to_string(rx * S) .. "\t" .. to_string(ry * S) .. "\t" .. to_string(rw * S) .. "\t" .. to_string(rh * S))

# ---- the layered desktop: with VirGL the GPU composes the screen from layers: the wallpaper and icons, one picture per window, the menu bar, dock and menus on top ----
# A layer is a texture of gpud (B8G8R8A8) that guid fills through shared memory; the colour key (magenta) is transparent. Moving or raising a window only changes the stack gpud is told about.
const LK = 0xFF00FF

func gpu_layer(id, w, h):
    let L = lay[id]
    if L != nil and L.w == w and L.h == h:
        return L
    if L != nil:
        ipc.shm_close(L.va)                      # (the old picture's memory: gpud frees the texture when the new layer takes the id)
    ipc.send(gpu_pid, "layer_new\t" .. to_string(id) .. "\t" .. to_string(w) .. "\t" .. to_string(h))
    while true:
        let m = ipc.recv_from()
        if m[0] == gpu_pid and m[1].starts_with("layer\t"):
            let r = m[1].split("\t")
            if r[1] == "0":
                return nil
            let seg = ipc.shm_open(to_int(r[1]))
            let c = gfx.canvas(w, h, 0x000000)
            L = {canvas: c, va: seg[0], w: w, h: h, fresh: true}
            lay[id] = L
            return L
        held.append(m)

func lay_upload(id, L, x, y, w, h, key):
    ipc.canvas_to_shm_rect(L.canvas, L.va, x, y, w, h, key)
    ipc.send(gpu_pid, "layer_up\t" .. to_string(id) .. "\t" .. to_string(x) .. "\t" .. to_string(y) .. "\t" .. to_string(w) .. "\t" .. to_string(h))

func rects_meet(d, x0, y0, x1, y1):
    return d[0] < x1 and d[2] > x0 and d[1] < y1 and d[3] > y0

# draws what changed into the layers and tells the GPU the stack; false: the desktop has to be drawn the old way (a modal dialog dims everything, the second pointer is drawn into the picture)
const INACTIVE_ALPHA = 226
const ANIM_STEPS = 8              # an animation is this many pictures, however fast they come (the host's renderer may be slow)

func lay_ease(t):
    let u = 1.0 - t
    return 1.0 - u * u * u

func lay_start(id, kind, r0, r1, a0, a1):
    lay_anim[id] = {i: 0, r0: r0, r1: r1, a0: a0, a1: a1, kind: kind}

# where a window shrinks to when it is minimised (the middle of the dock)
func lay_dock_rect():
    return [desk.width // 2 - 20, desk.height - 14, 40, 10]

# the state of an animation now: [x, y, w, h, alpha 0..255] or nil when it is over
func lay_at(a):
    a.i += 1
    if a.i > ANIM_STEPS:
        return nil
    let e = lay_ease(a.i / ANIM_STEPS)
    let r = []
    for i in range(4):
        r.append(to_int(a.r0[i] + (a.r1[i] - a.r0[i]) * e))
    r.append(to_int(a.a0 + (a.a1 - a.a0) * e))
    return r

# the Frame a layer belongs to, nil when it is gone

func lay_frame():
    if desk.modal != nil or settings.mc:
        lay_stale = true
        return false
    if desk.needs_layout:
        desk.relayout()
    let full = desk.full or lay_stale or (desk.needs_draw and desk.damage == nil)
    let d = desk.damage
    let ov = desk.overlay_on() or desk.ov_prev
    let touched = false
    let n_base = 0
    let n_win = 0
    let n_top = 0
    let moved = desk.stack_changed
    let w0 = desk.width
    let h0 = desk.height
    # a window that is gone gives its layer back
    let now = psys.ms()
    lay_t0 = now
    for id in lay_ids.filter(i => true):
        if not desk.wins.contains(lay_frames[id]):
            let lst = lay_last[id]
            if lay_shadow and lst != nil and lst[0]:
                lay_ghosts.append({id: id, rect: [lst[2], lst[3], lst[4], lst[5]], i: 0})       # (the closed window fades out)
            else:
                ipc.send(gpu_pid, "layer_free\t" .. to_string(id))
                lay[id] = nil
            lay_frames[id] = nil
            lay_last[id] = nil
            lay_anim[id] = nil
            lay_ids = lay_ids.filter(i => i != id)
    # the base: wallpaper and icons
    let base_dirty = full
    if not full and d != nil:
        for ch in desk.root.children:
            if ch != desk.bar and ch != desk.dock and ch != desk.wall and not desk.wins.contains(ch) and rects_meet(d, ch.x - 2, ch.y - 2, ch.x + ch.w + 2, ch.y + ch.h + 2):
                base_dirty = true
    let B = gpu_layer(1, w0, h0)
    if B == nil:
        return false
    if base_dirty or B.fresh:
        let was = []
        for ch in desk.root.children:
            was.append(ch.visible)
            if desk.wins.contains(ch) or ch == desk.bar or ch == desk.dock:
                ch.visible = false
        B.canvas.clear(0x000000)
        desk.draw_root(B.canvas)
        let i = 0
        for ch in desk.root.children:
            ch.visible = was[i]
            i += 1
        lay_upload(1, B, 0, 0, w0, h0, -1)
        B.fresh = false
        touched = true
        n_base = 1
    # the windows
    let wm_on = true
    for f in desk.wins:
        if lay_shadow and f.lid != 0 and lay_last[f.lid] != nil:
            # what changed since the last stack: minimised, restored, maximised
            let lst = lay_last[f.lid]
            let cur = [f.x, f.y, f.w, f.h]
            if lst[0] and not f.visible:
                lay_start(f.lid, "minimise", [lst[2], lst[3], lst[4], lst[5]], lay_dock_rect(), 255, 0)
            elif not lst[0] and f.visible:
                lay_start(f.lid, "restore", lay_dock_rect(), cur, 0, 255)
            elif f.visible and lst[1] != f.state:
                lay_start(f.lid, "resize", [lst[2], lst[3], lst[4], lst[5]], cur, 255, 255)
        if not f.visible:
            if f.lid != 0:
                let lst2 = lay_last[f.lid]
                lay_last[f.lid] = [false, f.state, lst2[2] if lst2 != nil else f.x, lst2[3] if lst2 != nil else f.y, lst2[4] if lst2 != nil else f.w, lst2[5] if lst2 != nil else f.h]
            continue
        let opening = f.lid == 0
        if f.lid == 0:
            f.lid = lay_next
            lay_next += 1
        let F = gpu_layer(f.lid, f.w, f.h)
        if F == nil:
            return false
        if lay_frames[f.lid] == nil:
            lay_ids.append(f.lid)
        lay_frames[f.lid] = f
        if opening and lay_shadow:
            lay_start(f.lid, "open", [f.x + f.w // 20, f.y + f.h // 20, f.w - f.w // 10, f.h - f.h // 10], [f.x, f.y, f.w, f.h], 0, 255)
        lay_last[f.lid] = [true, f.state, f.x, f.y, f.w, f.h]
        let dirty = full or F.fresh or f.ldirty
        if not dirty and d != nil:
            dirty = rects_meet(d, f.x - 2, f.y - 2, f.x + f.w + 2, f.y + f.h + 6)
        if dirty:
            F.canvas.clear(LK)
            desk.draw_widget_at(f, F.canvas, 0, 0)
            lay_upload(f.lid, F, 0, 0, f.w, f.h, LK)
            F.fresh = false
            f.ldirty = false
            touched = true
            n_win += 1
    # the top: menu bar, dock, menus
    let T = gpu_layer(2, w0, h0)
    if T == nil:
        return false
    let top_dirty = full or T.fresh or ov
    if not top_dirty and d != nil:
        top_dirty = rects_meet(d, 0, 0, w0, desk.bar.h) or rects_meet(d, desk.dock.x, desk.dock.y, desk.dock.x + desk.dock.w, desk.dock.y + desk.dock.h)
    if top_dirty:
        T.canvas.clear(LK)
        desk.draw_widget_at(desk.bar, T.canvas, desk.bar.x, desk.bar.y)
        desk.draw_widget_at(desk.dock, T.canvas, desk.dock.x, desk.dock.y)
        desk.draw_overlays(T.canvas)
        lay_upload(2, T, 0, 0, w0, h0, LK)
        T.fresh = false
        touched = true
        n_top = 1
    desk.mark_drawn()
    desk.stack_changed = false
    lay_stale = false
    if lay_shadow:
        let K = gpu_layer(3, 4, 4)
        if K != nil and K.fresh:
            K.canvas.clear(0x000000)
            lay_upload(3, K, 0, 0, 4, 4, -1)
            K.fresh = false
    # the stack, bottom first
    let es = ["L,1,0,0," .. to_string(w0 * S) .. "," .. to_string(h0 * S) .. ",255,1"]
    let busy = false
    for f in desk.wins:
        if f.lid == 0:
            continue
        let rect = [f.x, f.y, f.w, f.h]
        let alpha = 255 if (f.active or not lay_shadow) else INACTIVE_ALPHA
        let anim = false
        let an = lay_anim[f.lid] if lay_shadow else nil
        if an != nil:
            let st = lay_at(an)
            if st == nil:
                lay_anim[f.lid] = nil
            else:
                anim = true
                busy = true
                rect = [st[0], st[1], st[2], st[3]]
                alpha = st[4] * alpha // 255
                if settings.debug:
                    log("animation " .. an.kind .. " (" .. to_string(now - lay_prev) .. " ms after the last picture, drawing took " .. to_string(psys.ms() - now) .. " ms): " .. to_string(rect[0]) .. "," .. to_string(rect[1]) .. " " .. to_string(rect[2]) .. "x" .. to_string(rect[3]) .. " alpha " .. to_string(alpha))
        if not f.visible and not anim:
            continue
        if lay_shadow and f.state != "max" and not anim:
            # a soft shadow: twelve translucent black rectangles, each a pixel bigger than the one before (the sum fades smoothly towards the outside)
            for i in range(1, 13):
                es.append("L,3," .. to_string((f.x - i + 1) * S) .. "," .. to_string((f.y - i + 4) * S) .. "," .. to_string((f.w + 2 * i) * S) .. "," .. to_string((f.h + 2 * i) * S) .. "," .. ("6" if f.active else "4") .. ",0")
        if not anim:
            for v in glwins:
                if v.frame == f and v.res != 0 and v.sw > 0:
                    es.append("R," .. to_string(v.res) .. "," .. to_string(v.abs_x() * S) .. "," .. to_string(v.abs_y() * S) .. "," .. to_string(v.sw * S) .. "," .. to_string(v.sh * S) .. ",255,0")
            for vv in vid_views:
                if vv.ow > 0 and desk.frame_of(vv) == f:
                    es.append("L," .. to_string(vv.lid) .. "," .. to_string((vv.abs_x() + (vv.w - vv.ow) // 2) * S) .. "," .. to_string((vv.abs_y() + (vv.h - vv.oh) // 2) * S) .. "," .. to_string(vv.ow * S) .. "," .. to_string(vv.oh * S) .. ",255,1")
        es.append("L," .. to_string(f.lid) .. "," .. to_string(rect[0] * S) .. "," .. to_string(rect[1] * S) .. "," .. to_string(rect[2] * S) .. "," .. to_string(rect[3] * S) .. "," .. to_string(alpha) .. ",1")
    # windows that were closed fade out
    let keep = []
    for g in lay_ghosts:
        g.i += 1
        let t = g.i / ANIM_STEPS
        if g.i > ANIM_STEPS:
            ipc.send(gpu_pid, "layer_free\t" .. to_string(g.id))
            lay[g.id] = nil
        else:
            let e = lay_ease(t)
            let r = g.rect
            let dx = to_int(r[2] * 0.05 * e)
            let dy = to_int(r[3] * 0.05 * e)
            es.append("L," .. to_string(g.id) .. "," .. to_string((r[0] + dx) * S) .. "," .. to_string((r[1] + dy) * S) .. "," .. to_string((r[2] - 2 * dx) * S) .. "," .. to_string((r[3] - 2 * dy) * S) .. "," .. to_string(to_int(255 * (1.0 - e))) .. ",1")
            keep.append(g)
            busy = true
            if settings.debug:
                log("animation close: " .. to_string(r[0] + dx) .. "," .. to_string(r[1] + dy) .. " " .. to_string(r[2] - 2 * dx) .. "x" .. to_string(r[3] - 2 * dy) .. " alpha " .. to_string(to_int(255 * (1.0 - e))))
    lay_ghosts = keep
    lay_busy = busy
    lay_prev = now
    es.append("L,2,0,0," .. to_string(w0 * S) .. "," .. to_string(h0 * S) .. ",255,1")
    let sig = es.join(" ")
    if settings.debug and (touched or moved):
        log("layers drawn: " .. to_string(n_base) .. " base, " .. to_string(n_win) .. " windows, " .. to_string(n_top) .. " top" .. (" (a window moved)" if moved else ""))
    if touched or sig != lay_sig or lay_force:
        lay_sig = sig
        lay_force = false
        ipc.send(gpu_pid, "compose\t" .. es.join("\t"))
    if busy:
        lay_force = true                               # (the next picture of the animation)
    return true

# ---- a video player's picture as a layer of its own: mediad decodes into shared memory, gpud copies the frame straight into the texture, guid only tells the GPU where it goes ----
let vid_next = 5000

class VideoLayerView extends gui.Widget:
    let lid = 0
    let ow = 0
    let oh = 0
    let n = 0
    override func init(self, w, h):
        super(0, 0, w, h)
        vid_next += 1
        self.lid = vid_next
    override func draw_self(self, c, ax, ay):
        c.fill_rect(ax, ay, self.w, self.h, 0x000000)
        if self.ow > 0:
            c.fill_rect(ax + (self.w - self.ow) // 2, ay + (self.h - self.oh) // 2, self.ow, self.oh, 0xFF00FF)      # the colour key: the video layer shows here

func make_video_view(w, h):
    if not lay_on:
        return nil
    let v = VideoLayerView(w, h)
    vid_views.append(v)
    return v

func video_size(v, w, h):
    v.ow = w
    v.oh = h
    ipc.send(gpu_pid, "layer_new\t" .. to_string(v.lid) .. "\t" .. to_string(w) .. "\t" .. to_string(h) .. "\tx")
    v.dirty()
    desk.redraw()

func video_frame(v, seg, offset):
    ipc.send(gpu_pid, "layer_blit\t" .. to_string(v.lid) .. "\t" .. to_string(seg) .. "\t" .. to_string(offset))
    lay_force = true
    v.n += 1
    if settings.debug and (v.n % 20 == 0 or v.n < 4):     # (a test aid: gpud reads three pixels of the video back and logs them)
        let cx = (v.abs_x() + v.w // 2) * S
        let cy = (v.abs_y() + v.h // 2) * S
        ipc.send(gpu_pid, "probe\t" .. to_string(cx - 60 * S) .. "\t" .. to_string(cy) .. "\t" .. to_string(cx) .. "\t" .. to_string(cy) .. "\t" .. to_string(cx + 60 * S) .. "\t" .. to_string(cy))
        log("video frame " .. to_string(v.n) .. " drawn by the GPU from layer " .. to_string(v.lid))

# ---- the input driver: events arrive as messages (inputd is interrupt driven), the pointer position is kept here ----
let input = uinput.Input(W, H)
for i in range(100):
    input_pid = ipc.lookup("input")
    if input_pid != nil:
        break
    psys.sleep_ms(20)
if input_pid == nil:
    log("no input driver")
else:
    io.flush()
    ipc.send(input_pid, "sub\t" .. to_string(W) .. "\t" .. to_string(H))
    while true:
        let m = ipc.recv_from()
        if m[0] == input_pid:
            let f = m[1].split("\t")
            input.mx = to_int(f[1])
            input.my = to_int(f[2])
            break

# the host display has another size: gpud made the screen again (new pixel memory, new texture, no layers). The desktop follows: a new canvas, the layers
# are drawn again, the pointer range of the input driver changes
func screen_resized(r):
    let nw = to_int(r[1])
    let nh = to_int(r[2])
    let seg = ipc.shm_open(to_int(r[4]))
    ipc.shm_close(fb_va)
    fb_va = seg[0]
    gdev.fb_use(seg[0], nw, nh, to_int(r[3]))
    W = nw
    H = nh
    lay_on = r[5] == "1"
    for id in keys_of(lay):
        ipc.shm_close(lay[id].va)                 # (gpud freed the textures)
    lay = {}
    lay_last = {}
    lay_anim = {}
    lay_ghosts = []
    lay_busy = false
    lay_stale = true
    lay_force = true
    if settings.scale < 1:
        S = 2 if W >= 1200 else 1
    desk.resize(W // S, H // S)
    log("screen " .. to_string(W) .. "x" .. to_string(H) .. " (logical " .. to_string(W // S) .. "x" .. to_string(H // S) .. ", scale " .. to_string(S) .. ")")
    if input_pid != nil:
        io.flush()
        ipc.send(input_pid, "sub\t" .. to_string(W) .. "\t" .. to_string(H))
        while true:
            let m = ipc.recv_from()
            if m[0] == input_pid and m[1].starts_with("ok"):
                let f = m[1].split("\t")
                input.mx = to_int(f[1])
                input.my = to_int(f[2])
                break
            held.append(m)
    lay_was = false
    desk.redraw()
    cursor_to(input.mx, input.my)

func keys_of(t):
    let out = []
    for k in t:
        out.append(k)
    return out

# ---- main loop ----------------------------------------------------------------------------------
# The process sleeps in ipc.recv_from() until something happens: an input event from inputd, a request from a client, or the 20 ms frame tick (a timer
# interrupt of the kernel). No device is polled.
apply_input()
apply_sound()
mc_reset()
if settings.autostart != "" and settings.autostart in programs:
    programs[settings.autostart](nil)
if lay_on:
    wm.set_layered(true)
    lay_was = lay_frame()
if not lay_was:
    desk.draw()
    show(0, 0, W // S, H // S)
set_pointer("arrow")
cursor_to(input.mx, input.my)
log("ready after " .. to_string(psys.ms()) .. " ms")

let last = psys.ms()
let frames = 0
let evs = []
let active_until = 0
let wakeups = 0
let wake_t0 = psys.ms()
# how long the loop may sleep between two ticks: 20 ms (50 pictures a second) while anything moves or the user is at work, a quarter of a second on a quiet desktop
# (timers and cursor blinking still see the time pass: the tick carries the milliseconds that went by)
func tick_period(now):
    if xdisp != nil or lay_busy or len(glwins) > 0 or now < active_until or len(desk.tweens) > 0 or len(desk.toasts) > 0 or settings.mc:
        return 20
    let p = 250
    for tm in desk.timers:
        if tm.every > 0 and tm.every < p:
            p = tm.every if tm.every >= 20 else 20
    return p
while desk.running:
    let wait = tick_period(psys.ms()) - (psys.ms() - last)
    if wait < 1:
        wait = 1
    io.flush()
    let m = nil
    if len(held) > 0:
        m = held[0]
        held = held.slice(1, len(held))
    else:
        m = ipc.recv_from(true, wait)
    wakeups += 1
    if settings.debug and psys.ms() - wake_t0 >= 5000:
        log("loop: " .. to_string(wakeups * 1000 // (psys.ms() - wake_t0)) .. " wakeups a second, " .. to_string(frames) .. " pictures so far")
        wakeups = 0
        wake_t0 = psys.ms()
    if m != nil:
        active_until = psys.ms() + 1500
    while m != nil:
        if m[0] == input_pid and m[1].starts_with("in\t"):
            for e in input.feed(m[1].slice(3, len(m[1]))):
                if S > 1 and "x" in e:
                    e.x = e.x // S                  # the pointer is kept in screen pixels, the desktop works in logical ones
                    e.y = e.y // S
                if e.type == "scan" or e.type == "rel":
                    glwin_input(e)
                elif not mc_filter(e, evs):
                    evs.append(e)
        elif m[0] == input_pid:
            pass                                   # an answer to a setting (speed, double click time)
        elif m[1].starts_with("glwin\t"):
            linux_pid = m[0] if linux_pid == nil else linux_pid
            glwin_message(m[1].split("\t"))
        elif linux_pid != nil and m[0] == linux_pid:
            linux_message(m[1])
        elif m[0] == media_ui.media_server():
            media_ui.mediad_message(m[1])
        elif m[0] == audio_pid():
            pass                                   # answers of the sound server (volume)
        elif gpu != nil and m[0] == gpu_pid:
            if m[1].starts_with("resized\t"):
                screen_resized(m[1].split("\t"))
        else:
            serve(m[0], m[1])
        m = ipc.recv_from(false)
    let moved = false
    for ev in evs:
        if ev.type == "mouse_move":
            moved = true
        if ev.type == "modkey":
            continue                       # (a modifier changed: only the second pointer cares; the window system has no event for it)
        try:
            desk.dispatch(ev)
        catch e:
            log("event " .. to_string(ev.type) .. " failed: " .. to_string(e.message))
    evs = []
    desk.pump()
    let now = psys.ms()
    if now - last >= tick_period(now):
        xdisplay_tick(now)
        desk.dispatch(gui.tick(now - last))
        desk.pump()
        last = now
    if mc.dirty:                                        # the second pointer moved: what it covered is repainted, then it is drawn again
        mc.dirty = false
        if mc.shown != nil:
            desk.add_damage(mc.shown[0], mc.shown[1], mc.shown[2], mc.shown[3])
        desk.add_damage(mc.x - 2, mc.y - 2, mc.x + 22, mc.y + 26)
    if lay_on and (desk.needs_draw or lay_force or desk.stack_changed):
        if lay_frame():
            lay_was = true
            frames += 1
        elif lay_was:
            lay_was = false
            desk.redraw()                          # (the old way needs the whole picture once)
    if desk.needs_draw:
        desk.draw()
        let r = desk.last_rect
        if settings.mc:
            mc_draw()
            let x0 = imin(r[0], mc.shown[0])
            let y0 = imin(r[1], mc.shown[1])
            let x1 = imax(r[0] + r[2], mc.shown[2])
            let y1 = imax(r[1] + r[3], mc.shown[3])
            x0 = imax(0, x0)
            y0 = imax(0, y0)
            r = [x0, y0, imin(desk.width, x1) - x0, imin(desk.height, y1) - y0]
        show(r[0], r[1], r[2], r[3])
        frames += 1
    if moved:
        cursor_to(input.mx, input.my)
        set_pointer(desk.cursor_name())
log("stopped after " .. to_string(frames) .. " frames")
