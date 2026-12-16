# linuxd: the Linux personality server. It runs x86-64 Linux programs (static-pie, or dynamic with their interpreter) as ordinary SprintOS processes whose
# system calls the kernel forwards to this process as messages. The kernel only has a handful of mechanisms for it (lx module: create a process, map /
# unmap / protect memory in it, copy bytes in and out, start it, answer a system call, kill it); everything Linux - the file descriptors, paths, the
# system call table, the ELF loader, the initial stack - is here, in Sprint, on top of the file system server.
#
# A client starts a program with the message  "run<TAB>path<TAB>arg0<US>arg1...<TAB>env0<US>env1..."  (US = byte 0x1f) and receives "ok<TAB>pid" or
# "err<TAB>why", and later "exit<TAB>pid<TAB>status" when the program ended. The server registers as "linux".
import gc
import io
import ipc
import uio
import lx
import vmr
import psys
import fsclient
import sslcore
import netstack
import sprintssl
import cosapps
import typed
import urtc
import gdev

# Randomness: SprintSSL refuses to run without an entropy source. SprintOS has no entropy device, so the kernel collects the timing jitter of interrupts and system calls
# (gdev.entropy(): a hash of the pool and a deliberately low count of bits). Wait until 256 bits are credited; if the machine is too quiet for that, say so and fall back
# to the weak mode (seeded from the clocks): the numbers handed to Linux programs are then only as unpredictable as the clocks.
func seed_random():
    let got = 0
    for round in range(200):
        let e = gdev.entropy()
        sslcore.add_entropy(e[1], e[0] - got if e[0] > got else 0)
        got = e[0] if e[0] > got else got
        if got >= 256:
            log("entropy: " .. to_string(got) .. " bits of interrupt jitter gathered")
            return nil
        psys.sleep_ms(10)
    log("entropy: only " .. to_string(got) .. " bits of jitter after 2 s: weak random numbers")
    sslcore.allow_weak_random()
    sslcore.seed(sslcore.from_str(to_string(psys.ms()) .. "/" .. to_string(urtc.now())))
seed_random()

const USER_BASE = 0x8000000000
const STACK_TOP = USER_BASE + 0x7000000000     # far above the mmap area (the JVM reserves gigabytes)
const STACK_SIZE = 8 << 20
const PIE_BASE = USER_BASE + 0x400000
const INTERP_BASE = USER_BASE + 0x8000000       # (below the mmap area: a program that reserves 128 GB must not run over the dynamic loader)
const MMAP_BASE = USER_BASE + 0x10000000
const AT_FDCWD = -100

const EPERM = 1
const ENOENT = 2
const EBADF = 9
const ECHILD = 10
const EAGAIN = 11
const ENOMEM = 12
const ENODEV = 19
const EIO = 5
const EACCES = 13
const EFAULT = 14
const EEXIST = 17
const ENOTDIR = 20
const EISDIR = 21
const EINVAL = 22
const EMFILE = 24
const ENOTTY = 25
const ESPIPE = 29
const ERANGE = 34
const ENOSYS = 38
const ENOTEMPTY = 39
const AF_UNIX = 1
const AF_INET = 2
const AF_INET6 = 10
const ECONNREFUSED = 111
const EADDRINUSE = 98
const EISCONN = 106
const ENOTCONN = 107
const EAFNOSUPPORT = 97
const EPIPE = 32
const ENETUNREACH = 101

let fs = nil
let guests = {}           # pid of the first thread -> Guest (a process)
let ptys = {}             # pseudo terminal number -> pty (see "pseudo terminals")
let tmap = {}             # thread id -> the Guest it belongs to
let clear_tids = {}       # thread id -> address to clear (and wake) when the thread ends
let cur_nr = 0
let xrd = {}
let xwr = {}
let cur_tid = 0           # the thread whose system call is being served
let futex_q = {}          # "pid:address" -> [[tid, bitset], ...]
let table = {}            # system call number -> function(g, a)
let verbose = false
let send_fds = nil        # descriptors travelling with the message sock_send is about to queue (SCM_RIGHTS)
let recv_fds = nil        # the descriptors of the message sock_recv_check just took
let prof = {}             # system call number -> [calls, ms] (verbose "prof")
let prof_busy = 0
let next_beat = 0
let beat_n = 0
let prof_wr = 0
let prof_wrn = 0
let prof_rd = 0
let seccomp_mode = {}             # pid -> 1 strict, 2 filter
let no_new_privs = {}
let shm_segs = {}         # System V segments, see sys_shmget
let shm_next = 1
let sem_sets = {}         # System V semaphore sets: id -> {key, vals, removed, ev}
let sem_next = 1
let sem_undo = {}         # pid -> {set id -> {sem number -> adjustment}} (SEM_UNDO, applied when the process ends)
let msg_qs = {}           # System V message queues: id -> {key, msgs, bytes, qbytes, removed, ev}
let msg_next = 1
let aio_ctxs = {}         # Linux AIO contexts: id -> {done: [events], ev}
let aio_next = 1
let shm_attached = {}     # pid -> {address -> [shmid, pages]}
let net = nil              # {link, st} once the stack is up
let waiters = []     # [thread, check function, deadline (0 = none), result on timeout]
let tmask = {}          # tid -> blocked signals (bit sig-1)
let tpend = {}          # tid -> signals sent to that thread
let altstk = {}         # tid -> [sp, size]
let savedmask = {}      # tid -> the mask to restore when a sigsuspend handler returns
let blocked = {}        # tid -> function that takes the thread out of the wait it is in (so a signal can interrupt it)
let last_nr = {}        # tid -> the system call being served (to restart it)
let alarms = {}         # pid -> [deadline ms, interval ms]
let ptimers = {}        # POSIX timers (timer_create): "pid:id" -> {pid, id, deadline ms (0 = off), interval ms, signo (0 = no signal), tid (0 = the process), overrun}
let ptseq = {}          # pid -> the last timer id given

func log(s):
    print("[linuxd] " .. s)
    io.flush()

# a C int argument arrives zero-extended in its 64-bit register: make it signed again
func i32(v):
    return v - 4294967296 if v >= 2147483648 and v < 4294967296 else v

# the keys of a table as an array (so the table may be changed while they are walked)
func keys(t):
    let out = []
    for k in t:
        out.append(k)
    return out

func align_up(v):
    return (v + 4095) & ~4095

func imin(a, b):
    return a if a < b else b

func imax(a, b):
    return a if a > b else b

# ---- bytes ----
func u16(b, o):
    return b[o] | (b[o + 1] << 8)

func u32(b, o):
    return b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24)

func u64(b, o):
    return u32(b, o) | (u32(b, o + 4) << 32)

func put16(b, o, v):
    b[o] = v & 255
    b[o + 1] = (v >> 8) & 255

func put32(b, o, v):
    for i in range(4):
        b[o + i] = (v >> (8 * i)) & 255

func put64(b, o, v):
    for i in range(8):
        b[o + i] = (v >> (8 * i)) & 255

func putstr(b, o, s):
    let t = sslcore.from_str(s)
    for i in range(len(t)):
        b[o + i] = t[i]

func errno_of(kind):
    if kind == "ENOENT":
        return ENOENT
    if kind == "EEXIST":
        return EEXIST
    if kind == "ENOTDIR":
        return ENOTDIR
    if kind == "EISDIR":
        return EISDIR
    if kind == "ENOTEMPTY":
        return ENOTEMPTY
    if kind == "EINVAL":
        return EINVAL
    if kind == "ENOSPC":
        return 28
    if kind == "EACCES":
        return EACCES
    if kind == "ENODEV":
        return 19
    return 5      # EIO

# ---- a Linux program ----
class Guest:
    let pid = 0
    let client = 0
    let fds = nil
    let cx = nil              # descriptors with close-on-exec set: fd -> true (a property of the descriptor, not of the open file description)
    let comm = nil            # the name set by prctl(PR_SET_NAME)
    let cwd = "/"
    let brk = 0
    let brk_end = 0           # the heap is mapped up to here (page aligned)
    let mmap_next = MMAP_BASE
    let exe = ""
    let calls = 0
    let parent = 0
    let pgid = 0              # process group (0: the group of its own pid; a child starts in its parent's group)
    let children = nil        # pid -> true: started by this program and not yet waited for
    let zombies = nil         # pid -> exit status of children that ended before the wait
    let waiting = nil         # a blocked wait4: [pid filter, status address, options, thread]
    let tids = nil            # thread id -> true
    let nthreads = 1
    let sigs = nil            # signal -> [handler, flags, restorer, mask]
    let pend = 0              # signals sent to the process (bit sig-1)
    let vm = nil              # memory map for /proc/self/maps: [start, end, prot (4 r, 2 w, 1 x), name]
    let argv = nil
    let envp = nil
    let heap_start = 0
    let lazy = nil            # file mappings filled on first touch: [start, end, path, file offset, {page -> true}]
    func init(self, pid, client):
        self.pid = pid
        self.client = client
        self.children = {}
        self.zombies = {}
        self.tids = {}
        self.tids[pid] = true
        self.vm = vmr.new()
        self.lazy = []
        self.argv = []
        self.envp = []
        self.sigs = {}
        self.fds = {}
        self.cx = {}
        self.alloc_fd({kind: "stdin"})
        self.alloc_fd({kind: "console", fd: 1})
        self.alloc_fd({kind: "console", fd: 2})
    # put an open file description into the table (a new one starts with one reference, a shared one gets another)
    func alloc_fd(self, f, start = 0):
        let n = start
        while self.fds[n] != nil:
            n += 1
        self.cx[n] = nil
        self.fds[n] = f
        f.refs = 1 if f.refs == nil else f.refs + 1
        return n

# ---- open files and unlink: a file that is unlinked while a program has it open stays readable (Firefox's shared memory files are made so) ----
let sharedfiles = {}      # path -> [kernel segment id, linuxd's own address of it, bytes]
let open_desc = {}        # path -> the open file descriptions that use it
let unlinked_n = 0

const IN_MODIFY = 0x2
const IN_ATTRIB = 0x4
const IN_CLOSE_WRITE = 0x8
const IN_CLOSE_NOWRITE = 0x10
const IN_OPEN = 0x20
const IN_MOVED_FROM = 0x40
const IN_MOVED_TO = 0x80
const IN_CREATE = 0x100
const IN_DELETE = 0x200
const IN_DELETE_SELF = 0x400
const IN_MOVE_SELF = 0x800
const IN_IGNORED = 0x8000
const IN_ISDIR = 0x40000000
let inotifies = []
let ino_cookie = 0

func new_file(g, p, acc, flags):
    let d = {kind: "file", path: p, pos: 0, readable: acc != 1, writable: acc != 0, append: (flags & 0o2000) != 0}
    let l = open_desc[p]
    if l == nil:
        l = []
        open_desc[p] = l
    l.append(d)
    ino_event(p, IN_OPEN)
    return g.alloc_fd(d)

# a file of the volume goes away: when someone has it open it is renamed to a hidden name and deleted with the last close
func unlink_path(p):
    let l = open_desc[p]
    if l == nil or len(l) == 0:
        fs.unlink(p)
        return 0
    unlinked_n += 1
    let hidden = "/tmp/.unlinked-" .. to_string(unlinked_n)
    try:
        fs.mkdir("/tmp")
    catch e:
        pass
    fs.rename(p, hidden)
    open_desc[p] = nil
    open_desc[hidden] = l
    for d in l:
        d.path = hidden
        d.doomed = true
    let se = sharedfiles[p]
    if se != nil:
        sharedfiles[p] = nil
        sharedfiles[hidden] = se
    for pid in keys(guests):
        let gg = guests[pid]
        for e in gg.lazy:
            if e[2] == p:
                e[2] = hidden
                e[5].path = hidden
    return 0

func file_released(f):
    let l = open_desc[f.path]
    if l == nil:
        return nil
    let keep = []
    for d in l:
        if d != f:
            keep.append(d)
    if len(keep) > 0:
        open_desc[f.path] = keep
        return nil
    open_desc[f.path] = nil
    if f.doomed == true:
        try:
            fs.unlink(f.path)
        catch e:
            pass

# one reference to an open file description is gone
func fclose(f):
    f.refs -= 1
    if f.refs > 0:
        return nil
    if f.kind == "file":
        ino_event(f.path, IN_CLOSE_WRITE if f.writable else IN_CLOSE_NOWRITE)
        file_released(f)
    if f.kind == "inotify":
        let keep = []
        for x in inotifies:
            if x != f:
                keep.append(x)
        inotifies = keep
        return nil
    if f.kind == "sock":
        sock_close(f)
        return nil
    if f.kind == "ptm" or f.kind == "pts":
        pty_closed(f)
        return nil
    if f.kind == "dri":
        dri_release(f)
        return nil
    if f.kind == "pipe":
        let p = f.pipe
        if f.end == "r":
            p.readers -= 1
        else:
            p.writers -= 1
            pipe_wake(p)
        touch(p)

func release_fds(g):
    for fd in keys(g.fds):
        let f = g.fds[fd]
        if f != nil:
            fclose(f)
    g.fds = {}

func rd(g, addr, n):
    if n == 0:
        return sslcore.concat([[]])
    if verbose == "beat":
        xrd[cur_nr] = (xrd[cur_nr] if cur_nr in xrd else 0) + 1
    return lx.read(g.pid, addr, n)

func wr(g, addr, b):
    if len(b) == 0:
        return 0
    if verbose == "beat":
        xwr[cur_nr] = (xwr[cur_nr] if cur_nr in xwr else 0) + 1
    let t0 = psys.ms()
    let r = lx.write(g.pid, addr, b)
    prof_wr += psys.ms() - t0
    prof_wrn += len(b)
    return 0 if r == 0 else -EFAULT

# a C string from the program's memory (nil on a fault)
func cstr(g, addr):
    let parts = []
    let total = 0
    while total < 4096:
        let chunk = imin(4096 - ((addr + total) & 4095), 256)
        let b = rd(g, addr + total, chunk)
        if b == nil:
            return nil
        for i in range(len(b)):
            if b[i] == 0:
                parts.append(b.slice(0, i))
                return sslcore.to_text(sslcore.concat(parts))
        parts.append(b)
        total += chunk
    return nil

func norm(path):
    let out = []
    for part in path.split("/"):
        if part == "" or part == ".":
            continue
        if part == "..":
            if len(out) > 0:
                out.pop()
        else:
            out.append(part)
    return "/" .. out.join("/")

# symbolic links: target of the link at `path`, or nil when it is not one (cached; any change of the name space clears the cache)
let linkcache = {}
func link_target(path):
    let c = linkcache[path]
    if c != nil:
        return c if c != false else nil
    let t = nil
    try:
        let st = fs.lstat(path)
        if st.kind == "symlink":
            t = fs.readlink(path)
    catch e:
        t = nil
    if len(linkcache) > 20000:
        linkcache = {}
    linkcache[path] = t if t != nil else false
    return t

func links_changed():
    linkcache = {}

# the path with every symbolic link in it replaced by what it points to (the last component too when follow_last)
func resolve(p, follow_last):
    if p.starts_with("/proc") or p.starts_with("/dev") or fs == nil:
        return p
    let parts = p.split("/").filter(x => x != "")
    let cur = ""
    let i = 0
    let depth = 0
    while i < len(parts):
        let comp = parts[i]
        let cand = cur .. "/" .. comp
        if comp == "." or comp == "":
            i += 1
            continue
        if comp == "..":
            let k = last_slash(cur)
            cur = cur.slice(0, k) if k > 0 else ""
            i += 1
            continue
        if i < len(parts) - 1 or follow_last:
            let t = link_target(cand)
            if t != nil:
                depth += 1
                if depth > 40:
                    return cand
                let rest = parts.slice(i + 1)
                let np = t.split("/").filter(x => x != "")
                parts = join_arrays(np, rest)
                if t.starts_with("/"):
                    cur = ""
                i = 0
                continue
        cur = cand
        i += 1
    return cur if cur != "" else "/"

func join_arrays(a, b):
    let out = []
    for x in a:
        out.append(x)
    for x in b:
        out.append(x)
    return out

func abspath(g, p):
    if p.starts_with("/"):
        return resolve(norm(p), true)
    return resolve(norm(g.cwd .. "/" .. p), true)

# the same but a link in the last place stays what it is (lstat, readlink, unlink, rename, symlink)
func abspath_nf(g, p):
    if p.starts_with("/"):
        return resolve(norm(p), false)
    return resolve(norm(g.cwd .. "/" .. p), false)

# ---- the memory map of a program (for /proc/self/maps) ----
func vm_remove(g, a, b):
    vmr.remove(g.vm, a, b)

func vm_add(g, a, b, prot, name):
    vmr.add(g.vm, a, b, prot, name)

func vm_protect(g, a, b, prot):
    vmr.protect(g.vm, a, b, prot)

func hexn(v):
    if v == 0:
        return "0"
    let d = "0123456789abcdef"
    let out = ""
    if v < 0:
        # an address at or above 2^63 is a negative int: >> keeps the sign, so count 16 nibbles instead of waiting for zero
        for i in range(16):
            let sh = 60 - 4 * i
            let nib = (v >> sh) & 15
            out = out .. d.slice(nib, nib + 1)
        return out
    let x = v
    while x > 0:
        out = d.slice(x & 15, (x & 15) + 1) .. out
        x = x >> 4
    return out

func padn(s, n):
    let o = s
    while len(o) < n:
        o = "0" .. o
    return o

# ---- the ELF loader ----
func load_elf(pid, img, bias):
    if len(img) < 64 or u32(img, 0) != 0x464C457F or img[4] != 2 or u16(img, 18) != 62:
        return "not an x86-64 ELF64 file"
    let typ = u16(img, 16)
    let phoff = u64(img, 32)
    let phent = u16(img, 54)
    let phnum = u16(img, 56)
    let segs = []
    let interp = nil
    let phdr = 0
    let lowest = -1
    let top = 0
    for i in range(phnum):
        let ph = phoff + i * phent
        let kind = u32(img, ph)
        let off = u64(img, ph + 8)
        let va = u64(img, ph + 16)
        let filesz = u64(img, ph + 32)
        let memsz = u64(img, ph + 40)
        if kind == 3:
            interp = sslcore.to_text(img.slice(off, off + filesz - 1))
        elif kind == 6:
            phdr = va
        elif kind == 1:
            if off + filesz > len(img):
                return "a segment lies outside the file"
            segs.append([va, off, filesz, memsz, u32(img, ph + 4)])
            if lowest < 0 or va < lowest:
                lowest = va
            if va + memsz > top:
                top = va + memsz
    if len(segs) == 0:
        return "no loadable segments"
    let b = 0
    if typ == 3:
        b = bias
    elif typ == 2:
        if lowest < USER_BASE:
            return "a fixed-address executable below 512 GiB cannot be loaded here (link it as -static-pie / -pie)"
    else:
        return "neither an executable nor a shared object"
    # one region per run of pages the segments touch, then the file bytes
    let ranges = []
    for s in segs:
        ranges.append([(s[0] + b) & ~4095, align_up(s[0] + b + s[3])])
    ranges.sort((x, y) => x[0] < y[0])
    let merged = []
    for r in ranges:
        if len(merged) > 0 and r[0] <= merged[len(merged) - 1][1]:
            if r[1] > merged[len(merged) - 1][1]:
                merged[len(merged) - 1][1] = r[1]
        else:
            merged.append([r[0], r[1]])
    for r in merged:
        if lx.map(pid, r[0], r[1] - r[0], 3) != 0:
            return "cannot map the program"
    for s in segs:
        if s[2] > 0 and lx.write(pid, s[0] + b, img, s[1], s[2]) != 0:
            return "cannot copy a segment"
    let first_load = segs[0]
    if phdr == 0:
        phdr = first_load[0] - first_load[1] + phoff
    return {entry: u64(img, 24) + b, phdr: phdr + b, phent: phent, phnum: phnum, base: b, top: align_up(top + b), interp: interp, segs: segs}

# a small cache of whole files (libraries and programs are read again and again): path -> [size, mtime, bytes]
let fcache = {}
let fcache_bytes = 0
# the windows of files read in small pieces (a dynamic loader reads 832 bytes of a library and maps the rest): path -> [size, mtime, {window -> bytes}, bytes held];
# a window is 64 KiB, the unit a lazy file mapping asks for, so reading 832 bytes costs one 64 KiB read instead of the whole library
const WINDOW = 65536
let wcache = {}
let wcache_bytes = 0
func cache_drop(path):
    let e = fcache[path]
    if e != nil:
        fcache_bytes -= len(e[2])
        fcache[path] = nil
    let w = wcache[path]
    if w != nil:
        wcache_bytes -= w[3]
        wcache[path] = nil

# bytes [at, at + want) of a file of this size and mtime (want > 0, at + want <= size)
func read_range(path, size, mtime, at, want):
    if want > WINDOW:
        return fs.read_bytes(path, at, want)          # a big read: straight from the file system, nothing worth keeping
    let e = wcache[path]
    if e == nil or e[0] != size or e[1] != mtime:
        cache_drop(path)
        e = [size, mtime, {}, 0]
        wcache[path] = e
    let parts = []
    for w in range(at // WINDOW, (at + want - 1) // WINDOW + 1):
        let d = e[2][w]
        if d == nil:
            d = fs.read_bytes(path, w * WINDOW, imin(WINDOW, size - w * WINDOW))
            if wcache_bytes + len(d) > (64 << 20):
                wcache = {}
                wcache_bytes = 0
                e = [size, mtime, {}, 0]
                wcache[path] = e
            e[2][w] = d
            e[3] += len(d)
            wcache_bytes += len(d)
        let lo = imax(at, w * WINDOW) - w * WINDOW
        let hi = imin(at + want, (w + 1) * WINDOW) - w * WINDOW
        parts.append(d if (lo == 0 and hi == len(d)) else d.slice(lo, hi))
    return parts[0] if len(parts) == 1 else sslcore.concat(parts)

func cached_file(path):
    let st = fs.stat(path)
    if st.size > (8 << 20):
        return nil
    let e = fcache[path]
    if e != nil and e[0] == st.size and e[1] == st.mtime:
        return e[2]
    cache_drop(path)
    if fcache_bytes + st.size > (48 << 20):
        fcache = {}
        fcache_bytes = 0
    let data = fs.read_bytes(path)
    fcache[path] = [st.size, st.mtime, data]
    fcache_bytes += len(data)
    return data

func read_file(path):
    let d = cached_file(path)
    return d if d != nil else fs.read_bytes(path)

# the initial stack: argc, argv, envp and the auxiliary vector; returns the stack pointer
func build_stack(pid, argv, envp, info, interp_base):
    # strings first (at the top), then the random bytes, then the vectors
    let strs = []
    let top = STACK_TOP
    let area = []           # bytes from the bottom of the string area up
    let pos = {}
    func add(s):
        let off = len(area)
        let b = sslcore.from_str(s)
        for x in b:
            area.append(x)
        area.append(0)
        return off
    let aoff = []
    for a in argv:
        aoff.append(add(a))
    let eoff = []
    for e in envp:
        eoff.append(add(e))
    let plat = add("x86_64")
    let exe = add(argv[0] if len(argv) > 0 else "")
    let rnd = len(area)
    for i in range(16):
        area.append((i * 37 + 11) & 255)
    let rb = sslcore.random(16)
    for i in range(16):
        area[rnd + i] = rb[i]
    while len(area) % 16 != 0:
        area.append(0)
    let abase = STACK_TOP - len(area)
    let aux = [[3, info.phdr], [4, info.phent], [5, info.phnum], [6, 4096], [7, interp_base], [8, 0], [9, info.entry], [11, 0], [12, 0], [13, 0], [14, 0],
               [15, abase + plat], [16, 0], [17, 100], [23, 0], [25, abase + rnd], [31, abase + exe], [0, 0]]
    let nwords = 1 + len(argv) + 1 + len(envp) + 1 + 2 * len(aux)
    let sp = (abase - nwords * 8) & ~15
    let words = [len(argv)]
    for o in aoff:
        words.append(abase + o)
    words.append(0)
    for o in eoff:
        words.append(abase + o)
    words.append(0)
    for x in aux:
        words.append(x[0])
        words.append(x[1])
    let buf = []
    for w in words:
        for i in range(8):
            buf.append((w >> (8 * i)) & 255)
    if lx.write(pid, sp, sslcore.concat([buf])) != 0 or lx.write(pid, abase, sslcore.concat([area])) != 0:
        return nil
    return sp

# put the program at `path` into the (empty) address space of `pid` and give it its initial stack: [entry, sp] or an error string
func setup_image(pid, img, path, argv, envp, g):
    let info = load_elf(pid, img, PIE_BASE)
    if type(info) == "string":
        return info
    let entry = info.entry
    let ibase = 0
    if info.interp != nil:
        let idata = nil
        try:
            idata = read_file(info.interp)
        catch e:
            return "cannot read the interpreter " .. info.interp
        let ii = load_elf(pid, idata, INTERP_BASE)
        if type(ii) == "string":
            return ii
        entry = ii.entry
        ibase = ii.base
    g.exe = path
    g.brk = info.top + 0x100000
    g.brk_end = g.brk
    g.heap_start = g.brk
    g.mmap_next = MMAP_BASE
    vmr.clear(g.vm)
    g.lazy = []
    g.argv = argv
    g.envp = envp
    for sg in info.segs:
        vm_add(g, (sg[0] + info.base) & ~4095, align_up(sg[0] + info.base + sg[3]), sg[4] & 7, path)
    if info.interp != nil:
        vm_add(g, INTERP_BASE, INTERP_BASE + 0x40000, 5, info.interp)
    vm_add(g, STACK_TOP - STACK_SIZE, STACK_TOP, 6, "[stack]")
    lx.map(pid, STACK_TOP - STACK_SIZE, STACK_SIZE, 3)
    let sp = build_stack(pid, argv, envp, info, ibase)
    if sp == nil:
        return "cannot build the stack"
    return [entry, sp]

# start the program at `path`; returns [pid] or an error string
func start_program(client, path, argv, envp, pty = nil):
    let img = nil
    try:
        img = read_file(path)
    catch e:
        return "cannot read " .. path .. ": " .. to_string(e)
    let pid = lx.create()
    if pid < 0:
        return "lx.create failed (" .. to_string(pid) .. ")"
    let g = Guest(pid, client)
    let r = setup_image(pid, img, path, argv, envp, g)
    if type(r) == "string":
        lx.kill(pid, 127)
        return r
    guests[pid] = g
    tmap[pid] = g
    let slash = last_slash(path)
    g.cwd = path.slice(0, slash) if slash > 0 else "/"
    if pty != nil:
        # a terminal window runs it: the slave is its stdin, stdout and stderr, and its controlling terminal
        g.fds = {}
        let sl = {kind: "pts", pty: pty, nonblock: false}
        pty.slaves += 1
        pty.slave_ever = true
        pty.locked = false
        pty.to_master.writers = 1
        pty.ctty[pid] = true
        g.alloc_fd(sl)
        g.alloc_fd(sl)
        g.alloc_fd(sl)
    lx.start(pid, r[0], r[1])
    return [pid]

func last_slash(p):
    let i = len(p) - 1
    while i >= 0:
        if p[i] == 47:
            return i
        i -= 1
    return -1

# ---- system calls ----
func out_console(g, fd, b):
    io.write(sslcore.to_text(b))
    io.flush()

func sys_write(g, a):
    let f = g.fds[a[0]]
    if f == nil:
        return -EBADF
    let n = a[2]
    if n < 0:
        return -EINVAL
    if f.kind == "null":
        return n                      # nothing to copy
    let b = rd(g, a[1], n)
    if b == nil:
        return -EFAULT
    return do_write(g, f, b)

func do_write(g, f, b):
    if f.kind == "console":
        out_console(g, f.fd, b)
        return len(b)
    if f.kind == "file":
        if not f.writable:
            return -EBADF
        try:
            if f.append:
                f.pos = fs.stat(f.path).size
            cache_drop(f.path)
            fs.write_bytes(f.path, b, f.pos, false)
        catch e:
            return -errno_of(e.kind)
        f.pos += len(b)
        ino_event(f.path, IN_MODIFY)
        return len(b)
    if f.kind == "null":
        return len(b)
    if f.kind == "audio":
        return audio_write(b)
    if f.kind == "sock":
        return sock_send(g, f, b, 0, nil)
    if f.kind == "ptm":
        return ptm_write(g, f, b)
    if f.kind == "pts":
        return pts_write(g, f, b)
    if f.kind == "eventfd":
        return eventfd_write(g, f, b)
    if f.kind == "pipe" and f.end == "w":
        let p = f.pipe
        if p.readers == 0:
            return -32
        p.data.append(b)
        p.size += len(b)
        p.seq = (p.seq ?? 0) + 1
        touch(p)
        pipe_wake(p)
        return len(b)
    return -EBADF

func sys_writev(g, a):
    let f = g.fds[a[0]]
    if f == nil:
        return -EBADF
    let total = 0
    for i in range(a[2]):
        let iov = rd(g, a[1] + i * 16, 16)
        if iov == nil:
            return -EFAULT
        let n = u64(iov, 8)
        if n == 0:
            continue
        let b = rd(g, u64(iov, 0), n)
        if b == nil:
            return -EFAULT
        let r = do_write(g, f, b)
        if r < 0:
            return r if total == 0 else total
        total += r
    return total

func do_read(g, f, n, off):
    if f.kind == "stdin":
        return sslcore.concat([[]])
    if f.kind == "null":
        return sslcore.concat([[]])
    if f.kind == "zero":
        let z = []
        for i in range(n):
            z.append(0)
        return sslcore.concat([z])
    if f.kind == "random":
        return sslcore.random(n)
    if f.kind == "mem":
        let at = f.pos if off < 0 else off
        let want = imin(n, len(f.data) - at)
        if want <= 0:
            return sslcore.concat([[]])
        return f.data.slice(at, at + want)
    if f.kind != "file":
        return -EBADF
    if not f.readable:
        return -EBADF
    try:
        # the size and the cached whole file are looked up once and stay good until something on the volume changes
        if f.cgen != fs.gen or f.csize == nil:
            let st = fs.stat(f.path)
            f.csize = st.size
            f.cmtime = st.mtime
            f.cgen = fs.gen
        let size = f.csize
        let at = f.pos if off < 0 else off
        let want = imin(n, size - at)
        if want <= 0:
            return sslcore.concat([[]])
        return read_range(f.path, size, f.cmtime, at, want)
    catch e:
        return -errno_of(e.kind)

func sys_read(g, a):
    let f = g.fds[a[0]]
    if f == nil:
        return -EBADF
    if f.kind == "dir":
        return -EISDIR
    if f.kind == "sock":
        return sys_recvfrom(g, [a[0], a[1], a[2], 0, 0, 0])
    if f.kind == "eventfd":
        return eventfd_read(g, f, a[1])
    if f.kind == "timerfd":
        return timerfd_read(g, f, a[1])
    if f.kind == "signalfd":
        return signalfd_read(g, f, a[1], a[2])
    if f.kind == "inotify":
        return inotify_read(g, f, a[1], a[2])
    if f.kind == "ptm" or f.kind == "pts":
        return pty_read(g, f, a)
    if f.kind == "pipe":
        if f.end != "r":
            return -EBADF
        let p = f.pipe
        if p.size == 0:
            if p.writers == 0:
                return 0
            if f.nonblock:
                return -11
            p.rwait.append([g, a[1], a[2], cur_tid])
            let tid = cur_tid
            blocked[tid] = () => cancel_pipe_wait(p, tid)
            return nil
        let chunk = pipe_take(p, imin(a[2], p.size))
        let e0 = wr(g, a[1], chunk)
        return e0 if e0 < 0 else len(chunk)
    let t0 = psys.ms()
    let r = do_read(g, f, a[2], -1)
    prof_rd += psys.ms() - t0
    if type(r) == "int":
        return r
    if f.kind == "file" or f.kind == "mem":
        f.pos += len(r)
    let e = wr(g, a[1], r)
    return e if e < 0 else len(r)

func sys_pread(g, a):
    let f = g.fds[a[0]]
    if f == nil or (f.kind != "file" and f.kind != "mem"):
        return -EBADF
    let r = do_read(g, f, a[2], a[3])
    if type(r) == "int":
        return r
    let e = wr(g, a[1], r)
    return e if e < 0 else len(r)

func sys_pwrite(g, a):
    let f = g.fds[a[0]]
    if f == nil or f.kind != "file" or not f.writable:
        return -EBADF
    let b = rd(g, a[1], a[2])
    if b == nil:
        return -EFAULT
    try:
        cache_drop(f.path)
        fs.write_bytes(f.path, b, a[3], false)
    catch e:
        return -errno_of(e.kind)
    return len(b)

func sys_lseek(g, a):
    let f = g.fds[a[0]]
    if f == nil:
        return -EBADF
    if f.kind != "file" and f.kind != "dir" and f.kind != "mem":
        return -ESPIPE
    let base = 0
    if a[2] == 1:
        base = f.pos
    elif a[2] == 2:
        if f.kind == "mem":
            base = len(f.data)
        else:
            try:
                base = fs.stat(f.path).size
            catch e:
                return -errno_of(e.kind)
    elif a[2] != 0:
        return -EINVAL
    let p = base + a[1]
    if p < 0:
        return -EINVAL
    f.pos = p
    return p

let tmpfile_n = 0

func do_open(g, path, flags, mode):
    let p = abspath(g, path)
    if p == "/proc/self/exe" or p == "/proc/" .. to_string(g.pid) .. "/exe":      # (libbacktrace, GCC's crash report, opens the running program through it)
        p = g.exe
    if (flags & 0o20200000) == 0o20200000:            # O_TMPFILE: an unnamed file in that directory: made under a private name that is unlinked at once (an open file survives its unlink)
        tmpfile_n += 1
        let tp = (p if p != "/" else "") .. "/.tmpfile-" .. to_string(g.pid) .. "-" .. to_string(tmpfile_n)
        let tr = do_open(g, tp, (flags & ~0o20200000) | 0o300, mode)
        if tr >= 0:
            try:
                links_changed()
                unlink_path(tp)
            catch e:
                pass
        return tr
    if verbose == "paths" or verbose == "trace":
        log("open " .. p .. " by " .. to_string(g.pid))
    if p == "/dev/null":
        return g.alloc_fd({kind: "null"})
    if p == "/dev/zero":
        return g.alloc_fd({kind: "zero"})
    if p == "/dev/sprintaudio":
        if ipc.lookup("audio") == nil:
            return -ENODEV
        return g.alloc_fd({kind: "audio"})
    if p == "/dev/urandom" or p == "/dev/random":
        return g.alloc_fd({kind: "random"})
    if p == "/dev/tty" or p == "/dev/console":
        return g.alloc_fd({kind: "console", fd: 1})
    if p == "/dev/dri/renderD128" or p == "/dev/dri/card0":
        return g.alloc_fd(dri_new("render" if p.ends_with("D128") else "card"))
    if p == "/dev/ptmx":
        return pty_open_master(g, flags)
    if p.starts_with("/dev/pts/"):
        let pn = to_int(p.slice(9))
        return pty_open_slave(g, pn, flags) if pn != nil else -ENOENT
    if p.starts_with("/proc") or p == "/etc/resolv.conf" or p == "/dev" or p == "/dev/dri" or p.starts_with("/sys") or p.starts_with("/dev/fd") or p == "/dev/stdin" or p == "/dev/stdout" or p == "/dev/stderr":
        let vfd = open_virtual(g, p)
        if vfd != nil:
            return vfd
        if p.starts_with("/dev/std") or p.starts_with("/dev/fd/"):
            let n = 0 if p == "/dev/stdin" else (1 if p == "/dev/stdout" else (2 if p == "/dev/stderr" else to_int(p.slice(8))))
            let src = g.fds[n]
            if src == nil:
                return -ENOENT
            return g.alloc_fd(src)
    let acc = flags & 3
    let st = nil
    try:
        if fs.exists(p):
            st = fs.stat(p)
    catch e:
        return -errno_of(e.kind)
    if st == nil:
        if (flags & 0o100) == 0:
            return -ENOENT
        try:
            links_changed()
            fs.write_bytes(p, sslcore.concat([[]]), 0, true)
        catch e:
            return -errno_of(e.kind)
        ino_event(p, IN_CREATE)
        return new_file(g, p, acc, flags)
    if st.kind == "dir":
        if acc != 0:
            return -EISDIR
        return g.alloc_fd({kind: "dir", path: p, pos: 0, names: nil})
    if (flags & 0o200000) != 0:
        return -ENOTDIR
    if (flags & 0o100) != 0 and (flags & 0o200) != 0:
        return -EEXIST
    if (flags & 0o1000) != 0 and acc != 0:
        try:
            fs.write_bytes(p, sslcore.concat([[]]), 0, true)
        catch e:
            return -errno_of(e.kind)
    return new_file(g, p, acc, flags)

func sys_open(g, a):
    let path = cstr(g, a[0])
    if path == nil:
        return -EFAULT
    return open_cx(g, path, a[1], a[2])

# open, and mark the descriptor close-on-exec when O_CLOEXEC is given
func open_cx(g, path, flags, mode):
    let r = do_open(g, path, flags, mode)
    if r >= 0 and (flags & 0o2000000) != 0:
        g.cx[r] = true
    return r

func sys_openat(g, a):
    let path = cstr(g, a[1])
    if path == nil:
        return -EFAULT
    if i32(a[0]) != AT_FDCWD and not path.starts_with("/"):
        let d = g.fds[i32(a[0])]
        if d == nil or d.kind != "dir":
            return -EBADF
        path = d.path .. "/" .. path
    return open_cx(g, path, a[2], a[3])

func sys_close(g, a):
    let f = g.fds[a[0]]
    if f == nil:
        return -EBADF
    g.fds[a[0]] = nil
    g.cx[a[0]] = nil
    fclose(f)
    return 0

# a stable inode number for a path (the file system server does not report one): FNV-1a of the path
func path_ino(p):
    let h = 2166136261
    let b = sslcore.from_str(p)
    for x in b:
        h = ((h ^ x) * 16777619) & 0xFFFFFFFF
    return h + 2

# struct stat (144 bytes)
func fill_stat(kind, size, mtime, ino, perm = nil):
    let b = []
    for i in range(144):
        b.append(0)
    let mode = 0o40755 if kind == "dir" else (0o120777 if kind == "symlink" else 0o100644)
    if perm != nil and perm != 0:
        mode = (mode & ~0o7777) | (perm & 0o7777)
    put64(b, 0, 1)
    put64(b, 8, ino)
    put64(b, 16, 2 if kind == "dir" else 1)
    put32(b, 24, mode)
    put64(b, 48, size)
    put64(b, 56, 4096)
    put64(b, 64, (size + 511) // 512)
    put64(b, 72, mtime)
    put64(b, 88, mtime)
    put64(b, 104, mtime)
    return sslcore.concat([b])

func stat_path(g, p, buf, follow = true):
    let ap = abspath(g, p) if follow else abspath_nf(g, p)
    if ap == "/dev/ptmx" or (ap.starts_with("/dev/pts/") and ptys[to_int(ap.slice(9)) ?? -1] != nil):
        let bn = fill_stat("file", 0, 0, 99 if ap == "/dev/ptmx" else 100 + to_int(ap.slice(9)))
        let mn = 0o20666 if ap == "/dev/ptmx" else 0o20620
        bn[24] = mn & 255
        bn[25] = (mn >> 8) & 255
        put64(bn, 40, (5 << 8 | 2) if ap == "/dev/ptmx" else (136 << 8 | to_int(ap.slice(9))))
        return wr(g, buf, bn)
    if ap == "/dev/null" or ap == "/dev/zero" or ap == "/dev/urandom" or ap == "/dev/tty":
        let b = fill_stat("file", 0, 0, 3)
        b[24] = 0o20666 & 255
        b[25] = (0o20666 >> 8) & 255
        return wr(g, buf, b)
    if ap == "/dev/dri/renderD128" or ap == "/dev/dri/card0":
        let bd = fill_stat("file", 0, 0, 230 if ap.ends_with("D128") else 231)
        let md = 0o20666
        bd[24] = md & 255
        bd[25] = (md >> 8) & 255
        put64(bd, 40, (226 << 8) | (128 if ap.ends_with("D128") else 0))
        return wr(g, buf, bd)
    if ap.starts_with("/proc") or ap == "/dev" or ap == "/dev/dri" or ap.starts_with("/sys") or ap.starts_with("/dev/fd") or ap == "/dev/stdin" or ap == "/dev/stdout" or ap == "/dev/stderr":
        let vk = virtual_stat_kind(g, ap)
        if vk != nil:
            let sz = 0
            if vk == "file":
                sz = 0
            return wr(g, buf, fill_stat(vk, sz, 0, path_ino(ap)))
    try:
        let st = fs.stat(ap) if follow else fs.lstat(ap)
        return wr(g, buf, fill_stat(st.kind, st.size, st.mtime, path_ino(ap), st.mode))
    catch e:
        return -errno_of(e.kind)

func sys_stat(g, a):
    let path = cstr(g, a[0])
    if path == nil:
        return -EFAULT
    return stat_path(g, path, a[1])

func sys_lstat(g, a):
    let path = cstr(g, a[0])
    if path == nil:
        return -EFAULT
    return stat_path(g, path, a[1], false)

func sys_fstat(g, a):
    let f = g.fds[a[0]]
    if f == nil:
        return -EBADF
    if f.kind == "dri":
        let bd = fill_stat("file", 0, 0, 230 if f.node == "render" else 231)
        let md = 0o20666
        bd[24] = md & 255
        bd[25] = (md >> 8) & 255
        put64(bd, 40, (226 << 8) | (128 if f.node == "render" else 0))
        return wr(g, a[1], bd)
    if f.kind == "console" or f.kind == "stdin":
        let b = fill_stat("file", 0, 0, 5)
        let m = 0o20620
        b[24] = m & 255
        b[25] = (m >> 8) & 255
        return wr(g, a[1], b)
    if f.kind == "null" or f.kind == "zero" or f.kind == "random":
        let b = fill_stat("file", 0, 0, 3)
        b[24] = 0o20666 & 255
        b[25] = (0o20666 >> 8) & 255
        return wr(g, a[1], b)
    if f.kind == "ptm" or f.kind == "pts":
        let bt = fill_stat("file", 0, 0, 99 if f.kind == "ptm" else 100 + f.pty.n)
        let mt = 0o20666 if f.kind == "ptm" else 0o20620
        bt[24] = mt & 255
        bt[25] = (mt >> 8) & 255
        put64(bt, 40, (5 << 8 | 2) if f.kind == "ptm" else (136 << 8 | f.pty.n))
        return wr(g, a[1], bt)
    if f.kind == "mem":
        return wr(g, a[1], fill_stat("file", len(f.data), 0, path_ino(f.path)))
    if f.kind == "dir" and f.virtual == true:
        return wr(g, a[1], fill_stat("dir", 0, 0, path_ino(f.path)))
    if f.kind == "pipe" or f.kind == "eventfd" or f.kind == "epoll" or f.kind == "sock":
        let b = fill_stat("file", 0, 0, 7)
        let m = 0o140777 if f.kind == "sock" else (0o10600 if f.kind == "pipe" else 0o600)
        b[24] = m & 255
        b[25] = (m >> 8) & 255
        return wr(g, a[1], b)
    let rs = stat_path(g, f.path, a[1])
    if verbose and f.kind == "file" and f.doomed == true and rs == 0:
        let szb = rd(g, a[1] + 48, 8)
        log("fstat pid " .. to_string(g.pid) .. " fd " .. to_string(a[0]) .. " unlinked file size " .. to_string(u64(szb, 0) if szb != nil else -1))
    if f.kind == "file" and f.doomed == true and rs == 0:      # unlinked while open: no name any more (st_nlink 0), which is how Firefox tells its anonymous shared memory from a file
        wr(g, a[1] + 16, sslcore.concat([[0, 0, 0, 0, 0, 0, 0, 0]]))
    return rs

func sys_newfstatat(g, a):
    let path = cstr(g, a[1])
    if path == nil:
        return -EFAULT
    if path == "" and (a[3] & 0x1000) != 0:
        return sys_fstat(g, [a[0], a[2]])
    if i32(a[0]) != AT_FDCWD and not path.starts_with("/"):
        let d = g.fds[i32(a[0])]
        if d == nil or d.kind != "dir":
            return -EBADF
        path = d.path .. "/" .. path
    return stat_path(g, path, a[2], (a[3] & 0x100) == 0)

func sys_access(g, a):
    let path = cstr(g, a[0])
    if path == nil:
        return -EFAULT
    try:
        return 0 if fs.exists(abspath(g, path)) else -ENOENT
    catch e:
        return -errno_of(e.kind)

func sys_faccessat(g, a):
    let path = cstr(g, a[1])
    if path == nil:
        return -EFAULT
    try:
        return 0 if fs.exists(abspath(g, path)) else -ENOENT
    catch e:
        return -errno_of(e.kind)

func sys_getdents64(g, a):
    return getdents_common(g, a, false)

# the old struct linux_dirent: {u64 d_ino; u64 d_off; u16 d_reclen; char d_name[]; ... ; char d_type in the record's last byte}
func sys_getdents(g, a):
    return getdents_common(g, a, true)

func getdents_common(g, a, old):
    let f = g.fds[a[0]]
    if f == nil or f.kind != "dir":
        return -EBADF
    if f.names == nil:
        let l = []
        try:
            for e in fs.listdir(f.path):
                l.append(e)
        catch e:
            return -errno_of(e.kind)
        f.names = [{kind: "dir", name: "."}, {kind: "dir", name: ".."}]
        for e in l:
            f.names.append(e)
    let out = []
    let used = 0
    while f.pos < len(f.names):
        let e = f.names[f.pos]
        let nm = sslcore.from_str(e.name)
        let reclen = ((18 + len(nm) + 2 + 7) & ~7) if old else ((19 + len(nm) + 1 + 7) & ~7)
        if used + reclen > a[2]:
            break
        let rec = []
        for i in range(reclen):
            rec.append(0)
        put64(rec, 0, 2000 + f.pos)
        put64(rec, 8, f.pos + 1)
        put16(rec, 16, reclen)
        let ty = 4 if e.kind == "dir" else 8
        if old:
            rec[reclen - 1] = ty
            for i in range(len(nm)):
                rec[18 + i] = nm[i]
        else:
            rec[18] = ty
            for i in range(len(nm)):
                rec[19 + i] = nm[i]
        out.append(rec)
        used += reclen
        f.pos += 1
    if used == 0:
        return 0
    let r = wr(g, a[1], sslcore.concat(out))
    return r if r < 0 else used

func sys_getcwd(g, a):
    let b = sslcore.from_str(g.cwd)
    if len(b) + 1 > a[1]:
        return -ERANGE
    let r = wr(g, a[0], sslcore.concat([b, [0]]))
    return r if r < 0 else len(b) + 1

func sys_chdir(g, a):
    let path = cstr(g, a[0])
    if path == nil:
        return -EFAULT
    let p = abspath(g, path)
    try:
        if fs.stat(p).kind != "dir":
            return -ENOTDIR
    catch e:
        return -errno_of(e.kind)
    g.cwd = p
    return 0

func sys_mkdir(g, a):
    let path = cstr(g, a[0])
    if path == nil:
        return -EFAULT
    try:
        fs.mkdir(abspath(g, path))
    catch e:
        return -errno_of(e.kind)
    ino_event(abspath(g, path), IN_CREATE | IN_ISDIR)
    return 0

func sys_unlink(g, a):
    let path = cstr(g, a[0])
    if path == nil:
        return -EFAULT
    let up = abspath_nf(g, path)
    try:
        links_changed()
        unlink_path(up)
    catch e:
        return -errno_of(e.kind)
    ino_event(up, IN_DELETE)
    ino_event(up, IN_DELETE_SELF)
    return 0

func sys_rmdir(g, a):
    let path = cstr(g, a[0])
    if path == nil:
        return -EFAULT
    let rp = abspath_nf(g, path)
    try:
        links_changed()
        fs.rmdir(rp)
    catch e:
        return -errno_of(e.kind)
    ino_event(rp, IN_DELETE | IN_ISDIR)
    ino_event(rp, IN_DELETE_SELF | IN_ISDIR)
    return 0

func sys_rename(g, a):
    let p1 = cstr(g, a[0])
    let p2 = cstr(g, a[1])
    if p1 == nil or p2 == nil:
        return -EFAULT
    let o1 = abspath_nf(g, p1)
    let o2 = abspath_nf(g, p2)
    let dir1 = ino_isdir(o1) if len(inotifies) > 0 else false
    try:
        links_changed()
        fs.rename(o1, o2)
    catch e:
        return -errno_of(e.kind)
    ino_rename(o1, o2, dir1)
    return 0

func sys_ftruncate(g, a):
    let f = g.fds[a[0]]
    if f == nil or f.kind != "file":
        return -EBADF
    try:
        fs.truncate(f.path, a[1])
    catch e:
        return -errno_of(e.kind)
    ino_event(f.path, IN_MODIFY)
    return 0

# fallocate(fd, mode, offset, len): the file grows to offset + len (posix_fallocate; Firefox sizes its shared memory with it); KEEP_SIZE and the hole modes change nothing here
func sys_fallocate(g, a):
    let f = g.fds[a[0]]
    if f == nil or f.kind != "file":
        return -EBADF
    if a[1] != 0:
        return 0
    try:
        if fs.stat(f.path).size < a[2] + a[3]:
            fs.truncate(f.path, a[2] + a[3])
    catch e:
        return -errno_of(e.kind)
    return 0

func sys_dup(g, a):
    let f = g.fds[a[0]]
    if f == nil:
        return -EBADF
    return g.alloc_fd(f)

func sys_dup2(g, a):
    let f = g.fds[a[0]]
    if f == nil:
        return -EBADF
    if a[0] != a[1]:
        let old = g.fds[a[1]]
        g.fds[a[1]] = f
        g.cx[a[1]] = nil
        f.refs += 1
        if old != nil:
            fclose(old)
    return a[1]

func sys_fcntl(g, a):
    if g.fds[a[0]] == nil:
        return -EBADF
    let f = g.fds[a[0]]
    if a[1] == 0 or a[1] == 1030:       # F_DUPFD, F_DUPFD_CLOEXEC
        let nfd = g.alloc_fd(f, a[2])
        if a[1] == 1030:
            g.cx[nfd] = true
        return nfd
    if a[1] == 1:                       # F_GETFD
        return 1 if g.cx[a[0]] == true else 0
    if a[1] == 2:                       # F_SETFD
        g.cx[a[0]] = true if (a[2] & 1) != 0 else nil
        return 0
    if a[1] == 3:                       # F_GETFL: the access mode and O_NONBLOCK
        let acc = 0
        if f.kind == "file":
            acc = 2 if (f.readable and f.writable) else (1 if f.writable else 0)
        elif f.kind == "pipe":
            acc = 1 if f.end == "w" else 0
        elif f.kind == "sock" or f.kind == "console":
            acc = 2
        return acc | (0o4000 if f.nonblock else 0) | (0o2000 if f.append else 0)
    if a[1] == 4:                       # F_SETFL
        f.nonblock = (a[2] & 0o4000) != 0
        return 0
    if a[1] == 5 or a[1] == 36:         # F_GETLK / F_OFD_GETLK: nobody holds a conflicting lock (SQLite asks this and takes "not F_UNLCK" for "locked by another process")
        if a[2] != 0:
            wr(g, a[2], sslcore.concat([[2, 0]]))
        return 0
    if a[1] == 1033:                    # F_ADD_SEALS (memfd): remembered, not enforced; Firefox asks for them with F_GET_SEALS before it maps a shared memory handle
        if f.kind != "file":
            return -EINVAL
        f.seals = (f.seals ?? 0) | a[2]
        return 0
    if a[1] == 1034:                    # F_GET_SEALS
        if f.kind != "file":
            return -EINVAL
        return f.seals ?? 0
    return 0


# ================= /dev/dri: the GPU for Linux programs (the virtio_gpu DRM render node) =================
# After C-OS's design (docs/GPU_FOR_LINUX.md there): the node answers as the Linux virtio_gpu driver; every open file has one VirGL context (made by gpud when the program first needs it),
# buffer objects are resources in gpud whose memory (a DMA segment) is attached to the program on mmap; EXECBUFFER copies the command buffer to gpud, which runs it on the host.
let gpu_srv = nil

# ---- sound: /dev/sprintaudio takes 48 kHz stereo 16 bit PCM and hands it to audiod (the AC'97 driver) through a shared ring. A write takes what audiod has room for and answers EAGAIN
# when more than AUD_MAX bytes are waiting there: the program's sound thread sleeps a little and tries again (linuxd itself never waits for the card) ----
const AUD_CHUNK = 16384
const AUD_RING = 262144
const AUD_MAX = 98304
let aud_srv = nil
let aud_seg = nil
let aud_off = 0
let aud_q = []              # the sizes of the blocks audiod has not yet answered
let aud_out = 0             # their sum

# audiod plays whole 4 KiB buffers (a block that ends in the middle of one is padded with silence): only multiples of 4096 bytes go on, the rest waits for the next write
let aud_carry = nil
func audio_write(b):
    if aud_srv == nil:
        aud_srv = ipc.lookup("audio")
        if aud_srv == nil:
            return len(b)                          # no sound server: the sound is dropped
    if aud_seg == nil:
        let sg = ipc.shm_create(AUD_RING)
        aud_seg = [sg[0], sg[1], sg[2]]
    if aud_out >= AUD_MAX:
        return -EAGAIN
    let data = b
    if aud_carry != nil and len(aud_carry) > 0:
        data = sslcore.concat([aud_carry, b])
    let total = len(data)
    let whole = total - total % 4096
    if whole == 0:
        aud_carry = data
        return len(b)
    let n = whole
    if n > AUD_CHUNK:
        n = AUD_CHUNK
    aud_carry = data.slice(n, total) if n < total else nil
    if aud_off + n > AUD_RING:
        aud_off = 0
    ipc.shm_put(aud_seg[1], aud_off, data.slice(0, n) if n < total else data)
    ipc.send(aud_srv, "pcm\t" .. to_string(aud_seg[0]) .. "\t" .. to_string(aud_off) .. "\t" .. to_string(n))
    aud_q.append(n)
    aud_out += n
    aud_off += n
    return len(b)

# audiod queued a block: room for another
func audio_reply():
    if len(aud_q) > 0:
        aud_out -= aud_q[0]
        aud_q = aud_q.slice(1, len(aud_q))
let gpu_scratch = nil          # a shared segment for command buffers on their way to gpud
func gpu_call(text):
    if gpu_srv == nil:
        gpu_srv = ipc.lookup("gpu")
    if gpu_srv == nil:
        return nil
    ipc.send(gpu_srv, text)
    while true:
        let m = ipc.recv_from()
        if m[0] == gpu_srv:
            return m[1].split("\t")
        if fs != nil:
            fs.backlog.append(m)               # (a message for the main loop that came while we waited for gpud)

func copy_bytes(b, n):
    let out = []
    for i in range(n):
        out.append(b[i] if i < len(b) else 0)
    return out

func dri_new(node):
    return {kind: "dri", node: node, ctx: 0, bos: {}, next_h: 1, flags: 0}

func dri_ctx(f):
    if f.ctx == 0:
        let r = gpu_call("gctx")
        if r == nil or r[0] != "ok":
            return 0
        f.ctx = to_int(r[1])
    return f.ctx

func dri_release(f):
    if f.ctx != 0:
        for h in keys(f.bos):
            let bo = f.bos[h]
            if bo != nil and bo["shared"] != true:
                gpu_call("gfree\t" .. to_string(f.ctx) .. "\t" .. to_string(bo.res))
        gpu_call("gctx_free\t" .. to_string(f.ctx))
        f.ctx = 0
    f.bos = {}

func dri_text(b):
    return sslcore.from_str(b)

# the answer of DRM_IOCTL_VERSION: writes the string into the program's buffer (at most name_len bytes) and the real length back
func dri_version_str(g, base, off, s):
    let cap = u64(base, off)
    let ptr = u64(base, off + 8)
    let data = sslcore.from_str(s)
    if ptr != 0 and cap > 0:
        wr(g, ptr, data.slice(0, imin(len(data), cap)))
    return len(data)

# ioctl on a dmabuf descriptor: DMA_BUF_IOCTL_SYNC {flags}. A buffer a virgl context drew into lives on the host until it is transferred: a reader that is about to look at it
# through mmap() (START | READ) gets the pixels pulled into the shared pages first. (The writer side needs nothing: the GPU reads what it renders itself.)
func dmabuf_ioctl(g, f, a):
    if a[1] != 0x40086200:
        return -ENOTTY
    let b = rd(g, a[2], 8)
    if b == nil:
        return -EFAULT
    let fl = u64(b, 0)
    if (fl & 4) == 0 and (fl & 1) != 0:             # START with READ
        let bo = f.bo
        if bo["w"] != nil and bo["ctx"] != nil and bo["ctx"] != 0:
            let stride = bo["stride"] if bo["stride"] != nil and bo["stride"] != 0 else bo["w"] * 4
            let r = gpu_call("gxfer\t" .. to_string(bo["ctx"]) .. "\t" .. to_string(bo.res) .. "\t0\t0\t0\t0\t" .. to_string(bo["w"]) .. "\t" .. to_string(bo["h"]) .. "\t" .. to_string(bo["d"]) .. "\t0\t" .. to_string(stride) .. "\t0\t0")
            if r == nil or r[0] != "ok":
                return -EIO
            gpu_call("gsync")
    return 0

func dri_ioctl(g, f, a):
    let req = a[1]
    let arg = a[2]
    let nr = req & 255
    let ty = (req >> 8) & 255
    if ty != 0x64:
        return -ENOTTY
    if nr >= 0x40:
        return virtgpu_ioctl(g, f, nr - 0x40, arg)
    if nr == 0x00:                                  # VERSION {int major, minor, patch; size_t name_len; char *name; size_t date_len; char *date; size_t desc_len; char *desc}
        let b = rd(g, arg, 64)
        if b == nil:
            return -EFAULT
        let o = copy_bytes(b, 64)
        put32(o, 0, 0)
        put32(o, 4, 1)
        put32(o, 8, 0)
        put64(o, 16, dri_version_str(g, b, 16, "virtio_gpu"))
        put64(o, 32, dri_version_str(g, b, 32, "0"))
        put64(o, 48, dri_version_str(g, b, 48, "virtio-gpu"))
        return wr(g, arg, sslcore.concat([o]))
    if nr == 0x0c:                                  # GET_CAP {capability, value}
        let b = rd(g, arg, 16)
        let cap = u64(b, 0)
        let v = 0
        if cap == 1:
            v = 1                                   # DUMB_BUFFER
        elif cap == 2:
            v = 1                                   # VBLANK_HIGH_CRTC
        elif cap == 3:
            v = 24                                  # PREFERRED_DEPTH
        elif cap == 5:
            v = 3                                   # PRIME: import and export (without it Mesa's GBM refuses to make GPU buffers)
        elif cap == 6:
            v = 1                                   # TIMESTAMP_MONOTONIC
        elif cap == 8 or cap == 9:
            v = 64                                  # CURSOR_WIDTH / HEIGHT
        elif cap == 0x12:
            v = 1                                   # CRTC_IN_VBLANK_EVENT
        let o = copy_bytes(b, 16)
        put64(o, 8, v)
        return wr(g, arg, sslcore.concat([o]))
    if nr == 0x0d or nr == 0x07:                    # SET_CLIENT_CAP, SET_VERSION: accepted
        return 0
    if nr == 0x09:                                  # GEM_CLOSE {handle, pad}
        let b = rd(g, arg, 8)
        let h = u32(b, 0)
        let bo = f.bos[h]
        if bo == nil:
            return -ENOENT
        f.bos[h] = nil
        if f.ctx != 0 and bo["shared"] != true:
            gpu_call("gfree\t" .. to_string(f.ctx) .. "\t" .. to_string(bo.res))
        return 0
    if nr == 0x1e or nr == 0x11 or nr == 0x12:      # GET_MAGIC, AUTH_MAGIC, ... : a render node has no master
        return 0
    if nr == 0x2d:                                  # PRIME_HANDLE_TO_FD {handle, flags, fd}: a descriptor for the buffer (it can travel in SCM_RIGHTS; mmap() on it shows the same pages)
        let b = rd(g, arg, 12)
        let bo = f.bos[u32(b, 0)]
        if bo == nil:
            return -ENOENT
        bo["shared"] = true
        let fd = g.alloc_fd({kind: "dmabuf", bo: bo})
        let o = copy_bytes(b, 12)
        put32(o, 8, fd)
        let r = wr(g, arg, sslcore.concat([o]))
        return r if r < 0 else 0
    if nr == 0x2e:                                  # PRIME_FD_TO_HANDLE {handle, flags, fd}
        let b = rd(g, arg, 12)
        let d = g.fds[u32(b, 8)]
        if d == nil or d.kind != "dmabuf":
            return -EBADF
        let h = f.next_h
        f.next_h += 1
        f.bos[h] = d.bo
        let o = copy_bytes(b, 12)
        put32(o, 0, h)
        let r = wr(g, arg, sslcore.concat([o]))
        return r if r < 0 else 0
    return -ENOTTY

# DRM_COMMAND_BASE + n (include/uapi/drm/virtgpu_drm.h)
func virtgpu_ioctl(g, f, n, arg):
    if n == 0x03:                                   # GETPARAM {param, value*}
        let b = rd(g, arg, 16)
        let param = u64(b, 0)
        let v = 0
        if param == 1:
            v = 1                                   # 3D_FEATURES
        elif param == 2:
            v = 1                                   # CAPSET_QUERY_FIX
        elif param == 6:
            v = 1                                   # CONTEXT_INIT
        elif param == 7:
            v = 6                                   # SUPPORTED_CAPSET_IDs: capsets 1 and 2
        elif param >= 3 and param <= 8:
            v = 0
        else:
            return -EINVAL
        let o = []
        for i in range(8):
            o.append(0)
        put64(o, 0, v)
        return wr(g, u64(b, 8), sslcore.concat([o]))
    if n == 0x09:                                   # GET_CAPS {id, ver, addr, size, pad}
        let b = rd(g, arg, 24)
        let r = gpu_call("gcaps\t" .. to_string(u32(b, 0)) .. "\t" .. to_string(u32(b, 4)))
        if r == nil or r[0] != "ok":
            return -EINVAL
        let seg = ipc.shm_open(to_int(r[1]))
        let data = ipc.shm_bytes(seg[0], 0, imin(to_int(r[2]), u32(b, 16)))
        ipc.shm_close(seg[0])
        return wr(g, u64(b, 8), data)
    if n == 0x0b:                                   # CONTEXT_INIT
        return 0 if dri_ctx(f) != 0 else -ENODEV
    if n == 0x04:                                   # RESOURCE_CREATE: 14 u32 {target, format, bind, width, height, depth, array_size, last_level, nr_samples, flags, bo_handle, res_handle, size, stride}
        let b = rd(g, arg, 56)
        if b == nil:
            return -EFAULT
        let ctx = dri_ctx(f)
        if ctx == 0:
            return -ENODEV
        let size = u32(b, 48)
        if size == 0:
            size = u32(b, 12) * u32(b, 16) * 4
        if size == 0 or size > (256 << 20):
            return -EINVAL
        let r = gpu_call("gres\t" .. to_string(ctx) .. "\t" .. to_string(u32(b, 0)) .. "\t" .. to_string(u32(b, 4)) .. "\t" .. to_string(u32(b, 8)) .. "\t" .. to_string(u32(b, 12)) .. "\t" .. to_string(u32(b, 16)) .. "\t" .. to_string(u32(b, 20)) .. "\t" .. to_string(u32(b, 24)) .. "\t" .. to_string(u32(b, 28)) .. "\t" .. to_string(u32(b, 32)) .. "\t" .. to_string(u32(b, 36)) .. "\t" .. to_string(size))
        if r == nil or r[0] != "ok":
            return -ENOMEM
        let h = f.next_h
        f.next_h += 1
        f.bos[h] = {res: to_int(r[1]), seg: to_int(r[2]), bytes: to_int(r[3]), size: size, ctx: ctx, w: u32(b, 12), h: u32(b, 16), d: imax(u32(b, 20), 1), stride: u32(b, 52)}
        let o = copy_bytes(b, 56)
        put32(o, 40, h)
        put32(o, 44, to_int(r[1]))
        put32(o, 48, size)
        return wr(g, arg, sslcore.concat([o]))
    if n == 0x05:                                   # RESOURCE_INFO {bo_handle, res_handle, size, blob_mem}
        let b = rd(g, arg, 16)
        let bo = f.bos[u32(b, 0)]
        if bo == nil:
            return -ENOENT
        let o = copy_bytes(b, 16)
        put32(o, 4, bo.res)
        put32(o, 8, bo.size)
        return wr(g, arg, sslcore.concat([o]))
    if n == 0x01:                                   # MAP {offset, handle, pad}: the offset to give mmap() on this file
        let b = rd(g, arg, 16)
        let h = u32(b, 8)
        if f.bos[h] == nil:
            return -ENOENT
        let o = copy_bytes(b, 16)
        put64(o, 0, h << 32)
        return wr(g, arg, sslcore.concat([o]))
    if n == 0x02:                                   # EXECBUFFER {flags, size, command, bo_handles, num_bo_handles, fence_fd, ...}
        let b = rd(g, arg, 40)
        let size = u32(b, 4)
        let ctx = dri_ctx(f)
        if ctx == 0:
            return -ENODEV
        if size == 0:
            return 0
        if (size & 3) != 0:
            return -EINVAL
        let cmds = rd(g, u64(b, 8), size)
        if cmds == nil:
            return -EFAULT
        if gpu_scratch == nil:
            gpu_scratch = ipc.shm_create(131072)
        # a stream bigger than the scratch segment is cut at command boundaries (each command header's high 16 bits = length in dwords)
        let pos = 0
        while pos < size:
            let end = pos
            while end < size:
                let len = (u32(cmds, end) >> 16) + 1
                if len * 4 > 120000 or end + len * 4 > size:
                    return -EINVAL
                if end + len * 4 - pos > 120000:
                    break
                end = end + len * 4
            if end == pos:
                return -EINVAL
            ipc.shm_put(gpu_scratch[1], 0, cmds.slice(pos, end) if (pos > 0 or end < size) else cmds)
            let r = gpu_call("gexec\t" .. to_string(ctx) .. "\t" .. to_string(gpu_scratch[0]) .. "\t" .. to_string(end - pos))
            if r == nil or r[0] != "ok":
                return -EIO
            pos = end
        if (u32(b, 0) & 2) != 0:                    # FENCE_FD_OUT: the commands are done when we answer, so the fence is a descriptor that is readable at once (Mesa polls it)
            let fd = g.alloc_fd({kind: "eventfd", count: 1, sem: false})
            let o = copy_bytes(b, 40)
            put32(o, 28, fd)
            wr(g, arg, sslcore.concat([o]))
        return 0
    if n == 0x06 or n == 0x07:                      # TRANSFER_FROM_HOST / TO_HOST {bo_handle, pad, box{x,y,z,w,h,d}, level, offset, stride, layer_stride}
        let b = rd(g, arg, 44)
        let bo = f.bos[u32(b, 0)]
        if bo == nil or f.ctx == 0:
            return -ENOENT
        let r = gpu_call("gxfer\t" .. to_string(f.ctx) .. "\t" .. to_string(bo.res) .. "\t" .. ("1" if n == 0x07 else "0") .. "\t" .. to_string(u32(b, 4)) .. "\t" .. to_string(u32(b, 8)) .. "\t" .. to_string(u32(b, 12)) .. "\t" .. to_string(u32(b, 16)) .. "\t" .. to_string(u32(b, 20)) .. "\t" .. to_string(u32(b, 24)) .. "\t" .. to_string(u32(b, 28)) .. "\t" .. to_string(u32(b, 36)) .. "\t" .. to_string(u32(b, 40)) .. "\t" .. to_string(u32(b, 32)))
        return 0 if r != nil and r[0] == "ok" else -EIO
    if n == 0x08:                                   # WAIT {handle, flags}: gpud runs command buffers without waiting for the host; this waits for it
        let b = rd(g, arg, 8)
        if f.bos[u32(b, 0)] == nil:
            return -ENOENT
        let r = gpu_call("gsync")
        return 0 if r != nil and r[0] == "ok" else -EIO
    return -ENOTTY

func sys_ioctl(g, a):
    let f = g.fds[a[0]]
    if f == nil:
        return -EBADF
    if f.kind == "dri":
        return dri_ioctl(g, f, a)
    if f.kind == "dmabuf":
        return dmabuf_ioctl(g, f, a)
    if f.kind == "ptm" or f.kind == "pts":
        return pty_ioctl(g, f, a)
    return -ENOTTY

# memory
func sys_brk(g, a):
    let want = a[0]
    if want == 0 or want < g.brk - (256 << 20) or want > g.brk + (256 << 20):
        return g.brk
    let top = align_up(want)
    if top > g.brk_end:
        if lx.map(g.pid, g.brk_end, top - g.brk_end, 3) != 0:
            return g.brk
        g.brk_end = top
        vm_remove(g, g.heap_start & ~4095, g.brk_end)
        vm_add(g, g.heap_start & ~4095, g.brk_end, 6, "[heap]")
    elif top < g.brk_end and want >= g.brk - (256 << 20) and want >= g.heap_start:
        # the pages above the new break go, as in Linux: a program that grows the heap again gets ZERO pages. (This used to keep them: glibc's calloc does not clear
        # memory it has just taken from the heap because it knows that it is zero, so a calloc'd array after trim + grow held what an old object had left in it.)
        lx.unmap(g.pid, top, g.brk_end - top)
        vm_remove(g, top, g.brk_end)
        g.brk_end = top
    g.brk = want
    return g.brk

# a failed call of a memory-related system call, in the log (verbose runs)
func logged(name, g, a, r):
    if verbose and type(r) == "int" and r < 0 and r > -4096:
        log("pid " .. to_string(g.pid) .. " " .. name .. "(" .. to_string(a[0]) .. ", " .. to_string(a[1]) .. ", " .. to_string(a[2]) .. ", " .. to_string(a[3]) .. ", " .. to_string(a[4]) .. ") = " .. to_string(r))
    return r

# the first sockets and connections of the programs in the logs of verbose runs
let net_logged = 0
func connect_logged(g, a, r):
    if verbose and net_logged < 200 and r != -115:
        net_logged += 1
        let d = read_sockaddr(g, a[1], a[2])
        log("connect pid " .. to_string(g.pid) .. " fd " .. to_string(a[0]) .. " to " .. (to_string(d) if d != nil else "?") .. " = " .. to_string(r))
    return r

func socket_logged(g, a, r):
    if verbose and net_logged < 200:
        net_logged += 1
        log("socket pid " .. to_string(g.pid) .. " domain " .. to_string(a[0]) .. " type " .. to_string(a[1]) .. " = " .. to_string(r))
    return r

func seals_logged(g, a, r):
    if verbose and a[1] >= 1033:
        log("fcntl pid " .. to_string(g.pid) .. " fd " .. to_string(a[0]) .. " cmd " .. to_string(a[1]) .. " arg " .. to_string(a[2]) .. " = " .. to_string(r))
    return logged("fcntl", g, a, r)

# time spent on things that are not system calls, in the profile of the verbose "beat" runs (9001 = a lazy file page fill, 9002 = a fault)
func prof_add(nr, ms):
    let pr = prof[nr]
    if pr == nil:
        pr = [0, 0]
        prof[nr] = pr
    pr[0] += 1
    pr[1] += ms

# system calls that cannot make another thread's blocked call ready: the waiters are not looked at again after them
let QUIET = {9: true, 10: true, 11: true, 25: true, 5: true, 4: true, 6: true, 262: true, 332: true, 8: true, 21: true, 12: true, 28: true, 228: true, 14: true, 13: true, 131: true,
             157: true, 273: true, 218: true, 186: true, 158: true, 17: true, 217: true, 257: true, 89: true, 267: true, 318: true, 24: true, 79: true, 63: true, 302: true, 97: true, 99: true,
             27: true, 39: true, 110: true, 102: true, 104: true, 107: true, 108: true, 35: true, 230: true, 273: true}
let quiet_call = false          # set by a futex wait: nothing else changes

func sys_mmap(g, a):
    let addr = a[0]
    let length = a[1]
    let prot = a[2]
    let flags = a[3]
    let fd = a[4]
    let off = a[5]
    if length <= 0:
        return -EINVAL
    let n = align_up(length)
    let fixed = (flags & 0x10) != 0
    if fixed:
        if (addr & 4095) != 0 or addr < USER_BASE:
            return -EINVAL
    else:
        addr = g.mmap_next
        if not vm_free(g, addr, addr + n):         # something is already there (the loader, an earlier fixed mapping): go above everything
            addr = align_up(vmr.top(g.vm, addr, STACK_TOP - STACK_SIZE)) + 4096
        g.mmap_next = addr + n + 4096
    let f = nil
    if (flags & 0x20) == 0:
        f = g.fds[i32(fd)]
        if f != nil and f.kind == "dri":
            let bo = f.bos[off >> 32]                  # the offset DRM_IOCTL_VIRTGPU_MAP gave: handle << 32
            if bo == nil or n > bo.bytes:
                return -EINVAL
            lx.unmap(g.pid, addr, n)
            if lx.shm_attach(g.pid, addr, bo.seg, 0, n // 4096) < 0:
                return -ENOMEM
            lazy_remove(g, addr, addr + n)
            vm_add(g, addr, addr + n, prot & 7, "/dev/dri/renderD128")
            return addr
        if f != nil and f.kind == "dmabuf":
            if n > f.bo.bytes or (off & 4095) != 0:
                return -EINVAL
            lx.unmap(g.pid, addr, n)
            if lx.shm_attach(g.pid, addr, f.bo.seg, 0, n // 4096) < 0:
                return -ENOMEM
            lazy_remove(g, addr, addr + n)
            vm_add(g, addr, addr + n, prot & 7, "/dmabuf")
            return addr
        if f != nil and f.kind == "uring":
            return uring_map(g, f, addr, n, off, prot)
        if f == nil or f.kind != "file":
            return -EBADF
    if f != nil and f.kind == "file" and (flags & 0x03) == 1 and ((prot & 2) != 0 or sharedfiles[f.path] != nil) and (off & 4095) == 0:
        # shared and writable, or shared and read-only on a file another program writes through a shared mapping: the pages are the file's segment, not a private copy
        let size = 0
        try:
            size = fs.stat(f.path).size
        catch err:
            size = 0
        let e = shared_file(f.path, align_up(imax(size, off + length)))
        lx.unmap(g.pid, addr, n)
        let r = lx.shm_attach(g.pid, addr, e[0], off // 4096, n // 4096)
        if r < 0:
            return -ENOMEM
        lazy_remove(g, addr, addr + n)
        vm_remove(g, addr, addr + n)
        vm_add(g, addr, addr + n, prot & 7, f.path)
        if (prot & 2) == 0:
            lx.protect(g.pid, addr, n, 1)
        return addr
    # KNOWN BUG (why this is 1 MiB and not 64 KiB; with 64 KiB WebKitGTK's cosweb stops for good): a page of a lazy mapping that this server writes before the program
    # has touched it (read() into a library's .data / .bss, a result written by clock_gettime ...) is backed by the kernel with a ZERO page (sched.sp copy_between: ensure), so the
    # rest of the file's page is lost. The fix: wr() fills the lazy pages it is about to write first (the program may not do it: the fault is served by this very process).
    if f != nil and f.kind == "file" and n >= (1 << 20) and (flags & 0x03) != 0:
        # a big file (the JVM's 130 MB class library): pages are read when the program touches them
        if lx.map(g.pid, addr, n, (3 if (prot & 2) != 0 else 1) | 4) != 0:
            return -ENOMEM
        lazy_remove(g, addr, addr + n)          # (what this mapping replaces is no longer filled from an older one)
        vm_add(g, addr, addr + n, prot & 7, f.path)
        g.lazy.append([addr, addr + n, f.path, off, {}, {kind: "file", path: f.path, readable: true, pos: 0}])
        return addr
    if lx.map(g.pid, addr, n, 3 if f != nil else (3 if (prot & 2) != 0 else (1 if (prot & 5) != 0 else 0))) != 0:
        return -ENOMEM
    lazy_remove(g, addr, addr + n)              # a MAP_FIXED over part of a lazy file mapping (a library's data segment): those pages are not lazy any more
    vm_add(g, addr, addr + n, prot & 7, f.path if f != nil and f.kind == "file" else "")
    if f != nil:
        let data = do_read(g, f, length, off)
        if type(data) == "int":
            return data
        if len(data) > 0 and lx.write(g.pid, addr, data) != 0:
            return -EFAULT
        if (prot & 2) == 0:
            lx.protect(g.pid, addr, n, 1)
    return addr

func lazy_remove(g, a, b):
    if len(g.lazy) == 0:
        return 0
    let out = []
    for e in g.lazy:
        if e[1] <= a or e[0] >= b:
            out.append(e)
        elif e[0] >= a and e[1] <= b:
            pass
        elif e[0] >= a:
            e[3] += b - e[0]
            e[0] = b
            out.append(e)
        elif e[1] <= b:
            e[1] = a
            out.append(e)
        else:                                       # a hole in the middle: two pieces of the same mapping
            out.append([e[0], a, e[2], e[3], e[4], e[5]])
            out.append([b, e[1], e[2], e[3] + (b - e[0]), e[4], e[5]])
    g.lazy = out
    return 0

# ---- MAP_SHARED, writable file mappings (the X server's screen in /dev/shm, MIT-SHM images): one kernel segment per file, so every program that maps the file sees the same memory ----

func shared_file(path, bytes):
    let e = sharedfiles[path]
    if e != nil and e[2] >= bytes:
        return e
    let seg = ipc.shm_create(bytes)
    try:
        let st = fs.stat(path)
        if st.size > 0:
            ipc.shm_put(seg[1], 0, fs.read_bytes(path, 0, imin(st.size, seg[2])))
    catch err:
        pass
    e = [seg[0], seg[1], seg[2]]
    sharedfiles[path] = e
    if path.starts_with("/dev/shm/glwin"):                # a game window: the desktop shows it
        let gui = ipc.lookup("gui")
        if gui != nil:
            ipc.send(gui, "glwin\t" .. to_string(seg[0]) .. "\t" .. to_string(seg[2]) .. "\t" .. path)
    return e

# the memory of a shared file mapping back into the file
func shared_writeback(path):
    let e = sharedfiles[path]
    if e == nil:
        return -ENOENT
    try:
        let size = fs.stat(path).size
        fs.write_bytes(path, ipc.shm_bytes(e[1], 0, imin(size, e[2])), 0, false)
        cache_drop(path)                          # (the read caches must not show the file as it was)
        return 0
    catch err:
        return -errno_of(err.kind)

func sys_msync(g, a):
    let r = vm_find(g, a[0])
    if r != nil and sharedfiles[r[3]] != nil and sharedfiles[r[3]][2] <= 262144:      # (a big mapping like the X screen is written back by the heartbeat and at munmap/exit, not at every msync)
        return shared_writeback(r[3])
    return 0

# a first touch of a page of a big file mapping: read the next 64 KB window (pages not filled before) from the file, then let the instruction run again
let zero_page_run = nil
# the fast path of a lazy fill: the file server reads the window straight into the shared buffer (no typed arrays: fsd copies from the DMA buffer once) and the kernel copies it from there
# into the program; false when it cannot (small / inline files, holes, a block-unaligned window): the usual way then
func lazy_fill_fast(g, e, lo, hi):
    let f = e[5]
    if f.kind != "file" or fs == nil:
        return false
    let at = e[3] + (lo - e[0])
    if (at % 4096) != 0:
        return false
    try:
        if f.cgen != fs.gen or f.csize == nil:
            let st = fs.stat(f.path)
            f.csize = st.size
            f.cmtime = st.mtime
            f.cgen = fs.gen
        let want = imin(hi - lo, f.csize - at)
        let got = 0
        if want > 0:
            got = fs.read_into(f.path, at, want)
            if got < 0:
                return false
        let va = fs.buffer_va()
        let t_wr = psys.ms()
        let a2 = lo
        while a2 < hi:
            if e[4][a2 >> 12] != nil:
                a2 += 4096
                continue
            let run_end = a2
            while run_end < hi and e[4][run_end >> 12] == nil:
                run_end += 4096
            let src = a2 - lo
            let n = run_end - a2
            let have = imax(0, imin(n, got - src))
            if have > 0:
                lx.write_va(g.pid, a2, va + src, have)
            if have < n:                                  # past the end of the file: zeros
                if zero_page_run == nil:
                    zero_page_run = typed.u8(262144)
                lx.write(g.pid, a2 + have, zero_page_run.slice(0, n - have))
            let mk = a2
            while mk < run_end:
                e[4][mk >> 12] = true
                mk += 4096
            a2 = run_end
        prof_add(9006, psys.ms() - t_wr)
        return true
    catch err:
        return false

const LAZY_WINDOW = 262144       # a first touch of a page of a big file mapping reads this much (aligned)
const LAZY_MASK = 262143

func serve_lazy(g, tid, q):
    let addr = to_int(q[1])
    let pg = addr & ~4095
    for e in g.lazy:
        if pg >= e[0] and pg < e[1]:
            let hi = imin(e[1], (pg & ~LAZY_MASK) + LAZY_WINDOW)
            let lo = imax(pg & ~LAZY_MASK, e[0])
            while lo < hi and e[4][lo >> 12] != nil and lo != pg:
                lo += 4096
            let t_rd = psys.ms()
            if lazy_fill_fast(g, e, lo, hi):
                prof_add(9005, psys.ms() - t_rd)
                lx.resume(tid)
                return nil
            let data = do_read(g, e[5], hi - lo, e[3] + (lo - e[0]))
            prof_add(9005, psys.ms() - t_rd)
            if type(data) == "int":
                data = sslcore.concat([[]])
            let b = data
            if len(b) < hi - lo:
                let z = []
                for i in range(hi - lo - len(b)):
                    z.append(0)
                b = sslcore.concat([data, sslcore.concat([z])])
            # the pages not filled before, as runs: one write for each run (not one for each page)
            let t_wr = psys.ms()
            let a2 = lo
            while a2 < hi:
                if e[4][a2 >> 12] != nil:
                    a2 += 4096
                    continue
                let run_end = a2
                while run_end < hi and e[4][run_end >> 12] == nil:
                    e[4][run_end >> 12] = true
                    run_end += 4096
                lx.write(g.pid, a2, b.slice(a2 - lo, run_end - lo))
                a2 = run_end
            prof_add(9006, psys.ms() - t_wr)
            lx.resume(tid)
            return nil
    serve_fault(g, tid, ["F", "14", to_string(addr), "4"])

func sys_munmap(g, a):
    if (a[0] & 4095) != 0:
        return -EINVAL
    lx.unmap(g.pid, a[0], a[1])
    vm_remove(g, a[0], a[0] + align_up(a[1]))
    lazy_remove(g, a[0], a[0] + align_up(a[1]))
    return 0

func sys_mprotect(g, a):
    lx.protect(g.pid, a[0] & ~4095, a[1], a[2])
    vm_protect(g, a[0] & ~4095, (a[0] & ~4095) + align_up(a[1]), a[2] & 7)
    return 0

# is [a, b) free of mappings?
func vm_free(g, a, b):
    return vmr.free(g.vm, a, b)

func vm_find(g, addr):
    return vmr.find(g.vm, addr)

func sys_mremap(g, a):
    let old = a[0]
    let oldlen = align_up(a[1])
    let newlen = align_up(a[2])
    let r = vm_find(g, old)
    if r == nil or (old & 4095) != 0:
        return -EFAULT                   # (musl's pthread_getattr_np probes the stack with this: unmapped must be EFAULT)
    if newlen == 0:
        return -EINVAL
    if newlen <= oldlen:
        if newlen < oldlen:
            lx.unmap(g.pid, old + newlen, oldlen - newlen)
            vm_remove(g, old + newlen, old + oldlen)
        return old
    # grow in place when the pages after it are free
    if vm_free(g, old + oldlen, old + newlen):
        if lx.map(g.pid, old + oldlen, newlen - oldlen, 3) != 0:
            return -ENOMEM
        vm_add(g, old + oldlen, old + newlen, r[2], r[3])
        return old
    if (a[3] & 1) == 0:
        return -ENOMEM
    let na = g.mmap_next
    g.mmap_next += newlen + 4096
    if lx.map(g.pid, na, newlen, 3) != 0:
        return -ENOMEM
    let data = lx.read(g.pid, old, oldlen)
    if data == nil or lx.write(g.pid, na, data) != 0:
        return -EFAULT
    lx.unmap(g.pid, old, oldlen)
    vm_remove(g, old, old + oldlen)
    vm_add(g, na, na + newlen, r[2], r[3])
    return na

# process, time, misc
func sys_exit(g, a):
    finish(g, a[0] & 255, (a[0] & 255) << 8)
    return nil

# the program is gone: free its descriptors, tell its parent (or whoever started it)
func finish(g, code, status):
    lx.kill(g.pid, code)
    ended(g, status)

func ended(g, status):
    if verbose:
        log("pid " .. to_string(g.pid) .. " ended at " .. to_string(psys.ms()) .. " after " .. to_string(g.calls) .. " calls")
    guests[g.pid] = nil
    shm_exit(g.pid)
    sem_exit(g.pid)
    for t in keys(g.tids):
        if t != g.pid:
            lx.kill(t, 0)
        tmap[t] = nil
        clear_tids[t] = nil
    lx.kill(g.pid, 0)
    g.tids = {}
    vmr.drop(g.vm)
    g.vm = 0                                       # (a handle is reused: a stale use must fail, not reach another program's map)
    release_fds(g)
    for c in g.children:
        let ch = guests[c]
        if ch != nil:
            ch.parent = 0
    alarms[g.pid] = nil
    for tk in keys(ptimers):
        if ptimers[tk].pid == g.pid:
            ptimers[tk] = nil
    ptseq[g.pid] = nil
    let par = guests[g.parent] if g.parent != 0 else nil
    if par != nil:
        if par.waiting != nil and (par.waiting[0] == -1 or par.waiting[0] == g.pid):
            # (a parent blocked in wait4 gets the child, and a SIGCHLD handler runs when that call returns)
            let h17 = par.sigs[17]
            if h17 != nil and h17[0] > 1:
                par.pend = par.pend | sigbit(17)
        else:
            post_signal(par, 0, 17, nil)
        if par.waiting != nil and (par.waiting[0] == -1 or par.waiting[0] == g.pid):
            let w = par.waiting
            par.waiting = nil
            par.children[g.pid] = nil
            if w[1] != 0:
                let sb = []
                for i in range(4):
                    sb.append((status >> (8 * i)) & 255)
                wr(par, w[1], sslcore.concat([sb]))
            reply(w[3], g.pid)
        else:
            par.zombies[g.pid] = status
    if g.client != 0:
        ipc.send(g.client, "exit\t" .. to_string(g.pid) .. "\t" .. to_string(status >> 8 if status > 255 else status))

# ---- pipes ----
func new_pipe():
    return {data: nil, size: 0, doff: 0, readers: 1, writers: 1, rwait: []}

func pipe_wake(p):
    # serve the readers that are waiting
    while len(p.rwait) > 0:
        let w = p.rwait[0]
        if p.size == 0 and p.writers > 0:
            return nil
        p.rwait.remove_at(0)
        let n = imin(w[2], p.size)
        let chunk = sslcore.concat([])
        if n > 0:
            chunk = pipe_take(p, n)
        let r = wr(w[0], w[1], chunk) if n > 0 else 0
        reply(w[3], r if r < 0 else n)

func cancel_pipe_wait(p, tid):
    let keep = []
    for w in p.rwait:
        if w[3] != tid:
            keep.append(w)
    p.rwait = keep

func pipe_take(p, n):
    let out = sock_take(p, n)      # (p.data / p.size like a socket's: only the chunks the read reaches are touched)
    touch(p)
    return out

func sys_pipe(g, a):
    let p = new_pipe()
    p.data = []
    let nb = (a[1] & 0o4000) != 0           # pipe2 flags
    let r = g.alloc_fd({kind: "pipe", pipe: p, end: "r", nonblock: nb})
    let w = g.alloc_fd({kind: "pipe", pipe: p, end: "w", nonblock: nb})
    let b = []
    for i in range(8):
        b.append(0)
    put32(b, 0, r)
    put32(b, 4, w)
    if (a[1] & 0o2000000) != 0:
        g.cx[r] = true
        g.cx[w] = true
    return wr(g, a[0], sslcore.concat([b]))

# ---- pseudo terminals ----
# /dev/ptmx makes a pair: the master (a terminal emulator holds it) and the slave /dev/pts/N (the program's stdin / stdout / stderr). What the master writes goes through the line
# discipline (ICRNL, ISIG: ^C -> SIGINT, ECHO, ICANON line editing with ^H / ^U / ^D) into the slave's input; what the slave writes goes out through ONLCR to the master's input.
const PTY_MAX = 16
const TIOCGPTN_ = 0x80045430

const IFL_ICRNL = 0x100
const IFL_INLCR = 0x40
const IFL_IGNCR = 0x80
const OFL_OPOST = 1
const OFL_ONLCR = 4
const LFL_ISIG = 1
const LFL_ICANON = 2
const LFL_ECHO = 8
const LFL_ECHOE = 0x10
const LFL_ECHOK = 0x20
const LFL_ECHOCTL = 0x200
const CC_VINTR = 0
const CC_VQUIT = 1
const CC_VERASE = 2
const CC_VKILL = 3
const CC_VEOF = 4
const CC_VTIME = 5
const CC_VMIN = 6

func pty_new():
    for n in range(PTY_MAX):
        if ptys[n] == nil:
            let cc = []
            for i in range(19):
                cc.append(0)
            cc[CC_VINTR] = 3
            cc[CC_VQUIT] = 28
            cc[CC_VERASE] = 127
            cc[CC_VKILL] = 21
            cc[CC_VEOF] = 4
            cc[CC_VMIN] = 1
            cc[8] = 17
            cc[9] = 19
            cc[10] = 26
            cc[12] = 18
            cc[13] = 15
            cc[14] = 23
            cc[15] = 22
            let tin = new_pipe()
            tin.data = []
            tin.doff = 0
            let tout = new_pipe()
            tout.data = []
            tout.doff = 0
            tout.writers = 0
            let pty = {n: n, iflag: 0x500, oflag: 5, cflag: 0xbf, lflag: 0x8a3b, cc: cc, rows: 24, cols: 80, locked: true, line: [], to_slave: tin, to_master: tout,
                       slaves: 0, slave_ever: false, master: true, eof_pending: false, pgrp: 0, ctty: {}, sub: 0, mfd: nil}
            ptys[n] = pty
            return pty
    return nil

# bytes onto a pipe (the master's input or the slave's) and serve the readers that wait
func pty_put(pty, which, bytes):
    if len(bytes) == 0:
        return nil
    if which == "m" and pty.sub != 0:
        ipc.send(pty.sub, "pty_out\t" .. to_string(pty.n) .. "\t" .. sslcore.hex(sslcore.concat([bytes])))
        return nil
    let p = pty.to_master if which == "m" else pty.to_slave
    p.data.append(sslcore.concat([bytes]))
    p.size += len(bytes)
    p.seq = (p.seq ?? 0) + 1
    touch(p)
    if which == "m":
        pipe_wake(p)
    else:
        pts_wake(pty)

# the processes that hold the slave: ^C and window changes go to them all (no job control: there is no foreground group)
func pty_signal(pty, sig):
    for pid in keys(guests):
        let g = guests[pid]
        if g == nil:
            continue
        let holds = false
        for fd in g.fds:
            let f = g.fds[fd]
            if f != nil and f.kind == "pts" and f.pty == pty:
                holds = true
        if holds:
            post_signal(g, 0, sig, nil)

# the master went away: SIGHUP to the programs that made this their controlling terminal (TIOCSCTTY), not to everyone that happens to hold the slave
func pty_hup(pty):
    for pid in keys(pty.ctty):
        let g = guests[pid]
        if g != nil:
            post_signal(g, 0, 1, nil)

# what the slave reads: in canonical mode up to and including the first newline (the line discipline only puts whole lines there)
func pts_take(pty, n):
    let p = pty.to_slave
    let all = sslcore.concat(p.data).slice(p.doff ?? 0)
    p.doff = 0
    let m = imin(n, len(all))
    if (pty.lflag & LFL_ICANON) != 0:
        for i in range(m):
            if all[i] == 10:
                m = i + 1
                break
    let out = all.slice(0, m)
    let rest = all.slice(m)
    p.data = [rest] if len(rest) > 0 else []
    p.size = len(rest)
    return out

func pts_has_data(pty):
    return pty.to_slave.size > 0 or pty.eof_pending or not pty.master

func pts_wake(pty):
    let p = pty.to_slave
    while len(p.rwait) > 0 and pts_has_data(pty):
        let w = p.rwait[0]
        p.rwait.remove_at(0)
        let chunk = sslcore.concat([[]])
        if p.size > 0:
            chunk = pts_take(pty, w[2])
        elif pty.eof_pending:
            pty.eof_pending = false
        let r = wr(w[0], w[1], chunk) if len(chunk) > 0 else 0
        reply(w[3], r if r < 0 else len(chunk))

# echo of an input byte to the master (output processing applies: NL becomes CR NL)
func pty_echo(pty, bytes):
    if (pty.lflag & LFL_ECHO) == 0:
        return nil
    let out = []
    for b in bytes:
        if b == 10:
            out.append(13)
            out.append(10)
        elif b < 32 and b != 9 and (pty.lflag & LFL_ECHOCTL) != 0:
            out.append(94)
            out.append(b + 64)
        else:
            out.append(b)
    pty_put(pty, "m", out)

# one byte written to the master: the input side of the line discipline
func pty_input_byte(pty, b):
    if b == 13:
        if (pty.iflag & IFL_IGNCR) != 0:
            return nil
        if (pty.iflag & IFL_ICRNL) != 0:
            b = 10
    elif b == 10 and (pty.iflag & IFL_INLCR) != 0:
        b = 13
    if (pty.lflag & LFL_ISIG) != 0:
        if b == pty.cc[CC_VINTR]:
            pty_echo(pty, [b])
            pty.line = []
            pty_signal(pty, 2)
            return nil
        if b == pty.cc[CC_VQUIT]:
            pty_echo(pty, [b])
            pty.line = []
            pty_signal(pty, 3)
            return nil
    if (pty.lflag & LFL_ICANON) == 0:
        pty_echo(pty, [b])
        pty_put(pty, "s", [b])
        return nil
    if b == pty.cc[CC_VERASE] or b == 8:
        if len(pty.line) > 0:
            pty.line.pop()
            if (pty.lflag & LFL_ECHOE) != 0 and (pty.lflag & LFL_ECHO) != 0:
                pty_put(pty, "m", [8, 32, 8])
        return nil
    if b == pty.cc[CC_VKILL]:
        if (pty.lflag & LFL_ECHOK) != 0 and (pty.lflag & LFL_ECHO) != 0:
            for i in range(len(pty.line)):
                pty_put(pty, "m", [8, 32, 8])
        pty.line = []
        return nil
    if b == pty.cc[CC_VEOF]:
        if len(pty.line) == 0:
            pty.eof_pending = true
            pts_wake(pty)
        else:
            let l = pty.line
            pty.line = []
            pty_put(pty, "s", l)
        return nil
    pty_echo(pty, [b])
    pty.line.append(b)
    if b == 10:
        let l = pty.line
        pty.line = []
        pty_put(pty, "s", l)
    elif len(pty.line) > 4095:
        pty.line.pop()

func ptm_write(g, f, b):
    let pty = f.pty
    if pty.slaves == 0 and pty.slave_ever:
        return -5
    for i in range(len(b)):
        pty_input_byte(pty, b[i])
    return len(b)

func pts_write(g, f, b):
    let pty = f.pty
    if not pty.master:
        return -5
    if (pty.oflag & OFL_OPOST) != 0 and (pty.oflag & OFL_ONLCR) != 0:
        let out = []
        for i in range(len(b)):
            if b[i] == 10:
                out.append(13)
            out.append(b[i])
        pty_put(pty, "m", out)
    else:
        pty_put(pty, "m", b)
    return len(b)

# read(): the master reads what the slave wrote (and the echo), the slave reads what the master sent through the line discipline
func pty_read(g, f, a):
    let pty = f.pty
    let n = a[2]
    if f.kind == "ptm":
        let p = pty.to_master
        if p.size == 0:
            if pty.slaves == 0 and pty.slave_ever:
                return -5
            if f.nonblock:
                return -11
            p.rwait.append([g, a[1], n, cur_tid])
            let tid = cur_tid
            blocked[tid] = () => cancel_pipe_wait(p, tid)
            return nil
        let chunk = pipe_take(p, imin(n, p.size))
        let e = wr(g, a[1], chunk)
        return e if e < 0 else len(chunk)
    let p = pty.to_slave
    if p.size == 0:
        if pty.eof_pending:
            pty.eof_pending = false
            return 0
        if not pty.master:
            return 0
        if (pty.lflag & LFL_ICANON) == 0 and pty.cc[CC_VMIN] == 0:
            return 0
        if f.nonblock:
            return -11
        p.rwait.append([g, a[1], n, cur_tid])
        let tid2 = cur_tid
        blocked[tid2] = () => cancel_pipe_wait(p, tid2)
        return nil
    let chunk2 = pts_take(pty, n)
    let e2 = wr(g, a[1], chunk2)
    return e2 if e2 < 0 else len(chunk2)

func pty_open_master(g, flags):
    let pty = pty_new()
    if pty == nil:
        return -ENOMEM
    return g.alloc_fd({kind: "ptm", pty: pty, nonblock: (flags & 0o4000) != 0})

func pty_open_slave(g, n, flags):
    let pty = ptys[n]
    if pty == nil or pty.locked or not pty.master:
        return -ENOENT
    pty.slaves += 1
    pty.slave_ever = true
    pty.to_master.writers = 1
    return g.alloc_fd({kind: "pts", pty: pty, nonblock: (flags & 0o4000) != 0})

# the last reference to an end is gone
func pty_closed(f):
    let pty = f.pty
    if f.kind == "ptm":
        pty.master = false
        pts_wake(pty)                         # the slave's readers see the hang-up
        pty_hup(pty)
    else:
        pty.slaves -= 1
        if pty.slaves == 0:
            pty.to_master.writers = 0
            pipe_wake(pty.to_master)
            if pty.sub != 0:
                ipc.send(pty.sub, "pty_hup\t" .. to_string(pty.n))
    if not pty.master and pty.slaves == 0:
        ptys[pty.n] = nil

func termios_bytes(pty):
    let b = []
    for i in range(36):
        b.append(0)
    put32(b, 0, pty.iflag)
    put32(b, 4, pty.oflag)
    put32(b, 8, pty.cflag)
    put32(b, 12, pty.lflag)
    for i in range(19):
        b[17 + i] = pty.cc[i]
    return sslcore.concat([b])

func pty_ioctl(g, f, a):
    let pty = f.pty
    let cmd = a[1]
    let arg = a[2]
    if cmd == 0x5401:                                   # TCGETS
        return wr(g, arg, termios_bytes(pty))
    if cmd == 0x5402 or cmd == 0x5403 or cmd == 0x5404:  # TCSETS, TCSETSW, TCSETSF
        let t = rd(g, arg, 36)
        if t == nil:
            return -EFAULT
        let was_canon = (pty.lflag & LFL_ICANON) != 0
        pty.iflag = u32(t, 0)
        pty.oflag = u32(t, 4)
        pty.cflag = u32(t, 8)
        pty.lflag = u32(t, 12)
        for i in range(19):
            pty.cc[i] = t[17 + i]
        if was_canon and (pty.lflag & LFL_ICANON) == 0 and len(pty.line) > 0:
            let l = pty.line
            pty.line = []
            pty_put(pty, "s", l)                          # leaving line mode: what was typed so far is there to read
        if cmd == 0x5404:
            pty.to_slave.data = []
            pty.to_slave.doff = 0
            pty.to_slave.size = 0
        pts_wake(pty)
        return 0
    if cmd == 0x5413:                                   # TIOCGWINSZ
        let b = []
        for i in range(8):
            b.append(0)
        put16(b, 0, pty.rows)
        put16(b, 2, pty.cols)
        return wr(g, arg, sslcore.concat([b]))
    if cmd == 0x5414:                                   # TIOCSWINSZ
        let w = rd(g, arg, 8)
        if w == nil:
            return -EFAULT
        let changed = u16(w, 0) != pty.rows or u16(w, 2) != pty.cols
        pty.rows = u16(w, 0)
        pty.cols = u16(w, 2)
        if changed:
            pty_signal(pty, 28)                           # SIGWINCH
        return 0
    if cmd == TIOCGPTN_ and f.kind == "ptm":
        let b = []
        for i in range(4):
            b.append(0)
        put32(b, 0, pty.n)
        return wr(g, arg, sslcore.concat([b]))
    if cmd == 0x40045431 and f.kind == "ptm":           # TIOCSPTLCK
        let v = rd(g, arg, 4)
        if v == nil:
            return -EFAULT
        pty.locked = u32(v, 0) != 0
        return 0
    if cmd == 0x540F or cmd == 0x5429:                  # TIOCGPGRP, TIOCGSID
        let b = []
        for i in range(4):
            b.append(0)
        put32(b, 0, g.pid)
        return wr(g, arg, sslcore.concat([b]))
    if cmd == 0x540E:                                   # TIOCSCTTY: this terminal is the program's controlling terminal (it gets SIGHUP when the master goes)
        pty.ctty[g.pid] = true
        return 0
    if cmd == 0x5422:                                   # TIOCNOTTY
        pty.ctty[g.pid] = nil
        return 0
    if cmd == 0x5410 or cmd == 0x540C or cmd == 0x540D:   # TIOCSPGRP, TIOCEXCL, TIOCNXCL
        return 0
    if cmd == 0x541B:                                   # FIONREAD
        let b = []
        for i in range(4):
            b.append(0)
        put32(b, 0, pty.to_master.size if f.kind == "ptm" else pty.to_slave.size)
        return wr(g, arg, sslcore.concat([b]))
    if cmd == 0x540B:                                   # TCFLSH
        if arg == 0 or arg == 2:
            let p = pty.to_master if f.kind == "ptm" else pty.to_slave
            p.data = []
            p.doff = 0
            p.size = 0
        return 0
    return -ENOTTY

# ---- processes ----
func sys_getppid(g, a):
    return g.parent if g.parent != 0 else 1

func do_fork(g, sp, tls):
    let pid = lx.fork(cur_tid)
    if pid < 0:
        return -ENOMEM
    let c = Guest(pid, 0)
    release_fds(c)
    c.parent = g.pid
    c.pgid = pgid_of(g)
    c.cwd = g.cwd
    c.brk = g.brk
    c.brk_end = g.brk_end
    c.mmap_next = g.mmap_next
    c.exe = g.exe
    c.heap_start = g.heap_start
    c.argv = g.argv
    c.envp = g.envp
    vmr.drop(c.vm)
    c.vm = vmr.clone(g.vm)
    for e in g.lazy:
        let d = {}
        for kx in keys(e[4]):
            d[kx] = true
        c.lazy.append([e[0], e[1], e[2], e[3], d, e[5]])
    shm_fork(g.pid, pid)
    for fd in g.fds:
        let f = g.fds[fd]
        if f != nil:
            c.fds[fd] = f
            f.refs += 1
    for fd in keys(g.cx):
        c.cx[fd] = g.cx[fd]
    guests[pid] = c
    tmap[pid] = c
    g.children[pid] = true
    for sg in g.sigs:
        c.sigs[sg] = g.sigs[sg]
    tmask[pid] = tmask[cur_tid] ?? 0
    if sp != 0:
        lx.setsp(pid, sp)
    if tls != 0:
        lx.setfs(pid, tls)
    lx.resume(pid)
    return pid

func sys_fork(g, a):
    return do_fork(g, 0, 0)

func sys_clone(g, a):
    let flags = a[0]
    if (flags & 0x10000) == 0:         # not a thread: a process (a plain fork, or posix_spawn's vfork-style clone on its own stack)
        return do_fork(g, a[1], a[4] if (flags & 0x80000) != 0 else 0)
    let tid = lx.clone(cur_tid, a[1])
    if tid < 0:
        return -ENOMEM
    tmap[tid] = g
    g.tids[tid] = true
    g.nthreads += 1
    tmask[tid] = tmask[cur_tid] ?? 0
    if (flags & 0x80000) != 0:         # CLONE_SETTLS
        lx.setfs(tid, a[4])
    let idb = []
    for i in range(4):
        idb.append((tid >> (8 * i)) & 255)
    if (flags & 0x100000) != 0:        # CLONE_PARENT_SETTID
        wr(g, a[2], sslcore.concat([idb]))
    if (flags & 0x1000000) != 0:       # CLONE_CHILD_SETTID
        wr(g, a[3], sslcore.concat([idb]))
    if (flags & 0x200000) != 0:        # CLONE_CHILD_CLEARTID
        clear_tids[tid] = a[3]
    lx.resume(tid)
    return tid

# clone3 (glibc 2.34+ tries it first for every thread): the arguments are in a struct; the same work as clone
func sys_clone3(g, a):
    if a[1] < 64:
        return -EINVAL
    let b = rd(g, a[0], 64)
    func q(o):
        let v = 0
        for i in range(8):
            v = v | (b[o + i] << (8 * i))
        return v
    let flags = q(0)
    let stack = q(40)
    let size = q(48)
    let top = stack + size if stack != 0 else 0
    return sys_clone(g, [flags | (q(32) & 255), top, q(24), q(16), q(56), 0])

func sys_gettid(g, a):
    return cur_tid

func sys_set_tid_address(g, a):
    clear_tids[cur_tid] = a[0]
    return cur_tid

func sys_exit_thread(g, a):
    # a thread of a process with other threads ends alone; the last one (or the leader) ends the process
    if g.nthreads > 1 and cur_tid != g.pid:
        let addr = clear_tids[cur_tid]
        if addr != nil and addr != 0:
            wr(g, addr, sslcore.concat([[0, 0, 0, 0]]))
            futex_wake(to_string(g.pid) .. ":" .. to_string(addr), 1)
        clear_tids[cur_tid] = nil
        tmap[cur_tid] = nil
        g.tids[cur_tid] = nil
        g.nthreads -= 1
        lx.kill(cur_tid, 0)
        return nil
    finish(g, a[0] & 255, (a[0] & 255) << 8)
    return nil

func sys_symlink(g, a):
    let target = cstr(g, a[0])
    let path = cstr(g, a[1])
    if target == nil or path == nil:
        return -EFAULT
    try:
        links_changed()
        fs.symlink(target, abspath_nf(g, path))
    catch e:
        return -errno_of(e.kind)
    return 0

func sys_symlinkat(g, a):
    let target = cstr(g, a[0])
    let path = cstr(g, a[2])
    if target == nil or path == nil:
        return -EFAULT
    let p = at_path(g, a[1], path, false)
    if p == nil:
        return -EBADF
    try:
        links_changed()
        fs.symlink(target, p)
    catch e:
        return -errno_of(e.kind)
    return 0

func cpu_count():                   # the processors the kernel runs (gdev.mem_info()[2]), 1..8
    let n = gdev.mem_info()[2]
    if n < 1:
        return 1
    return n if n < 8 else 8

func sys_sched_getaffinity(g, a):
    wr(g, a[2], sslcore.concat([[(1 << cpu_count()) - 1, 0, 0, 0, 0, 0, 0, 0]]))
    return 8

func cancel_wait4(g):
    g.waiting = nil

# waitid(idtype, id, infop, options): P_ALL / P_PID, WNOHANG and WNOWAIT (Firefox's process watcher asks "has it exited?" with WNOHANG | WNOWAIT)
func sys_waitid(g, a):
    let idtype = a[0]
    let want = -1
    if idtype == 1:
        want = i32(a[1])
    elif idtype != 0:
        return -EINVAL
    let opts = a[3]
    for z in keys(g.zombies):
        if want == -1 or want == z:
            let st = g.zombies[z]
            if (opts & 0x1000000) == 0:                       # WNOWAIT leaves it to be waited for again
                g.zombies[z] = nil
                g.children[z] = nil
            if a[2] != 0:
                let si = []
                for i in range(128):
                    si.append(0)
                put32(si, 0, 17)                              # si_signo SIGCHLD
                let killed = (st & 127) != 0 and (st & 255) < 128
                put32(si, 8, 2 if killed else 1)              # si_code CLD_KILLED / CLD_EXITED
                put32(si, 16, z)
                put32(si, 24, (st & 127) if killed else ((st >> 8) & 255))
                wr(g, a[2], sslcore.concat([si]))
            return 0
    if len(g.children) == 0 or (want != -1 and g.children[want] == nil):
        return -ECHILD
    if (opts & 1) != 0:                                       # WNOHANG: nobody has exited yet (si_pid stays 0)
        if a[2] != 0:
            let zero = []
            for i in range(128):
                zero.append(0)
            wr(g, a[2], sslcore.concat([zero]))
        return 0
    return sys_wait4(g, [want, 0, 0])

func sys_wait4(g, a):
    let want = i32(a[0])
    let sp = a[1]
    for z in keys(g.zombies):
        if want == -1 or want == z:
            let st = g.zombies[z]
            g.zombies[z] = nil
            g.children[z] = nil
            if sp != 0:
                let sb = []
                for i in range(4):
                    sb.append((st >> (8 * i)) & 255)
                wr(g, sp, sslcore.concat([sb]))
            return z
    if len(g.children) == 0:
        return -ECHILD
    if (a[2] & 1) != 0:       # WNOHANG
        return 0
    g.waiting = [want, sp, a[2], cur_tid]
    let tid = cur_tid
    blocked[tid] = () => cancel_wait4(g)
    return nil

# the strings of a NULL-terminated array of C string pointers
func string_vec(g, addr):
    let out = []
    if addr == 0:
        return out
    for i in range(4096):
        let p = rd(g, addr + 8 * i, 8)
        if p == nil:
            return nil
        let v = u64(p, 0)
        if v == 0:
            return out
        let s = cstr(g, v)
        if s == nil:
            return nil
        out.append(s)
    return nil

func sys_execve(g, a):
    let path = cstr(g, a[0])
    if path == nil:
        return -EFAULT
    return exec_path(g, abspath(g, path), a[1], a[2])

# execveat(dirfd, path, argv, envp, flags): AT_EMPTY_PATH runs the file the descriptor refers to (fexecve)
func sys_execveat(g, a):
    let path = cstr(g, a[1])
    if path == nil:
        return -EFAULT
    if path == "" and (a[4] & 0x1000) != 0:
        let f = g.fds[i32(a[0])]
        if f == nil or f.path == nil:
            return -EBADF
        return exec_path(g, f.path, a[2], a[3])
    let p = at_path(g, a[0], path, (a[4] & 0x100) == 0)
    if p == nil:
        return -EBADF
    return exec_path(g, p, a[2], a[3])

func exec_path(g, p, argv_addr, envp_addr):
    let argv = string_vec(g, argv_addr)
    let envp = string_vec(g, envp_addr)
    if argv == nil or envp == nil:
        return -EFAULT
    let img = nil
    try:
        img = read_file(p)
    catch e:
        return -errno_of(e.kind)
    # a script: #!interpreter [argument]
    if len(img) > 2 and img[0] == 35 and img[1] == 33:
        let eol = 0
        while eol < len(img) and img[eol] != 10:
            eol += 1
        let line = sslcore.to_text(img.slice(2, eol)).trim().split(" ")
        let nargv = [line[0]]
        if len(line) > 1 and line[1] != "":
            nargv.append(line[1])
        nargv.append(p)
        for i in range(1, len(argv)):
            nargv.append(argv[i])
        argv = nargv
        try:
            img = read_file(line[0])
        catch e:
            return -errno_of(e.kind)
        p = line[0]
    let t0 = psys.ms()
    for sg in keys(g.sigs):
        if g.sigs[sg][0] > 1:
            g.sigs[sg] = nil                  # handlers do not survive execve (ignored signals stay ignored)
    for fd in keys(g.cx):
        let cf = g.fds[fd]
        if cf != nil and g.cx[fd] == true:
            g.fds[fd] = nil
            fclose(cf)
    g.cx = {}
    lx.reset(g.pid)
    let r = setup_image(g.pid, img, p, argv, envp, g)
    if verbose:
        log("exec " .. p .. " took " .. to_string(psys.ms() - t0) .. " ms at " .. to_string(psys.ms()))
    if type(r) == "string":
        log("exec " .. p .. ": " .. r)
        finish(g, 127, 127 << 8)
        return nil
    lx.setfs(g.pid, 0)
    lx.start(g.pid, r[0], r[1])
    return nil

# a program that is told to sleep: it stays blocked until its time has come
# timers: [deadline ms, thread, result, futex key (or nil)]; when one fires the thread's blocked system call returns `result`
let sleepers = []
func sleep_for(g, ms, rem = 0):
    let until = psys.ms() + ms
    sleepers.append([until, cur_tid, 0, nil])
    let tid = cur_tid
    blocked[tid] = () => cancel_sleep_rem(g, tid, until, rem)
    return nil

# a sleep that a signal cut short: the time left goes to the program's rem pointer
func cancel_sleep_rem(g, tid, until, rem):
    cancel_sleeper(tid)
    if rem != 0:
        let left = imax(0, until - psys.ms())
        let b = []
        for i in range(16):
            b.append(0)
        put64(b, 0, left // 1000)
        put64(b, 8, (left % 1000) * 1000000)
        wr(g, rem, sslcore.concat([b]))

func cancel_sleeper(tid):
    let keep = []
    for s in sleepers:
        if s[1] != tid:
            keep.append(s)
    sleepers = keep

func wake_sleepers():
    let now = psys.ms()
    let keep = []
    for s in sleepers:
        if s[0] <= now:
            if tmap[s[1]] != nil:
                if s[3] != nil:
                    futex_drop(s[3], s[1])
                reply(s[1], s[2])
        else:
            keep.append(s)
    sleepers = keep

func next_wake():
    let best = 0
    let now = psys.ms()
    for s in sleepers:
        let d = imax(1, s[0] - now)
        if best == 0 or d < best:
            best = d
    return best

# ---- futexes: a thread that waits stays blocked until another one wakes it (or the timeout) ----
func fx_addr(key):
    return to_int(key.split(":")[1])

func futex_drop(key, tid):
    let l = futex_q[key]
    if l == nil:
        return nil
    let keep = []
    for w in l:
        if w[0] != tid:
            keep.append(w)
    if len(keep) < len(l):
        lx.futex_adj(fx_addr(key), len(keep) - len(l))
    futex_q[key] = keep

func futex_wake(key, n):
    let l = futex_q[key]
    let woken = 0
    if l == nil:
        return 0
    while len(l) > 0 and woken < n:
        let w = l.remove_at(0)
        lx.futex_adj(fx_addr(key), -1)
        reply(w[0], 0)
        woken += 1
        # its timeout (if any) is cancelled
        let keep = []
        for s in sleepers:
            if not (s[1] == w[0] and s[3] != nil):
                keep.append(s)
        sleepers = keep
    return woken

func cancel_futex(key, tid):
    futex_drop(key, tid)
    cancel_sleeper(tid)

func read_i32(g, addr):
    let b = rd(g, addr, 4)
    if b == nil:
        return nil
    let v = u32(b, 0)
    return v - 4294967296 if v >= 2147483648 else v

func sys_futex(g, a):
    let op = a[1] & 127
    let key = to_string(g.pid) .. ":" .. to_string(a[0])
    if op == 0 or op == 9:         # FUTEX_WAIT, FUTEX_WAIT_BITSET
        lx.futex_adj(a[0], 1)            # counted in before the word is read: a wake that sees the count 0 has its store before our read
        let cur = read_i32(g, a[0])
        if cur == nil:
            lx.futex_adj(a[0], -1)
            return -EFAULT
        let want = a[2]
        if want >= 2147483648:
            want -= 4294967296
        if cur != want:
            lx.futex_adj(a[0], -1)
            return -EAGAIN
        if futex_q[key] == nil:
            futex_q[key] = []
        futex_q[key].append([cur_tid, 0xffffffff])
        let tid = cur_tid
        blocked[tid] = () => cancel_futex(key, tid)
        if a[3] != 0:
            let ts = rd(g, a[3], 16)
            if ts == nil:
                futex_drop(key, tid)
                blocked[tid] = nil
                return -EFAULT
            let ms = u64(ts, 0) * 1000 + u64(ts, 8) // 1000000
            if op == 9:
                ms = imax(0, ms - psys.ms())
            sleepers.append([psys.ms() + ms, cur_tid, -110, key])
        quiet_call = true
        return nil
    if op == 1 or op == 10:        # FUTEX_WAKE, FUTEX_WAKE_BITSET
        return futex_wake(key, a[2])
    if op == 3 or op == 4:         # FUTEX_REQUEUE, FUTEX_CMP_REQUEUE
        if op == 4:
            let cur = read_i32(g, a[0])
            let want = a[5]
            if want >= 2147483648:
                want -= 4294967296
            if cur != want:
                return -EAGAIN
        let key2 = to_string(g.pid) .. ":" .. to_string(a[4])
        let n = futex_wake(key, a[2])
        let l = futex_q[key]
        if l != nil:
            let moved = 0
            while len(l) > 0 and moved < a[3]:
                if futex_q[key2] == nil:
                    futex_q[key2] = []
                futex_q[key2].append(l.remove_at(0))
                lx.futex_adj(fx_addr(key), -1)
                lx.futex_adj(fx_addr(key2), 1)
                moved += 1
            n += moved
        return n
    if op == 5:                    # FUTEX_WAKE_OP
        let key2 = to_string(g.pid) .. ":" .. to_string(a[4])
        let v3 = a[5]
        let wop = (v3 >> 28) & 15
        let cmp = (v3 >> 24) & 15
        let oparg = (v3 >> 12) & 0xfff
        let cmparg = v3 & 0xfff
        if oparg >= 2048:
            oparg -= 4096
        if cmparg >= 2048:
            cmparg -= 4096
        if (wop & 8) != 0:
            oparg = 1 << oparg
            wop = wop & 7
        let old = read_i32(g, a[4])
        if old == nil:
            return -EFAULT
        let nv = oparg
        if wop == 1:
            nv = old + oparg
        elif wop == 2:
            nv = old | oparg
        elif wop == 3:
            nv = old & ~oparg
        elif wop == 4:
            nv = old ^ oparg
        let nb = []
        for i in range(4):
            nb.append((nv >> (8 * i)) & 255)
        wr(g, a[4], sslcore.concat([nb]))
        let n = futex_wake(key, a[2])
        let hit = false
        if cmp == 0:
            hit = old == cmparg
        elif cmp == 1:
            hit = old != cmparg
        elif cmp == 2:
            hit = old < cmparg
        elif cmp == 3:
            hit = old <= cmparg
        elif cmp == 4:
            hit = old > cmparg
        elif cmp == 5:
            hit = old >= cmparg
        if hit:
            n += futex_wake(key2, a[3])
        return n
    return -ENOSYS

func sys_uname(g, a):
    let b = []
    for i in range(65 * 6):
        b.append(0)
    putstr(b, 0, "Linux")
    putstr(b, 65, "sprintos")
    putstr(b, 130, "6.1.0-sprintos")
    putstr(b, 195, "#1 SprintOS")
    putstr(b, 260, "x86_64")
    putstr(b, 325, "(none)")
    return wr(g, a[0], sslcore.concat([b]))

func sys_arch_prctl(g, a):
    if a[0] == 0x1002:                          # ARCH_SET_FS: the calling thread's FS base (the main thread's id is the process id)
        lx.setfs(cur_tid, a[1])
        return 0
    if a[0] == 0x1001:                          # ARCH_SET_GS: the thread's GS base (Firefox's wasm sandboxes keep their memory base in it)
        lx.setgs(cur_tid, a[1])
        return 0
    return -EINVAL

func sys_getpid(g, a):
    return g.pid

func sys_zero(g, a):
    return 0

func sys_enosys(g, a):
    return -ENOSYS

func sys_getuid(g, a):
    return 0

func now_us():
    return psys.ms() * 1000

# wall-clock time (CLOCK_REALTIME, gettimeofday, time): the RTC read once, then the monotonic clock carries it on
let rt_off = nil
func rtc_epoch():
    let t = urtc.now()
    let y = t[0]
    let m = t[1]
    if m <= 2:
        y -= 1
    let era = y // 400
    let yoe = y - era * 400
    let mp = m - 3 if m > 2 else m + 9
    let doy = (153 * mp + 2) // 5 + t[2] - 1
    let doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    let days = era * 146097 + doe - 719468
    return days * 86400 + t[3] * 3600 + t[4] * 60 + t[5]

func realtime_us():
    if rt_off == nil:
        rt_off = rtc_epoch() * 1000000 - now_us()
    return now_us() + rt_off

func sys_clock_gettime(g, a):
    let us = realtime_us() if a[0] == 0 or a[0] == 5 else now_us()
    let b = []
    for i in range(16):
        b.append(0)
    put64(b, 0, us // 1000000)
    put64(b, 8, (us % 1000000) * 1000)
    return wr(g, a[1], sslcore.concat([b]))

func sys_gettimeofday(g, a):
    let us = realtime_us()
    let b = []
    for i in range(16):
        b.append(0)
    put64(b, 0, us // 1000000)
    put64(b, 8, us % 1000000)
    if a[0] != 0:
        return wr(g, a[0], sslcore.concat([b]))
    return 0

func sys_nanosleep(g, a):
    let ts = rd(g, a[0], 16)
    if ts == nil:
        return -EFAULT
    return sleep_for(g, u64(ts, 0) * 1000 + u64(ts, 8) // 1000000, a[1])

func sys_clock_nanosleep(g, a):
    let ts = rd(g, a[2], 16)
    if ts == nil:
        return -EFAULT
    let ms = u64(ts, 0) * 1000 + u64(ts, 8) // 1000000
    if (a[1] & 1) != 0:           # TIMER_ABSTIME
        ms = imax(0, ms - (realtime_us() // 1000 if (a[0] == 0 or a[0] == 5) else psys.ms()))
    return sleep_for(g, ms, a[3] if (a[1] & 1) == 0 else 0)

func sys_getrandom(g, a):
    let n = imin(a[1], 1 << 20)
    let r = wr(g, a[0], sslcore.random(n))
    return r if r < 0 else n

func sys_prlimit64(g, a):
    if a[3] != 0:
        let b = []
        for i in range(16):
            b.append(255)
        if a[1] == 3:         # RLIMIT_STACK: 8 MiB
            put64(b, 0, STACK_SIZE)
        elif a[1] == 7:       # RLIMIT_NOFILE
            put64(b, 0, 1024)
            put64(b, 8, 4096)
        return wr(g, a[3], sslcore.concat([b]))
    return 0

func sys_readlink(g, a):
    let path = cstr(g, a[0])
    if path == nil:
        return -EFAULT
    return readlink_path(g, abspath_nf(g, path), a[1], a[2])

func sys_sysinfo(g, a):
    let b = []
    for i in range(112):
        b.append(0)
    put64(b, 0, psys.ms() // 1000)
    let mi = gdev.mem_info()
    put64(b, 32, mi[0])
    put64(b, 40, mi[1])
    put32(b, 104, 1)
    return wr(g, a[0], sslcore.concat([b]))


# ================= signals =================
const SA_ONSTACK = 0x08000000
const SA_RESTART = 0x10000000
const SA_NODEFER = 0x40000000
const SA_RESETHAND = 0x80000000
const SA_RESTORER = 0x04000000
const EINTR = 4

func sigbit(sig):
    return 1 << (sig - 1)

func sig_ignored_by_default(sig):
    return sig == 17 or sig == 18 or sig == 23 or sig == 28 or sig == 19 or sig == 20 or sig == 21 or sig == 22

func reply(tid, r):
    blocked[tid] = nil
    let g = tmap[tid]
    if g == nil:
        return nil
    let sig = next_deliverable(g, tid)
    if verbose == "trace":
        log("reply " .. to_string(tid) .. " " .. to_string(r) .. " sig " .. to_string(sig))
    if sig == nil:
        let rr = lx.reply(tid, r)
        if rr != 0:
            log("lx.reply to " .. to_string(tid) .. " failed: " .. to_string(rr))
        return nil
    deliver(g, tid, sig, r, r == -EINTR, nil)

func next_deliverable(g, tid):
    let avail = (tpend[tid] ?? 0) | g.pend
    if avail == 0:
        return nil
    let mask = (tmask[tid] ?? 0) & ~(sigbit(9) | sigbit(19))
    avail = avail & ~mask
    if avail == 0:
        return nil
    for sig in range(1, 65):
        if (avail & sigbit(sig)) != 0:
            return sig
    return nil

func kill_process(g, sig):
    lx.kill(g.pid, 128 + sig)
    ended(g, sig)

# ucontext / siginfo / FXSAVE frame on the program's stack, then run the handler; info = {code, addr, trapno, err}
func deliver(g, tid, sig, r, interrupted, info):
    if (tpend[tid] ?? 0) & sigbit(sig) != 0:
        tpend[tid] = tpend[tid] & ~sigbit(sig)
    else:
        g.pend = g.pend & ~sigbit(sig)
    let act = g.sigs[sig]
    let h = act[0] if act != nil else 0
    if h == 0 or h == 1:
        if h == 1 or sig_ignored_by_default(sig):
            reply(tid, r)                       # nothing to do
            return nil
        kill_process(g, sig)
        return nil
    let c = lx.getctx(tid)
    if c == nil:
        kill_process(g, 11)
        return nil
    func w(i):
        return u64(c, 8 * i)
    let rax = r
    let rip = w(15)
    if interrupted and (act[1] & SA_RESTART) != 0 and last_nr[tid] != nil:
        rax = last_nr[tid]                      # run the interrupted system call again after the handler
        rip -= 2
    let rsp = w(16)
    let top = rsp - 128
    let alt = altstk[tid]
    if (act[1] & SA_ONSTACK) != 0 and alt != nil and alt[1] > 0 and not (rsp >= alt[0] and rsp < alt[0] + alt[1]):
        top = alt[0] + alt[1]
    let F = (((top - 1104) & ~15) - 8)
    if (act[1] & SA_RESTORER) == 0:
        kill_process(g, 11)
        return nil
    let fr = []
    for i in range(1104):
        fr.append(0)
    put64(fr, 0, act[2])                       # the return address: the restorer (rt_sigreturn)
    # siginfo at 8
    put32(fr, 8, sig)
    put32(fr, 16, info.code if info != nil else 0)
    if info != nil:
        put64(fr, 24, info.addr)
    # ucontext at 136
    let uc = 136
    let sm = savedmask[tid] if savedmask[tid] != nil else (tmask[tid] ?? 0)
    # uc_stack
    if alt != nil:
        put64(fr, uc + 16, alt[0])
        put64(fr, uc + 32, alt[1])
    let g0 = uc + 40
    # gregs: r8 r9 r10 r11 r12 r13 r14 r15 rdi rsi rbp rbx rdx rax rcx rsp rip efl cs err trapno oldmask cr2
    let order = [7, 8, 9, 10, 11, 12, 13, 14, 5, 4, 6, 1, 3, 0, 2]
    for i in range(15):
        put64(fr, g0 + 8 * i, rax if order[i] == 0 else w(order[i]))
    put64(fr, g0 + 8 * 15, rsp)
    put64(fr, g0 + 8 * 16, rip)
    put64(fr, g0 + 8 * 17, w(17))
    put64(fr, g0 + 8 * 18, 0x33)
    put64(fr, g0 + 8 * 19, info.err if info != nil else 0)
    put64(fr, g0 + 8 * 20, info.trapno if info != nil else 0)
    put64(fr, g0 + 8 * 21, 0)
    put64(fr, g0 + 8 * 22, info.addr if info != nil else 0)
    put64(fr, g0 + 8 * 23, F + uc + 424)       # fpregs: points at the saved FXSAVE image
    put64(fr, uc + 296, sm)                    # uc_sigmask
    for i in range(512):
        fr[uc + 424 + i] = c[8 * 19 + i]
    if lx.write(g.pid, F, sslcore.concat([fr])) != 0:
        kill_process(g, 11)
        return nil
    savedmask[tid] = nil
    tmask[tid] = (tmask[tid] ?? 0) | act[3] | (0 if (act[1] & SA_NODEFER) != 0 else sigbit(sig))
    if (act[1] & SA_RESETHAND) != 0:
        g.sigs[sig] = nil
    put64(c, 8 * 15, h)
    put64(c, 8 * 16, F)
    put64(c, 8 * 5, sig)
    put64(c, 8 * 4, F + 8)
    put64(c, 8 * 3, F + uc)
    put64(c, 8 * 0, 0)
    put64(c, 8 * 17, w(17) & ~0x400)
    lx.setctx(tid, c)
    lx.reply(tid, 0)

# rt_sigreturn: the handler is done; take the registers back from the frame (the handler may have changed them)
func sys_rt_sigreturn(g, a):
    let c = lx.getctx(cur_tid)
    if c == nil:
        return -EFAULT
    let rsp = u64(c, 8 * 16)
    let uc = rsp + 128 - 8 + 8              # (the restorer's return popped the return-address slot: rsp = F + 8; ucontext = F + 136)
    let fr = rd(g, uc, 424 + 512)
    if fr == nil:
        kill_process(g, 11)
        return nil
    let g0 = 40
    let order = [7, 8, 9, 10, 11, 12, 13, 14, 5, 4, 6, 1, 3, 0, 2]
    for i in range(15):
        put64(c, 8 * order[i], u64(fr, g0 + 8 * i))
    put64(c, 8 * 16, u64(fr, g0 + 8 * 15))
    put64(c, 8 * 15, u64(fr, g0 + 8 * 16))
    put64(c, 8 * 17, u64(fr, g0 + 8 * 17))
    for i in range(512):
        c[8 * 19 + i] = fr[424 + i]
    tmask[cur_tid] = u64(fr, 296) & ~(sigbit(9) | sigbit(19))
    lx.setctx(cur_tid, c)
    reply(cur_tid, u64(c, 0))
    return nil

# ---- sending signals ----
func interrupt(tid):
    let f = blocked[tid]
    if f != nil:
        blocked[tid] = nil
        f()
        reply(tid, -EINTR)
        return true
    return false

func post_signal(g, tid, sig, info):
    if sig < 1 or sig > 64:
        return -EINVAL
    let act = g.sigs[sig]
    let h = act[0] if act != nil else 0
    if h == 1 or (h == 0 and sig_ignored_by_default(sig)):
        return 0                                 # ignored: discarded at once
    let target = tid
    if target == 0:
        target = g.pid
    let masked = ((tmask[target] ?? 0) & sigbit(sig)) != 0 and sig != 9 and sig != 19
    if h == 0 and not masked:
        kill_process(g, sig)                     # default action: terminate
        return 0
    if tid != 0:
        tpend[tid] = (tpend[tid] ?? 0) | sigbit(sig)
    else:
        g.pend = g.pend | sigbit(sig)
    # wake a thread that can take it: a blocked one gets EINTR, a running one is asked to report at its next timer tick
    let cand = [tid] if tid != 0 else []
    if tid == 0:
        for t in keys(g.tids):
            cand.append(t)
    for t in cand:
        if ((tmask[t] ?? 0) & sigbit(sig)) == 0 or sig == 9:
            if not interrupt(t):
                lx.sigpend(t, 1)
            return 0
    return 0

func pgid_of(g):
    return g.pgid if g.pgid != 0 else g.pid

# kill(2): a pid, 0 (the caller's process group), -1 (every process but the caller) or -pgid (a process group)
func sys_kill(g, a):
    let pid = i32(a[0])
    let sig = a[1]
    if pid > 0:
        let t = guests[pid]
        if t == nil:
            return -3
        if sig == 0:
            return 0
        return post_signal(t, 0, sig, nil)
    let targets = []
    for p in keys(guests):
        let t = guests[p]
        if t == nil:
            continue
        if pid == -1:
            if t.pid != g.pid and t.pid > 1:
                targets.append(t)
        elif pgid_of(t) == (pgid_of(g) if pid == 0 else -pid):
            targets.append(t)
    if len(targets) == 0:
        return -3
    if sig == 0:
        return 0
    let r = 0
    for t in targets:
        let one = post_signal(t, 0, sig, nil)
        if one < 0 and r == 0:
            r = one
    return r

# setpgid(pid, pgid): pid 0 is the caller, pgid 0 is pid; only the caller and its children may be moved
func sys_setpgid(g, a):
    let pid = i32(a[0])
    let t = g if pid == 0 else guests[pid]
    if t == nil or (t.pid != g.pid and t.parent != g.pid):
        return -3
    let pg = i32(a[1])
    if pg < 0:
        return -EINVAL
    t.pgid = pg if pg != 0 else t.pid
    return 0

func sys_getpgid(g, a):
    let pid = i32(a[0])
    let t = g if pid == 0 else guests[pid]
    if t == nil:
        return -3
    return pgid_of(t)

func sys_getpgrp(g, a):
    return pgid_of(g)

func sys_setsid(g, a):
    g.pgid = g.pid
    return g.pid

func sys_tgkill(g, a):
    let t = tmap[a[1]]
    if t == nil or t.pid != a[0]:
        return -3
    if a[2] == 0:
        return 0
    return post_signal(t, a[1], a[2], nil)

func sys_tkill(g, a):
    let t = tmap[a[0]]
    if t == nil:
        return -3
    if a[1] == 0:
        return 0
    return post_signal(t, a[0], a[1], nil)

func sys_sigaction(g, a):
    let sig = a[0]
    if sig < 1 or sig > 64 or sig == 9 or sig == 19:
        return -EINVAL
    if a[2] != 0:
        let old = g.sigs[sig]
        let b = []
        for i in range(32):
            b.append(0)
        if old != nil:
            put64(b, 0, old[0])
            put64(b, 8, old[1])
            put64(b, 16, old[2])
            put64(b, 24, old[3])
        wr(g, a[2], sslcore.concat([b]))
    if a[1] != 0:
        let act = rd(g, a[1], 32)
        if act == nil:
            return -EFAULT
        g.sigs[sig] = [u64(act, 0), u64(act, 8), u64(act, 16), u64(act, 24)]
        if u64(act, 0) == 1 or (u64(act, 0) == 0 and sig_ignored_by_default(sig)):
            g.pend = g.pend & ~sigbit(sig)
    return 0

func sys_sigprocmask(g, a):
    let old = tmask[cur_tid] ?? 0
    if a[2] != 0:
        wr(g, a[2], sslcore.concat([[(old >> 0) & 255, (old >> 8) & 255, (old >> 16) & 255, (old >> 24) & 255, (old >> 32) & 255, (old >> 40) & 255, (old >> 48) & 255, (old >> 56) & 255]]))
    if a[1] != 0:
        let sb = rd(g, a[1], 8)
        if sb == nil:
            return -EFAULT
        let set = u64(sb, 0)
        let nm = old
        if a[0] == 0:
            nm = old | set
        elif a[0] == 1:
            nm = old & ~set
        elif a[0] == 2:
            nm = set
        else:
            return -EINVAL
        tmask[cur_tid] = nm & ~(sigbit(9) | sigbit(19))
    return 0

func sys_sigaltstack(g, a):
    if a[1] != 0:
        let alt = altstk[cur_tid]
        let b = []
        for i in range(24):
            b.append(0)
        if alt != nil:
            put64(b, 0, alt[0])
            put64(b, 16, alt[1])
        else:
            put32(b, 8, 2)                       # SS_DISABLE
        wr(g, a[1], sslcore.concat([b]))
    if a[0] != 0:
        let ss = rd(g, a[0], 24)
        if ss == nil:
            return -EFAULT
        if (u32(ss, 8) & 2) != 0:
            altstk[cur_tid] = nil
        else:
            altstk[cur_tid] = [u64(ss, 0), u64(ss, 16)]
    return 0

func sys_pause(g, a):
    let tid = cur_tid
    waiters.append([tid, () => nil, 0, 0])
    blocked[tid] = () => cancel_waiter(tid)
    return nil

func cancel_waiter(tid):
    let keep = []
    for w in waiters:
        if w[0] != tid:
            keep.append(w)
    waiters = keep

func sys_sigsuspend(g, a):
    let sb = rd(g, a[0], 8)
    if sb == nil:
        return -EFAULT
    savedmask[cur_tid] = tmask[cur_tid] ?? 0
    tmask[cur_tid] = u64(sb, 0) & ~(sigbit(9) | sigbit(19))
    # a signal that was waiting for the new mask is delivered by reply(); otherwise wait
    if next_deliverable(g, cur_tid) != nil:
        return -EINTR
    return sys_pause(g, a)

func sys_sigpending(g, a):
    let p = ((tpend[cur_tid] ?? 0) | g.pend) & (tmask[cur_tid] ?? 0)
    return wr(g, a[0], sslcore.concat([[p & 255, (p >> 8) & 255, (p >> 16) & 255, (p >> 24) & 255, (p >> 32) & 255, (p >> 40) & 255, (p >> 48) & 255, (p >> 56) & 255]]))

func sys_sigtimedwait(g, a):
    let sb = rd(g, a[0], 8)
    if sb == nil:
        return -EFAULT
    let set = u64(sb, 0)
    let t = ts_ms(g, a[2])
    if t == nil:
        return -EFAULT
    let tid = cur_tid
    func check():
        let avail = ((tpend[tid] ?? 0) | g.pend) & set
        if avail == 0:
            return nil
        for sig in range(1, 65):
            if (avail & sigbit(sig)) != 0:
                if (tpend[tid] ?? 0) & sigbit(sig) != 0:
                    tpend[tid] = tpend[tid] & ~sigbit(sig)
                else:
                    g.pend = g.pend & ~sigbit(sig)
                if a[1] != 0:
                    let si = []
                    for i in range(128):
                        si.append(0)
                    put32(si, 0, sig)
                    wr(g, a[1], sslcore.concat([si]))
                return sig
        return nil
    let r = check()
    if r != nil:
        return r
    if t == 0:
        return -EAGAIN
    waiters.append([tid, check, 0 if t < 0 else psys.ms() + t, -EAGAIN])
    blocked[tid] = () => cancel_waiter(tid)
    return nil

# alarm / setitimer (ITIMER_REAL): SIGALRM
func set_alarm(g, first_ms, interval_ms):
    if first_ms <= 0:
        alarms[g.pid] = nil
    else:
        alarms[g.pid] = [psys.ms() + first_ms, interval_ms]

func sys_alarm(g, a):
    let old = alarms[g.pid]
    let left = 0
    if old != nil:
        left = imax(1, (old[0] - psys.ms() + 999) // 1000)
    set_alarm(g, a[0] * 1000, 0)
    return left

func sys_setitimer(g, a):
    if a[0] != 0:
        return -EINVAL
    if a[2] != 0:
        let old = alarms[g.pid]
        let b = []
        for i in range(32):
            b.append(0)
        if old != nil:
            let left = imax(0, old[0] - psys.ms())
            put64(b, 0, old[1] // 1000)
            put64(b, 8, (old[1] % 1000) * 1000)
            put64(b, 16, left // 1000)
            put64(b, 24, (left % 1000) * 1000)
        wr(g, a[2], sslcore.concat([b]))
    let nv = rd(g, a[1], 32)
    if nv == nil:
        return -EFAULT
    set_alarm(g, u64(nv, 16) * 1000 + u64(nv, 24) // 1000, u64(nv, 0) * 1000 + u64(nv, 8) // 1000)
    return 0

func sys_getitimer(g, a):
    let old = alarms[g.pid]
    let b = []
    for i in range(32):
        b.append(0)
    if old != nil:
        let left = imax(0, old[0] - psys.ms())
        put64(b, 0, old[1] // 1000)
        put64(b, 8, (old[1] % 1000) * 1000)
        put64(b, 16, left // 1000)
        put64(b, 24, (left % 1000) * 1000)
    return wr(g, a[1], sslcore.concat([b]))

# POSIX timers: timer_create / timer_settime / timer_gettime / timer_getoverrun / timer_delete. Notification by a signal (SIGEV_SIGNAL, SIGEV_THREAD_ID) or none (SIGEV_NONE);
# the signal is sent when the timer runs out and again every interval. A time given as absolute (TIMER_ABSTIME) is read on the same clock as psys.ms().
func sys_timer_create(g, a):
    let signo = 14
    let tid = 0
    if a[1] != 0:
        let ev = rd(g, a[1], 64)
        if ev == nil:
            return -EFAULT
        let notify = u32(ev, 12)
        if notify == 1:
            signo = 0                                  # SIGEV_NONE
        elif notify == 0 or notify == 4:
            signo = u32(ev, 8)
            if notify == 4:
                tid = u32(ev, 16)
        else:
            return -EINVAL                             # SIGEV_THREAD is made by the C library out of threads and SIGEV_THREAD_ID
        if signo < 0 or signo > 64:
            return -EINVAL
    if a[0] > 11:
        return -EINVAL
    let id = (ptseq[g.pid] ?? 0) + 1
    ptseq[g.pid] = id
    ptimers[to_string(g.pid) .. ":" .. to_string(id)] = {pid: g.pid, id: id, deadline: 0, interval: 0, signo: signo, tid: tid, overrun: 0, rt: a[0] == 0 or a[0] == 5}
    let b = []
    for i in range(4):
        b.append(0)
    put32(b, 0, id)
    return wr(g, a[2], sslcore.concat([b]))

func ptimer_of(g, id):
    return ptimers[to_string(g.pid) .. ":" .. to_string(id)]

func ptimer_spec(t):
    let b = []
    for i in range(32):
        b.append(0)
    let left = imax(0, t.deadline - psys.ms()) if t.deadline > 0 else 0
    put64(b, 0, t.interval // 1000)
    put64(b, 8, (t.interval % 1000) * 1000000)
    put64(b, 16, left // 1000)
    put64(b, 24, (left % 1000) * 1000000)
    return sslcore.concat([b])

func sys_timer_settime(g, a):
    let t = ptimer_of(g, i32(a[0]))
    if t == nil:
        return -EINVAL
    let nv = rd(g, a[2], 32)
    if nv == nil:
        return -EFAULT
    if a[3] != 0:
        let e = wr(g, a[3], ptimer_spec(t))
        if e < 0:
            return e
    let interval = u64(nv, 0) * 1000 + u64(nv, 8) // 1000000
    let first = u64(nv, 16) * 1000 + u64(nv, 24) // 1000000
    if (a[1] & 1) != 0 and (u64(nv, 16) != 0 or u64(nv, 24) != 0):
        first = first - (realtime_us() // 1000 if t.rt else psys.ms())   # TIMER_ABSTIME: the value is a point in time
        if first < 1:
            first = 1
    if u64(nv, 16) == 0 and u64(nv, 24) == 0:
        t.deadline = 0                                 # a zero value stops the timer
        t.interval = 0
    else:
        t.deadline = psys.ms() + imax(1, first)
        t.interval = interval
    t.overrun = 0
    return 0

func sys_timer_gettime(g, a):
    let t = ptimer_of(g, i32(a[0]))
    if t == nil:
        return -EINVAL
    return wr(g, a[1], ptimer_spec(t))

func sys_timer_getoverrun(g, a):
    let t = ptimer_of(g, i32(a[0]))
    if t == nil:
        return -EINVAL
    return t.overrun

func sys_timer_delete(g, a):
    let k = to_string(g.pid) .. ":" .. to_string(i32(a[0]))
    if ptimers[k] == nil:
        return -EINVAL
    ptimers[k] = nil
    return 0

func fire_ptimers(now):
    for k in keys(ptimers):
        let t = ptimers[k]
        if t == nil or t.deadline == 0 or t.deadline > now:
            continue
        if t.interval > 0:
            t.deadline = now + imax(t.interval, 20)
        else:
            t.deadline = 0
        let g = guests[t.pid]
        if g != nil and t.signo != 0:
            t.overrun = 0
            post_signal(g, t.tid, t.signo, nil)

func fire_alarms():
    fire_ptimers(psys.ms())
    if len(alarms) == 0:
        return nil
    let now = psys.ms()
    for pid in keys(alarms):
        let al = alarms[pid]
        if al != nil and al[0] <= now:
            let g = guests[pid]
            if al[1] > 0:
                alarms[pid] = [now + imax(al[1], 100), al[1]]     # (a program's 20 ms timer would eat a machine this slow: at most ten ticks a second)
            else:
                alarms[pid] = nil
            if g != nil:
                post_signal(g, 0, 14, nil)

func alarm_deadline():
    let best = 0
    let now = psys.ms()
    for k in ptimers:
        let pt = ptimers[k]
        if pt != nil and pt.deadline > 0:
            let dp = imax(1, pt.deadline - now)
            if best == 0 or dp < best:
                best = dp
    for pid in alarms:
        let al = alarms[pid]
        if al != nil:
            let d = imax(1, al[0] - now)
            if best == 0 or d < best:
                best = d
    return best

# the kernel reports an exception of a program: a handler for the matching signal runs, otherwise the program ends
# "lib.so+0x1234" for an address inside a mapped file, else the number
func where_is(g, a):
    let r = vm_find(g, a)
    if r == nil or r[3] == nil:
        return to_string(a)
    return to_string(r[3]) .. "+" .. to_string(a - r[0])

func serve_fault(g, tid, q):
    let vec = to_int(q[1])
    let addr = to_int(q[2])
    let err = to_int(q[3])
    let sig = 11
    if vec == 0 or vec == 16 or vec == 19:
        sig = 8
    elif vec == 6:
        sig = 4
    elif vec == 17:
        sig = 7
    let act = g.sigs[sig]
    let c = lx.getctx(tid)
    let masked = ((tmask[tid] ?? 0) & sigbit(sig)) != 0
    if verbose and c != nil:
        let rip = u64(c, 120)
        let rsp = u64(c, 128)
        log("fault pid " .. to_string(g.pid) .. " tid " .. to_string(tid) .. " vec " .. to_string(vec) .. " addr " .. to_string(addr) .. " err " .. to_string(err) .. " rip " .. where_is(g, rip) .. " (" .. to_string(rip) .. ")" .. " rsp " .. to_string(rsp) .. " handler " .. ("none" if act == nil or act[0] <= 1 else "yes"))
        let regs = ""
        for nm_off in [["rax", 0], ["rbx", 8], ["rcx", 16], ["rdx", 24], ["rsi", 32], ["rdi", 40], ["rbp", 48], ["r12", 88], ["r13", 96], ["r14", 104], ["r15", 112]]:
            regs = regs .. " " .. nm_off[0] .. "=" .. to_string(u64(c, nm_off[1]))
        log("fault regs:" .. regs)
        let vr = vm_find(g, addr)
        log("fault address in the program's map: " .. ("none" if vr == nil else (to_string(vr[0]) .. ".." .. to_string(vr[1]) .. " prot " .. to_string(vr[2]))))
        let stk = rd(g, rsp, 64)
        if stk != nil:
            let line = ""
            for i in range(8):
                line = line .. " " .. where_is(g, u64(stk, 8 * i))
            log("fault stack:" .. line)
    if act == nil or act[0] <= 1 or c == nil or masked:
        kill_process(g, sig)
        return nil
    deliver(g, tid, sig, u64(c, 0), false, {code: 1 if (err & 1) == 0 else 2, addr: addr, trapno: vec, err: err})

# the kernel asks us to look at a program that was running when a signal arrived
func serve_signal_check(g, tid):
    let c = lx.getctx(tid)
    if c == nil:
        return nil
    reply(tid, u64(c, 0))

# ================= more of the system call table (after C-OS's cos_linux.c) =================

# a path argument relative to a directory descriptor
func at_path(g, dirfd0, path, follow = true):
    let dirfd = i32(dirfd0)
    if path.starts_with("/") or dirfd == AT_FDCWD:
        return abspath(g, path) if follow else abspath_nf(g, path)
    let d = g.fds[dirfd]
    if d == nil or d.kind != "dir":
        return nil
    return resolve(norm(d.path .. "/" .. path), follow)

func sys_readv(g, a):
    let f = g.fds[a[0]]
    if f == nil:
        return -EBADF
    let total = 0
    for i in range(a[2]):
        let iov = rd(g, a[1] + i * 16, 16)
        if iov == nil:
            return -EFAULT
        let n = u64(iov, 8)
        if n == 0:
            continue
        let r = sys_read(g, [a[0], u64(iov, 0), n])
        if r == nil:
            return nil if total == 0 else total
        if r < 0:
            return r if total == 0 else total
        total += r
        if r < n:
            break
    return total

func sys_preadv(g, a):
    let f = g.fds[a[0]]
    if f == nil or f.kind != "file":
        return -EBADF
    let total = 0
    for i in range(a[2]):
        let iov = rd(g, a[1] + i * 16, 16)
        if iov == nil:
            return -EFAULT
        let n = u64(iov, 8)
        let r = sys_pread(g, [a[0], u64(iov, 0), n, a[3] + total])
        if r < 0:
            return r if total == 0 else total
        total += r
        if r < n:
            break
    return total

func sys_pwritev(g, a):
    let total = 0
    for i in range(a[2]):
        let iov = rd(g, a[1] + i * 16, 16)
        if iov == nil:
            return -EFAULT
        let r = sys_pwrite(g, [a[0], u64(iov, 0), u64(iov, 8), a[3] + total])
        if r < 0:
            return r if total == 0 else total
        total += r
    return total

func sys_creat(g, a):
    let path = cstr(g, a[0])
    if path == nil:
        return -EFAULT
    return do_open(g, path, 0o1101, a[1])

func sys_truncate(g, a):
    let path = cstr(g, a[0])
    if path == nil:
        return -EFAULT
    try:
        fs.truncate(abspath(g, path), a[1])
    catch e:
        return -errno_of(e.kind)
    ino_event(abspath(g, path), IN_MODIFY)
    return 0

func sys_fchdir(g, a):
    let d = g.fds[a[0]]
    if d == nil or d.kind != "dir":
        return -EBADF
    g.cwd = d.path
    return 0

func sys_statfs(g, a):
    let b = []
    for i in range(120):
        b.append(0)
    try:
        let sf = fs.statfs()
        put64(b, 0, 0x53707266)
        put64(b, 8, 4096)
        put64(b, 16, sf.blocks)
        put64(b, 24, sf.free_blocks)
        put64(b, 32, sf.free_blocks)
        put64(b, 72, 255)
        put64(b, 80, 4096)
    catch e:
        return -errno_of(e.kind)
    return wr(g, a[1], sslcore.concat([b]))

func sys_mkdirat(g, a):
    let path = cstr(g, a[1])
    if path == nil:
        return -EFAULT
    let p = at_path(g, a[0], path)
    if p == nil:
        return -EBADF
    try:
        fs.mkdir(p)
    catch e:
        return -errno_of(e.kind)
    ino_event(p, IN_CREATE | IN_ISDIR)
    return 0

func sys_unlinkat(g, a):
    let path = cstr(g, a[1])
    if path == nil:
        return -EFAULT
    let p = at_path(g, a[0], path, false)
    if p == nil:
        return -EBADF
    let isd = (a[2] & 0x200) != 0
    try:
        links_changed()
        if isd:
            fs.rmdir(p)
        else:
            unlink_path(p)
    catch e:
        return -errno_of(e.kind)
    ino_event(p, IN_DELETE | (IN_ISDIR if isd else 0))
    ino_event(p, IN_DELETE_SELF | (IN_ISDIR if isd else 0))
    return 0

func sys_renameat(g, a):
    let p1 = cstr(g, a[1])
    let p2 = cstr(g, a[3])
    if p1 == nil or p2 == nil:
        return -EFAULT
    let x = at_path(g, a[0], p1, false)
    let y = at_path(g, a[2], p2, false)
    links_changed()
    if x == nil or y == nil:
        return -EBADF
    let dirx = ino_isdir(x) if len(inotifies) > 0 else false
    try:
        fs.rename(x, y)
    catch e:
        return -errno_of(e.kind)
    ino_rename(x, y, dirx)
    return 0

func sys_readlinkat(g, a):
    let path = cstr(g, a[1])
    if path == nil:
        return -EFAULT
    let p = at_path(g, a[0], path, false)
    if p == nil:
        return -EBADF
    return readlink_path(g, p, a[2], a[3])

func readlink_path(g, p, buf, size):
    if p.starts_with("/sys/dev/char/") and p.ends_with("/device/subsystem"):
        let tb0 = sslcore.from_str("../../../../bus/pci")
        let n0 = imin(len(tb0), size)
        let r0 = wr(g, buf, tb0.slice(0, n0))
        return r0 if r0 < 0 else n0
    if p == "/proc/self/exe":
        let b = sslcore.from_str(g.exe)
        let n = imin(len(b), size)
        let r = wr(g, buf, b.slice(0, n))
        return r if r < 0 else n
    if p.starts_with("/proc/self/fd/"):
        let ff = g.fds[to_int(p.slice(14))]
        if ff == nil:
            return -ENOENT
        let tgt = ff.path if (ff.kind == "file" or ff.kind == "dir" or ff.kind == "mem") else ("pipe:[" .. to_string(len(ff.kind)) .. "]" if ff.kind == "pipe" else ("socket:[1]" if ff.kind == "sock" else ("/dev/ptmx" if ff.kind == "ptm" else ("/dev/pts/" .. to_string(ff.pty.n) if ff.kind == "pts" else "/dev/null"))))
        let tb = sslcore.from_str(tgt)
        let n2 = imin(len(tb), size)
        let r2 = wr(g, buf, tb.slice(0, n2))
        return r2 if r2 < 0 else n2
    if not p.starts_with("/proc"):
        let tt = nil
        try:
            tt = fs.readlink(p)
        catch e:
            return -errno_of(e.kind) if e.kind != "EINVAL" else -EINVAL
        let tb2 = sslcore.from_str(tt)
        let n3 = imin(len(tb2), size)
        let r3 = wr(g, buf, tb2.slice(0, n3))
        return r3 if r3 < 0 else n3
    if p == "/proc/self/cwd":
        let b = sslcore.from_str(g.cwd)
        let n = imin(len(b), size)
        let r = wr(g, buf, b.slice(0, n))
        return r if r < 0 else n
    return -EINVAL

func sys_faccessat2(g, a):
    let path = cstr(g, a[1])
    if path == nil:
        return -EFAULT
    let p = at_path(g, a[0], path)
    if p == nil:
        return -EBADF
    try:
        return 0 if fs.exists(p) else -ENOENT
    catch e:
        return -errno_of(e.kind)

func sys_dup3(g, a):
    if a[0] == a[1]:
        return -EINVAL
    let r = sys_dup2(g, a)
    if r >= 0 and (a[2] & 0o2000000) != 0:
        g.cx[r] = true
    return r

func sys_statx(g, a):
    let path = cstr(g, a[1])
    if path == nil:
        return -EFAULT
    let kind = "file"
    let size = 0
    let mtime = 0
    let special = false
    if path == "" and (a[2] & 0x1000) != 0:
        let f = g.fds[a[0]]
        if f == nil:
            return -EBADF
        if f.kind == "console" or f.kind == "stdin" or f.kind == "null" or f.kind == "zero" or f.kind == "random" or f.kind == "pipe":
            special = true
        else:
            path = f.path
    else:
        path = at_path(g, a[0], path)
        if path == nil:
            return -EBADF
    if not special:
        try:
            let st = fs.stat(path)
            kind = st.kind
            size = st.size
            mtime = st.mtime
        catch e:
            return -errno_of(e.kind)
    let b = []
    for i in range(256):
        b.append(0)
    put32(b, 0, 0xfff)
    put32(b, 4, 4096)
    put32(b, 16, 2 if kind == "dir" else 1)
    put16(b, 28, 0o20620 if special else (0o40755 if kind == "dir" else 0o100644))
    put64(b, 32, path_ino(path))
    put64(b, 40, size)
    put64(b, 48, (size + 511) // 512)
    for o in [64, 80, 96, 112]:
        put64(b, o, mtime)
    return wr(g, a[4], sslcore.concat([b]))

func sys_getrlimit(g, a):
    return sys_prlimit64(g, [0, a[0], 0, a[1]])

func sys_time(g, a):
    let t = realtime_us() // 1000000
    if a[0] != 0:
        let b = []
        for i in range(8):
            b.append(0)
        put64(b, 0, t)
        wr(g, a[0], sslcore.concat([b]))
    return t

func sys_times(g, a):
    if a[0] != 0:
        let b = []
        for i in range(32):
            b.append(0)
        wr(g, a[0], sslcore.concat([b]))
    return psys.ms() // 10

func sys_getrusage(g, a):
    let b = []
    for i in range(144):
        b.append(0)
    return wr(g, a[1], sslcore.concat([b]))

func sys_clock_getres(g, a):
    if a[1] != 0:
        let b = []
        for i in range(16):
            b.append(0)
        put64(b, 8, 1000000)
        return wr(g, a[1], sslcore.concat([b]))
    return 0

func sys_prctl(g, a):
    if a[0] == 15:                    # PR_SET_NAME: the thread name, 15 characters
        g.comm = cstr(g, a[1])
        return 0
    if a[0] == 16:                    # PR_GET_NAME
        let n = g.comm ?? "linux"
        let b = []
        for i in range(16):
            b.append(0)
        let t = sslcore.from_str(n)
        for i in range(imin(len(t), 15)):
            b[i] = t[i]
        return wr(g, a[1], sslcore.concat([b]))
    if a[0] == 21:                    # PR_GET_SECCOMP
        return seccomp_mode[g.pid] ?? 0
    if a[0] == 22:                    # PR_SET_SECCOMP: accepted, not enforced
        if a[1] != 1 and a[1] != 2:
            return -EINVAL
        seccomp_mode[g.pid] = a[1]
        return 0
    if a[0] == 38:                    # PR_SET_NO_NEW_PRIVS
        if a[1] != 1:
            return -EINVAL
        no_new_privs[g.pid] = 1
        return 0
    if a[0] == 39:                    # PR_GET_NO_NEW_PRIVS
        return no_new_privs[g.pid] ?? 0
    return 0

func sys_getgroups(g, a):
    return 0

func sys_umask(g, a):
    return 0o22

func sys_getcpu(g, a):
    if a[0] != 0:
        wr(g, a[0], sslcore.concat([[0, 0, 0, 0]]))
    if a[1] != 0:
        wr(g, a[1], sslcore.concat([[0, 0, 0, 0]]))
    return 0

func sys_getresuid(g, a):
    for i in range(3):
        wr(g, a[i], sslcore.concat([[0, 0, 0, 0]]))
    return 0

func sys_close_range(g, a):
    for fd in range(a[0], imin(a[1], 4096) + 1):
        let f = g.fds[fd]
        if f != nil:
            g.fds[fd] = nil
            g.cx[fd] = nil
            fclose(f)
    return 0

func sys_sendfile(g, a):
    let out = g.fds[a[0]]
    let inp = g.fds[a[1]]
    if out == nil or inp == nil:
        return -EBADF
    let off = -1
    if a[2] != 0:
        let ob = rd(g, a[2], 8)
        if ob == nil:
            return -EFAULT
        off = u64(ob, 0)
    let data = do_read(g, inp, a[3], off)
    if type(data) == "int":
        return data
    let r = do_write(g, out, data)
    if r < 0:
        return r
    if a[2] != 0:
        let nb = []
        for i in range(8):
            nb.append(0)
        put64(nb, 0, off + r)
        wr(g, a[2], sslcore.concat([nb]))
    elif inp.kind == "file":
        inp.pos += r
    return r

func sys_copy_file_range(g, a):
    let inp = g.fds[a[0]]
    let out = g.fds[a[2]]
    if inp == nil or out == nil:
        return -EBADF
    let data = do_read(g, inp, a[4], -1)
    if type(data) == "int":
        return data
    if inp.kind == "file":
        inp.pos += len(data)
    return do_write(g, out, data)

func sys_noop_ok(g, a):
    return 0

# ================= more everyday system calls: attributes, times, locks, priorities, capabilities, signalfd, mmsg, splice =================
func path_of_fd_or_path(g, dirfd, pathaddr, flags):
    if pathaddr != 0:
        let path = cstr(g, pathaddr)
        if path == nil:
            return -EFAULT
        if path == "" and (flags & 0x1000) != 0 and i32(dirfd) != AT_FDCWD:    # AT_EMPTY_PATH: the descriptor itself
            let f = g.fds[i32(dirfd)]
            return f.path if f != nil and f.path != nil else -EBADF
        let p = at_path(g, dirfd, path, (flags & 0x100) == 0)
        return p if p != nil else -EBADF
    let f = g.fds[i32(dirfd)]
    if f == nil:
        return -EBADF
    return f.path if f.path != nil else -EINVAL

func do_chmod(p, mode):
    try:
        links_changed()
        fs.chmod(p, mode & 0o7777)
    catch e:
        return -errno_of(e.kind)
    ino_event(p, IN_ATTRIB)
    return 0

func sys_chmod(g, a):
    let p = path_of_fd_or_path(g, AT_FDCWD, a[0], 0)
    return p if type(p) == "int" else do_chmod(p, a[1])

func sys_fchmod(g, a):
    let f = g.fds[a[0]]
    if f == nil:
        return -EBADF
    if f.path == nil:
        return 0
    return do_chmod(f.path, a[1])

func sys_fchmodat(g, a):
    let p = path_of_fd_or_path(g, a[0], a[1], 0)
    return p if type(p) == "int" else do_chmod(p, a[2])

func do_utime(p, at, mt):
    try:
        links_changed()
        fs.utime(p, at, mt)
    catch e:
        return -errno_of(e.kind)
    ino_event(p, IN_ATTRIB)
    return 0

const UTIME_NOW = 0x3fffffff
const UTIME_OMIT = 0x3ffffffe

# utimensat(dirfd, path, times[2], flags)
func sys_utimensat(g, a):
    let p = path_of_fd_or_path(g, a[0], a[1], a[3])
    if type(p) == "int":
        return p
    let now = now_us() // 1000000
    let at = now
    let mt = now
    if a[2] != 0:
        let tb = rd(g, a[2], 32)
        if tb == nil:
            return -EFAULT
        at = u64(tb, 0)
        mt = u64(tb, 16)
        let an = u64(tb, 8)
        let mn = u64(tb, 24)
        if an == UTIME_NOW:
            at = now
        elif an == UTIME_OMIT:
            at = nil
        if mn == UTIME_NOW:
            mt = now
        elif mn == UTIME_OMIT:
            mt = nil
    return do_utime(p, at, mt)

# utimes(path, struct timeval[2])
func sys_utimes(g, a):
    let p = path_of_fd_or_path(g, AT_FDCWD, a[0], 0)
    if type(p) == "int":
        return p
    let now = now_us() // 1000000
    if a[1] == 0:
        return do_utime(p, now, now)
    let tb = rd(g, a[1], 32)
    if tb == nil:
        return -EFAULT
    return do_utime(p, u64(tb, 0), u64(tb, 16))

# utime(path, struct utimbuf{actime, modtime})
func sys_utime(g, a):
    let p = path_of_fd_or_path(g, AT_FDCWD, a[0], 0)
    if type(p) == "int":
        return p
    let now = now_us() // 1000000
    if a[1] == 0:
        return do_utime(p, now, now)
    let tb = rd(g, a[1], 16)
    if tb == nil:
        return -EFAULT
    return do_utime(p, u64(tb, 0), u64(tb, 8))

func sys_getpriority(g, a):
    return 20                          # the kernel's encoding of nice 0

func sys_sched_getparam(g, a):
    if a[1] != 0:
        wr(g, a[1], sslcore.concat([[0, 0, 0, 0]]))
    return 0

# capabilities: the program runs as root with every capability
func sys_capget(g, a):
    if a[1] == 0:
        return 0
    let b = []
    for i in range(24):
        b.append(0)
    for w in [0, 12]:                  # effective and permitted of both 32-bit words: all capabilities
        for i in range(8):
            b[w + i] = 255
    wr(g, a[1], sslcore.concat([b]))
    return 0

# ---- extended attributes: kept in memory per path (they do not survive a reboot and do not follow a rename) ----
let xattrs = {}                        # path -> {name: bytes}

# mode 0: path, 1: path without following a link, 2: a descriptor
func xattr_path(g, mode, a):
    let p = path_of_fd_or_path(g, a[0] if mode == 2 else AT_FDCWD, 0 if mode == 2 else a[0], 0x100 if mode == 1 else 0)
    if type(p) == "int":
        return p
    try:
        fs.stat(p)
    catch e:
        return -errno_of(e.kind)
    return p

func xattr_name(g, addr):
    let n = cstr(g, addr)
    if n == nil:
        return -EFAULT
    if n == "" or len(n) > 255:
        return -ERANGE if n != "" else -EINVAL
    if not (n.starts_with("user.") or n.starts_with("trusted.") or n.starts_with("security.") or n.starts_with("system.")):
        return -95                     # ENOTSUP
    return n

func xattr_set(g, mode, a):
    let p = xattr_path(g, mode, a)
    if type(p) == "int":
        return p
    let n = xattr_name(g, a[1])
    if type(n) == "int":
        return n
    if a[3] > 65536:
        return -7                      # E2BIG
    let v = rd(g, a[2], a[3]) if a[3] > 0 else []
    if v == nil:
        return -EFAULT
    let m = xattrs[p]
    if m == nil:
        m = {}
        xattrs[p] = m
    let have = m[n] != nil
    if (a[4] & 1) != 0 and have:       # XATTR_CREATE
        return -EEXIST
    if (a[4] & 2) != 0 and not have:   # XATTR_REPLACE
        return -61
    m[n] = v
    return 0

func xattr_get(g, mode, a):
    let p = xattr_path(g, mode, a)
    if type(p) == "int":
        return p
    let n = xattr_name(g, a[1])
    if type(n) == "int":
        return -61 if n == -95 else n
    let m = xattrs[p]
    let v = m[n] if m != nil else nil
    if v == nil:
        return -61                     # ENODATA
    if a[3] == 0:
        return len(v)
    if a[3] < len(v):
        return -ERANGE
    let r = wr(g, a[2], sslcore.concat([v]))
    return r if r < 0 else len(v)

func xattr_list(g, mode, a):
    let p = xattr_path(g, mode, a)
    if type(p) == "int":
        return p
    let out = []
    let m = xattrs[p]
    if m != nil:
        for n in keys(m):
            if m[n] == nil:
                continue
            for ch in sslcore.from_str(n):
                out.append(ch)
            out.append(0)
    if a[2] == 0:
        return len(out)
    if a[2] < len(out):
        return -ERANGE
    if len(out) > 0:
        let r = wr(g, a[1], sslcore.concat([out]))
        if r < 0:
            return r
    return len(out)

func xattr_remove(g, mode, a):
    let p = xattr_path(g, mode, a)
    if type(p) == "int":
        return p
    let n = xattr_name(g, a[1])
    if type(n) == "int":
        return -61 if n == -95 else n
    let m = xattrs[p]
    if m == nil or m[n] == nil:
        return -61
    m[n] = nil
    return 0

# NUMA: one node, one policy. The calls are accepted and report the default policy
func sys_get_mempolicy(g, a):
    if a[0] != 0:
        wr(g, a[0], sslcore.concat([[0, 0, 0, 0]]))
    return 0

func sys_restart_syscall(g, a):
    return -4                          # EINTR

func sys_pkey_alloc(g, a):
    return -28                         # ENOSPC: no protection keys

func sys_pkey_mprotect(g, a):
    return sys_mprotect(g, [a[0], a[1], a[2]])

func sys_enotsup(g, a):
    return -95


# ---- seccomp: a filter is checked and accepted but NOT enforced (a program that sandboxes itself runs, without the sandbox) ----

func sys_seccomp(g, a):
    let op = a[0]
    if op == 0:                                   # SECCOMP_SET_MODE_STRICT
        if a[1] != 0:
            return -EINVAL
        seccomp_mode[g.pid] = 1
        return 0
    if op == 1:                                   # SECCOMP_SET_MODE_FILTER
        if (a[1] & ~0x37) != 0 or (a[1] & 8) != 0:
            return -EINVAL                        # unknown flags; no notification fd (SECCOMP_FILTER_FLAG_NEW_LISTENER)
        let fp = rd(g, a[2], 16)
        if fp == nil:
            return -EFAULT
        let n = u16(fp, 0)
        if n == 0 or n > 4096:
            return -EINVAL
        if rd(g, u64(fp, 8), n * 8) == nil:
            return -EFAULT
        seccomp_mode[g.pid] = 2
        return 0
    if op == 2:                                   # SECCOMP_GET_ACTION_AVAIL
        let ab = rd(g, a[2], 4)
        if ab == nil:
            return -EFAULT
        let act = u32(ab, 0)
        for k in [0x80000000, 0, 0x30000, 0x50000, 0x7ff00000, 0x7ffc0000, 0x7fff0000]:
            if act == k:
                return 0
        return -95
    if op == 3:                                   # SECCOMP_GET_NOTIF_SIZES: seccomp_notif, seccomp_notif_resp, seccomp_data
        let b = [0, 0, 0, 0, 0, 0]
        put16(b, 0, 80)
        put16(b, 2, 24)
        put16(b, 4, 64)
        return wr(g, a[2], sslcore.concat([b]))
    return -EINVAL

# kcmp(pid1, pid2, type, idx1, idx2): 0 when the two are the same thing, 1 / 2 for an order
func sys_kcmp(g, a):
    let p1 = guests[i32(a[0])]
    let p2 = guests[i32(a[1])]
    if p1 == nil or p2 == nil:
        return -3
    let ty = a[2]
    if ty == 0:                                   # KCMP_FILE
        let f1 = p1.fds[i32(a[3])]
        let f2 = p2.fds[i32(a[4])]
        if f1 == nil or f2 == nil:
            return -EBADF
        return 0 if f1 == f2 else 1
    if ty >= 1 and ty <= 6:                       # VM, FILES, FS, SIGHAND, IO, SYSVSEM: threads of one program share them, programs do not
        return 0 if p1 == p2 else 1
    if ty == 7:
        return -EINVAL
    return -EINVAL

func sys_pidfd_getfd(g, a):
    let f = g.fds[i32(a[0])]
    if f == nil or f.kind != "pidfd":
        return -EBADF
    if a[2] != 0:
        return -EINVAL
    let t = guests[f.pid]
    if t == nil:
        return -3
    let o = t.fds[i32(a[1])]
    if o == nil:
        return -EBADF
    let n = g.alloc_fd(o)
    g.cx[n] = true
    return n

# process_madvise: the advice is a hint, so this only checks the descriptor and counts the bytes
func sys_process_madvise(g, a):
    let f = g.fds[i32(a[0])]
    if f == nil or f.kind != "pidfd":
        return -EBADF
    if a[4] != 0 or a[2] > 1024:
        return -EINVAL
    let iov = rd(g, a[1], a[2] * 16)
    if iov == nil:
        return -EFAULT
    let total = 0
    for i in range(a[2]):
        total += u64(iov, i * 16 + 8)
    return total

func sys_process_mrelease(g, a):
    let f = g.fds[i32(a[0])]
    if f == nil or f.kind != "pidfd":
        return -EBADF
    if a[1] != 0:
        return -EINVAL
    return -EINVAL if guests[f.pid] != nil else 0     # only a process that is exiting can be released

func sys_memfd_secret(g, a):
    if (a[0] & ~0o2000000) != 0:
        return -EINVAL
    let n = sys_memfd_create(g, [0, 0])
    if type(n) == "int" and n >= 0 and (a[0] & 0o2000000) != 0:
        g.cx[n] = true
    return n

# futex_waitv for one futex (a wait on several at once is not supported): struct futex_waitv {u64 val; u64 uaddr; u32 flags; u32 pad}
func sys_futex_waitv(g, a):
    if a[1] != 1 or a[2] != 0:
        return -EINVAL
    let w = rd(g, a[0], 24)
    if w == nil:
        return -EFAULT
    if (u32(w, 16) & 3) != 2:
        return -EINVAL
    return sys_futex(g, [u64(w, 8), 9, u64(w, 0), a[3], 0, 0xffffffff])

func sys_membarrier(g, a):
    return 0

# ---- signalfd: signals read as records ----
func signalfd_avail(f):
    let gg = f.guest
    return ((tpend[cur_tid] ?? 0) | gg.pend) & f.mask

func signalfd_read(g, f, buf, n):
    if n < 128:
        return -EINVAL
    let tid = cur_tid
    func check():
        let avail = ((tpend[tid] ?? 0) | g.pend) & f.mask
        if avail == 0:
            return nil
        let out = []
        let got = 0
        for sig in range(1, 65):
            if got * 128 + 128 > n:
                break
            if (avail & sigbit(sig)) != 0:
                if (tpend[tid] ?? 0) & sigbit(sig) != 0:
                    tpend[tid] = tpend[tid] & ~sigbit(sig)
                else:
                    g.pend = g.pend & ~sigbit(sig)
                let si = []
                for i in range(128):
                    si.append(0)
                put32(si, 0, sig)
                put32(si, 12, g.pid)             # ssi_pid: the sender is not tracked
                out.append(si)
                got += 1
        if got == 0:
            return nil
        let e = wr(g, buf, sslcore.concat(out))
        return e if e < 0 else got * 128
    let r = check()
    if r != nil:
        return r
    if f.nonblock:
        return -EAGAIN
    waiters.append([tid, check, 0, -EAGAIN])
    blocked[tid] = () => cancel_waiter(tid)
    return nil

# signalfd4(fd, mask, size, flags)
func sys_signalfd4(g, a):
    let mb = rd(g, a[1], 8)
    if mb == nil:
        return -EFAULT
    let mask = u64(mb, 0)
    let fd = i32(a[0])
    if fd != -1:
        let f = g.fds[fd]
        if f == nil or f.kind != "signalfd":
            return -EINVAL
        f.mask = mask
        return fd
    let nfd = g.alloc_fd({kind: "signalfd", mask: mask, guest: g, nonblock: (a[3] & 0o4000) != 0})
    if (a[3] & 0o2000000) != 0:
        g.cx[nfd] = true
    return nfd

# sendmmsg / recvmmsg: struct mmsghdr = msghdr (56 bytes) + msg_len (4 bytes), 64 bytes in all
func sys_sendmmsg(g, a):
    let n = imin(a[2], 1024)
    for i in range(n):
        let r = sys_sendmsg(g, [a[0], a[1] + 64 * i, a[3]])
        if r == nil:
            return nil                 # the call blocked: it is retried as a whole
        if r < 0:
            return i if i > 0 else r
        let lb = []
        for k in range(4):
            lb.append(0)
        put32(lb, 0, r)
        wr(g, a[1] + 64 * i + 56, sslcore.concat([lb]))
    return n

func sys_recvmmsg(g, a):
    let n = imin(a[2], 1024)
    for i in range(n):
        let r = sys_recvmsg(g, [a[0], a[1] + 64 * i, (a[3] | 0x40) if i > 0 else a[3]])
        if r == nil:
            return nil
        if r < 0:
            return i if i > 0 else r
        let lb = []
        for k in range(4):
            lb.append(0)
        put32(lb, 0, r)
        wr(g, a[1] + 64 * i + 56, sslcore.concat([lb]))
    return n

# splice(fd_in, off_in, fd_out, off_out, len, flags): the bytes go through linuxd
func sys_splice(g, a):
    let inp = g.fds[a[0]]
    let out = g.fds[a[2]]
    if inp == nil or out == nil:
        return -EBADF
    let off = -1
    if a[1] != 0:
        let ob = rd(g, a[1], 8)
        if ob == nil:
            return -EFAULT
        off = u64(ob, 0)
    let data = do_read(g, inp, a[4], off)
    if type(data) == "int":
        return data
    let r = do_write(g, out, data)
    if r < 0:
        return r
    if a[1] != 0:
        let nb = []
        for i in range(8):
            nb.append(0)
        put64(nb, 0, off + r)
        wr(g, a[1], sslcore.concat([nb]))
    elif inp.kind == "file":
        inp.pos += r
    return r

func sys_rt_tgsigqueueinfo(g, a):
    return sys_tgkill(g, [a[0], a[1], a[2]])

# ---- readiness: poll, select, epoll, eventfd ----
const POLLIN = 1
const POLLOUT = 4
const POLLERR = 8
const POLLHUP = 16


# block the calling thread until check() gives a result (not nil), or the timeout; timeout_ms < 0: for ever, 0: do not wait
# ---- what a blocked call waits for: change counters. An object that can change what a call sees carries `ev`, a counter that touch() raises; a waiter with a watch list is looked at again only when
# one of those counters moved, its time is up, or (as a safety net against a change nobody touched) every 50 ms. A waiter without a watch list is looked at after every message, as before.
let net_obj = {ev: 0}                  # the network stack: frames came in (TCP and UDP sockets watch it)
const FORCE_MS = 50

let touches = 0           # all touch() calls: when it has not moved since the last look, no watched waiter needs a new look (until its time comes)
let rc_seen = -1
let rc_next = 0           # the earliest time a watched waiter must be looked at anyway (0 = nothing waits)
let rc_always = false     # there is a waiter without a watch list: it is looked at after every message

func touch(o):
    o.ev = (o.ev ?? 0) + 1
    touches += 1

# the object whose counter covers the readiness of description f: an object, false (it never changes: files), or nil (unknown: the waiter is always looked at)
func watch_of(f):
    let k = f.kind
    if k == "pipe":
        return f.pipe
    if k == "sock":
        return net_obj if (f.conn != nil or f.usock != nil or f.tl != nil) else f
    if k == "eventfd" or k == "epoll" or k == "inotify":
        return f
    if k == "mq":
        return f.q
    if k == "file" or k == "null" or k == "zero" or k == "random" or k == "dir" or k == "mem" or k == "console" or k == "stdin":
        return false
    return nil

# the watch list of some descriptions: [object, ...] or nil when one of them is of a kind that is not tracked
func watch_list(fds):
    let out = []
    for f in fds:
        let o = watch_of(f)
        if o == nil:
            return nil
        if o != false:
            out.append(o)
            if f.kind == "sock" and o == net_obj:
                out.append(f)
    return out

func snapshot(objs):
    let v = []
    for o in objs:
        v.append(o.ev ?? 0)
    return v

func moved(objs, vers):
    for i in range(len(objs)):
        if (objs[i].ev ?? 0) != vers[i]:
            return true
    return false

# `watch` is a function that gives the watch list (or nil) when called
func block(check, timeout_ms, tres, watch = nil):
    let objs = watch() if watch != nil else nil
    let vers = snapshot(objs) if objs != nil else nil
    let r = check()
    if r != nil:
        return r
    if timeout_ms == 0:
        return tres
    let now = psys.ms()
    waiters.append([cur_tid, check, 0 if timeout_ms < 0 else now + timeout_ms, tres, watch, objs, vers, now + FORCE_MS])
    if objs == nil:
        rc_always = true
    else:
        let due = now + FORCE_MS
        if timeout_ms >= 0 and now + timeout_ms < due:
            due = now + timeout_ms
        if rc_next == 0 or due < rc_next:
            rc_next = due
    let tid = cur_tid
    blocked[tid] = () => cancel_waiter(tid)
    return nil

func recheck():
    if len(waiters) == 0:
        return nil
    let now = psys.ms()
    if not rc_always and touches == rc_seen and now < rc_next:
        return nil                     # nothing changed and no waiter is due
    rc_seen = touches
    let always = false
    let next_due = 0
    let keep = []
    let list = waiters
    waiters = []
    for w in list:
        if tmap[w[0]] == nil:
            continue
        if len(w) > 5 and w[5] != nil and now < w[7] and (w[2] == 0 or now < w[2]) and not moved(w[5], w[6]):
            keep.append(w)
            continue
        let objs = nil
        let vers = nil
        if len(w) > 5 and w[4] != nil:
            objs = w[4]()
            vers = snapshot(objs) if objs != nil else nil
        let r = w[1]()
        if r == nil and w[2] != 0 and now >= w[2]:
            r = w[3]
        if r != nil:
            reply(w[0], r)
        else:
            if len(w) > 5:
                w[5] = objs
                w[6] = vers
                w[7] = now + FORCE_MS
            keep.append(w)
    for w in waiters:
        keep.append(w)
    waiters = keep
    for w in waiters:                  # when must the next look be: any waiter without a watch list needs one at every message
        if len(w) <= 5 or w[5] == nil:
            always = true
        else:
            let due = w[7]
            if w[2] != 0 and w[2] < due:
                due = w[2]
            if next_due == 0 or due < next_due:
                next_due = due
    rc_always = always
    rc_next = next_due

func waiter_deadline():
    let best = 0
    let now = psys.ms()
    for w in waiters:
        if w[2] != 0:
            let d = imax(1, w[2] - now)
            if best == 0 or d < best:
                best = d
        if len(w) > 7 and w[5] != nil:
            let df = imax(1, w[7] - now)
            if best == 0 or df < best:
                best = df
    return best

# which of POLLIN / POLLOUT / POLLHUP / POLLERR a descriptor has now
func fd_ready(f):
    let k = f.kind
    if k == "file" or k == "null" or k == "zero" or k == "random" or k == "dir" or k == "mem":
        return POLLIN | POLLOUT
    if k == "console":
        return POLLOUT
    if k == "stdin":
        return POLLIN
    if k == "pipe":
        let p = f.pipe
        if f.end == "r":
            let r = 0
            if p.size > 0:
                r = POLLIN
            if p.writers == 0:
                r = r | POLLHUP | POLLIN
            return r
        return POLLERR if p.readers == 0 else POLLOUT
    if k == "ptm":
        let pm = f.pty
        let rm = POLLOUT
        if pm.to_master.size > 0:
            rm = rm | POLLIN
        if pm.slaves == 0 and pm.slave_ever:
            rm = rm | POLLHUP
        return rm
    if k == "pts":
        let ps = f.pty
        let rs = POLLOUT if ps.master else (POLLOUT | POLLHUP)
        if ps.to_slave.size > 0 or ps.eof_pending:
            rs = rs | POLLIN
        if not ps.master:
            rs = rs | POLLIN
        return rs
    if k == "eventfd":
        return (POLLIN if f.count > 0 else 0) | POLLOUT
    if k == "inotify":
        return (POLLIN if len(f.q) > 0 else 0)
    if k == "mq":
        return (POLLIN if len(f.q.msgs) > 0 else 0) | (POLLOUT if len(f.q.msgs) < f.q.maxmsg else 0)
    if k == "uring":
        return 0
    if k == "pidfd":                         # readable once the process has ended
        return 0 if guests[f.pid] != nil else (POLLIN | POLLHUP)
    if k == "timerfd":
        timerfd_update(f)
        return POLLIN if f.count > 0 else 0
    if k == "signalfd":
        return POLLIN if signalfd_avail(f) != 0 else 0
    if k == "epoll":
        return POLLIN if len(epoll_ready(f, 1)) > 0 else 0
    if k == "sock":
        return sock_ready(f)
    return POLLIN | POLLOUT

func sys_poll_core(g, fds_addr, nfds, timeout_ms):
    if nfds > 4096:
        return -EINVAL
    # the descriptor list is read from the program once (a thread that waits in poll does not change it), not at every re-check: for a program on another CPU each read is a round trip
    let raw0 = rd(g, fds_addr, nfds * 8) if nfds > 0 else sslcore.concat([[]])
    if raw0 == nil:
        return -EFAULT
    func check():
        let raw = raw0.slice(0, len(raw0))
        let count = 0
        let out = []
        for i in range(nfds):
            let fd = u32(raw, i * 8)
            if fd >= 2147483648:
                fd -= 4294967296
            let ev = u16(raw, i * 8 + 4)
            let rev = 0
            if fd >= 0:
                let f = g.fds[fd]
                if f == nil:
                    rev = 32          # POLLNVAL
                else:
                    rev = fd_ready(f) & (ev | POLLERR | POLLHUP)
            if rev != 0:
                count += 1
            put16(raw, i * 8 + 6, rev)
        if count == 0:
            return nil
        wr(g, fds_addr, raw)
        return count
    let pfds = []
    for i in range(nfds):
        let fd0 = u32(raw0, i * 8)
        if fd0 < 2147483648:
            pfds.append(fd0)
    func watch():
        let fl = []
        for fd in pfds:
            let wf = g.fds[fd]
            if wf != nil:
                fl.append(wf)
        return watch_list(fl)
    return block(check, timeout_ms, 0, watch)

func sys_poll(g, a):
    let t = a[2]
    if t >= 2147483648:
        t -= 4294967296
    if t < 0 and a[2] != 0:
        t = -1
    return sys_poll_core(g, a[0], a[1], t)

func ts_ms(g, addr):
    if addr == 0:
        return -1
    let ts = rd(g, addr, 16)
    if ts == nil:
        return nil
    return u64(ts, 0) * 1000 + (u64(ts, 8) + 999999) // 1000000

func sys_ppoll(g, a):
    let t = ts_ms(g, a[2])
    if t == nil:
        return -EFAULT
    return sys_poll_core(g, a[0], a[1], t)

func fdset_get(raw, i):
    return (raw[i // 8] >> (i % 8)) & 1

func sys_select_core(g, nfds, rp, wp, ep, timeout_ms):
    let nbytes = (nfds + 7) // 8
    let rr = rd(g, rp, nbytes) if rp != 0 else nil
    let wrr = rd(g, wp, nbytes) if wp != 0 else nil
    func check():
        let outr = []
        let outw = []
        for i in range(nbytes):
            outr.append(0)
            outw.append(0)
        let count = 0
        for fd in range(nfds):
            let f = g.fds[fd]
            if rr != nil and fdset_get(rr, fd) == 1:
                if f == nil:
                    return -EBADF
                if (fd_ready(f) & (POLLIN | POLLHUP)) != 0:
                    outr[fd // 8] = outr[fd // 8] | (1 << (fd % 8))
                    count += 1
            if wrr != nil and fdset_get(wrr, fd) == 1:
                if f == nil:
                    return -EBADF
                if (fd_ready(f) & POLLOUT) != 0:
                    outw[fd // 8] = outw[fd // 8] | (1 << (fd % 8))
                    count += 1
        if count == 0:
            return nil
        if rp != 0:
            wr(g, rp, sslcore.concat([outr]))
        if wp != 0:
            wr(g, wp, sslcore.concat([outw]))
        if ep != 0:
            wr(g, ep, sslcore.concat([zeros(nbytes)]))
        return count
    func watch():
        let fl = []
        for fd in range(nfds):
            if (rr != nil and fdset_get(rr, fd) == 1) or (wrr != nil and fdset_get(wrr, fd) == 1):
                let wf = g.fds[fd]
                if wf != nil:
                    fl.append(wf)
        return watch_list(fl)
    return block(check, timeout_ms, 0, watch)

func zeros(n):
    let z = []
    for i in range(n):
        z.append(0)
    return z

func sys_select(g, a):
    let t = -1
    if a[4] != 0:
        let tv = rd(g, a[4], 16)
        if tv == nil:
            return -EFAULT
        t = u64(tv, 0) * 1000 + u64(tv, 8) // 1000
    let r = sys_select_core(g, a[0], a[1], a[2], a[3], t)
    if r == 0 and a[1] != 0:
        wr(g, a[1], sslcore.concat([zeros((a[0] + 7) // 8)]))
    return r

func sys_pselect6(g, a):
    let t = ts_ms(g, a[4])
    if t == nil:
        return -EFAULT
    let r = sys_select_core(g, a[0], a[1], a[2], a[3], t)
    if r == 0 and a[1] != 0:
        wr(g, a[1], sslcore.concat([zeros((a[0] + 7) // 8)]))
    return r

# epoll: a set of watched descriptors; level triggered
func sys_epoll_create(g, a):
    return g.alloc_fd({kind: "epoll", watches: {}})

func sys_epoll_ctl(g, a):
    let ep = g.fds[a[0]]
    if ep == nil or ep.kind != "epoll":
        return -EBADF
    let f = g.fds[a[2]]
    if f == nil:
        return -EBADF
    if a[1] == 2:
        ep.watches[a[2]] = nil
        touch(ep)
        return 0
    let ev = rd(g, a[3], 12)
    if ev == nil:
        return -EFAULT
    if a[1] == 1 and ep.watches[a[2]] != nil:
        return -EEXIST
    if a[1] == 3 and ep.watches[a[2]] == nil:
        return -ENOENT
    touch(ep)
    ep.watches[a[2]] = [u32(ev, 0), u64(ev, 4), f, 0, 0, false]       # events, user data, the description, (edge triggered:) the bits and the amount of data seen at the last look, (one-shot:) disarmed
    return 0

# how much a descriptor holds that a reader could take: a growing number means new data arrived (edge-triggered watches report that again)
func fd_sig(f):
    let k = f.kind
    let seq = 0
    if k == "pipe":
        return f.pipe.size * 1000003 + (f.pipe.seq ?? 0)
    if k == "sock":
        seq = (f.seq ?? 0)
        if f.conn != nil:                       # TCP: what is buffered, and whether the peer closed
            return seq + len(f.conn.rbuf) * 1000003 + (7919 if f.conn.fin_rcvd else 0)
        if f.usock != nil:                      # UDP
            return seq + len(f.usock.queue) * 1000003
        return seq + ((f.size ?? 0) + len(f.pkts ?? []) + len(f.msgs ?? [])) * 1000003 + (7919 if f.eof else 0)
    if k == "eventfd":
        return f.count * 1000003 + (f.seq ?? 0)
    return 0

func epoll_ready(ep, maxn):
    let out = []
    for fd in ep.watches:
        let w = ep.watches[fd]
        if w == nil or w[5] == true:
            continue
        let cur = fd_ready(w[2])
        let r = cur & (w[0] | POLLERR | POLLHUP)
        if (w[0] & 0x2000) != 0 and (cur & POLLHUP) != 0:
            r = r | 0x2000
        if (w[0] & (1 << 31)) != 0:                 # EPOLLET: a bit that has just come up, or more data than at the last look; not the same state again
            let sg = fd_sig(w[2])
            let fresh = (r & ~w[3]) != 0 or (r != 0 and sg != w[4])
            w[3] = r
            w[4] = sg
            if not fresh:
                continue
        if r != 0:
            out.append([r, w[1], fd])
            if len(out) >= maxn:
                break
    return out

# pidfd_open: a descriptor for a process; poll says when it has ended, pidfd_send_signal signals it
func sys_pidfd_open(g, a):
    let pid = i32(a[0])
    if pid <= 0 or a[1] != 0:
        return -EINVAL
    if guests[pid] == nil:
        return -3
    return g.alloc_fd({kind: "pidfd", pid: pid})

func sys_pidfd_send_signal(g, a):
    let f = g.fds[i32(a[0])]
    if f == nil or f.kind != "pidfd":
        return -EBADF
    let t = guests[f.pid]
    if t == nil:
        return -3
    if a[1] == 0:
        return 0
    return post_signal(t, 0, a[1], nil)

# openat2: struct open_how {flags, mode, resolve} (the resolve restrictions are not enforced)
func sys_openat2(g, a):
    if a[3] < 24:
        return -EINVAL
    let h = rd(g, a[2], 24)
    if h == nil:
        return -EFAULT
    return sys_openat(g, [a[0], a[1], u64(h, 0), u64(h, 8), 0, 0])

# epoll_pwait2: the timeout is a struct timespec (nil waits for ever)
func sys_epoll_pwait2(g, a):
    let t = ts_ms(g, a[3])
    if t == nil:
        return -EFAULT
    return sys_epoll_wait(g, [a[0], a[1], a[2], t & 0xFFFFFFFF, 0, 0])

# mknod / mknodat: regular files only; devices, FIFOs and sockets cannot be made on SprintFS
func do_mknod(g, dfd, pathaddr, mode):
    let path = cstr(g, pathaddr)
    if path == nil:
        return -EFAULT
    let kind = mode & 0o170000
    if kind != 0 and kind != 0o100000:
        return -1
    let p = at_path(g, dfd, path)
    if p == nil:
        return -EBADF
    let fd = open_cx(g, p, 0o301, mode & 0o7777)     # O_WRONLY | O_CREAT | O_EXCL
    if fd < 0:
        return fd
    return sys_close(g, [fd, 0, 0, 0, 0, 0])

func sys_mknod(g, a):
    return do_mknod(g, AT_FDCWD, a[0], a[1])

func sys_mknodat(g, a):
    return do_mknod(g, i32(a[0]), a[1], a[2])


func sys_epoll_wait(g, a):
    let ep = g.fds[a[0]]
    if ep == nil or ep.kind != "epoll":
        return -EBADF
    if a[2] <= 0:
        return -EINVAL
    let t = a[3]
    if t >= 2147483648:
        t -= 4294967296
    func check():
        let ready = epoll_ready(ep, a[2])
        if len(ready) == 0:
            return nil
        let b = []
        for i in range(12 * len(ready)):
            b.append(0)
        for i in range(len(ready)):
            put32(b, i * 12, ready[i][0])
            put64(b, i * 12 + 4, ready[i][1])
            let w = ep.watches[ready[i][2]]
            if (w[0] & (1 << 30)) != 0:        # EPOLLONESHOT: disarmed until EPOLL_CTL_MOD
                w[5] = true
        wr(g, a[1], sslcore.concat([b]))
        return len(ready)
    func watch():
        let fl = []
        for fd in ep.watches:
            let w = ep.watches[fd]
            if w != nil:
                fl.append(w[2])
        let l = watch_list(fl)
        if l == nil:
            return nil
        l.append(ep)
        return l
    return block(check, t, 0, watch)

func sys_eventfd(g, a):
    return g.alloc_fd({kind: "eventfd", count: a[0], sem: (a[1] & 1) != 0, nonblock: (a[1] & 0o4000) != 0})

func eventfd_read(g, f, buf):
    func check():
        if f.count == 0:
            return nil
        let v = 1 if f.sem else f.count
        f.count -= v
        let b = []
        for i in range(8):
            b.append(0)
        put64(b, 0, v)
        wr(g, buf, sslcore.concat([b]))
        return 8
    if f.count == 0 and (f.nonblock ?? false):
        return -11
    return block(check, -1, 0, () => [f])


# ---- timerfd: a descriptor that becomes readable when its timer expires (GLib/WebKit use it for their timeouts) ----
let timerfds = []

func sys_timerfd_create(g, a):
    let f = {kind: "timerfd", expire: 0, interval: 0, count: 0, nonblock: (a[1] & 0o4000) != 0}
    timerfds.append(f)
    return g.alloc_fd(f)

# fold the expirations that happened into the count
func timerfd_update(f):
    if f.expire == 0:
        return nil
    let now = now_us()
    if f.expire <= now:
        if f.interval > 0:
            let n = 1 + (now - f.expire) // f.interval
            f.count += n
            f.seq = (f.seq ?? 0) + 1
            touch(f)
            f.expire += n * f.interval
        else:
            f.count += 1
            f.seq = (f.seq ?? 0) + 1
            touch(f)
            f.expire = 0

# milliseconds until the earliest armed timer fires (0: none)
func timerfd_deadline():
    let best = 0
    if len(timerfds) == 0:
        return 0
    let nowus = now_us()
    for f in timerfds:
        if f.expire != 0:
            let d = imax(1, (f.expire - nowus + 999) // 1000)
            if best == 0 or d < best:
                best = d
    return best

func timerfd_spec(g, addr, interval_us, value_us):
    let b = []
    for i in range(32):
        b.append(0)
    put64(b, 0, interval_us // 1000000)
    put64(b, 8, (interval_us % 1000000) * 1000)
    put64(b, 16, value_us // 1000000)
    put64(b, 24, (value_us % 1000000) * 1000)
    return wr(g, addr, sslcore.concat([b]))

func sys_timerfd_settime(g, a):
    let f = g.fds[i32(a[0])]
    if f == nil or f.kind != "timerfd":
        return -EBADF
    let raw = rd(g, a[2], 32)
    if raw == nil:
        return -EFAULT
    if a[3] != 0:
        timerfd_update(f)
        let left = imax(0, f.expire - now_us()) if f.expire != 0 else 0
        let e = timerfd_spec(g, a[3], f.interval, left)
        if e < 0:
            return e
    let interval = u64(raw, 0) * 1000000 + u64(raw, 8) // 1000
    let value = u64(raw, 16) * 1000000 + u64(raw, 24) // 1000
    f.count = 0
    if value == 0:
        f.expire = 0
        f.interval = 0
    else:
        f.expire = value if (a[1] & 1) != 0 else now_us() + value
        f.interval = interval
    return 0

func sys_timerfd_gettime(g, a):
    let f = g.fds[i32(a[0])]
    if f == nil or f.kind != "timerfd":
        return -EBADF
    timerfd_update(f)
    return timerfd_spec(g, a[1], f.interval, imax(0, f.expire - now_us()) if f.expire != 0 else 0)

func timerfd_read(g, f, buf):
    func check():
        timerfd_update(f)
        if f.count == 0:
            return nil
        let b = []
        for i in range(8):
            b.append(0)
        put64(b, 0, f.count)
        f.count = 0
        wr(g, buf, sslcore.concat([b]))
        return 8
    return block(check, 0 if f.nonblock else -1, -11)

func eventfd_write(g, f, b):
    if len(b) < 8:
        return -EINVAL
    f.count += u64(b, 0)
    f.seq = (f.seq ?? 0) + 1
    touch(f)
    return 8




# ================= /proc and /dev (generated when opened) =================
func maps_text(g):
    let lines = []
    let regs = vmr.list(g.vm)
    for r in regs:
        let pr = ("r" if (r[2] & 4) != 0 else "-") .. ("w" if (r[2] & 2) != 0 else "-") .. ("x" if (r[2] & 1) != 0 else "-") .. "p"
        let line = padn(hexn(r[0]), 8) .. "-" .. padn(hexn(r[1]), 8) .. " " .. pr .. " 00000000 00:00 0"
        if r[3] != "":
            while len(line) < 73:
                line = line .. " "
            line = line .. r[3]
        lines.append(line)
    return lines.join("\n") .. "\n"

func base_name(p):
    let i = last_slash(p)
    return p.slice(i + 1)

func fmt_us(us):
    return to_string(us // 1000000) .. "." .. padn(to_string((us % 1000000) // 10000), 2)

func proc_text(g, path):
    let rest = path
    if path.starts_with("/proc/self/"):
        rest = path.slice(10)
    elif path.starts_with("/proc/" .. to_string(g.pid) .. "/"):
        rest = path.slice(6 + len(to_string(g.pid)))
    else:
        rest = nil
    if rest == "/maps":
        return maps_text(g)
    if rest == "/cmdline":
        let t = ""
        for a in g.argv:
            t = t .. a .. "\0"
        return t
    if rest == "/environ":
        let t = ""
        for a in g.envp:
            t = t .. a .. "\0"
        return t
    if rest == "/comm":
        return base_name(g.exe) .. "\n"
    if rest == "/status":
        let nm = base_name(g.exe)
        return "Name:\t" .. nm .. "\nState:\tR (running)\nTgid:\t" .. to_string(g.pid) .. "\nPid:\t" .. to_string(g.pid) .. "\nPPid:\t" .. to_string(g.parent if g.parent != 0 else 1) .. "\nUid:\t0\t0\t0\t0\nGid:\t0\t0\t0\t0\nThreads:\t" .. to_string(g.nthreads) .. "\nVmPeak:\t   20000 kB\nVmSize:\t   20000 kB\nVmRSS:\t    8000 kB\nSigQ:\t0/1024\nCpus_allowed:\t1\nCpus_allowed_list:\t0\n"
    if rest == "/stat":
        let nm = base_name(g.exe)
        let f = [to_string(g.pid), "(" .. nm .. ")", "R", to_string(g.parent if g.parent != 0 else 1), to_string(g.pid), to_string(g.pid), "0", "-1", "0", "0", "0", "0", "0", "0", "0", "0", "0", "20", "0", to_string(g.nthreads), "0", "0", "20000000", "2000", "18446744073709551615"]
        while len(f) < 52:
            f.append("0")
        return f.join(" ") .. "\n"
    if rest == "/limits":
        return "Limit                     Soft Limit           Hard Limit           Units     \nMax stack size            8388608              unlimited            bytes     \nMax open files            1024                 4096                 files     \n"
    if path == "/proc/cpuinfo":
        let n = cpu_count()
        let out = ""
        for i in range(n):
            out = out .. "processor\t: " .. to_string(i) .. "\nvendor_id\t: SprintOS\ncpu family\t: 6\nmodel\t\t: 1\nmodel name\t: SprintOS virtual CPU\ncpu MHz\t\t: 2000.000\ncache size\t: 1024 KB\nphysical id\t: 0\nsiblings\t: " .. to_string(n) .. "\ncore id\t\t: " .. to_string(i) .. "\ncpu cores\t: " .. to_string(n) .. "\nflags\t\t: fpu tsc msr pae cx8 apic sep cmov pat mmx fxsr sse sse2 syscall nx lm\nbogomips\t: 4000.00\nclflush size\t: 64\naddress sizes\t: 40 bits physical, 48 bits virtual\n\n"
        return out
    if path == "/proc/meminfo":
        let mi = gdev.mem_info()                      # [total, free] bytes of the machine (so programs such as the local AI size their memory use by the truth)
        let tot = to_string(mi[0] // 1024)
        let fr = to_string(mi[1] // 1024)
        return "MemTotal:       " .. tot .. " kB\nMemFree:        " .. fr .. " kB\nMemAvailable:   " .. fr .. " kB\nBuffers:            0 kB\nCached:         16384 kB\nSwapTotal:          0 kB\nSwapFree:           0 kB\n"
    if path == "/proc/version":
        return "Linux version 6.1.0-sprintos (sprint@sprintos) (Sprint) #1 SMP SprintOS\n"
    if path == "/proc/uptime":
        return fmt_us(psys.ms() * 1000) .. " " .. fmt_us(psys.ms() * 500) .. "\n"
    if path == "/proc/loadavg":
        return "0.00 0.00 0.00 1/" .. to_string(len(guests) + 1) .. " " .. to_string(g.pid) .. "\n"
    if path == "/proc/stat":
        let n = cpu_count()
        let st = "cpu  100 0 100 10000 0 0 0 0 0 0\n"
        for i in range(n):
            st = st .. "cpu" .. to_string(i) .. " 100 0 100 10000 0 0 0 0 0 0\n"
        return st .. "btime 1700000000\n"
    if path == "/proc/sys/vm/overcommit_memory":
        return "1\n"
    if path == "/proc/sys/kernel/pid_max":
        return "32768\n"
    if path == "/proc/sys/kernel/random/boot_id":
        return "00000000-0000-0000-0000-000000000001\n"
    return nil

# directories that exist only here: names of their entries
# the PCI device of the virtual GPU as sysfs shows it (what libdrm reads to find a device: /sys/dev/char/226:N/device/...)
const GPU_SLOT = "0000:00:02.0"
func sys_gpu_node(p):               # "/sys/dev/char/226:128/..." -> ["226:128", rest] or nil
    if not p.starts_with("/sys/dev/char/226:"):
        return nil
    let rest = p.slice(len("/sys/dev/char/"), len(p))
    let node = rest.split("/")[0]
    if node != "226:128" and node != "226:0":
        return nil
    return [node, rest.slice(len(node), len(rest))]

func sysfs_names(p):
    if p == "/sys":
        return ["dev"]
    if p == "/sys/dev":
        return ["char"]
    if p == "/sys/dev/char":
        return ["226:128", "226:0"]
    let n = sys_gpu_node(p)
    if n == nil:
        return nil
    if n[1] == "":
        return ["device", "uevent"]
    if n[1] == "/device":
        return ["vendor", "device", "subsystem_vendor", "subsystem_device", "revision", "class", "config", "uevent", "boot_vga", "subsystem", "drm"]
    if n[1] == "/device/drm":
        return ["renderD128" if n[0] == "226:128" else "card0"]
    return nil

func sysfs_text(p):
    let n = sys_gpu_node(p)
    if n == nil or not n[1].starts_with("/device/"):
        if n != nil and n[1] == "/uevent":
            return "MAJOR=226\nMINOR=" .. n[0].slice(4, len(n[0])) .. "\nDEVNAME=dri/" .. ("renderD128" if n[0] == "226:128" else "card0") .. "\n"
        return nil
    let f = n[1].slice(8, len(n[1]))
    if f == "vendor" or f == "subsystem_vendor":
        return "0x1af4\n"
    if f == "device":
        return "0x1050\n"
    if f == "subsystem_device":
        return "0x1100\n"
    if f == "revision":
        return "0x01\n"
    if f == "class":
        return "0x030000\n"
    if f == "boot_vga":
        return "1\n"
    if f == "uevent":
        return "DRIVER=virtio-pci\nPCI_CLASS=30000\nPCI_ID=1AF4:1050\nPCI_SUBSYS_ID=1AF4:1100\nPCI_SLOT_NAME=" .. GPU_SLOT .. "\nMODALIAS=pci:v00001AF4d00001050sv00001AF4sd00001100bc03sc00i00\n"
    if f == "config":                 # the first 64 bytes of the PCI configuration space, as text of raw bytes (see sysfs_bytes)
        return ""
    return nil

# the PCI configuration space of the GPU: vendor 1AF4, device 1050, revision 1, class 03:00:00, subsystem 1AF4:1100
func sysfs_config():
    let c = []
    for i in range(256):
        c.append(0)
    put16(c, 0, 0x1AF4)
    put16(c, 2, 0x1050)
    c[8] = 1
    c[11] = 3
    put16(c, 0x2c, 0x1AF4)
    put16(c, 0x2e, 0x1100)
    return sslcore.concat([c])

func vdir_names(g, path):
    let sn = sysfs_names(path)
    if sn != nil:
        return sn
    if path == "/dev/dri":
        return ["renderD128", "card0"]
    if path == "/proc":
        return ["self", "cpuinfo", "meminfo", "version", "uptime", "loadavg", "stat", "sys", to_string(g.pid)]
    if path == "/proc/self" or path == "/proc/" .. to_string(g.pid):
        return ["maps", "cmdline", "environ", "comm", "status", "stat", "limits", "fd", "cwd", "exe"]
    if path == "/proc/self/fd" or path == "/proc/" .. to_string(g.pid) .. "/fd":
        let out = []
        for fd in keys(g.fds):
            if g.fds[fd] != nil:
                out.append(to_string(fd))
        return out
    if path == "/proc/sys" or path == "/proc/sys/vm" or path == "/proc/sys/kernel":
        return ["vm", "kernel"] if path == "/proc/sys" else (["overcommit_memory"] if path == "/proc/sys/vm" else ["pid_max", "random"])
    if path == "/dev":
        return ["null", "zero", "urandom", "random", "tty", "console", "stdin", "stdout", "stderr", "fd", "dri"]
    return nil

# a /etc/resolv.conf of the volume that somebody wrote is the one programs get; the name server of the DHCP answer replaces a missing file, a broken link, and the file the C-OS packs carry
let resolv_virtual = nil
func resolv_is_virtual():
    if resolv_virtual == nil:
        resolv_virtual = true
        try:
            let t = sslcore.to_text(fs.read_bytes("/etc/resolv.conf"))
            if not t.contains("C-OS replaces this") and t.contains("nameserver"):
                resolv_virtual = false
        catch e:
            resolv_virtual = true
    return resolv_virtual

# open a generated file or directory: an fd, or nil when the path is not one of ours
func open_virtual(g, p):
    let names = vdir_names(g, p)
    if names != nil:
        let ents = [{kind: "dir", name: "."}, {kind: "dir", name: ".."}]
        for n in names:
            ents.append({kind: "dir" if (n == "self" or n == "fd" or n == "sys" or n == "vm" or n == "kernel" or n == "random" or n == to_string(g.pid) or n == "dev" or n == "char" or n == "device" or n == "drm" or n == "dri" or n.starts_with("226:")) else "file", name: n})
        return g.alloc_fd({kind: "dir", path: p, pos: 0, names: ents, virtual: true})
    if p == "/etc/resolv.conf" and net != nil and resolv_is_virtual():      # the name server this machine learnt by DHCP (the packs carry a file for other machines: 8.8.8.8, or a link to a service that is not here)
        let rc = "nameserver " .. netstack.ip_str(net.st.dns) .. "\noptions timeout:2 attempts:2\n"
        return g.alloc_fd({kind: "mem", path: p, pos: 0, data: sslcore.from_str(rc), readable: true, writable: false, append: false})
    if p.starts_with("/sys/dev/char/"):
        let sn = sys_gpu_node(p)
        if sn != nil and sn[1] == "/device/config":
            return g.alloc_fd({kind: "mem", path: p, pos: 0, data: sysfs_config(), readable: true, writable: false, append: false})
        let st = sysfs_text(p)
        if st == nil:
            return -ENOENT
        return g.alloc_fd({kind: "mem", path: p, pos: 0, data: sslcore.from_str(st), readable: true, writable: false, append: false})
    if p.starts_with("/proc/"):
        let t = proc_text(g, p)
        if verbose == "trace":
            log("proc " .. p .. " -> " .. to_string(len(t) if t != nil else -1) .. " bytes")
        if t == nil:
            return -ENOENT
        return g.alloc_fd({kind: "mem", path: p, pos: 0, data: sslcore.from_str(t), readable: true, writable: false, append: false})
    return nil

func virtual_stat_kind(g, p):
    if vdir_names(g, p) != nil:
        return "dir"
    if p.starts_with("/sys/dev/char/"):
        let sn = sys_gpu_node(p)
        if sn != nil and sn[1] == "/device/subsystem":
            return "symlink"
        if sn != nil and (sn[1] == "/device/config" or sysfs_text(p) != nil):
            return "file"
        return nil
    if p == "/etc/resolv.conf" and net != nil and resolv_is_virtual():
        return "file"
    if p.starts_with("/proc/") and proc_text(g, p) != nil:
        return "file"
    if p == "/proc/self/exe" or p == "/proc/self/cwd":
        return "symlink"
    return nil



# ================= the network: TCP/IP stack (netstack) over netd's frame interface =================
const EINPROGRESS = 115
const ETIMEDOUT = 110
const ECONNRESET = 104

let net_failed = false
let extra_inbox = []       # messages that arrived while the stack waited for netd (DHCP): the main loop serves them first

# netstack's link over netd: frames come in as "rx" notices, go out through the shared segment; nothing here blocks the server except the DHCP at start
class PushLink:
    let pid = 0
    let seg = nil
    let va = 0
    let mac = nil
    let rxq = nil
    let txq = nil
    let tx_busy = false
    let sync_wait = false
    func init(self):
        self.pid = ipc.lookup("net")
        if self.pid == nil or self.pid <= 0:
            throw error("ENODEV", "no netd")
        self.rxq = []
        self.txq = []
        self.seg = ipc.shm_create(4096)
        self.va = self.seg[1]
        ipc.send(self.pid, "sub\t" .. to_string(self.seg[0]))
        while true:
            let m = ipc.recv_from()
            if m[0] != self.pid:
                extra_inbox.append(m)
                continue
            let q = m[1].split("\t")
            if q[0] == "ok":
                let h = q[1].split(":")
                self.mac = h.map(x => hexbyte(x))
                break
            if q[0] == "err":
                throw error("ENODEV", q[1])
    func send(self, f):
        self.txq.append(f)
        self.pump_tx()
    func pump_tx(self):
        if self.tx_busy or len(self.txq) == 0:
            return nil
        let f = self.txq.remove_at(0)
        for i in range(len(f)):
            uio.poke8(self.va + 2048 + i, f[i])
        self.tx_busy = true
        ipc.send(self.pid, "tx\t" .. to_string(len(f)))
    func on_msg(self, text):
        let q = text.split("\t")
        if q[0] == "rx":
            let n = to_int(q[1])
            let f = []
            f.reserve(n)
            for i in range(n):
                f.append(uio.peek8(self.va + i))
            ipc.send(self.pid, "ack")
            if len(self.rxq) < 256:
                self.rxq.append(f)
        elif q[0] == "ok" or q[0] == "err":
            self.tx_busy = false
            self.pump_tx()
    # during the DHCP at start the call may wait; later it only hands over what has arrived
    func recv(self, ms):
        if len(self.rxq) > 0:
            return self.rxq.remove_at(0)
        if not self.sync_wait or ms <= 0:
            return nil
        let m = ipc.recv_from(true, ms)
        if m == nil:
            return nil
        if m[0] == self.pid:
            self.on_msg(m[1])
        else:
            extra_inbox.append(m)
        if len(self.rxq) > 0:
            return self.rxq.remove_at(0)
        return nil

func hexbyte(h):
    let v = 0
    for i in range(len(h)):
        let c = h[i]
        v = v * 16 + (c - 48 if c <= 57 else c - 87)
    return v

func net_up():
    if net != nil:
        return true
    if net_failed:
        return false
    try:
        let link = PushLink()
        let st = netstack.Stack(link, psys.ms, link.mac)
        link.sync_wait = true
        let ok = st.dhcp(6000)
        link.sync_wait = false
        if not ok:
            log("network: no DHCP answer")
            net_failed = true
            return false
        st.async_mode = true
        net = {link: link, st: st}
        log("network up: " .. netstack.ip_str(st.ip) .. " gateway " .. netstack.ip_str(st.gw) .. " dns " .. netstack.ip_str(st.dns))
        return true
    catch e:
        net_failed = true
        return false

# frames from netd, timers
func net_message(text):
    net.link.on_msg(text)
    net_pump()
    touch(net_obj)

func net_pump():
    if net == nil:
        return nil
    let l = net.link
    while len(l.rxq) > 0:
        net.st.rx_frame(l.rxq.remove_at(0))
    net.st.timers()
    l.pump_tx()

# milliseconds until the TCP/IP stack's next timer (a retransmission, TIME_WAIT, ARP), 0 when it has none: the loop sleeps exactly that long
func net_deadline():
    if net == nil:
        return 0
    let at = net.st.next_timer()
    if at == 0:
        return 0
    return imax(1, at - net.st.clock())

func to_typed(a):
    return sslcore.concat([a])

func ip_to_str(v):
    return netstack.ip_str(v)

# connect (TCP): start the handshake; wait for it unless the socket is nonblocking
func net_connect(g, f, sa):
    if sa[0] != "inet" or not net_up():
        return -ENETUNREACH
    let c = net.st.tcp_connect_start(sa[1], sa[2])
    f.conn = c
    f.state = "connecting"
    f.name = "inet"
    f.port = c.lport
    f.peer_ip = sa[1]
    f.peer_port = sa[2]
    net_pump()
    if f.nonblock:
        return -EINPROGRESS
    func check():
        net_pump()
        if c.state == "ESTABLISHED":
            f.state = "connected"
            return 0
        if c.state == "CLOSED":
            f.state = "new"
            f.conn = nil
            return -ETIMEDOUT if c.err == "timed out" else -ECONNREFUSED
        return nil
    return block(check, -1, -ETIMEDOUT)

func net_tcp_send(g, f, data, nonblock):
    let c = f.conn
    let sent = {n: 0}
    func check():
        net_pump()
        if c.state != "ESTABLISHED" and c.state != "CLOSE_WAIT":
            return -EPIPE if sent.n == 0 else sent.n
        let rest = data if sent.n == 0 else data.slice(sent.n)
        let n = net.st.tcp_send_nb(c, rest.to_array())
        if n < 0:
            return -EPIPE if sent.n == 0 else sent.n
        sent.n += n
        net_pump()
        if sent.n >= len(data):
            return sent.n
        return nil
    let r = check()
    if r != nil:
        return r
    if nonblock:
        return sent.n if sent.n > 0 else -EAGAIN
    return block(check, -1, -EAGAIN)

func net_tcp_recv(f, n, peek):
    net_pump()
    let c = f.conn
    if peek:
        if len(c.rbuf) > 0:
            return to_typed(c.rbuf.slice(0, imin(n, len(c.rbuf))))
    else:
        try:
            let r = net.st.tcp_recv_nb(c, n)
            if r == nil:
                return nil
            return to_typed(r)
        catch e:
            return -ECONNRESET
    if c.fin_rcvd or c.state == "CLOSED":
        return sslcore.concat([[]])
    return nil

func net_udp_socket(f):
    if f.usock == nil:
        f.usock = net.st.udp_open(f.port)
        f.port = f.usock.port
    return f.usock

func net_udp_send(f, data, ip, port):
    let u = net_udp_socket(f)
    net.st.udp_send(u, ip, port, data.to_array())
    net_pump()
    return len(data)

func net_is_ip_local(v):
    return (v >> 24) == 127

func net_sock_ready(f):
    net_pump()
    if f.tl != nil:
        return POLLIN if len(f.tl.queue) > 0 else 0
    if f.usock != nil:
        return (POLLIN if len(f.usock.queue) > 0 else 0) | POLLOUT
    let c = f.conn
    if c == nil:
        return 0
    if f.state == "connecting":
        if c.state == "ESTABLISHED":
            f.state = "connected"
        elif c.state == "CLOSED":
            return POLLOUT | POLLERR | POLLHUP
        else:
            return 0
    let r = 0
    if len(c.rbuf) > 0:
        r = POLLIN
    if c.fin_rcvd or c.state == "CLOSED":
        r = r | POLLIN | POLLHUP
    if (c.state == "ESTABLISHED" or c.state == "CLOSE_WAIT") and net.st.tcp_space(c) > 0:
        r = r | POLLOUT
    return r

func net_sock_close(f):
    if net == nil:
        return nil
    if f.conn != nil:
        if f.conn.state == "ESTABLISHED" or f.conn.state == "CLOSE_WAIT":
            net.st.tcp_close_nb(f.conn)
        else:
            net.st.tcp_close_nb(f.conn)
    if f.tl != nil:
        net.st.tcp_unlisten(f.tl)
    if f.usock != nil:
        net.st.udp_close(f.usock)
    net_pump()


# ================= sockets: AF_UNIX and loopback (in this process; the network ones come later) =================

let unix_names = {}      # path -> listening / bound socket
let inet_ports = {}      # port -> listening / bound socket (loopback)
let next_port = 40000

func new_sock(domain, type, flags):
    return {kind: "sock", domain: domain, type: type & 15, nonblock: (type & 0x800) != 0, state: "new", name: nil, port: 0, backlog: [], peer: nil,
            data: [], size: 0, msgs: [], pkts: [], eof: false, shut_wr: false, shut_rd: false, opts: {}}

func sock_of(g, fd):
    let f = g.fds[i32(fd)]
    if f == nil or f.kind != "sock":
        return nil
    return f

func sock_ready(f):
    if f.conn != nil or f.usock != nil or f.tl != nil:
        let nr = net_sock_ready(f)
        if f.tl != nil and len(f.backlog) > 0:
            nr = nr | POLLIN
        if f.usock != nil and len(f.msgs) > 0:
            nr = nr | POLLIN
        return nr
    if f.state == "listening":
        return POLLIN if len(f.backlog) > 0 else 0
    if f.type == 2:
        return (POLLIN if len(f.msgs) > 0 else 0) | POLLOUT
    let r = 0
    if f.size > 0 or len(f.pkts) > 0 or f.eof or f.shut_rd:
        r = POLLIN
    if f.eof:
        r = r | POLLHUP | POLLIN
    if f.state == "connected":
        r = r | POLLOUT
    if f.state == "new":
        r = r | POLLOUT | POLLHUP
    return r

func sock_close(f):
    if f.conn != nil or f.usock != nil or f.tl != nil:
        net_sock_close(f)
    if f.name != nil:
        if f.domain == AF_UNIX and unix_names[f.name] == f:
            unix_names[f.name] = nil
        if f.domain != AF_UNIX and inet_ports[f.port] == f:
            inet_ports[f.port] = nil
    let p = f.peer
    if p != nil:
        p.eof = true
        p.peer = nil
        touch(p)
    for c in f.backlog:           # connections that were never accepted
        if c.peer != nil:
            c.peer.eof = true
            c.peer.peer = nil
            touch(c.peer)
    f.state = "closed"
    touch(f)

# a sockaddr from the program's memory: ["unix", path] or ["inet", ip (int), port]
func read_sockaddr(g, addr, alen):
    if alen < 2:
        return nil
    let b = rd(g, addr, imin(alen, 128))
    if b == nil:
        return nil
    let fam = u16(b, 0)
    if fam == AF_UNIX:
        let stop = 2
        if len(b) > 2 and b[2] == 0:                  # abstract
            return ["unix", "@" .. sslcore.to_text(b.slice(3))]
        while stop < len(b) and b[stop] != 0:
            stop += 1
        return ["unix", sslcore.to_text(b.slice(2, stop))]
    if fam == AF_INET and len(b) >= 8:
        return ["inet", (b[4] << 24) | (b[5] << 16) | (b[6] << 8) | b[7], (b[2] << 8) | b[3]]
    if fam == AF_INET6 and len(b) >= 24:
        let port = (b[2] << 8) | b[3]
        let loop = true
        for i in range(8, 23):
            if b[i] != 0:
                loop = false
        if loop and b[23] == 1:
            return ["inet", 0x7f000001, port]
        let mapped = true
        for i in range(8, 18):
            if b[i] != 0:
                mapped = false
        if mapped and b[18] == 255 and b[19] == 255:
            return ["inet", (b[20] << 24) | (b[21] << 16) | (b[22] << 8) | b[23], port]
        return ["inet6", 0, port]
    return nil

func u16le(v):
    return [v & 255, (v >> 8) & 255]

func sockaddr_bytes(f, local):
    if f.conn != nil and f.domain != AF_UNIX:
        let ip = (net.st.ip if net != nil else 0) if local else f.peer_ip
        let prt = f.conn.lport if local else f.peer_port
        if f.domain == AF_INET6:
            let b = []
            for i in range(28):
                b.append(0)
            put16(b, 0, AF_INET6)
            b[2] = (prt >> 8) & 255
            b[3] = prt & 255
            b[18] = 255
            b[19] = 255
            b[20] = (ip >> 24) & 255
            b[21] = (ip >> 16) & 255
            b[22] = (ip >> 8) & 255
            b[23] = ip & 255
            return sslcore.concat([b])
        return sslcore.concat([u16le(AF_INET), [(prt >> 8) & 255, prt & 255, (ip >> 24) & 255, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255], [0, 0, 0, 0, 0, 0, 0, 0]])
    let other = f if local else f.peer
    if other == nil:
        return sslcore.concat([u16le(f.domain)])
    if f.domain == AF_UNIX:
        if other.name == nil:
            return sslcore.concat([u16le(AF_UNIX)])
        return sslcore.concat([u16le(AF_UNIX), sslcore.from_str(other.name), [0]])
    let port = other.port
    if f.domain == AF_INET6:
        let b = []
        for i in range(28):
            b.append(0)
        put16(b, 0, AF_INET6)
        b[2] = (port >> 8) & 255
        b[3] = port & 255
        b[23] = 1
        return sslcore.concat([b])
    return sslcore.concat([u16le(AF_INET), [(port >> 8) & 255, port & 255, 127, 0, 0, 1], [0, 0, 0, 0, 0, 0, 0, 0]])

func put_sockaddr(g, f, local, addr, lenptr):
    if addr == 0 or lenptr == 0:
        return 0
    let sa = sockaddr_bytes(f, local)
    let lb = rd(g, lenptr, 4)
    if lb == nil:
        return -EFAULT
    let n = imin(u32(lb, 0), len(sa))
    if n > 0:
        wr(g, addr, sa.slice(0, n))
    let ob = []
    for i in range(4):
        ob.append((len(sa) >> (8 * i)) & 255)
    wr(g, lenptr, sslcore.concat([ob]))
    return 0

func sys_socket(g, a):
    if a[0] != AF_UNIX and a[0] != AF_INET and a[0] != AF_INET6:
        return -EAFNOSUPPORT
    let t = a[1] & 15
    if t != 1 and t != 2:
        return -93
    let sfd = g.alloc_fd(new_sock(a[0], a[1], 0))
    if (a[1] & 0o2000000) != 0:
        g.cx[sfd] = true
    return sfd

func sys_socketpair(g, a):
    if a[0] != AF_UNIX:
        return -EAFNOSUPPORT
    let x = new_sock(AF_UNIX, a[1], 0)
    let y = new_sock(AF_UNIX, a[1], 0)
    x.peer = y
    y.peer = x
    x.state = "connected"
    y.state = "connected"
    let fa = g.alloc_fd(x)
    let fb = g.alloc_fd(y)
    let b = []
    for i in range(8):
        b.append(0)
    put32(b, 0, fa)
    put32(b, 4, fb)
    return wr(g, a[3], sslcore.concat([b]))

func sys_bind(g, a):
    let f = sock_of(g, a[0])
    if f == nil:
        return -EBADF
    let sa = read_sockaddr(g, a[1], a[2])
    if sa == nil:
        return -EINVAL
    if sa[0] == "unix":
        if unix_names[sa[1]] != nil:
            return -EADDRINUSE
        unix_names[sa[1]] = f
        f.name = sa[1]
    else:
        let port = sa[2]
        if port == 0:
            port = next_port
            next_port += 1
        if inet_ports[port] != nil:
            return -EADDRINUSE
        inet_ports[port] = f
        f.port = port
        f.name = "inet"
        f.bind_ip = sa[1]
        if f.type == 2 and net != nil and not net_is_ip_local(sa[1]):
            net_udp_socket(f)
    f.state = "bound"
    return 0

func sys_listen(g, a):
    let f = sock_of(g, a[0])
    if f == nil:
        return -EBADF
    if f.type != 1:
        return -95
    if f.name == nil:                # listen without bind: an ephemeral port
        f.port = next_port
        next_port += 1
        inet_ports[f.port] = f
        f.name = "inet"
    f.state = "listening"
    f.opts.backlog = imax(1, a[1])
    if f.domain != AF_UNIX and net != nil and not net_is_ip_local(f.bind_ip ?? 0):
        f.tl = net.st.tcp_listen(f.port)
    return 0

func connect_loopback(g, f, target):
    if target == nil or target.state != "listening":
        return -ECONNREFUSED
    if len(target.backlog) >= target.opts.backlog + 1:
        return -ECONNREFUSED
    let srv = new_sock(target.domain, 1, 0)
    srv.state = "connected"
    srv.name = target.name
    srv.port = target.port
    srv.peer = f
    f.peer = srv
    f.state = "connected"
    if f.name == nil and f.domain != AF_UNIX:
        f.port = next_port
        next_port += 1
        f.name = "inet"
    target.backlog.append(srv)
    touch(target)
    touch(f)
    return 0

func sys_connect(g, a):
    let f = sock_of(g, a[0])
    if f == nil:
        return -EBADF
    let sa = read_sockaddr(g, a[1], a[2])
    if sa == nil:
        return -EINVAL
    if f.state == "connected":
        return -EISCONN
    if f.state == "connecting":
        net_sock_ready(f)
        return 0 if f.state == "connected" else -114
    if f.type == 2:
        f.opts.dest = sa          # a datagram socket just remembers where to send
        f.state = "connected"
        return 0
    if sa[0] == "unix":
        return connect_loopback(g, f, unix_names[sa[1]])
    if sa[0] == "inet" and (sa[1] >> 24) == 127:
        return connect_loopback(g, f, inet_ports[sa[2]])
    return net_connect(g, f, sa)

func sys_accept(g, a):
    let f = sock_of(g, a[0])
    if f == nil:
        return -EBADF
    if f.state != "listening":
        return -EINVAL
    let nb = f.nonblock or (a[3] & 0x800) != 0
    func check():
        if f.tl != nil:
            net_pump()
            if len(f.tl.queue) > 0 and len(f.backlog) == 0:
                let nc = f.tl.queue.remove_at(0)
                let ns = new_sock(f.domain, 1, 0)
                ns.state = "connected"
                ns.conn = nc
                ns.name = "inet"
                ns.port = nc.lport
                ns.peer_ip = nc.rip
                ns.peer_port = nc.rport
                f.backlog.append(ns)
        if len(f.backlog) == 0:
            return nil
        let c = f.backlog.remove_at(0)
        touch(f)
        c.nonblock = (a[3] & 0x800) != 0
        let fd = g.alloc_fd(c)
        if a[1] != 0:
            put_sockaddr(g, c, false, a[1], a[2])
        return fd
    return block(check, 0 if nb else -1, -EAGAIN, () => watch_list([f]))

func sys_accept3(g, a):
    return sys_accept(g, [a[0], a[1], a[2], 0])

func sock_send(g, f, data, flags, dest):
    if f.conn != nil:
        return net_tcp_send(g, f, data, f.nonblock or (flags & 0x40) != 0)
    if f.type == 2:
        let d = dest if dest != nil else f.opts.dest
        if d == nil:
            return -89
        if d[0] == "inet" and not net_is_ip_local(d[1]):
            if not net_up():
                return -ENETUNREACH
            return net_udp_send(f, data, d[1], d[2])
        let target = nil
        if d[0] == "unix":
            target = unix_names[d[1]]
        elif d[0] == "inet":
            target = inet_ports[d[2]]
        if target == nil or target.type != 2:
            return -ECONNREFUSED
        target.msgs.append([data, f.name])
        target.seq = (target.seq ?? 0) + 1
        touch(target)
        return len(data)
    if f.state != "connected":
        return -ENOTCONN
    if f.shut_wr or f.peer == nil:
        return -EPIPE
    if f.type == 5:                                   # SOCK_SEQPACKET: whole messages, which may carry descriptors (SCM_RIGHTS)
        f.peer.pkts.append([data, send_fds])
        f.peer.seq = (f.peer.seq ?? 0) + 1
        touch(f.peer)
        send_fds = nil
        return len(data)
    if send_fds != nil:                               # SOCK_STREAM: the descriptors belong to the first byte of this message
        if f.peer.fdq == nil:
            f.peer.fdq = []
        f.peer.fdq.append([f.peer.wpos ?? 0, send_fds])
        send_fds = nil
    f.peer.wpos = (f.peer.wpos ?? 0) + len(data)
    f.peer.data.append(data)
    f.peer.size += len(data)
    f.peer.seq = (f.peer.seq ?? 0) + 1
    touch(f.peer)
    return len(data)

func sock_take(f, n):
    # only the chunks the read reaches are touched, and the first one is not copied again for what is left of it (f.doff: how much of it was read)
    let parts = []
    let need = n
    let data = f.data
    let off = f.doff ?? 0
    while need > 0 and len(data) > 0:
        let c = data[0]
        let avail = len(c) - off
        if avail <= need:
            parts.append(c if off == 0 else c.slice(off))
            need -= avail
            data.remove_at(0)
            off = 0
        else:
            parts.append(c.slice(off, off + need))
            off += need
            need = 0
    f.doff = off
    f.size -= n - need
    if len(parts) == 0:
        return sslcore.concat([[]])
    if len(parts) == 1:
        return parts[0]
    return sslcore.concat(parts)

# bytes, an errno, or nil when the caller has to wait
func sock_recv_check(f, n, peek):
    recv_fds = nil
    if f.conn != nil:
        return net_tcp_recv(f, n, peek)
    if f.type == 2:
        if f.usock != nil:
            net_pump()
            if len(f.usock.queue) > 0 and len(f.msgs) == 0:
                let dgram = f.usock.queue.remove_at(0)
                f.msgs.append([to_typed(dgram[2]), nil])
                f.last_src = [dgram[0], dgram[1]]
        if len(f.msgs) == 0:
            return nil
        let m = f.msgs[0]
        if not peek:
            f.msgs.remove_at(0)
        return m[0].slice(0, imin(n, len(m[0])))
    if f.type == 5:
        if len(f.pkts) > 0:
            let pk = f.pkts[0]
            if not peek:
                f.pkts.remove_at(0)
                recv_fds = pk[1]
            return pk[0].slice(0, imin(n, len(pk[0])))
        if f.eof or f.shut_rd or f.state == "closed":
            return sslcore.concat([[]])
        if f.state != "connected":
            return -ENOTCONN
        return nil
    if f.size > 0:
        let take = imin(n, f.size)
        let q = f.fdq
        let carry = nil
        if q != nil and len(q) > 0:                   # a read ends before a later message that carries descriptors, and takes the descriptors of the one it starts with
            let rp = f.rpos ?? 0
            if q[0][0] > rp:
                take = imin(take, q[0][0] - rp)
            else:
                if len(q) > 1:
                    take = imin(take, q[1][0] - rp)
                carry = q[0]
        if peek:
            return sslcore.concat(f.data).slice(f.doff ?? 0, (f.doff ?? 0) + take)
        let out = sock_take(f, take)
        f.rpos = (f.rpos ?? 0) + take
        if carry != nil:
            q.remove_at(0)
            recv_fds = carry[1]
        return out
    if f.eof or f.shut_rd or f.state == "closed":
        return sslcore.concat([[]])
    if f.state != "connected":
        return -ENOTCONN
    return nil

func sys_sendto(g, a):
    let f = sock_of(g, a[0])
    if f == nil:
        return -EBADF
    let data = rd(g, a[1], a[2])
    if data == nil:
        return -EFAULT
    let dest = read_sockaddr(g, a[4], a[5]) if a[4] != 0 else nil
    return sock_send(g, f, data, a[3], dest)

func sys_recvfrom(g, a):
    let f = sock_of(g, a[0])
    if f == nil:
        return -EBADF
    let nb = f.nonblock or (a[3] & 0x40) != 0
    let peek = (a[3] & 2) != 0
    func check():
        let r = sock_recv_check(f, a[2], peek)
        if r == nil:
            return nil
        if type(r) == "int":
            return r
        if len(r) > 0:
            let e = wr(g, a[1], r)
            if e < 0:
                return e
        if a[4] != 0 and a[5] != 0:
            if f.type == 2 and f.usock != nil and f.last_src != nil:
                let ip = f.last_src[0]
                let pt = f.last_src[1]
                let sa = sslcore.concat([u16le(AF_INET), [(pt >> 8) & 255, pt & 255, (ip >> 24) & 255, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255], [0, 0, 0, 0, 0, 0, 0, 0]])
                let lb = rd(g, a[5], 4)
                if lb != nil:
                    wr(g, a[4], sa.slice(0, imin(u32(lb, 0), 16)))
                    wr(g, a[5], sslcore.concat([[16, 0, 0, 0]]))
            else:
                put_sockaddr(g, f, false, a[4], a[5])
        return len(r)
    return block(check, 0 if nb else -1, -EAGAIN, () => watch_list([f]))

# msghdr: name(8) namelen(4)+pad iov(8) iovlen(8) control(8) controllen(8) flags(4)
# a debugging aid (verbose runs): the first messages passed over sockets, with the number of descriptors they carry
let msg_logged = 0
func msg_log(what, g, fd, data, fds):
    if verbose and msg_logged < 600 and len(data) > 0:
        msg_logged += 1
        log(what .. " pid " .. to_string(g.pid) .. " fd " .. to_string(fd) .. " len " .. to_string(len(data)) .. " fds " .. to_string(len(fds) if fds != nil else 0) .. " " .. sslcore.hex(data.slice(0, imin(32, len(data)))))

func sys_sendmsg(g, a):
    let f = sock_of(g, a[0])
    if f == nil:
        return -EBADF
    let mh = rd(g, a[1], 56)
    if mh == nil:
        return -EFAULT
    let iov = u64(mh, 16)
    let parts = []
    for i in range(u64(mh, 24)):
        let e = rd(g, iov + i * 16, 16)
        if e == nil:
            return -EFAULT
        if u64(e, 8) > 0:
            let d = rd(g, u64(e, 0), u64(e, 8))
            if d == nil:
                return -EFAULT
            parts.append(d)
    let dest = read_sockaddr(g, u64(mh, 0), u32(mh, 8)) if u64(mh, 0) != 0 else nil
    send_fds = nil
    if u64(mh, 32) != 0 and u64(mh, 40) >= 16:                 # msg_control: SCM_RIGHTS carries open descriptors
        let cl = u64(mh, 40)
        let cm = rd(g, u64(mh, 32), imin(cl, 4096))
        if cm == nil:
            return -EFAULT
        let at = 0
        while at + 16 <= len(cm):
            let clen = u64(cm, at)
            if clen < 16 or at + clen > len(cm):
                break
            if u32(cm, at + 8) == 1 and u32(cm, at + 12) == 1:
                let objs = []
                for k in range((clen - 16) // 4):
                    let o = g.fds[i32(u32(cm, at + 16 + 4 * k))]
                    if o == nil:
                        for held in objs:
                            fclose(held)
                        return -EBADF
                    o.refs += 1                                   # the message holds the description until it is received
                    objs.append(o)
                send_fds = objs
            at += (clen + 7) & ~7
    let payload = sslcore.concat(parts)
    msg_log("sendmsg", g, a[0], payload, send_fds)
    let r = sock_send(g, f, payload, a[2], dest)
    if send_fds != nil:                                           # not queued (an error, or a socket kind without descriptor passing)
        for held in send_fds:
            fclose(held)
        send_fds = nil
    return r

# true when a receive on this local socket would find nothing and change nothing (so a non-blocking one can say EAGAIN without reading the program's message header)
func sock_idle(f):
    if f.conn != nil or f.type == 2 or f.state != "connected" or f.eof or f.shut_rd:
        return false
    if f.type == 5:
        return len(f.pkts) == 0
    return f.size == 0

func sys_recvmsg(g, a):
    let f = sock_of(g, a[0])
    if f == nil:
        return -EBADF
    if ((a[2] & 0x40) != 0 or f.nonblock) and sock_idle(f):
        return -EAGAIN
    let tq0 = psys.ms()
    let mh = rd(g, a[1], 56)
    if mh == nil:
        return -EFAULT
    let iov = u64(mh, 16)
    let nb = f.nonblock or (a[2] & 0x40) != 0
    let total = 0
    let sizes = []
    for i in range(u64(mh, 24)):
        let e = rd(g, iov + i * 16, 16)
        if e == nil:
            return -EFAULT
        sizes.append([u64(e, 0), u64(e, 8)])
        total += u64(e, 8)
    prof_add(9011, psys.ms() - tq0)
    func check():
        let tq1 = psys.ms()
        let r = sock_recv_check(f, total, (a[2] & 2) != 0)
        prof_add(9012, psys.ms() - tq1)
        if r == nil:
            return nil
        if type(r) == "int":
            return r
        msg_log("recvmsg", g, a[0], r, recv_fds)
        let tq2 = psys.ms()
        let off = 0
        for s in sizes:
            if off >= len(r):
                break
            let k = imin(s[1], len(r) - off)
            wr(g, s[0], r.slice(off, off + k))
            off += k
        if u64(mh, 0) != 0:                                               # msg_name: who sent it
            let sa = nil
            if f.type == 2 and f.usock != nil and f.last_src != nil:
                let ip = f.last_src[0]
                let pt = f.last_src[1]
                sa = sslcore.concat([u16le(AF_INET), [(pt >> 8) & 255, pt & 255, (ip >> 24) & 255, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255], [0, 0, 0, 0, 0, 0, 0, 0]])
            elif f.peer != nil or f.conn != nil:
                sa = sockaddr_bytes(f, false)
            if sa != nil:
                wr(g, u64(mh, 0), sa.slice(0, imin(u32(mh, 8), len(sa))))
                wr(g, a[1] + 8, sslcore.concat([[len(sa), 0, 0, 0]]))
            else:
                wr(g, a[1] + 8, sslcore.concat([[0, 0, 0, 0]]))
        let ctl = 0
        let mflags = 0
        let got = recv_fds
        recv_fds = nil
        if got != nil and len(got) > 0:
            let need = 16 + 4 * len(got)
            if u64(mh, 32) != 0 and u64(mh, 40) >= need:
                let cmsg = []
                for i in range(need):
                    cmsg.append(0)
                put64(cmsg, 0, need)
                put32(cmsg, 8, 1)
                put32(cmsg, 12, 1)
                let k = 0
                for o in got:
                    let nfd = g.alloc_fd(o)
                    fclose(o)                                      # the message's own reference is gone
                    put32(cmsg, 16 + 4 * k, nfd)
                    k += 1
                wr(g, u64(mh, 32), sslcore.concat([cmsg]))
                ctl = (need + 7) & ~7
            else:
                for o in got:
                    fclose(o)
                mflags = 8                                         # MSG_CTRUNC
        let cb = []
        for i in range(12):
            cb.append(0)
        put64(cb, 0, ctl)
        cb[8] = mflags
        wr(g, a[1] + 40, sslcore.concat([cb]))                    # controllen and flags, one write
        prof_add(9013, psys.ms() - tq2)
        return len(r)
    let tq3 = psys.ms()
    let rb = block(check, 0 if nb else -1, -EAGAIN, () => watch_list([f]))
    prof_add(9014, psys.ms() - tq3)
    return rb

func sys_shutdown(g, a):
    let f = sock_of(g, a[0])
    if f == nil:
        return -EBADF
    if f.state != "connected":
        return -ENOTCONN
    if a[1] == 1 or a[1] == 2:
        f.shut_wr = true
        touch(f)
        if f.peer != nil:
            f.peer.eof = true
            touch(f.peer)
    if a[1] == 0 or a[1] == 2:
        f.shut_rd = true
        touch(f)
    return 0

func sys_getsockname(g, a):
    let f = sock_of(g, a[0])
    if f == nil:
        return -EBADF
    return put_sockaddr(g, f, true, a[1], a[2])

func sys_getpeername(g, a):
    let f = sock_of(g, a[0])
    if f == nil:
        return -EBADF
    if f.peer == nil:
        return -ENOTCONN
    return put_sockaddr(g, f, false, a[1], a[2])

func sys_setsockopt(g, a):
    return 0 if sock_of(g, a[0]) != nil else -EBADF

func sys_getsockopt(g, a):
    let f = sock_of(g, a[0])
    if f == nil:
        return -EBADF
    let v = 0
    if a[1] == 1 and a[2] == 3:           # SO_TYPE
        v = f.type
    elif a[1] == 1 and (a[2] == 7 or a[2] == 8):     # SO_SNDBUF, SO_RCVBUF
        v = 212992
    elif a[1] == 1 and a[2] == 4:                    # SO_ERROR: the result of a nonblocking connect
        if f.conn != nil and f.state == "connecting":
            net_sock_ready(f)
        if f.conn == nil and f.state == "new" and f.peer_ip != nil:
            v = ECONNREFUSED
        elif f.conn != nil and f.conn.state == "CLOSED" and f.state == "connecting":
            v = ETIMEDOUT if f.conn.err == "timed out" else ECONNREFUSED
    if a[3] != 0:
        let b = []
        for i in range(4):
            b.append((v >> (8 * i)) & 255)
        wr(g, a[3], sslcore.concat([b]))
        if a[4] != 0:
            wr(g, a[4], sslcore.concat([[4, 0, 0, 0]]))
    return 0


# ================= System V shared memory (the X server and its clients share their framebuffers this way) =================
# segment: [kernel segment id, size, key, removed]; linuxd holds one kernel reference until IPC_RMID, every attachment holds another, so a removed segment lives on until the last detach
func sys_shmget(g, a):
    let key = i32(a[0])
    let size = a[1]
    let flag = a[2]
    if key != 0:
        for id in keys(shm_segs):
            let e = shm_segs[id]
            if e[2] == key and not e[3]:
                if (flag & 0x400) != 0 and (flag & 0x200) != 0:
                    return -17
                if size > e[1]:
                    return -EINVAL
                return id
        if (flag & 0x200) == 0:
            return -2
    if size <= 0:
        return -EINVAL
    let kid = lx.shm_new(align_up(size) // 4096)
    if kid < 0:
        return -ENOMEM
    let id = shm_next
    shm_next += 1
    shm_segs[id] = [kid, size, key, false, 0]
    return id

func sys_shmat(g, a):
    let e = shm_segs[a[0]]
    if e == nil:
        return -EINVAL
    let n = align_up(e[1])
    let addr = a[1]
    if addr == 0:
        addr = g.mmap_next
        g.mmap_next += n + 4096
    elif (addr & 4095) != 0:
        return -EINVAL
    let r = lx.shm_attach(g.pid, addr, e[0])
    if r < 0:
        return -ENOMEM
    vm_add(g, addr, addr + n, 7 if (a[2] & 0x1000) == 0 else 5, "SYSV" .. to_string(a[0]))
    if shm_attached[g.pid] == nil:
        shm_attached[g.pid] = {}
    shm_attached[g.pid][addr] = [a[0], n]
    e[4] += 1
    return addr

func sys_shmdt(g, a):
    let t = shm_attached[g.pid]
    if t == nil or t[a[0]] == nil:
        return -EINVAL
    let at = t[a[0]]
    lx.shm_detach(g.pid, a[0])
    vm_remove(g, a[0], a[0] + at[1])
    t[a[0]] = nil
    let e = shm_segs[at[0]]
    if e != nil:
        e[4] -= 1
        if e[3] and e[4] <= 0:
            shm_segs[at[0]] = nil
    return 0

func sys_shmctl(g, a):
    let e = shm_segs[a[0]]
    if e == nil:
        return -EINVAL
    let cmd = a[1] & 0xFF
    if cmd == 0:                      # IPC_RMID
        if not e[3]:
            e[3] = true
            lx.shm_drop(e[0])
        if e[4] <= 0:
            shm_segs[a[0]] = nil
        return 0
    if cmd == 2 or cmd == 13:         # IPC_STAT, SHM_STAT
        let b = []
        for i in range(112):
            b.append(0)
        put32(b, 4, 0)
        put32(b, 0, e[2])
        put32(b, 20, 0o666)
        put64(b, 48, e[1])
        put32(b, 80, g.pid)
        put64(b, 88, e[4])
        return wr(g, a[2], sslcore.concat([b])) if a[2] != 0 else -EFAULT
    return 0                          # IPC_SET, SHM_LOCK ... : accepted

func shm_fork(parent, child):
    let t = shm_attached[parent]
    if t == nil:
        return 0
    let c = {}
    for addr in keys(t):
        c[addr] = t[addr]
        let e = shm_segs[t[addr][0]]
        if e != nil:
            e[4] += 1
    shm_attached[child] = c
    return 0

func shm_exit(pid):
    let t = shm_attached[pid]
    if t == nil:
        return 0
    for addr in keys(t):
        let e = shm_segs[t[addr][0]]
        if e != nil:
            e[4] -= 1
            if e[3] and e[4] <= 0:
                shm_segs[t[addr][0]] = nil
    shm_attached[pid] = nil
    return 0


# ================= more of the system call table, as C-OS has it =================
let memfd_n = 0

# memfd_create: an anonymous file, kept on the volume under /tmp/.memfd and unlinked when the program ends with it
func sys_memfd_create(g, a):
    memfd_n += 1
    let path = "/tmp/.memfd-" .. to_string(g.pid) .. "-" .. to_string(memfd_n)
    try:
        fs.mkdir("/tmp")
    catch e:
        pass
    let mfd = do_open(g, path, 0o102 | 0o2, 0o600)
    if type(mfd) == "int" and mfd >= 0:
        unlink_path(path)                          # anonymous: the name goes at once, the data stays until the last close
    return mfd

# ---- inotify: events for what the Linux programs do through this server (every file operation of every guest passes here) ----
# A watch is on an absolute path: a directory watch sees its children (with their names), a file watch sees the file itself.
func ino_split(p):
    let parts = []
    for x in p.split("/"):
        if x != "":
            parts.append(x)
    if len(parts) == 0:
        return ["/", ""]
    let d = ""
    for i in range(len(parts) - 1):
        d = d .. "/" .. parts[i]
    return [d if d != "" else "/", parts[len(parts) - 1]]

func ino_queue(f, wd, mask, cookie, name):
    let n = len(f.q)
    if n > 0:                                   # the same event as the last one still unread is merged (as Linux does)
        let l = f.q[n - 1]
        if l.wd == wd and l.mask == mask and l.cookie == cookie and l.name == name:
            return nil
    if n >= 16384:
        return nil
    f.q.append({wd: wd, mask: mask, cookie: cookie, name: name})
    f.seq = (f.seq ?? 0) + 1
    touch(f)

func ino_drop(f, wd):
    f.watches[wd] = nil
    ino_queue(f, wd, IN_IGNORED, 0, "")

# something happened to path (mask: the IN_* bits, with IN_ISDIR for a directory)
func ino_event(path, mask, cookie = 0):
    if len(inotifies) == 0:
        return nil
    let sp2 = ino_split(path)
    let bits = mask & 0xfff
    for f in inotifies:
        let gone = []
        for wd in f.watches:
            let w = f.watches[wd]
            if w == nil or (w.mask & bits) == 0:
                continue
            if w.path == sp2[0] and sp2[1] != "":
                ino_queue(f, wd, mask, cookie, sp2[1])
            elif w.path == path:
                if (bits & (IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO)) == 0:
                    ino_queue(f, wd, mask, cookie, "")
                    if (bits & IN_DELETE_SELF) != 0:
                        gone.append(wd)
                    elif (w.mask & 0x80000000) != 0:
                        gone.append(wd)
                    continue
            if (w.mask & 0x80000000) != 0 and w.path == sp2[0]:        # IN_ONESHOT
                gone.append(wd)
        for wd in gone:
            if f.watches[wd] != nil:
                ino_drop(f, wd)

func ino_isdir(p):
    try:
        return fs.exists(p) and fs.stat(p).kind == "dir"
    catch e:
        return false

func ino_rename(old, new_, isdir):
    if len(inotifies) == 0:
        return nil
    ino_cookie += 1
    let fl = IN_ISDIR if isdir else 0
    ino_event(old, IN_MOVED_FROM | fl, ino_cookie)
    ino_event(new_, IN_MOVED_TO | fl, ino_cookie)
    ino_event(old, IN_MOVE_SELF | fl, 0)

func sys_inotify_init(g, a):
    let fd = g.alloc_fd({kind: "inotify", q: [], watches: {}, nextwd: 1, nonblock: (a[0] & 0o4000) != 0, ev: 0})
    if fd >= 0:
        inotifies.append(g.fds[fd])
        if (a[0] & 0o2000000) != 0:
            g.cx[fd] = true
    return fd

func sys_inotify_add_watch(g, a):
    let f = g.fds[a[0]]
    if f == nil or f.kind != "inotify":
        return -EBADF
    let path = cstr(g, a[1])
    if path == nil:
        return -EFAULT
    let p = abspath(g, path)
    let mask = a[2]
    if (mask & 0xfff) == 0 and (mask & 0xc0000000) == 0:
        return -EINVAL
    try:
        if not fs.exists(p):
            return -ENOENT
        if (mask & 0x01000000) != 0 and fs.stat(p).kind != "dir":
            return -ENOTDIR
    catch e:
        return -errno_of(e.kind)
    for wd in f.watches:
        let w = f.watches[wd]
        if w != nil and w.path == p:
            w.mask = (w.mask | mask) if (mask & 0x20000000) != 0 else mask
            return wd
    let wd = f.nextwd
    f.nextwd += 1
    f.watches[wd] = {path: p, mask: mask}
    return wd

func sys_inotify_rm_watch(g, a):
    let f = g.fds[a[0]]
    if f == nil or f.kind != "inotify":
        return -EBADF
    if f.watches[a[1]] == nil:
        return -EINVAL
    ino_drop(f, a[1])
    return 0

func inotify_read(g, f, buf, size):
    func check():
        if len(f.q) == 0:
            return nil
        let out = []
        let used = 0
        while len(f.q) > 0:
            let e = f.q[0]
            let nm = sslcore.from_str(e.name)
            let nl = 0 if len(nm) == 0 else ((len(nm) + 1 + 15) // 16) * 16
            if used + 16 + nl > size:
                break
            let b = []
            for i in range(16 + nl):
                b.append(0)
            put32(b, 0, e.wd)
            put32(b, 4, e.mask)
            put32(b, 8, e.cookie)
            put32(b, 12, nl)
            for i in range(len(nm)):
                b[16 + i] = nm[i]
            out.append(b)
            used += 16 + nl
            f.q = f.q.slice(1, len(f.q))
        if used == 0:
            return -EINVAL
        let r = wr(g, buf, sslcore.concat(out))
        return r if r < 0 else used
    if len(f.q) == 0 and f.nonblock:
        return -11
    return block(check, -1, 0, () => [f])


# ---- more of the everyday and the rarely needed calls ----
func sys_rt_sigqueueinfo(g, a):
    return sys_kill(g, [a[0], a[1], 0, 0, 0, 0])

# futimesat(dirfd, path, struct timeval[2])
func sys_futimesat(g, a):
    let p = path_of_fd_or_path(g, a[0], a[1], 0)
    if type(p) == "int":
        return p
    let now = now_us() // 1000000
    let at = now
    let mt = now
    if a[2] != 0:
        let tb = rd(g, a[2], 32)
        if tb == nil:
            return -EFAULT
        at = u64(tb, 0)
        mt = u64(tb, 16)
    return do_utime(p, at, mt)

func sys_syslog(g, a):
    return 0                                     # the kernel log is empty here: reads return nothing, the size is 0

func sys_personality(g, a):
    return 0                                     # PER_LINUX

# sched_getattr(pid, struct sched_attr *, size, flags): SCHED_OTHER, nice 0
func sys_sched_getattr(g, a):
    if a[1] == 0 or a[2] < 48:
        return -EINVAL
    let b = []
    for i in range(48):
        b.append(0)
    put32(b, 0, 48)
    return wr(g, a[1], sslcore.concat([b]))

# process_vm_readv / process_vm_writev(pid, local iov, nl, remote iov, nr, flags): copy between this process and another guest
func vm_copy(g, a, writing):
    let t = guests[i32(a[0])]
    if t == nil:
        return -3
    let li = 0
    let ri = 0
    let lo = 0
    let ro = 0
    let total = 0
    while li < a[2] and ri < a[4]:
        let lv = rd(g, a[1] + li * 16, 16)
        let rv = rd(g, a[3] + ri * 16, 16)
        if lv == nil or rv == nil:
            return -EFAULT if total == 0 else total
        let ln = u64(lv, 8) - lo
        let rn = u64(rv, 8) - ro
        let n = imin(ln, rn)
        if n > 0:
            let chunk = imin(n, 65536)
            if writing:
                let b = rd(g, u64(lv, 0) + lo, chunk)
                if b == nil or wr(t, u64(rv, 0) + ro, b) < 0:
                    return -EFAULT if total == 0 else total
            else:
                let b = rd(t, u64(rv, 0) + ro, chunk)
                if b == nil or wr(g, u64(lv, 0) + lo, b) < 0:
                    return -EFAULT if total == 0 else total
            lo += chunk
            ro += chunk
            total += chunk
            ln -= chunk
            rn -= chunk
        if ln <= 0:
            li += 1
            lo = 0
        if rn <= 0:
            ri += 1
            ro = 0
    return total

func sys_process_vm_readv(g, a):
    return vm_copy(g, a, false)

func sys_process_vm_writev(g, a):
    return vm_copy(g, a, true)

# vmsplice(fd, iov, n, flags): a pipe's own end decides the direction
func sys_vmsplice(g, a):
    let f = g.fds[a[0]]
    if f == nil or f.kind != "pipe":
        return -EBADF
    return sys_writev(g, [a[0], a[1], a[2], 0, 0, 0]) if f.end == "w" else sys_readv(g, [a[0], a[1], a[2], 0, 0, 0])

# tee(fd_in, fd_out, len, flags): the data stays in the input pipe
func sys_tee(g, a):
    let fi = g.fds[a[0]]
    let fo = g.fds[a[1]]
    if fi == nil or fo == nil or fi.kind != "pipe" or fo.kind != "pipe" or fi.end != "r" or fo.end != "w":
        return -EINVAL
    let pi = fi.pipe
    let po = fo.pipe
    if pi.size == 0:
        return 0 if pi.writers == 0 else -11
    if po.readers == 0:
        return -32
    let want = imin(a[2], pi.size)
    let got = 0
    for chunk in pi.data:
        if got >= want:
            break
        let n = imin(len(chunk), want - got)
        po.data.append(chunk.slice(0, n))
        po.size += n
        got += n
    po.seq = (po.seq ?? 0) + 1
    touch(po)
    pipe_wake(po)
    return got


# ================= System V semaphores, message queues and Linux AIO =================
func ipc_find(tab, key, flag):
    if key == 0:
        return nil
    for id in keys(tab):
        let e = tab[id]
        if e != nil and e.key == key and not e.removed:
            return id
    return nil

# semget(key, nsems, flag)
func sys_semget(g, a):
    let key = i32(a[0])
    let n = a[1]
    let flag = a[2]
    let id = ipc_find(sem_sets, key, flag)
    if id != nil:
        if (flag & 0x400) != 0 and (flag & 0x200) != 0:
            return -17
        if n > len(sem_sets[id].vals):
            return -EINVAL
        return id
    if key != 0 and (flag & 0x200) == 0:
        return -2
    if n <= 0 or n > 32000:
        return -EINVAL
    let vals = []
    for i in range(n):
        vals.append(0)
    id = sem_next
    sem_next += 1
    sem_sets[id] = {key: key, vals: vals, removed: false, ev: 0, otime: 0, ctime: now_us() // 1000000}
    return id

# the operations of one semop call, all or nothing: nil = would block, an int = an error
func sem_try(s, ops, undo):
    let v = []
    for x in s.vals:
        v.append(x)
    for o in ops:
        let i = o[0]
        if i >= len(v):
            return -27                           # EFBIG
        if o[1] > 0:
            v[i] += o[1]
            if v[i] > 32767:
                return -34                       # ERANGE
        elif o[1] < 0:
            if v[i] < -o[1]:
                return nil
            v[i] += o[1]
        elif v[i] != 0:
            return nil
    s.vals = v
    s.otime = now_us() // 1000000
    touch(s)
    return 0

func sem_do(g, a, timeout_ms):
    let s = sem_sets[a[0]]
    if s == nil or s.removed:
        return -EINVAL
    let n = a[2]
    if n <= 0 or n > 500:
        return -7 if n > 500 else -EINVAL
    let raw = rd(g, a[1], n * 6)
    if raw == nil:
        return -EFAULT
    let ops = []
    let nowait = false
    let undo = false
    for i in range(n):
        let num = raw[i * 6] | (raw[i * 6 + 1] << 8)
        let op = raw[i * 6 + 2] | (raw[i * 6 + 3] << 8)
        if op >= 32768:
            op -= 65536
        let fl = raw[i * 6 + 4] | (raw[i * 6 + 5] << 8)
        if (fl & 0x800) != 0:
            nowait = true
        if (fl & 0x1000) != 0:
            undo = true
        ops.append([num, op])
    func check():
        if s.removed:
            return -43                           # EIDRM
        let r = sem_try(s, ops, undo)
        if r == 0 and undo:
            let t = sem_undo[g.pid]
            if t == nil:
                t = {}
                sem_undo[g.pid] = t
            let u = t[a[0]]
            if u == nil:
                u = {}
                t[a[0]] = u
            for o in ops:
                u[o[0]] = (u[o[0]] ?? 0) - o[1]
        return r
    if nowait:
        let r = check()
        return -11 if r == nil else r
    return block(check, timeout_ms, -11, () => [s])

func sys_semop(g, a):
    return sem_do(g, a, -1)

func sys_semtimedop(g, a):
    let t = ts_ms(g, a[3])
    if t == nil:
        return -EFAULT
    return sem_do(g, a, t)

func sys_semctl(g, a):
    let s = sem_sets[a[0]]
    if s == nil:
        return -EINVAL
    let cmd = a[2] & 0xFF
    if cmd == 0:                                 # IPC_RMID: the waiters get EIDRM
        s.removed = true
        touch(s)
        sem_sets[a[0]] = nil
        return 0
    if cmd == 2 or cmd == 18:                    # IPC_STAT, SEM_STAT
        let b = []
        for i in range(88):
            b.append(0)
        put32(b, 0, s.key)
        put32(b, 20, 0o666)
        put64(b, 48, s.otime)
        put64(b, 56, s.ctime)
        put64(b, 64, len(s.vals))
        return wr(g, a[3], sslcore.concat([b])) if a[3] != 0 else -EFAULT
    if cmd == 1:                                 # IPC_SET
        return 0
    if cmd == 12:                                # GETVAL
        return s.vals[a[1]] if a[1] < len(s.vals) else -EINVAL
    if cmd == 16:                                # SETVAL
        if a[1] >= len(s.vals):
            return -EINVAL
        let v = i32(a[3])
        if v < 0 or v > 32767:
            return -34
        s.vals[a[1]] = v
        s.ctime = now_us() // 1000000
        touch(s)
        return 0
    if cmd == 13:                                # GETALL
        let b = []
        for v in s.vals:
            b.append(v & 255)
            b.append((v >> 8) & 255)
        return wr(g, a[3], sslcore.concat([b]))
    if cmd == 17:                                # SETALL
        let raw = rd(g, a[3], 2 * len(s.vals))
        if raw == nil:
            return -EFAULT
        for i in range(len(s.vals)):
            s.vals[i] = raw[2 * i] | (raw[2 * i + 1] << 8)
        s.ctime = now_us() // 1000000
        touch(s)
        return 0
    if cmd == 11:                                # GETPID
        return 0
    if cmd == 14 or cmd == 15:                   # GETNCNT, GETZCNT
        return 0
    if cmd == 19:                                # SEM_INFO
        return len(sem_sets)
    return -EINVAL

# a process that ends gives back what its SEM_UNDO operations took
func sem_exit(pid):
    let t = sem_undo[pid]
    if t == nil:
        return nil
    sem_undo[pid] = nil
    for id in keys(t):
        let s = sem_sets[id]
        if s == nil:
            continue
        let u = t[id]
        for i in keys(u):
            if i < len(s.vals):
                let v = s.vals[i] + u[i]
                s.vals[i] = 0 if v < 0 else (32767 if v > 32767 else v)
        touch(s)

# ---- message queues ----
func sys_msgget(g, a):
    let key = i32(a[0])
    let flag = a[1]
    let id = ipc_find(msg_qs, key, flag)
    if id != nil:
        if (flag & 0x400) != 0 and (flag & 0x200) != 0:
            return -17
        return id
    if key != 0 and (flag & 0x200) == 0:
        return -2
    id = msg_next
    msg_next += 1
    msg_qs[id] = {key: key, msgs: [], bytes: 0, qbytes: 16384, removed: false, ev: 0, stime: 0, rtime: 0, ctime: now_us() // 1000000, lspid: 0, lrpid: 0}
    return id

# msgsnd(id, struct msgbuf *{long mtype; char mtext[]}, size, flag)
func sys_msgsnd(g, a):
    let q = msg_qs[a[0]]
    if q == nil or q.removed:
        return -EINVAL
    let size = a[2]
    if size < 0 or size > q.qbytes:
        return -EINVAL
    let raw = rd(g, a[1], 8 + size)
    if raw == nil:
        return -EFAULT
    let mtype = u64(raw, 0)
    if mtype < 1:
        return -EINVAL
    let text = raw.slice(8, 8 + size)
    func check():
        if q.removed:
            return -43
        if q.bytes + size > q.qbytes:
            return nil
        q.msgs.append([mtype, text])
        q.bytes += size
        q.stime = now_us() // 1000000
        q.lspid = g.pid
        touch(q)
        return 0
    if (a[3] & 0x800) != 0:
        let r = check()
        return -11 if r == nil else r
    return block(check, -1, -11, () => [q])

# msgrcv(id, msgbuf *, size, type, flag): type 0 = the oldest, > 0 = the oldest of that type (MSG_EXCEPT: of another), < 0 = the lowest type <= -type
func sys_msgrcv(g, a):
    let q = msg_qs[a[0]]
    if q == nil or q.removed:
        return -EINVAL
    let size = a[2]
    let want = a[3]
    let flag = a[4]
    func pick():
        let best = -1
        for i in range(len(q.msgs)):
            let t = q.msgs[i][0]
            if want == 0:
                best = i
                break
            elif want > 0:
                if ((flag & 0x2000) != 0 and t != want) or ((flag & 0x2000) == 0 and t == want):
                    best = i
                    break
            elif t <= -want and (best < 0 or t < q.msgs[best][0]):
                best = i
        return best
    func check():
        if q.removed:
            return -43
        let i = pick()
        if i < 0:
            return nil
        let m = q.msgs[i]
        if len(m[1]) > size and (flag & 0x1000) == 0:
            return -7                            # E2BIG
        let n = imin(len(m[1]), size)
        let b = []
        for k in range(8):
            b.append(0)
        put64(b, 0, m[0])
        let out = sslcore.concat([b, m[1].slice(0, n)])
        let r = wr(g, a[1], out)
        if r < 0:
            return r
        let rest = []
        for k in range(len(q.msgs)):
            if k != i:
                rest.append(q.msgs[k])
        q.msgs = rest
        q.bytes -= len(m[1])
        q.rtime = now_us() // 1000000
        q.lrpid = g.pid
        touch(q)
        return n
    if (flag & 0x800) != 0:
        let r = check()
        return -42 if r == nil else r            # ENOMSG
    return block(check, -1, -42, () => [q])

func sys_msgctl(g, a):
    let q = msg_qs[a[0]]
    if q == nil:
        return -EINVAL
    let cmd = a[1] & 0xFF
    if cmd == 0:
        q.removed = true
        touch(q)
        msg_qs[a[0]] = nil
        return 0
    if cmd == 2 or cmd == 12:                    # IPC_STAT, MSG_STAT
        let b = []
        for i in range(120):
            b.append(0)
        put32(b, 0, q.key)
        put32(b, 20, 0o666)
        put64(b, 48, q.stime)
        put64(b, 56, q.rtime)
        put64(b, 64, q.ctime)
        put64(b, 72, q.bytes)
        put64(b, 80, len(q.msgs))
        put64(b, 88, q.qbytes)
        put32(b, 96, q.lspid)
        put32(b, 100, q.lrpid)
        return wr(g, a[2], sslcore.concat([b])) if a[2] != 0 else -EFAULT
    if cmd == 1:                                 # IPC_SET: the queue size
        let raw = rd(g, a[2], 120)
        if raw == nil:
            return -EFAULT
        let nb = u64(raw, 88)
        if nb > 0:
            q.qbytes = nb
            touch(q)
        return 0
    return -EINVAL

# ---- Linux AIO: each request runs when it is submitted, the completions wait for io_getevents ----
func sys_io_setup(g, a):
    if a[0] <= 0 or a[0] > 65536:
        return -EINVAL
    let id = aio_next
    aio_next += 1
    aio_ctxs[id] = {done: [], ev: 0, max: a[0]}
    let b = []
    for i in range(8):
        b.append(0)
    put64(b, 0, id)
    return wr(g, a[1], sslcore.concat([b]))

func sys_io_destroy(g, a):
    if aio_ctxs[a[0]] == nil:
        return -EINVAL
    aio_ctxs[a[0]] = nil
    return 0

func aio_run(g, cb):
    let op = cb[16] | (cb[17] << 8)
    let fd = u64(cb, 20) & 0xFFFFFFFF
    let buf = u64(cb, 24)
    let n = u64(cb, 32)
    let off = u64(cb, 40)
    let r = 0
    if op == 0:
        r = sys_pread(g, [fd, buf, n, off, 0, 0])
    elif op == 1:
        r = sys_pwrite(g, [fd, buf, n, off, 0, 0])
    elif op == 2 or op == 3:
        r = 0 if g.fds[fd] != nil else -EBADF
    elif op == 6:
        r = 0
    else:
        r = -EINVAL
    return r

func sys_io_submit(g, a):
    let c = aio_ctxs[a[0]]
    if c == nil:
        return -EINVAL
    let done = 0
    for i in range(a[1]):
        let pb = rd(g, a[2] + i * 8, 8)
        if pb == nil:
            return -EFAULT if done == 0 else done
        let cb = rd(g, u64(pb, 0), 64)
        if cb == nil:
            return -EFAULT if done == 0 else done
        if len(c.done) >= c.max:
            return -11 if done == 0 else done
        let r = aio_run(g, cb)
        c.done.append([u64(cb, 0), u64(pb, 0), r])
        let fl = cb[56] | (cb[57] << 8) | (cb[58] << 16) | (cb[59] << 24)
        if (fl & 1) != 0:                        # IOCB_FLAG_RESFD: the completion is signalled on an eventfd
            let ef = g.fds[cb[60] | (cb[61] << 8) | (cb[62] << 16) | (cb[63] << 24)]
            if ef != nil and ef.kind == "eventfd":
                ef.count += 1
                touch(ef)
        done += 1
    touch(c)
    return done

# io_getevents(ctx, min_nr, nr, events *, timeout *)
func aio_get(g, a, tpos):
    let c = aio_ctxs[a[0]]
    if c == nil:
        return -EINVAL
    if a[2] <= 0 or a[1] < 0 or a[1] > a[2]:
        return -EINVAL
    let t = ts_ms(g, a[tpos])
    if t == nil:
        return -EFAULT
    func take():
        let n = imin(len(c.done), a[2])
        let b = []
        for i in range(n):
            let e = c.done[i]
            let ev = []
            for k in range(32):
                ev.append(0)
            put64(ev, 0, e[0])
            put64(ev, 8, e[1])
            put64(ev, 16, e[2])
            b.append(ev)
        if n > 0:
            let r = wr(g, a[3], sslcore.concat(b))
            if r < 0:
                return r
            c.done = c.done.slice(n, len(c.done))
        return n
    func check():
        if len(c.done) >= imax(a[1], 1):
            return take()
        return nil
    if a[1] == 0 and len(c.done) == 0:
        return 0
    let r = block(check, t, 0, () => [c])
    return r

func sys_io_getevents(g, a):
    return aio_get(g, a, 4)

func sys_io_pgetevents(g, a):
    return aio_get(g, a, 4)

func sys_io_cancel(g, a):
    return -EINVAL


# ================= POSIX message queues (mq_*): a queue is a named object, the descriptor refers to it and can be polled =================
let mq_names = {}         # "/name" -> {msgs: [[prio, bytes]], maxmsg, msgsize, ev}

# the abs-time (CLOCK_REALTIME) timeout of mq_timed*: milliseconds from now, -1 = for ever, nil = a bad pointer
func abs_ms(g, addr):
    if addr == 0:
        return -1
    let ts = rd(g, addr, 16)
    if ts == nil:
        return nil
    let at = u64(ts, 0) * 1000 + u64(ts, 8) // 1000000
    let d = at - realtime_us() // 1000
    return d if d > 0 else 0

# mq_open(name, oflag, mode, struct mq_attr *)
func sys_mq_open(g, a):
    let name = cstr(g, a[0])
    if name == nil:
        return -EFAULT
    if not name.starts_with("/") or len(name) < 2:
        return -EINVAL
    let oflag = a[1]
    let q = mq_names[name]
    if q != nil:
        if (oflag & 0o100) != 0 and (oflag & 0o200) != 0:
            return -EEXIST
    else:
        if (oflag & 0o100) == 0:
            return -ENOENT
        let maxmsg = 10
        let msgsize = 8192
        if a[3] != 0:
            let at = rd(g, a[3], 64)
            if at == nil:
                return -EFAULT
            maxmsg = u64(at, 8)
            msgsize = u64(at, 16)
            if maxmsg <= 0 or msgsize <= 0 or maxmsg > 65536 or msgsize > 16777216:
                return -EINVAL
        q = {msgs: [], maxmsg: maxmsg, msgsize: msgsize, ev: 0, notify: nil}
        mq_names[name] = q
    return g.alloc_fd({kind: "mq", q: q, nonblock: (oflag & 0o4000) != 0, name: name})

func sys_mq_unlink(g, a):
    let name = cstr(g, a[0])
    if name == nil:
        return -EFAULT
    if mq_names[name] == nil:
        return -ENOENT
    mq_names[name] = nil
    return 0

func mq_of(g, fd):
    let f = g.fds[i32(fd)]
    if f == nil or f.kind != "mq":
        return nil
    return f

# mq_timedsend(mqd, msg, len, prio, abs_timeout)
func sys_mq_timedsend(g, a):
    let f = mq_of(g, a[0])
    if f == nil:
        return -EBADF
    let q = f.q
    if a[2] > q.msgsize:
        return -90                               # EMSGSIZE
    if a[3] >= 32768:
        return -EINVAL
    let b = rd(g, a[1], a[2])
    if b == nil:
        return -EFAULT
    let t = abs_ms(g, a[4])
    if t == nil:
        return -EFAULT
    func check():
        if len(q.msgs) >= q.maxmsg:
            return nil
        let i = len(q.msgs)                      # after the last message of the same or a higher priority
        while i > 0 and q.msgs[i - 1][0] < a[3]:
            i -= 1
        let out = []
        for k in range(i):
            out.append(q.msgs[k])
        out.append([a[3], b])
        for k in range(i, len(q.msgs)):
            out.append(q.msgs[k])
        let was_empty = len(q.msgs) == 0
        q.msgs = out
        if was_empty and q.notify != nil:         # mq_notify: one signal when a message arrives in an empty queue
            let nt = q.notify
            q.notify = nil
            if nt[1] > 0 and guests[nt[0].pid] != nil:
                post_signal(nt[0], 0, nt[1], nil)
        touch(q)
        return 0
    if f.nonblock:
        let r = check()
        return -11 if r == nil else r
    return block(check, t, -110, () => [q])      # ETIMEDOUT

# mq_timedreceive(mqd, buf, len, unsigned *prio, abs_timeout): the oldest message of the highest priority
func sys_mq_timedreceive(g, a):
    let f = mq_of(g, a[0])
    if f == nil:
        return -EBADF
    let q = f.q
    if a[2] < q.msgsize:
        return -90
    let t = abs_ms(g, a[4])
    if t == nil:
        return -EFAULT
    func check():
        if len(q.msgs) == 0:
            return nil
        let m = q.msgs[0]
        let r = wr(g, a[1], sslcore.concat([m[1]]))
        if r < 0:
            return r
        if a[3] != 0:
            let pb = [0, 0, 0, 0]
            put32(pb, 0, m[0])
            wr(g, a[3], sslcore.concat([pb]))
        q.msgs = q.msgs.slice(1, len(q.msgs))
        touch(q)
        return len(m[1])
    if f.nonblock:
        let r = check()
        return -11 if r == nil else r
    return block(check, t, -110, () => [q])

# mq_notify(mqd, const struct sigevent *): SIGEV_SIGNAL sends the signal, SIGEV_NONE only registers (SIGEV_THREAD is accepted without a callback)
func sys_mq_notify(g, a):
    let f = mq_of(g, a[0])
    if f == nil:
        return -EBADF
    let q = f.q
    if a[1] == 0:
        if q.notify != nil and q.notify[0] == g:
            q.notify = nil
        return 0
    let ev = rd(g, a[1], 64)
    if ev == nil:
        return -EFAULT
    if q.notify != nil:
        return -16                                # EBUSY
    let how = u32(ev, 12)
    if how > 2 and how != 4:
        return -EINVAL
    q.notify = [g, u32(ev, 8) if how == 0 else 0]
    return 0

# mq_getsetattr(mqd, const struct mq_attr *new, struct mq_attr *old): the flags (O_NONBLOCK) can change, the sizes cannot
func sys_mq_getsetattr(g, a):
    let f = mq_of(g, a[0])
    if f == nil:
        return -EBADF
    if a[2] != 0:
        let b = []
        for i in range(64):
            b.append(0)
        put64(b, 0, 0o4000 if f.nonblock else 0)
        put64(b, 8, f.q.maxmsg)
        put64(b, 16, f.q.msgsize)
        put64(b, 24, len(f.q.msgs))
        let r = wr(g, a[2], sslcore.concat([b]))
        if r < 0:
            return r
    if a[1] != 0:
        let nb = rd(g, a[1], 8)
        if nb == nil:
            return -EFAULT
        f.nonblock = (u64(nb, 0) & 0o4000) != 0
    return 0

# ================= io_uring (a small one): the rings live in the program's memory, every request runs when io_uring_enter submits it =================
# One mapping holds both rings (IORING_FEAT_SINGLE_MMAP): the SQ ring at 0 {head 0, tail 4, mask 8, entries 12, flags 16, dropped 20, array 64},
# the CQ ring after it {head 0, tail 4, mask 8, entries 12, overflow 16, flags 20, cqes 64}. The SQEs are a second mapping (offset 0x10000000).
func sys_io_uring_setup(g, a):
    let n = a[0]
    if n <= 0 or n > 4096:
        return -EINVAL
    let e = 1
    while e < n:
        e = e * 2
    let ce = e * 2
    let cqo = (64 + 4 * e + 63) & ~63
    let total = cqo + 64 + 16 * ce
    let r = {kind: "uring", entries: e, cqentries: ce, cqo: cqo, bytes: total, ring: 0, sqes: 0, ev: 0}
    let b = []
    for i in range(120):
        b.append(0)
    put32(b, 0, e)
    put32(b, 4, ce)
    put32(b, 20, 1 | 2)                           # IORING_FEAT_SINGLE_MMAP | IORING_FEAT_NODROP
    put32(b, 40, 0)                               # sq_off: head, tail, ring_mask, ring_entries, flags, dropped, array
    put32(b, 44, 4)
    put32(b, 48, 8)
    put32(b, 52, 12)
    put32(b, 56, 16)
    put32(b, 60, 20)
    put32(b, 64, 64)
    put32(b, 80, cqo)                             # cq_off: head, tail, ring_mask, ring_entries, overflow, cqes, flags
    put32(b, 84, cqo + 4)
    put32(b, 88, cqo + 8)
    put32(b, 92, cqo + 12)
    put32(b, 96, cqo + 16)
    put32(b, 100, cqo + 64)
    put32(b, 104, cqo + 20)
    let w = wr(g, a[1], sslcore.concat([b]))
    if w < 0:
        return w
    return g.alloc_fd(r)

func uring_map(g, f, addr, n, off, prot):
    let sqes = off == 0x10000000
    if not sqes and off != 0 and off != 0x8000000:
        return -EINVAL
    let need = f.entries * 64 if sqes else f.bytes
    if n < need:
        return -EINVAL
    if sqes and f.sqes != 0:
        return -EINVAL
    if not sqes and f.ring != 0:
        return -EINVAL
    if lx.map(g.pid, addr, n, 3) != 0:
        return -ENOMEM
    lazy_remove(g, addr, addr + n)
    vm_add(g, addr, addr + n, prot & 7, "[io_uring]")
    if sqes:
        f.sqes = addr
    else:
        f.ring = addr
        let h = []
        for i in range(16):
            h.append(0)
        put32(h, 8, f.entries - 1)
        put32(h, 12, f.entries)
        wr(g, addr, sslcore.concat([h]))
        let c = []
        for i in range(16):
            c.append(0)
        put32(c, 8, f.cqentries - 1)
        put32(c, 12, f.cqentries)
        wr(g, addr + f.cqo, sslcore.concat([c]))
    return addr

func uring_op(g, sqe):
    let op = sqe[0]
    let fd = i32(u32(sqe, 4))
    let off = u64(sqe, 8)
    let addr = u64(sqe, 16)
    let len_ = u32(sqe, 24)
    let fl = u32(sqe, 28)
    if op == 0:
        return 0
    if op == 1 or op == 2:                        # READV, WRITEV
        if off == -1:
            return sys_readv(g, [fd, addr, len_, 0, 0, 0]) if op == 1 else sys_writev(g, [fd, addr, len_, 0, 0, 0])
        return sys_preadv(g, [fd, addr, len_, off, 0, 0]) if op == 1 else sys_pwritev(g, [fd, addr, len_, off, 0, 0])
    if op == 22:                                  # READ
        return sys_read(g, [fd, addr, len_, 0, 0, 0]) if off == -1 else sys_pread(g, [fd, addr, len_, off, 0, 0])
    if op == 23:                                  # WRITE
        return sys_write(g, [fd, addr, len_, 0, 0, 0]) if off == -1 else sys_pwrite(g, [fd, addr, len_, off, 0, 0])
    if op == 3:                                   # FSYNC
        return 0 if g.fds[fd] != nil else -EBADF
    if op == 18:                                  # OPENAT (len = mode, open_flags at 28)
        return sys_openat(g, [fd, addr, fl, len_, 0, 0])
    if op == 19:                                  # CLOSE
        return sys_close(g, [fd, 0, 0, 0, 0, 0])
    if op == 26:                                  # SEND
        return sys_sendto(g, [fd, addr, len_, fl, 0, 0])
    if op == 27:                                  # RECV
        return sys_recvfrom(g, [fd, addr, len_, fl, 0, 0])
    if op == 13:                                  # ACCEPT (addr = sockaddr *, off = the length pointer)
        return sys_accept(g, [fd, addr, off, fl, 0, 0])
    if op == 16:                                  # CONNECT (off = the address length)
        return sys_connect(g, [fd, addr, off, 0, 0, 0])
    return -EINVAL

func sys_io_uring_enter(g, a):
    let f = g.fds[i32(a[0])]
    if f == nil or f.kind != "uring":
        return -EBADF
    if f.ring == 0 or f.sqes == 0:
        return -EINVAL
    let hd = rd(g, f.ring, 8)
    if hd == nil:
        return -EFAULT
    let head = u32(hd, 0)
    let tail = u32(hd, 4)
    let todo = imin(a[1], (tail - head) & 0xFFFFFFFF)
    let done = 0
    let mask = f.entries - 1
    for i in range(todo):
        let ix = rd(g, f.ring + 64 + (((head + i) & mask) * 4), 4)
        if ix == nil:
            break
        let idx = u32(ix, 0)
        if idx >= f.entries:
            done += 1                             # a bad index is dropped
            continue
        let sqe = rd(g, f.sqes + idx * 64, 64)
        if sqe == nil:
            break
        let cq = rd(g, f.ring + f.cqo, 8)
        if cq == nil:
            break
        let ch = u32(cq, 0)
        let ct = u32(cq, 4)
        if ((ct - ch) & 0xFFFFFFFF) >= f.cqentries:
            break                                 # the completion ring is full: the rest stays queued
        let res = uring_op(g, sqe)
        let e = []
        for k in range(16):
            e.append(0)
        put64(e, 0, u64(sqe, 32))
        put32(e, 8, res)
        wr(g, f.ring + f.cqo + 64 + ((ct & (f.cqentries - 1)) * 16), sslcore.concat([e]))
        let nt = [0, 0, 0, 0]
        put32(nt, 0, (ct + 1) & 0xFFFFFFFF)
        wr(g, f.ring + f.cqo + 4, sslcore.concat([nt]))
        done += 1
    if done > 0:
        let nh = [0, 0, 0, 0]
        put32(nh, 0, (head + done) & 0xFFFFFFFF)
        wr(g, f.ring, sslcore.concat([nh]))
    return done if (done > 0 or todo == 0) else -11

func sys_io_uring_register(g, a):
    return -EINVAL

func sys_sched_prio(g, a):
    return 99 if a[0] == 1 or a[0] == 2 else 0
func sys_sched_prio_min(g, a):
    return 1 if a[0] == 1 or a[0] == 2 else 0

# mincore: every page the program has mapped counts as resident (as C-OS answers); a range that is not entirely mapped is ENOMEM, an address that is not
# page aligned EINVAL (Mesa's EGL tests whether a pointer is readable with mincore: it must see the unmapped address 3 as unmapped)
func sys_mincore(g, a):
    if (a[0] & 4095) != 0:
        return -EINVAL
    let n = (a[1] + 4095) // 4096
    if n <= 0:
        return 0
    let p = a[0]
    let stop = a[0] + n * 4096
    while p < stop:
        let r = vm_find(g, p)
        if r == nil or r[1] <= p:
            return -ENOMEM
        p = r[1]
    let ones = []
    for i in range(n):
        ones.append(1)
    return wr(g, a[2], sslcore.concat([ones]))

# link, linkat: a hard link (the lock files of the X server are made this way)
func do_link(g, old, new):
    if old == nil or new == nil:
        return -EFAULT
    try:
        fs.link(abspath_nf(g, old), abspath_nf(g, new))
        links_changed()
        return 0
    catch e:
        return -errno_of(e.kind)

func sys_link(g, a):
    return do_link(g, cstr(g, a[0]), cstr(g, a[1]))

func sys_linkat(g, a):
    let old = cstr(g, a[1])
    let new = cstr(g, a[3])
    if old == nil or new == nil:
        return -EFAULT
    let o = at_path(g, a[0], old, false)
    let n = at_path(g, a[2], new, false)
    if o == nil or n == nil:
        return -EBADF
    return do_link(g, o, n)

# getresuid, getresgid: root all three
func sys_getres(g, a):
    let z = sslcore.concat([[0, 0, 0, 0]])
    for i in range(3):
        if a[i] != 0 and wr(g, a[i], z) != 0:
            return -EFAULT
    return 0

func sys_eopnotsupp(g, a):
    return -95
func sys_enodata(g, a):
    return -61
func sys_eperm(g, a):
    return -1
func sys_rseq(g, a):
    return -38

func setup():
    table[0] = sys_read
    table[1] = sys_write
    table[2] = sys_open
    table[3] = sys_close
    table[4] = sys_stat
    table[5] = sys_fstat
    table[6] = sys_lstat
    table[8] = sys_lseek
    table[9] = (g, a) => logged("mmap", g, a, sys_mmap(g, a))
    for nr in [116, 117, 119, 122, 123, 125, 126, 135, 140, 141, 142, 143, 144, 145, 149, 150, 151, 152, 251, 252, 272, 306, 308, 314, 325]:
        table[nr] = sys_zero      # setgroups, setres[ug]id, setfs[ug]id, capget/capset, personality, [gs]etpriority, sched_*, mlock*, ioprio_*, unshare, syncfs, setns, sched_setattr, mlock2
    table[146] = sys_sched_prio
    table[147] = sys_sched_prio_min
    table[148] = sys_zero
    for nr in [188, 189, 190]:
        table[nr] = sys_eopnotsupp    # setxattr: not supported
    for nr in [191, 192, 193, 197, 198, 199]:
        table[nr] = sys_enodata       # getxattr, removexattr: no attributes
    for nr in [194, 195, 196]:
        table[nr] = sys_zero          # listxattr: an empty list
    table[253] = sys_inotify_init
    table[294] = sys_inotify_init
    table[254] = sys_inotify_add_watch
    table[255] = sys_inotify_rm_watch
    table[319] = (g, a) => logged("memfd_create", g, a, sys_memfd_create(g, a))
    table[334] = sys_rseq
    table[161] = sys_eperm
    table[27] = sys_mincore
    table[283] = sys_timerfd_create
    table[286] = sys_timerfd_settime
    table[287] = sys_timerfd_gettime
    table[118] = sys_getres
    table[120] = sys_getres
    table[86] = sys_link
    table[265] = sys_linkat
    table[29] = sys_shmget
    table[30] = sys_shmat
    table[31] = sys_shmctl
    table[67] = sys_shmdt
    table[10] = sys_mprotect
    table[11] = sys_munmap
    table[12] = sys_brk
    table[13] = sys_sigaction
    table[15] = sys_rt_sigreturn
    table[34] = sys_pause
    table[36] = sys_getitimer
    table[37] = sys_alarm
    table[38] = sys_setitimer
    table[222] = sys_timer_create
    table[223] = sys_timer_settime
    table[224] = sys_timer_gettime
    table[225] = sys_timer_getoverrun
    table[226] = sys_timer_delete
    table[127] = sys_sigpending
    table[128] = sys_sigtimedwait
    table[130] = sys_sigsuspend
    table[24] = sys_zero
    table[56] = sys_clone
    table[200] = sys_tkill
    table[204] = sys_sched_getaffinity
    table[234] = sys_tgkill
    table[273] = sys_zero
    table[14] = sys_sigprocmask
    table[16] = sys_ioctl
    table[17] = sys_pread
    table[18] = sys_pwrite
    table[20] = sys_writev
    table[21] = sys_access
    table[25] = sys_mremap
    table[28] = sys_zero
    table[22] = (g, a) => sys_pipe(g, [a[0], 0, 0])      # pipe(): no flags
    table[293] = sys_pipe
    table[32] = sys_dup
    table[57] = sys_fork
    table[58] = sys_fork
    table[59] = sys_execve
    table[61] = sys_wait4
    table[62] = sys_kill
    table[110] = sys_getppid
    table[33] = sys_dup2
    table[35] = sys_nanosleep
    table[39] = sys_getpid
    table[60] = sys_exit_thread
    table[63] = sys_uname
    table[72] = (g, a) => seals_logged(g, a, sys_fcntl(g, a))
    table[77] = (g, a) => logged("ftruncate", g, a, sys_ftruncate(g, a))
    table[79] = sys_getcwd
    table[80] = sys_chdir
    table[82] = sys_rename
    table[83] = sys_mkdir
    table[84] = sys_rmdir
    table[87] = sys_unlink
    table[89] = sys_readlink
    table[88] = sys_symlink
    table[266] = sys_symlinkat
    table[96] = sys_gettimeofday
    table[99] = sys_sysinfo
    table[102] = sys_getuid
    table[104] = sys_getuid
    table[107] = sys_getuid
    table[108] = sys_getuid
    table[111] = sys_getpgrp
    table[131] = sys_sigaltstack
    table[158] = sys_arch_prctl
    table[186] = sys_gettid
    table[202] = sys_futex
    table[217] = sys_getdents64
    table[218] = sys_set_tid_address
    table[228] = sys_clock_gettime
    table[230] = sys_clock_nanosleep
    table[231] = sys_exit
    table[257] = sys_openat
    table[262] = sys_newfstatat
    table[269] = sys_faccessat
    table[273] = sys_zero
    table[302] = sys_prlimit64
    table[318] = sys_getrandom
    table[41] = (g, a) => socket_logged(g, a, sys_socket(g, a))
    table[42] = (g, a) => connect_logged(g, a, sys_connect(g, a))
    table[43] = sys_accept3
    table[44] = sys_sendto
    table[45] = sys_recvfrom
    table[46] = sys_sendmsg
    table[47] = sys_recvmsg
    table[48] = sys_shutdown
    table[49] = sys_bind
    table[50] = sys_listen
    table[51] = sys_getsockname
    table[52] = sys_getpeername
    table[53] = sys_socketpair
    table[54] = sys_setsockopt
    table[55] = sys_getsockopt
    table[288] = sys_accept
    table[7] = sys_poll
    table[19] = sys_readv
    table[23] = sys_select
    table[26] = sys_msync
    table[40] = sys_sendfile
    table[73] = sys_noop_ok
    table[74] = sys_noop_ok
    table[75] = sys_noop_ok
    table[76] = sys_truncate
    table[81] = sys_fchdir
    table[85] = sys_creat
    table[90] = sys_chmod
    table[91] = sys_fchmod
    table[92] = sys_noop_ok
    table[93] = sys_noop_ok
    table[95] = sys_umask
    table[97] = sys_getrlimit
    table[98] = sys_getrusage
    table[100] = sys_times
    table[105] = sys_noop_ok
    table[106] = sys_noop_ok
    table[109] = sys_setpgid
    table[112] = sys_setsid
    table[113] = sys_noop_ok
    table[115] = sys_getgroups
    table[118] = sys_getresuid
    table[121] = sys_getpgid
    table[124] = sys_getpid
    table[137] = sys_statfs
    table[138] = sys_statfs
    table[157] = sys_prctl
    table[160] = sys_noop_ok
    table[162] = sys_noop_ok
    table[201] = sys_time
    table[203] = sys_noop_ok
    table[213] = sys_epoll_create
    table[221] = sys_noop_ok
    table[229] = sys_clock_getres
    table[232] = sys_epoll_wait
    table[233] = sys_epoll_ctl
    table[235] = sys_utimes
    table[258] = sys_mkdirat
    table[260] = sys_noop_ok
    table[263] = sys_unlinkat
    table[264] = sys_renameat
    table[267] = sys_readlinkat
    table[268] = sys_fchmodat
    table[270] = sys_pselect6
    table[271] = sys_ppoll
    table[277] = sys_noop_ok
    table[280] = sys_utimensat
    table[281] = sys_epoll_wait
    table[129] = sys_rt_sigqueueinfo
    table[122] = sys_zero              # setfsuid, setfsgid: the previous value is 0 (root)
    table[123] = sys_zero
    table[135] = sys_personality
    table[103] = sys_syslog
    table[187] = sys_noop_ok           # readahead
    table[261] = sys_futimesat
    table[272] = sys_eperm             # unshare, setns, mount, umount2, reboot, adjtimex, clock_adjtime: no namespaces, no mounts, no clock changes
    table[308] = sys_eperm
    table[165] = sys_eperm
    table[166] = sys_eperm
    table[169] = sys_eperm
    table[159] = sys_eperm
    table[305] = sys_eperm
    table[314] = sys_noop_ok           # sched_setattr
    table[315] = sys_sched_getattr
    table[310] = sys_process_vm_readv
    table[311] = sys_process_vm_writev
    table[278] = sys_vmsplice
    table[276] = sys_tee
    table[322] = sys_execveat
    table[64] = sys_semget
    table[65] = sys_semop
    table[66] = sys_semctl
    table[220] = sys_semtimedop
    table[68] = sys_msgget
    table[69] = sys_msgsnd
    table[70] = sys_msgrcv
    table[71] = sys_msgctl
    table[206] = sys_io_setup
    table[207] = sys_io_destroy
    table[208] = sys_io_getevents
    table[209] = sys_io_submit
    table[210] = sys_io_cancel
    table[333] = sys_io_pgetevents
    table[78] = sys_getdents
    table[240] = sys_mq_open
    table[241] = sys_mq_unlink
    table[242] = sys_mq_timedsend
    table[243] = sys_mq_timedreceive
    table[244] = sys_mq_notify
    table[245] = sys_mq_getsetattr
    table[425] = sys_io_uring_setup
    table[426] = sys_io_uring_enter
    table[427] = sys_io_uring_register
    table[434] = sys_pidfd_open
    table[424] = sys_pidfd_send_signal
    table[437] = sys_openat2
    table[441] = sys_epoll_pwait2
    table[133] = sys_mknod
    table[259] = sys_mknodat
    table[164] = sys_eperm             # settimeofday, clock_settime: the clock is the host's
    table[227] = sys_eperm
    table[170] = sys_noop_ok           # sethostname
    table[171] = sys_noop_ok           # setdomainname
    table[274] = sys_zero              # get_robust_list
    table[284] = sys_eventfd
    table[285] = sys_fallocate
    table[247] = sys_waitid
    table[290] = sys_eventfd
    table[291] = sys_epoll_create
    table[292] = sys_dup3
    table[295] = sys_preadv
    table[296] = sys_pwritev
    table[309] = sys_getcpu
    table[316] = sys_renameat
    table[326] = sys_copy_file_range
    table[327] = sys_preadv
    table[328] = sys_pwritev
    table[332] = sys_statx
    table[435] = sys_clone3
    table[436] = sys_close_range
    table[439] = sys_faccessat2
    table[452] = sys_noop_ok
    table[132] = sys_utime
    table[140] = sys_getpriority
    table[141] = sys_noop_ok
    table[142] = sys_noop_ok
    table[143] = sys_sched_getparam
    table[144] = sys_noop_ok
    table[145] = sys_noop_ok
    table[149] = sys_noop_ok           # mlock, munlock, mlockall, munlockall, mlock2: memory is never swapped
    table[150] = sys_noop_ok
    table[151] = sys_noop_ok
    table[152] = sys_noop_ok
    table[325] = sys_noop_ok
    table[94] = sys_noop_ok            # lchown
    table[114] = sys_noop_ok           # setregid, setresuid, setresgid, setgroups: the program is root
    table[116] = sys_noop_ok
    table[117] = sys_noop_ok
    table[119] = sys_noop_ok
    table[125] = sys_capget
    table[126] = sys_noop_ok
    table[251] = sys_noop_ok           # ioprio_set / get
    table[252] = sys_noop_ok
    table[306] = sys_noop_ok           # syncfs
    table[324] = sys_membarrier
    for md in [0, 1, 2]:
        let m = md
        table[188 + md] = (g, a) => xattr_set(g, m, a)
        table[191 + md] = (g, a) => xattr_get(g, m, a)
        table[194 + md] = (g, a) => xattr_list(g, m, a)
        table[197 + md] = (g, a) => xattr_remove(g, m, a)
    # what a container without privileges answers: refused (the rest is ENOSYS, see the dispatch default)
    for n in [101, 153, 154, 155, 163, 167, 168, 172, 173, 175, 176, 179, 246, 298, 304, 313, 320]:
        table[n] = sys_eperm          # ptrace, vhangup, pivot_root, acct, swapon/off, iopl/ioperm, modules, quotactl, kexec, perf_event_open, open_by_handle_at
    for n in [237, 238, 256]:
        table[n] = sys_zero           # mbind, set_mempolicy, migrate_pages
    table[239] = sys_get_mempolicy
    table[317] = sys_seccomp
    table[312] = sys_kcmp
    table[438] = sys_pidfd_getfd
    table[440] = sys_process_madvise
    table[447] = sys_memfd_secret
    table[448] = sys_process_mrelease
    table[449] = sys_futex_waitv
    for n in [321, 323, 300, 301]:
        table[n] = sys_eperm          # bpf, userfaultfd, fanotify: not available to this container (landlock and the new mount API stay ENOSYS: a program falls back)
    table[219] = sys_restart_syscall
    table[303] = sys_enotsup           # name_to_handle_at
    table[329] = sys_pkey_mprotect
    table[330] = sys_pkey_alloc
    table[331] = (g, a) => -EINVAL     # pkey_free
    table[282] = (g, a) => sys_signalfd4(g, [a[0], a[1], a[2], 0])
    table[289] = sys_signalfd4
    table[299] = sys_recvmmsg
    table[307] = sys_sendmmsg
    table[275] = sys_splice
    table[297] = sys_rt_tgsigqueueinfo

# one forwarded system call of guest `g`
func serve_call(g, text):
    let v = lx.parse7(text)
    let nr = v[0]
    let a = v.slice(1, 7)
    g.calls += 1
    let f = table[nr]
    let t_start = psys.ms()
    last_nr[cur_tid] = nr
    cur_nr = nr
    let r = nil
    if f == nil:
        if verbose:
            log("pid " .. to_string(g.pid) .. ": unimplemented system call " .. to_string(nr))
        r = -ENOSYS
    else:
        try:
            r = f(g, a)
        catch e:
            log("pid " .. to_string(g.pid) .. ": system call " .. to_string(nr) .. " failed inside linuxd: " .. to_string(e))
            r = -5
    let t_end = psys.ms()
    if verbose == "prof" or verbose == "beat":
        let pr = prof[nr]
        if pr == nil:
            pr = [0, 0]
            prof[nr] = pr
        pr[0] += 1
        pr[1] += t_end - t_start
        prof_busy += t_end - t_start
    if verbose and psys.ms() - t_start > 150:
        log("slow: tid " .. to_string(cur_tid) .. " syscall " .. to_string(nr) .. " (" .. to_string(a[0]) .. "," .. to_string(a[1]) .. "," .. to_string(a[2]) .. ") took " .. to_string(psys.ms() - t_start) .. " ms")
    if verbose == "trace" and cur_tid >= 7:
        log("tid " .. to_string(cur_tid) .. " syscall " .. to_string(nr) .. " (" .. to_string(a[0]) .. "," .. to_string(a[1]) .. "," .. to_string(a[2]) .. ") = " .. to_string(r))
    if r != nil:
        reply(cur_tid, r)

func measure_fs():
    fs.call("benchblk")
    let tr0 = psys.ms()
    for i in range(40):
        fs.stat("/")
    log("fs.stat round trip: " .. to_string((psys.ms() - tr0) * 1000 // 40) .. " us")
    let tr1 = psys.ms()
    for i in range(10):
        fs.read_bytes("/usr/lib/firefox/libxul.so", i * 262144, 262144)
    log("fs.read_bytes 256 KiB: " .. to_string((psys.ms() - tr1) * 1000 // 10) .. " us")
    let tr2 = psys.ms()
    for i in range(10):
        fs.read_bytes("/usr/lib/firefox/libxul.so", i * 262144, 262144)
    log("fs.read_bytes 256 KiB again: " .. to_string((psys.ms() - tr2) * 1000 // 10) .. " us")
    let tr3 = psys.ms()
    for i in range(10):
        fs.read_bytes("/usr/lib/firefox/libxul.so", i * 4096, 4096)
    let tr4 = psys.ms()
    let tot = 0
    for i in range(10):
        tot += fs.read_into("/usr/lib/firefox/libxul.so", (20 + i) * 262144, 262144)
    log("fs.read_into 256 KiB: " .. to_string((psys.ms() - tr4) * 1000 // 10) .. " us, bytes " .. to_string(tot))
    log("fs.read_bytes 4 KiB: " .. to_string((psys.ms() - tr3) * 1000 // 10) .. " us")

# ================= the C-OS app store (github.com/kawanakatomoya374-pixel/C-OS-APPS) =================
# The desktop asks ("cosapp\tlist\t<base>" / "cosapp\tinstall\t<base>\t<id>"); this server owns the TCP/IP stack, so it downloads: the signed catalog and pack manifest
# (ECDSA release key), every chunk's SHA-256 and size are checked by the cosapps library, the files are written below /apps/<id> (C-OS programs) or the pack's own
# root, with the links and the executable bits. <base> is https://host/path/ (TLS, checked against /etc/ssl/certs/ca-certificates.crt) or http://host:port/path/
# (plain, for a mirror on the local network: the signatures and hashes protect the contents all the same). The server is busy during a download.
const COSAPP_DEFAULT = "https://kawanakatomoya374-pixel.github.io/C-OS-APPS/"

class PlainSource:
    let host = ""
    let port = 80
    let base = "/"
    func init(self, host, port, base):
        self.host = host
        self.port = port
        self.base = base
    func get(self, path):
        let st = net.st
        let ip = st.resolve(self.host)
        if ip == nil or ip == 0:
            return nil
        let c = st.tcp_connect(ip, self.port, 8000)
        if c == nil:
            return nil
        st.tcp_send(c, sslcore.from_str("GET " .. self.base .. path .. " HTTP/1.0\r\nHost: " .. self.host .. "\r\nConnection: close\r\n\r\n").to_array())
        st.tcp_flush(c, 10000)
        let buf = []
        while true:
            let p = st.tcp_recv(c, 65536, 15000)
            if p == nil or len(p) == 0:
                break
            buf.extend(p)
        st.tcp_close(c)
        let b = typed.u8(buf)
        let hdr_end = -1
        for i in range(len(buf) - 3):
            if buf[i] == 13 and buf[i + 1] == 10 and buf[i + 2] == 13 and buf[i + 3] == 10:
                hdr_end = i + 4
                break
        if hdr_end < 0:
            return nil
        let head = sslcore.to_str(b.slice(0, hdr_end))
        if not head.starts_with("HTTP/1.") or head.slice(9, 12) != "200":
            return nil
        return b.slice(hdr_end, len(buf))

class TlsSource:
    let inner = nil
    func init(self, host, base):
        let st = net.st
        let pem = nil
        let roots = []
        try:
            roots = sprintssl.load_roots(sslcore.to_str(fs.read_bytes("/etc/ssl/certs/ca-certificates.crt")))
        catch e:
            roots = []
        if len(roots) == 0:
            throw error("ECOSAPPS", "no CA bundle at /etc/ssl/certs/ca-certificates.crt")
        let now = nil
        try:
            now = sprintssl.unix_time(urtc.now())
        catch e:
            now = nil
        self.inner = cosapps.HttpsSource(host, base, () => cosapp_transport(host), roots, now)
    func get(self, path):
        return self.inner.get(path)

func cosapp_transport(host):
    let st = net.st
    let ip = st.resolve(host)
    if ip == nil or ip == 0:
        throw error("ECOSAPPS", "cannot resolve " .. host)
    let c = st.tcp_connect(ip, 443, 8000)
    if c == nil:
        throw error("ECOSAPPS", "cannot connect to " .. host)
    return sprintssl.TcpTransport(st, c)

func cosapp_source(base):
    if base == "" or base == nil:
        base = COSAPP_DEFAULT
    let https = base.starts_with("https://")
    let rest = base.slice(8 if https else 7, len(base))
    let slash = rest.find("/")
    let hostport = rest.slice(0, slash) if slash >= 0 else rest
    let path = rest.slice(slash, len(rest)) if slash >= 0 else "/"
    if https:
        return TlsSource(hostport, path)
    let colon = hostport.find(":")
    if colon >= 0:
        return PlainSource(hostport.slice(0, colon), to_int(hostport.slice(colon + 1, len(hostport))), path)
    return PlainSource(hostport, 80, path)

func cosapp_run(src_pid, q):
    if not net_up():
        ipc.send(src_pid, "cosapp_err\tthe network is not available")
        return nil
    net.link.sync_wait = true
    net.st.async_mode = false
    try:
        log("cosapp " .. q[1] .. " " .. (q[2] if len(q) > 2 else ""))
        let source = cosapp_source(q[2] if len(q) > 2 else "")
        if q[1] == "list":
            let apps = cosapps.catalog(source)
            log("cosapp: catalog verified, " .. to_string(len(apps)) .. " apps")
            let lines = []
            for a in apps:
                lines.append(a.id .. "|" .. a.title .. "|" .. a.version .. "|" .. to_string(a.download) .. "|" .. to_string(a.installed))
            ipc.send(src_pid, "cosapp_list\t" .. lines.join("\n"))
        elif q[1] == "install":
            let id = q[3]
            let dir = "firefox" if id == "firefox" else "apps/" .. id
            let sink = cosapps.BackendSink(fs, "")
            # the pack's root (from its manifest) decides where the files go: look at it first
            let mtext = source.get(dir .. "/linuxpack.manifest")
            if mtext == nil:
                throw error("ECOSAPPS", "no such app: " .. id)
            let mbody = cosapps.verify(mtext)
            if mbody == nil:
                throw error("ECOSAPPS", "the pack manifest's signature is not valid")
            let pk = cosapps.parse_pack(mbody)
            sink.root = pk.root if pk.root != nil else ""        # a pack without a root is a Linux pack: its files go to / (usr/bin/..., etc/...)
            let total = len(pk.chunks)
            ipc.send(src_pid, "cosapp_progress\t" .. id .. "\t0\t" .. to_string(total))
            let pack = cosapps.install(source, dir, sink, (i, n) => ipc.send(src_pid, "cosapp_progress\t" .. id .. "\t" .. to_string(i) .. "\t" .. to_string(n)))
            for p in sink.links:
                try:
                    let lp = sink.root .. "/" .. p
                    if not fs.exists(lp):
                        fs.symlink(sink.links[p], lp)
                catch e:
                    pass
            for p in sink.exec:
                try:
                    fs.chmod(sink.root .. "/" .. p, 493)
                catch e:
                    pass
            fs.sync()
            ipc.send(src_pid, "cosapp_done\t" .. id .. "\t" .. sink.root .. "\t" .. (pack.exec ?? "") .. "\t" .. to_string(sink.count) .. "\t" .. (pack.args ?? ""))
        else:
            ipc.send(src_pid, "cosapp_err\tunknown request")
    catch e:
        log("cosapp failed: " .. to_string(e))
        ipc.send(src_pid, "cosapp_err\t" .. to_string(e))
    net.link.sync_wait = false
    net.st.async_mode = true

# ---- AI chat (Ring3): the chat window of the desktop asks ("ai\tchat\t<base>\t<key>") to POST the JSON request it wrote to /etc/ai.req to <base>/chat/completions
# (an OpenAI-compatible API: Groq, OpenAI, a llama.cpp server on the network ...). <base> is https://host/path (TLS, checked against the CA bundle) or http://host:port/path.
# The answer's body is written to /etc/ai.resp and the desktop is told ("ai_done\t<status>"); the key only ever goes into the Authorization header of this connection.
func ai_split(base):
    let https = base.starts_with("https://")
    let rest = base.slice(8 if https else 7, len(base))
    let slash = rest.find("/")
    let hostport = rest.slice(0, slash) if slash >= 0 else rest
    let path = rest.slice(slash, len(rest)) if slash >= 0 else ""
    while path.ends_with("/"):
        path = path.slice(0, len(path) - 1)
    let port = 443 if https else 80
    let colon = hostport.find(":")
    let host = hostport
    if colon >= 0:
        host = hostport.slice(0, colon)
        port = to_int(hostport.slice(colon + 1, len(hostport)))
    return {https: https, host: host, port: port, path: path}

func ai_post(base, key, body):
    let u = ai_split(base)
    let st = net.st
    let ip = st.resolve(u.host)
    if ip == nil or ip == 0:
        throw error("EAI", "cannot resolve " .. u.host)
    let c = st.tcp_connect(ip, u.port, 8000)
    if c == nil:
        throw error("EAI", "cannot connect to " .. u.host)
    let hdrs = ["Content-Type: application/json", "Accept: application/json"]
    if key != "":
        hdrs.append("Authorization: Bearer " .. key)
    let path = u.path .. "/chat/completions"
    if u.https:
        let roots = []
        try:
            roots = sprintssl.load_roots(sslcore.to_str(fs.read_bytes("/etc/ssl/certs/ca-certificates.crt")))
        catch e:
            roots = []
        if len(roots) == 0:
            st.tcp_close(c)
            throw error("EAI", "no CA bundle at /etc/ssl/certs/ca-certificates.crt")
        let now = nil
        try:
            now = sprintssl.unix_time(urtc.now())
        catch e:
            now = nil
        let t = sprintssl.TcpTransport(st, c)
        let conn = sprintssl.connect(t, u.host, roots, now)
        let r = sprintssl.http_request(conn, u.host, "POST", path, hdrs, body, 120000)
        conn.close()
        try:
            t.close()
        catch e:
            pass
        return r
    st.tcp_send(c, sslcore.from_str("POST " .. path .. " HTTP/1.0\r\nHost: " .. u.host .. "\r\n" .. hdrs.join("\r\n") .. "\r\nContent-Length: " .. to_string(len(body)) .. "\r\nConnection: close\r\n\r\n").to_array())
    st.tcp_send(c, body.to_array())
    st.tcp_flush(c, 10000)
    let buf = []
    while true:
        let p = st.tcp_recv(c, 65536, 120000)
        if p == nil or len(p) == 0:
            break
        buf.extend(p)
    st.tcp_close(c)
    let b = typed.u8(buf)
    let he = -1
    for i in range(len(buf) - 3):
        if buf[i] == 13 and buf[i + 1] == 10 and buf[i + 2] == 13 and buf[i + 3] == 10:
            he = i + 4
            break
    if he < 0:
        throw error("EAI", "no answer from " .. u.host)
    let head = sslcore.to_str(b.slice(0, he))
    return {status: to_int(head.slice(9, 12)), body: b.slice(he, len(buf))}

# ---- local models: "ai\tpull\t<url>\t<dest>\t<bytes>" downloads a model file (GGUF) of the AI chat: http(s), redirects are followed (Hugging Face sends the file from a CDN), the file grows as
# <dest>.part (a restart continues where it stopped, with a Range request), and "ai_pull\t<done>\t<total>" tells the desktop how far it is; "ai_pulled\t<dest>\t<bytes>" ends it. The hash is checked
# afterwards by the Linux program `sp-ai --verify` (native speed). The server is busy meanwhile, as in a store download.
class PlainConn:
    let st = nil
    let c = nil
    func init(self, st, c):
        self.st = st
        self.c = c
    func write(self, b):
        self.st.tcp_send(self.c, b.to_array())
        self.st.tcp_flush(self.c, 10000)
    func read(self, max, ms):
        let p = self.st.tcp_recv(self.c, max, ms)
        if p == nil:
            return nil
        return typed.u8(p)
    func close(self):
        self.st.tcp_close(self.c)

func ai_open_conn(u):
    let st = net.st
    let ip = st.resolve(u.host)
    if ip == nil or ip == 0:
        throw error("EAI", "cannot resolve " .. u.host)
    let c = st.tcp_connect(ip, u.port, 10000)
    if c == nil:
        throw error("EAI", "cannot connect to " .. u.host)
    if not u.https:
        return PlainConn(st, c)
    let roots = []
    try:
        roots = sprintssl.load_roots(sslcore.to_str(fs.read_bytes("/etc/ssl/certs/ca-certificates.crt")))
    catch e:
        roots = []
    if len(roots) == 0:
        st.tcp_close(c)
        throw error("EAI", "no CA bundle at /etc/ssl/certs/ca-certificates.crt")
    let now = nil
    try:
        now = sprintssl.unix_time(urtc.now())
    catch e:
        now = nil
    return sprintssl.connect(sprintssl.TcpTransport(st, c), u.host, roots, now)

func ai_pull(src_pid, q):
    if not net_up():
        ipc.send(src_pid, "ai_pull_err\tthe network is not available")
        return nil
    net.link.sync_wait = true
    net.st.async_mode = false
    let conn = nil
    try:
        let url = q[2]
        let dest = q[3]
        let part = dest .. ".part"
        let want = to_int(q[4]) if len(q) > 4 else 0
        let have = 0
        try:
            have = fs.stat(part).size
        catch e:
            have = 0
        if want > 0 and have > want:
            have = 0
        for hop in range(6):
            let u = ai_split(url)
            let target = u.path
            if target == "":
                target = "/"
            conn = ai_open_conn(u)
            let hdrs = ["Range: bytes=" .. to_string(have) .. "-"] if have > 0 else []
            let r = sprintssl.http_start(conn, u.host, "GET", target, hdrs, nil, 30000)
            if r.status >= 300 and r.status < 400 and r.headers["location"] != nil:
                let loc = r.headers["location"]
                if loc.starts_with("/"):
                    loc = (("https://" if u.https else "http://") .. u.host .. loc)
                url = loc
                try:
                    conn.close()
                catch e:
                    pass
                conn = nil
                continue
            if r.status != 200 and r.status != 206:
                throw error("EAI", "HTTP " .. to_string(r.status) .. " for the model file")
            if r.status == 200:
                have = 0                                         # the server ignored the Range request: from the start
            let total = have + to_int(r.headers["content-length"] ?? "0")
            if want > 0:
                total = want
            let off = have
            let first = (have == 0)
            let last_report = off
            let body = r.rest
            while true:
                if len(body) > 0:
                    fs.write_bytes(part, body, off, first)
                    first = false
                    off += len(body)
                    if off - last_report >= 4194304:
                        last_report = off
                        ipc.send(src_pid, "ai_pull\t" .. to_string(off) .. "\t" .. to_string(total))
                if total > 0 and off >= total:
                    break
                body = conn.read(262144, 60000)
                if body == nil or len(body) == 0:
                    break
            conn.close()
            conn = nil
            if total > 0 and off < total:
                throw error("EAI", "the download stopped at " .. to_string(off // 1048576) .. " MiB of " .. to_string(total // 1048576) .. " (press Download again to continue)")
            if fs.exists(dest):
                fs.unlink(dest)
            fs.rename(part, dest)
            fs.sync()
            ipc.send(src_pid, "ai_pulled\t" .. dest .. "\t" .. to_string(off))
            net.link.sync_wait = false
            net.st.async_mode = true
            return nil
        throw error("EAI", "too many redirects")
    catch e:
        log("ai pull failed: " .. to_string(e))
        if conn != nil:
            try:
                conn.close()
            catch e2:
                pass
        ipc.send(src_pid, "ai_pull_err\t" .. to_string(e))
    net.link.sync_wait = false
    net.st.async_mode = true

func ai_run(src_pid, q):
    if not net_up():
        ipc.send(src_pid, "ai_err\tthe network is not available")
        return nil
    net.link.sync_wait = true
    net.st.async_mode = false
    try:
        let body = fs.read_bytes("/etc/ai.req")                  # (bytes: the text is UTF-8)
        log("ai chat " .. q[2] .. " (" .. to_string(len(body)) .. " bytes)")
        let r = ai_post(q[2], q[3] if len(q) > 3 else "", body)
        fs.write_bytes("/etc/ai.resp", r.body, 0, true)
        ipc.send(src_pid, "ai_done\t" .. to_string(r.status))
    catch e:
        log("ai failed: " .. to_string(e))
        ipc.send(src_pid, "ai_err\t" .. to_string(e))
    net.link.sync_wait = false
    net.st.async_mode = true

func serve_request(src, text):
    if aud_srv != nil and src == aud_srv:
        audio_reply()
        return true
    let q = text.split("\t")
    if q[0] == "cosapp":
        cosapp_run(src, q)
        return true
    if q[0] == "ai" and len(q) > 1 and q[1] == "pull":
        ai_pull(src, q)
        return true
    if q[0] == "ai":
        ai_run(src, q)
        return true
    if q[0] == "run":
        let argv = q[2].split("\x1f") if len(q) > 2 and q[2] != "" else [q[1]]
        let envp = q[3].split("\x1f") if len(q) > 3 and q[3] != "" else []
        let r = start_program(src, q[1], argv, envp)
        if type(r) == "string":
            ipc.send(src, "err\t" .. r)
        else:
            ipc.send(src, "ok\t" .. to_string(r[0]))
    elif q[0] == "ptyrun":
        # ptyrun <rows> <cols> <cwd> <path> <argv> <env>: runs a program on a new pseudo terminal; output comes back as "pty_out <n> <hex>", the end as "pty_hup <n>" and "exit"
        let pty = pty_new()
        if pty == nil:
            ipc.send(src, "err\tno free pseudo terminal")
        else:
            pty.rows = to_int(q[1])
            pty.cols = to_int(q[2])
            pty.sub = src
            pty.mfd = {kind: "ptm", pty: pty, refs: 1}
            let argv2 = q[5].split("\x1f") if len(q) > 5 and q[5] != "" else [q[4]]
            let envp2 = q[6].split("\x1f") if len(q) > 6 and q[6] != "" else []
            let r2 = start_program(src, q[4], argv2, envp2, pty)
            if type(r2) == "string":
                ptys[pty.n] = nil
                ipc.send(src, "err\t" .. r2)
            else:
                if q[3] != "":
                    guests[r2[0]].cwd = q[3]
                ipc.send(src, "ok\t" .. to_string(pty.n) .. "\t" .. to_string(r2[0]))
    elif q[0] == "ptyin":
        let pty3 = ptys[to_int(q[1])]
        if pty3 != nil and pty3.master:
            let raw = sslcore.unhex(q[2])
            for i in range(len(raw)):
                pty_input_byte(pty3, raw[i])
    elif q[0] == "ptysize":
        let pty4 = ptys[to_int(q[1])]
        if pty4 != nil:
            let changed = pty4.rows != to_int(q[2]) or pty4.cols != to_int(q[3])
            pty4.rows = to_int(q[2])
            pty4.cols = to_int(q[3])
            if changed:
                pty_signal(pty4, 28)
    elif q[0] == "ptyclose":
        let pty5 = ptys[to_int(q[1])]
        if pty5 != nil and pty5.mfd != nil:
            let mf = pty5.mfd
            pty5.mfd = nil
            pty5.sub = 0
            fclose(mf)
    elif q[0] == "verbose":
        verbose = q[1] if len(q) > 1 else true
        ipc.send(src, "ok")
        if verbose == "beat":
            measure_fs()
    elif q[0] == "shmfile":                    # the kernel segment behind a shared file mapping (the X screen): guid shows it as a window
        let sf = sharedfiles[q[1]]
        if sf == nil:
            ipc.send(src, "shmseg\t0\t0")
        else:
            ipc.send(src, "shmseg\t" .. to_string(sf[0]) .. "\t" .. to_string(sf[2]))
    elif q[0] == "snap":                       # write a shared file mapping back into its file (to look at what a program drew)
        ipc.send(src, "ok\t" .. to_string(shared_writeback(q[1])))
    elif q[0] == "quit":
        if verbose == "prof":
            log("prof: lx.write " .. to_string(prof_wr) .. " ms for " .. to_string(prof_wrn) .. " bytes; do_read " .. to_string(prof_rd) .. " ms")
            log("prof: " .. to_string(prof_busy) .. " ms inside system calls of " .. to_string(psys.ms()) .. " ms")
            for nr in keys(prof):
                if prof[nr][1] > 20:
                    log("prof: syscall " .. to_string(nr) .. " x" .. to_string(prof[nr][0]) .. " " .. to_string(prof[nr][1]) .. " ms")
        ipc.send(src, "ok")
        return false
    return true

try:
    fs = fsclient.connect(3000)
catch e:
    log("no file system server: " .. to_string(e))
setup()
if ipc.lookup("net") != nil:
    net_up()
ipc.register("linux")
log("serving as \"linux\", pid " .. to_string(psys.pid()))
let running = true
while running:
    try:
        io.flush()
        let tmo = next_wake()
        let wd = waiter_deadline()
        let ad = alarm_deadline()
        if ad != 0 and (wd == 0 or ad < wd):
            wd = ad
        let td = timerfd_deadline()
        if td != 0 and (wd == 0 or td < wd):
            wd = td
        if wd != 0 and (tmo == 0 or wd < tmo):
            tmo = wd
        if verbose == "beat":
            if next_beat == 0:
                next_beat = psys.ms() + 20000
            let until_beat = imax(1, next_beat - psys.ms())
            if tmo == 0 or until_beat < tmo:
                tmo = until_beat              # wake up for the heartbeat even when nothing happens (the timeout is relative, in ms)
        let nd = net_deadline()
        if nd != 0 and (tmo == 0 or nd < tmo):
            tmo = nd                          # the stack's own timers: sleep until the next one, no polling
        let m = nil
        let t_wait = psys.ms()
        if fs != nil and len(fs.backlog) > 0:
            m = fs.backlog.remove_at(0)           # a message that came in while we waited for fsd
        else:
            m = ipc.recv_from(true, tmo)
        let tw = psys.ms()
        if tmo != 0 and tw - t_wait >= tmo - 1 or len(alarms) > 0 or len(ptimers) > 0:      # (a timer may be due: sleepers, alarms, timers)
            wake_sleepers()
            fire_alarms()
        prof_add(9004, psys.ms() - tw)
        if verbose == "beat" and psys.ms() >= next_beat:
            next_beat = psys.ms() + 20000
            let line = ""
            for t in keys(tmap):
                let gg = tmap[t]
                line = line .. " " .. to_string(t) .. ":" .. to_string(last_nr[t]) .. "/" .. to_string(gg.calls if gg != nil else 0) .. ("*" if blocked[t] != nil else "")
            log("sizes: sleepers " .. to_string(len(sleepers)) .. " waiters " .. to_string(len(waiters)) .. " ptimers " .. to_string(len(keys(ptimers))) .. " alarms " .. to_string(len(keys(alarms))) .. " timerfds " .. to_string(len(timerfds)) .. " tmap " .. to_string(len(keys(tmap))) .. " blocked " .. to_string(len(keys(blocked))) .. " futex_q " .. to_string(len(keys(futex_q))))
            log("beat at " .. to_string(psys.ms()) .. " ms (tid:last syscall/calls, * blocked):" .. line)
            beat_n += 1
            if beat_n % 3 == 0:
                let top = []
                for nr in keys(prof):
                    top.append([prof[nr][1], nr, prof[nr][0]])
                top.sort((x, y) => x[0] > y[0])
                let tl = ""
                for i in range(imin(8, len(top))):
                    tl = tl .. " " .. to_string(top[i][1]) .. ":" .. to_string(top[i][2]) .. "x/" .. to_string(top[i][0]) .. "ms"
                log("gc: " .. to_string(gc.stats()["collections"]) .. " collections, heap " .. to_string(gc.stats()["heap_bytes"] // 1048576) .. " MiB")
                log("prof: " .. to_string(prof_busy) .. " ms inside system calls (of " .. to_string(psys.ms()) .. " ms); top by time:" .. tl)
                let byc = []
                let total = 0
                for nr in keys(prof):
                    byc.append([prof[nr][0], nr, prof[nr][1]])
                    total += prof[nr][0]
                byc.sort((x, y) => x[0] > y[0])
                let cl = ""
                for i in range(imin(12, len(byc))):
                    cl = cl .. " " .. to_string(byc[i][1]) .. ":" .. to_string(byc[i][0]) .. "x"
                log("prof: " .. to_string(total) .. " calls; top by count:" .. cl)
                let xl = ""
                for nr in keys(prof):
                    if nr < 9000 and prof[nr][0] >= 200:
                        xl = xl .. " " .. to_string(nr) .. ":" .. to_string(prof[nr][0]) .. "c/" .. to_string(xrd[nr] if nr in xrd else 0) .. "r/" .. to_string(xwr[nr] if nr in xwr else 0) .. "w"
                log("xing:" .. xl)
            if beat_n % 3 == 0:                      # keep the files behind shared mappings (the X screen) up to date on the volume, so a run that gets cut off still leaves its picture
                for path in keys(sharedfiles):
                    shared_writeback(path)
        if m == nil:
            net_pump()
            recheck()
            continue
        let src = m[0]
        let text = m[1]
        let quiet = false
        if verbose == "trace" and src >= 7:
            log("recv from " .. to_string(src) .. ": " .. text.slice(0, imin(30, len(text))))
        if net != nil and src == net.link.pid:
            net_message(text)
            recheck()
            continue
        let g = tmap[src]
        if g != nil:
            if text == "S":
                cur_tid = src
                serve_signal_check(g, src)
            elif text.starts_with("P\t"):
                cur_tid = src
                let tp = psys.ms()
                serve_lazy(g, src, text.split("\t"))
                prof_add(9001, psys.ms() - tp)
            elif text.starts_with("F\t"):
                cur_tid = src
                let tf = psys.ms()
                serve_fault(g, src, text.split("\t"))
                prof_add(9002, psys.ms() - tf)
            elif text.starts_with("X\t"):
                # the kernel ended it: the whole process goes
                let code = to_int(text.slice(2))
                ended(g, 11 if code == 139 else code)
            else:
                cur_tid = src
                quiet_call = false
                serve_call(g, text)
                quiet = quiet_call or QUIET[last_nr[src]] == true
        elif text.starts_with("X\t"):
            pass          # a program we already finished
        else:
            running = serve_request(src, text)
        if not quiet:
            let tr = psys.ms()
            recheck()
            prof_add(9003, psys.ms() - tr)
    catch e:
        log("main loop error: " .. to_string(e))
log("bye")
