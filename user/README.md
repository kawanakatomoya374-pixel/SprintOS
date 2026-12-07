# os/user: the programs that run in ring 3

A module is found by its file name alone (`import fsclient`), whatever folder it is in, so a name can be used only once (the build checks).

| folder | what |
|---|---|
| (`../../drivers/`) | the device drivers are not here: they are stand-alone parts that need nothing but `uio` |
| `server/` | processes that own a resource and answer messages: `fsd`, `gpud`, `guid`, `inputd`, `netd`, `linuxd` |
| `lib/` | what a client links to use a server or the kernel: `fsclient`, `guiclient`, `netlink`, `psys`, `uinput`, `urtc` |
| `app/` | programs a person runs: `filemgr`, `gdemo`, `lxrun` |
| `system/` | the first processes: `init`, `boot` |
| `test/` | programs only the QEMU tests start (`init=fstest` and so on), benchmarks, test data |
| (here) | the C part of the user binary: `umain.c`, `udev.c`, `udev.h` |
