# ac97: an Intel 82801AA AC'97 audio controller (QEMU's `-device AC97`), PCM out: 48000 Hz, 16 bit, stereo, through a buffer descriptor list in DMA memory.
# Needs only uio and pci. The server around it (audiod) does the messages and registers the interrupt.
#
#   let a = AC97()
#   a.open()               -> nil, or a text saying why there is no controller
#   a.irq_line()           the firmware's interrupt line (for ipc.irq_register)
#   a.free_bytes()         how many bytes of PCM can be queued now
#   a.queue(addr, n)       copy up to n bytes from addr (this process's memory) into free buffers, start the DMA if it stopped; returns the bytes taken
#   a.irq()                read and clear the status: true when a buffer has been played (the server then queues more)
#   a.played()             bytes the controller has played so far (to keep a picture in step with the sound)
import uio
import pci

const NAM_RESET = 0x00
const NAM_MASTER = 0x02
const NAM_PCM = 0x18
const NAM_POWER = 0x26
const NABM_PO = 0x10            # PCM out: BDBAR 0x00, CIV 0x04, LVI 0x05, SR 0x06, PICB 0x08, PIV 0x0A, CR 0x0B
const NABM_GLOB_CNT = 0x2C
const NABM_GLOB_STA = 0x30
const ENTRIES = 32
const BUF = 4096                # bytes per buffer: 1024 frames, 21 ms

export class AC97:
    let bdf = nil
    let nam = 0
    let nabm = 0
    let bdl = nil
    let bufs = nil
    let fill = 0                # the next buffer to write
    let queued = 0              # buffers queued and not played yet
    let done_bytes = 0          # bytes of buffers that have been played completely
    let last_civ = 0
    let running = false
    func open(self):
        let found = nil
        for d in pci.scan():
            if found == nil and d.vendor == 0x8086 and d.device == 0x2415:
                found = d
        if found == nil:
            return "no AC'97 controller on the PCI bus"
        self.bdf = found.bdf
        pci.enable(self.bdf, 5)                                       # I/O space + bus master
        self.nam = pci.cfg_r32(self.bdf, 0x10) & 0xFFFC
        self.nabm = pci.cfg_r32(self.bdf, 0x14) & 0xFFFC
        uio.outl(self.nabm + NABM_GLOB_CNT, 2)                        # cold reset released, interrupts for the codec off
        for i in range(100000):
            if (uio.inl(self.nabm + NABM_GLOB_STA) & 0x100) != 0:     # primary codec ready
                break
        uio.outw(self.nam + NAM_RESET, 0)
        for i in range(100000):
            if (uio.inw(self.nam + NAM_POWER) & 0xF) == 0xF:
                break
        uio.outw(self.nam + NAM_MASTER, 0)                            # full volume, unmuted
        uio.outw(self.nam + NAM_PCM, 0x0808)
        self.bdl = uio.dma_alloc(ENTRIES * 8)
        self.bufs = uio.dma_alloc(ENTRIES * BUF)
        for i in range(ENTRIES):
            uio.poke32(self.bdl[1] + 8 * i, self.bufs[2] + BUF * i)
        uio.outb(self.nabm + NABM_PO + 0x0B, 2)                       # reset the PCM out channel
        for i in range(10000):
            if (uio.inb(self.nabm + NABM_PO + 0x0B) & 2) == 0:
                break
        uio.outl(self.nabm + NABM_PO, self.bdl[2])
        return nil
    # volume 0..100 and mute (the codec's attenuators: 6 bits master, 5 bits PCM, 1.5 dB a step)
    func set_volume(self, percent, mute):
        let m = (100 - percent) * 63 // 200
        let q = 0
        uio.outw(self.nam + NAM_MASTER, ((m << 8) | m) | (0x8000 if mute else 0))
        uio.outw(self.nam + NAM_PCM, ((q << 8) | q) | (0x8000 if mute else 0))
    func irq_line(self):
        return pci.cfg_r32(self.bdf, 0x3C) & 255
    func civ(self):
        return uio.inb(self.nabm + NABM_PO + 4)
    func free_bytes(self):
        self.reap()
        return (ENTRIES - 1 - self.queued) * BUF
    # buffers the controller has finished are free again
    func reap(self):
        let c = self.civ()
        while self.last_civ != c and self.queued > 0:
            self.last_civ = (self.last_civ + 1) % ENTRIES
            self.queued -= 1
            self.done_bytes += BUF
    func queue(self, addr, n):
        self.reap()
        let taken = 0
        while taken < n and self.queued < ENTRIES - 1:
            let chunk = BUF if n - taken >= BUF else n - taken
            let dst = self.bufs[1] + BUF * self.fill
            uio.memcpy(dst, addr + taken, chunk)
            if chunk < BUF:
                self.zero(dst + chunk, BUF - chunk)
            uio.poke16(self.bdl[1] + 8 * self.fill + 4, BUF // 2)     # length in samples (16-bit words)
            uio.poke16(self.bdl[1] + 8 * self.fill + 6, 0x8000)       # interrupt when this buffer is done
            self.fill = (self.fill + 1) % ENTRIES
            self.queued += 1
            taken += chunk
        if taken > 0:
            uio.outb(self.nabm + NABM_PO + 5, (self.fill + ENTRIES - 1) % ENTRIES)      # the last valid entry
            let sr = uio.inw(self.nabm + NABM_PO + 6)
            if not self.running or (sr & 1) != 0:                     # not started, or halted after running dry
                if (sr & 1) != 0 and self.running:
                    self.last_civ = self.civ()
                uio.outb(self.nabm + NABM_PO + 0x0B, 0x19)            # run, interrupt on completion, on last entry, on FIFO error
                self.running = true
        return taken
    func zero(self, a, n):
        for i in range(n):
            uio.poke8(a + i, 0)
    # read and clear the PCM out status; true when a buffer was completed
    func irq(self):
        let sr = uio.inw(self.nabm + NABM_PO + 6)
        uio.outw(self.nabm + NABM_PO + 6, sr & 0x1C)
        self.reap()
        return (sr & 0x8) != 0 or (sr & 0x4) != 0
    func played(self):
        self.reap()
        let into = 0
        if self.queued > 0:
            into = BUF - uio.inw(self.nabm + NABM_PO + 8) * 2          # PICB: samples left in the current buffer
            if into < 0 or into > BUF:
                into = 0
        return self.done_bytes + into
