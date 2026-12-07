# usbtest: starts the USB server, lists the devices it found, reads the first block of the USB disk and keeps the server running a while so the test can press keys
# (the QEMU test os-usb-test runs this as the init program).
import psys as sys
import ipc
import io
import uio

func say(s):
    print("[usbtest] " .. s)
    io.flush()

let usbd = sys.spawn("usbd")
let pid = nil
for i in range(600):
    pid = ipc.lookup("usb")
    if pid != nil:
        break
    sys.sleep_ms(20)
if pid == nil:
    say("no usbd")
    sys.exit(1)
ipc.send(pid, "list")
let r = ipc.recv().split("\t")
say("devices " .. r[1])
for l in r[2].split("\n"):
    say("dev " .. l)
ipc.send(pid, "read\t0\t0\t8")
let a = ipc.recv().split("\t")
if a[0] == "ok":
    let seg = ipc.shm_open(to_int(a[1]))
    let b = uio.mem_get(seg[0], to_int(a[2]))
    let sum = 0
    for i in range(len(b)):
        sum = (sum + b[i] * (i % 251 + 1)) % 1000003
    let head = ""
    for i in range(16):
        head = head .. to_string(b[i]) .. " "
    say("read " .. to_string(len(b)) .. " bytes: " .. head .. "sum " .. to_string(sum))
else:
    say("read failed: " .. a[1])
sys.sleep_ms(14000)
ipc.send(pid, "quit")
sys.wait(usbd)
say("done")
