# ahci: a SATA driver (AHCI 1.x, PCI class 01:06:01) for hard disks and SSDs, written in Sprint on top of uio. One command slot, polled; a request of up to
# 128 blocks is a single READ/WRITE DMA EXT with one PRDT entry, the data DMAed straight into a buffer. A Disk has the same contract as blk.sp describes
# (4096-byte blocks over 512-byte sectors), so SprintFS runs on it. Not yet: interrupts, NCQ (several commands in flight), TRIM, ATAPI (CD/DVD, see the spec).
import uio
import typed
import str
import pci

const BLOCK = 4096
const MAXRUN = 128                 # blocks per request (512 KiB: one PRDT entry, 1024 sectors)

# host (HBA) registers
const H_CAP = 0x00
const H_GHC = 0x04
const H_IS = 0x08
const H_PI = 0x0C
# port registers, from 0x100 + 0x80 * port
const P_CLB = 0x00
const P_CLBU = 0x04
const P_FB = 0x08
const P_FBU = 0x0C
const P_IS = 0x10
const P_IE = 0x14
const P_CMD = 0x18
const P_TFD = 0x20
const P_SIG = 0x24
const P_SSTS = 0x28
const P_SERR = 0x30
const P_SACT = 0x34
const P_CI = 0x38

const CMD_ST = 1
const CMD_FRE = 1 << 4
const CMD_FR = 1 << 14
const CMD_CR = 1 << 15
const TFD_BUSY = 0x80
const TFD_DRQ = 0x08
const TFD_ERR = 0x01
const IS_TFES = 1 << 30

const ATA_IDENTIFY = 0xEC
const ATA_READ_DMA_EXT = 0x25
const ATA_WRITE_DMA_EXT = 0x35
const ATA_FLUSH_EXT = 0xEA

func fail(msg):
    throw error("IOError", "ahci: " .. msg)

# wait until (reg & mask) == want; false on timeout
func wait_reg(addr, mask, want):
    for i in range(2000000):
        if (uio.peek32(addr) & mask) == want:
            return true
    return false

export class Disk:
    let port = 0              # address of this port's registers
    let sectors = 0
    let model = ""
    let blk = nil             # DMA: command list (1 KiB), received-FIS area (256 B), command table (header 128 B + 1 PRDT entry)
    let data = nil            # DMA: the data buffer
    func init(self, port, blk, data):
        self.port = port
        self.blk = blk
        self.data = data
    func blocks(self):
        return self.sectors // 8
    func block_size(self):
        return BLOCK
    # one command through slot 0: `cmd` is the ATA command, lba / count in sectors, `bytes` of data at self.data (0 for none), write = the device reads it
    func command(self, cmd, lba, count, bytes, write):
        let p = self.port
        let ct = self.blk[1] + 2048
        let ctp = self.blk[2] + 2048
        for i in range(0, 144, 8):
            uio.poke64(ct + i, 0)
        # command FIS: register host-to-device
        uio.poke8(ct + 0, 0x27)
        uio.poke8(ct + 1, 0x80)
        uio.poke8(ct + 2, cmd)
        uio.poke8(ct + 4, lba & 255)
        uio.poke8(ct + 5, (lba >> 8) & 255)
        uio.poke8(ct + 6, (lba >> 16) & 255)
        uio.poke8(ct + 7, 0x40)                         # LBA mode
        uio.poke8(ct + 8, (lba >> 24) & 255)
        uio.poke8(ct + 9, (lba >> 32) & 255)
        uio.poke8(ct + 10, (lba >> 40) & 255)
        uio.poke8(ct + 12, count & 255)
        uio.poke8(ct + 13, (count >> 8) & 255)
        let prdt = 0
        if bytes > 0:
            uio.poke64(ct + 0x80, self.data[2])
            uio.poke32(ct + 0x8C, bytes - 1)
            prdt = 1
        # command header 0 (the command list is at the start of blk)
        let h = self.blk[1]
        uio.poke32(h, 5 | ((1 << 6) if write else 0) | (prdt << 16))
        uio.poke32(h + 4, 0)
        uio.poke64(h + 8, ctp)
        # the device must be idle
        if not wait_reg(p + P_TFD, TFD_BUSY | TFD_DRQ, 0):
            fail("the device stays busy")
        uio.poke32(p + P_IS, 0xFFFFFFFF)
        uio.poke32(p + P_CI, 1)
        if not wait_reg(p + P_CI, 1, 0):
            fail("the command did not finish (command " .. to_string(cmd) .. ")")
        if (uio.peek32(p + P_IS) & IS_TFES) != 0 or (uio.peek32(p + P_TFD) & TFD_ERR) != 0:
            fail("the device reported an error (command " .. to_string(cmd) .. ", task file " .. to_string(uio.peek32(p + P_TFD)) .. ")")
    func read_run(self, n, k):
        if n < 0 or n + k > self.blocks():
            fail("read past the end: block " .. to_string(n))
        if k <= MAXRUN:
            self.command(ATA_READ_DMA_EXT, n * 8, k * 8, k * BLOCK, false)
            return uio.mem_get(self.data[1], k * BLOCK)
        let out = typed.u8(k * BLOCK)
        let done = 0
        while done < k:
            let m = k - done
            if m > MAXRUN:
                m = MAXRUN
            self.command(ATA_READ_DMA_EXT, (n + done) * 8, m * 8, m * BLOCK, false)
            let part = uio.mem_get(self.data[1], m * BLOCK)
            for i in range(len(part)):
                out[done * BLOCK + i] = part[i]
            done += m
        return out
    func read(self, n):
        return self.read_run(n, 1)
    func write(self, n, data):
        if n < 0 or n >= self.blocks():
            fail("write past the end: block " .. to_string(n))
        let d = typed.u8(data) if type(data) == "array" else data
        if len(d) == 0 or len(d) % BLOCK != 0 or len(d) > MAXRUN * BLOCK or n + len(d) // BLOCK > self.blocks():
            fail("write: expected 1.." .. to_string(MAXRUN) .. " whole blocks inside the disk")
        uio.mem_put(self.data[1], d)
        self.command(ATA_WRITE_DMA_EXT, n * 8, len(d) // 512, len(d), true)
    func flush(self):
        self.command(ATA_FLUSH_EXT, 0, 0, 0, false)

# stop a port's command engine (ST and FRE off, then wait for CR and FR to clear)
func stop_port(p):
    uio.poke32(p + P_CMD, uio.peek32(p + P_CMD) & ~CMD_ST)
    if not wait_reg(p + P_CMD, CMD_CR, 0):
        return false
    uio.poke32(p + P_CMD, uio.peek32(p + P_CMD) & ~CMD_FRE)
    return wait_reg(p + P_CMD, CMD_FR, 0)

func open_port(abar, i):
    let p = abar + 0x100 + 0x80 * i
    if (uio.peek32(p + P_SSTS) & 15) != 3:
        return nil                                      # no device, or no link
    if uio.peek32(p + P_SIG) != 0x00000101:
        return nil                                      # not a plain SATA disk (ATAPI is 0xEB140101: a later driver)
    if not stop_port(p):
        return nil
    let blk = uio.dma_alloc(4096)
    for j in range(0, 4096, 8):
        uio.poke64(blk[1] + j, 0)
    let data = uio.dma_alloc(MAXRUN * BLOCK)
    uio.poke32(p + P_CLB, blk[2] & 0xFFFFFFFF)
    uio.poke32(p + P_CLBU, blk[2] >> 32)
    uio.poke32(p + P_FB, (blk[2] + 1024) & 0xFFFFFFFF)
    uio.poke32(p + P_FBU, (blk[2] + 1024) >> 32)
    uio.poke32(p + P_SERR, 0xFFFFFFFF)
    uio.poke32(p + P_IS, 0xFFFFFFFF)
    uio.poke32(p + P_IE, 0)                              # polled
    uio.poke32(p + P_CMD, uio.peek32(p + P_CMD) | CMD_FRE)
    uio.poke32(p + P_CMD, uio.peek32(p + P_CMD) | CMD_ST)
    let d = Disk(p, blk, data)
    # IDENTIFY DEVICE: 256 words
    try:
        d.command(ATA_IDENTIFY, 0, 0, 512, false)
    catch e:
        print("[fsd] ahci port " .. to_string(i) .. ": IDENTIFY failed (" .. e.message .. ")")
        return nil
    let id = uio.mem_get(data[1], 512)
    func w(k):
        return id[2 * k] | (id[2 * k + 1] << 8)
    if (w(83) & (1 << 10)) == 0:
        print("[fsd] ahci port " .. to_string(i) .. ": no 48-bit LBA, skipped")
        return nil
    if (w(106) & (1 << 14)) != 0 and (w(106) & (1 << 15)) == 0 and (w(106) & (1 << 12)) != 0:
        print("[fsd] ahci port " .. to_string(i) .. ": logical sectors are not 512 bytes, skipped")
        return nil
    d.sectors = w(100) | (w(101) << 16) | (w(102) << 32) | (w(103) << 48)
    let chars = typed.u8(40)
    for j in range(20):
        chars[2 * j] = w(27 + j) >> 8
        chars[2 * j + 1] = w(27 + j) & 255
    d.model = str.from_bytes(chars).trim()
    return d

# every SATA disk behind every AHCI controller on bus 0
export func probe():
    let found = []
    for bdf in pci.find_class(0x010601):
        let bar = pci.bar_mem(bdf, 5)
        if bar != nil:
            pci.enable(bdf, 6)                                                  # memory space + bus master
            let abar = uio.mmio_map(bar & 0xFFFFF000, 0x1100)
            uio.poke32(abar + H_GHC, uio.peek32(abar + H_GHC) | (1 << 31))      # AHCI enable
            let pi = uio.peek32(abar + H_PI)
            for i in range(32):
                if (pi & (1 << i)) != 0:
                    let d = open_port(abar, i)
                    if d != nil:
                        print("[fsd] ahci port " .. to_string(i) .. ": " .. d.model .. " (" .. to_string(d.blocks() * 4096 // 1048576) .. " MiB)")
                        found.append(d)
    return found
