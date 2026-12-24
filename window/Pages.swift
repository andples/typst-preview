// The pages: one layer each, holding its finished picture. Scrolling only moves them.
import AppKit

final class Pages: NSScrollView {
  final class Sheet: NSView {
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  }

  let link: Link
  var onBack: () -> Void = {}  // the keyboard back to Zed
  private let sheet = Sheet()
  private var sizes: [CGSize] = []  // in points on paper
  private var layers: [CALayer] = []
  private var asked: [Int] = []
  private var zoom: CGFloat = 1
  private var paper = NSColor.white
  private let gap: CGFloat = 10

  // ── Highlights: boxes over the pages, in points on paper ──
  struct Box: Equatable {
    let page: Int, rect: CGRect
    init(_ v: [Double]) { page = Int(v[0]); rect = CGRect(x: v[1], y: v[2], width: v[3], height: v[4]) }
  }
  struct Marks {
    var query = "", matches: [[Box]] = [], current = -1, selection: [Box] = [], hover: Box?
  }
  private var marks = Marks()
  private(set) var selected = ""
  // the theme's, set by theme()
  private var matchColor = NSColor.systemYellow.withAlphaComponent(0.3)
  private var currentColor = NSColor.systemOrange.withAlphaComponent(0.45)
  private var accent = NSColor.controlAccentColor
  private var ink = NSColor.black
  private var overlays: [CAShapeLayer] = []  // hover, selection, matches, current match

  init(link: Link) {
    self.link = link
    super.init(frame: .zero)
    wantsLayer = true
    sheet.wantsLayer = true
    documentView = sheet
    hasVerticalScroller = false
    hasHorizontalScroller = false
    verticalScrollElasticity = .none
    horizontalScrollElasticity = .none
    automaticallyAdjustsContentInsets = false
    contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: contentView, queue: nil) {
      [unowned self] _ in
      ask()
      scrolled()
    }
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { fatalError() }

  // ── From the engine ──
  func connected(_ first: () -> Void = {}) {  // first: the theme, before any page is drawn
    asked = []
    link.send(["type": "hello"])
    first()
    ask()
  }

  func receive(_ m: [String: Any], _ image: IOSurface?) {
    switch m["type"] as? String {
    case "opening": if let f = m["file"] as? String { open(f) }
    case "layout":
      let new = (m["pages"] as? [[Double]] ?? []).map { CGSize(width: $0[0], height: $0[1]) }
      if let f = m["file"] as? String, f != file { open(f) }
      if new != sizes { keepingPlace { sizes = new; arrange() } }
      if fresh { fresh = false; jump(to: 0) }
    case "page":
      guard let i = m["page"] as? Int, i < layers.count else { return }
      still { layers[i].contents = image }
      pictures[i] = image
      changed()
    case "drop":
      still { for i in m["pages"] as? [Int] ?? [] where i < layers.count { layers[i].contents = nil; pictures[i] = nil } }
    case "follow", "goto":
      guard let i = m["page"] as? Int, i < layers.count, let y = m["y"] as? Double else { return }
      let at = layers[i].frame.minY + y * layers[i].frame.width / sizes[i].width, v = contentView.bounds
      if m["type"] as? String == "goto" || at < v.minY + 40 || at > v.maxY - 40 { glide(to: at - v.height / 3) }
    case "matches":
      if m["q"] as? String == marks.query { found((m["list"] as? [[[Double]]] ?? []).map { $0.map(Box.init) }) }
    case "selection":
      selected = m["text"] as? String ?? ""
      marks.selection = (m["rects"] as? [[Double]] ?? []).map(Box.init)
      paint()
    case "hover":
      let b = (m["rect"] as? [Double]).map(Box.init)
      if hovering, b != marks.hover { marks.hover = b; paint() }
    case "compiled": if !selected.isEmpty { deselect() }  // it may have moved
    case "url":
      if let u = (m["url"] as? String).flatMap(URL.init(string:)), ["http", "https", "mailto"].contains(u.scheme) { NSWorkspace.shared.open(u) }
    default: break
    }
  }

  // ── The same pages next time, before the engine has compiled anything (Kept.swift) ──
  private var file = ""
  private var pictures: [Int: IOSurface] = [:]
  private var look: String?  // of the pictures: they're drawn in the theme's colours
  private var fresh = false  // a document with nothing kept: start at the top
  private var unsaved: DispatchWorkItem?
  private static let saving = DispatchQueue(label: "kept pages", qos: .utility)

  private func open(_ f: String) {
    if f == file { return }
    save()
    file = f
    // (when it was only just saved, that comes first)
    guard let old = Self.saving.sync(execute: { Kept.load(f, look: look) }) else {
      pictures = [:]  // what's showing isn't this document
      fresh = true
      return
    }
    fresh = false
    pictures = old.pictures
    sizes = old.sizes
    arrange()
    still { for (i, l) in layers.enumerated() { l.contents = pictures[i] } }
    guard !layers.isEmpty else { return }
    let i = min(old.page, layers.count - 1)
    target = nil
    jump(to: layers[i].frame.minY + old.y * layers[i].frame.width / sizes[i].width)
  }

  /// Kept once nothing has moved or changed for a few seconds, and when it closes.
  private func changed() {
    unsaved?.cancel()
    let w = DispatchWorkItem { [weak self] in self?.save() }
    unsaved = w
    DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
  }
  func save(wait: Bool = false) {
    defer { if wait { Self.saving.sync {} } }
    guard let u = unsaved else { return }
    u.cancel()
    unsaved = nil
    guard !file.isEmpty, let look, !pictures.isEmpty else { return }
    let top = contentView.bounds.minY, i = layers.lastIndex { $0.frame.minY <= top } ?? 0
    let y = (top - layers[i].frame.minY) * sizes[i].width / layers[i].frame.width
    let k = Kept(file: file, y: y, page: i, sizes: sizes, pictures: pictures.filter { $0.key < sizes.count }, look: look)
    Self.saving.async { k.save() }
  }

  // ── Layout: every page as wide as the pane, times the zoom ──
  private var scale: CGFloat { window?.backingScaleFactor ?? 2 }
  private var pixels: Int { Int((bounds.width * zoom * scale).rounded()) }

  private func arrange() {
    guard bounds.width > 0 else { return }
    still {
      while layers.count > sizes.count { layers.removeLast().removeFromSuperlayer(); pictures[layers.count] = nil }
      while layers.count < sizes.count {
        let l = CALayer()
        l.contentsGravity = .resize
        sheet.layer!.insertSublayer(l, at: 0)  // under the highlights
        layers.append(l)
      }
      let w = CGFloat(pixels) / scale
      var y: CGFloat = 0
      for (l, s) in zip(layers, sizes) {
        // whole pixels, as the engine draws them: sharp text
        let h = (CGFloat(pixels) * s.height / s.width).rounded() / scale
        l.frame = CGRect(x: 0, y: y, width: w, height: h)
        l.backgroundColor = paper.cgColor
        y += h + gap
      }
      sheet.frame = CGRect(x: 0, y: 0, width: max(w, bounds.width), height: max(y - gap, bounds.height))
    }
    paint()
    ask()
  }

  private func paint() {
    if overlays.isEmpty {
      overlays = (0..<4).map { _ in
        let l = CAShapeLayer()
        l.zPosition = 1
        sheet.layer!.addSublayer(l)
        return l
      }
    }
    // only near the view: a common letter can match thousands of times
    let near = contentView.bounds.insetBy(dx: 0, dy: -contentView.bounds.height)
    painted = contentView.bounds.minY
    let path = { (boxes: [Box], grow: CGFloat) -> CGPath in
      let p = CGMutablePath()
      for b in boxes {
        guard let r = self.place(b)?.insetBy(dx: -grow, dy: -grow), r.intersects(near) else { continue }
        p.addRoundedRect(in: r, cornerWidth: min(3, r.width / 2, r.height / 2), cornerHeight: min(3, r.width / 2, r.height / 2))
      }
      return p
    }
    still {
      let current = marks.matches.indices.contains(marks.current) ? marks.matches[marks.current] : []
      let paths = [path(marks.hover.map { [$0] } ?? [], 2), path(marks.selection, 0),
        path(marks.matches.enumerated().filter { $0.offset != marks.current }.flatMap { $0.element }, 1), path(current, 1)]
      let colors = [accent.withAlphaComponent(0.16), accent.withAlphaComponent(0.35), matchColor, currentColor]
      for (l, (p, c)) in zip(overlays, zip(paths, colors)) { l.path = p; l.fillColor = c.cgColor }
      overlays[3].strokeColor = accent.cgColor
      overlays[3].lineWidth = 1
    }
  }
  private var painted: CGFloat = 0

  private func place(_ b: Box) -> CGRect? {
    guard b.page < layers.count else { return nil }
    let f = layers[b.page].frame, k = f.width / sizes[b.page].width
    return CGRect(x: f.minX + b.rect.minX * k, y: f.minY + b.rect.minY * k, width: b.rect.width * k, height: b.rect.height * k)
  }

  // The same words stay at the top when the pages change size
  private func keepingPlace(_ change: () -> Void) {
    let top = contentView.bounds.minY
    let i = layers.lastIndex { $0.frame.minY <= top }
    let part = i.map { (top - layers[$0].frame.minY) / max(layers[$0].frame.height, 1) } ?? 0
    change()
    if let i, i < layers.count { jump(to: layers[i].frame.minY + part * layers[i].frame.height) }
  }

  override func setFrameSize(_ s: NSSize) {
    let old = frame.size
    super.setFrameSize(s)
    if s != old { keepingPlace { arrange() }; placeBar() }
  }
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    keepingPlace { arrange() }
  }

  // Tell the engine what's on view: it draws these pages first
  private func ask() {
    guard !layers.isEmpty || asked.isEmpty, bounds.width > 0 else { return }
    let v = contentView.bounds
    let first = layers.firstIndex { $0.frame.maxY >= v.minY } ?? 0
    let last = max(first, layers.lastIndex { $0.frame.minY <= v.maxY } ?? 0)
    let now = [pixels, first, last]
    if now == asked { return }
    asked = now
    link.send(["type": "view", "width": pixels, "first": first, "last": last])
  }

  func theme(_ bg: NSColor, ink fg: NSColor = .black, match: NSColor? = nil, current: NSColor? = nil, accent edge: NSColor? = nil) {
    paper = bg
    ink = fg
    let new = [bg, fg].map { c in
      let c = c.usingColorSpace(.sRGB) ?? c
      return String(format: "%.0f,%.0f,%.0f", c.redComponent * 255, c.greenComponent * 255, c.blueComponent * 255)
    }.joined(separator: " ")
    if look != new, look != nil { unsaved?.cancel(); unsaved = nil }  // these pictures have the old colours
    look = new
    // over the text, so see-through
    let soft = { (c: NSColor, most: CGFloat) in c.withAlphaComponent(min(c.alphaComponent, most)) }
    if let match { matchColor = soft(match, 0.35) }
    if let current { currentColor = soft(current, 0.45) }
    if let edge { accent = edge.withAlphaComponent(1) }
    if !overlays.isEmpty { paint() }
    backgroundColor = bg
    sheet.layer?.backgroundColor = bg.cgColor
    still { for l in layers { l.backgroundColor = bg.cgColor } }
  }
  func setZoom(_ z: CGFloat) {
    zoom = min(max(z, 0.25), 4)
    keepingPlace { arrange() }
  }
  func zoomBy(_ f: CGFloat) { setZoom(f == 0 ? 1 : zoom * f) }

  private func still(_ f: () -> Void) {  // no fading or sliding layers
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    f()
    CATransaction.commit()
  }

  // ── Mouse: click to jump, drag or double-click to select ──
  private var pressed: NSPoint?
  private var dragging = false
  override func hitTest(_ p: NSPoint) -> NSView? {
    guard let v = super.hitTest(p) else { return nil }
    return bar.map { v.isDescendant(of: $0) } == true ? v : self
  }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseDown(with e: NSEvent) {
    pressed = sheet.convert(e.locationInWindow, from: nil)
    dragging = false
    if e.clickCount == 2, let p = pressed, let at = onPaper(p) { select(["from": at, "to": at, "word": true]) }
  }
  override func mouseDragged(with e: NSEvent) {
    guard let a = pressed else { return }
    sheet.autoscroll(with: e)
    let b = sheet.convert(e.locationInWindow, from: nil)
    if !dragging, hypot(a.x - b.x, a.y - b.y) < 4 { return }
    dragging = true
    if let from = onPaper(a), let to = onPaper(b) { select(["from": from, "to": to]) }
  }
  override func mouseUp(with e: NSEvent) {
    defer { pressed = nil }
    guard !dragging, e.clickCount == 1, let p = pressed else { return }
    if !selected.isEmpty { deselect(); return }  // the first click only clears the selection
    // a double-click selects, so wait to see if this is one
    let at = Date()
    lastClick = at
    DispatchQueue.main.asyncAfter(deadline: .now() + min(NSEvent.doubleClickInterval, 0.25)) { [weak self] in
      if let self, self.lastClick == at, self.selected.isEmpty { self.click(at: p) }
    }
  }
  private var lastClick = Date.distantPast

  private func select(_ m: [String: Any]) {
    lastClick = .distantPast
    marks.hover = nil
    link.send(m.merging(["type": "select"]) { a, _ in a })
  }
  func deselect() { selected = ""; marks.selection = []; paint() }
  func copySelection() {
    guard !selected.isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(selected, forType: .string)
  }

  /// A place in the window as a page and points on paper; between pages, the nearest page.
  private func onPaper(_ p: NSPoint) -> [String: Any]? {
    let off = { (l: CALayer) in max(l.frame.minY - p.y, p.y - l.frame.maxY, 0) }
    guard let i = layers.indices.min(by: { off(layers[$0]) < off(layers[$1]) }) else { return nil }
    let f = layers[i].frame, k = sizes[i].width / f.width
    return ["page": i, "x": (p.x - f.minX) * k, "y": (min(max(p.y, f.minY), f.maxY) - f.minY) * k]
  }
  func click(at p: NSPoint) {
    guard layers.contains(where: { $0.frame.contains(p) }), let at = onPaper(p) else { return }
    link.send(at.merging(["type": "click"]) { a, _ in a })
  }

  // What a click would go to. Not while scrolling: it would flicker over every line passing by
  private var hovering = false
  private var moving: DispatchWorkItem?
  override func mouseMoved(with e: NSEvent) { hover() }
  override func mouseEntered(with e: NSEvent) { hover() }
  override func mouseExited(with e: NSEvent) { unhover() }
  private func hover() {
    guard moving == nil, let w = window, w.alphaValue > 0 else { return }
    let p = sheet.convert(w.mouseLocationOutsideOfEventStream, from: nil)
    guard contentView.bounds.contains(p), selected.isEmpty, !dragging, let at = onPaper(p) else { return unhover() }
    hovering = true
    link.send(at.merging(["type": "hover"]) { a, _ in a })
  }
  private func unhover() {
    hovering = false
    if marks.hover != nil { marks.hover = nil; paint() }
  }
  private func scrolled() {
    if !pictures.isEmpty { changed() }
    unhover()
    if abs(contentView.bounds.minY - painted) > contentView.bounds.height / 2, !marks.matches.isEmpty || !marks.selection.isEmpty { paint() }
    moving?.cancel()
    let done = DispatchWorkItem { [weak self] in self?.moving = nil; self?.hover() }
    moving = done
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: done)
  }

  // ── Search ──
  private var bar: SearchBar?
  private var before: (marks: Marks, y: CGFloat)?  // to go back to on Esc
  private var seeking = false  // a new search: go to the first match from here

  func openSearch() {
    guard bar == nil else { return }
    before = (marks, contentView.bounds.minY)
    let b = SearchBar(paper: paper, ink: ink)
    b.onType = { [unowned self] in search($0) }
    b.onDone = { [unowned self] keep in closeSearch(keep: keep) }
    addSubview(b)
    bar = b
    placeBar()
    window?.makeFirstResponder(b.field)
  }
  private func placeBar() { bar?.frame = NSRect(x: 12, y: isFlipped ? bounds.height - 44 : 12, width: bounds.width - 24, height: 32) }
  func closeSearch(keep: Bool) {
    guard let b = bar else { return }
    bar = nil
    b.removeFromSuperview()
    if !keep, let old = before {
      marks.query = old.marks.query
      marks.matches = old.marks.matches
      marks.current = old.marks.current
      link.send(["type": "search", "q": marks.query])
      target = nil
      jump(to: old.y)
      paint()
    }
    before = nil
    window?.makeFirstResponder(self)
  }
  private func search(_ q: String) {
    marks.query = q
    marks.current = -1
    seeking = true
    link.send(["type": "search", "q": q])
    if q.trimmingCharacters(in: .whitespaces).isEmpty { marks.matches = []; paint(); bar?.count("", none: false) }
  }
  private func found(_ list: [[Box]]) {
    marks.matches = list.filter { !$0.isEmpty }
    if seeking {
      seeking = false
      let from = before?.y ?? contentView.bounds.minY
      let first = marks.matches.firstIndex { (place($0[0])?.minY ?? 0) >= from } ?? 0
      go(to: first)
    } else {  // the text changed: stay on the match
      marks.current = min(marks.current, marks.matches.count - 1)
      paint()
    }
    let n = marks.matches.count
    if !marks.query.isEmpty { bar?.count(n == 0 ? "no match" : "\(marks.current + 1)/\(n)", none: n == 0) }
  }
  private func go(to i: Int) {
    let n = marks.matches.count
    guard n > 0 else { paint(); return }
    marks.current = (i % n + n) % n
    paint()
    guard let r = place(marks.matches[marks.current][0]) else { return }
    let v = contentView.bounds
    if r.minY < v.minY + 60 || r.maxY > v.maxY - 60 { glide(to: r.minY - v.height / 3) }
  }
  private func clearSearch() {
    marks = Marks()
    selected = ""
    link.send(["type": "search", "q": ""])
    paint()
  }

  // ── Keys: vim's, as in LocalView ──
  override var acceptsFirstResponder: Bool { true }
  private var g = false, leader = false
  private var held: [Direction: CFTimeInterval] = [:]
  private var target: CGFloat?
  private var ticker: CADisplayLink?
  private var last: CFTimeInterval = 0
  enum Direction { case up, down, left, right }

  static func direction(_ e: NSEvent) -> Direction? {
    switch e.specialKey {
    case .upArrow?: return .up
    case .downArrow?: return .down
    case .leftArrow?: return .left
    case .rightArrow?: return .right
    default: break
    }
    switch e.charactersIgnoringModifiers {
    case "k": return .up
    case "j": return .down
    case "h": return .left
    case "l": return .right
    default: return nil
    }
  }

  override func keyDown(with e: NSEvent) {
    let k = e.charactersIgnoringModifiers ?? "", page = contentView.bounds.height
    if leader { leader = false; if k == "v" { onBack() }; return }
    let wasG = g
    g = false
    if e.modifierFlags.contains(.control) {
      switch k {
      case "f": glide(by: page * 0.9)
      case "b": glide(by: -page * 0.9)
      case "d": glide(by: page / 2)
      case "u": glide(by: -page / 2)
      case "e": glide(by: 70)
      case "y": glide(by: -70)
      default: break
      }
      return
    }
    if let d = Self.direction(e) {
      if e.isARepeat { return }
      held[d] = CACurrentMediaTime()
      if d == .down { glide(by: 70) } else if d == .up { glide(by: -70) }
      run()
      return
    }
    switch k {
    case " ": leader = true
    case "d": glide(by: page / 2)
    case "u": glide(by: -page / 2)
    case "g": if wasG { glide(to: 0) } else { g = true }
    case "G": glide(to: .greatestFiniteMagnitude)
    case "/": openSearch()
    case "n": go(to: marks.current + 1)
    case "N": go(to: marks.current - 1)
    case "y": copySelection(); deselect()
    case "\u{1b}", "q": clearSearch(); onBack()
    case "\r":  // to the match, or the middle of the view, in Zed
      let m = marks.matches.indices.contains(marks.current) ? place(marks.matches[marks.current][0]) : nil
      click(at: m.map { NSPoint(x: $0.minX + min($0.width / 2, 4), y: $0.midY) } ?? NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY))
      clearSearch()
      onBack()
    default: break
    }
  }
  override func keyUp(with e: NSEvent) { if let d = Self.direction(e) { held[d] = nil } }
  override func resignFirstResponder() -> Bool { release(); return true }
  func release() { held = [:]; leader = false; g = false }
  override func scrollWheel(with e: NSEvent) { target = nil; super.scrollWheel(with: e) }

  // ── Smooth scrolling, at the display's own rate ──
  private func clamp(_ y: CGFloat) -> CGFloat { min(max(y, 0), max(sheet.frame.height - contentView.bounds.height, 0)) }
  private func jump(to y: CGFloat, x: CGFloat? = nil) {
    let maxX = max(sheet.frame.width - contentView.bounds.width, 0)
    contentView.scroll(to: NSPoint(x: min(max(x ?? contentView.bounds.minX, 0), maxX), y: clamp(y)))
    reflectScrolledClipView(contentView)
  }
  func glide(by d: CGFloat) { glide(to: (target ?? contentView.bounds.minY) + d) }
  func glide(to y: CGFloat) { target = clamp(y); run() }
  private func run() {
    if ticker != nil { return }
    last = 0
    ticker = displayLink(target: self, selector: #selector(tick))
    ticker?.add(to: .main, forMode: .common)
  }
  @objc private func tick(_ l: CADisplayLink) {
    let now = l.timestamp, dt = last == 0 ? 1 / 60 : min(now - last, 0.05)
    last = now
    let on = { (d: Direction) -> CGFloat in self.held[d].map { CACurrentMediaTime() - $0 > 0.16 ? 1 : 0 } ?? 0 }
    let dy = on(.down) - on(.up), dx = on(.right) - on(.left), at = contentView.bounds.origin
    if dy != 0 || dx != 0 {
      target = nil
      jump(to: at.y + dy * 1100 * dt, x: at.x + dx * 1100 * dt)
    } else if let t = target {
      let d = t - at.y
      if abs(d) < 0.5 { jump(to: t); target = nil } else { jump(to: at.y + d * (1 - exp(-dt / 0.07))) }
      if target != nil, contentView.bounds.minY == at.y { jump(to: t); target = nil }  // less than a pixel left
    }
    if held.isEmpty && target == nil { ticker?.invalidate(); ticker = nil }
  }

  /// For tests: pages on view that have no picture yet.
  var blanks: Int { layers.filter { $0.frame.intersects(contentView.bounds) && $0.contents == nil }.count }
  var pageCount: Int { layers.count }
  var boxes: Int { overlays.filter { $0.path?.isEmpty == false }.count }
  var matchCount: Int { marks.matches.count }
  var currentInView: Bool { marks.matches.indices.contains(marks.current) && place(marks.matches[marks.current][0]).map(contentView.bounds.intersects) == true }
  var searchField: NSTextField? { bar?.field }
}

// Along the bottom, as in vim: Enter keeps the matches, Esc goes back to where you were
final class SearchBar: NSView, NSTextFieldDelegate {
  let field = NSTextField()
  private let tally = NSTextField(labelWithString: "")
  private let ink: NSColor
  var onType: (String) -> Void = { _ in }
  var onDone: (Bool) -> Void = { _ in }

  init(paper: NSColor, ink: NSColor) {
    self.ink = ink
    super.init(frame: .zero)
    wantsLayer = true
    layer?.zPosition = 10
    layer?.backgroundColor = paper.cgColor
    layer?.cornerRadius = 8
    layer?.borderWidth = 1
    layer?.borderColor = ink.withAlphaComponent(0.27).cgColor
    let slash = NSTextField(labelWithString: "/")
    for f in [slash, field, tally] {
      f.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
      f.textColor = ink
      f.translatesAutoresizingMaskIntoConstraints = false
      addSubview(f)
      f.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
    }
    tally.alphaValue = 0.6
    tally.setContentCompressionResistancePriority(.required, for: .horizontal)
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.delegate = self
    NSLayoutConstraint.activate([
      slash.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
      field.leadingAnchor.constraint(equalTo: slash.trailingAnchor, constant: 4),
      field.trailingAnchor.constraint(equalTo: tally.leadingAnchor, constant: -8),
      tally.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
    ])
    field.setContentHuggingPriority(.defaultLow, for: .horizontal)
  }
  required init?(coder: NSCoder) { fatalError() }

  func count(_ s: String, none: Bool) {
    tally.stringValue = s
    field.textColor = none ? .systemRed : ink
  }
  func controlTextDidChange(_ n: Notification) { onType(field.stringValue) }
  func control(_ c: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
    if s == #selector(NSResponder.insertNewline(_:)) { onDone(true); return true }
    if s == #selector(NSResponder.cancelOperation(_:)) { onDone(false); return true }
    return false
  }
}
