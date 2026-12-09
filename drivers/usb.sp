# usb: the USB core on top of a host controller driver (xhci.sp, later ehci / ohci / uhci with the same contract): enumeration (reset, address, descriptors,
# configuration), and the class drivers: HID boot keyboard and mouse, mass storage (bulk-only transport with SCSI). Needs only uio (through the host driver).
#
# A host controller object offers: port_count, port_connected, port_reset(i) -> speed class | nil, attach(port, speed, route, hub_slot, hub_port) -> dev,
# control(dev, rtype, req, val, idx, len, out) -> bytes | nil, configure(dev, endpoints), bulk_in(dev, ep, n), bulk_out(dev, ep, bytes),
# intr_start(dev, ep), intr_poll(dev, ep) -> bytes | nil, set_mps0(dev, mps).
import typed
import str

const SPEED_NAMES = {1: "low (USB 1.0, 1.5 Mbit/s)", 2: "full (USB 1.1, 12 Mbit/s)", 3: "high (USB 2.0, 480 Mbit/s)", 4: "super (USB 3.0, 5 Gbit/s)", 5: "super+ (USB 3.1 Gen 2, 10 Gbit/s)", 6: "super+ x2 (USB 3.2 Gen 2x2, 20 Gbit/s)"}

export func speed_name(s):
    return SPEED_NAMES[s] if s in SPEED_NAMES else "unknown"

func u16(b, o):
    return b[o] | (b[o + 1] << 8)

func u32(b, o):
    return b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24)

func be32(b, o):
    return (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]

func le_bytes(v, n):
    let b = typed.u8(n)
    for i in range(n):
        b[i] = (v >> (8 * i)) & 255
    return b

# ---- HID boot protocol ----
export class Keyboard:
    let hc = nil
    let dev = nil
    let ep = 0
    let prev = []
    let mods = 0
    func init(self, hc, dev, ep):
        self.hc = hc
        self.dev = dev
        self.ep = ep
        self.prev = [0, 0, 0, 0, 0, 0]
        self.mods = 0
    func start(self):
        self.hc.intr_start(self.dev, self.ep)
    # events since the last call: [["key", usage, down], ["mods", bits]]
    func poll(self):
        let r = self.hc.intr_poll(self.dev, self.ep)
        if r == nil or len(r) < 8:
            return []
        let out = []
        if r[0] != self.mods:
            self.mods = r[0]
            out.append(["mods", r[0]])
        let now = [r[2], r[3], r[4], r[5], r[6], r[7]]
        for k in now:
            if k > 3 and not self.prev.contains(k):
                out.append(["key", k, true])
        for k in self.prev:
            if k > 3 and not now.contains(k):
                out.append(["key", k, false])
        self.prev = now
        return out

export class Mouse:
    let hc = nil
    let dev = nil
    let ep = 0
    let buttons = 0
    func init(self, hc, dev, ep):
        self.hc = hc
        self.dev = dev
        self.ep = ep
        self.buttons = 0
    func start(self):
        self.hc.intr_start(self.dev, self.ep)
    func sgn(self, v):
        return v - 256 if v > 127 else v
    # [["rel", dx, dy, wheel, buttons]]
    func poll(self):
        let r = self.hc.intr_poll(self.dev, self.ep)
        if r == nil or len(r) < 3:
            return []
        self.buttons = r[0] & 7
        return [["rel", self.sgn(r[1]), self.sgn(r[2]), self.sgn(r[3]) if len(r) > 3 else 0, self.buttons]]

# ---- mass storage: bulk-only transport, SCSI transparent command set ----
export class Storage:
    let hc = nil
    let dev = nil
    let ep_in = 0
    let ep_out = 0
    let tag = 1
    let blocks = 0
    let bsize = 512
    let vendor = ""
    func init(self, hc, dev, ep_in, ep_out):
        self.hc = hc
        self.dev = dev
        self.ep_in = ep_in
        self.ep_out = ep_out
        self.tag = 1
    # one SCSI command: cdb (a list), expected bytes in (0 for none), data out (nil for none); returns the data read
    func command(self, cdb, want, out):
        let cbw = typed.u8(31)
        let sig = 0x43425355
        for i in range(4):
            cbw[i] = (sig >> (8 * i)) & 255
            cbw[4 + i] = (self.tag >> (8 * i)) & 255
        let n = want if out == nil else len(out)
        for i in range(4):
            cbw[8 + i] = (n >> (8 * i)) & 255
        cbw[12] = 0x80 if (out == nil and want > 0) else 0
        cbw[13] = 0
        cbw[14] = len(cdb)
        for i in range(len(cdb)):
            cbw[15 + i] = cdb[i]
        self.tag += 1
        self.hc.bulk_out(self.dev, self.ep_out, cbw)
        let data = nil
        if out != nil and len(out) > 0:
            self.hc.bulk_out(self.dev, self.ep_out, out)
        elif want > 0:
            data = self.hc.bulk_in(self.dev, self.ep_in, want)
        let csw = self.hc.bulk_in(self.dev, self.ep_in, 13)
        if len(csw) < 13 or u32(csw, 0) != 0x53425355:
            throw error("IOError", "usb storage: bad status wrapper")
        if csw[12] != 0:
            throw error("IOError", "usb storage: command " .. to_string(cdb[0]) .. " failed (status " .. to_string(csw[12]) .. ")")
        return data
    func open(self):
        let inq = self.command([0x12, 0, 0, 0, 36, 0], 36, nil)
        self.vendor = str.from_bytes(self.slice(inq, 8, 24)).trim()
        for i in range(10):
            try:
                self.command([0, 0, 0, 0, 0, 0], 0, nil)       # TEST UNIT READY
                break
            catch e:
                if i == 9:
                    throw e
        let cap = self.command([0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0], 8, nil)
        self.blocks = be32(cap, 0) + 1
        self.bsize = be32(cap, 4)
    func slice(self, d, off, n):
        let o = typed.u8(n)
        for i in range(n):
            o[i] = d[off + i]
        return o
    func read(self, lba, count):
        let c = [0x28, 0, (lba >> 24) & 255, (lba >> 16) & 255, (lba >> 8) & 255, lba & 255, 0, (count >> 8) & 255, count & 255, 0]
        return self.command(c, count * self.bsize, nil)
    func write(self, lba, data):
        let count = len(data) // self.bsize
        let c = [0x2A, 0, (lba >> 24) & 255, (lba >> 16) & 255, (lba >> 8) & 255, lba & 255, 0, (count >> 8) & 255, count & 255, 0]
        self.command(c, 0, data)

# ---- enumeration ----
export class Device:
    let dev = nil
    let port = 0
    let speed = 0
    let vendor = 0
    let product = 0
    let dclass = 0
    let usb_bcd = 0
    let name = ""
    let drivers = []             # class driver objects (Keyboard, Mouse, Storage)
    let kinds = []
    func init(self, dev, port, speed):
        self.dev = dev
        self.port = port
        self.speed = speed
        self.drivers = []
        self.kinds = []

export class Bus:
    let hc = nil
    let devices = []
    func init(self, hc):
        self.hc = hc
        self.devices = []
    func get_desc(self, dev, typ, idx, n):
        return self.hc.control(dev, 0x80, 6, (typ << 8) | idx, 0, n, nil)
    func string_of(self, dev, idx):
        if idx == 0:
            return ""
        try:
            let b = self.hc.control(dev, 0x80, 6, (3 << 8) | idx, 0x0409, 64, nil)
            let o = typed.u8((b[0] - 2) // 2)
            for i in range(len(o)):
                o[i] = b[2 + 2 * i] if b[3 + 2 * i] == 0 else 63
            return str.from_bytes(o)
        catch e:
            return ""
    # reset every connected port, address and configure what answers
    func scan(self):
        for p in range(self.hc.port_count()):
            if self.hc.port_connected(p):
                try:
                    let sp = self.hc.port_reset(p)
                    if sp != nil:
                        self.enumerate(p, sp, 0, 0, 0, 0)
                catch e:
                    print("[usbd] port " .. to_string(p + 1) .. ": " .. e.message)
        return self.devices
    func enumerate(self, port, speed, route, hub_id, hub_port, depth):
        let dev = self.hc.attach(port + 1, speed, route, hub_id, hub_port)
        let d8 = self.get_desc(dev, 1, 0, 8)
        let mps = d8[7]
        if speed >= 4:
            mps = 1 << mps
        self.hc.set_mps0(dev, mps)
        let dd = self.get_desc(dev, 1, 0, 18)
        let d = Device(dev, port, speed)
        d.usb_bcd = u16(dd, 2)
        d.dclass = dd[4]
        d.vendor = u16(dd, 8)
        d.product = u16(dd, 10)
        d.name = (self.string_of(dev, dd[15]) .. " " .. self.string_of(dev, dd[14])).trim()
        let c9 = self.get_desc(dev, 2, 0, 9)
        let total = u16(c9, 2)
        let cfg = self.get_desc(dev, 2, 0, total)
        let conf_value = cfg[5]
        # walk the descriptors: interfaces and their endpoints
        let ifaces = []
        let cur = nil
        let off = 9
        while off + 2 <= len(cfg) and cfg[off] > 0:
            let l = cfg[off]
            let t = cfg[off + 1]
            if t == 4:
                cur = {num: cfg[off + 2], alt: cfg[off + 3], cls: cfg[off + 5], sub: cfg[off + 6], proto: cfg[off + 7], eps: []}
                if cur.alt == 0:
                    ifaces.append(cur)
            elif t == 5 and cur != nil and cur.alt == 0:
                cur.eps.append({addr: cfg[off + 2], attr: cfg[off + 3], mps: u16(cfg, off + 4) & 0x7FF, interval: cfg[off + 6]})
            off += l
        self.hc.control(dev, 0x00, 9, conf_value, 0, 0, nil)           # SET_CONFIGURATION
        let eplist = []
        let todo = []
        for itf in ifaces:
            if itf.cls == 3 and itf.sub == 1 and (itf.proto == 1 or itf.proto == 2):
                for e in itf.eps:
                    if (e.attr & 3) == 3 and (e.addr & 0x80) != 0:
                        eplist.append({ep: e.addr & 15, inp: true, kind: 3, mps: e.mps, interval: e.interval})
                        todo.append(["hid", itf, e.addr & 15])
                        break
            elif itf.cls == 8 and itf.sub == 6 and itf.proto == 0x50:
                let bi = 0
                let bo = 0
                let mi = 0
                let mo = 0
                for e in itf.eps:
                    if (e.attr & 3) == 2:
                        if (e.addr & 0x80) != 0:
                            bi = e.addr & 15
                            mi = e.mps
                        else:
                            bo = e.addr & 15
                            mo = e.mps
                if bi > 0 and bo > 0:
                    eplist.append({ep: bi, inp: true, kind: 2, mps: mi, interval: 0})
                    eplist.append({ep: bo, inp: false, kind: 2, mps: mo, interval: 0})
                    todo.append(["storage", itf, bi, bo])
        if len(eplist) > 0:
            self.hc.configure(dev, eplist)
        for t in todo:
            let itf = t[1]
            if t[0] == "hid":
                self.hc.control(dev, 0x21, 0x0B, 0, itf.num, 0, nil)      # SET_PROTOCOL: boot
                self.hc.control(dev, 0x21, 0x0A, 0, itf.num, 0, nil)      # SET_IDLE: only on change
                if itf.proto == 1:
                    let k = Keyboard(self.hc, dev, t[2])
                    k.start()
                    d.drivers.append(k)
                    d.kinds.append("keyboard")
                else:
                    let m = Mouse(self.hc, dev, t[2])
                    m.start()
                    d.drivers.append(m)
                    d.kinds.append("mouse")
            elif t[0] == "storage":
                let s = Storage(self.hc, dev, t[2], t[3])
                try:
                    s.open()
                    d.drivers.append(s)
                    d.kinds.append("storage")
                catch e:
                    print("[usbd] storage: " .. e.message)
        self.devices.append(d)
        if dd[4] == 9:
            d.kinds.append("hub")
            try:
                self.scan_hub(d, route, depth)
            catch e:
                print("[usbd] hub: " .. e.message)
        return d
    # a hub: power its ports, reset the ones with a device and enumerate what answers
    func scan_hub(self, d, route, depth):
        let dev = d.dev
        let hd = self.hc.control(dev, 0xA0, 6, (0x2A00 if d.speed >= 4 else 0x2900), 0, 12, nil)
        let n = hd[2]
        let delay = hd[5] * 2
        self.hc.set_hub(dev, n)
        if d.speed >= 4:
            self.hc.control(dev, 0x20, 12, depth, 0, 0, nil)           # SET_HUB_DEPTH
        for p in range(1, n + 1):
            self.hc.control(dev, 0x23, 3, 8, p, 0, nil)                # SET_FEATURE PORT_POWER
        self.hc.sleep_ms(delay + 100)
        for p in range(1, n + 1):
            let st = self.hc.control(dev, 0xA3, 0, 0, p, 4, nil)
            if (st[0] & 1) == 0:
                continue
            self.hc.control(dev, 0x23, 3, 4, p, 0, nil)                # SET_FEATURE PORT_RESET
            let ok = false
            for k in range(50):
                self.hc.sleep_ms(20)
                st = self.hc.control(dev, 0xA3, 0, 0, p, 4, nil)
                if (st[2] & 0x10) != 0:                                # C_PORT_RESET
                    ok = true
                    break
            self.hc.control(dev, 0x23, 1, 20, p, 0, nil)               # CLEAR_FEATURE C_PORT_RESET
            self.hc.control(dev, 0x23, 1, 16, p, 0, nil)               # C_PORT_CONNECTION
            if not ok or (st[0] & 2) == 0:
                continue
            let speed = 3 if (st[1] & 4) != 0 else (1 if (st[1] & 2) != 0 else 2)
            if d.speed >= 4:
                speed = d.speed
            self.hc.sleep_ms(20)
            try:
                self.enumerate(d.port, speed, route | (p << (4 * depth)), self.hc.ident(dev), p, depth + 1)
            catch e:
                print("[usbd] hub port " .. to_string(p) .. ": " .. e.message)

# ---- HID usage to PC scancode (set 1) ----
# usages 4..0x1D are the letters a..z, 0x1E..0x27 the digits 1..9, 0; the table gives the scancode of each usage from 4 to 0x52
const SCAN = [0x1E, 0x30, 0x2E, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32, 0x31, 0x18, 0x19, 0x10, 0x13, 0x1F, 0x14, 0x16, 0x2F, 0x11, 0x2D, 0x15, 0x2C,
              0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x1C, 0x01, 0x0E, 0x0F, 0x39, 0x0C, 0x0D, 0x1A, 0x1B, 0x2B, 0x2B, 0x27, 0x28, 0x29, 0x33, 0x34, 0x35, 0x3A,
              0x3B, 0x3C, 0x3D, 0x3E, 0x3F, 0x40, 0x41, 0x42, 0x43, 0x44, 0x57, 0x58, 0x37, 0x46, 0x45, 0x52, 0x47, 0x49, 0x53, 0x4F, 0x51, 0x4D, 0x4B, 0x50, 0x48]
const EXT_USAGES = [0x46, 0x48, 0x49, 0x4A, 0x4B, 0x4C, 0x4D, 0x4E, 0x4F, 0x50, 0x51, 0x52]

# [scancode, extended] of a HID keyboard usage, or nil
export func usage_scan(u):
    if u < 4 or u > 0x52:
        return nil
    return [SCAN[u - 4], EXT_USAGES.contains(u)]

# the modifier byte of a boot keyboard report: bit -> [scancode, extended]
export const MOD_SCAN = [[0x1D, false], [0x2A, false], [0x38, false], [0x5B, true], [0x1D, true], [0x36, false], [0x38, true], [0x5C, true]]
