#!/usr/bin/env python3
"""Lock screen and AI Chat on the desktop image (usage: ai_lock_test.py build/os/sprintos.img).

Each scenario boots the image in QEMU (no display) with a small second disk (virtio-blk) that holds /etc/sprintos.json (and a saved conversation),
types on the keyboard through the QEMU monitor and reads the serial log.  The "online" AI engine talks to a mock OpenAI-compatible server run here.

  lock:  lock at start -> a wrong password is refused, the right one unlocks, and after the idle minutes the screen locks by itself
  chat:  a saved long conversation is opened, the memory (256 characters) is in the system prompt, the conversation is compacted before the
         question is sent (a note request first, then memory message + the last three messages), the answer is saved to /etc/ai.history"""
import hashlib, http.server, json, os, socket, subprocess, sys, threading, time

IMG = sys.argv[1]
OUT = os.path.join(os.path.dirname(IMG), "shots")
os.makedirs(OUT, exist_ok=True)
SP = os.environ.get("SPRINT", "build/sprint")
fails = []
def check(cond, what):
    print(("ok   " if cond else "FAIL ") + what)
    if not cond:
        fails.append(what)

def sprintfs(img, *a):
    return subprocess.run([SP, "run", "--allow-read=" + OUT, "--allow-write=" + OUT, "tools/sprintfs.sp", img] + list(a), capture_output=True, text=True).stdout

def make_disk(name, files):
    stage = os.path.join(OUT, name + ".stage")
    os.makedirs(os.path.join(stage, "etc"), exist_ok=True)
    for path, text in files.items():
        open(os.path.join(stage, path.lstrip("/")), "w").write(text)
    img = os.path.join(OUT, name + ".img")
    sprintfs(img, "mkfs", "16")
    sprintfs(img, "putdir", os.path.join(stage, "etc"), "/etc")
    return img

class Qemu:
    def __init__(self, name, disk):
        self.ser = os.path.join(OUT, name + ".log")
        self.mon = os.path.join(OUT, name + ".sock")
        for f in (self.ser, self.mon):
            if os.path.exists(f):
                os.remove(f)
        self.p = subprocess.Popen(["qemu-system-x86_64", "-m", "512", "-smp", "2", "-drive", "format=raw,file=" + IMG, "-drive", "file=" + disk + ",format=raw,if=none,id=d1",
                                   "-device", "virtio-blk-pci,drive=d1", "-display", "none", "-no-reboot", "-serial", "file:" + self.ser, "-monitor", "unix:" + self.mon + ",server,nowait"],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(100):
            if os.path.exists(self.mon):
                break
            time.sleep(0.1)
        self.s = socket.socket(socket.AF_UNIX)
        self.s.connect(self.mon)
        time.sleep(0.5)
    def log(self):
        return open(self.ser, errors="replace").read()
    def wait(self, text, secs, count=1):
        for _ in range(int(secs * 5)):
            if self.log().count(text) >= count:
                return True
            time.sleep(0.2)
        return self.log().count(text) >= count
    def keys(self, *ks):
        for k in ks:
            self.s.send(("sendkey %s\n" % k).encode())
            time.sleep(0.25)
    def close(self):
        self.p.kill()
        self.p.wait()

# ---- the lock screen ----
pw_hash = hashlib.sha256(b"sprintos-lock:pw").hexdigest()
disk = make_disk("lock", {"/etc/sprintos.json": json.dumps({"lock_hash": pw_hash, "lock_boot": True, "lock_idle": 1})})
q = Qemu("lock", disk)
try:
    check(q.wait("[guid] screen locked", 60), "lock: the screen is locked at start (password set, lock at start)")
    q.keys("x", "ret")
    check(q.wait("[guid] screen unlock failed", 10) and "[guid] screen unlocked" not in q.log(), "lock: a wrong password is refused")
    q.keys("p", "w", "ret")
    check(q.wait("[guid] screen unlocked", 10), "lock: the right password unlocks")
    check(q.wait("[guid] screen locked", 100, count=2), "lock: the screen locks by itself after the idle minute")
finally:
    q.close()

# ---- the AI chat ----
requests = []
class Mock(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        requests.append((self.headers.get("Authorization"), body))
        out = json.dumps({"choices": [{"message": {"role": "assistant", "content": "MEMO: the user has a dog called Kinako" if len(requests) == 1 else "Mock answer"}}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
srv = http.server.HTTPServer(("0.0.0.0", 0), Mock)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

filler = "word " * 420
msgs = []
for i in range(3):
    msgs.append({"role": "user", "content": "Question %d: my dog is Kinako %s" % (i, filler)})
    msgs.append({"role": "assistant", "content": "Answer %d: %s" % (i, filler)})
cfg = {"autostart": "AI Chat", "ai_engine": "api", "ai_base": "http://10.0.2.2:%d/v1" % port, "ai_key": "testkey", "ai_model": "m", "ai_memory": "My name is Taro.",
       "aihist": 7, "aitest": "next question"}
disk = make_disk("chat", {"/etc/sprintos.json": json.dumps(cfg), "/etc/ai.history": json.dumps({"chats": [{"id": 7, "title": "long chat", "msgs": msgs}]})})
q = Qemu("chat", disk)
try:
    for _ in range(150):
        if len(requests) >= 2 and "[guid] AI history saved" in q.log():
            break
        time.sleep(0.2)
    check(len(requests) >= 2, "chat: the long conversation is compacted first (a note request, then the question): %d requests" % len(requests))
    if len(requests) >= 2:
        auth, first = requests[0]
        second = requests[1][1]
        check(auth == "Bearer testkey", "chat: the API key is sent as a Bearer token")
        check(len(first["messages"]) == 2 and "[New excerpt]" in first["messages"][1]["content"] and "Kinako" in first["messages"][1]["content"], "compaction: the note request holds the digest of the old messages")
        check(first["messages"][0]["role"] == "system" and "My name is Taro." in first["messages"][0]["content"], "memory: the 256-character memory is in the system prompt")
        mm = second["messages"]
        check(len(mm) == 6 and mm[1]["content"].startswith("[Memory of the earlier conversation]") and "Kinako" in mm[1]["content"] and "MEMO: the user has a dog" in mm[1]["content"],
              "compaction: memory message (note + digest of what was said), %d messages in all" % len(mm))
        check(mm[-1]["content"] == "next question" and mm[-2]["role"] == "assistant", "compaction: the last three messages and the new question are kept")
        check(sum(len(m["content"]) for m in mm) < 0.6 * sum(len(m["content"]) for m in msgs), "compaction: the request is smaller than 60 percent of the original (the last three messages stay whole)")
    check("[guid] AI history saved: 1 chats" in q.log(), "history: the answer is saved to /etc/ai.history")
finally:
    q.close()
    srv.shutdown()
saved = sprintfs(os.path.join(OUT, "chat.img"), "cat", "/etc/ai.history")
try:
    chats = json.loads(saved)["chats"]
    check(len(chats) == 1 and chats[0]["id"] == 7 and chats[0]["msgs"][-1]["content"] == "Mock answer" and chats[0]["msgs"][0]["content"].startswith("[Memory of"),
          "history: the saved conversation holds the memory message and the answer")
except Exception as e:
    check(False, "history: /etc/ai.history can be read back (%s)" % e)

if fails:
    print("FAILED:", fails)
    sys.exit(1)
print("all lock screen and AI chat checks passed")
