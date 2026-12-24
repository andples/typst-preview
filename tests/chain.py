#!/usr/bin/env python3
"""The whole chain, with a stand-in for Zed and for the window: chain.py ROOT MAIN.typ [lsp]
With tinymist as the language server, or (lsp) without. Prints what formatting gives, too.
Edits are only in memory."""
import json, os, re, socket, subprocess, sys, tempfile, threading, time, queue
root, main = map(os.path.realpath, sys.argv[1:3])
here = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
sock = os.path.join(tempfile.mkdtemp(dir="/tmp"), "s")
p = subprocess.Popen([here + "/target/release/typst-preview", *(["lsp"] if sys.argv[3:] == ["lsp"] else ["proxy", "lsp"])], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     stderr=subprocess.DEVNULL, env=dict(os.environ, TYPST_PREVIEW_SOCKET=sock))
CONFIG = {"formatterMode": "typstyle", "formatterPrintWidth": 100, "exportPdf": "never"}
def raw(m):
    b = json.dumps(m).encode(); p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(b) + b); p.stdin.flush()
def zed(method, params, id=None):
    m = {"jsonrpc": "2.0", "method": method, "params": params}
    if id is not None: m["id"] = id
    b = json.dumps(m).encode(); p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(b) + b); p.stdin.flush()
to_zed = queue.Queue()
def read_zed():
    while True:
        n = 0
        while (l := p.stdout.readline()) not in (b"\r\n", b""):
            if l.lower().startswith(b"content-length"): n = int(l.split(b":")[1])
        if not l: return
        m = json.loads(p.stdout.read(n))
        if m.get("method") == "workspace/configuration":
            raw({"jsonrpc": "2.0", "id": m["id"], "result": [CONFIG if not i.get("section") or i["section"] == "tinymist" else CONFIG.get(i["section"].removeprefix("tinymist.")) for i in m["params"]["items"]]})
        else: to_zed.put(m)
threading.Thread(target=read_zed, daemon=True).start()
def wait_zed(ok, t=15):
    end = time.time() + t
    while time.time() < end:
        try: m = to_zed.get(timeout=0.2)
        except queue.Empty: continue
        if ok(m): return m
    raise SystemExit("FAIL: Zed never got the message")
uri = "file://" + main
zed("initialize", {"processId": None, "rootUri": "file://" + root, "initializationOptions": CONFIG, "capabilities": {"workspace": {"configuration": True}, "window": {"showDocument": {"support": True}}}}, 1)
r = wait_zed(lambda m: m.get("id") == 1); print("the language server answers:", "capabilities" in r["result"])
zed("initialized", {}); text = open(main).read()
zed("textDocument/didOpen", {"textDocument": {"uri": uri, "languageId": "typst", "version": 1, "text": text}})
s = socket.socket(socket.AF_UNIX); s.connect(sock); f = s.makefile("rb")
got = queue.Queue()
def read_win():
    while l := f.readline():
        m = json.loads(l)
        if m["type"] == "page": m["px"] = f.read(m["bytes"])
        m["t"] = time.perf_counter(); got.put(m)
threading.Thread(target=read_win, daemon=True).start()
def win(**m): s.sendall((json.dumps(m) + "\n").encode())
def wait(kind, t=15, **want):
    end = time.time() + t
    while time.time() < end:
        try: m = got.get(timeout=0.2)
        except queue.Empty: continue
        if m["type"] == kind and all(m[k] == v for k, v in want.items()): return m
    raise SystemExit(f"FAIL: no {kind} {want}")
time.sleep(0.5); zed("textDocument/formatting", {"textDocument": {"uri": uri}, "options": {"tabSize": 2, "insertSpaces": True}}, 2)
import hashlib
def apply(t, es):
    ls = t.split("\n"); off = lambda q: sum(len(l) + 1 for l in ls[:q["line"]]) + len(ls[q["line"]].encode("utf-16-le")[:q["character"] * 2].decode("utf-16-le")) if q["line"] < len(ls) else len(t)
    for e in sorted(es, key=lambda e: -off(e["range"]["start"])): t = t[:off(e["range"]["start"])] + e["newText"] + t[off(e["range"]["end"]):]
    return t
r = wait_zed(lambda m: m.get("id") == 2)
if os.environ.get("FORMATTED"): open(os.environ["FORMATTED"], "w").write(apply(text, r.get("result") or []))
print("formatted:", hashlib.md5(apply(text, r["result"] or []).encode()).hexdigest() if "result" in r else r)
t = time.perf_counter(); win(type="hello"); win(type="theme", bg="#1e1f22", fg="#d6d6d6"); win(type="view", width=1278, first=0, last=1)
n = len(wait("layout")["pages"]); print("pages", n)
m = wait("page", page=0); print("first page %.0f ms, corner colour %s" % ((m["t"] - t) * 1000, tuple(m["px"][2::-1])))
time.sleep(2); have = set([0])
while not got.empty():
    m = got.get(); 
    if m["type"] == "page": have.add(m["page"])
print("pages sent ahead:", len(have), "of", n)
time.sleep(1); print("quiet when idle:", got.empty())
# type into a prose line, one letter at a time
lines = text.split("\n"); i = [i for i, l in enumerate(lines) if len(l) > 80 and re.match(r"[A-Z][a-z]+ [a-z]", l)][8]
col = lines[i].index(" "); ms = []; page = None
for k, c in enumerate(" typed live"):
    a = {"line": i, "character": col + k}; t = time.perf_counter()
    zed("textDocument/didChange", {"textDocument": {"uri": uri, "version": 2 + k}, "contentChanges": [{"range": {"start": a, "end": a}, "text": c}]})
    fo = wait("follow"); page = fo["page"]; win(type="view", width=1278, first=page, last=page)
    m = wait("compiled"); m = wait("page", page=page); ms.append((m["t"] - t) * 1000); time.sleep(0.12)
ms.sort(); print("keystroke to pixels in the window: median %.0f ms, worst %.0f ms (page %d)" % (ms[len(ms)//2], ms[-1], page + 1))
win(type="click", page=page, x=fo["x"] + 1, y=fo["y"] - 2)
m = wait_zed(lambda m: m.get("method") == "window/showDocument"); at = m["params"]["selection"]["start"]
print("click goes back to line", at["line"], "(typed on line %d):" % i, abs(at["line"] - i) <= 1)
zed_id = m["id"]; b = json.dumps({"jsonrpc": "2.0", "id": zed_id, "result": {"success": True}}).encode()
p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(b) + b); p.stdin.flush()
a = {"line": i, "character": 0}
zed("textDocument/didChange", {"textDocument": {"uri": uri, "version": 90}, "contentChanges": [{"range": {"start": a, "end": a}, "text": "#nope() "}]})
print("mistake reported:", wait("error")["errors"][:1])
p.stdin.close(); print("exits with Zed:", p.wait(timeout=10))
