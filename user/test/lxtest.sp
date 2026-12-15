# lxtest: starts the file system server and the Linux personality server and runs the Linux programs found on the disk (the QEMU test os-linux-test runs this as the
# init program). Prints what each program printed (linuxd forwards their output to the serial port) and how it ended.
import psys as sys
import ipc
import io
import sslcore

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
print("lxtest: linuxd is pid", srv)
io.flush()

func run(path, args, env):
    ipc.send(srv, "run\t" .. path .. "\t" .. args.join("\x1f") .. "\t" .. env.join("\x1f"))
    let pid = nil
    while true:
        let m = ipc.recv_from()
        let q = m[1].split("\t")
        if q[0] == "ok":
            pid = to_int(q[1])
        elif q[0] == "err":
            print("lxtest: " .. path .. ": " .. q[1])
            io.flush()
            return -1
        elif q[0] == "exit":
            print("lxtest: " .. path .. " exited with " .. q[2])
            io.flush()
            return to_int(q[2])

ipc.send(srv, "verbose")
ipc.recv_from()
let progs = ["/bin/hello", "/bin/files", "/bin/proc", "/bin/hello_dyn", "/bin/glibc", "/bin/dl", "/bin/threads", "/bin/threads_glibc", "/bin/socks", "/bin/signals", "/bin/signals_glibc", "/bin/procfs", "/bin/shm", "/bin/timerfd", "/bin/pty", "/bin/ptimer", "/bin/seqpacket", "/bin/memstress", "/bin/compat", "/bin/nettest"]

for p in progs:
    run(p, [p, "one", "two words"], ["HOME=/root", "LANG=C"])
# C-OS programs (ELF, int $0x80) through sp-cosrun: the compatibility layer is an ordinary ring 3 program
run("/bin/sp-cosrun", ["sp-cosrun", "/bin/hello.c-os", "x"], ["HOME=/root"])
run("/bin/sp-cosrun", ["sp-cosrun", "/bin/ctest.c-os"], ["HOME=/root"])
run("/bin/sp-cosrun", ["sp-cosrun", "/bin/advtest.c-os"], ["HOME=/root"])
run("/bin/sp-cosrun", ["sp-cosrun", "/bin/dtneeded.c-os"], ["HOME=/root"])
run("/bin/sp-cosrun", ["sp-cosrun", "/bin/guitest.c-os"], ["HOME=/root", "GUITEST_AUTO=1"])
run("/bin/sp-cosrun", ["sp-cosrun", "/bin/systest.c-os"], ["HOME=/root"])
# real programs from the host's distribution (dash, coreutils, sed ...): a shell script with pipes and subshells
run("/usr/bin/dash", ["dash", "/lx/script.sh"], ["PATH=/usr/bin", "HOME=/root"])
# a program on a pseudo terminal, the way a terminal window runs one: dash -i, typed at through the master. The echo of what is typed also comes back, so the
# commands are chosen to print something their own text does not contain.
func pty_text(h):
    return sslcore.to_text(sslcore.unhex(h))

# collects what the terminal prints until `marker` appears (or `ms` pass); returns [found, everything so far]
func pty_wait(acc, marker, ms):
    let t0 = sys.ms()
    while not acc.contains(marker) and sys.ms() - t0 < ms:
        let m = ipc.recv_from(true, 200)
        if m != nil:
            let q = m[1].split("\t")
            if q[0] == "pty_out":
                acc = acc .. pty_text(q[2])
    return [acc.contains(marker), acc]

func pty_send(n, text):
    ipc.send(srv, "ptyin\t" .. to_string(n) .. "\t" .. sslcore.hex(sslcore.from_str(text)))

func pty_session():
    ipc.send(srv, "ptyrun\t24\t80\t/\t/usr/bin/dash\tdash\x1f-i\tPATH=/usr/bin\x1fHOME=/root\x1fTERM=xterm-256color\x1fPS1=ptyprompt$ ")
    let n = -1
    let pid = -1
    while true:
        let m = ipc.recv_from()
        let q = m[1].split("\t")
        if q[0] == "ok":
            n = to_int(q[1])
            pid = to_int(q[2])
            break
        if q[0] == "err":
            print("pty-session: ptyrun failed: " .. q[1])
            return nil
    let r = pty_wait("", "ptyprompt$ ", 20000)
    print("pty-session: prompt " .. to_string(r[0]))
    pty_send(n, "stty size\n")
    r = pty_wait(r[1], "24 80", 20000)
    print("pty-session: stty size 24 80 " .. to_string(r[0]))
    pty_send(n, "echo $((6*7))-pty\n")
    r = pty_wait(r[1], "42-pty", 20000)
    print("pty-session: arithmetic " .. to_string(r[0]))
    ipc.send(srv, "ptysize\t" .. to_string(n) .. "\t40\t100")
    pty_send(n, "stty size\n")
    r = pty_wait(r[1], "40 100", 20000)
    print("pty-session: resized 40 100 " .. to_string(r[0]))
    pty_send(n, "exit\n")
    let hup = false
    let exited = false
    let t0 = sys.ms()
    while not (hup and exited) and sys.ms() - t0 < 20000:
        let m = ipc.recv_from(true, 200)
        if m != nil:
            let q = m[1].split("\t")
            if q[0] == "pty_hup":
                hup = true
            elif q[0] == "exit":
                exited = true
    print("pty-session: exited " .. to_string(exited) .. " hangup " .. to_string(hup))
    print("pty-session: transcript " .. r[1].replace("\r", "\\r").replace("\n", "\\n"))
    ipc.send(srv, "ptyclose\t" .. to_string(n))
    io.flush()
pty_session()
if ipc.lookup("fs") != nil:
    run("/usr/bin/lua", ["lua", "-e", "print('lua', 6 * 7, _VERSION)"], ["HOME=/root"])
    run("/usr/bin/luajit", ["luajit", "-e", "local s = 0 for i = 1, 10000000 do s = s + i end print('luajit', s)"], ["HOME=/root"])
print("lxtest: missing program:", run("/bin/nothere", ["x"], []))
print("lxtest: done")
io.flush()
ipc.send(srv, "quit")
sys.wait(lxd)
ipc.send(ipc.lookup("net"), "quit")
sys.wait(netd)
ipc.send(fsd, "quit")
sys.wait(fsd)
