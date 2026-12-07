"""Firefox in the desktop's Linux display window (a manual test, about 10 minutes: needs a disk with the cosbrowser and firefox packs, /etc/xstart.sh = docs/xstart-firefox.sh.example, /usr/bin/sp-xinput and /etc/sprintos.json {"debug": true, "autostart": "Linux display"}). It waits for the first paint, moves the pointer to the address bar through QEMU's mouse, clicks and types."""
import subprocess,socket,time,os,re,sys
IMG="/home/user/Sprint/build/os/sprintos.img"; DISK="/home/user/wk/ff7.img"
ser="/home/user/wk/ffgui.log"; mon="/home/user/wk/ffgui.sock"
for f in (ser,mon):
    if os.path.exists(f): os.remove(f)
q=subprocess.Popen(["qemu-system-x86_64","-m","3000","-smp","4","-drive","format=raw,file="+IMG+",if=ide,index=0","-drive","format=raw,file="+DISK+",if=none,id=d1,cache=unsafe","-device","virtio-blk-pci,drive=d1","-vga","none","-device","virtio-vga","-display","none","-no-reboot","-serial","file:"+ser,"-monitor","unix:"+mon+",server,nowait"],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
time.sleep(2); s=socket.socket(socket.AF_UNIX); s.connect(mon)
def c(x,t=0.3): s.send((x+"\n").encode()); time.sleep(t)
def log(): return open(ser,errors="replace").read()
def shot(n):
    p="/home/user/wk/ffgui_%s.ppm"%n
    if os.path.exists(p): os.remove(p)
    c("screendump "+p,2.5)
    d=open(p,"rb").read(); parts=d.split(b"\n",3); w,h=map(int,parts[1].split()); return w,h,parts[3]
def light(px,w,h):
    n=0
    for i in range(0,len(px)-2,3*37):
        if px[i]>200 and px[i+1]>200 and px[i+2]>200: n+=1
    return n/(len(px)/(3*37))
t0=time.time()
while "Linux display 6" not in log() and time.time()-t0<900: time.sleep(5)
print("display found after",int(time.time()-t0),flush=True)
painted=False
while time.time()-t0<3300:
    time.sleep(60)
    w,h,px=shot("poll")
    fr=light(px,w,h)
    print("t=%d light=%.2f"%(time.time()-t0,fr),flush=True)
    if fr>0.35: painted=True; break
if not painted: print("never painted"); q.kill(); sys.exit(1)
time.sleep(20)
os.system("cp /home/user/wk/ffgui_poll.ppm /home/user/wk/ffgui_painted.ppm")
def xptr():
    m=re.findall(r"X pointer (-?\d+),(-?\d+)",log())
    return (int(m[-1][0]),int(m[-1][1])) if m else None
tx,ty=300,54
for it in range(30):
    c("mouse_move 4 4",0.2) if xptr() is None else None
    p=xptr()
    if p is None: continue
    dx,dy=tx-p[0],ty-p[1]
    print("pointer",p,"delta",dx,dy,flush=True)
    if abs(dx)<=4 and abs(dy)<=4: break
    c("mouse_move %d %d"%(max(-60,min(60,dx*2)),max(-60,min(60,dy*2))),0.6)
c("mouse_button 1",0.15); c("mouse_button 0",1.0)
for k in ("s","p","r","i","n","t"): c("sendkey "+k,0.5)
time.sleep(30)
shot("typed")
print("pointer final",xptr(),flush=True)
q.kill()
