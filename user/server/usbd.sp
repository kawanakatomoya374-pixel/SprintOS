# usbd: the USB server. A user process that owns the USB host controllers (os/drivers/xhci.sp, enumeration and class drivers in os/drivers/usb.sp): it finds the
# devices, polls the keyboards and mice and reads the disks.
#
# Protocol (messages, fields separated by TAB):
#   "list"                          -> "ok<TAB>n" followed by n lines "<port> <speed> <vid>:<pid> <kinds> <name>" (one message, lines joined by newlines)
#   "read<TAB>dev<TAB>lba<TAB>n"    n blocks of a storage device, into a shared segment: "ok<TAB>seg<TAB>bytes"
#   "events"                        -> "ok<TAB>text" the input events collected since the last call (key / rel lines)
#   "quit"
import io
import ipc
import psys
import uio
import xhci
import ehci
import uhci
import ohci
import usb

func log(t):
    print("[usbd] " .. t)
    io.flush()

let buses = []
let devices = []
try:
    let hcs = []
    for h in xhci.probe():
        hcs.append(h)
    for h in ehci.probe():
        hcs.append(h)
    for h in uhci.probe():
        hcs.append(h)
    for h in ohci.probe():
        hcs.append(h)
    for h in hcs:
        h.sleep = psys.sleep_ms
        log(h.kind .. " " .. to_string(h.version() >> 8) .. "." .. to_string((h.version() >> 4) & 15) .. ": " .. to_string(h.port_count()) .. " ports")
        let b = usb.Bus(h)
        b.scan()
        buses.append(b)
    for b in buses:
        for d in b.devices:
            devices.append(d)
            log("device: port " .. to_string(d.port + 1) .. ", " .. usb.speed_name(d.speed) .. ", " .. to_string(d.vendor) .. ":" .. to_string(d.product) .. " [" .. d.kinds.join(",") .. "] " .. d.name)
            for k in d.drivers:
                if d.kinds[d.drivers.index_of(k)] == "storage":
                    log("storage: " .. to_string(k.blocks) .. " blocks of " .. to_string(k.bsize) .. " bytes (" .. k.vendor .. ")")

catch e:
    log("start: " .. e.message)
ipc.register("usb")

let events = []
let input_pid = nil
let last_mods = 0
func send_input(lines):
    if input_pid == nil:
        input_pid = ipc.lookup("input")
    if input_pid != nil and len(lines) > 0:
        ipc.send(input_pid, "usb\t" .. lines.join("\n"))

func collect():
    let n = 0
    let lines = []
    for d in devices:
        for i in range(len(d.drivers)):
            if d.kinds[i] == "keyboard" or d.kinds[i] == "mouse":
                for e in d.drivers[i].poll():
                    events.append(e)
                    n += 1
                    if e[0] == "key":
                        log("key " .. to_string(e[1]) .. (" down" if e[2] else " up"))
                        let sc = usb.usage_scan(e[1])
                        if sc != nil:
                            lines.append("scan\t" .. to_string(sc[0]) .. "\t" .. ("1" if sc[1] else "0") .. "\t" .. ("1" if e[2] else "0"))
                    elif e[0] == "mods":
                        for bit in range(8):
                            let was = (last_mods >> bit) & 1
                            let now = (e[1] >> bit) & 1
                            if was != now:
                                let sc = usb.MOD_SCAN[bit]
                                lines.append("scan\t" .. to_string(sc[0]) .. "\t" .. ("1" if sc[1] else "0") .. "\t" .. ("1" if now == 1 else "0"))
                        last_mods = e[1]
                    elif e[0] == "rel":
                        log("mouse " .. to_string(e[1]) .. " " .. to_string(e[2]) .. " " .. to_string(e[3]) .. " buttons " .. to_string(e[4]))
                        lines.append("mouse\t" .. to_string(e[1]) .. "\t" .. to_string(-e[2]) .. "\t" .. to_string(e[4]) .. "\t" .. to_string(-e[3]))
    send_input(lines)
    return n

func storage_of(n):
    let k = 0
    for d in devices:
        for i in range(len(d.drivers)):
            if d.kinds[i] == "storage":
                if k == n:
                    return d.drivers[i]
                k += 1
    return nil

let running = true
while running:
    io.flush()
    let m = ipc.recv_from(false)
    if m == nil:
        if collect() == 0:
            psys.sleep_ms(4 if len(devices) > 0 else 50)
        continue
    let src = m[0]
    let q = m[1].split("\t")
    if q[0] == "list":
        let lines = []
        for d in devices:
            lines.append(to_string(d.port + 1) .. " " .. to_string(d.speed) .. " " .. to_string(d.vendor) .. ":" .. to_string(d.product) .. " " .. d.kinds.join(",") .. " " .. d.name)
        ipc.send(src, "ok\t" .. to_string(len(lines)) .. "\t" .. lines.join("\n"))
    elif q[0] == "read":
        let s = storage_of(to_int(q[1]))
        if s == nil:
            ipc.send(src, "err\tno such device")
        else:
            try:
                let data = s.read(to_int(q[2]), to_int(q[3]))
                let seg = ipc.shm_create(len(data))
                ipc.shm_put(seg[1], 0, data)
                ipc.send(src, "ok\t" .. to_string(seg[0]) .. "\t" .. to_string(len(data)))
            catch e:
                log("read: " .. e.message)
                ipc.send(src, "err\t" .. e.message)
    elif q[0] == "quit":
        ipc.send(src, "ok")
        running = false
log("bye")
