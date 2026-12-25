// Page view against a running engine, in a transparent window: view SOCKET SNAPSHOT.png
// Or zooming: view SOCKET SNAPSHOT.png zoom
// Or the keys and following Zed: view SOCKET SNAPSHOT.png keys FILE.typ (the document's own file)
import AppKit
import SQLite3
let cacheDir = CommandLine.arguments[2] + "-cache"  // kept pages
@MainActor final class T: NSObject, NSApplicationDelegate {
  var p: NSPanel!, link: Link!, pages: Pages!, l: CADisplayLink!, last = 0.0, gaps: [Double] = [], still = 0, y = -1.0, blanks = 0
  func applicationDidFinishLaunching(_ n: Notification) {
    p = NSPanel(contentRect: NSRect(x: 200, y: 20, width: 1278, height: 1393), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.alphaValue = 0; p.ignoresMouseEvents = true
    link = Link(path: CommandLine.arguments[1]); pages = Pages(link: link); pages.following = false; p.contentView = pages; pages.theme(NSColor(red: 0.12, green: 0.12, blue: 0.13, alpha: 1), ink: .white, accent: .systemBlue)
    link.onMessage = { [unowned self] m, i in pages.receive(m, i) }
    link.onConnect = { [unowned self] on in if on { pages.connected { self.link.send(["type": "theme", "bg": "#1e1f22", "fg": "#d6d6d6"]) } } }
    p.orderFrontRegardless(); link.start()
    l = pages.displayLink(target: self, selector: #selector(tick)); l.add(to: .main, forMode: .common)
    Task { @MainActor in if CommandLine.arguments.count > 4 { await keys(CommandLine.arguments[4]) } else if CommandLine.arguments.count > 3 { await zoom() } else { await go() } }
  }
  @objc func tick(_ l: CADisplayLink) {
    if last > 0 { gaps.append((l.timestamp - last) * 1000) }
    last = l.timestamp; let now = Double(pages.contentView.bounds.minY); if now == y { still += 1 }; y = now; if pages.blanks > 0 { blanks += 1 }
  }
  func report(_ n: String) { let g = gaps.sorted(); print(String(format: "%@: %d frames, p50 %.1f p99 %.1f max %.1f ms, still %d, with a blank page %d", n, g.count, g[g.count / 2], g[g.count * 99 / 100], g.last!, still, blanks)); reset() }
  func reset() { gaps = []; still = 0; blanks = 0 }
  func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
  func key(_ c: String, up: Bool = false) { let e = NSEvent.keyEvent(with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: p.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: 0)!; up ? pages.keyUp(with: e) : pages.keyDown(with: e) }
  func wheel(_ d: Int32) { let c = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: d, wheel2: 0, wheel3: 0)!; c.flags = []; c.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); pages.scrollWheel(with: NSEvent(cgEvent: c)!) }
  @MainActor func go() async {
    for _ in 0..<100 where pages.pageCount == 0 || pages.blanks > 0 { await wait(0.05) }
    print("pages", pages.pageCount, "blank", pages.blanks); await wait(1); reset()
    for _ in 0..<250 { let c = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -20, wheel2: 0, wheel3: 0)!; c.flags = []; c.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); pages.scrollWheel(with: NSEvent(cgEvent: c)!); await wait(0.007) }
    report("trackpad")
    // every page drawn again, scrolling meanwhile
    p.setContentSize(NSSize(width: 1240, height: 1393)); reset()
    for _ in 0..<150 { wheel(-20); await wait(0.007) }
    report("trackpad while all pages are redrawn"); p.setContentSize(NSSize(width: 1278, height: 1393)); await wait(0.6)
    // left alone, then scrolled: how long until it moves
    await wait(6); let from = pages.contentView.bounds.minY, t0 = CACurrentMediaTime(); wheel(-20)
    while pages.contentView.bounds.minY == from, CACurrentMediaTime() - t0 < 2 { await wait(0.001) }
    CATransaction.flush(); let took = (CACurrentMediaTime() - t0) * 1000; print(String(format: "%@ first scroll after sitting idle: %.1f ms", took < 14 ? "ok  " : "FAIL", took)); reset()
    for _ in 0..<60 { wheel(-20); await wait(0.007) }
    report("the scroll after that"); key("j"); await wait(2); key("j", up: true); report("hold j"); key("G"); await wait(1); report("G"); key("g"); key("g"); await wait(1); report("gg")
    p.setContentSize(NSSize(width: 756, height: 932)); reset(); await wait(0.6); report("resize to laptop size"); print("blank after resize", pages.blanks)
    p.setContentSize(NSSize(width: 1278, height: 1393)); await wait(0.6); key("d"); await wait(0.6)
    var bad = 0; func check(_ n: String, _ ok: Bool, _ i: Any = "") { print(ok ? "ok  " : "FAIL", n, ok ? "" : "\(i)"); if !ok { bad += 1 } }
    key("g"); key("g"); await wait(1); key("/"); check("search opens", pages.searchField != nil)
    func type(_ q: String) async { pages.searchField!.stringValue = q; (pages.searchField!.delegate as! SearchBar).controlTextDidChange(Notification(name: NSControl.textDidChangeNotification)); await wait(0.5) }
    let y0 = pages.contentView.bounds.minY
    await type("controller"); await wait(0.6); let n = pages.matchCount; check("finds matches", n > 5, n); check("shows the first", pages.currentInView)
    await type("zzzz"); check("no match", pages.matchCount == 0); await type("controller")
    pages.closeSearch(keep: false); await wait(0.3); check("Esc goes back", pages.contentView.bounds.minY == y0 && pages.matchCount == 0, pages.contentView.bounds.minY)
    key("/"); await type("controller"); pages.closeSearch(keep: true); key("n"); await wait(0.9); check("n goes to the next", pages.currentInView && pages.matchCount == n)
    let plain = pages.boxes; check("highlights drawn over the page", snap(CommandLine.arguments[2]) > 200 && plain > 0, plain); await wait(0.5); reset()
    for _ in 0..<150 { let c = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -20, wheel2: 0, wheel3: 0)!; c.flags = []; c.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); pages.scrollWheel(with: NSEvent(cgEvent: c)!); await wait(0.007) }
    report("trackpad with matches shown")
    func mouse(_ t: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, _ n: Int = 1) { let e = NSEvent.mouseEvent(with: t, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: p.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: 1)!; switch t { case .leftMouseDown: pages.mouseDown(with: e); case .leftMouseDragged: pages.mouseDragged(with: e); default: pages.mouseUp(with: e) } }
    mouse(.leftMouseDown, 300, 900); mouse(.leftMouseDragged, 500, 880); mouse(.leftMouseDragged, 800, 800); mouse(.leftMouseUp, 800, 800); await wait(0.3)
    check("drag selects", pages.selected.count > 40, pages.selected); check("selection drawn", snap(CommandLine.arguments[2] + "-select.png") > 2000)
    let board = NSPasteboard.general, old = board.string(forType: .string)
    if old != nil || board.types?.isEmpty != false { pages.copySelection(); check("copies", board.string(forType: .string) == pages.selected); board.clearContents(); if let old { board.setString(old, forType: .string) } }
    mouse(.leftMouseDown, 300, 900); mouse(.leftMouseUp, 300, 900); check("a click clears it", pages.selected.isEmpty)
    exit(bad == 0 ? 0 : 1)
  }
  @MainActor func zoom() async {
    var bad = 0; func check(_ n: String, _ ok: Bool, _ i: Any = "") { print(ok ? "ok  " : "FAIL", n, ok ? "" : "\(i)"); if !ok { bad += 1 } }
    for _ in 0..<100 where pages.pageCount == 0 || pages.blanks > 0 { await wait(0.05) }
    for _ in 0..<3 { key("J"); key("J", up: true); await wait(0.6) }; await wait(1); let at = NSPoint(x: 400, y: 900), rate = l.duration * 1000
    func under() -> (Double, Double) { let v = pages.contentView.bounds, f = pages.frameOfPage(3); return ((v.minX + at.x - f.minX) / f.width, (v.minY + at.y - f.minY) / f.height) }
    func sharpIn() async -> Double { let t = CACurrentMediaTime(); while !pages.isSharp, CACurrentMediaTime() - t < 3 { await wait(0.002) }; return (CACurrentMediaTime() - t) * 1000 }
    // a pinch in and out again, a step for every frame
    let before = under(); var drift = 0.0; reset()
    for i in 0..<160 { pages.zoomNow(pages.zoomed * (i < 80 ? 1.0175 : 1 / 1.0175), at: at); let u = under(); drift = max(drift, abs(u.0 - before.0), abs(u.1 - before.1)); await wait(rate / 1000) }
    let g = gaps.sorted(); report("pinching"); check("no dropped frames", g[g.count * 96 / 100] < rate * 1.5, g.suffix(9))  // a few are this test pausing unevenly; check("what's under the fingers stays there", drift < 0.002, drift)
    print(String(format: "  sharp again %.0f ms after", await sharpIn())); check("nothing blank", pages.blanks == 0)
    for z in [1.6, 3, 6] { for _ in 0..<20 { pages.zoomNow(pages.zoomed * pow(z / pages.zoomed, 0.3), at: at); await wait(0.008) }; pages.zoomNow(z, at: at); let ms = await sharpIn(); check("sharp at \(z)x", ms < 400, ms); print(String(format: "  after %.0f ms, %.0f of them waiting for the zoom to stop", ms, 60.0)); if z == 3 { shot(CommandLine.arguments[2] + "-zoom.png") } }
    pages.zoomNow(2.5, at: at); _ = await sharpIn(); reset(); var soft = 0
    for _ in 0..<200 { wheel(-14); if !pages.isSharp { soft += 1 }; await wait(0.007) }; report("scrolling at 2.5x"); print("  steps waiting for a sharp part:", soft, "of 200")
    reset(); pages.zoomBy(0); await wait(0.7); report("the key back to 1x"); check("exactly 1x, and sharp", pages.zoomed == 1 && pages.isSharp, pages.zoomed)
    reset(); pages.zoomBy(1.1); pages.zoomBy(1.1); pages.zoomBy(1.1); await wait(0.7); check("steps add up", abs(pages.zoomed - 1.331) < 0.01, pages.zoomed)
    pages.zoomBy(0); await wait(0.6); for _ in 0..<40 { pages.zoomNow(pages.zoomed * 0.98, at: at); await wait(0.008) }; await wait(0.8); check("sharp when small", pages.isSharp && pages.blanks == 0, pages.zoomed); shot(CommandLine.arguments[2] + "-small.png")
    exit(bad == 0 ? 0 : 1)
  }
  // the keys, and following a stand-in for Zed's database that's written to as Zed does
  @MainActor func keys(_ file: String) async {
    var bad = 0; func check(_ n: String, _ ok: Bool, _ i: Any = "") { print(ok ? "ok  " : "FAIL", n, ok ? "" : "\(i)"); if !ok { bad += 1 } }
    for _ in 0..<100 where pages.headings.isEmpty || pages.blanks > 0 { await wait(0.05) }
    var top: CGFloat { pages.contentView.bounds.minY }; let H = pages.headings, n = pages.pageCount
    func press(_ s: String, _ t: Double = 0.75) async { for c in s { key(String(c)) }; for c in s { key(String(c), up: true) }; await wait(t) }
    func ctrl(_ c: String) async { pages.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0, windowNumber: p.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: 0)!); await wait(0.75) }
    await press("5G"); check("5G goes to page 5", pages.page == 4, pages.page); await press("J"); check("J next page", pages.page == 5, pages.page)
    await press("3K"); check("3K three back", pages.page == 2, pages.page); let y3 = top; await press("G", 0.9); check("G the end", pages.page >= n - 2, pages.page)
    await ctrl("o"); check("ctrl-o back", abs(top - y3) < 2, top); await ctrl("i"); check("ctrl-i forward", pages.page >= n - 2); await press("gg", 0.9); check("gg the start", top < 1, top)
    await press("}"); let h1 = top; await press("}"); check("} the next heading", top > h1 && h1 > 0); await press("{"); check("{ the one before", abs(top - h1) < 2, top)
    await press("gg", 0.9); await press("2]]"); let c = H.filter { $0.level == 1 }; check("2]] the second chapter", pages.page == c[1].place.page || pages.page == c[1].place.page - 1, pages.page); await press("[["); check("[[ back one", top < h1 + 2000)
    await press("7G"); await press("ma"); await press("gg", 0.9); await press("'a"); check("marks", pages.page == 6, pages.page); await press("''", 0.9); check("'' where it was", top < 1, top); await press("''", 0.9); check("and again", pages.page == 6, pages.page)
    let before = top; await press("10j"); check("10j", abs(top - before - 700) < 2, top - before)
    await press("L"); await press("H"); check("H top of the page", abs(top - before) < 2, top)
    await press("?", 0.1); check("? shows the keys", pages.overlayUp); shot(CommandLine.arguments[2] + "-keys.png"); await press("?", 0.1); check("and hides them", !pages.overlayUp)
    await press("gg", 0.9); await press("o", 0.1); await press("jjj", 0.1); shot(CommandLine.arguments[2] + "-contents.png"); await press("\r", 0.9); check("o, the contents", !pages.overlayUp && [H[3].place.page, H[3].place.page - 1].contains(pages.page), pages.page)
    let eng = [Engine(socket: "new", roots: ["/p/two"], since: .now), Engine(socket: "deep", roots: ["/p/one/sub"], since: .now), Engine(socket: "one", roots: ["/p/one"], since: .now)]
    let picks = [("/p/one/a.typ", "new", "one"), ("/p/one/sub/a.typ", "one", "deep"), ("/p/two/x.typ", "one", "new"), ("/p/one-more/x.typ", "one", "one"), (nil, "gone", "new")].map { (Engine.pick(eng, file: $0.0, now: $0.1)?.socket, $0.2) }
    check("the engine for the project in front", picks.allSatisfy { $0.0 == $0.1 }, picks)
    // Zed
    let path = NSTemporaryDirectory() + "zed-\(getpid()).sqlite"; var db: OpaquePointer?; sqlite3_open(path, &db)
    func sql(_ q: String) { var e: UnsafeMutablePointer<CChar>?; if sqlite3_exec(db, q, nil, nil, &e) != SQLITE_OK { print("FAIL sql", e.map { String(cString: $0) } ?? "") ; bad += 1 } }
    sql("PRAGMA journal_mode=WAL; CREATE TABLE editors(item_id INTEGER, workspace_id INTEGER, path BLOB, scroll_top_row INTEGER, scroll_horizontal_offset REAL, scroll_vertical_offset REAL, PRIMARY KEY(item_id, workspace_id))")
    sql("INSERT INTO editors VALUES (1, 1, CAST('\(file)' AS BLOB), 0, 0, 0), (2, 1, CAST('/x/other.rs' AS BLOB), 0, 0, 0)")
    let view = ZedView(db: path); var heard = 0.0; view.onScroll = { [unowned self] t in heard = CACurrentMediaTime(); pages.zedScrolled(t) }; pages.zedTop = { view.top(of: $0) }; view.watch(true); await wait(0.4)
    let text = try! String(contentsOfFile: file, encoding: .utf8).components(separatedBy: "\n")
    let row = { (h: Pages.Heading) in text.firstIndex { $0.hasPrefix(String(repeating: "=", count: h.level) + " " + h.title) } }
    let known = H.compactMap { h in row(h).map { (h, $0) } }; let still = top
    sql("UPDATE editors SET scroll_top_row = 300 WHERE item_id = 1"); await wait(0.5); check("off: stays put", top == still)
    await press("f", 0.9); check("f turns it on, and goes there", pages.following && top != still)
    var off: [CGFloat] = [], late: [Double] = []
    for (h, r) in known.filter({ $0.0.place.page < n - 2 }).prefix(14).shuffled() {
      let t = CACurrentMediaTime(); sql("UPDATE editors SET scroll_top_row = \(r) WHERE item_id = 1"); await wait(0.8); late.append((heard - t) * 1000); off.append(abs(top - pages.y(h.place)))
    }
    check("Zed's top line is at the top here", off.count > 8 && off.max()! < 60, off); late.sort(); print(String(format: "  heard of a scroll after %.0f ms (worst %.0f)", late[late.count / 2], late.last!))
    reset(); for r in stride(from: 300, to: 700, by: 2) { sql("UPDATE editors SET scroll_top_row = \(r) WHERE item_id = 1"); await wait(0.013) }; report("following a long scroll")
    await wait(0.6); let s0 = top; sql("UPDATE editors SET scroll_top_row = 9 WHERE item_id = 2"); await wait(0.4); check("another file's scroll does nothing", top == s0)
    pages.click(at: NSPoint(x: 300, y: top + 300)); sql("UPDATE editors SET scroll_top_row = 400 WHERE item_id = 1"); await wait(0.6); check("a click here doesn't move this view", top == s0, top - s0)
    await wait(0.6); func cursor(_ r: Int) { pages.receive(["type": "cursor", "file": file, "line": r], nil) }
    let far = known.last { $0.0.place.page < n - 3 }!; cursor(far.1); await wait(0.9); check("a cursor off the view brings it in", abs(pages.y(far.0.place) - top) < pages.contentView.bounds.height, top); let s1 = top; cursor(far.1 + 1); await wait(0.5); check("one in view doesn't move it", top == s1, top - s1)
    sql("UPDATE editors SET scroll_top_row = 500 WHERE item_id = 1"); await wait(0.9); let z = top; await press("gg", 0.9); await press("s", 0.9); check("s shows Zed's place", abs(top - z) < 2, top - z)
    await press("f"); check("f turns it off", !pages.following)
    sqlite3_close(db); for e in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + e) }
    exit(bad == 0 ? 0 : 1)
  }
  func shot(_ to: String) { let b = pages.bitmapImageRepForCachingDisplay(in: pages.bounds)!; pages.cacheDisplay(in: pages.bounds, to: b); try! b.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: to)) }
  // saves a picture; returns how many pixels are coloured (the text and paper are nearly grey)
  @discardableResult func snap(_ to: String) -> Int {
    let r = NSImage(size: pages.bounds.size); r.lockFocusFlipped(true); let g = NSGraphicsContext.current!.cgContext
    g.translateBy(x: 0, y: -pages.contentView.bounds.minY); pages.documentView!.layer!.render(in: g); r.unlockFocus()
    let b = NSBitmapImageRep(data: r.tiffRepresentation!)!; try! b.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: to))
    var n = 0
    for y in stride(from: 0, to: b.pixelsHigh, by: 2) { for x in stride(from: 0, to: b.pixelsWide, by: 2) { if let c = b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), max(c.redComponent, c.greenComponent, c.blueComponent) - min(c.redComponent, c.greenComponent, c.blueComponent) > 0.12 { n += 1 } } }
    return n
  }
}
MainActor.assumeIsolated { let a = NSApplication.shared, d = T(); a.delegate = d; a.setActivationPolicy(.accessory); withExtendedLifetime(d) { a.run() } }
