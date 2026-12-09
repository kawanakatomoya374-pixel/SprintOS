# ehci: a USB 2.0 host controller driver (EHCI, PCI class 0C:03:20): high speed (480 Mbit/s) devices directly, and, through the transaction translator of a hub,
# full and low speed devices. Ports with a full or low speed device that is not behind a hub are handed to the companion controller (OHCI / UHCI, drivers
# ohci.sp / uhci.sp). Polled, no interrupts. The same contract as xhci.sp (see usb.sp).
#
# Control and bulk transfers go through the asynchronous schedule (one queue head per endpoint, a short chain of qTDs per request); interrupt endpoints
# (keyboards, mice) sit in the periodic schedule, polled every frame.
import uio
import typed
import pci

const R_CMD = 0x00
const R_STS = 0x04
const R_FRINDEX = 0x0C
const R_SEG = 0x10
const R_PERIODIC = 0x14
const R_ASYNC = 0x18
const R_CONFIG = 0x40
const R_PORTS = 0x44

const PID_OUT = 0
const PID_IN = 1
const PID_SETUP = 2
const CHUNK = 16384                 # bytes per qTD: five pages at most; a multiple of every max packet size

func fail(msg):
    throw error("IOError", "ehci: " .. msg)

export class Dev:
    let addr = 0
    let port = 0
    let speed = 0
    let mps0 = 8
    let hub_addr = 0
    let hub_port = 0
    let qh = {}                  # endpoint key (number * 2 + direction) -> [qh address, qh physical, toggle, max packet, kind]
    let intr = {}                # key -> [dma buffer, size, qtd address, qtd physical]
    func init(self, addr, port, speed):
        self.addr = addr
        self.port = port
        self.speed = speed
        self.qh = {}
        self.intr = {}

export class EHCI:
    let bdf = nil
    let cap = 0
    let op = 0
    let nports = 0
    let ver = 0
    let qhpool = nil
    let qhn = 0
    let qtpool = nil
    let qtn = 0
    let head = nil               # the dummy head of the asynchronous list
    let frames = nil
    let buf = nil
    let bufoff = 0
    let next_addr = 1
    let periodic_head = 1        # physical address | 2 (QH type) of the first periodic queue head, or 1 (terminate)
    let sleep = nil
    let companions = false
    let kind = "EHCI"
    func init(self, bdf):
        self.bdf = bdf
        self.next_addr = 1
    func r32(self, off):
        return uio.peek32(self.op + off)
    func w32(self, off, v):
        uio.poke32(self.op + off, v)
    func delay(self, ms):
        if self.sleep != nil:
            self.sleep(ms)
        else:
            for i in range(ms * 30000):
                uio.peek32(self.op + R_STS)
    func wait_op(self, off, mask, want):
        for i in range(3000000):
            if (self.r32(off) & mask) == want:
                return true
        return false
    func open(self):
        pci.enable(self.bdf, 6)
        let bar = pci.bar_mem(self.bdf, 0)
        if bar == nil:
            fail("no memory BAR")
        self.cap = uio.mmio_map(bar & 0xFFFFFFF0, 0x1000)
        let w0 = uio.peek32(self.cap)
        let caplen = w0 & 255
        self.ver = w0 >> 16
        let hcs = uio.peek32(self.cap + 4)
        self.nports = hcs & 15
        self.companions = ((hcs >> 12) & 15) > 0
        self.op = self.cap + caplen
        # stop, reset
        self.w32(R_CMD, self.r32(R_CMD) & ~1)
        if not self.wait_op(R_STS, 1 << 12, 1 << 12):
            fail("does not halt")
        self.w32(R_CMD, 2)
        if not self.wait_op(R_CMD, 2, 0):
            fail("reset does not finish")
        self.w32(R_SEG, 0)
        self.qhpool = uio.dma_alloc(4096)
        self.qtpool = uio.dma_alloc(4096)
        self.qhn = 1
        self.qtn = 0
        # the head of the asynchronous list: a queue head that points to itself
        let h = self.qhpool[1]
        let hp = self.qhpool[2]
        uio.poke32(h, hp | 2)
        uio.poke32(h + 4, (1 << 15) | (2 << 12))
        uio.poke32(h + 8, 1 << 30)
        uio.poke32(h + 16, 1)
        uio.poke32(h + 20, 1)
        uio.poke32(h + 24, 0x40)                 # halted
        self.head = [h, hp]
        self.w32(R_ASYNC, hp)
        # periodic schedule: a frame list of 1024 entries, all terminated
        self.frames = uio.dma_alloc(4096)
        for i in range(1024):
            uio.poke32(self.frames[1] + 4 * i, 1)
        self.w32(R_PERIODIC, self.frames[2])
        self.buf = uio.dma_alloc(131072 + 4096)
        self.bufoff = ((~self.buf[2]) + 1) & 0xFFFF
        self.w32(R_CMD, (8 << 16) | 1 | (1 << 5))                 # run, asynchronous schedule on (8 micro-frames per interrupt)
        if not self.wait_op(R_STS, 1 << 12, 0):
            fail("does not run")
        self.w32(R_CONFIG, 1)                                     # all ports to this controller
        self.delay(5)
        # power the ports
        for i in range(self.nports):
            self.w32(R_PORTS + 4 * i, self.r32(R_PORTS + 4 * i) | (1 << 12))
        self.delay(20)
    func version(self):
        return self.ver
    func bufva(self):
        return self.buf[1] + self.bufoff
    func bufpa(self):
        return self.buf[2] + self.bufoff
    # ---- ports ----
    func port_count(self):
        return self.nports
    func port_connected(self, i):
        return (self.r32(R_PORTS + 4 * i) & 1) != 0
    # reset the port; 3 (high speed) when the device is high speed, nil otherwise (a full / low speed device is handed to the companion controller)
    func port_reset(self, i):
        let a = R_PORTS + 4 * i
        let v = self.r32(a)
        if (v & 1) == 0:
            return nil
        if ((v >> 10) & 3) == 1:                               # K state: a low speed device
            self.w32(a, (v & ~0x2A) | (1 << 13))
            return nil
        self.w32(a, (v & ~0x2E) | (1 << 8))                    # reset
        self.delay(60)
        self.w32(a, self.r32(a) & ~(0x2E | (1 << 8)))
        for k in range(1000):
            if (self.r32(a) & (1 << 8)) == 0:
                break
        self.delay(10)
        v = self.r32(a)
        if (v & 4) != 0:
            return 3
        self.w32(a, (v & ~0x2A) | (1 << 13))                   # not high speed: give it to the companion
        return nil
    # ---- queue heads and transfer descriptors ----
    func new_qh(self):
        if self.qhn >= 64:
            fail("out of queue heads")
        let a = self.qhpool[1] + self.qhn * 64
        let p = self.qhpool[2] + self.qhn * 64
        self.qhn += 1
        return [a, p]
    func new_qtd(self):
        let a = self.qtpool[1] + self.qtn * 32
        let p = self.qtpool[2] + self.qtn * 32
        self.qtn = (self.qtn + 1) % 128
        for i in range(0, 32, 4):
            uio.poke32(a + i, 0)
        return [a, p]
    # fill a qTD: next / alt next physical (1 = terminate), pid, bytes at physical address `pa`, data toggle, interrupt on completion
    func fill_qtd(self, t, nextp, altp, pid, n, pa, dt, ioc):
        uio.poke32(t[0], nextp)
        uio.poke32(t[0] + 4, altp)
        uio.poke32(t[0] + 8, 0x80 | (pid << 8) | (3 << 10) | ((1 << 15) if ioc else 0) | (n << 16) | (dt << 31))
        let page = pa & ~0xFFF
        uio.poke32(t[0] + 12, pa)
        for k in range(1, 5):
            uio.poke32(t[0] + 12 + 4 * k, page + 4096 * k)
    func make_qh(self, d, ep, mps, ctl, periodic):
        let q = self.new_qh()
        let eps = 2 if d.speed == 3 else (1 if d.speed == 1 else 0)
        let w1 = d.addr | (ep << 8) | (eps << 12) | (1 << 14) | (mps << 16)
        if ctl and d.speed != 3:
            w1 = w1 | (1 << 27)
        w1 = w1 | (4 << 28)
        let w2 = 1 << 30
        if periodic:
            w2 = w2 | 0x01
            if d.speed != 3:
                w2 = w2 | (0x1C << 8)
        if d.speed != 3:
            w2 = w2 | (d.hub_addr << 16) | (d.hub_port << 23)
        uio.poke32(q[0] + 4, w1)
        uio.poke32(q[0] + 8, w2)
        uio.poke32(q[0] + 12, 0)
        uio.poke32(q[0] + 16, 1)
        uio.poke32(q[0] + 20, 1)
        uio.poke32(q[0] + 24, 0x40)                           # halted until a request is queued (the overlay holds no transfer)
        for i in range(28, 48, 4):
            uio.poke32(q[0] + i, 0)
        return [q[0], q[1], 0, mps, 3 if periodic else 2]
    func link_async(self, q):
        let h = self.head
        uio.poke32(q[0], uio.peek32(h[0]))
        uio.poke32(h[0], q[1] | 2)
    # run the qTDs starting at `first` on the queue head `q`; wait until `last` is no longer active (or the queue halts); the token of `last` / the failing one
    func run(self, q, first, last):
        let qa = q[0]
        uio.poke32(qa + 16, first[1])
        uio.poke32(qa + 20, 1)
        uio.poke32(qa + 24, 0)                                # clear the overlay token: active bit 0, not halted: the controller loads the next qTD
        for i in range(8000000):
            let tk = uio.peek32(last[0] + 8)
            if (tk & 0x80) == 0:
                return tk
            let ov = uio.peek32(qa + 24)
            if (ov & 0x40) != 0:
                return ov
        fail("transfer timed out")
    func halt_check(self, tk, what):
        if (tk & 0x7C) != 0:
            fail(what .. " failed (status " .. to_string(tk & 0xFF) .. ")")
    # ---- devices ----
    func attach(self, port, speed, route, hub_slot, hub_port):
        let d = Dev(0, port, speed)
        d.mps0 = 64 if speed == 3 else 8
        d.hub_addr = hub_slot
        d.hub_port = hub_port
        d.qh[1] = self.make_qh(d, 0, d.mps0, true, false)
        self.link_async(d.qh[1])
        let n = self.next_addr
        self.next_addr += 1
        self.control(d, 0x00, 5, n, 0, 0, nil)                # SET_ADDRESS
        self.delay(5)
        d.addr = n
        let w = uio.peek32(d.qh[1][0] + 4)
        uio.poke32(d.qh[1][0] + 4, (w & ~0x7F) | n)
        return d
    func set_mps0(self, d, mps):
        if mps == d.mps0:
            return nil
        d.mps0 = mps
        let q = d.qh[1]
        let w = uio.peek32(q[0] + 4)
        uio.poke32(q[0] + 4, (w & 0xF800FFFF) | (mps << 16))
        q[3] = mps
    func control(self, d, rtype, req, val, idx, count, out):
        let q = d.qh[1]
        let setup = typed.u8(8)
        setup[0] = rtype
        setup[1] = req
        setup[2] = val & 255
        setup[3] = val >> 8
        setup[4] = idx & 255
        setup[5] = idx >> 8
        setup[6] = count & 255
        setup[7] = count >> 8
        let sva = self.bufva() + 4096 * 8
        let spa = self.bufpa() + 4096 * 8
        uio.mem_put(sva, setup)
        let inward = (rtype & 0x80) != 0
        let t_setup = self.new_qtd()
        let t_status = self.new_qtd()
        let first = t_setup
        if count > 0:
            let t_data = self.new_qtd()
            if out != nil:
                uio.mem_put(self.bufva(), out)
            self.fill_qtd(t_setup, t_data[1], 1, PID_SETUP, 8, spa, 0, false)
            self.fill_qtd(t_data, t_status[1], t_status[1], PID_IN if inward else PID_OUT, count, self.bufpa(), 1, false)
        else:
            self.fill_qtd(t_setup, t_status[1], 1, PID_SETUP, 8, spa, 0, false)
        self.fill_qtd(t_status, 1, 1, PID_OUT if (inward and count > 0) else PID_IN, 0, self.bufpa(), 1, true)
        let tk = self.run(q, first, t_status)
        self.halt_check(tk, "control transfer (request " .. to_string(req) .. ")")
        if inward and count > 0:
            return uio.mem_get(self.bufva(), count)
        return nil
    func configure(self, d, eps):
        for e in eps:
            let key = e.ep * 2 + (1 if e.inp else 0)
            let periodic = e.kind == 3
            let q = self.make_qh(d, e.ep, e.mps, false, periodic)
            d.qh[key] = q
            if periodic:
                # all frames of the list point to a chain of the interrupt queue heads
                uio.poke32(q[0], self.periodic_head)
                self.periodic_head = q[1] | 2
                for i in range(1024):
                    uio.poke32(self.frames[1] + 4 * i, self.periodic_head)
                self.w32(R_CMD, self.r32(R_CMD) | (1 << 4))
                d.intr[key] = [uio.dma_alloc(4096), e.mps, nil, nil]
            else:
                self.link_async(q)
    func bulk_chunk(self, d, key, n, pid, ioc_dt):
        let q = d.qh[key]
        let t = self.new_qtd()
        self.fill_qtd(t, 1, 1, pid, n, self.bufpa(), q[2], true)
        let tk = self.run(q, t, t)
        self.halt_check(tk, "bulk transfer")
        let left = (tk >> 16) & 0x7FFF
        let done = n - left
        let packets = (done + q[3] - 1) // q[3] if done > 0 else 1
        if packets % 2 == 1:
            q[2] = 1 - q[2]
        return done
    func bulk_in(self, d, ep, want):
        let key = ep * 2 + 1
        let parts = []
        let got = 0
        while got < want:
            let n = want - got
            if n > CHUNK:
                n = CHUNK
            let m = self.bulk_chunk(d, key, n, PID_IN, 0)
            parts.append(uio.mem_get(self.bufva(), m))
            got += m
            if m < n:
                break
        if len(parts) == 1:
            return parts[0]
        let out = typed.u8(got)
        let o = 0
        for p in parts:
            for i in range(len(p)):
                out[o + i] = p[i]
            o += len(p)
        return out
    func bulk_out(self, d, ep, data):
        let key = ep * 2
        let total = len(data)
        let done = 0
        while done < total:
            let n = total - done
            if n > CHUNK:
                n = CHUNK
            let chunk = data
            if not (done == 0 and n == total):
                chunk = typed.u8(n)
                for i in range(n):
                    chunk[i] = data[done + i]
            uio.mem_put(self.bufva(), chunk)
            self.bulk_chunk(d, key, n, PID_OUT, 0)
            done += n
        if total == 0:
            self.bulk_chunk(d, key, 0, PID_OUT, 0)
    # ---- interrupt endpoints (periodic schedule) ----
    func intr_start(self, d, ep):
        let key = ep * 2 + 1
        let q = d.qh[key]
        let b = d.intr[key]
        let t = self.new_qtd()
        self.fill_qtd(t, 1, 1, PID_IN, b[1], b[0][2], q[2], true)
        b[2] = t[0]
        b[3] = t[1]
        uio.poke32(q[0] + 16, t[1])
        uio.poke32(q[0] + 20, 1)
        uio.poke32(q[0] + 24, 0)
    func intr_poll(self, d, ep):
        let key = ep * 2 + 1
        let b = d.intr[key]
        let tk = uio.peek32(b[2] + 8)
        if (tk & 0x80) != 0:
            return nil
        let q = d.qh[key]
        let out = nil
        if (tk & 0x7C) == 0:
            out = uio.mem_get(b[0][1], b[1] - ((tk >> 16) & 0x7FFF))
            q[2] = 1 - q[2]
        self.intr_start(d, ep)
        return out
    func ident(self, d):
        return d.addr
    func sleep_ms(self, ms):
        self.delay(ms)
    func set_hub(self, d, n):
        return nil
    func close(self, d):
        return nil

# every EHCI controller on bus 0
export func probe():
    let found = []
    for bdf in pci.find_class(0x0C0320):
        let h = EHCI(bdf)
        try:
            h.open()
            found.append(h)
        catch e:
            print("[usbd] ehci: " .. e.message)
    return found
