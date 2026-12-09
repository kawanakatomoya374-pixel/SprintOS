# inputd: the keyboard and mouse driver server. A user process (not part of the kernel) that owns the PC's 8042 controller (the kernel opens its
# I/O ports and routes its two interrupts to this process), turns what the devices report into gui events, and sends them to the GUI server.
# Interrupt driven: the process sleeps in ipc.recv_from() until the kernel posts "irq<TAB>1" (keyboard) or "irq<TAB>12" (mouse); it then reads
# what the controller has buffered, acknowledges the interrupt (ipc.irq_ack) and sends the events as one message. Nothing here polls a device.
#
# Protocol: the GUI server sends "sub<TAB>width<TAB>height" (answered "ok<TAB>x<TAB>y"); events then arrive as "in<TAB>" + lines of
# "move<TAB>x<TAB>y" | "down<TAB>x<TAB>y<TAB>button<TAB>mods<TAB>clicks" | "up..." | "wheel..." | "key<TAB>name" | "text<TAB>s", separated by newlines.
# The keyboard and mouse driver itself is os/drivers/ps2.sp (it needs only uio); this file owns the interrupts and the messages around it.
import io
import ipc
import psys
import ps2

# ---- the service --------------------------------------------------------------------------------------------------------------------
func log(t):
    print("[inputd] " .. t)
    io.flush()

let dev = ps2.Input(1024, 768, psys.ms)
let irq_kbd = ipc.irq_register(1, false)
let irq_mouse = ipc.irq_register(12, false)
ipc.register("input")
log("keyboard and mouse ready, interrupts " .. to_string(irq_kbd) .. " and " .. to_string(irq_mouse) .. (", wheel" if dev.has_wheel else ""))
let subscriber = 0
let running = true
while running:
    io.flush()
    let m = ipc.recv_from()
    let src = m[0]
    let q = m[1].split("\t")
    if src == 0:
        let gsi = to_int(q[1])
        let evs = dev.drain()
        ipc.irq_ack(gsi)
        if subscriber != 0 and len(evs) > 0:
            let lines = []
            for e in evs:
                lines.append(ps2.encode(e))
            ipc.send(subscriber, "in\t" .. lines.join("\n"))
    elif q[0] == "usb":                        # events of USB keyboards and mice (usbd): "scan<TAB>code<TAB>ext<TAB>down" and "mouse<TAB>dx<TAB>dy<TAB>buttons<TAB>wheel" lines
        let evs = []
        for l in m[1].slice(4, len(m[1])).split("\n"):
            let f = l.split("\t")
            if f[0] == "scan":
                dev.feed_scan(to_int(f[1]), f[2] == "1", f[3] != "1", evs)
            elif f[0] == "mouse":
                dev.feed_mouse(to_int(f[1]), to_int(f[2]), to_int(f[3]), to_int(f[4]), evs)
        if subscriber != 0 and len(evs) > 0:
            let lines = []
            for e in evs:
                lines.append(ps2.encode(e))
            ipc.send(subscriber, "in\t" .. lines.join("\n"))
    elif q[0] == "sub":
        subscriber = src
        dev.set_size(to_int(q[1]), to_int(q[2]))
        ipc.send(src, "ok\t" .. to_string(dev.mx) .. "\t" .. to_string(dev.my))
    elif q[0] == "speed":                      # pointer speed 1..4 (halves of what the mouse reports), double click time in ms
        dev.speed = to_int(q[1])
        ipc.send(src, "ok")
    elif q[0] == "dbl":
        dev.dbl_ms = to_int(q[1])
        ipc.send(src, "ok")
    elif q[0] == "lock":                       # lock x0 y0 x1 y1 (or "lock off"): keep the pointer inside a rectangle
        dev.lock = nil if q[1] == "off" else [to_int(q[1]), to_int(q[2]), to_int(q[3]), to_int(q[4])]
        if dev.lock != nil:
            dev.clamp_pos()
        ipc.send(src, "ok")
    elif q[0] == "quit":
        ipc.send(src, "ok")
        running = false
log("bye")
