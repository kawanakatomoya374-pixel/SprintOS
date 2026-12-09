# uhci: a USB 1.x host controller driver (UHCI, PCI class 0C:03:00; Intel PIIX / ICH companion controllers): low speed (1.5 Mbit/s) and full speed (12 Mbit/s)
# devices. The registers are in I/O space. Polled, no interrupts. The same contract as xhci.sp (see usb.sp).
#
# The schedule: a frame list of 1024 entries, all pointing to a chain of queue heads: one per interrupt endpoint (keyboards, mice) and the last one for control
# and bulk requests. A request is a chain of transfer descriptors (one packet each) hung under that queue head.
import uio
import typed
import pci

const R_CMD = 0x00
const R_STS = 0x02
const R_INTR = 0x04
const R_FRNUM = 0x06
const R_FRBASE = 0x08
const R_SOF = 0x0C
const R_PORT = 0x10

const PID_SETUP = 0x2D
const PID_IN = 0x69
const PID_OUT = 0xE1
const TDS = 512
const CHUNK = 16384

func fail(msg):
    throw error("IOError", "uhci: " .. msg)

export class Dev:
    let addr = 0
    let port = 0
    let speed = 0
    let mps0 = 8
    let ep = {}                  # key (number * 2 + direction) -> [max packet, toggle, kind, qh address, qh physical]
    let intr = {}                # key -> [first td address, td physical, buffer]
    func init(self, addr, port, speed):
        self.addr = addr
        self.port = port
        self.speed = speed
        self.ep = {}
        self.intr = {}

export class UHCI:
    let bdf = nil
    let io = 0
    let nports = 0
    let frames = nil
    let tdpool = nil
    let tdn = 0
    let qhpool = nil
    let qhn = 0
    let ctl = nil                # [qh address, physical]: control and bulk
    let buf = nil
    let next_addr = 1
    let sleep = nil
    let kind = "UHCI"
    func init(self, bdf):
        self.bdf = bdf
        self.next_addr = 1
    func delay(self, ms):
        if self.sleep != nil:
            self.sleep(ms)
        else:
            for i in range(ms * 30000):
                uio.inw(self.io + R_STS)
    func open(self):
        let bar = pci.cfg_r32(self.bdf, 0x20)
        if (bar & 1) == 0:
            fail("no I/O BAR")
        self.io = bar & 0xFFFC
        pci.enable(self.bdf, 5)                                          # I/O space + bus master
        pci.cfg_w32(self.bdf, 0xC0, (pci.cfg_r32(self.bdf, 0xC0) & 0xFFFF0000) | 0x8F00)       # no legacy keyboard emulation
        uio.outw(self.io + R_CMD, 2)                                      # host controller reset
        for i in range(100000):
            if (uio.inw(self.io + R_CMD) & 2) == 0:
                break
        self.nports = 0
        for p in range(8):
            let v = uio.inw(self.io + R_PORT + 2 * p)
            if v == 0xFFFF or (v & 0x80) == 0:
                break
            self.nports += 1
        self.frames = uio.dma_alloc(4096)
        self.tdpool = uio.dma_alloc(TDS * 16)
        self.qhpool = uio.dma_alloc(4096)
        self.qhn = 1
        self.tdn = 0
        # the last queue head: control and bulk
        let c = self.qhpool[1]
        uio.poke32(c, 1)
        uio.poke32(c + 4, 1)
        self.ctl = [c, self.qhpool[2]]
        for i in range(1024):
            uio.poke32(self.frames[1] + 4 * i, self.ctl[1] | 2)
        self.buf = uio.dma_alloc(65536 + 4096)
        uio.outw(self.io + R_FRNUM, 0)
        uio.outl(self.io + R_FRBASE, self.frames[2])
        uio.outb(self.io + R_SOF, 0x40)
        uio.outw(self.io + R_STS, 0xFFFF)
        uio.outw(self.io + R_INTR, 0)
        uio.outw(self.io + R_CMD, 1 | 0x40 | 0x80)                       # run, configured, 64-byte packets
        self.delay(10)
    func version(self):
        return 0x0100
    func bufva(self):
        return self.buf[1]
    func bufpa(self):
        return self.buf[2]
    func port_count(self):
        return self.nports
    func psc(self, i):
        return uio.inw(self.io + R_PORT + 2 * i)
    func port_connected(self, i):
        return (self.psc(i) & 1) != 0
    func port_reset(self, i):
        let a = self.io + R_PORT + 2 * i
        if (uio.inw(a) & 1) == 0:
            return nil
        uio.outw(a, 0x200)                                                # reset
        self.delay(60)
        uio.outw(a, 0)
        self.delay(5)
        uio.outw(a, 4)                                                    # enable
        for k in range(100):
            if (uio.inw(a) & 4) != 0:
                break
            self.delay(2)
        uio.outw(a, uio.inw(a) & 4 | 0x0A)                                # clear the change bits
        let v = uio.inw(a)
        if (v & 4) == 0:
            return nil
        self.delay(10)
        return 1 if (v & 0x100) != 0 else 2
    # ---- descriptors ----
    func new_td(self):
        let a = self.tdpool[1] + self.tdn * 16
        let p = self.tdpool[2] + self.tdn * 16
        self.tdn = (self.tdn + 1) % TDS
        return [a, p]
    # fill a TD: link (next TD physical, depth first, or 1), speed, pid, address, endpoint, toggle, bytes at physical `pa`
    func fill_td(self, t, link, ls, pid, addr, ep, dt, n, pa, ioc):
        uio.poke32(t[0], link)
        uio.poke32(t[0] + 4, (1 << 23) | (3 << 27) | ((1 << 26) if ls else 0) | ((1 << 24) if ioc else 0) | ((1 << 29) if pid == PID_IN else 0))
        let ml = (n - 1) & 0x7FF
        uio.poke32(t[0] + 8, pid | (addr << 8) | (ep << 15) | (dt << 19) | (ml << 21))
        uio.poke32(t[0] + 12, pa)
    # run a chain of TDs under the control / bulk queue head; returns the number of bytes the last IN packet or all of them moved, or throws on error
    func run(self, tds):
        let qh = self.ctl
        uio.poke32(qh[0] + 4, tds[0][1])
        for i in range(8000000):
            let all = true
            for t in tds:
                let st = uio.peek32(t[0] + 4)
                if (st & 0x00FE0000) != 0 and (st & (1 << 23)) == 0:
                    uio.poke32(qh[0] + 4, 1)
                    fail("transfer error (status " .. to_string((st >> 16) & 255) .. ")")
                if (st & (1 << 23)) != 0:
                    all = false
                    break
                # a short IN packet ends the transfer
                let tok = uio.peek32(t[0] + 8)
                let want = ((tok >> 21) + 1) & 0x7FF
                let got = (st + 1) & 0x7FF
                if (tok & 255) == PID_IN and got < want and (st & (1 << 23)) == 0 and t != tds[len(tds) - 1]:
                    uio.poke32(qh[0] + 4, 1)
                    return tds.index_of(t)
            if all:
                uio.poke32(qh[0] + 4, 1)
                return len(tds)
        uio.poke32(qh[0] + 4, 1)
        fail("transfer timed out")
    func actual(self, t):
        let st = uio.peek32(t[0] + 4)
        return (st + 1) & 0x7FF
    # ---- devices ----
    func attach(self, port, speed, route, hub_slot, hub_port):
        let d = Dev(0, port, speed)
        d.mps0 = 8
        d.ep[0] = [8, 0, 2, 0, 0]
        let n = self.next_addr
        self.next_addr += 1
        self.control(d, 0x00, 5, n, 0, 0, nil)
        self.delay(5)
        d.addr = n
        return d
    func set_mps0(self, d, mps):
        d.mps0 = mps
        d.ep[0][0] = mps
    func packets(self, d, key, pid, count, pa, tog):
        # the TDs for `count` bytes at physical address pa, one per max-packet piece, toggling from `tog`; returns the TDs
        let mps = d.ep[key][0]
        let tds = []
        let off = 0
        let ls = d.speed == 1
        let t = tog
        let left = count
        if count == 0:
            tds.append(self.new_td())
            return tds
        while left > 0:
            let n = left if left < mps else mps
            tds.append(self.new_td())
            left -= n
        return tds
    func chain(self, d, key, pid, count, pa, tog):
        let mps = d.ep[key][0]
        let ls = d.speed == 1
        let ep = key // 2
        let tds = self.packets(d, key, pid, count, pa, tog)
        let off = 0
        let t = tog
        for i in range(len(tds)):
            let n = count - off
            if n > mps:
                n = mps
            let link = 1 if i == len(tds) - 1 else (tds[i + 1][1] | 4)
            self.fill_td(tds[i], link, ls, pid, d.addr, ep, t, n, pa + off, false)
            off += n
            t = 1 - t
        return [tds, t]
    func control(self, d, rtype, req, val, idx, count, out):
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
        if out != nil and count > 0:
            uio.mem_put(self.bufva(), out)
        let all = []
        let setup_td = self.new_td()
        let ls = d.speed == 1
        let status = self.new_td()
        let data = []
        if count > 0:
            let r = self.chain(d, 0, PID_IN if inward else PID_OUT, count, self.bufpa(), 1)
            data = r[0]
        let first_link = setup_td[1]
        let seq = []
        seq.append(setup_td)
        for t in data:
            seq.append(t)
        seq.append(status)
        for i in range(len(seq)):
            if seq[i] == setup_td:
                self.fill_td(setup_td, seq[i + 1][1] | 4, ls, PID_SETUP, d.addr, 0, 0, 8, spa, false)
            elif seq[i] == status:
                self.fill_td(status, 1, ls, PID_OUT if (inward and count > 0) else PID_IN, d.addr, 0, 1, 0, self.bufpa(), true)
            else:
                # data TDs were filled by chain(): relink the last one to the status stage
                if i == len(seq) - 2:
                    uio.poke32(seq[i][0], status[1] | 4)
        self.run(seq)
        if inward and count > 0:
            let got = 0
            for t in data:
                got += self.actual(t)
            return uio.mem_get(self.bufva(), got if got < count else count)
        return nil
    func configure(self, d, eps):
        for e in eps:
            let key = e.ep * 2 + (1 if e.inp else 0)
            d.ep[key] = [e.mps, 0, e.kind, 0, 0]
            if e.kind == 3:
                # an interrupt endpoint: its own queue head in front of the chain
                let a = self.qhpool[1] + self.qhn * 16
                let p = self.qhpool[2] + self.qhn * 16
                self.qhn += 1
                let old = uio.peek32(self.frames[1])
                uio.poke32(a, old)
                uio.poke32(a + 4, 1)
                d.ep[key][3] = a
                d.ep[key][4] = p
                for i in range(1024):
                    uio.poke32(self.frames[1] + 4 * i, p | 2)
                d.intr[key] = [nil, nil, uio.dma_alloc(4096)]
    func xfer(self, d, key, pid, n, pa):
        let e = d.ep[key]
        let r = self.chain(d, key, pid, n, pa, e[1])
        let tds = r[0]
        let done = self.run(tds)
        let got = 0
        for i in range(done):
            got += self.actual(tds[i]) if pid == PID_IN else 0
        if pid != PID_IN:
            got = n
        let sent = 0
        # toggle: one flip per packet that completed
        let pk = done
        if pk % 2 == 1:
            e[1] = 1 - e[1]
        return got
    func bulk_in(self, d, ep, want):
        let key = ep * 2 + 1
        let parts = []
        let got = 0
        while got < want:
            let n = want - got
            if n > CHUNK:
                n = CHUNK
            let m = self.xfer(d, key, PID_IN, n, self.bufpa())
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
            self.xfer(d, key, PID_OUT, n, self.bufpa())
            done += n
        if total == 0:
            self.xfer(d, key, PID_OUT, 0, self.bufpa())
    # ---- interrupt endpoints ----
    func intr_start(self, d, ep):
        let key = ep * 2 + 1
        let e = d.ep[key]
        let b = d.intr[key]
        let t = self.new_td()
        self.fill_td(t, 1, d.speed == 1, PID_IN, d.addr, ep, e[1], e[0], b[2][2], false)
        b[0] = t[0]
        b[1] = t[1]
        uio.poke32(e[3] + 4, t[1])
    func intr_poll(self, d, ep):
        let key = ep * 2 + 1
        let e = d.ep[key]
        let b = d.intr[key]
        let st = uio.peek32(b[0] + 4)
        if (st & (1 << 23)) != 0:
            return nil
        let out = nil
        if (st & 0x00FE0000) == 0:
            out = uio.mem_get(b[2][1], (st + 1) & 0x7FF)
            e[1] = 1 - e[1]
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

# every UHCI controller on bus 0
export func probe():
    let found = []
    for bdf in pci.find_class(0x0C0300):
        let h = UHCI(bdf)
        try:
            h.open()
            found.append(h)
        catch e:
            print("[usbd] uhci: " .. e.message)
    return found
