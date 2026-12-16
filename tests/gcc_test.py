#!/usr/bin/env python3
"""GCC 14 on SprintOS: the C-OS app store's GCC pack with the static-PIE driver/cc1/cc1plus/collect2 of tools/linux/build_gcc_pie.sh
(the pack's own ones are fixed-address executables, which the Linux layer cannot load). Compiles and runs a C and a C++ program (pack_run.py, init=lxrun).
usage: gcc_test.py LXRUN_IMG   needs $COS_APPS (the C-OS-APPS checkout) and $GCC_PIE (build_gcc_pie.sh's out folder); without them the test is skipped."""
import os, subprocess, sys
img = sys.argv[1]
apps = os.environ.get("COS_APPS", "/home/user/C-OS-APPS"); pie = os.environ.get("GCC_PIE", "/tmp/gccb/out")
if not os.path.isdir(os.path.join(apps, "apps", "gcc")) or not os.path.isfile(os.path.join(pie, "cc1")):
    print("skipped: no GCC pack (COS_APPS) or no static-PIE GCC (GCC_PIE, tools/linux/build_gcc_pie.sh)"); sys.exit(0)
L = "/usr/libexec/gcc/x86_64-linux-gnu/14/"
files = ",".join("%s/%s:%s" % (pie, n, d) for n, d in (("gcc", "/usr/bin/x86_64-linux-gnu-gcc-14"), ("g++", "/usr/bin/x86_64-linux-gnu-g++-14"), ("cc1", L + "cc1"), ("cc1plus", L + "cc1plus"), ("collect2", L + "collect2")))
import tempfile
d = tempfile.mkdtemp()
open(d + "/h.c", "w").write('#include <stdio.h>\nint main(void){printf("Hello from gcc on SprintOS!\\n");return 7;}\n')
open(d + "/h.cc", "w").write('#include <iostream>\n#include <vector>\nint main(){std::vector<int> v{1,2,3};int s=0;for(int x:v)s+=x;std::cout<<"Hello from g++ on SprintOS! sum="<<s<<std::endl;return 0;}\n')
files += ",%s/h.c:/usr/h.c,%s/h.cc:/usr/h.cc" % (d, d)
env = dict(os.environ, COS_APPS=apps)
r = subprocess.run([sys.executable, "os/tests/pack_run.py", "--img", img, "--packs", "gcc", "--disk-mb", "1024", "--mem", "2048", "--timeout", "600", "--files", files,
                    "--", "/usr/bin/gcc", "/usr/h.c", "-o", "/usr/h", "--", "/usr/h",
                    "--", "/usr/bin/g++", "ENV:CPLUS_INCLUDE_PATH=/usr/include/x86_64-linux-gnu/c++/14", "/usr/h.cc", "-o", "/usr/hpp", "--", "/usr/hpp"], capture_output=True, text=True, env=env, timeout=900)
out = r.stdout
bad = 0
def check(name, ok):
    global bad
    print(("ok   " if ok else "FAIL ") + name)
    if not ok: bad += 1
check("gcc compiles and links a C program", "lxrun: /usr/bin/gcc exited with 0" in out)
check("the C program runs (printf, exit status 7)", "Hello from gcc on SprintOS!" in out and "lxrun: /usr/h exited with 7" in out)
check("g++ compiles and links a C++ program (iostream, vector)", "lxrun: /usr/bin/g++ exited with 0" in out)
check("the C++ program runs", "Hello from g++ on SprintOS! sum=6" in out)
if bad: print(out[-3000:]); sys.exit(1)
print("all GCC checks passed")
