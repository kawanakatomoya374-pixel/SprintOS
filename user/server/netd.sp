# netd: the network card driver server. A user process (not part of the kernel) for Intel E1000 / E1000E (82540EM, 82574L, ...): it maps the card's registers,
# keeps the receive and transmit descriptor rings in DMA memory, and works entirely from interrupts: it sleeps in ipc.recv_from() until the kernel posts
# "irq<TAB>n", reads the card's cause register, takes the received frames off the ring, acknowledges the interrupt and goes back to sleep. Nothing polls the card.
# The PCI interrupt pin is routed to an I/O APIC input by the chipset; which one is found by making the card raise a test interrupt (ICS) and seeing
# where it arrives (the BIOS's interrupt line, and inputs 16-19 as on Q35 machines, are all armed; the one the card's interrupt arrives on is kept).
#
# It answers "mac" and "stats" and, as a self test, sends an ARP request for the QEMU gateway (10.0.2.2) once the first interrupt has shown that
# interrupts work, and logs the reply it receives.
#
# The frame interface for a network stack process (one subscriber, one frame at a time, over a shared segment the stack creates):
#   stack -> netd   "sub<TAB>segment id"   netd maps the segment and answers "ok<TAB>MAC". Bytes 0..2047 of the segment carry a received frame, bytes 2048..4095 a frame to send.
#   netd -> stack   "rx<TAB>length"        a received frame is in the segment; netd sends the next one only after the stack answers
#   stack -> netd   "ack"                  the received frame has been taken (netd keeps up to 64 frames waiting meanwhile, drops the rest)
#   stack -> netd   "tx<TAB>length"        send the frame in the transmit half; netd copies it into the ring and answers "ok"
# The card itself is os/drivers/e1000.sp (it needs only uio and pci); this file is the message loop, the frame hand-over and the interrupt registration around it.
import io
import ipc
import psys
import uio
import e1000

func log(s):
    print("[netd] " .. s)
    io.flush()

func hex2(v):
    let d = "0123456789abcdef"
    return d.slice((v >> 4) & 15, ((v >> 4) & 15) + 1) .. d.slice(v & 15, (v & 15) + 1)

let nic = e1000.E1000()
let mac = nic.mac
let int_count = 0
let arp_reply = false
let sub_pid = 0
let sub_va = 0
let rxq = []
let inflight = false
let inflight_at = 0
let rx_dropped = 0

func cat(parts):
    let out = []
    for p in parts:
        for b in p:
            out.append(b)
    return out

func ip_str(a):
    return to_string(a[0]) .. "." .. to_string(a[1]) .. "." .. to_string(a[2]) .. "." .. to_string(a[3])

# an ARP reply for our request?
func look(va, n):
    if n >= 42 and uio.peek8(va + 12) == 8 and uio.peek8(va + 13) == 6 and uio.peek8(va + 21) == 2:
        let m2 = []
        for i in range(6):
            m2.append(hex2(uio.peek8(va + 22 + i)))
        let ip = []
        for i in range(4):
            ip.append(uio.peek8(va + 28 + i))
        log("ARP reply: " .. ip_str(ip) .. " is at " .. m2.join(":"))
        arp_reply = true

# the frames for the subscribed stack: copied off the ring into rxq, handed over one at a time
func queue_frame(va, n):
    if sub_pid == 0:
        return nil
    if len(rxq) >= 64 or n > 1514:
        rx_dropped += 1
        return nil
    let f = []
    f.reserve(n)
    for i in range(n):
        f.append(uio.peek8(va + i))
    rxq.append(f)

func deliver():
    if sub_pid == 0 or inflight or len(rxq) == 0:
        return nil
    let f = rxq.remove_at(0)
    for i in range(len(f)):
        uio.poke8(sub_va + i, f[i])
    inflight = true
    inflight_at = psys.ms()
    ipc.send(sub_pid, "rx\t" .. to_string(len(f)))

# ---- main ------------------------------------------------------------------------------------------------------------------------
let problem = nic.open()
if problem == nil:
    log("found device 8086:" .. hex2(nic.devid >> 8) .. hex2(nic.devid & 255) .. " at PCI " .. to_string(nic.bdf[1]) .. ":" .. to_string(nic.bdf[2]))
let my_ip = [10, 0, 2, 15]
let gw_ip = [10, 0, 2, 2]
let irq_gsi = -1
if problem != nil:
    log("no network: " .. problem)
else:
    log("MAC " .. mac.map(b => hex2(b)).join(":") .. ", link " .. ("up" if nic.link_up() else "down"))
    let line = nic.irq_line()           # the firmware's interrupt line: the I/O APIC input on an i440fx machine (PIIX3 routes PCI pins to irq 10 / 11)
    for g in [line, 16, 17, 18, 19]:
        try:
            ipc.irq_register(g, true)
        catch e:
            pass
    nic.enable_interrupts()
ipc.register("net")
let running = true
let started = psys.ms()
let arp_sent = false
while running:
    io.flush()
    let m = ipc.recv_from(true, 500 if problem == nil and not arp_sent else (1000 if inflight else 0))
    if m == nil:
        if inflight and psys.ms() - inflight_at > 2000:
            inflight = false                                  # the stack never answered: do not stall for ever
            deliver()
        # (only before the first interrupt shows up: report it rather than wait for ever)
        if irq_gsi < 0 and not arp_sent:
            log("no interrupt arrived from the card (" .. nic.diag() .. ")")
        arp_sent = true
        continue
    let src = m[0]
    let q = m[1].split("\t")
    if src == 0:
        let gsi = to_int(q[1])
        int_count += 1
        let cause = nic.irq_cause()                           # reading clears it
        if irq_gsi < 0:
            irq_gsi = gsi
            log("interrupt works: card input " .. to_string(gsi) .. " (cause " .. to_string(cause) .. ")")
        for f in nic.take_frames():
            look(f[0], f[1])
            queue_frame(f[0], f[1])
        ipc.irq_ack(gsi)
        deliver()
        if not arp_sent and irq_gsi >= 0:
            arp_sent = true
            # who has 10.0.2.2? (QEMU's user-mode network answers for its gateway)
            nic.send_frame(cat([[255, 255, 255, 255, 255, 255], mac, [8, 6, 0, 1, 8, 0, 6, 4, 0, 1], mac, my_ip, [0, 0, 0, 0, 0, 0], gw_ip]))
        continue
    if q[0] == "mac":
        ipc.send(src, "ok\t" .. mac.map(b => hex2(b)).join(":"))
    elif q[0] == "stats":
        ipc.send(src, "ok\t" .. to_string(int_count) .. "\t" .. to_string(nic.rx_frames) .. "\t" .. to_string(nic.tx_frames) .. "\t" .. to_string(rx_dropped))
    elif q[0] == "sub":
        if problem != nil:
            ipc.send(src, "err\t" .. problem)
        else:
            let seg = ipc.shm_open(to_int(q[1]))
            if seg[1] < 4096:
                ipc.send(src, "err\tsegment too small")
            else:
                sub_pid = src
                sub_va = seg[0]
                rxq = []
                inflight = false
                ipc.send(src, "ok\t" .. mac.map(b => hex2(b)).join(":"))
    elif q[0] == "tx" and src == sub_pid:
        let n = to_int(q[1])
        if n == nil or n < 14 or n > 1514:
            ipc.send(src, "err\tbad length")
        else:
            let f = []
            f.reserve(n)
            for i in range(n):
                f.append(uio.peek8(sub_va + 2048 + i))
            nic.send_frame(f)
            ipc.send(src, "ok")
    elif q[0] == "ack" and src == sub_pid:
        inflight = false
        deliver()
    elif q[0] == "unsub" and src == sub_pid:
        sub_pid = 0
        rxq = []
        inflight = false
        ipc.send(src, "ok")
    elif q[0] == "quit":
        ipc.send(src, "ok")
        running = false
log("bye")
