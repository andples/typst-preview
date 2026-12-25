// The preview's window: a borderless pane beside Zed, showing the pages the engine draws.
// Its place beside Zed, AeroSpace handling, theme and closing come from LocalView (dotfiles).
//
//   --hidden  start closed (loaded, so opening is instant)   --focus  start with the keyboard
//   SIGUSR1   open, close, or move to the Zed window in front SIGUSR2  give it the keyboard
import AppKit

let cacheDir = (ProcessInfo.processInfo.environment["XDG_CACHE_HOME"] ?? NSHomeDirectory() + "/.cache") + "/typst-preview"
let fixedSocket = ProcessInfo.processInfo.environment["TYPST_PREVIEW_SOCKET"]  // for tests
let zedID = "dev.zed.Zed"
// where bin/typst-preview-window finds the running window to signal it
let pidFile = cacheDir + "/pid"
let quitAfterOffline = 10  // seconds without an engine
let aerospaceOff = CommandLine.arguments.contains("--aerospace=off")

// A pane that can take keys (for Cmd-R etc.) without activating the app
final class Pane: NSPanel {
  override var canBecomeKey: Bool { true }
}

// ── Zed's front window, through the Accessibility API (top-left screen coordinates) ──
func zedApp() -> NSRunningApplication? {
  NSRunningApplication.runningApplications(withBundleIdentifier: zedID).first
}

func zedWindow() -> AXUIElement? {
  guard AXIsProcessTrusted(), let zed = zedApp() else { return nil }
  var win: CFTypeRef?
  let app = AXUIElementCreateApplication(zed.processIdentifier)
  guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &win) == .success
  else { return nil }
  return (win as! AXUIElement)
}

func axFrame(_ win: AXUIElement) -> CGRect? {
  var pos: CFTypeRef?
  var size: CFTypeRef?
  var p = CGPoint.zero
  var s = CGSize.zero
  guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &pos) == .success,
    AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &size) == .success,
    AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s)
  else { return nil }
  return CGRect(origin: p, size: s)
}

func axSetWidth(_ win: AXUIElement, _ frame: CGRect, _ width: CGFloat) {
  var s = CGSize(width: width, height: frame.height)
  if let v = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, v) }
}

// Place a window exactly (AX coordinates). Size, move, size again: macOS can clamp a size that
// doesn't fit where the window was.
func axSetFrame(_ win: AXUIElement, _ f: CGRect) {
  var s = f.size, p = f.origin
  guard let size = AXValueCreate(.cgSize, &s), let pos = AXValueCreate(.cgPoint, &p) else { return }
  AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, size)
  AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pos)
  AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, size)
}

// The screen a window (AX frame) is on, when it's mostly on one: AeroSpace parks the windows
// of workspaces not on view in a far corner, and a frame there means nothing to lay out by
func screenOf(_ z: CGRect) -> NSScreen? {
  guard let primary = NSScreen.screens.first, z.width > 0, z.height > 0 else { return nil }
  let r = NSRect(x: z.minX, y: primary.frame.height - z.maxY, width: z.width, height: z.height)
  // the screen showing most of it (not half of it: after a swap to a smaller display, a window
  // can be mostly off screen without being parked)
  let seen = NSScreen.screens.map { ($0, $0.frame.intersection(r)) }
    .filter { $0.1.width >= 100 && $0.1.height >= 100 }
  return seen.max { $0.1.width * $0.1.height < $1.1.width * $1.1.height }?.0
}

// How Zed and the pane divide a screen, in proportions, so the split can be made again on
// another display or resolution
struct Split {
  var share: CGFloat = 0.5  // of the screen's width, up to the edge between the two
  var left: CGFloat = 0, top: CGFloat = 0, bottom: CGFloat = 0  // gaps around Zed (AeroSpace's)

  init(zed: NSRect, edge: CGFloat, area: NSRect) {
    let gap = { (x: CGFloat) in x > 0 && x <= 40 ? x : 0 }  // more isn't a gap: fill the screen
    share = min(max((edge - area.minX) / max(area.width, 1), 1 / 3), 0.75)
    left = gap(zed.minX - area.minX)
    top = gap(area.maxY - zed.maxY)
    bottom = gap(zed.minY - area.minY)
  }

  // both in AppKit coordinates
  func frames(in area: NSRect) -> (zed: NSRect, pane: NSRect) {
    let edge = (area.minX + area.width * share).rounded()
    let y = area.minY + bottom, h = area.height - top - bottom
    return (NSRect(x: area.minX + left, y: y, width: edge - area.minX - left, height: h),
            NSRect(x: edge, y: y, width: area.maxX - edge, height: h))
  }
}

// ── AeroSpace: float Zed's window while the pane is beside it ──
// The window's CGWindowID, which is also AeroSpace's window id (a private but long-stable call)
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ el: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

func windowID(_ win: AXUIElement) -> CGWindowID? {
  var id: CGWindowID = 0
  return _AXUIElementGetWindow(win, &id) == .success && id != 0 ? id : nil
}

// The aerospace command, only while AeroSpace is running (and not turned off)
func aerospaceCLI() -> String? {
  guard !aerospaceOff,
    !NSRunningApplication.runningApplications(withBundleIdentifier: "bobko.aerospace").isEmpty
  else { return nil }
  return ["/opt/homebrew/bin/aerospace", "/usr/local/bin/aerospace"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }
}

// `aerospace layout <layout> --window-id <id>`, waiting for it (it takes a few ms)
func aerospaceLayout(_ id: CGWindowID, _ layout: String) {
  guard let cli = aerospaceCLI() else { return }
  let p = Process()
  p.executableURL = URL(fileURLWithPath: cli)
  p.arguments = ["layout", layout, "--window-id", String(id)]
  p.standardOutput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  guard (try? p.run()) != nil else { return }
  p.waitUntilExit()
}

func axTitle(_ win: AXUIElement) -> String? {
  var t: CFTypeRef?
  AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &t)
  return t as? String
}

/// The file a Zed window has in front. Zed tells macOS its path.
func axFile(_ win: AXUIElement) -> String? {
  var d: CFTypeRef?
  AXUIElementCopyAttributeValue(win, kAXDocumentAttribute as CFString, &d)
  guard let s = d as? String, !s.isEmpty else { return nil }
  return s.hasPrefix("file:") ? URL(string: s)?.path : s
}

/// Whether a Zed window has a Typst file in front.
func onTypst(_ win: AXUIElement) -> Bool {
  axFile(win)?.hasSuffix(".typ") ?? axTitle(win)?.hasSuffix(".typ") ?? false
}

final class Delegate: NSObject, NSApplicationDelegate {
  let zedView = ZedView()
  var engine: String?
  var moving: AXUIElement?  // a Zed window just come to the front, to move beside
  var pane: Pane!
  let link = Link(path: fixedSocket)
  var pages: Pages!
  // closed with `space p`: hidden but kept loaded, so opening again is instant
  var closedSince: Date?
  var offline = 0
  var placedBesideZed = false
  var besideZed: AXUIElement?  // the Zed window the pane sits beside, widened again on close
  var floatedZed: CGWindowID?  // that window, if we floated it in AeroSpace: tiled again on close
  // the split as last made, and the screen area it was made for: remade when that changes
  var split: Split?
  var splitArea = NSRect.zero
  var splitPane = NSRect.zero
  var newArea: NSRect?  // a changed area seen once: acted on when it's the same next time
  var status: NSStatusItem!
  var live = true
  var signals: [DispatchSourceSignal] = []
  var awake: NSObjectProtocol?
  var gestures: Any?
  @objc func zoomIn() { pages.zoomBy(1.25) }
  @objc func zoomOut() { pages.zoomBy(1 / 1.25) }
  @objc func zoomFit() { pages.zoomBy(0) }

  func applicationDidFinishLaunching(_ note: Notification) {
    // closed, it's an app with nothing on screen: macOS would put it to sleep, and the first
    // `space p` or scroll after that would wait for it to wake
    awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "ready to show the preview")
    if ProcessInfo.processInfo.environment["TYPST_PREVIEW_TEST"] == nil {  // asks for access, once
      _ = AXIsProcessTrustedWithOptions(
        [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    pane = Pane(
      contentRect: NSRect(x: 200, y: 200, width: 900, height: 1100),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    pane.hasShadow = false
    pane.hidesOnDeactivate = false
    pane.isReleasedWhenClosed = false
    pane.becomesKeyOnlyIfNeeded = true
    pane.level = .floating
    // not in Cmd-` cycling, Mission Control or window switchers
    pane.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
    // rounded like Zed's window: transparent pane, rounded page view
    pane.isOpaque = false
    pane.backgroundColor = .clear

    pages = Pages(link: link)
    pages.onBack = { [unowned self] in self.backToZed() }
    pages.layer?.cornerRadius = windowCornerRadius()
    pages.layer?.cornerCurve = .continuous
    pages.layer?.masksToBounds = true
    pane.contentView = pages
    link.onMessage = { [unowned self] m, image in
      self.pages.receive(m, image)
      if m["type"] as? String == "error" { self.problem = (m["errors"] as? [String])?.first ?? "" }
      if m["type"] as? String == "compiled" { self.problem = nil }
    }
    link.onConnect = { [unowned self] on in
      self.connected = on
      if on { self.pages.connected { self.sendTheme() } }
      self.showLive(on)
    }

    let off = cacheDir + "/follow-off"  // kept between runs
    pages.following = !FileManager.default.fileExists(atPath: off)
    pages.onFollowing = { on in
      if on { try? FileManager.default.removeItem(atPath: off) } else { FileManager.default.createFile(atPath: off, contents: nil) }
    }
    pages.zedTop = { [unowned self] f in self.zedView.top(of: f) }
    zedView.onScroll = { [unowned self] t in if self.closedSince == nil { self.pages.zedScrolled(t) } }
    zedView.watch(true)

    status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    // a pinch over the pane goes to Zed while Zed has the keyboard: hear of those too
    gestures = NSEvent.addGlobalMonitorForEvents(matching: [.magnify, .smartMagnify]) { [unowned self] e in
      if self.shown { self.pages.gesture(e) }
    }
    let menu = NSMenu()
    for (title, act) in [("Zoom In", #selector(zoomIn)), ("Zoom Out", #selector(zoomOut)), ("Fit Width", #selector(zoomFit))] {
      let i = NSMenuItem(title: title, action: act, keyEquivalent: "")
      i.target = self
      menu.addItem(i)
    }
    menu.addItem(.separator())
    menu.addItem(NSMenuItem(title: "Quit Preview", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
    status.menu = menu
    showLive(true)
    followTheme()  // first: kept pages are only shown in the same colours
    pickEngine()
    link.start()

    // SIGTERM: close properly, widening Zed back. SIGUSR1 (the script again): toggle.
    for (sig, handler) in [(SIGTERM, { NSApp.terminate(nil) }), (SIGUSR1, { [unowned self] in self.toggle() }),
                         (SIGUSR2, { [unowned self] in self.focusPreview() })] {
      signal(sig, SIG_IGN)
      let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
      src.setEventHandler(handler: handler)
      src.resume()
      signals.append(src)
    }

    try? String(ProcessInfo.processInfo.processIdentifier).write(toFile: pidFile, atomically: true, encoding: .utf8)
    if CommandLine.arguments.contains("--hidden") {
      // preloaded (`--hidden`, when a Typst file opens): loaded and drawn where it
      // will show, but closed, so the first `space p` is instant. Zed isn't touched yet.
      closedSince = Date()
      status.isVisible = false
      preplace()
      setShown(false)
    } else {
      layout()
      update()
    }
    if CommandLine.arguments.contains("--focus") { focusPreview() }

    // the pane has the keyboard: a faint outline shows it (keyScript's __lvFocused)
    for (name, on) in [(NSWindow.didBecomeKeyNotification, true), (NSWindow.didResignKeyNotification, false)] {
      NotificationCenter.default.addObserver(forName: name, object: pane, queue: .main) { [unowned self] _ in
        self.pages.layer?.borderWidth = on ? 2 : 0
        self.pages.layer?.borderColor = NSColor(hex: self.theme?.fg ?? "#888888")?.withAlphaComponent(0.33).cgColor
        if !on { self.pages.release(); self.pages.closeSearch(keep: true); self.pages.closeOverlay() }
      }
    }

    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [unowned self] e in self.handleKey(e) ? nil : e }
    let ws = NSWorkspace.shared.notificationCenter
    ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
      [unowned self] note in
      // switched to Zed: show at once (the window order catches up a moment later)
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      self.update(zedActivated: app?.bundleIdentifier == zedID)
    }
    ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      if app?.bundleIdentifier == zedID { NSApp.terminate(nil) }
    }
    // displays plugged in, unplugged or changed resolution: AeroSpace and macOS move windows for
    // a moment after, so look again a few times. Closed, just wait at the new place.
    NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [unowned self] _ in
      for t in [0.3, 0.8, 1.5, 3] {
        DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
          guard let self else { return }
          if self.closedSince != nil { self.preplace() } else { self.update() }
        }
      }
    }
    // Zed's tab changes have no notification: a cheap title check twice a second
    Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [unowned self] _ in self.update() }
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [unowned self] _ in
      self.checkEngine()
      self.followTheme()
    }
  }

  // `space p` again: close from the window it belongs to, move to any other Zed window
  func toggle() {
    if closedSince != nil {  // reopen: already loaded, just show it again
      closedSince = nil
      // where it will go, before the slower part (resizing Zed, AeroSpace)
      if zedWindow().map(onTypst) == true { preplace(); setShown(true); CATransaction.flush() }
      status.isVisible = true
      layout()
      update()
    } else if let mine = besideZed, let front = zedWindow(), !CFEqual(mine, front) {
      widenZed()  // the old window
      layout()
      update()
    } else {
      // close: hide at once and give Zed its width back, but stay loaded for a while
      closedSince = Date()
      setShown(false)
      status.isVisible = false
      widenZed()
    }
  }

  // The script again (open -a on the running app): place the pane beside Zed once more
  func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
    layout()
    update()
    return false
  }

  // Zed keeps the left part of its screen, the pane gets the rest
  func layout() {
    guard let primary = NSScreen.screens.first else { return }
    guard let win = zedWindow(), var z = axFrame(win) else {
      // can't see Zed yet (no Accessibility): right half of the screen, never over the editor
      let area = (NSScreen.main ?? primary).visibleFrame
      pane.setFrame(NSRect(x: area.midX, y: area.minY, width: area.width / 2, height: area.height), display: true)
      return
    }
    // Zed's workspace isn't on view (its window is parked off screen): wait for it
    guard let screen = screenOf(z) else { return }
    placedBesideZed = true
    besideZed = win
    let area = screen.visibleFrame
    // Read Zed's frame before floating it: tiled, it's the space AeroSpace gives it. Floating
    // then brings back whatever size it last floated at (once a narrow, short window), so set
    // the frame again after
    floatInAerospace(win)
    // AX counts y down from the top of the primary screen, AppKit up from its bottom
    var zed = NSRect(x: z.minX, y: primary.frame.height - z.maxY, width: z.width, height: z.height)
    if zed.maxX > area.maxX - 300 {  // Zed fills the screen: split it
      z.size.width = (z.width / 2).rounded()
      zed.size.width = z.width
    }
    axSetFrame(win, z)
    pane.setFrame(NSRect(x: zed.maxX, y: zed.minY, width: area.maxX - zed.maxX, height: zed.height), display: true)
    zed.size.width = z.width
    split = Split(zed: zed, edge: pane.frame.minX, area: area)
    splitArea = area
    splitPane = pane.frame
    newArea = nil
  }

  // Zed is on another display now, or its display changed size (or macOS moved the pane when a
  // display went away): make the same split again there. True while that's under way.
  func followScreen() -> Bool {
    guard let split, let win = besideZed, let z = axFrame(win), let area = screenOf(z)?.visibleFrame,
      let primary = NSScreen.screens.first else { return false }
    if area == splitArea, abs(pane.frame.minX - splitPane.minX) <= 1, abs(pane.frame.width - splitPane.width) <= 1 {
      newArea = nil
      return false
    }
    // only once it has settled
    guard newArea == area else { newArea = area; return true }
    let f = split.frames(in: area)
    axSetFrame(win, CGRect(x: f.zed.minX, y: primary.frame.height - f.zed.maxY, width: f.zed.width, height: f.zed.height))
    pane.setFrame(f.pane, display: true)
    splitArea = area
    splitPane = pane.frame
    newArea = nil
    return true
  }

  // Where layout() will put the pane, without resizing Zed: a preloaded pane draws its pages
  // at that size, so opening it needs no re-render
  func preplace() {
    guard let primary = NSScreen.screens.first else { return }
    var area = (NSScreen.main ?? primary).visibleFrame
    var frame = NSRect(x: area.midX, y: area.minY, width: area.width / 2, height: area.height)
    if let win = zedWindow(), let z = axFrame(win), let screen = screenOf(z) {
      let zed = NSRect(x: z.minX, y: primary.frame.height - z.maxY, width: z.width, height: z.height)
      area = screen.visibleFrame
      let left = zed.maxX > area.maxX - 300 ? zed.minX + (zed.width / 2).rounded() : zed.maxX
      frame = NSRect(x: left, y: zed.minY, width: area.maxX - left, height: zed.height)
    }
    pane.setFrame(frame, display: true)
  }

  // Under AeroSpace, take Zed's window out of tiling so resizing it sticks (read its frame
  // after this: floating can move it)
  func floatInAerospace(_ win: AXUIElement) {
    guard let id = windowID(win), id != floatedZed, aerospaceCLI() != nil else { return }
    if let old = floatedZed { aerospaceLayout(old, "tiling") }  // moved to another Zed window
    aerospaceLayout(id, "floating")
    floatedZed = id
  }

  func showLive(_ on: Bool) {
    live = on
    let image = NSImage(
      systemSymbolName: on && problem == nil ? "doc.text.fill" : "doc.text",
      accessibilityDescription: on ? "Typst preview: live" : "Typst preview: offline")
    image?.isTemplate = true  // follows the menu bar's light/dark look
    status.button?.image = image
    status.button?.toolTip = !on ? "Typst preview (not connected)" : problem.map { "Typst preview: \($0)" } ?? "Typst preview"
  }

  // Give Zed its full width back
  func applicationWillTerminate(_ note: Notification) {
    try? FileManager.default.removeItem(atPath: pidFile)
    if closedSince == nil { widenZed() }
    pages.save(wait: true)
  }

  func widenZed() {
    // then back into AeroSpace's tiling, which sizes it again (even if the window is gone)
    defer {
      if let id = floatedZed { aerospaceLayout(id, "tiling") }
      floatedZed = nil
    }
    guard let win = besideZed, let z = axFrame(win), let screen = screenOf(z) else { return }
    axSetWidth(win, z, screen.visibleFrame.maxX - z.minX)
  }

  // Is the frontmost ordinary window Zed's? Menu bar menus, status item popovers, Spotlight
  // and the like sit above ordinary windows, so opening them (even when it makes their app
  // active) doesn't hide the pane; focusing another app's window does.
  // Switched to another app (Cmd-Tab, a click) that has windows of its own: known at once
  // from the activation, before the window order catches up. Menu bar apps have none.
  func otherAppInFront() -> Bool {
    guard let app = NSWorkspace.shared.frontmostApplication,
          app.bundleIdentifier != zedID, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                kCGNullWindowID) as? [[String: Any]] else { return false }
    return list.contains { w in
      (w[kCGWindowLayer as String] as? Int) == 0 && (w[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier
        && ((w[kCGWindowBounds as String] as? [String: CGFloat])?["Width"] ?? 0) >= 50
    }
  }

  // Zed's window and tab changes, as they happen (the timer is only a backstop)
  var zedObserver: AXObserver?
  func watchZed() {
    guard zedObserver == nil, AXIsProcessTrusted(), let zed = zedApp() else { return }
    var obs: AXObserver?
    let callback: AXObserverCallback = { _, _, note, ctx in
      let me = Unmanaged<Delegate>.fromOpaque(ctx!).takeUnretainedValue()
      me.update(zedActivated: (note as String) == kAXApplicationActivatedNotification)
    }
    guard AXObserverCreate(zed.processIdentifier, callback, &obs) == .success, let obs else { return }
    let app = AXUIElementCreateApplication(zed.processIdentifier)
    let ctx = Unmanaged.passUnretained(self).toOpaque()
    for n in [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXTitleChangedNotification,
              kAXApplicationActivatedNotification, kAXApplicationDeactivatedNotification] {
      AXObserverAddNotification(obs, app, n as CFString, ctx)
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
    zedObserver = obs
  }

  func zedWindowInFront() -> Bool {
    let me = ProcessInfo.processInfo.processIdentifier
    let zed = zedApp()?.processIdentifier
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                kCGNullWindowID) as? [[String: Any]] else { return true }
    for w in list {  // front to back
      guard (w[kCGWindowLayer as String] as? Int) == 0,
            let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me else { continue }
      if let b = w[kCGWindowBounds as String] as? [String: CGFloat], (b["Width"] ?? 0) < 50 || (b["Height"] ?? 0) < 50 {
        continue  // invisible helper windows
      }
      return pid == zed
    }
    return false
  }

  // Hidden means transparent and click-through, not taken off screen: WebKit then keeps the
  // pages drawn, so showing again is instant (off screen it throws them away and redraws)
  var shown: Bool { pane.isVisible && pane.alphaValue > 0 }
  func setShown(_ on: Bool) {
    if !pane.isVisible { pane.orderFrontRegardless() }
    pane.alphaValue = on ? 1 : 0
    pane.ignoresMouseEvents = !on
  }

  func update(zedActivated: Bool = false) {
    watchZed()
    if closedSince != nil {  // closed: stays loaded (hidden) until Zed or the server goes
      if shown { setShown(false) }
      return
    }
    // Accessibility granted while running: move beside Zed now
    if !placedBesideZed && AXIsProcessTrusted() { layout() }
    let zedActive = zedActivated || (!otherAppInFront() && zedWindowInFront())
    // the window it belongs to is in front, on a Typst tab (without Accessibility we can't
    // tell: assume yes)
    var typst = true
    if let front = zedWindow() {
      let mine = besideZed.map { CFEqual($0, front) } ?? true, typ = onTypst(front)
      typst = mine && typ
      if typ, let file = axFile(front) {
        pickEngine(file)
        pages.zedShows(file)
      }
      // another Zed window with a Typst file: move beside that one, once it's stayed in front
      if !mine, typ, zedActive, placedBesideZed {
        if let m = moving, CFEqual(m, front) { return }
        moving = front
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
          guard let self, let m = self.moving else { return }
          self.moving = nil
          guard self.closedSince == nil, let now = zedWindow(), CFEqual(m, now), onTypst(now) else { return }
          self.widenZed()
          self.layout()
          self.update()
        }
      }
    }

    if zedActive && typst {
      if !shown { setShown(true) }
      if !followScreen() { keepZedBeside() }
    } else if shown {
      setShown(false)
    }

  }

  // While showing, Zed's right edge stays against the pane: shrink it if it grew over the
  // pane (Zed resizing itself, a maximise), widen it if a gap opened
  func keepZedBeside() {
    guard let win = besideZed, let z = axFrame(win), let screen = screenOf(z) else { return }
    // the pane's top and bottom follow Zed's window (it may still have been opening, or
    // since moved or resized, when the pane was placed)
    if let primary = NSScreen.screens.first {
      let y = primary.frame.height - z.maxY
      if abs(pane.frame.minY - y) > 1 || abs(pane.frame.height - z.height) > 1 {
        pane.setFrame(NSRect(x: pane.frame.minX, y: y, width: pane.frame.width, height: z.height), display: true)
      }
    }
    let edge = pane.frame.minX  // x means the same in AX and AppKit coordinates
    // and never squeeze Zed under a third of its screen
    guard z.minX < edge - 200, edge - z.minX >= screen.visibleFrame.width / 3, abs(z.maxX - edge) > 2 else { return }
    axSetWidth(win, z, edge - z.minX)
  }

  // SIGUSR2: keys go to the preview (opening it again if it was closed)
  func focusPreview() {
    if closedSince != nil { toggle() }
    update(zedActivated: true)
    guard shown else { return }
    pane.makeKey()
    pane.makeFirstResponder(pages)
  }

  func backToZed() {
    guard let zed = zedApp() else { return }
    NSApp.yieldActivation(to: zed)
    zed.activate()
    // Zed is usually still the active app (the pane doesn't activate this app), so that alone
    // leaves the keyboard here: taking the pane off screen and back (in one step, no flicker)
    // hands it to Zed's window
    if pane.isKeyWindow { pane.orderOut(nil); pane.orderFrontRegardless() }
  }

  func handleKey(_ e: NSEvent) -> Bool {
    guard e.modifierFlags.contains(.command) else { return false }
    switch e.charactersIgnoringModifiers {
    case "=", "+": pages.zoomBy(1.1)
    case "-": pages.zoomBy(1 / 1.1)
    case "0": pages.zoomBy(0)
    case "c" where pages.searchField == nil: pages.copySelection()
    case "w": if closedSince == nil { toggle() }  // close, staying loaded (like `space p`)
    case "q": NSApp.terminate(nil)
    default: return false
    }
    return true
  }

  // Quit once the engine (so Zed's Typst support) has been gone a while
  var connected = false
  var problem: String? { didSet { showLive(connected) } }  // why the pages aren't up to date
  func pickEngine(_ file: String? = zedWindow().flatMap(axFile)) {
    if fixedSocket != nil { return }
    let e = Engine.pick(Engine.all(), file: file, now: engine)?.socket
    if e != engine { engine = e; link.use(e) }
  }
  func checkEngine() {
    pickEngine()
    offline = connected ? 0 : offline + 1
    if offline >= quitAfterOffline { NSApp.terminate(nil) }
  }

  // ── Zed's theme ──
  var theme: (bg: String, fg: String)?
  var searchColors: [String: String] = [:]  // the theme's search highlights
  var themeStamp = ""

  func followTheme() {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    let settings = home + "/.config/zed/settings.json"
    let themeDirs = [home + "/.config/zed/themes"]
      + ((try? fm.contentsOfDirectory(atPath: home + "/Library/Application Support/Zed/extensions/installed")) ?? [])
      .map { home + "/Library/Application Support/Zed/extensions/installed/" + $0 + "/themes" }
    let files = [settings] + themeDirs.flatMap { d in
      ((try? fm.contentsOfDirectory(atPath: d)) ?? []).filter { $0.hasSuffix(".json") }.map { d + "/" + $0 }
    }
    let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    // only re-read when a file or the system appearance changed
    let stamp = files.map { f in
      "\((try? fm.attributesOfItem(atPath: f)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    }.joined(separator: ",") + "\(dark)"
    if stamp == themeStamp { return }
    themeStamp = stamp

    var name: String?
    if let text = try? String(contentsOfFile: settings, encoding: .utf8) {
      // "theme": "Name"  or  "theme": { "mode": "...", "light": "...", "dark": "..." }
      if let plain = capture(#""theme"\s*:\s*"([^"]+)""#, text) {
        name = plain
      } else if let obj = capture(#""theme"\s*:\s*\{([^}]*)\}"#, text) {
        let mode = capture(#""mode"\s*:\s*"([^"]+)""#, obj) ?? "system"
        let key = mode == "dark" || (mode == "system" && dark) ? "dark" : "light"
        name = capture(#"""# + key + #""\s*:\s*"([^"]+)""#, obj)
      }
    }
    var found: (bg: String, fg: String)?
    var search: [String: String] = [:]
    for f in files.dropFirst() {
      guard let data = fm.contents(atPath: f),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let themes = json["themes"] as? [[String: Any]]
      else { continue }
      for t in themes where t["name"] as? String == name {
        let style = t["style"] as? [String: Any] ?? [:]
        if let bg = style["editor.background"] as? String,
          let fg = (style["editor.foreground"] ?? style["text"]) as? String
        {
          found = (String(bg.prefix(7)), String(fg.prefix(7)))
        }
        for (key, name) in [("match", "search.match_background"), ("active", "search.active_match_background"),
                            ("edge", "text.accent"), ("edge", "border.focused")] where search[key] == nil {
          if let c = style[name] as? String, c.hasPrefix("#") { search[key] = c }
        }
      }
    }
    // a built-in theme (no file to read): plain colours for the system appearance
    theme = found ?? (dark ? ("#1e1f22", "#d6d6d6") : ("#ffffff", "#1a1a1a"))
    searchColors = search
    applyTheme()
  }

  func applyTheme() {
    guard let t = theme else { return }
    let c = { (k: String) in self.searchColors[k].flatMap(NSColor.init(hexa:)) }
    pages.theme(NSColor(hex: t.bg) ?? .windowBackgroundColor, ink: NSColor(hex: t.fg) ?? .textColor,
      match: c("match"), current: c("active"), accent: c("edge"))
    sendTheme()
  }
  func sendTheme() {
    guard let t = theme else { return }
    link.send(["type": "theme", "bg": t.bg, "fg": t.fg])
  }
}

// The corner radius of a standard window like Zed's (16 on macOS 26), from AppKit (private)
func windowCornerRadius() -> CGFloat {
  let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
    styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
  let key = "_cornerRadius"
  guard w.responds(to: NSSelectorFromString(key)), let r = w.value(forKey: key) as? CGFloat, r > 0 else { return 16 }
  return r
}

// First capture group of a regex match, or nil
func capture(_ pattern: String, _ text: String) -> String? {
  guard let re = try? NSRegularExpression(pattern: pattern),
    let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
    let r = Range(m.range(at: 1), in: text)
  else { return nil }
  return String(text[r])
}

extension NSColor {
  // #rrggbb or #rrggbbaa
  convenience init?(hexa: String) {
    guard let c = NSColor(hex: hexa) else { return nil }
    let a = hexa.count >= 9 ? UInt32(hexa.dropFirst(7).prefix(2), radix: 16) ?? 255 : 255
    self.init(cgColor: c.withAlphaComponent(CGFloat(a) / 255).cgColor)
  }

  convenience init?(hex: String) {
    guard hex.count >= 7, let v = UInt32(hex.dropFirst().prefix(6), radix: 16) else { return nil }
    self.init(
      srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
      blue: CGFloat(v & 0xff) / 255, alpha: 1)
  }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)  // no Dock icon, menu bar or Cmd-Tab entry
app.run()
