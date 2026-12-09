# ohci: a USB 1.x host controller driver (OHCI, PCI class 0C:03:10; the controllers of NEC, Apple, SiS and most non-Intel chipsets): low speed and full speed
# devices, registers in memory space. Polled, no interrupts. The same contract as xhci.sp (see usb.sp).
#
# The schedule: an endpoint descriptor (ED) per endpoint on the control list, the bulk list or the interrupt table of the HCCA; each request is a chain of general
# transfer descriptors (GTD) that ends in a dummy GTD (the ED's tail).
import uio
import typed
import pci

const R_CONTROL = 0x04
const R_CMDSTS = 0x08
const R_INTSTS = 0x0C
const R_INTDIS = 0x14
const R_HCCA = 0x18
const R_CTLHEAD = 0x20
const R_BULKHEAD = 0x28
const R_FMINT = 0x34
const R_PSTART = 0x40
const R_RHA = 0x48
const R_RHSTS = 0x50
const R_PORT = 0x54

const DP_SETUP = 0
const DP_OUT = 1
const DP_IN = 2
const CHUNK = 8192

func fail(msg):
    throw error("IOError", "ohci: " .. msg)

export class Dev:
    let addr = 0
    let port = 0
    let speed = 0
    let mps0 = 8
    let ep = {}                  # key -> [ed address, ed physical, max packet, toggle, kind, dummy td address, dummy physical]
    let intr = {}                # key -> [td address, td physical, buffer]
    func init(self, addr, port, speed):
        self.addr = addr
        self.port = port
        self.speed = speed
        self.ep = {}
        self.intr = {}

export class OHCI:
    let bdf = nil
    let regs = 0
    let nports = 0
    let hcca = nil
    let edpool = nil
    let edn = 0
    let tdpool = nil
    let tdn = 0
    let ctl = nil                # [address, physical] of the dummy ED heading the control list
    let blk = nil
    let buf = nil
    let next_addr = 1
    let sleep = nil
    let kind = "OHCI"
    func init(self, bdf):
        self.bdf = bdf
        self.next_addr = 1
    func r32(self, off):
        return uio.peek32(self.regs + off)
    func w32(self, off, v):
        uio.poke32(self.regs + off, v)
    func delay(self, ms):
        if self.sleep != nil:
            self.sleep(ms)
        else:
            for i in range(ms * 30000):
                uio.peek32(self.regs + R_INTSTS)
    func version(self):
        return self.r32(0) & 255
    func open(self):
        pci.enable(self.bdf, 6)
        let bar = pci.bar_mem(self.bdf, 0)
        if bar == nil:
            fail("no memory BAR")
        self.regs = uio.mmio_map(bar & 0xFFFFF000, 0x1000)
        let fi = self.r32(R_FMINT) & 0x3FFF
        if fi < 0x2000 or fi > 0x3000:
            fi = 0x2EDF
        let toggle = self.r32(R_FMINT) & 0x80000000
        self.w32(R_INTDIS, 0xC000007F)
        self.w32(R_CMDSTS, 1)                                              # host controller reset
        for i in range(100000):
            if (self.r32(R_CMDSTS) & 1) == 0:
                break
        self.hcca = uio.dma_alloc(4096)
        self.edpool = uio.dma_alloc(4096)
        self.tdpool = uio.dma_alloc(8192)
        self.edn = 2
        self.tdn = 0
        # two dummy EDs (skipped) head the control and bulk lists
        self.ctl = [self.edpool[1], self.edpool[2]]
        self.blk = [self.edpool[1] + 16, self.edpool[2] + 16]
        uio.poke32(self.ctl[0], 1 << 14)
        uio.poke32(self.blk[0], 1 << 14)
        for i in range(4, 16, 4):
            uio.poke32(self.ctl[0] + i, 0)
            uio.poke32(self.blk[0] + i, 0)
        self.w32(R_HCCA, self.hcca[2])
        self.w32(R_CTLHEAD, self.ctl[1])
        self.w32(R_BULKHEAD, self.blk[1])
        self.buf = uio.dma_alloc(65536 + 4096)
        self.w32(R_FMINT, toggle | ((((fi - 210) * 6) // 7) << 16) | fi)
        self.w32(R_PSTART, (fi * 9) // 10)
        # operational, periodic + control + bulk lists on
        self.w32(R_CONTROL, (2 << 6) | (1 << 2) | (1 << 4) | (1 << 5))
        let rha = self.r32(R_RHA)
        self.nports = rha & 255
        self.w32(R_RHSTS, 1 << 16)                                         # power on all ports
        self.delay(((rha >> 24) & 255) * 2 + 20)
        for p in range(self.nports):
            self.w32(R_PORT + 4 * p, 1 << 8)
        self.delay(30)
    func bufva(self):
        return self.buf[1]
    func bufpa(self):
        return self.buf[2]
    func port_count(self):
        return self.nports
    func port_connected(self, i):
        return (self.r32(R_PORT + 4 * i) & 1) != 0
    func port_reset(self, i):
        let a = R_PORT + 4 * i
        if (self.r32(a) & 1) == 0:
            return nil
        self.w32(a, 1 << 4)                                                # set port reset
        let ok = false
        for k in range(200):
            self.delay(2)
            if (self.r32(a) & (1 << 20)) != 0:
                ok = true
                break
        self.w32(a, 0x001F0000)                                            # clear the change bits
        self.delay(10)
        let v = self.r32(a)
        if not ok or (v & 2) == 0:
            self.w32(a, 2)                                                 # enable it ourselves
            self.delay(5)
            v = self.r32(a)
            if (v & 2) == 0:
                return nil
        return 1 if (v & (1 << 9)) != 0 else 2
    # ---- descriptors ----
    func new_td(self):
        let a = self.tdpool[1] + self.tdn * 16
        let p = self.tdpool[2] + self.tdn * 16
        self.tdn = (self.tdn + 1) % 512
        for i in range(0, 16, 4):
            uio.poke32(a + i, 0)
        return [a, p]
    func new_ed(self, d, ep, mps, dir, kind):
        if self.edn >= 256:
            fail("out of endpoint descriptors")
        let a = self.edpool[1] + self.edn * 16
        let p = self.edpool[2] + self.edn * 16
        self.edn += 1
        let dummy = self.new_td()
        uio.poke32(a, d.addr | (ep << 7) | (dir << 11) | ((1 << 13) if d.speed == 1 else 0) | (mps << 16))
        uio.poke32(a + 4, dummy[1])
        uio.poke32(a + 8, dummy[1])
        uio.poke32(a + 12, 0)
        # link it behind the dummy head of its list
        if kind == 2:
            let h = self.blk
            uio.poke32(a + 12, uio.peek32(h[0] + 12))
            uio.poke32(h[0] + 12, p)
        elif kind == 1:
            let h = self.ctl
            uio.poke32(a + 12, uio.peek32(h[0] + 12))
            uio.poke32(h[0] + 12, p)
        return [a, p, mps, 0, kind, dummy[0], dummy[1]]
    # fill a TD: pid, toggle (0 / 1), `n` bytes at physical address pa (n = 0: no buffer), next TD physical
    func fill_td(self, t, pid, dt, n, pa, nextp, rounding):
        let w = (0xE << 28) | (7 << 21) | (pid << 19) | (1 << 25) | (dt << 24) | ((1 << 18) if rounding else 0)
        uio.poke32(t[0], w)
        uio.poke32(t[0] + 4, pa if n > 0 else 0)
        uio.poke32(t[0] + 8, nextp)
        uio.poke32(t[0] + 12, (pa + n - 1) if n > 0 else 0)
    # run a chain [first .. last] (already linked, ending at the ED's dummy): `e` is the endpoint record; waits until all are done
    func run(self, e, tds, list_flag):
        let ed = e[0]
        uio.poke32(ed + 8, tds[0][1])                    # head: the first TD, toggle carry and halt cleared
        self.w32(R_CMDSTS, list_flag)
        for i in range(8000000):
            let last = tds[len(tds) - 1]
            let cc = (uio.peek32(last[0]) >> 28)
            if cc != 0xE and cc != 0xF:
                break
            for t in tds:
                let c = uio.peek32(t[0]) >> 28
                if c != 0xE and c != 0xF and c != 0:
                    break
            if (uio.peek32(ed + 8) & 1) != 0:
                break
        for t in tds:
            let c = uio.peek32(t[0]) >> 28
            if c == 0xE or c == 0xF:
                fail("transfer timed out")
            if c != 0:
                uio.poke32(ed + 8, e[6])
                fail("transfer error (condition code " .. to_string(c) .. ")")
    # bytes moved by one TD
    func moved(self, t, n):
        let cbp = uio.peek32(t[0] + 4)
        let be = uio.peek32(t[0] + 12)
        return n if cbp == 0 else n - (be - cbp + 1)
    func attach(self, port, speed, route, hub_slot, hub_port):
        let d = Dev(0, port, speed)
        d.mps0 = 8
        d.ep[0] = self.new_ed(d, 0, 8, 0, 1)
        let n = self.next_addr
        self.next_addr += 1
        self.control(d, 0x00, 5, n, 0, 0, nil)
        self.delay(5)
        d.addr = n
        let ed = d.ep[0][0]
        uio.poke32(ed, (uio.peek32(ed) & ~0x7F) | n)
        return d
    func set_mps0(self, d, mps):
        d.mps0 = mps
        let ed = d.ep[0][0]
        uio.poke32(ed, (uio.peek32(ed) & 0xF800FFFF) | (mps << 16))
        d.ep[0][2] = mps
    func control(self, d, rtype, req, val, idx, count, out):
        let e = d.ep[0]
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
        let t_setup = self.new_td()
        let t_status = self.new_td()
        let tds = [t_setup]
        let dummy = [e[5], e[6]]
        if count > 0:
            let t_data = self.new_td()
            self.fill_td(t_setup, DP_SETUP, 0, 8, spa, t_data[1], false)
            self.fill_td(t_data, DP_IN if inward else DP_OUT, 1, count, self.bufpa(), t_status[1], true)
            tds.append(t_data)
        else:
            self.fill_td(t_setup, DP_SETUP, 0, 8, spa, t_status[1], false)
        self.fill_td(t_status, DP_OUT if (inward and count > 0) else DP_IN, 1, 0, 0, dummy[1], false)
        tds.append(t_status)
        uio.poke32(e[0] + 4, dummy[1])
        self.run(e, tds, 1 << 1)
        if inward and count > 0:
            return uio.mem_get(self.bufva(), self.moved(tds[1], count))
        return nil
    func configure(self, d, eps):
        for e in eps:
            let key = e.ep * 2 + (1 if e.inp else 0)
            let rec = self.new_ed(d, e.ep, e.mps, DP_IN if e.inp else DP_OUT, 2 if e.kind == 2 else 0)
            d.ep[key] = rec
            if e.kind == 3:
                # interrupt table of the HCCA: every slot leads to the chain of interrupt EDs
                let old = uio.peek32(self.hcca[1])
                uio.poke32(rec[0] + 12, old)
                for i in range(32):
                    uio.poke32(self.hcca[1] + 4 * i, rec[1])
                d.intr[key] = [nil, nil, uio.dma_alloc(4096)]
    func xfer(self, d, key, pid, n, pa):
        let e = d.ep[key]
        let t = self.new_td()
        self.fill_td(t, pid, e[3], n, pa, e[6], true)
        uio.poke32(e[0] + 4, e[6])
        self.run(e, [t], 1 << 2)
        let got = self.moved(t, n) if pid == DP_IN else n
        let packets = (got + e[2] - 1) // e[2] if got > 0 else 1
        if packets % 2 == 1:
            e[3] = 1 - e[3]
        return got
    func bulk_in(self, d, ep, want):
        let key = ep * 2 + 1
        let parts = []
        let got = 0
        while got < want:
            let n = want - got
            if n > CHUNK:
                n = CHUNK
            let m = self.xfer(d, key, DP_IN, n, self.bufpa())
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
            self.xfer(d, key, DP_OUT, n, self.bufpa())
            done += n
        if total == 0:
            self.xfer(d, key, DP_OUT, 0, self.bufpa())
    func intr_start(self, d, ep):
        let key = ep * 2 + 1
        let e = d.ep[key]
        let b = d.intr[key]
        let t = self.new_td()
        self.fill_td(t, DP_IN, e[3], e[2], b[2][2], e[6], true)
        b[0] = t[0]
        b[1] = t[1]
        uio.poke32(e[0] + 4, e[6])
        uio.poke32(e[0] + 8, t[1])
    func intr_poll(self, d, ep):
        let key = ep * 2 + 1
        let e = d.ep[key]
        let b = d.intr[key]
        let cc = uio.peek32(b[0]) >> 28
        if cc == 0xE or cc == 0xF:
            return nil
        let out = nil
        if cc == 0:
            let cbp = uio.peek32(b[0] + 4)
            let be = uio.peek32(b[0] + 12)
            let n = e[2] if cbp == 0 else e[2] - (be - cbp + 1)
            out = uio.mem_get(b[2][1], n)
            e[3] = 1 - e[3]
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

# every OHCI controller on bus 0
export func probe():
    let found = []
    for bdf in pci.find_class(0x0C0310):
        let h = OHCI(bdf)
        try:
            h.open()
            found.append(h)
        catch e:
            print("[usbd] ohci: " .. e.message)
    return found
