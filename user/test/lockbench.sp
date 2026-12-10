# lockbench: starts 4 pagebench workers, times them and prints how often each kernel lock was taken and how long the waiters spun
import psys as sys
import gdev
let t0 = sys.ms()
let ids = []
for i in range(4):
    ids.append(sys.spawn("pagebench"))
for id in ids:
    sys.wait(id)
print("lockbench: 4 x 400 segments of 64 pages took", sys.ms() - t0, "ms")
let names = ["pages", "names", "segments", "ipi", "mailboxes"]
for i in range(5):
    print("lockbench: lock", names[i], "taken", gdev.lock_stat(i, 0), "spins", gdev.lock_stat(i, 1))
