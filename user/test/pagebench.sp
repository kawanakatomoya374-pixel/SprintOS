# pagebench: workers that allocate and free many pages (shared-memory segments are made of physical pages): the page allocator's lock is what they share
import psys as sys
import ipc
let n = 0
let t0 = sys.ms()
while n < 400:
    let seg = ipc.shm_create(256 * 1024)       # 64 pages
    ipc.shm_close(seg[0])
    n += 1
