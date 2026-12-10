# virtio: the modern (memory-mapped, VERSION_1) virtio-over-PCI transport: capability discovery, the status handshake and split virtqueues in DMA memory.
# Needs only uio and pci. (virtio-blk still has its own legacy I/O-port transport in uvblk.sp; it can move here when it is rewritten for the modern interface.)
import uio
import pci

func align_up(v, a):
    return (v + a - 1) // a * a

# ---- virtio over PCI (the modern, memory-mapped interface) -----------------------------------------------------------
const ST_ACK = 1
const ST_DRIVER = 2
const ST_DRIVER_OK = 4
const ST_FEATURES_OK = 8

export class Virtio:
    let common = 0
    let features = 0
    let notify = 0
    let notify_mult = 0
    let devcfg = 0                  # the device-specific configuration (capability type 4), 0 when the device has none
    let bdf = nil
    func init(self, bdf):
        self.bdf = bdf
        let caps = {}
        let ptr = pci.cfg_r8(bdf, 0x34) & 0xFC
        let guard = 0
        while ptr != 0 and guard < 48:
            guard += 1
            if pci.cfg_r8(bdf, ptr) == 9:
                let t = pci.cfg_r8(bdf, ptr + 3)
                caps[to_string(t)] = {bar: pci.cfg_r8(bdf, ptr + 4), off: pci.cfg_r32(bdf, ptr + 8), len: pci.cfg_r32(bdf, ptr + 12), mult: pci.cfg_r32(bdf, ptr + 16) if t == 2 else 0}
            ptr = pci.cfg_r8(bdf, ptr + 1) & 0xFC
        if not ("1" in caps) or not ("2" in caps):
            throw error("OSError", "virtio: capabilities missing")
        pci.cfg_w32(bdf, 4, (pci.cfg_r32(bdf, 4) & 0xFFFF) | 6)       # memory space + bus master
        let bars = {}
        func bar_va(c):
            let k = to_string(c.bar)
            let need = c.off + c.len
            if k in bars:
                if bars[k][1] >= need:
                    return bars[k][0]
            let lo = pci.cfg_r32(bdf, 0x10 + 4 * c.bar)
            let phys = lo & 0xFFFFFFF0
            if ((lo >> 1) & 3) == 2:
                phys = phys | (pci.cfg_r32(bdf, 0x14 + 4 * c.bar) << 32)
            let size = align_up(need, 4096)
            bars[k] = [uio.mmio_map(phys, size), size]
            return bars[k][0]
        self.common = bar_va(caps["1"]) + caps["1"].off
        self.notify = bar_va(caps["2"]) + caps["2"].off
        self.notify_mult = caps["2"].mult
        if "4" in caps:
            self.devcfg = bar_va(caps["4"]) + caps["4"].off
    func status(self):
        return uio.peek8(self.common + 20)
    func set_status(self, v):
        uio.poke8(self.common + 20, v)
    func add_status(self, v):
        self.set_status(self.status() | v)
    func reset(self):
        self.set_status(0)
        for i in range(1000):
            if self.status() == 0:
                break
    # reset, acknowledge, announce a driver, negotiate: true when the device accepts
    # `want`: the optional device feature bits (the low 32) the driver can use; self.features holds those the device offered and we accepted
    func begin(self, want = 0):
        self.reset()
        self.add_status(ST_ACK)
        self.add_status(ST_DRIVER)
        return self.negotiate(want)
    # the queues are set up: the device may run
    func ready(self):
        self.add_status(ST_DRIVER_OK)
    # VERSION_1 plus the wanted optional features (the low 32 bits) the device offers; self.features holds the ones taken
    func negotiate(self, want = 0):
        uio.poke32(self.common + 0, 0)
        self.features = uio.peek32(self.common + 4) & want
        uio.poke32(self.common + 0, 1)
        let hi = uio.peek32(self.common + 4)
        if (hi & 1) == 0:
            return false
        uio.poke32(self.common + 8, 0)
        uio.poke32(self.common + 12, self.features)
        uio.poke32(self.common + 8, 1)
        uio.poke32(self.common + 12, 1)
        self.add_status(ST_FEATURES_OK)
        return (self.status() & ST_FEATURES_OK) != 0

export class Queue:
    let dev = nil
    let index = 0
    let size = 0
    let blk = nil         # DMA block: rings in the first page, request / response buffers in the second
    let avail = 0
    let used = 0
    let last_used = 0
    let avail_idx = 0
    let notify_addr = 0
    func init(self, dev, index, want):
        self.dev = dev
        self.index = index
        let c = dev.common
        uio.poke16(c + 22, index)
        let max = uio.peek16(c + 24)
        if max == 0:
            throw error("OSError", "virtio: queue " .. to_string(index) .. " is not there")
        self.size = max if max < want else want
        uio.poke16(c + 24, self.size)
        self.blk = uio.dma_alloc(8192)
        let base = self.blk[1]
        let phys = self.blk[2]
        self.avail = base + 16 * self.size
        uio.poke16(self.avail, 1)           # VRING_AVAIL_F_NO_INTERRUPT: the drivers poll the used ring; an interrupt nobody serves would wake another driver on a shared line
        self.used = base + align_up(16 * self.size + 6 + 2 * self.size, 4)
        uio.poke64(c + 32, phys)
        uio.poke64(c + 40, phys + 16 * self.size)
        uio.poke64(c + 48, phys + align_up(16 * self.size + 6 + 2 * self.size, 4))
        uio.poke16(c + 28, 1)
        self.notify_addr = dev.notify + uio.peek16(c + 30) * dev.notify_mult
    func req_va(self):
        return self.blk[1] + 4096
    func resp_va(self):
        return self.blk[1] + 4096 + 2048
    # requests posted with post() are all answered (the device answers in order)
    func wait_idle(self):
        for i in range(2000000):
            if uio.peek16(self.used + 2) == self.avail_idx:
                self.last_used = self.avail_idx
                return true
        return false
    # a request that does not wait: descriptors 2*slot and 2*slot+1 (slot 1.., slot 0 is for submit); the caller keeps the memory of the request and the answer until wait_idle
    func post(self, slot, req_len, resp_len, req_phys, resp_phys):
        let base = self.blk[1] + 32 * slot
        uio.poke64(base, req_phys)
        uio.poke32(base + 8, req_len)
        uio.poke16(base + 12, 1)               # NEXT
        uio.poke16(base + 14, 2 * slot + 1)
        uio.poke64(base + 16, resp_phys)
        uio.poke32(base + 24, resp_len)
        uio.poke16(base + 28, 2)               # WRITE
        uio.poke16(base + 30, 0)
        uio.poke16(self.avail + 4 + 2 * (self.avail_idx % self.size), 2 * slot)
        self.avail_idx = (self.avail_idx + 1) & 0xFFFF
        uio.poke16(self.avail + 2, self.avail_idx)
        uio.poke16(self.notify_addr, self.index)
    # submit the request already written at req_va (req_len bytes) and, when resp_len > 0, wait for the device to fill resp_va
    func submit(self, req_len, resp_len, req_phys = 0, resp_phys = 0):
        self.wait_idle()
        let base = self.blk[1]
        let rphys = req_phys if req_phys != 0 else self.blk[2] + 4096                 # (a request or a reply too big for the queue's own two buffers sits in memory of the caller's)
        let respphys = resp_phys if resp_phys != 0 else self.blk[2] + 4096 + 2048
        uio.poke64(base, rphys)
        uio.poke32(base + 8, req_len)
        if resp_len > 0:
            uio.poke16(base + 12, 1)               # NEXT
            uio.poke16(base + 14, 1)
            uio.poke64(base + 16, respphys)
            uio.poke32(base + 24, resp_len)
            uio.poke16(base + 28, 2)               # WRITE
            uio.poke16(base + 30, 0)
        else:
            uio.poke16(base + 12, 0)
            uio.poke16(base + 14, 0)
        uio.poke16(self.avail + 4 + 2 * (self.avail_idx % self.size), 0)
        self.avail_idx = (self.avail_idx + 1) & 0xFFFF
        uio.poke16(self.avail + 2, self.avail_idx)
        uio.poke16(self.notify_addr, self.index)
        for i in range(2000000):
            if uio.peek16(self.used + 2) != self.last_used:
                self.last_used = (self.last_used + 1) & 0xFFFF
                return true
        return false

