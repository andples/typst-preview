#!/usr/bin/env python3
"""Two projects at once, with the real window (hidden): two.py ENGINE WINDOW
Each engine has its own socket; the window uses one, and goes to the other when that one stops."""
import json, os, shutil, subprocess, sys, tempfile, time
eng, app = map(os.path.realpath, sys.argv[1:3]); home = os.path.realpath(tempfile.mkdtemp(dir="/tmp")); bad = 0
def check(n, ok, why=""):
    global bad; bad += not ok; print("ok  " if ok else "FAIL", n, "" if ok else why)
env = {k: v for k, v in os.environ.items() if k != "TYPST_PREVIEW_SOCKET"} | {"XDG_CACHE_HOME": home, "TYPST_PREVIEW_TEST": "1"}
def start(name):
    d = f"{home}/{name}"; os.mkdir(d); open(d + "/main.typ", "w").write(f"= {name}\n")
    e = subprocess.Popen([eng, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, env=env)
    for m, p in [("initialize", {"rootUri": "file://" + d, "capabilities": {}}), ("initialized", {}), ("textDocument/didOpen", {"textDocument": {"uri": f"file://{d}/main.typ", "languageId": "typst", "version": 1, "text": f"= {name}\n"}})]:
        b = json.dumps({"jsonrpc": "2.0", "method": m, "params": p, **({"id": 1} if m == "initialize" else {})}).encode()
        e.stdin.write(b"Content-Length: %d\r\n\r\n" % len(b) + b); e.stdin.flush()
    return e
kept = lambda: {json.loads(open(f"{home}/typst-preview/pages/{f}", "rb").readline())["file"].split("/")[-2] for f in os.listdir(home + "/typst-preview/pages")} if os.path.isdir(home + "/typst-preview/pages") else set()
w = a = b = None
try:
    a = start("one"); time.sleep(1.1); b = start("two"); time.sleep(0.8)
    E = home + "/typst-preview/engines"; check("a socket each", len([f for f in os.listdir(E) if f.endswith(".sock")]) == 2, os.listdir(E))
    check("the first one still runs", a.poll() is None)
    w = subprocess.Popen([app, "--hidden"], env=env, stderr=subprocess.DEVNULL); time.sleep(7.5)
    check("shows the newest without Zed to ask", kept() == {"two"}, kept())
    b.kill(); b.wait(); time.sleep(7.5); check("goes to the other when that one dies", kept() == {"one", "two"}, kept())
    c = start("three"); time.sleep(1); check("tidies up after the dead one", not os.path.exists(f"{E}/{b.pid}.sock") and not os.path.exists(f"{E}/{b.pid}.json"), os.listdir(E))
    c.stdin.close(); c.wait(5); check("and after itself", len(os.listdir(E)) == 2, os.listdir(E))
finally:
    for p in (w, a, b):
        if p and p.poll() is None: p.kill()
    shutil.rmtree(home)
sys.exit(bad > 0)
