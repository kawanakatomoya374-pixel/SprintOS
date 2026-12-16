# sched: processes, the run queue and the timer-driven round-robin scheduler. Policy lives here, in Sprint; the
# C side only saves registers on a trap and returns the vector number to this loop.
import gc
import hw
import kmem
import kproc
import vmm
import ksys
import lapic
import ioapic
import shm

const PF = 14
const SLICE_MS = 10

# Each CPU runs its own copy of this module in its own VM: its own process table and run queue. Processes do not move between CPUs; spawn() places a new one on
# the least loaded CPU. What crosses CPUs goes through the C side (module k): process ids, names, shared memory, and mailboxes (message, spawn request, exit
# notice) with an IPI to wake the receiver.
import k
const KIND_MSG = 1      # a = destination pid, b = sender pid, text = the message
const KIND_SPAWN = 2    # a = new pid, b = parent pid, text = the program
const KIND_EXIT = 3     # a = parent pid, b = child pid, c = exit status
const KIND_LX = 4       # a = the server's pid, b = 1 when it waits for the answer, text = "nr a0 a1 a2 a3 pml4": a lx_* call on a Linux program that lives on this CPU
const KIND_LXRET = 5    # a = the server's pid, b = the result, c = the call number: the answer to a KIND_LX
const KIND_LXNEW = 6    # a = new pid, b = the server's pid: create an empty Linux program here
const MAX_CPUS = 8
const SPREAD_GUESTS = true     # Linux programs go to the least loaded other CPU (their personality server, linuxd, then does not share its CPU with them)

let me = -1             # this CPU
let procs = {}
let order = []
let image = nil
let preemptions = 0
export let switches = 0
let started = false

func log(s):
    ksys.log(s)

# what a program may do beyond computing: the framebuffer and input (gui), and the I/O ports of a driver
const GUI = ["guid"]
const PORTS = {fsd: [0xCF8, 8, 0x1F0, 8, 0x3F6, 1, 0x170, 8, 0x376, 1, 0xC000, 0x1000], gpud: [0xCF8, 8], inputd: [0x60, 1, 0x64, 1], netd: [0xCF8, 8], audiod: [0xCF8, 8, 0xC000, 0x1000], usbd: [0xCF8, 8, 0xC000, 0x1000]}
const INTERACTIVE = ["guid", "inputd", "gpud"]       # the mouse, the keyboard and the screen: picked before everything else (see pick)
const LX = ["linuxd"]                 # may create and drive Linux programs
const DRIVERS = ["gpud", "netd", "fsd", "audiod", "usbd"]       # may map device registers and allocate DMA memory
let hb_ticks = 0
let idle_picks = 0
let io_open = {}      # cpu -> the port ranges currently open in its I/O permission bitmap
let io_pid = {}       # cpu -> pid they belong to

# make the I/O permission bitmap of `cpu` match what `p` may use
func io_apply(cpu, p):
    let want = p.pid if len(p.ports) > 0 else 0
    let have = io_pid[cpu] if cpu in io_pid else 0
    if want == have:
        return
    if have != 0:
        let r = io_open[cpu]
        for i in range(len(r) // 2):
            hw.iopb_set(cpu, r[2 * i], r[2 * i + 1], 0)
    if want != 0:
        for i in range(len(p.ports) // 2):
            hw.iopb_set(cpu, p.ports[2 * i], p.ports[2 * i + 1], 1)
        io_open[cpu] = p.ports
    io_pid[cpu] = want

# interrupts for drivers: the ISA irqs / interrupt inputs a program may take over (the owners are kept by the C side)
const IRQS = {inputd: [1, 12], netd: [10, 11, 16, 17, 18, 19, 20, 21, 22, 23], audiod: [5, 9, 10, 11, 16, 17, 18, 19, 20, 21, 22, 23]}

func set_ret(p, v):
    hw.poke64(p.ctx + kproc.CTX_RAX, v)

# queue a message for local process q (from the kernel: sender 0, or from a process); wakes q if it is waiting
func post(q, sender, m):
    if len(q.inbox) >= 64:
        return nil
    q.inbox.append(m)
    q.inbox_from.append(sender)
    if q.state == "msgwait":
        deliver(q)

# a message for any process, wherever it lives; false when it could not be queued
func send_to(pid, sender, m):
    let c = k.pid_cpu(pid)
    if c < 0:
        return false
    if c == me:
        if not (pid in procs):
            return false
        post(procs[pid], sender, m)
        return true
    return k.mbox_send(c, KIND_MSG, pid, sender, 0, m)

# an interrupt from input `gsi` arrived: tell its driver (one message per interrupt; the input stays masked until the driver acks it)
func handle_irq(gsi):
    hw.entropy_add(gsi + 1000)
    let owner = k.irq_owner(gsi)
    if owner != 0:
        send_to(owner, 0, "irq\t" .. to_string(gsi))
    else:
        log("interrupt " .. to_string(gsi) .. " has no driver")

func take_irqs():
    let bits = hw.irq_take()
    if bits != 0:
        for g in range(24):
            if (bits >> g) & 1 != 0:
                handle_irq(g)

# this CPU's scheduler comes up
export func init(img, cpu):
    image = img
    me = cpu
    k.load_set(cpu, 0)

# the CPU with the fewest processes (among those whose scheduler is running)
func place():
    let best = me
    let bl = k.load_get(me)
    for c in range(MAX_CPUS):
        if c != me and k.ready(c) and k.load_get(c) < bl:
            best = c
            bl = k.load_get(c)
    return best

# create process `pid` here
func spawn_here(pid, mod, parent):
    let p = kproc.spawn(pid, mod, image[0], image[1], ["userland", mod])
    if type(p) == "string":
        log("spawn " .. mod .. " failed: " .. p)
        exit_notice(parent, pid, -2)
        k.pid_gone(pid)
        k.load_add(me, -1)
        return -2
    p.parent = parent
    p.cpu = me
    p.gui = GUI.contains(mod)
    p.mmio = DRIVERS.contains(mod)
    p.lx = LX.contains(mod)
    if p.lx:
        hw.poke64(p.ctx + 208, 1)
    p.dma = p.mmio
    if mod in PORTS:
        p.ports = PORTS[mod]
    procs[pid] = p
    order.append(pid)
    log("spawn " .. mod .. " pid " .. to_string(pid) .. ": " .. to_string(kmem.free_count() // 256) .. " MiB free")
    return pid

# start `mod` as a child of `parent` on the least loaded CPU; returns the new pid
export func spawn(mod, parent):
    let c = place()
    let pid = k.pid_new(c)
    k.load_add(c, 1)
    if parent != 0 and parent in procs:
        procs[parent].children[pid] = true
    if c == me:
        spawn_here(pid, mod, parent)
    elif not k.mbox_send(c, KIND_SPAWN, pid, parent, 0, mod):
        k.pid_gone(pid)
        k.load_add(c, -1)
        return -11
    return pid

# a child ended: hand its status to the parent (on any CPU)
func exit_notice(parent, child, code):
    if parent == 0:
        return nil
    let c = k.pid_cpu(parent)
    if c < 0:
        return nil
    if c == me:
        child_exited(parent, child, code)
    else:
        k.mbox_send(c, KIND_EXIT, parent, child, code, "")

func child_exited(parent, child, code):
    if not (parent in procs):
        return nil
    let par = procs[parent]
    if par.state == "wait" and par.waiting == child:
        set_ret(par, code)
        par.state = "run"
        par.waiting = 0
        par.children[child] = nil
    else:
        par.exited[child] = code

func finish(p):
    # free the address space now and tell the parent how it ended; the process is gone
    let code = p.exit_code
    let handler = p.handler
    if handler == 0:
        log("pid " .. to_string(p.pid) .. " (" .. p.name .. ") ended with status " .. to_string(code))
    p.state = "zombie"
    p.destroy()
    reap(p.pid)
    if handler != 0:
        send_to(handler, p.pid, "X\t" .. to_string(code))      # a Linux program ended (also when it crashed): its server hears about it
    else:
        exit_notice(p.parent, p.pid, code)
    k.pid_gone(p.pid)
    k.load_add(me, -1)

func reap(pid):
    procs[pid] = nil
    let i = 0
    while i < len(order):
        if order[i] == pid:
            order.remove_at(i)
            return
        i += 1

# hand the oldest waiting message to p (its buffer is p.rbuf / p.rcap); the result goes into rax
func deliver(p):
    p.mwake = 0
    let m = p.inbox[0]
    let sender = p.inbox_from[0]
    p.inbox.remove_at(0)
    p.inbox_from.remove_at(0)
    if p.rfrom != 0:
        p.space.write64(p.rfrom, sender)
    let n = len(m)
    if n > p.rcap:
        n = p.rcap
        m = m.slice(0, n)
    p.ensure(p.rbuf, n)
    set_ret(p, n if p.space.write(p.rbuf, m) else -14)
    if p.state == "msgwait":
        p.state = "run"

# ---- Linux programs on other CPUs: the server's lx_* calls travel to the CPU that owns the program ----
# a stand-in for the server on the owner's CPU: a register file (so lx_syscall runs unchanged) and a view of the server's page tables (for the copies)
class Remote:
    let pid = 0
    let lx = true
    let ctx = 0
    let children = {}
    let space = nil
    func init(self):
        self.ctx = kmem.alloc()
        self.space = vmm.Space(1)
        self.children = {}
    func ensure(self, addr, n):
        pass
    func ensure_read(self, addr, n):
        pass

let remote_caller = nil

const LX_SYNC = {1041: true, 1044: true, 1045: true, 1050: true, 1052: true, 1055: true, 1056: true, 1058: true, 1059: true}
const LX_ASYNC = {1042: true, 1043: true, 1046: true, 1047: true, 1048: true, 1049: true, 1051: true, 1053: true, 1054: true, 1057: true, 1062: true}

# the CPU for a new Linux program
func place_guest():
    if not SPREAD_GUESTS:
        return me
    let best = -1
    let bl = 0
    for c in range(MAX_CPUS):
        if c != me and k.ready(c):
            let l = k.load_get(c)
            if best < 0 or l < bl:
                best = c
                bl = l
    return best if best >= 0 else me

# the mailbox has 64 places: wait a little when it is full
func mbox_send_wait(c, kind, a, b, cc, text):
    for i in range(20000):
        if k.mbox_send(c, kind, a, b, cc, text):
            return true
    return false

# a lx_* call for a program on another CPU: it is sent there; calls that return something make the server wait for the answer
func lx_forward(p, nr, a0, a1, a2, a3, c):
    if nr == 1044:
        p.ensure_read(a2, a3)
    elif nr == 1045:
        p.ensure(a2, a3)
    elif nr == 1055:
        p.ensure(a1, 664)
    elif nr == 1056:
        p.ensure_read(a1, 664)
    if nr == 1044 or nr == 1045:        # memory copies: the page tables are shared memory, so copy from here when every page is there (no hop to the owner's CPU)
        let cr3 = k.pid_cr3(a0)
        if cr3 != 0 and a3 > 0:
            let done = 0
            while done < a3:
                let got = 0
                if nr == 1044:
                    got = hw.copy_user(p.space.pml4, a2 + done, cr3, a1 + done, a3 - done)
                else:
                    got = hw.copy_user(cr3, a1 + done, p.space.pml4, a2 + done, a3 - done)
                if got == 0:
                    break
                done += got
            if done == a3:
                set_ret(p, 0)
                return true
    let sync = nr in LX_SYNC
    let text = to_string(nr) .. "\t" .. to_string(a0) .. "\t" .. to_string(a1) .. "\t" .. to_string(a2) .. "\t" .. to_string(a3) .. "\t" .. to_string(p.space.pml4)
    if not mbox_send_wait(c, KIND_LX, p.pid, 1 if sync else 0, 0, text):
        set_ret(p, -11)
        return true
    if not sync:
        set_ret(p, 0)
        return true
    p.state = "lxcall"
    return false

# on the owner's CPU: do what the server asked, and answer when it waits
func lx_remote(m):
    if remote_caller == nil:
        remote_caller = Remote()
    let f = m[4].split("\t")
    let nr = to_int(f[0])
    let rc = remote_caller
    rc.pid = m[1]
    rc.children = {}
    rc.space.pml4 = to_int(f[5])
    hw.poke64(rc.ctx + kproc.CTX_RDI, to_int(f[1]))
    hw.poke64(rc.ctx + kproc.CTX_RSI, to_int(f[2]))
    hw.poke64(rc.ctx + kproc.CTX_RDX, to_int(f[3]))
    hw.poke64(rc.ctx + kproc.CTX_R10, to_int(f[4]))
    lx_syscall(rc, nr)
    if m[2] == 1:
        let res = hw.peek64(rc.ctx + kproc.CTX_RAX)
        mbox_send_wait(k.pid_cpu(m[1]), KIND_LXRET, m[1], res, nr, "")

# what other CPUs sent this one
func drain_mailbox():
    while true:
        let m = k.mbox_recv()
        if m == nil:
            return nil
        let kind = m[0]
        if kind == KIND_MSG:
            if m[1] in procs:
                post(procs[m[1]], m[2], m[4])
        elif kind == KIND_SPAWN:
            spawn_here(m[1], m[4], m[2])
        elif kind == KIND_EXIT:
            child_exited(m[1], m[2], m[3])
        elif kind == KIND_LX:
            lx_remote(m)
        elif kind == KIND_LXRET:
            if m[1] in procs:
                let sv = procs[m[1]]
                set_ret(sv, m[2])
                if (m[3] == 1050 or m[3] == 1052) and m[2] > 0:
                    sv.children[m[2]] = true
                if sv.state == "lxcall":
                    sv.state = "run"
        elif kind == KIND_LXNEW:
            let q = kproc.Process(m[1], "linux")
            q.parent = m[2]
            q.handler = m[2]
            q.cpu = me
            q.state = "stopped"
            kproc.setup_user(q, 0, 0)
            procs[m[1]] = q

# scheduler-level system calls; returns true when `p` can keep running (its result is already in rax)
# the Linux programs of this CPU that `p` (a personality server) drives
func lx_target(p, pid):
    if not p.lx or not (pid in procs):
        return nil
    let q = procs[pid]
    return q if q.handler == p.pid else nil

# copy n bytes between two address spaces (the kernel sees all memory, so this is a page-wise physical copy); false when a page is not mapped
func copy_between(src_p, src_va, dst_p, dst_va, n):
    let done = 0
    while done < n:
        let got = hw.copy_user(src_p.space.pml4, src_va + done, dst_p.space.pml4, dst_va + done, n - done)
        done += got
        if done < n and got == 0:
            # a page is missing, or the destination is read-only / shared by fork: back it, take a private copy, then go on in C
            src_p.ensure_read(src_va + done, 1)
            dst_p.ensure(dst_va + done, 1)
            let a = src_p.space.translate(src_va + done)
            let b = dst_p.space.translate(dst_va + done)
            if a == nil or b == nil:
                return false
            got = hw.copy_user(src_p.space.pml4, src_va + done, dst_p.space.pml4, dst_va + done, n - done)
            if got == 0:                             # (a read-only mapping the server fills: the kernel may write it)
                let chunk = 4096 - (a & 4095)
                if 4096 - (b & 4095) < chunk:
                    chunk = 4096 - (b & 4095)
                got = chunk if chunk < n - done else n - done
                hw.memcpy(b, a, got)
            done += got
    return true

func lx_syscall(p, nr):
    let a0 = hw.peek64(p.ctx + kproc.CTX_RDI)
    let a1 = hw.peek64(p.ctx + kproc.CTX_RSI)
    let a2 = hw.peek64(p.ctx + kproc.CTX_RDX)
    let a3 = hw.peek64(p.ctx + kproc.CTX_R10)
    if nr == 1040:   # lx_create() -> pid: a Linux program with an empty address space, answered by the caller; not running yet
        if not p.lx:
            set_ret(p, -1)
            return true
        let gc = place_guest()
        if gc != me:                       # the program is created on another CPU and lives there
            let npid = k.pid_new(gc)
            k.load_add(gc, 1)
            if not mbox_send_wait(gc, KIND_LXNEW, npid, p.pid, 0, ""):
                k.pid_gone(npid)
                k.load_add(gc, -1)
                set_ret(p, -11)
                return true
            p.children[npid] = true
            set_ret(p, npid)
            return true
        let pid = k.pid_new(me)
        k.load_add(me, 1)
        let q = kproc.Process(pid, "linux")
        q.parent = p.pid
        q.handler = p.pid
        q.cpu = me
        q.state = "stopped"
        kproc.setup_user(q, 0, 0)
        procs[pid] = q
        p.children[pid] = true
        set_ret(p, pid)
        return true
    if nr == 1060:   # lx_shm_new(pages): a segment the caller (linuxd) holds one reference to
        let id = k.shm_create(a0)
        if id > 0:
            k.shm_ref(id, 1)
        set_ret(p, id)
        return true
    if nr == 1061:   # lx_shm_drop(id): give that reference back (the segment goes when the last attachment does)
        k.shm_ref(a0, -1)
        set_ret(p, 0)
        return true
    if p.lx and (nr in LX_SYNC or nr in LX_ASYNC) and not (a0 in procs):
        let oc = k.pid_cpu(a0)
        if oc >= 0 and oc != me:
            return lx_forward(p, nr, a0, a1, a2, a3, oc)
    let q = lx_target(p, a0)
    if q == nil:
        set_ret(p, -3)
        return true
    let m = q.owner()          # (the memory of a thread is its process's)
    if nr == 1041:   # lx_map(pid, addr, len, prot): a zero-filled region (pages appear when touched); prot bit 2 = writable
        let flags = (vmm.U | (vmm.W if (a3 & 2) != 0 else 0)) if (a3 & 3) != 0 else 0          # prot 0: PROT_NONE
        if (a1 & 4095) != 0 or a2 <= 0 or a1 < vmm.USER_BASE:
            set_ret(p, -22)
            return true
        m.munmap(a1, a2)
        m.add_region(a1, a1 + ((a2 + 4095) & ~4095), flags)
        if (a3 & 4) != 0:
            m.find_region(a1).lazy = true
        set_ret(p, 0)
        return true
    if nr == 1042:   # lx_unmap(pid, addr, len)
        m.munmap(a1, a2)
        set_ret(p, 0)
        return true
    if nr == 1043:   # lx_protect(pid, addr, len, prot)
        m.mprotect(a1, a2, (vmm.U | (vmm.W if (a3 & 2) != 0 else 0)) if (a3 & 7) != 0 else 0)
        set_ret(p, 0)
        return true
    if nr == 1044:   # lx_write(pid, addr, buf, n): copy n bytes from our buf into the program
        let n = hw.peek64(p.ctx + kproc.CTX_R10)
        set_ret(p, 0 if copy_between(p, a2, m, a1, n) else -14)
        return true
    if nr == 1045:   # lx_read(pid, addr, buf, n): copy n bytes from the program into our buf
        let n = hw.peek64(p.ctx + kproc.CTX_R10)
        set_ret(p, 0 if copy_between(m, a1, p, a2, n) else -14)
        return true
    if nr == 1046:   # lx_start(pid, rip, rsp): let it run
        kproc.setup_user(q, a1, a2)
        hw.poke64(q.ctx + 208, 2)         # a Linux program: its FUTEX_WAKEs with nobody waiting are answered in C
        q.state = "run"
        if not order.contains(q.pid):
            order.append(q.pid)
        set_ret(p, 0)
        return true
    if nr == 1050:   # lx_fork(pid) -> child pid: a copy of the program's memory and registers (the child sees 0 in rax); it runs at once
        let c = kproc.fork(q, k.pid_new(me))
        k.load_add(me, 1)
        c.cpu = me
        procs[c.pid] = c
        p.children[c.pid] = true
        c.state = "stopped"          # lx_resume lets it run, once the server has recorded it
        set_ret(c, 0)
        set_ret(p, c.pid)
        return true
    if nr == 1052:   # lx_clone(pid, sp) -> tid: a thread on the same memory, stopped until lx_resume
        let c = kproc.clone_thread(q, k.pid_new(me), a1)
        k.load_add(me, 1)
        c.cpu = me
        procs[c.pid] = c
        p.children[c.pid] = true
        c.state = "stopped"
        set_ret(p, c.pid)
        return true
    if nr == 1053:   # lx_resume(pid)
        q.state = "run"
        if not order.contains(q.pid):
            order.append(q.pid)
        set_ret(p, 0)
        return true
    if nr == 1055:   # lx_getctx(pid, buf): 83 words: rax rbx rcx rdx rsi rdi rbp r8..r15 rip rsp rflags fsbase, then the 512-byte FXSAVE image
        let regs = [0, 8, 16, 24, 32, 40, 48, 56, 64, 72, 80, 88, 96, 104, 112, 120, 128, 136, 184]
        for i in range(19):
            if not p.space.write64(a1 + 8 * i, hw.peek64(q.ctx + regs[i])):
                set_ret(p, -14)
                return true
        for i in range(64):
            if not p.space.write64(a1 + 8 * (19 + i), hw.peek64(q.ctx + kproc.CTX_FX + 8 * i)):
                set_ret(p, -14)
                return true
        set_ret(p, 0)
        return true
    if nr == 1056:   # lx_setctx(pid, buf): the same layout back (flags are sanitised; segments and the page table stay)
        let regs = [0, 8, 16, 24, 32, 40, 48, 56, 64, 72, 80, 88, 96, 104, 112, 120, 128, 136, 184]
        for i in range(19):
            let v = p.space.read64(a1 + 8 * i)
            if v == nil:
                set_ret(p, -14)
                return true
            if regs[i] == 136:
                v = (v & 0xDD5) | 0x202
            hw.poke64(q.ctx + regs[i], v)
        for i in range(64):
            let v = p.space.read64(a1 + 8 * (19 + i))
            if v == nil:
                set_ret(p, -14)
                return true
            hw.poke64(q.ctx + kproc.CTX_FX + 8 * i, v)
        hw.poke32(q.ctx + kproc.CTX_FX + 24, hw.peek32(q.ctx + kproc.CTX_FX + 24) & 0xFFBF)    # MXCSR: reserved bits off
        hw.poke64(q.ctx + kproc.CTX_FX + 512, hw.peek64(q.ctx + kproc.CTX_FX + 512) | 3)       # (with XSAVE the x87/SSE image must be marked as holding state)
        set_ret(p, 0)
        return true
    if nr == 1057:   # lx_sigpend(pid, on): report the program at its next timer tick (so a signal can be delivered to code that makes no system calls)
        q.sigpend = a1 != 0
        set_ret(p, 0)
        return true
    if nr == 1058:   # lx_shm_attach(pid, addr, id): map shared segment `id` into the program at addr (System V shmat, shared mappings)
        set_ret(p, shm.attach_at(m, a1, a2, a3 & 0xFFFFFFFF, a3 >> 32))     # a3: first page | count << 32 (count 0 = all)

        return true
    if nr == 1059:   # lx_shm_detach(pid, addr)
        set_ret(p, shm.detach(m, a1))
        return true
    if nr == 1054:   # lx_setsp(pid, sp)
        hw.poke64(q.ctx + kproc.CTX_RSP, a1)
        set_ret(p, 0)
        return true
    if nr == 1051:   # lx_reset(pid): throw the program's memory away (execve); it stays stopped until lx_start
        q.reset_space()
        q.state = "lxwait"
        set_ret(p, 0)
        return true
    if nr == 1047:   # lx_reply(pid, value): answer the system call it is waiting on
        if q.state != "lxwait":
            log("lx_reply to pid " .. to_string(q.pid) .. " in state " .. q.state)
            set_ret(p, -11)
            return true
        set_ret(q, a1)
        q.state = "run"
        set_ret(p, 0)
        return true
    if nr == 1048:   # lx_kill(pid, status)
        q.exit_code = a1
        finish(q)
        set_ret(p, 0)
        return true
    if nr == 1062:   # lx_setgs(pid, base): the GS base (wasm2c's "segue" sandboxes use it)
        hw.poke64(q.ctx + kproc.CTX_GSB, a1)
        set_ret(p, 0)
        return true
    if nr == 1049:   # lx_setfs(pid, base): the thread pointer
        hw.poke64(q.ctx + kproc.CTX_FSB, a1)
        set_ret(p, 0)
        return true
    set_ret(p, -38)
    return true

func hex64(x):
    let d = "0123456789abcdef"
    let out = ""
    for i in range(16):
        out = out .. d.slice(((x >> (60 - 4 * i)) & 15), ((x >> (60 - 4 * i)) & 15) + 1)
    return out

# words from `va`, equal neighbours folded ("0000000000000000 x100000"); unmapped memory shows as "--"
func dump_words(proc, va, n):
    let out = ""
    let prev = nil
    let run = 0
    for i in range(n):
        let w = proc.space.read64(va + 8 * i)
        let t = "--" if w == nil else hex64(w)
        if t == prev:
            run += 1
            continue
        if prev != nil:
            out = out .. " " .. prev .. (" x" .. to_string(run) if run > 1 else "")
        prev = t
        run = 1
    if prev != nil:
        out = out .. " " .. prev .. (" x" .. to_string(run) if run > 1 else "")
    return out

# what a fault looks like: registers, the code bytes at rip, the top of the stack
func trap_dump(p):
    let rip = hw.peek64(p.ctx + kproc.CTX_RIP)
    let rsp = hw.peek64(p.ctx + kproc.CTX_RSP)
    log("  code at rip " .. hex64(rip) .. ":" .. dump_words(p, rip & ~7, 6))
    log("  stack at rsp " .. hex64(rsp) .. ":" .. dump_words(p, rsp & ~7, 24))
    log("  regs rbx=" .. hex64(hw.peek64(p.ctx + 8)) .. " rbp=" .. hex64(hw.peek64(p.ctx + 48)) .. " rdi=" .. hex64(hw.peek64(p.ctx + 40)) .. " rsi=" .. hex64(hw.peek64(p.ctx + 32)))

# is [va, va + n) mapped and writable right now (not absent, not shared by fork)?
func lx_writable(p, va, n):
    for off in [0, n - 1]:
        let f = p.space.flags_of(va + off)
        if f & vmm.P == 0 or f & vmm.W == 0:
            return false
    return true

# clock_gettime, gettimeofday, time, getpid, gettid for a Linux program, answered without the server; false when the program's buffer is not mapped yet (the server takes it then)
func lx_fast(p, nr):
    if nr == 39:                       # getpid: the process, not the thread
        set_ret(p, p.owner().pid)
        return true
    if nr == 186:                      # gettid
        set_ret(p, p.pid)
        return true
    let us = hw.ticks_us()
    let a0 = hw.peek64(p.ctx + kproc.CTX_RDI)
    let a1 = hw.peek64(p.ctx + kproc.CTX_RSI)
    if nr == 228:                      # clock_gettime(clock, &ts): every clock counts from boot
        if a1 == 0 or a0 == 0 or a0 == 5:   # CLOCK_REALTIME is wall-clock time: the server adds the RTC
            return false
        if not lx_writable(p, a1, 16):
            return false
        p.space.write64(a1, us // 1000000)
        p.space.write64(a1 + 8, (us % 1000000) * 1000)
        set_ret(p, 0)
        return true
    if nr == 96:                       # gettimeofday: wall clock, the server answers
        return false
    if nr == 99999:
        if a0 == 0 or not lx_writable(p, a0, 16):
            return false
        if a1 != 0:
            return false
        p.space.write64(a0, us // 1000000)
        p.space.write64(a0 + 8, us % 1000000)
        set_ret(p, 0)
        return true
    if nr == 201:                      # time(&t): wall clock, the server answers
        return false
    if nr == 99998:
        if a0 != 0:
            if not lx_writable(p, a0, 8):
                return false
            p.space.write64(a0, us // 1000000)
        set_ret(p, us // 1000000)
        return true
    return false

func syscall(p):
    let nr = hw.peek64(p.ctx + kproc.CTX_RAX)
    if p.handler != 0:
        # the cheap calls the kernel answers itself: a round trip to the server costs a message, two switches and its interpreter (tens of ms on a slow machine)
        if nr == 228 or nr == 96 or nr == 201 or nr == 39 or nr == 186:
            if lx_fast(p, nr):
                return true
        # a Linux program: the system call goes to its server as a message "nr<TAB>a0 ... a5", and the program waits for lx_reply
        let m = hw.sysmsg(p.ctx)
        if send_to(p.handler, p.pid, m):
            p.state = "lxwait"
            return false
        p.exit_code = 137
        return false
    if nr >= 1040 and nr < 1070:
        return lx_syscall(p, nr)
    if nr == 35:   # nanosleep(&ts, nil)
        let ts = p.space.read64(hw.peek64(p.ctx + kproc.CTX_RDI))
        let ns = p.space.read64(hw.peek64(p.ctx + kproc.CTX_RDI) + 8)
        set_ret(p, 0)
        if ts == nil or ns == nil:
            set_ret(p, -14)
            return true
        p.wake = hw.ticks_us() + ts * 1000000 + ns // 1000
        p.state = "sleep"
        return false
    if nr == 1000:   # spawn(name, len) -> pid
        let name = p.space.read(hw.peek64(p.ctx + kproc.CTX_RDI), hw.peek64(p.ctx + kproc.CTX_RSI))
        set_ret(p, -14 if name == nil else spawn(name, p.pid))
        return true
    if nr == 1001:   # wait(pid) -> exit status
        let pid = hw.peek64(p.ctx + kproc.CTX_RDI)
        if not (pid in p.children):
            set_ret(p, -10)
            return true
        if pid in p.exited:
            set_ret(p, p.exited[pid])
            p.exited[pid] = nil
            p.children[pid] = nil
            return true
        p.state = "wait"
        p.waiting = pid
        return false
    if nr == 1013:   # msg_send(pid, buf, len) -> len
        let dest = hw.peek64(p.ctx + kproc.CTX_RDI)
        let n = hw.peek64(p.ctx + kproc.CTX_RDX)
        if k.pid_cpu(dest) < 0:
            set_ret(p, -3)
            return true
        if n < 0 or n > 4096:
            set_ret(p, -22)
            return true
        let m = p.space.read(hw.peek64(p.ctx + kproc.CTX_RSI), n)
        if m == nil:
            set_ret(p, -14)
            return true
        if not send_to(dest, p.pid, m):
            set_ret(p, -11)
            return true
        set_ret(p, n)
        return true
    if nr == 1015:   # ns_register(name, len) -> 0: the calling process serves `name`
        let nm = p.space.read(hw.peek64(p.ctx + kproc.CTX_RDI), hw.peek64(p.ctx + kproc.CTX_RSI))
        if nm == nil:
            set_ret(p, -14)
        else:
            set_ret(p, k.name_set(nm, p.pid))
        return true
    if nr == 1016:   # ns_lookup(name, len) -> pid of the server, or -2
        let nm = p.space.read(hw.peek64(p.ctx + kproc.CTX_RDI), hw.peek64(p.ctx + kproc.CTX_RSI))
        set_ret(p, -14 if nm == nil else k.name_get(nm))
        return true
    if nr == 1030:   # irq_register(irq, pci): this driver takes interrupt `irq` (an ISA irq, or with pci != 0 a global system interrupt); returns the global interrupt number
        let irq = hw.peek64(p.ctx + kproc.CTX_RDI)
        let pci = hw.peek64(p.ctx + kproc.CTX_RSI) != 0
        let allowed = IRQS[p.name] if p.name in IRQS else []
        let gsi = irq if pci else ioapic.gsi_of(irq)
        if not allowed.contains(irq) or gsi < 0 or gsi >= 24:
            set_ret(p, -1)
        elif k.irq_owner_set(gsi, p.pid) != 0:
            set_ret(p, -16)
        else:
            ioapic.route(gsi, lapic.id(), -1 if pci else irq)
            hw.irq_mask(gsi, 0)
            set_ret(p, gsi)
        return true
    if nr == 1031:   # irq_ack(gsi): the driver has served the device; let the interrupt through again
        let gsi = hw.peek64(p.ctx + kproc.CTX_RDI)
        if k.irq_owner(gsi) == p.pid:
            hw.irq_mask(gsi, 0)
            set_ret(p, 0)
        else:
            set_ret(p, -1)
        return true
    if nr == 1014:   # msg_recv(buf, cap, nonblock) -> bytes (blocks when nothing is waiting)
        p.rbuf = hw.peek64(p.ctx + kproc.CTX_RDI)
        p.rcap = hw.peek64(p.ctx + kproc.CTX_RSI)
        p.rfrom = hw.peek64(p.ctx + kproc.CTX_R10)
        if len(p.inbox) == 0:
            if hw.peek64(p.ctx + kproc.CTX_RDX) != 0:
                set_ret(p, -11)
                return true
            let tmo = hw.peek64(p.ctx + kproc.CTX_R8)       # timeout in microseconds (0 = wait for ever)
            p.mwake = hw.ticks_us() + tmo if tmo > 0 else 0
            p.state = "msgwait"
            return false
        deliver(p)
        return true
    let r = ksys.dispatch(p)
    if p.exit_code != nil:
        return false
    set_ret(p, r)
    return true

let cur = {}      # cpu -> process running there
let rr = 0
let t_start = 0

# what the processes of this CPU are doing (for the logs of a machine that seems stuck)
func proc_states():
    let line = ""
    for pid in order:
        let q = procs[pid]
        line = line .. " " .. to_string(q.pid) .. ":" .. q.name .. "/" .. q.state .. "[" .. to_string(hw.count_user(q.space.pml4)[0] * 4) .. "K]" .. ("(" .. to_string(len(q.inbox)) .. " msgs)" if len(q.inbox) > 0 else "")
    return line

# wake any sleeper whose time has come; true when some process is runnable now
func ready(now):
    let n = len(order)
    let any = false
    for i in range(n):
        let p = procs[order[i]]
        if p.state == "sleep" and p.wake <= now:
            p.state = "run"
        if p.state == "msgwait" and p.mwake != 0 and p.mwake <= now:
            p.mwake = 0
            p.state = "run"
            set_ret(p, -11)
        if p.state == "run":
            any = true
    return any

# the first process exists: from now on, when no process is left anywhere the machine is done
export func boot_done():
    started = true
    k.flag_set(1)

let idle_since = 0
let idle_us = 0
let pf_n = 0
let pf_us = 0
let pf_cow = 0
let pf_lazy = 0
# a user page fault: a copy-on-write copy, a page of a file mapping the server fills, or a fresh zero page; false = a real fault. Counted and timed (the heartbeat reports it)
func timed_pf(p):
    let t0 = hw.ticks_us()
    let cr2 = hw.peek64(p.ctx + kproc.CTX_CR2)
    let r = false
    pf_n += 1
    if (hw.peek64(p.ctx + kproc.CTX_ERR) & 3) == 3 and p.cow_fault(cr2):
        pf_cow += 1
        r = true                              # a write to a page fork shares: the process has its own copy now
    elif p.handler != 0 and p.lazy_miss(cr2):
        pf_lazy += 1
        # a page of a file mapping: the server reads it from the file, then lets the instruction run again
        if send_to(p.handler, p.pid, "P\t" .. to_string(cr2)):
            p.state = "lxwait"
        else:
            p.exit_code = 139
            finish(p)
        r = true
    elif (hw.peek64(p.ctx + kproc.CTX_ERR) & 1) == 0 and p.fault(cr2):
        r = true                              # (a fault on a present page is a protection violation: a write to a read-only page is a real fault)
    pf_us += hw.ticks_us() - t0
    return r

# called by a CPU that has nothing to do: the context to run next (0 = idle until the next interrupt)
let pick_n = 0
export func pick(cpu):
    if t_start == 0:
        t_start = hw.ticks_us()
    let now = hw.ticks_us()
    drain_mailbox()
    take_irqs()
    ready(now)
    let n = len(order)
    # who goes first: the desktop and the drivers (guid, inputd, gpud, ...: the mouse and the screen), then the Linux layer's server (every Linux thread waits for its answers,
    # so a ready server before 50 ready threads keeps all of them moving); the others take turns. Every 4th pick is a plain turn for everybody, so a busy server
    # (a pack being installed, a download) cannot starve the processes behind it, and a busy desktop cannot starve the server.
    pick_n += 1
    let first = -1
    if pick_n % 4 != 0:
        for i in range(n):
            let sp = procs[order[i]]
            if sp.state == "run" and INTERACTIVE.contains(sp.name):
                first = i
                break
        if first < 0:
            for i in range(n):
                let sp = procs[order[i]]
                if sp.lx and sp.state == "run":
                    first = i
                    break
    for i in range(n):
        let j = first if (first >= 0 and i == 0) else (rr + i) % n
        let p = procs[order[j]]
        if p.state == "run":
            if not (first >= 0 and i == 0):
                rr = (j + 1) % n
            p.state = "on"
            p.cpu = cpu
            if idle_since != 0:
                idle_us += now - idle_since
                idle_since = 0
            io_apply(cpu, p)
            cur[cpu] = p
            switches += 1
            k.stat_set(cpu, 0, switches)
            return p.ctx
    if idle_since == 0:
        idle_since = now
    idle_picks += 1
    if idle_picks >= 4000:                    # idle for a long time: say what everybody here is waiting for
        idle_picks = 0
        log("idle cpu " .. to_string(cpu) .. ":" .. proc_states())
    if k.flag_get(1) != 0 and k.nproc() == 0:
        done()
    return 0

func done():
    if k.flag_set(2) != 0:
        return nil
    let per = []
    let total = 0
    let pre = 0
    for c in range(MAX_CPUS):
        let r = k.stat_get(c, 0)
        total += r
        pre += k.stat_get(c, 1)
        if r > 0:
            per.append("cpu" .. to_string(c) .. "=" .. to_string(r))
    log("scheduler: " .. to_string(total) .. " switches, " .. to_string(pre) .. " timer preemptions, " .. to_string((hw.ticks_us() - t_start) // 1000) .. " ms")
    log("runs per cpu: " .. per.join(" "))
    log("free pages after exit: " .. to_string(kmem.free_count()))
    hw.poweroff()

# called after the process on `cpu` trapped with vector v
export func trap(cpu, v):
    let p = cur[cpu]
    cur[cpu] = nil
    p.state = "run"
    if v == 256:
        if not syscall(p) and p.exit_code != nil:
            finish(p)
    elif v == lapic.TIMER_VECTOR:
        lapic.eoi()
        hw.entropy_add(cpu)
        if p.handler != 0 and p.sigpend:
            p.sigpend = false
            if send_to(p.handler, p.pid, "S"):
                p.state = "lxwait"
        p.slices += 1
        preemptions += 1
        hb_ticks += 1
        if hb_ticks >= 1500:                      # a sign of life and where each CPU is (a silent hang shows up as the same rip again and again)
            hb_ticks = 0
            log("hb cpu " .. to_string(cpu) .. " pid " .. to_string(p.pid) .. " (" .. p.name .. ") rip " .. to_string(hw.peek64(p.ctx + kproc.CTX_RIP)) .. " | idle " .. to_string(idle_us // 1000) .. " ms of " .. to_string((hw.ticks_us() - t_start) // 1000) .. " | heap " .. to_string(gc.stats()["heap_bytes"] // 1048576) .. " MiB | free " .. to_string(kmem.free_count() // 256) .. " MiB | faults " .. to_string(pf_n) .. " (" .. to_string(pf_cow) .. " cow, " .. to_string(pf_lazy) .. " file) took " .. to_string(pf_us // 1000) .. " ms |" .. proc_states())
        k.stat_set(cpu, 1, preemptions)
    elif v == PF and timed_pf(p):
        pass
    elif v >= ioapic.VECTOR_BASE and v < ioapic.VECTOR_BASE + 24:
        hw.irq_mask(v - ioapic.VECTOR_BASE, 1)
        lapic.eoi()
        handle_irq(v - ioapic.VECTOR_BASE)
    elif v >= 32 and v < 256:
        if v != 255:
            lapic.eoi()
    elif p.handler != 0 and (v == 0 or v == 6 or v == 13 or v == PF or v == 16 or v == 17 or v == 19):
        # an exception in a Linux program: the server turns it into a signal (a handler may run, or the program ends)
        if send_to(p.handler, p.pid, "F\t" .. to_string(v) .. "\t" .. to_string(hw.peek64(p.ctx + kproc.CTX_CR2)) .. "\t" .. to_string(hw.peek64(p.ctx + kproc.CTX_ERR))):
            p.state = "lxwait"
        else:
            p.exit_code = 139
            finish(p)
    else:
        log("pid " .. to_string(p.pid) .. " (" .. p.name .. "): trap ".. to_string(v) .. " err=" .. to_string(hw.peek64(p.ctx + kproc.CTX_ERR)) .. " rip=" .. to_string(hw.peek64(p.ctx + kproc.CTX_RIP)) .. " rsp=" .. to_string(hw.peek64(p.ctx + kproc.CTX_RSP)) .. " rax=" .. to_string(hw.peek64(p.ctx + kproc.CTX_RAX)) .. " cs=" .. to_string(hw.peek64(p.ctx + 144)) .. " cr2=" .. to_string(hw.peek64(p.ctx + kproc.CTX_CR2)))
        trap_dump(p)
        p.exit_code = 139
        finish(p)
