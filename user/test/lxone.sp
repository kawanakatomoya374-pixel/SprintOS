# lxone: starts the servers and runs one Linux program from the disk, /bin/<name> where the name is the kernel command line word `prog=<name>` or `guard` (the QEMU tests
# os-guard-test and the like run this as the init program)
import psys as sys
import ipc
import io

let fsd = sys.spawn("fsd")
let netd = sys.spawn("netd")
for i in range(500):
    if ipc.lookup("net") != nil:
        break
    sys.sleep_ms(10)
let lxd = sys.spawn("linuxd")
let srv = nil
for i in range(500):
    srv = ipc.lookup("linux")
    if srv != nil:
        break
    sys.sleep_ms(10)
ipc.send(srv, "verbose")
ipc.recv_from()
let path = "/bin/prog"
ipc.send(srv, "run\t" .. path .. "\t" .. path .. "\tHOME=/root")
while true:
    let m = ipc.recv_from()
    let q = m[1].split("\t")
    if q[0] == "exit":
        print("lxone: " .. path .. " exited with " .. q[2])
        io.flush()
        break
    elif q[0] == "err":
        print("lxone: " .. q[1])
        io.flush()
        break
print("lxone: done")
io.flush()
