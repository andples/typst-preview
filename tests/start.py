#!/usr/bin/env python3
"""Cold starts of the engine and the window together: start.py ENGINE WINDOW ROOT MAIN.typ
Everything private (its own cache folder and socket; the window stays hidden). A relay between the
two times each step. First with nothing kept, then eight times with the last run's pages, then with
another document, which must not get this one's pages."""
import json, os, shutil, socket, subprocess, sys, tempfile, threading, time
eng, app, root, main = map(os.path.realpath, sys.argv[1:5])
home = tempfile.mkdtemp(dir="/tmp"); bad = 0
def check(n, ok, why=""):
    global bad; bad += not ok; print("  ok  " if ok else "  FAIL", n, "" if ok else why)
def run(main, hold, scroll=None):
    d = tempfile.mkdtemp(dir=home); a, b = d + "/w", d + "/e"; got = {}; log = []
    srv = socket.socket(socket.AF_UNIX); srv.bind(a); srv.listen()
    env = dict(os.environ, XDG_CACHE_HOME=home, TYPST_PREVIEW_TEST="1"); t0 = time.perf_counter()
    e = subprocess.Popen([eng, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=dict(env, TYPST_PREVIEW_SOCKET=b))
    w = subprocess.Popen([app, "--hidden"], stderr=subprocess.DEVNULL, env=dict(env, TYPST_PREVIEW_SOCKET=a))
    for i, (m, p) in enumerate([("initialize", {"rootUri": "file://" + root, "capabilities": {}}), ("initialized", {}),
            ("textDocument/didOpen", {"textDocument": {"uri": "file://" + main, "languageId": "typst", "version": 1, "text": open(main).read()}})]):
        x = json.dumps({"jsonrpc": "2.0", "method": m, "params": p, **({"id": 1} if i == 0 else {})}).encode()
        e.stdin.write(b"Content-Length: %d\r\n\r\n" % len(x) + x); e.stdin.flush()
    win, _ = srv.accept(); note = lambda n, v=None: log.append(((time.perf_counter() - t0) * 1000, n, v)); note("window connected")
    up = socket.socket(socket.AF_UNIX)
    while True:
        try: up.connect(b); break
        except OSError: time.sleep(0.002)
    def out():
        for l in win.makefile("rb"):
            m = json.loads(l)
            if m["type"] == "view": note("view", (m["first"], m["last"]))
            try: up.sendall(l)
            except OSError: return
    def back():
        f = up.makefile("rb")
        while l := f.readline():
            m = json.loads(l); px = f.read(m["bytes"]) if m["type"] == "page" else b""
            note(m["type"], m.get("page"))
            try: win.sendall(l + px)
            except OSError: return
    for f in (out, back): threading.Thread(target=f, daemon=True).start()
    if scroll is not None: time.sleep(2.2); win.sendall((json.dumps({"type": "goto", "page": scroll, "x": 0, "y": 300}) + "\n").encode())
    time.sleep(hold); w.terminate(); w.wait(10); e.stdin.close(); e.wait(10)
    return log
at = lambda log, n: next((t for t, k, _ in log if k == n), None)
def kept(log):  # the window says what's on view as soon as it has pages: before the engine's layout, those are kept ones
    return [(t, v) for t, n, v in log if n == "view" and at(log, "opening") and at(log, "opening") <= t < (at(log, "layout") or 9e9)]
def show(name, log):
    k = kept(log); print(f"{name}: window connected {at(log,'window connected'):.0f} ms, kept pages {'%.0f ms' % k[-1][0] if k else 'none'}, live {at(log,'page') or 0:.0f} ms"); return k
try:
    show("nothing kept", run(main, 2, scroll=9))
    f = os.listdir(home + "/typst-preview/pages"); check("pages kept", len(f) == 1, f); print("  size on disk: %.1f MB" % (os.path.getsize(home + "/typst-preview/pages/" + f[0]) / 1e6))
    for i in range(8):
        log = run(main, 1.3); k = show("again", log); check("kept pages before the live ones", bool(k)); check("same place as before", k and k[-1][1][0] in (8, 9), k)
    other = os.path.join(home, "other.typ"); open(other, "w").write("#nope()\n")
    k = show("another document, with a mistake", run(other, 1.5)); check("doesn't show this one's pages", not k, k)
    check("nor keep them under its name", len(os.listdir(home + "/typst-preview/pages")) == 1)
finally: shutil.rmtree(home)
sys.exit(bad > 0)
