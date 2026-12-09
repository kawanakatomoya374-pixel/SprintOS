# e1000: an Intel E1000 / E1000E (8254x, 82574, 82579 ...) network card driver: descriptor rings in DMA memory, frames in and out, interrupt control.
# Needs only uio and pci (it knows nothing about SprintOS: the server around it, netd, does the messages and registers the interrupt).
#
#   let nic = E1000()
#   nic.open()                -> nil, or a text saying why there is no card;  then nic.mac (6 byte values), nic.devid, nic.bdf
#   nic.send_frame(bytes)     queue one frame (an array of byte values, 14..1514) for transmission
#   nic.take_frames()         the frames received since the last call: [[address of the bytes, length]] (valid until the next call)
#   nic.irq_line()            the firmware's interrupt line (the I/O APIC input on an i440fx machine)
#   nic.enable_interrupts()   unmask the causes the driver serves and raise a test link-status interrupt
#   nic.irq_cause()           read (and so clear) the interrupt cause;  nic.link_up();  nic.diag() a text of the registers for a "no interrupt" report
import uio
import pci

const DEVICES = [0x1000, 0x1001, 0x1004, 0x1008, 0x100E, 0x100F, 0x1010, 0x1011, 0x1026, 0x1027, 0x1028, 0x10D3, 0x10F5, 0x153A, 0x1502]

const CTRL = 0x0000
const STATUS = 0x0008
const ICR = 0x00C0
const ICS = 0x00C8
const IMS = 0x00D0
const IMC = 0x00D8
const RCTL = 0x0100
const TCTL = 0x0400
const TIPG = 0x0410
const RDBAL = 0x2800
const RDBAH = 0x2804
const RDLEN = 0x2808
const RDH = 0x2810
const RDT = 0x2818
const TDBAL = 0x3800
const TDBAH = 0x3804
const TDLEN = 0x3808
const TDH = 0x3810
const TDT = 0x3818
const RAL0 = 0x5400
const RAH0 = 0x5404
const MTA = 0x5200

const INT_TXDW = 0x01
const INT_LSC = 0x04
const INT_RXDMT0 = 0x10
const INT_RXO = 0x40
const INT_RXT0 = 0x80

const RX_COUNT = 32
const TX_COUNT = 8
const BUF = 2048

export class E1000:
    let regs = 0
    let bdf = nil
    let devid = 0
    let mac = nil
    let rx_blk = nil
    let tx_blk = nil
    let rx_cur = 0
    let tx_cur = 0
    let rx_frames = 0
    let tx_frames = 0
    func init(self):
        self.mac = [0, 0, 0, 0, 0, 0]
    func rd(self, r):
        return uio.peek32(self.regs + r)
    func wr(self, r, v):
        uio.poke32(self.regs + r, v)
    func open(self):
        let found = nil
        for d in pci.scan():
            if found == nil and d.vendor == 0x8086 and DEVICES.contains(d.device):
                found = d
        if found == nil:
            return "no E1000 / E1000E on the PCI bus"
        self.bdf = found.bdf
        self.devid = found.device
        pci.enable(self.bdf, 7)                                  # I/O + memory space + bus master
        self.regs = uio.mmio_map(pci.bar_mem(self.bdf, 0), 0x20000)
        self.wr(IMC, 0xFFFFFFFF)
        self.wr(CTRL, self.rd(CTRL) | (1 << 26))                 # reset
        for i in range(100000):
            if (self.rd(CTRL) & (1 << 26)) == 0:
                break
        self.wr(IMC, 0xFFFFFFFF)
        self.rd(ICR)
        self.wr(CTRL, (self.rd(CTRL) | 0x40 | 0x20) & ~((1 << 3) | (1 << 31)))   # set link up, auto speed; no LRST / PHY reset
        let lo = self.rd(RAL0)
        let hi = self.rd(RAH0)
        for i in range(4):
            self.mac[i] = (lo >> (8 * i)) & 255
        self.mac[4] = hi & 255
        self.mac[5] = (hi >> 8) & 255
        for i in range(128):
            self.wr(MTA + 4 * i, 0)
        # receive ring
        self.rx_blk = uio.dma_alloc(RX_COUNT * 16 + RX_COUNT * BUF)
        let bufs = self.rx_blk[2] + RX_COUNT * 16
        for i in range(RX_COUNT):
            uio.poke64(self.rx_blk[1] + 16 * i, bufs + BUF * i)
            uio.poke64(self.rx_blk[1] + 16 * i + 8, 0)
        self.wr(RDBAL, self.rx_blk[2] & 0xFFFFFFFF)
        self.wr(RDBAH, self.rx_blk[2] >> 32)
        self.wr(RDLEN, RX_COUNT * 16)
        self.wr(RDH, 0)
        self.wr(RDT, RX_COUNT - 1)
        self.wr(RCTL, (1 << 1) | (1 << 15) | (1 << 26))          # enable, accept broadcast, strip the CRC, 2048-byte buffers
        # transmit ring
        self.tx_blk = uio.dma_alloc(TX_COUNT * 16 + TX_COUNT * BUF)
        self.wr(TDBAL, self.tx_blk[2] & 0xFFFFFFFF)
        self.wr(TDBAH, self.tx_blk[2] >> 32)
        self.wr(TDLEN, TX_COUNT * 16)
        self.wr(TDH, 0)
        self.wr(TDT, 0)
        self.wr(TIPG, 0x0060200A)
        self.wr(TCTL, (1 << 1) | (1 << 3) | (0x10 << 4) | (0x40 << 12))
        return nil
    func link_up(self):
        return (self.rd(STATUS) & 2) != 0
    func irq_line(self):
        return pci.cfg_r32(self.bdf, 0x3C) & 255
    func enable_interrupts(self):
        self.wr(IMS, INT_RXT0 | INT_RXDMT0 | INT_RXO | INT_LSC | INT_TXDW)
        self.wr(ICS, INT_LSC)                                     # a test interrupt: see where it arrives
    func irq_cause(self):
        return self.rd(ICR)                                       # reading clears it
    func diag(self):
        return "ICR " .. to_string(self.rd(ICR)) .. ", IMS " .. to_string(self.rd(IMS)) .. ", PCI command " .. to_string(pci.cfg_r32(self.bdf, 4) & 0xFFFF) .. ", interrupt line/pin " .. to_string(pci.cfg_r32(self.bdf, 0x3C) & 0xFFFF)
    # queue one frame (an array of byte values, up to 1514) for transmission
    func send_frame(self, data):
        let slot = self.tx_cur
        let base = self.tx_blk[1] + 16 * slot
        if self.tx_frames >= TX_COUNT:                            # the descriptor must have been used up (descriptor done) before it is reused
            for spin in range(200000):
                if (uio.peek8(base + 12) & 1) != 0:
                    break
        let buf = self.tx_blk[1] + TX_COUNT * 16 + BUF * slot
        for i in range(len(data)):
            uio.poke8(buf + i, data[i])
        uio.poke64(base, self.tx_blk[2] + TX_COUNT * 16 + BUF * slot)
        uio.poke16(base + 8, len(data))
        uio.poke8(base + 10, 0)
        uio.poke8(base + 11, 0x0B)                                # EOP | IFCS | RS
        uio.poke8(base + 12, 0)
        self.tx_cur = (self.tx_cur + 1) % TX_COUNT
        self.wr(TDT, self.tx_cur)
        self.tx_frames += 1
        return true
    # the frames the card has received since the last call, taken off the ring: [address of the bytes, length] (valid until the next call)
    func take_frames(self):
        let out = []
        while true:
            let d = self.rx_blk[1] + 16 * self.rx_cur
            let st = uio.peek8(d + 12)
            if (st & 1) == 0:
                break
            let n = uio.peek16(d + 8)
            if (st & 2) != 0 and n > 0:
                out.append([self.rx_blk[1] + RX_COUNT * 16 + BUF * self.rx_cur, n])
            let done = self.rx_cur
            self.rx_cur = (self.rx_cur + 1) % RX_COUNT
            uio.poke8(d + 12, 0)
            self.wr(RDT, done)
            self.rx_frames += 1
        return out
