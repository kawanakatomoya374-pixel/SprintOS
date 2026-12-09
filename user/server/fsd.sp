# fsd: the file system server. A user process (not part of the kernel) that owns the ATA disk (the kernel opens its I/O ports) and a SprintFS volume
# on it, and serves other processes over messages. Clients are found with ipc.lookup("fs"); the protocol (see fsclient.sp) is one request message
# per operation, tab separated, answered by "ok<TAB>..." or "err<TAB>KIND<TAB>message". File contents travel through a shared-memory segment
# each client sets up with "attach" (the kernel tells fsd who sent a message, so a request cannot pretend to be another process).
import io
import ipc
import blk
import typed
import psys
import sprintfs
import str

let rd_n = 0
let rd_open = 0
let rd_read = 0
let rd_put = 0
let rd_bytes = 0

func log(s):
    print("[fsd] " .. s)

let volume = nil
let disks = blk.probe()
for d in disks:
    if volume == nil:
        try:
            volume = sprintfs.mount(d)
            log("mounted SprintFS from " .. d.model .. " (" .. to_string(d.blocks() * 4096 // 1048576) .. " MiB)")
        catch e:
            log("disk " .. d.model .. ": not SprintFS (" .. e.message .. ")")
if volume == nil:
    log("no SprintFS volume found")
    ipc.register("fs")
    # keep answering so that clients get a clear error instead of waiting for ever
let clients = {}      # pid -> [address, bytes] of its shared buffer

func ok(rest = ""):
    return "ok" .. ("\t" .. rest if rest != "" else "")

func fail(kind, msg):
    return "err\t" .. kind .. "\t" .. msg

func buf_of(src):
    return clients[to_string(src)] if to_string(src) in clients else nil

let ino_cache = {}     # path -> inode of the files read lately: a path is looked up in the directories (about 4 ms) once; any operation that is not a read forgets them
const READ_OPS = {attach: true, stat: true, lstat: true, read: true, readinto: true, list: true, benchblk: true, readlink: true, exists: true, statfs: true}

func handle(src, q):
    let op = q[0]
    if not (op in READ_OPS):
        ino_cache = {}
    if op == "attach":
        let seg = ipc.shm_open(to_int(q[1]))
        clients[to_string(src)] = seg
        return ok(to_string(seg[1]))
    if volume == nil:
        return fail("ENODEV", "no file system volume")
    if op == "benchblk":                       # a measurement (verbose linuxd runs): the raw device, and the same bytes through the file system
        let dv = disks[0]
        let t0 = psys.ms()
        for i in range(10):
            dv.read_run(100000 + i * 64, 64)
        let t1 = psys.ms()
        for i in range(10):
            dv.read(200000 + i)
        let t2 = psys.ms()
        let f2 = volume.open("/usr/lib/firefox/libxul.so", "r")
        let t3 = psys.ms()
        for i in range(10):
            f2.seek(i * 262144)
            f2.read(262144)
        let t4 = psys.ms()
        f2.close()
        let t5 = psys.ms()
        let bufs = []
        for i in range(10):
            bufs.append(typed.u8(262144))
        let t6 = psys.ms()
        for i in range(10):
            bufs[i].set_from(bufs[(i + 1) % 10], 0)
        let t7 = psys.ms()
        for i in range(10):
            let sl = bufs[i].slice(0, 262144)
        let t8 = psys.ms()
        log("benchblk: typed.u8(256 KiB) " .. to_string((t6 - t5) * 100) .. " us, set_from " .. to_string((t7 - t6) * 100) .. " us, slice " .. to_string((t8 - t7) * 100) .. " us")
        log("benchblk: 64 blocks " .. to_string((t1 - t0) * 100) .. " us each, 1 block " .. to_string((t2 - t1) * 100) .. " us each, open " .. to_string((t3 - t2) * 100) .. " us (per call 1 x), file read 256 KiB " .. to_string((t4 - t3) * 100) .. " us each")
        return ok()
    if op == "stat":
        let s = volume.stat(q[1])
        return ok(s.kind .. "\t" .. to_string(s.size) .. "\t" .. to_string(s.mode) .. "\t" .. to_string(s.nlink) .. "\t" .. to_string(s.mtime))
    if op == "lstat":
        let s2 = volume.lstat(q[1])
        return ok(s2.kind .. "\t" .. to_string(s2.size) .. "\t" .. to_string(s2.mode) .. "\t" .. to_string(s2.nlink) .. "\t" .. to_string(s2.mtime))
    if op == "link":
        volume.link(q[1], q[2])
        return ok()
    if op == "symlink":
        volume.symlink(q[1], q[2])
        return ok()
    if op == "readlink":
        return ok(volume.readlink(q[1]))
    if op == "chmod":
        volume.chmod(q[1], to_int(q[2]))
        return ok()
    if op == "utime":                          # path, atime, mtime ("-" keeps the time)
        volume.utime(q[1], nil if q[2] == "-" else to_int(q[2]), nil if q[3] == "-" else to_int(q[3]))
        return ok()
    if op == "exists":
        return ok("1" if volume.exists(q[1]) else "0")
    if op == "list":
        let b = buf_of(src)
        if b == nil:
            return fail("EINVAL", "attach a buffer first")
        let lines = []
        for name in volume.listdir(q[1]):
            let st = volume.lstat(q[1] .. ("" if q[1] == "/" else "/") .. name)
            lines.append(st.kind .. "\t" .. to_string(st.size) .. "\t" .. name)
        let text = lines.join("\n")
        if len(text) > b[1]:
            return fail("ERANGE", "directory listing larger than the shared buffer")
        ipc.shm_write(b[0], 0, text)
        return ok(to_string(len(text)))
    if op == "readinto":                       # path, offset (a multiple of 4096), n: the bytes land at the start of the client's shared buffer; the answer is how many (-1: ask with "read")
        let bi = buf_of(src)
        if bi == nil:
            return fail("EINVAL", "attach a buffer first")
        let want_i = to_int(q[3])
        if want_i > bi[1]:
            want_i = bi[1]
        let ino = ino_cache[q[1]]
        if ino == nil:
            ino = volume.resolve(q[1], true)
            ino_cache[q[1]] = ino
        let got = volume.read_data_into(volume.iget(ino), to_int(q[2]), want_i, bi[0])
        return ok(to_string(got))
    if op == "read":
        let b = buf_of(src)
        if b == nil:
            return fail("EINVAL", "attach a buffer first")
        let t0 = psys.ms()
        let f = volume.open(q[1], "r")
        f.seek(to_int(q[2]))
        let want = to_int(q[3])
        if want > b[1]:
            want = b[1]
        let t1 = psys.ms()
        let data = f.read(want)
        f.close()
        let t2 = psys.ms()
        if len(data) > 0:
            ipc.shm_put(b[0], 0, data)
        let t3 = psys.ms()
        rd_n += 1
        rd_open += t1 - t0
        rd_read += t2 - t1
        rd_put += t3 - t2
        rd_bytes += len(data)
        if rd_n % 200 == 0:
            log("read stats: " .. to_string(rd_n) .. " reads, " .. to_string(rd_bytes // 1048576) .. " MiB; open " .. to_string(rd_open) .. " ms, read " .. to_string(rd_read) .. " ms, put " .. to_string(rd_put) .. " ms")
        return ok(to_string(len(data)))
    if op == "write":
        let b = buf_of(src)
        if b == nil:
            return fail("EINVAL", "attach a buffer first")
        let n = to_int(q[3])
        if n > b[1]:
            return fail("ERANGE", "write larger than the shared buffer")
        let f = volume.open(q[1], "r+" if volume.exists(q[1]) else "w+")
        if q[4] == "t":
            f.truncate(0)
        f.seek(to_int(q[2]))
        f.write(ipc.shm_bytes(b[0], 0, n))
        f.close()
        return ok(to_string(n))
    if op == "truncate":
        volume.truncate(q[1], to_int(q[2]))
        return ok()
    if op == "mkdir":
        volume.mkdir(q[1])
        return ok()
    if op == "unlink":
        volume.unlink(q[1])
        return ok()
    if op == "rmdir":
        volume.rmdir(q[1])
        return ok()
    if op == "rename":
        volume.rename(q[1], q[2])
        return ok()
    if op == "sync":
        volume.sync()
        return ok()
    if op == "statfs":
        let s = volume.statfs()
        return ok(to_string(s.free_blocks) .. "\t" .. to_string(s.blocks))
    return fail("ENOSYS", "unknown operation " .. op)

if volume != nil:
    ipc.register("fs")
io.flush()
log("serving as \"fs\", pid " .. to_string(ipc.lookup("fs")))
let running = true
while running:
    io.flush()
    let m = ipc.recv_from()
    let src = m[0]
    let q = m[1].split("\t")
    let reply = nil
    if q[0] == "quit":
        if volume != nil:
            volume.sync()
        reply = ok()
        running = false
    else:
        try:
            reply = handle(src, q)
        catch e:
            reply = fail(e.kind, e.message)
    ipc.send(src, reply)
log("bye")
