#!/usr/bin/env python3
"""References, renaming, suggestions, the source map and real-colour pictures, in a scratch project."""
import json, os, queue, shutil, socket, struct, subprocess, sys, tempfile, threading, time, zlib
here = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
eng = sys.argv[1] if sys.argv[1:] else here + "/target/release/typst-preview"
dir = os.path.realpath(tempfile.mkdtemp(dir="/tmp")); bad = 0
def check(name, ok, info=""):
    global bad; bad += not ok; print("ok  " if ok else "FAIL", name, "" if ok else info)
def png(path, colour):  # 8x8, one colour
    row = b"\0" + bytes(colour) * 8; chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    open(path, "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 8, 8, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(row * 8)) + chunk(b"IEND", b""))
png(dir + "/photo.png", (200, 40, 10)); png(dir + "/plot.png", (255, 255, 255))
F = {"main.typ": """#import "part.typ": shout, wide
#let total = 3
#let show-it(total) = [#total]
#set page(width: 300pt, height: 300pt, margin: 20pt)
#set heading(numbering: "1")
#outline()
= First <sec:one>
Uses @sec:one, @smith2020 and #total.
#let twice = total + total
$ total $ #show-it(5) #shout[x] #wide(size: 2)
#pagebreak()
= Second
#image("photo.png", width: 100pt)
#image("plot.png", width: 100pt)
#rotate(45deg, image("photo.png", width: 40pt))
Again @sec:one and #cite(<smith2020>).

#include "chapter.typ"
#bibliography("refs.bib")
""", "part.typ": "#let shout(body) = upper(body)\n#let wide(size: 1) = [#size]\n", "chapter.typ": "= Third\nSee @sec:one in the chapter.\n",
    "refs.bib": "@article{smith2020,\n  title = {On smith2020},\n  author = {Smith, A.},\n  journal = {J},\n  year = {2020}\n}\n"}
for k, v in F.items(): open(f"{dir}/{k}", "w").write(v)
p = subprocess.Popen([eng, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=dict(os.environ, TYPST_PREVIEW_SOCKET=dir + "/s"))
def raw(m): b = json.dumps(m).encode(); p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(b) + b); p.stdin.flush()
def note(method, params): raw({"jsonrpc": "2.0", "method": method, "params": params})
inbox, win = queue.Queue(), queue.Queue()
def read():
    while True:
        n = 0
        while (l := p.stdout.readline()) not in (b"\r\n", b""): n = int(l.split(b":")[1]) if l.lower().startswith(b"content-length") else n
        if not l: return
        inbox.put(json.loads(p.stdout.read(n)))
threading.Thread(target=read, daemon=True).start()
def take(q, ok, t=10):
    end = time.time() + t
    while time.time() < end:
        try: m = q.get(timeout=0.1)
        except queue.Empty: continue
        if ok(m): return m
    return {}
n = [0]
def ask(method, **params): n[0] += 1; i = n[0]; raw({"jsonrpc": "2.0", "id": i, "method": method, "params": params}); return take(inbox, lambda m: m.get("id") == i)
T = F["main.typ"]; D = {"uri": f"file://{dir}/main.typ"}
at = lambda s, off=0, t=T: (lambda i: {"line": t[:i].count("\n"), "character": i - t.rfind("\n", 0, i) - 1})(t.index(s) + off)
try:
    r = ask("initialize", workspaceFolders=[{"uri": "file://" + dir, "name": "x"}], capabilities={}); note("initialized", {})
    note("textDocument/didOpen", {"textDocument": {**D, "languageId": "typst", "version": 1, "text": T}})
    s = socket.socket(socket.AF_UNIX); s.connect(dir + "/s"); f = s.makefile("rb")
    def rd():
        while l := f.readline():
            m = json.loads(l); m["px"] = f.read(m["bytes"]) if m["type"] == "page" else b""; win.put(m)
    threading.Thread(target=rd, daemon=True).start()
    for m in ({"type": "hello"}, {"type": "theme", "bg": "#101010", "fg": "#e0e0e0"}, {"type": "view", "width": 600, "first": 0, "last": 5}): s.sendall((json.dumps(m) + "\n").encode())
    pages = {}; m = {}
    while m.get("type") != "map":
        m = take(win, lambda m: m["type"] in ("page", "map", "error"))
        if m.get("type") == "page": pages[m["page"]] = m
        if m.get("type") in ("error", None): print(m); break
    check("headings", [h[:3] for h in m["headings"]][-3:] == [[1, "First", 0], [1, "Second", 1], [1, "Third", 1]] or [h[1] for h in m["headings"]][-4:-1] == ["First", "Second", "Third"], m["headings"])
    M = m["files"][dir + "/main.typ"]; first = [e for e in M if e[0] == 6]
    check("a heading's place is in the text, not the contents", first and first[0][3] > 45, M)
    check("the map is in order", M == sorted(M, key=lambda e: e[:2]) and [e[2] for e in M] == sorted(e[2] for e in M), M); check("included files too", dir + "/chapter.typ" in m["files"])
    P = pages[1]; W, px = P["width"], P["px"]; seen = {}
    for i in range(0, len(px), 4): c = px[i:i + 3][::-1]; seen[c] = seen.get(c, 0) + 1
    check("a photo keeps its colours", seen.get(bytes((200, 40, 10)), 0) >= 200 * 198, sorted(seen.items(), key=lambda x: -x[1])[:5])
    turned = pages[2]["px"]; check("a turned one too", sum(turned[i:i + 3] == bytes((10, 40, 200)) for i in range(0, len(turned), 4)) > 80 * 80 * 0.9)
    check("a plot's white paper doesn't", seen.get(bytes((255, 255, 255)), 0) == 0); check("nor the page", px[:3] == b"\x10\x10\x10")
    if os.environ.get("SNAP"): px = pages[2]["px"]; open(os.environ["SNAP"], "wb").write(b"P6 %d %d 255\n" % (W, P["height"]) + b"".join(px[i:i + 3][::-1] for i in range(0, len(px), 4)))
    def applied(res):
        out = dict(F)
        for uri, es in res["changes"].items():
            k = os.path.basename(uri); t = out[k]; off = lambda q: sum(len(l) + 1 for l in t.split("\n")[:q["line"]]) + q["character"]
            for e in sorted(es, key=lambda e: -off(e["range"]["start"])): t = t[:off(e["range"]["start"])] + e["newText"] + t[off(e["range"]["end"]):]
            out[k] = t
        return out
    rename = lambda where, new, doc=D: ask("textDocument/rename", textDocument=doc, position=where, newName=new)
    r = ask("textDocument/references", textDocument=D, position=at("@sec:one", 3), context={}); check("references to a label, in every file", len(r.get("result") or []) == 4, r)
    r = ask("textDocument/prepareRename", textDocument=D, position=at("@sec:one", 3)).get("result"); check("offers just the name", bool(r) and r == {"start": at("@sec:one", 1), "end": at("@sec:one", 8)}, r)
    r = rename(at("@sec:one", 3), "sec:intro"); a = applied(r["result"]) if r.get("result") else {}
    check("renames a label everywhere", a and a["main.typ"] == T.replace("sec:one", "sec:intro") and a["chapter.typ"] == F["chapter.typ"].replace("sec:one", "sec:intro"), r)
    r = rename(at("@smith2020", 3), "smith20"); a = applied(r["result"]) if r.get("result") else {}
    check("renames a citation, and its entry only", a and a["main.typ"].count("smith20>") == 1 and "@smith20 " in a["main.typ"] and a["refs.bib"].startswith("@article{smith20,\n  title = {On smith2020}"), r)
    r = rename(at("total = 3"), "sum"); a = applied(r["result"]) if r.get("result") else {}
    want = T.replace("#let total", "#let sum").replace("and #total.", "and #sum.").replace("= total + total", "= sum + sum").replace("$ total $", "$ sum $")
    check("renames a variable, not a parameter or text spelled the same", a and a["main.typ"] == want, r if not a else a["main.typ"])
    r = rename(at("#shout", 2), "loud"); a = applied(r["result"]) if r.get("result") else {}
    check("renames a function from another file", a and "import \"part.typ\": loud" in a["main.typ"] and "#loud[x]" in a["main.typ"] and a["part.typ"].startswith("#let loud(body)"), r)
    r = rename(at("show-it(total", 9), "amount"); a = applied(r["result"]) if r.get("result") else {}
    check("renames a parameter, not the variable outside", a and a["main.typ"] == T.replace("show-it(total) = [#total]", "show-it(amount) = [#amount]"), r)
    for what, where, new in [("a name that's taken", at("total = 3"), "twice"), ("a label that's taken", at("@sec:one", 3), "smith2020"), ("a bad name", at("total = 3"), "a b"), ("a standard function", at("#rotate", 2), "turn")]:
        r = rename(where, new); check("refuses " + what, "error" in r, r)
    PD = {"uri": f"file://{dir}/part.typ"}; note("textDocument/didOpen", {"textDocument": {**PD, "languageId": "typst", "version": 1, "text": F["part.typ"]}})
    r = rename(at("size: 1", 0, F["part.typ"]), "big", PD); check("refuses a parameter callers name", "error" in r, r)
    check("files untouched", all(open(f"{dir}/{k}").read() == v for k, v in F.items()))
    def typed(text, v):
        note("textDocument/didChange", {"textDocument": {**D, "version": v}, "contentChanges": [{"range": {"start": {"line": 6, "character": 0}, "end": {"line": 6, "character": 0}}, "text": text}]})
        r = ask("textDocument/completion", textDocument=D, position={"line": 6, "character": len(text)})
        note("textDocument/didChange", {"textDocument": {**D, "version": v + 1}, "contentChanges": [{"range": {"start": {"line": 6, "character": 0}, "end": {"line": 6, "character": len(text)}}, "text": ""}]}); return r.get("result")
    r = typed("See @", 2); check("suggests labels and citations after @", r and {"sec:one", "smith2020"} <= {c["label"] for c in r}, r); check("with their titles", r and any("smith2020" in (c.get("detail") or "") for c in r), r)
    r = typed("See @smi", 4); check("replaces what's typed so far", r and all(c["textEdit"]["range"]["start"]["character"] == 5 for c in r), r)
    r = typed("#cite(<smi", 6); check("and in cite(<", r and "smith2020" in {c["label"] for c in r}, r)
    check("nothing in ordinary text", typed("Some wor", 8) is None and typed("a#le", 10) is None)
    while not win.empty(): win.get()
    ask("textDocument/documentHighlight", textDocument=D, position={"line": 9, "character": 0}); m = take(win, lambda m: m["type"] == "cursor", 3); check("cursor moves reach the window", m.get("line") == 9, m)
    ask("shutdown"); note("exit", None); check("stops", p.wait(5) == 0); check("and cleans up", not os.path.exists(dir + "/s"))
finally:
    p.kill(); shutil.rmtree(dir)
sys.exit(bad > 0)
