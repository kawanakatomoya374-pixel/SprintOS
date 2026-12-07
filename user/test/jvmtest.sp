# jvmtest: starts the file system server, the network server and the Linux personality server and runs a Java virtual machine (OpenJDK, a jlink'ed java.base runtime
# on the disk) on a small class (the QEMU test os-jvm-test runs this as the init program). The JVM stresses what Firefox stresses: large address-space reservations,
# mprotect, madvise, many threads, futexes, signals (SIGSEGV for null checks and safepoints), /proc and timers.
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
print("jvmtest: linuxd is pid", srv)
io.flush()
ipc.send(srv, "verbose")
ipc.recv_from()
func run(tag, jargs):
    let args = ["java", "-Xshare:off", "-XX:+UseSerialGC", "-XX:-UsePerfData", "-Xss512k", "-XX:ReservedCodeCacheSize=24m", "-XX:+DisableAttachMechanism"]
    for x in jargs:
        args.append(x)
    ipc.send(srv, "run\t/jre/bin/java\t" .. args.join("\x1f") .. "\tPATH=/jre/bin\x1fHOME=/root\x1fJAVA_HOME=/jre")
    while true:
        let m = ipc.recv_from()
        let q = m[1].split("\t")
        if q[0] == "ok":
            print("jvmtest: java is pid " .. q[1] .. " (" .. tag .. ")")
            io.flush()
        elif q[0] == "err":
            print("jvmtest: java: " .. q[1])
            io.flush()
            return -1
        elif q[0] == "exit":
            print("jvmtest: java exited with " .. q[2] .. " (" .. tag .. ")")
            io.flush()
            return to_int(q[2])

run("interpreter", ["-Xint", "-Xmx64m", "-cp", "/jvm", "Hello"])
run("c1", ["-XX:TieredStopAtLevel=1", "-Xmx96m", "-cp", "/jvm", "Stress"])
print("jvmtest: done")
io.flush()
