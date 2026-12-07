#!/usr/bin/env python3
"""A Java virtual machine on SprintOS. Builds a SprintFS disk with a jlink'ed OpenJDK runtime (java.base only) and a small class, boots init=jvmtest (fsd, netd, linuxd) and
lets /jre/bin/java run it in interpreter mode. What the JVM does is what Firefox does to the Linux layer: address-space reservations, mprotect, madvise, threads, futexes,
signals, /proc. The test reports how far it gets."""
import os, shutil, subprocess, sys, tempfile, time
IMG = sys.argv[1]
SP = os.environ.get("SPRINT", "build/sprint")
OUT = os.path.join(os.path.dirname(IMG), "shots")
os.makedirs(OUT, exist_ok=True)
fails = []
def check(c, what):
    print(("ok   " if c else "FAIL ") + what, flush=True)
    if not c: fails.append(what)
tmp = tempfile.mkdtemp()
src = os.path.join(tmp, "src"); os.makedirs(src)
open(os.path.join(src, "Hello.java"), "w").write('''public class Hello {
    public static void main(String[] a) throws Exception {
        System.out.println("hello from a JVM on SprintOS");
        long s = 0;
        for (int i = 0; i < 100000; i++) s += i;
        System.out.println("sum=" + s);
        Thread t = new Thread(() -> System.out.println("thread ran"));
        t.start(); t.join();
        System.out.println("cpus=" + Runtime.getRuntime().availableProcessors());
    }
}
''')
open(os.path.join(src, "Stress.java"), "w").write('''import java.util.*;
import java.util.concurrent.*;
import java.nio.file.*;
public class Stress {
    static int depth(int n) { return depth(n + 1) + 1; }
    public static void main(String[] a) throws Exception {
        // garbage collection: churn through more memory than the heap holds
        long keep = 0;
        for (int i = 0; i < 400; i++) { byte[] b = new byte[256 * 1024]; b[i] = 1; keep += b.length; }
        System.out.println("gc ok " + keep);
        // threads that fight for a lock, and a concurrent map
        final int[] counter = {0};
        ConcurrentHashMap<Integer, Integer> map = new ConcurrentHashMap<>();
        Thread[] ts = new Thread[8];
        for (int t = 0; t < ts.length; t++) {
            final int id = t;
            ts[t] = new Thread(() -> { for (int i = 0; i < 2000; i++) { synchronized (counter) { counter[0]++; } map.merge(i % 50, 1, Integer::sum); } });
            ts[t].start();
        }
        for (Thread t : ts) t.join();
        System.out.println("threads ok " + counter[0] + " " + map.size());
        // wait / notify
        final Object lock = new Object();
        final boolean[] flag = {false};
        Thread w = new Thread(() -> { synchronized (lock) { while (!flag[0]) { try { lock.wait(); } catch (InterruptedException e) {} } } });
        w.start();
        Thread.sleep(50);
        synchronized (lock) { flag[0] = true; lock.notifyAll(); }
        w.join();
        System.out.println("wait ok");
        // a null pointer (the JIT turns the check into a SIGSEGV) and a stack overflow (the guard page)
        String s = null;
        int caught = 0;
        for (int i = 0; i < 3000; i++) { try { s.length(); } catch (NullPointerException e) { caught++; } }
        System.out.println("npe ok " + caught);
        try { depth(0); } catch (StackOverflowError e) { System.out.println("stack overflow ok"); }
        // files and time
        Path p = Paths.get("/tmp/jvm-stress.txt");
        Files.writeString(p, "line one\\nline two\\n");
        System.out.println("file ok " + Files.readAllLines(p).size());
        long t0 = System.nanoTime(); Thread.sleep(20); long dt = System.nanoTime() - t0;
        System.out.println("time ok " + (dt >= 15_000_000L));
        System.out.println("stress done");
    }
}
''')
env = dict(os.environ); env.pop("JAVA_TOOL_OPTIONS", None); env.pop("_JAVA_OPTIONS", None)
r = subprocess.run(["javac", "-d", os.path.join(tmp, "classes"), os.path.join(src, "Hello.java"), os.path.join(src, "Stress.java")], capture_output=True, text=True, env=env)
check(r.returncode == 0, "javac compiles the test class")
jre = os.path.join(tmp, "jre")
r = subprocess.run(["jlink", "--add-modules", "java.base", "--output", jre, "--strip-debug", "--no-man-pages", "--no-header-files", "--compress=2"], capture_output=True, text=True, env=env)
check(r.returncode == 0, "jlink builds a java.base runtime")
fsimg = os.path.join(tmp, "fs.img")
def tool(*a):
    return subprocess.run([SP, "run", "--allow-read=" + tmp, "--allow-read=/", "--allow-write=" + tmp, "tools/sprintfs.sp", fsimg] + list(a), capture_output=True, text=True)
tool("mkfs", "100")
made = set()
def mkdirs(guest):
    parent = ""
    for comp in os.path.dirname(guest).strip("/").split("/"):
        if not comp: continue
        parent += "/" + comp
        if parent not in made: made.add(parent); tool("mkdir", parent)
def put(host, guest):
    if guest in made: return
    made.add(guest); mkdirs(guest)
    r = tool("put", os.path.realpath(host), guest)
    if r.returncode != 0: print("put failed:", guest, r.stdout[-200:], r.stderr[-200:])
# the runtime tree
for root, dirs, files in os.walk(jre):
    for f in files:
        h = os.path.join(root, f)
        put(h, "/jre/" + os.path.relpath(h, jre))
# the shared libraries the runtime needs, at the paths the loader looks for them
deps = set()
for root, dirs, files in os.walk(jre):
    for f in files:
        if f.endswith(".so") or f == "java":
            for line in subprocess.run(["ldd", os.path.join(root, f)], capture_output=True, text=True).stdout.splitlines():
                parts = line.split()
                if "=>" in line and len(parts) >= 3 and parts[2].startswith("/"): deps.add(parts[2])
                elif parts and parts[0].startswith("/"): deps.add(parts[0])
for d in sorted(deps):
    put(d, d)
put(os.path.join(tmp, "classes", "Hello.class"), "/jvm/Hello.class")
for f in os.listdir(os.path.join(tmp, "classes")):
    if f.startswith("Stress"): put(os.path.join(tmp, "classes", f), "/jvm/" + f)
ser = os.path.join(OUT, "jvm.log")
if os.path.exists(ser): os.remove(ser)
q = subprocess.Popen(["qemu-system-x86_64", "-m", "1024", "-smp", "2", "-drive", "format=raw,file=" + IMG + ",if=ide,index=0", "-drive", "format=raw,file=" + fsimg + ",if=ide,index=1",
                      "-netdev", "user,id=n0", "-device", "e1000,netdev=n0", "-display", "none", "-no-reboot", "-serial", "file:" + ser], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
limit = float(os.environ.get("JVM_TIMEOUT", "2400"))
t0 = time.time()
while time.time() - t0 < limit and q.poll() is None:
    cur = open(ser, errors="replace").read() if os.path.exists(ser) else ""
    if "jvmtest: done" in cur: break
    time.sleep(2)
q.kill()
L = open(ser, errors="replace").read()
check("jvmtest: java is pid" in L, "linuxd starts /jre/bin/java")
check("hello from a JVM on SprintOS" in L, "the JVM boots and runs main()")
check("sum=4999950000" in L, "the interpreter computes")
check("thread ran" in L, "a Java thread starts and joins")
check("exited with 0 (interpreter)" in L, "the JVM exits cleanly")
check("exited with 0 (c1)" in L, "the JIT run exits cleanly")
for tag, what in (("gc ok", "C1 JIT: garbage collection"), ("threads ok 16000 50", "C1 JIT: 8 threads, a lock, a concurrent map"), ("wait ok", "C1 JIT: wait / notify"), ("npe ok 3000", "C1 JIT: null pointers (SIGSEGV)"),
                  ("stack overflow ok", "C1 JIT: stack overflow (guard page)"), ("file ok 2", "C1 JIT: a file"), ("time ok true", "C1 JIT: nanoTime and sleep"), ("stress done", "C1 JIT: the stress program finishes")):
    check(tag in L, what)
sys.exit(1 if fails else 0)
