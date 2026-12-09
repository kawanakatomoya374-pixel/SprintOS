# pci: PCI configuration space (mechanism 1: ports 0xCF8 / 0xCFC) and a scan of bus 0. The one copy every driver uses; needs only uio.
import uio

func addr(bdf, off):
    return 0x80000000 | (bdf[0] << 16) | (bdf[1] << 11) | (bdf[2] << 8) | (off & 0xFC)

export func cfg_r32(bdf, off):
    uio.outl(0xCF8, addr(bdf, off))
    return uio.inl(0xCFC)

export func cfg_w32(bdf, off, v):
    uio.outl(0xCF8, addr(bdf, off))
    uio.outl(0xCFC, v)

export func cfg_r8(bdf, off):
    return (cfg_r32(bdf, off) >> ((off & 3) * 8)) & 255

export func cfg_r16(bdf, off):
    return (cfg_r32(bdf, off) >> ((off & 2) * 8)) & 0xFFFF

# every function on bus 0: [{bdf: [bus, device, function], vendor, device, kind}] where kind is the 24-bit class code (class, subclass, programming interface)
export func scan():
    let found = []
    for dev in range(32):
        for fn in range(8):
            let bdf = [0, dev, fn]
            let id = cfg_r32(bdf, 0)
            if id == 0xFFFFFFFF:
                if fn == 0:
                    break
                continue
            found.append({bdf: bdf, vendor: id & 0xFFFF, device: id >> 16, kind: cfg_r32(bdf, 8) >> 8})
            if fn == 0 and (cfg_r8(bdf, 0x0E) & 0x80) == 0:
                break
    return found

# all functions with this vendor and device id
export func find_all(vendor, device):
    let out = []
    for d in scan():
        if d.vendor == vendor and d.device == device:
            out.append(d.bdf)
    return out

# the first one, or nil
export func find(vendor, device):
    let all = find_all(vendor, device)
    return all[0] if len(all) > 0 else nil

# all functions of a class code (0x010601 = SATA controller, AHCI)
export func find_class(class_code):
    let out = []
    for d in scan():
        if d.kind == class_code:
            out.append(d.bdf)
    return out

# turn on bits of the command register (1 = I/O space, 2 = memory space, 4 = bus master)
export func enable(bdf, bits):
    cfg_w32(bdf, 4, (cfg_r32(bdf, 4) & 0xFFFF) | bits)

# the physical address of memory BAR n (64-bit aware), or nil if it is an I/O BAR
export func bar_mem(bdf, n):
    let lo = cfg_r32(bdf, 0x10 + 4 * n)
    if (lo & 1) != 0:
        return nil
    let phys = lo & 0xFFFFFFF0
    if ((lo >> 1) & 3) == 2:
        phys = phys | (cfg_r32(bdf, 0x14 + 4 * n) << 32)
    return phys
