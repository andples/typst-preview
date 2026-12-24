// Page view against a running engine, in a transparent window: view SOCKET SNAPSHOT.png
import AppKit
let cacheDir = CommandLine.arguments[2] + "-cache"  // kept pages
@MainActor final class T: NSObject, NSApplicationDelegate {
  var p: NSPanel!, link: Link!, pages: Pages!, l: CADisplayLink!, last = 0.0, gaps: [Double] = [], still = 0, y = -1.0, blanks = 0
  func applicationDidFinishLaunching(_ n: Notification) {
    p = NSPanel(contentRect: NSRect(x: 200, y: 20, width: 1278, height: 1393), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.alphaValue = 0; p.ignoresMouseEvents = true
    link = Link(path: CommandLine.arguments[1]); pages = Pages(link: link); p.contentView = pages; pages.theme(NSColor(red: 0.12, green: 0.12, blue: 0.13, alpha: 1))
    link.onMessage = { [unowned self] m, i in pages.receive(m, i) }
    link.onConnect = { [unowned self] on in if on { pages.connected { self.link.send(["type": "theme", "bg": "#1e1f22", "fg": "#d6d6d6"]) } } }
    p.orderFrontRegardless(); link.start()
    l = pages.displayLink(target: self, selector: #selector(tick)); l.add(to: .main, forMode: .common)
    Task { @MainActor in await go() }
  }
  @objc func tick(_ l: CADisplayLink) {
    if last > 0 { gaps.append((l.timestamp - last) * 1000) }
    last = l.timestamp; let now = Double(pages.contentView.bounds.minY); if now == y { still += 1 }; y = now; if pages.blanks > 0 { blanks += 1 }
  }
  func report(_ n: String) { let g = gaps.sorted(); print(String(format: "%@: %d frames, p50 %.1f p99 %.1f max %.1f ms, still %d, with a blank page %d", n, g.count, g[g.count / 2], g[g.count * 99 / 100], g.last!, still, blanks)); reset() }
  func reset() { gaps = []; still = 0; blanks = 0 }
  func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
  func key(_ c: String, up: Bool = false) { let e = NSEvent.keyEvent(with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: p.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: 0)!; up ? pages.keyUp(with: e) : pages.keyDown(with: e) }
  func wheel(_ d: Int32) { let c = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: d, wheel2: 0, wheel3: 0)!; c.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); pages.scrollWheel(with: NSEvent(cgEvent: c)!) }
  @MainActor func go() async {
    for _ in 0..<100 where pages.pageCount == 0 || pages.blanks > 0 { await wait(0.05) }
    print("pages", pages.pageCount, "blank", pages.blanks); await wait(1); reset()
    for _ in 0..<250 { let c = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -20, wheel2: 0, wheel3: 0)!; c.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); pages.scrollWheel(with: NSEvent(cgEvent: c)!); await wait(0.007) }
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
    for _ in 0..<150 { let c = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -20, wheel2: 0, wheel3: 0)!; c.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1); pages.scrollWheel(with: NSEvent(cgEvent: c)!); await wait(0.007) }
    report("trackpad with matches shown")
    func mouse(_ t: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, _ n: Int = 1) { let e = NSEvent.mouseEvent(with: t, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: p.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: 1)!; switch t { case .leftMouseDown: pages.mouseDown(with: e); case .leftMouseDragged: pages.mouseDragged(with: e); default: pages.mouseUp(with: e) } }
    mouse(.leftMouseDown, 300, 900); mouse(.leftMouseDragged, 500, 880); mouse(.leftMouseDragged, 800, 800); mouse(.leftMouseUp, 800, 800); await wait(0.3)
    check("drag selects", pages.selected.count > 40, pages.selected); check("selection drawn", snap(CommandLine.arguments[2] + "-select.png") > 2000)
    let board = NSPasteboard.general, old = board.string(forType: .string)
    if old != nil || board.types?.isEmpty != false { pages.copySelection(); check("copies", board.string(forType: .string) == pages.selected); board.clearContents(); if let old { board.setString(old, forType: .string) } }
    mouse(.leftMouseDown, 300, 900); mouse(.leftMouseUp, 300, 900); check("a click clears it", pages.selected.isEmpty)
    exit(bad == 0 ? 0 : 1)
  }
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
