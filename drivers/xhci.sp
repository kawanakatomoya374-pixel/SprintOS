# xhci: a USB host controller driver for xHCI (PCI class 0C:03:30): USB 1.x (low / full speed), USB 2.0 (high speed), USB 3.0 (SuperSpeed, 5 Gbit/s) and
# USB 3.1 / 3.2 Gen 2 (SuperSpeedPlus, 10 Gbit/s; the 3.2 Gen 2x2 speed id is recognised too). Written in Sprint on top of uio, polled (no interrupt yet).
# It offers the contract usb.sp expects of a host controller:
#   port_count() / port_connected(i) / port_reset(i) -> speed class or nil
#   attach(port, speed, route, hub_slot, hub_port) -> Dev, control(dev, ...), configure(dev, endpoints), bulk_in / bulk_out, intr_start / intr_poll, close(dev)
# Speed classes (the same in every host controller driver): 1 low (1.5 Mbit/s), 2 full (12), 3 high (480), 4 super (5000), 5 super+ (10000), 6 super+ 2 lanes (20000).
# One transfer at a time per endpoint, one TRB per request (requests are cut to 32 KiB), transfer rings of 255 TRBs with a link TRB.
import uio
import typed
import pci

const R_USBCMD = 0x00
const R_USBSTS = 0x04
const R_CRCR = 0x18
const R_DCBAAP = 0x30
const R_CONFIG = 0x38
const R_PORTS = 0x400

const TRB_NORMAL = 1
const TRB_SETUP = 2
const TRB_DATA = 3
const TRB_STATUS = 4
const TRB_LINK = 6
const TRB_ENABLE_SLOT = 9
const TRB_DISABLE_SLOT = 10
const TRB_ADDRESS = 11
const TRB_CONFIGURE = 12
const TRB_EVALUATE = 13
const EV_TRANSFER = 32
const EV_COMMAND = 33
const EV_PORT = 34

const CHUNK = 32768
const RING_TRBS = 256

func fail(msg):
    throw error("IOError", "xhci: " .. msg)

# a transfer ring (or the command ring): 256 TRBs, the last one a link back to the start
class Ring:
    let mem = nil
    let enq = 0
    let cycle = 1
    func init(self):
        self.mem = uio.dma_alloc(4096)
        self.enq = 0
        self.cycle = 1
    func phys(self):
        return self.mem[2]
    # a TRB: three words and the control word (its cycle bit is set here); the physical address of the TRB comes back
    func push(self, d0, d1, d2, d3):
        let a = self.mem[1] + self.enq * 16
        uio.poke32(a, d0)
        uio.poke32(a + 4, d1)
        uio.poke32(a + 8, d2)
        uio.poke32(a + 12, d3 | self.cycle)
        let at = self.mem[2] + self.enq * 16
        self.enq += 1
        if self.enq == RING_TRBS - 1:
            let l = self.mem[1] + self.enq * 16
            uio.poke32(l, self.mem[2] & 0xFFFFFFFF)
            uio.poke32(l + 4, self.mem[2] >> 32)
            uio.poke32(l + 8, 0)
            uio.poke32(l + 12, (TRB_LINK << 10) | 2 | self.cycle)         # toggle cycle
            self.enq = 0
            self.cycle = 1 - self.cycle
        return at

export class Dev:
    let slot = 0
    let port = 0
    let speed = 0
    let mps0 = 8
    let ctx_in = nil
    let ctx_out = nil
    let rings = {}               # dci -> Ring
    let intr = {}                # dci -> [dma buffer, size]
    let eps = {}                 # dci -> true once configured
    func init(self, slot, port, speed):
        self.slot = slot
        self.port = port
        self.speed = speed
        self.rings = {}
        self.intr = {}
        self.eps = {}

export class XHCI:
    let bdf = nil
    let cap = 0
    let op = 0
    let rt = 0
    let db = 0
    let nports = 0
    let nslots = 0
    let cs = 32                  # context size (32 or 64 bytes)
    let cmd = nil
    let ev = nil
    let evi = 0
    let evc = 1
    let dcbaa = nil
    let buf = nil
    let bufoff = 0
    let results = {}
    let cmd_result = nil
    let devs = {}
    let ver = 0
    let sleep = nil
    let kind = "xHCI"
    func init(self, bdf):
        self.bdf = bdf
        self.results = {}
        self.devs = {}
    func r32(self, off):
        return uio.peek32(self.op + off)
    func w32(self, off, v):
        uio.poke32(self.op + off, v)
    func wait_op(self, off, mask, want):
        for i in range(3000000):
            if (self.r32(off) & mask) == want:
                return true
        return false
    # reset, set up the rings and run; throws IOError when the controller does not answer
    func open(self):
        pci.enable(self.bdf, 6)
        let bar = pci.bar_mem(self.bdf, 0)
        if bar == nil:
            fail("no memory BAR")
        # the size of the register window: write ones to the BAR, read back, restore
        let lo = pci.cfg_r32(self.bdf, 0x10)
        pci.cfg_w32(self.bdf, 0x10, 0xFFFFFFFF)
        let mask = pci.cfg_r32(self.bdf, 0x10) & 0xFFFFFFF0
        pci.cfg_w32(self.bdf, 0x10, lo)
        let size = ((~mask) & 0xFFFFFFFF) + 1
        if size < 0x1000 or size > 0x100000:
            size = 0x10000
        self.cap = uio.mmio_map(bar & 0xFFFFFFF0, size)
        let caplen = uio.peek32(self.cap) & 255
        self.ver = uio.peek32(self.cap) >> 16
        let p1 = uio.peek32(self.cap + 4)
        let p2 = uio.peek32(self.cap + 8)
        let cc = uio.peek32(self.cap + 0x10)
        self.nslots = p1 & 255
        self.nports = p1 >> 24
        self.cs = 64 if (cc & 4) != 0 else 32
        self.op = self.cap + caplen
        self.db = self.cap + uio.peek32(self.cap + 0x14)
        self.rt = self.cap + (uio.peek32(self.cap + 0x18) & 0xFFFFFFE0)
        # stop, reset
        self.w32(R_USBCMD, self.r32(R_USBCMD) & ~1)
        if not self.wait_op(R_USBSTS, 1, 1):
            fail("does not halt")
        self.w32(R_USBCMD, 2)
        if not self.wait_op(R_USBCMD, 2, 0):
            fail("reset does not finish")
        if not self.wait_op(R_USBSTS, 1 << 11, 0):
            fail("stays not ready after reset")
        self.w32(R_CONFIG, self.nslots)
        # device context base address array + scratchpad buffers
        self.dcbaa = uio.dma_alloc(4096)
        let nscratch = ((p2 >> 21) & 31) << 5 | ((p2 >> 27) & 31)
        if nscratch > 0:
            let arr = uio.dma_alloc(4096)
            for i in range(nscratch):
                let pg = uio.dma_alloc(4096)
                uio.poke32(arr[1] + i * 8, pg[2] & 0xFFFFFFFF)
                uio.poke32(arr[1] + i * 8 + 4, pg[2] >> 32)
            uio.poke32(self.dcbaa[1], arr[2] & 0xFFFFFFFF)
            uio.poke32(self.dcbaa[1] + 4, arr[2] >> 32)
        self.w32(R_DCBAAP, self.dcbaa[2] & 0xFFFFFFFF)
        self.w32(R_DCBAAP + 4, self.dcbaa[2] >> 32)
        # command ring
        self.cmd = Ring()
        self.w32(R_CRCR, (self.cmd.phys() & 0xFFFFFFF0) | 1)
        self.w32(R_CRCR + 4, self.cmd.phys() >> 32)
        # event ring: one segment of 256 TRBs
        self.ev = uio.dma_alloc(4096)
        let erst = uio.dma_alloc(4096)
        uio.poke32(erst[1], self.ev[2] & 0xFFFFFFFF)
        uio.poke32(erst[1] + 4, self.ev[2] >> 32)
        uio.poke32(erst[1] + 8, RING_TRBS)
        let ir = self.rt + 0x20
        uio.poke32(ir + 8, 1)
        uio.poke32(ir + 0x18, (self.ev[2] & 0xFFFFFFF0) | 8)
        uio.poke32(ir + 0x1C, self.ev[2] >> 32)
        uio.poke32(ir + 0x10, erst[2] & 0xFFFFFFFF)
        uio.poke32(ir + 0x14, erst[2] >> 32)
        self.evi = 0
        self.evc = 1
        # a data buffer aligned to 64 KiB (a TRB must not cross such a boundary)
        self.buf = uio.dma_alloc(131072 + 4096)
        self.bufoff = ((~self.buf[2]) + 1) & 0xFFFF
        # run
        self.w32(R_USBCMD, self.r32(R_USBCMD) | 1)
        if not self.wait_op(R_USBSTS, 1, 0):
            fail("does not run")
    func version(self):
        return self.ver
    func bufva(self):
        return self.buf[1] + self.bufoff
    func bufpa(self):
        return self.buf[2] + self.bufoff
    # events: drain the event ring into results / the command result
    func service(self):
        let n = 0
        while true:
            let a = self.ev[1] + self.evi * 16
            let d3 = uio.peek32(a + 12)
            if (d3 & 1) != self.evc:
                break
            let d0 = uio.peek32(a)
            let d2 = uio.peek32(a + 8)
            let kind = (d3 >> 10) & 63
            if kind == EV_COMMAND:
                self.cmd_result = [(d2 >> 24) & 255, (d3 >> 24) & 255]
            elif kind == EV_TRANSFER:
                self.results[((d3 >> 24) & 255) * 32 + ((d3 >> 16) & 31)] = [(d2 >> 24) & 255, d2 & 0xFFFFFF]
            self.evi += 1
            if self.evi == RING_TRBS:
                self.evi = 0
                self.evc = 1 - self.evc
            n += 1
        if n > 0:
            let p = self.ev[2] + self.evi * 16
            uio.poke32(self.rt + 0x20 + 0x18, (p & 0xFFFFFFF0) | 8)
            uio.poke32(self.rt + 0x20 + 0x1C, p >> 32)
        return n
    # one command; [completion code, slot id]
    func command(self, d0, d1, d2, d3):
        self.cmd_result = nil
        self.cmd.push(d0, d1, d2, d3)
        uio.poke32(self.db, 0)
        for i in range(3000000):
            self.service()
            if self.cmd_result != nil:
                return self.cmd_result
        fail("command timed out")
    # ---- ports ----
    func port_count(self):
        return self.nports
    func psc(self, i):
        return uio.peek32(self.op + R_PORTS + 0x10 * i)
    func port_connected(self, i):
        return (self.psc(i) & 1) != 0
    func speed_of(self, v):
        # port speed ids (the defaults of the spec): 1 full, 2 low, 3 high, 4 super, 5 super+, 6/7 super+ with two lanes
        if v == 1:
            return 2
        if v == 2:
            return 1
        if v == 3:
            return 3
        if v == 4:
            return 4
        if v == 5:
            return 5
        return 6
    # reset a port that has a device: the speed class, or nil when it does not come up
    func port_reset(self, i):
        let a = self.op + R_PORTS + 0x10 * i
        let v = uio.peek32(a)
        if (v & 1) == 0:
            return nil
        uio.poke32(a, (v & 0x0E00C3E0 & ~2) | (1 << 4) | (1 << 17) | (1 << 18) | (1 << 19) | (1 << 20) | (1 << 21) | (1 << 22))
        let ok = false
        for k in range(3000000):
            if (uio.peek32(a) & (1 << 21)) != 0:
                ok = true
                break
        v = uio.peek32(a)
        uio.poke32(a, (v & 0x0E00C3E0 & ~2) | (1 << 21) | (1 << 17) | (1 << 18) | (1 << 19) | (1 << 20) | (1 << 22))
        if not ok or (v & 2) == 0:
            return nil
        return self.speed_of((v >> 10) & 15)
    # the port's own speed class as soon as it is connected (USB 3 ports come up without a reset)
    func port_speed(self, i):
        return self.speed_of((self.psc(i) >> 10) & 15)
    # ---- devices ----
    func ctx_at(self, base, idx):
        return base + idx * self.cs
    func attach(self, port, speed, route, hub_slot, hub_port):
        let r = self.command(0, 0, 0, TRB_ENABLE_SLOT << 10)
        if r[0] != 1:
            fail("no device slot (code " .. to_string(r[0]) .. ")")
        let slot = r[1]
        let d = Dev(slot, port, speed)
        d.ctx_in = uio.dma_alloc(4096)
        d.ctx_out = uio.dma_alloc(4096)
        d.rings[1] = Ring()
        d.eps[1] = true
        uio.poke32(self.dcbaa[1] + slot * 8, d.ctx_out[2] & 0xFFFFFFFF)
        uio.poke32(self.dcbaa[1] + slot * 8 + 4, d.ctx_out[2] >> 32)
        d.mps0 = 8 if speed <= 2 else (64 if speed == 3 else 512)
        # speed ids for the slot context
        let sid = 2 if speed == 1 else (1 if speed == 2 else (3 if speed == 3 else (4 if speed == 4 else 5)))
        self.fill_address(d, sid, route, hub_slot, hub_port)
        let a = self.command(d.ctx_in[2] & 0xFFFFFFFF, d.ctx_in[2] >> 32, 0, (TRB_ADDRESS << 10) | (slot << 24))
        if a[0] != 1:
            fail("address device failed (code " .. to_string(a[0]) .. ")")
        self.devs[slot] = d
        return d
    func fill_address(self, d, sid, route, hub_slot, hub_port):
        let c = d.ctx_in[1]
        for i in range(0, 4096, 8):
            uio.poke64(c + i, 0)
        uio.poke32(c + 4, 3)                                                   # add: slot + EP0
        let s = self.ctx_at(c, 1)
        uio.poke32(s, (route & 0xFFFFF) | (sid << 20) | (1 << 27))
        uio.poke32(s + 4, (d.port << 16))
        if hub_slot > 0 and d.speed <= 2:
            uio.poke32(s + 8, hub_slot | (hub_port << 8))                     # transaction translator of the hub
        let e = self.ctx_at(c, 2)
        uio.poke32(e + 4, (3 << 1) | (4 << 3) | (d.mps0 << 16))
        let rp = d.rings[1].phys()
        uio.poke32(e + 8, (rp & 0xFFFFFFF0) | 1)
        uio.poke32(e + 12, rp >> 32)
        uio.poke32(e + 16, 8)
    # the real max packet size of EP0 (read from the first 8 bytes of the device descriptor) when it differs
    func set_mps0(self, d, mps):
        if mps == d.mps0:
            return nil
        d.mps0 = mps
        let c = d.ctx_in[1]
        uio.poke32(c, 0)
        uio.poke32(c + 4, 2)
        let e = self.ctx_at(c, 2)
        uio.poke32(e + 4, (3 << 1) | (4 << 3) | (mps << 16))
        let r = self.command(d.ctx_in[2] & 0xFFFFFFFF, d.ctx_in[2] >> 32, 0, (TRB_EVALUATE << 10) | (d.slot << 24))
        if r[0] != 1:
            fail("evaluate context failed (code " .. to_string(r[0]) .. ")")
    func wait_ep(self, d, dci):
        let key = d.slot * 32 + dci
        for i in range(6000000):
            self.service()
            if key in self.results:
                let r = self.results[key]
                self.results[key] = nil
                return r
        fail("transfer timed out (slot " .. to_string(d.slot) .. " endpoint " .. to_string(dci) .. ")")
    # a control transfer: the data stage goes through the shared buffer; returns the bytes read (for IN) or nil
    func control(self, d, rtype, req, val, idx, count, out):
        let ring = d.rings[1]
        let inward = (rtype & 0x80) != 0
        let trt = 0 if count == 0 else (3 if inward else 2)
        if out != nil and count > 0:
            uio.mem_put(self.bufva(), out)
        ring.push(rtype | (req << 8) | (val << 16), idx | (count << 16), 8, (TRB_SETUP << 10) | (1 << 6) | (trt << 16))
        if count > 0:
            ring.push(self.bufpa() & 0xFFFFFFFF, self.bufpa() >> 32, count, (TRB_DATA << 10) | ((1 << 16) if inward else 0))
        ring.push(0, 0, 0, (TRB_STATUS << 10) | (1 << 5) | (0 if (inward and count > 0) else (1 << 16)))
        self.results[d.slot * 32 + 1] = nil
        uio.poke32(self.db + 4 * d.slot, 1)
        let r = self.wait_ep(d, 1)
        if r[0] != 1 and r[0] != 13:
            fail("control transfer failed (code " .. to_string(r[0]) .. ", request " .. to_string(req) .. ")")
        if inward and count > 0:
            return uio.mem_get(self.bufva(), count - r[1])
        return nil
    # endpoints: [{ep: number, inp: bool, kind: 2 bulk | 3 interrupt, mps, interval}]; the device must already be addressed and configured (SET_CONFIGURATION)
    func configure(self, d, eps):
        let c = d.ctx_in[1]
        for i in range(0, 4096, 8):
            uio.poke64(c + i, 0)
        let maxdci = 1
        let flags = 1
        for e in eps:
            let dci = e.ep * 2 + (1 if e.inp else 0)
            if dci > maxdci:
                maxdci = dci
            flags = flags | (1 << dci)
            let ring = Ring()
            d.rings[dci] = ring
            d.eps[dci] = true
            let ec = self.ctx_at(c, dci + 1)
            let typ = 0
            if e.kind == 2:
                typ = 6 if e.inp else 2
            else:
                typ = 7 if e.inp else 3
            # interval: the exponent in 125 us units; low / full speed intervals are in ms
            let iv = 0
            if e.kind == 3:
                let n = e.interval
                if n < 1:
                    n = 1
                if d.speed <= 2:
                    let ms = n
                    iv = 3
                    while (1 << (iv - 3)) < ms and iv < 10:
                        iv += 1
                else:
                    iv = n - 1
            uio.poke32(ec, iv << 16)
            uio.poke32(ec + 4, (3 << 1) | (typ << 3) | (e.mps << 16))
            uio.poke32(ec + 8, (ring.phys() & 0xFFFFFFF0) | 1)
            uio.poke32(ec + 12, ring.phys() >> 32)
            uio.poke32(ec + 16, e.mps | (e.mps << 16))
            if e.kind == 3:
                d.intr[dci] = [uio.dma_alloc(4096), e.mps]
        uio.poke32(c + 4, flags)
        # the slot context: copy the output context's, raise the number of entries
        let so = d.ctx_out[1]
        let sc = self.ctx_at(c, 1)
        for i in range(0, self.cs, 4):
            uio.poke32(sc + i, uio.peek32(so + i))
        uio.poke32(sc, (uio.peek32(so) & 0x07FFFFFF) | (maxdci << 27))
        let r = self.command(d.ctx_in[2] & 0xFFFFFFFF, d.ctx_in[2] >> 32, 0, (TRB_CONFIGURE << 10) | (d.slot << 24))
        if r[0] != 1:
            fail("configure endpoint failed (code " .. to_string(r[0]) .. ")")
    func transfer(self, d, dci, len, inward):
        let ring = d.rings[dci]
        ring.push(self.bufpa() & 0xFFFFFFFF, self.bufpa() >> 32, len, (TRB_NORMAL << 10) | (1 << 5))
        self.results[d.slot * 32 + dci] = nil
        uio.poke32(self.db + 4 * d.slot, dci)
        return self.wait_ep(d, dci)
    # bulk IN: up to `want` bytes (a short packet ends it)
    func bulk_in(self, d, ep, want):
        let dci = ep * 2 + 1
        let parts = []
        let got = 0
        while got < want:
            let n = want - got
            if n > CHUNK:
                n = CHUNK
            let r = self.transfer(d, dci, n, true)
            if r[0] != 1 and r[0] != 13:
                fail("bulk in failed (code " .. to_string(r[0]) .. ")")
            let m = n - r[1]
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
        let dci = ep * 2
        let total = len(data)
        let done = 0
        while done < total:
            let n = total - done
            if n > CHUNK:
                n = CHUNK
            let chunk = data if (done == 0 and n == total) else self.slice(data, done, n)
            uio.mem_put(self.bufva(), chunk)
            let r = self.transfer(d, dci, n, false)
            if r[0] != 1 and r[0] != 13:
                fail("bulk out failed (code " .. to_string(r[0]) .. ")")
            done += n
        if total == 0:
            let r = self.transfer(d, dci, 0, false)
    func slice(self, data, off, n):
        let out = typed.u8(n)
        for i in range(n):
            out[i] = data[off + i]
        return out
    # interrupt IN: post one request; intr_poll looks for its report
    func intr_start(self, d, ep):
        let dci = ep * 2 + 1
        let b = d.intr[dci]
        let ring = d.rings[dci]
        ring.push(b[0][2] & 0xFFFFFFFF, b[0][2] >> 32, b[1], (TRB_NORMAL << 10) | (1 << 5))
        self.results[d.slot * 32 + dci] = nil
        uio.poke32(self.db + 4 * d.slot, dci)
    # the report that arrived (a bytes value) and the next request posted, or nil
    func intr_poll(self, d, ep):
        let dci = ep * 2 + 1
        self.service()
        let key = d.slot * 32 + dci
        if not (key in self.results):
            return nil
        let r = self.results[key]
        let b = d.intr[dci]
        let out = nil
        if r[0] == 1 or r[0] == 13:
            out = uio.mem_get(b[0][1], b[1] - r[1])
        self.intr_start(d, ep)
        return out
    func ident(self, d):
        return d.slot
    func sleep_ms(self, ms):
        self.delay(ms)
    # mark the slot as a hub with n ports (the controller then routes the transfers of the devices behind it)
    func set_hub(self, d, n):
        let c = d.ctx_in[1]
        for i in range(0, 4096, 8):
            uio.poke64(c + i, 0)
        uio.poke32(c + 4, 1)
        let so = d.ctx_out[1]
        let sc = self.ctx_at(c, 1)
        for i in range(0, self.cs, 4):
            uio.poke32(sc + i, uio.peek32(so + i))
        uio.poke32(sc, uio.peek32(so) | (1 << 26))
        uio.poke32(sc + 4, (uio.peek32(so + 4) & 0x00FFFFFF) | (n << 24))
        let r = self.command(d.ctx_in[2] & 0xFFFFFFFF, d.ctx_in[2] >> 32, 0, (TRB_CONFIGURE << 10) | (d.slot << 24))
        if r[0] != 1:
            fail("hub configuration failed (code " .. to_string(r[0]) .. ")")
    func close(self, d):
        self.command(0, 0, 0, (TRB_DISABLE_SLOT << 10) | (d.slot << 24))
        self.devs[d.slot] = nil

# every xHCI controller on bus 0
export func probe():
    let found = []
    for bdf in pci.find_class(0x0C0330):
        let h = XHCI(bdf)
        try:
            h.open()
            found.append(h)
        catch e:
            print("[usbd] xhci: " .. e.message)
    return found
