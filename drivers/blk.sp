# blk: the one place that knows which disk drivers exist and what a disk is. A driver is a module with probe() -> [Disk]; a Disk offers
#   model            a text (for logs)
#   blocks()         the size in blocks
#   block_size()     bytes per block (SprintFS uses 4096)
#   read(n)          block n (bytes)            read_run(n, k)  k blocks from block n in one request
#   write(n, data)   one block                  flush()         everything written so far is on the medium
# and raises an error("OSError", ...) instead of returning garbage when a request fails or lies outside the disk.
# New drivers (AHCI, NVMe, USB storage, ATAPI ...) are added to DRIVERS and nothing else changes. They stay in the process that uses them
# (no message round trip per block); a separate "blk" server is for the day a second client needs the same disks.
import ahci
import uata
import uvblk

# fastest first: virtio and AHCI (DMA, one request for a whole run) before the legacy ATA ports (PIO)
export func probe():
    let found = []
    for d in uvblk.probe():
        found.append(d)
    for d in ahci.probe():
        found.append(d)
    for d in uata.probe():
        found.append(d)
    return found
