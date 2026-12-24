#!/usr/bin/env python3
"""The language server on its own, with stand-ins for Zed and the window, in a scratch project."""
import json, os, queue, socket, subprocess, sys, tempfile, threading, time
here = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
dir = os.path.realpath(tempfile.mkdtemp(dir="/tmp")); main, part = dir + "/main.typ", dir + "/part.typ"
sock = dir + "/s"; bad = 0
def check(name, ok, info=""):
    global bad; bad += not ok; print("ok  " if ok else "FAIL", name, info if not ok else "")
TEXT = """#import "part.typ": shout
#let   name = "World"

= Hello #name <top>

#shout[words] See @fig and an unusual expression.

#figure(rect(), caption: [Box]) <fig>

#set par(justify: true)
#set page(width: 200pt)
#lorem(120) Incomprehensibilities notwithstanding internationalization.
"""
open(main, "w").write(TEXT); open(part, "w").write("#let shout(body) = upper(body)\n")
eng = sys.argv[1] if sys.argv[1:] else here + "/target/release/typst-preview"
p = subprocess.Popen([eng, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=dict(os.environ, TYPST_PREVIEW_SOCKET=sock))
def raw(m):
    b = json.dumps(m).encode(); p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(b) + b); p.stdin.flush()
def note(method, params): raw({"jsonrpc": "2.0", "method": method, "params": params})
inbox = queue.Queue()
def read():
    while True:
        n = 0
        while (l := p.stdout.readline()) not in (b"\r\n", b""): n = int(l.split(b":")[1]) if l.lower().startswith(b"content-length") else n
        if not l: return
        m = json.loads(p.stdout.read(n))
        if m.get("method") == "workspace/configuration": raw({"jsonrpc": "2.0", "id": m["id"], "result": [{"exportPdf": "onSave", "formatterMode": "typstyle", "formatterPrintWidth": 100}]})
        else: inbox.put(m)
threading.Thread(target=read, daemon=True).start()
def take(q, ok, t=10):
    end = time.time() + t
    while time.time() < end:
        try: m = q.get(timeout=0.1)
        except queue.Empty: continue
        if ok(m): return m
    return {}
ids = iter(range(1, 999))
def ask(method, params):
    i = next(ids); raw({"jsonrpc": "2.0", "id": i, "method": method, "params": params}); return take(inbox, lambda m: m.get("id") == i)
def diags(path, ok): return take(inbox, lambda m: m.get("method") == "textDocument/publishDiagnostics" and m["params"]["uri"].endswith(path) and ok(m["params"]["diagnostics"]))
r = ask("initialize", {"workspaceFolders": [{"uri": "file://" + dir, "name": "x"}], "capabilities": {}}); check("starts", "capabilities" in r.get("result", {}))
note("initialized", {}); D = {"uri": "file://" + main}; ver = [1]
note("textDocument/didOpen", {"textDocument": {**D, "languageId": "typst", "version": 1, "text": TEXT}})
def edit(line, col, end, text):
    ver[0] += 1; note("textDocument/didChange", {"textDocument": {**D, "version": ver[0]}, "contentChanges": [{"range": {"start": {"line": line, "character": col}, "end": {"line": line, "character": end}}, "text": text}]})
s = socket.socket(socket.AF_UNIX)
for _ in range(50):
    try: s.connect(sock); break
    except OSError: time.sleep(0.05)
f = s.makefile("rb"); win = queue.Queue()
def read_win():
    while l := f.readline():
        m = json.loads(l); 
        if m["type"] == "page": f.read(m["bytes"])
        win.put(m)
threading.Thread(target=read_win, daemon=True).start()
def send(**m): s.sendall((json.dumps(m) + "\n").encode())
send(type="hello"); send(type="view", width=600, first=0, last=1)
check("draws", take(win, lambda m: m["type"] == "page") != {})
at = lambda needle, off=1: (lambda i: {"line": TEXT[:i].count("\n"), "character": i - TEXT.rfind("\n", 0, i) - 1})(TEXT.index(needle) + off)
r = ask("textDocument/definition", {"textDocument": D, "position": at("#name", 2)}).get("result"); check("definition", bool(r) and r["range"]["start"]["line"] == 1, r)
r = ask("textDocument/definition", {"textDocument": D, "position": at("#shout", 2)}).get("result"); check("definition in another file", bool(r) and r["uri"].endswith("part.typ"), r)
r = ask("textDocument/definition", {"textDocument": D, "position": at("@fig", 2)}).get("result"); check("definition of a label", bool(r) and r["range"]["start"]["line"] == 7, r)
r = ask("textDocument/hover", {"textDocument": D, "position": at("#name", 2)}).get("result"); check("hover", bool(r) and "World" in r["contents"]["value"], r)
r = ask("textDocument/formatting", {"textDocument": D, "options": {"tabSize": 2}}).get("result"); 
def apply(t, e):
    off = lambda q: sum(len(l) + 1 for l in t.split("\n")[:q["line"]]) + q["character"]
    return t[:off(e["range"]["start"])] + e["newText"] + t[off(e["range"]["end"]):]
check("formatting", bool(r) and len(r) == 1 and '\n#let name = "World"\n' in apply(TEXT, r[0]), r)
send(type="search", q="incomprehensibilities"); m = take(win, lambda m: m["type"] == "matches"); check("search", len(m.get("list", [])) == 1, m); 
send(type="search", q="lorem ipsum"); m = take(win, lambda m: m["type"] == "matches"); check("search, two words", len(m.get("list", [])) >= 1, m)
if m.get("list"):
    pg, x, y, w, h = m["list"][0][0]
    send(type="select", word=True, **{"from": {"page": pg, "x": x + 2, "y": y + h / 2}, "to": {}}); r = take(win, lambda m: m["type"] == "selection"); check("select a word", r.get("text") == "Lorem", r.get("text"))
    send(type="select", **{"from": {"page": pg, "x": x + 1, "y": y + h / 2}, "to": {"page": pg, "x": x + w - 1, "y": y + h / 2}}); r = take(win, lambda m: m["type"] == "selection"); check("select a range", r.get("text", "").lower() == "lorem ipsum", r.get("text"))
    send(type="hover", page=pg, x=x + 2, y=y + h / 2); r = take(win, lambda m: m["type"] == "hover"); check("hover highlight", r.get("rect") is not None)
    send(type="click", page=pg, x=x + 2, y=y + h / 2); r = take(inbox, lambda m: m.get("method") == "window/showDocument"); check("click to jump", r != {} and r["params"]["selection"]["start"]["line"] == 11, r)
send(type="search", q="")
edit(5, 0, 0, "#oops ")
r = diags("main.typ", lambda d: d); check("mistake shown at its place", r != {} and r["params"]["diagnostics"][0]["range"]["start"] == {"line": 5, "character": 1}, r)
note("textDocument/didSave", {"textDocument": D}); time.sleep(0.4); check("no PDF while broken", not os.path.exists(dir + "/main.pdf"))
edit(5, 0, 6, ""); check("and cleared", diags("main.typ", lambda d: not d) != {})
note("textDocument/didSave", {"textDocument": D})
for _ in range(50):
    if os.path.exists(dir + "/main.pdf"): break
    time.sleep(0.1)
time.sleep(0.2); check("PDF on save", os.path.exists(dir + "/main.pdf") and open(dir + "/main.pdf", "rb").read(5) == b"%PDF-")
while not win.empty(): win.get()
open(part, "w").write("#let shout(body) = [changed #body]\n"); check("a file changed on disk", take(win, lambda m: m["type"] == "compiled", 4) != {})
open(part, "w").write("#let shout(body) = panic(\"no\")\n"); check("mistake from another file", take(inbox, lambda m: m.get("method") == "textDocument/publishDiagnostics" and m["params"]["diagnostics"], 4) != {})
check("unknown request answered", "error" in ask("textDocument/foldingRange", {"textDocument": D}))
r = ask("shutdown", None); note("exit", None); check("stops", p.wait(timeout=5) == 0)
sys.exit(1 if bad else 0)
