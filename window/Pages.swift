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
      sharpen()
      scrolled()
    }
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
      owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { fatalError() }

  // ── From the engine ──
  func connected(_ first: () -> Void = {}) {  // first: the theme, before any page is drawn
    asked = []
    sharp = .null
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
    case "detail": gotDetail(m, image)
    case "drop":
      still { for i in m["pages"] as? [Int] ?? [] where i < layers.count { layers[i].contents = nil; pictures[i] = nil } }
    case "follow", "goto":
      guard let i = m["page"] as? Int, i < layers.count, let y = m["y"] as? Double else { return }
      let at = layers[i].frame.minY + y * layers[i].frame.width / sizes[i].width, v = contentView.bounds
      if m["type"] as? String == "goto" { remember() }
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
    case "map":
      rawMap = m
      map = [:]
      headings = (m["headings"] as? [[Any]] ?? []).compactMap {
        guard $0.count == 4, let level = $0[0] as? Int, let title = $0[1] as? String, let p = $0[2] as? Int, let y = $0[3] as? Double else { return nil }
        return Heading(level: level, title: title, place: Place(page: p, y: y))
      }
      if arriving { arriving = false; alignToZed() }
    case "cursor":
      if let f = m["file"] as? String, let l = m["line"] as? Int { zedCursor(f, l) }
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
    rawMap = [:]
    map = [:]
    headings = []
    behind = []
    ahead = []
    placeMarks = [:]
    arriving = true
    // (when it was only just saved, that comes first)
    let later = { [weak self] (some: [Int: IOSurface]) in
      guard let self, self.file == f else { return }
      // only where there's nothing newer
      self.still { for (i, p) in some where i < self.layers.count && self.pictures[i] == nil { self.pictures[i] = p; self.layers[i].contents = p } }
    }
    guard let old = Self.saving.sync(execute: { Kept.load(f, look: look, later: later) }) else {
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

  // ── Places on the pages, and going between them ──
  struct Place { var page: Int, y: Double }  // in points on paper
  struct Heading { let level: Int, title: String, place: Place }
  private(set) var headings: [Heading] = []
  private var behind: [Place] = [], ahead: [Place] = []  // ctrl-o, ctrl-i
  private var placeMarks: [String: Place] = [:]

  private func down(_ p: Place) -> CGFloat {
    guard !layers.isEmpty else { return 0 }
    let i = min(max(p.page, 0), layers.count - 1)
    return layers[i].frame.minY + p.y * layers[i].frame.width / sizes[i].width
  }
  private var here: Place {
    let y = target ?? contentView.bounds.minY, i = layers.lastIndex { $0.frame.minY <= y + 1 } ?? 0
    guard i < layers.count else { return Place(page: 0, y: 0) }
    return Place(page: i, y: (y - layers[i].frame.minY) * sizes[i].width / layers[i].frame.width)
  }
  /// Before a jump, so ctrl-o comes back.
  private func remember() {
    if let l = behind.last, abs(down(l) - down(here)) < 20 { return }
    behind = behind.suffix(99) + [here]
    ahead = []
  }
  private func leap(to y: CGFloat) { remember(); glide(to: y) }
  private func back() { if let p = behind.popLast() { ahead.append(here); glide(to: down(p)) } }
  private func forward() { if let p = ahead.popLast() { behind.append(here); glide(to: down(p)) } }

  /// The nth heading on from here (back if negative), of this level or above it.
  private func heading(_ n: Int, level: Int) {
    let at = down(here), tops = headings.filter { $0.level <= level }.map { down($0.place) - 24 }.sorted()
    let list = n > 0 ? tops.filter { $0 > at + 4 } : tops.filter { $0 < at - 4 }.reversed()
    if let y = list.prefix(abs(n)).last { leap(to: y) }
  }
  private func page(_ n: Int) { leap(to: layers.isEmpty ? 0 : layers[min(max(n, 0), layers.count - 1)].frame.minY) }

  // ── Following Zed: the top of its view at the top of this one ──
  /// Whether to. The app keeps it between runs.
  var following = true { didSet { if following != oldValue { onFollowing(following) } } }
  var onFollowing: (Bool) -> Void = { _ in }
  /// Where Zed's view of a file is.
  var zedTop: (String) -> ZedView.Top? = { _ in nil }
  private var zedFile: String?  // the last one seen in front
  private var rawMap: [String: Any] = [:]
  private var map: [String: [(line: Double, place: Place)]] = [:]
  private var arriving = false  // a document just opened: go to Zed's place once there's a map
  private var pausedUntil = 0.0

  /// How far down a line of a source file is. Between lines with text, in proportion.
  private func down(_ file: String, _ line: Double) -> CGFloat? {
    if map[file] == nil {
      guard let raw = (rawMap["files"] as? [String: Any])?[file] as? [[Double]] else { return nil }
      var list: [(line: Double, place: Place)] = []
      for v in raw where list.last?.line != v[0] { list.append((v[0], Place(page: Int(v[2]), y: v[3]))) }
      map[file] = list
    }
    guard let list = map[file], !list.isEmpty else { return nil }
    var a = 0, b = list.count  // the first after it
    while a < b { let m = (a + b) / 2; if list[m].line > line { b = m } else { a = m + 1 } }
    if a == 0 { return down(list[0].place) }
    let from = list[a - 1], y = down(from.place)
    guard a < list.count else { return y }
    let to = down(list[a].place)
    // the next can be higher up: in the next column
    return to <= y ? y : y + (to - y) * (line - from.line) / (list[a].line - from.line)
  }

  /// Not while this has the keyboard, or just after a click here moved Zed.
  private var minding: Bool { following && window?.isKeyWindow != true && CACurrentMediaTime() > pausedUntil }

  func zedScrolled(_ t: ZedView.Top) {
    zedFile = t.file
    if minding { align(t) }
  }
  private func align(_ t: ZedView.Top) {
    if let y = down(t.file, t.line) { glide(to: y - 24) }
  }
  private func zedCursor(_ f: String, _ line: Int) {
    zedFile = f
    guard minding, let y = down(f, Double(line)) else { return }
    // Zed's scroll put the view in place; this is for when the cursor is still off it
    let top = target ?? contentView.bounds.minY, h = contentView.bounds.height
    if y < top + 8 || y > top + h - 48 { glide(to: y - h / 3) }
  }
  /// The file in front in Zed.
  func zedShows(_ f: String) {
    guard f != zedFile else { return }
    zedFile = f
    if minding { alignToZed() }
  }
  private func alignToZed(asked: Bool = false) {
    guard asked || minding, let t = zedTop(zedFile ?? file) ?? zedTop(file) else { return }
    align(t)
  }

  // ── Notes, the keys and the contents ──
  private var overlay: Overlay?
  private var listing: Int?  // the contents are open, on this heading
  private func text(_ s: String, _ size: CGFloat = 14) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular), .foregroundColor: ink])
  }
  private func show(_ t: NSAttributedString, low: Bool = false) {
    closeOverlay()
    let o = Overlay(t, paper: paper, ink: ink)
    addSubview(o)
    o.place(in: bounds.size, flipped: isFlipped, low: low)
    overlay = o
  }
  func closeOverlay() { overlay?.removeFromSuperview(); overlay = nil; listing = nil }
  private func note(_ s: String) {
    show(text(s), low: true)
    let mine = overlay
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in if let self, self.overlay === mine { self.closeOverlay() } }
  }
  private func list(_ i: Int) {
    guard !headings.isEmpty else { return note("no headings") }
    let i = min(max(i, 0), headings.count - 1), fit = max(Int(bounds.height / 18) - 6, 5)
    let from = min(max(i - fit / 2, 0), max(headings.count - fit, 0)), out = NSMutableAttributedString()
    for n in from..<min(from + fit, headings.count) {
      let h = headings[n], title = String(repeating: "  ", count: h.level - 1) + h.title
      let line = NSMutableAttributedString(attributedString: text((n == i ? "› " : "  ") + String(title.prefix(56)).padding(toLength: 58, withPad: " ", startingAt: 0)
        + String(format: "%3d", h.place.page + 1) + (n == min(from + fit, headings.count) - 1 ? "" : "\n")))
      if n == i { line.addAttribute(.backgroundColor, value: accent.withAlphaComponent(0.3), range: NSRange(location: 0, length: line.length)) }
      out.append(line)
    }
    show(out)
    listing = i
  }

  // ── Layout: every page as wide as the pane, times the zoom ──
  private var scale: CGFloat { window?.backingScaleFactor ?? 2 }
  /// A page's width on view, in whole pixels once the zoom has settled.
  private var pageWidth: CGFloat { settling == nil ? (bounds.width * zoom * scale).rounded() / scale : bounds.width * zoom }
  /// What whole pages are drawn at: zoomed in, that stays the pane's width, and the part on view
  /// is drawn sharp on top (`detail`). A whole page at 4x would be 600 MB.
  private var pixels: Int { Int((bounds.width * min(settling == nil ? zoom : settledZoom, 1) * scale).rounded()) }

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
      let w = pageWidth, left = max((bounds.width - w) / 2, 0).rounded()
      var y: CGFloat = 0
      for (l, s) in zip(layers, sizes) {
        // whole pixels, as the engine draws them: sharp text
        let tall = w * s.height / s.width, h = settling == nil ? (tall * scale).rounded() / scale : tall
        l.frame = CGRect(x: left, y: y, width: w, height: h)
        l.backgroundColor = paper.cgColor
        y += h + gap
      }
      sheet.frame = CGRect(x: 0, y: 0, width: max(w, bounds.width), height: max(y - gap, bounds.height))
      for d in details { d.fit(layers) }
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
    if s != old { sharp = .null; keepingPlace { arrange() }; sharpen(); placeBar(); closeOverlay() }
  }
  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    sharp = .null
    keepingPlace { arrange() }
    sharpen()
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

  // ── Zoom: the pages grow at once, and are drawn sharp when it stops ──
  private final class Detail {
    let layer = CALayer(), page: Int, part: CGRect, id: Int  // part of the page, from 0 to 1
    init(page: Int, part: CGRect, id: Int, picture: IOSurface) {
      (self.page, self.part, self.id) = (page, part, id)
      layer.contents = picture
      layer.contentsGravity = .resize
      layer.zPosition = 0.5  // over the pages, under the highlights
    }
    func fit(_ pages: [CALayer]) {
      layer.isHidden = page >= pages.count
      if page < pages.count {
        let f = pages[page].frame
        layer.frame = CGRect(x: f.minX + part.minX * f.width, y: f.minY + part.minY * f.height, width: part.width * f.width, height: part.height * f.height)
      }
    }
  }
  private var details: [Detail] = [], arrived: [Detail] = []
  private var detailID = 0
  private var sharp = CGRect.null, shown = CGRect.null  // what the last request covers, and what there is
  private var settling: DispatchWorkItem?
  private var settledZoom: CGFloat = 1
  private var zoomGoal: (zoom: CGFloat, at: NSPoint)?

  /// Ask for the part on view, with some around it, drawn at its real size.
  private func sharpen() {
    guard settling == nil, zoomGoal == nil else { return }
    guard zoom > 1.001, !layers.isEmpty else {
      if detailID > 0, !sharp.isNull { sharp = .null; detailID += 1; link.send(["type": "detail"]); still { for d in details { d.layer.removeFromSuperlayer() } }; details = []; arrived = [] }
      return
    }
    let v = contentView.bounds
    // the next part before this one runs out
    if sharp.contains(v.insetBy(dx: -v.width * 0.05, dy: -v.height * 0.2).intersection(sheet.frame)) { return }
    let want = v.insetBy(dx: -v.width * 0.15, dy: -v.height * 0.4).intersection(sheet.frame)
    sharp = want
    arrived = []
    detailID += 1
    let full = layers[0].frame.width * scale
    let parts: [[Int]] = layers.indices.compactMap { i in
      let f = layers[i].frame, r = f.intersection(want)
      guard !r.isNull, r.width >= 1, r.height >= 1 else { return nil }
      let x = Int(((r.minX - f.minX) * scale).rounded(.down)), y = Int(((r.minY - f.minY) * scale).rounded(.down))
      return [i, x, y, min(Int((r.width * scale).rounded(.up)), Int(full) - x, 8192), min(Int((r.height * scale).rounded(.up)), Int(f.height * scale) - y, 8192)]
    }.filter { $0[3] > 0 && $0[4] > 0 }
    link.send(["type": "detail", "id": detailID, "width": Int(full.rounded()), "parts": parts])
  }
  private func gotDetail(_ m: [String: Any], _ picture: IOSurface?) {
    guard let picture, m["id"] as? Int == detailID, let i = m["page"] as? Int, i < sizes.count, let full = m["full"] as? Double,
      let x = m["x"] as? Double, let y = m["y"] as? Double, let of = m["of"] as? Int else { return }
    let tall = full * sizes[i].height / sizes[i].width
    arrived.append(Detail(page: i, part: CGRect(x: x / full, y: y / tall, width: Double(picture.width) / full, height: Double(picture.height) / tall), id: detailID, picture: picture))
    guard arrived.count >= of else { return }
    still {
      for d in arrived { sheet.layer!.addSublayer(d.layer); d.fit(layers) }
      for d in details { d.layer.removeFromSuperlayer() }
    }
    details = arrived
    arrived = []
    shown = sharp
  }

  /// Zoom, keeping what's at a point of the pane where it is.
  func zoomNow(_ z: CGFloat, at p: NSPoint) {
    let z = min(max(z, 0.25), 6), v = contentView.bounds
    guard !layers.isEmpty, z != zoom || settling == nil else { return }
    let on = NSPoint(x: v.minX + p.x, y: v.minY + p.y)
    let i = layers.lastIndex { $0.frame.minY <= on.y } ?? 0, f = layers[i].frame
    let part = CGPoint(x: (on.x - f.minX) / f.width, y: (on.y - f.minY) / f.height)
    settling?.cancel()
    let done = DispatchWorkItem { [weak self] in self?.settle() }
    settling = done
    zoom = z
    arrange()
    tell()
    let g = layers[i].frame
    place(NSPoint(x: g.minX + part.x * g.width - p.x, y: g.minY + part.y * g.height - p.y))
    if zoomGoal == nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: done) }
  }
  /// Exactly there, without rounding to whole points: it would shake.
  private func place(_ o: NSPoint) {
    let most = NSPoint(x: max(sheet.frame.width - contentView.bounds.width, 0), y: max(sheet.frame.height - contentView.bounds.height, 0))
    contentView.setBoundsOrigin(NSPoint(x: min(max(o.x, 0), most.x), y: min(max(o.y, 0), most.y)))
    reflectScrolledClipView(contentView)
  }
  private func settle() {
    settling?.cancel()
    settling = nil
    settledZoom = zoom
    sharp = .null
    shown = .null
    keepingPlace { arrange() }
    sharpen()
  }
  private var middle: NSPoint { NSPoint(x: contentView.bounds.width / 2, y: contentView.bounds.height / 2) }
  /// Glide to a zoom (the keys).
  private func zoom(to z: CGFloat, at p: NSPoint? = nil) {
    target = nil
    zoomGoal = (min(max(z, 0.25), 6), p ?? middle)
    run()
  }
  private func pointer(_ e: NSEvent) -> NSPoint {
    let p = contentView.convert(e.locationInWindow, from: nil)
    return NSPoint(x: p.x - contentView.bounds.minX, y: p.y - contentView.bounds.minY)
  }
  override func magnify(with e: NSEvent) { pinch(e.magnification, ended: e.phase == .ended, at: pointer(e)) }
  private func pinch(_ by: CGFloat, ended: Bool, at p: NSPoint) {
    target = nil
    zoomGoal = nil
    zoomNow(zoom * (1 + by), at: p)
    // nearly the pane's width: exactly it
    if ended, abs(zoom - 1) < 0.04 { zoom(to: 1, at: p) }
  }
  /// A gesture macOS gave to the app with the keyboard (Zed), though the pointer is over this.
  func gesture(_ e: NSEvent) {
    guard let w = window, w.alphaValue > 0, w.frame.contains(NSEvent.mouseLocation) else { return }
    let q = contentView.convert(w.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
    let p = NSPoint(x: q.x - contentView.bounds.minX, y: q.y - contentView.bounds.minY)
    if e.type == .smartMagnify { zoom(to: zoom > 1.05 ? 1 : 2, at: p) } else { pinch(e.magnification, ended: e.phase == .ended, at: p) }
  }
  /// How far in, shown while zooming.
  private var told = 0, tally: Overlay?, tallyEnd: DispatchWorkItem?
  /// Made before it's needed: making it as a pinch starts would drop a frame.
  private func readyTally() {
    tally?.removeFromSuperview()
    tally = Overlay(text("100%"), paper: paper, ink: ink)
    tally!.place(in: bounds.size, flipped: isFlipped, low: true)
    tally!.alphaValue = 0
    told = 0
    addSubview(tally!)
  }
  private func tell() {
    let now = Int((zoom * 100).rounded())
    if tally == nil { readyTally() }
    if now != told { told = now; tally!.set(text("\(now)%")) }
    if tally!.alphaValue == 0 { tally!.place(in: bounds.size, flipped: isFlipped, low: true); tally!.alphaValue = 1 }
    tallyEnd?.cancel()
    let end = DispatchWorkItem { [weak self] in self?.tally?.alphaValue = 0 }
    tallyEnd = end
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: end)
  }
  /// A double tap with two fingers: in on that place, and out again.
  override func smartMagnify(with e: NSEvent) { zoom(to: zoom > 1.05 ? 1 : 2, at: pointer(e)) }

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
    readyTally()
    backgroundColor = bg
    sheet.layer?.backgroundColor = bg.cgColor
    still { for l in layers { l.backgroundColor = bg.cgColor } }
  }
  func zoomBy(_ f: CGFloat) { zoom(to: f == 0 ? 1 : (zoomGoal?.zoom ?? zoom) * f) }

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
    closeOverlay()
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
    pausedUntil = CACurrentMediaTime() + 1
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
      if !marks.matches.isEmpty { remember() }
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
  private var prefix = "", leader = false  // g, ], [, m, ', `
  private var count = 0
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
    let k = e.charactersIgnoringModifiers ?? "", tall = contentView.bounds.height
    if leader { leader = false; if k == "v" { onBack() }; return }
    if let i = listing, !e.modifierFlags.contains(.control) || "du".contains(k) {
      switch Self.direction(e) {
      case .down?: return list(i + 1)
      case .up?: return list(i - 1)
      default: break
      }
      switch k {
      case "d": list(i + 8)
      case "u": list(i - 8)
      case "g": list(0)
      case "G": list(headings.count - 1)
      case "\r", "l": closeOverlay(); leap(to: down(headings[i].place) - 24)
      default: closeOverlay()
      }
      return
    }
    if overlay != nil { closeOverlay(); if k == "?" || k == "\u{1b}" { return } }
    let was = prefix, n = count, times = max(n, 1)
    prefix = ""
    if was.isEmpty, !e.modifierFlags.contains(.control), let d = Int(k), k.count == 1, d > 0 || n > 0 { count = min(n * 10 + d, 9999); return }
    count = 0
    let by = CGFloat(times)
    if e.modifierFlags.contains(.control) {
      switch k {
      case "f": glide(by: tall * 0.9 * by)
      case "b": glide(by: -tall * 0.9 * by)
      case "d": glide(by: tall / 2 * by)
      case "u": glide(by: -tall / 2 * by)
      case "e": glide(by: 70 * by)
      case "y": glide(by: -70 * by)
      case "o": for _ in 0..<min(times, 100) { back() }
      case "i", "\t": for _ in 0..<min(times, 100) { forward() }
      default: break
      }
      return
    }
    switch was {
    case "g": if k == "g" { if n > 0 { page(n - 1) } else { leap(to: 0) } }; return
    case "]": if k == "]" { heading(times, level: 1) }; return
    case "[": if k == "[" { heading(-times, level: 1) }; return
    case "m": if k.count == 1, k != "\u{1b}" { placeMarks[k] = here; note("marked \(k)") }; return
    case "'":
      if k == "'" || k == "`" { let h = here; if let p = behind.popLast() { behind.append(h); glide(to: down(p)) } }
      else if let p = placeMarks[k] { leap(to: down(p)) } else if k != "\u{1b}" { note("no mark \(k)") }
      return
    default: break
    }
    if let d = Self.direction(e) {
      if e.isARepeat { return }
      if n > 0 {  // 10j
        if d == .down { glide(by: 70 * by) } else if d == .up { glide(by: -70 * by) }
        return
      }
      held[d] = CACurrentMediaTime()
      if d == .down { glide(by: 70) } else if d == .up { glide(by: -70) }
      run()
      return
    }
    let now = here.page
    switch k {
    case " ": leader = true
    case "g", "]", "[", "m": prefix = k; count = n
    case "'", "`": prefix = "'"
    case "d": glide(by: tall / 2 * by)
    case "u": glide(by: -tall / 2 * by)
    case "G": if n > 0 { page(n - 1) } else { leap(to: .greatestFiniteMagnitude) }
    case "J": page(now + times)
    // back to the top of this page first, if it's not there
    case "K": page(now - times + (here.y > 8 ? 1 : 0))
    case "H": if now < layers.count { leap(to: layers[now].frame.minY) }
    case "M": if now < layers.count { leap(to: layers[now].frame.midY - tall / 2) }
    case "L": if now < layers.count { leap(to: layers[now].frame.maxY - tall) }
    case "}": heading(times, level: 99)
    case "{": heading(-times, level: 99)
    case "0": jump(to: contentView.bounds.minY, x: 0)
    case "$": jump(to: contentView.bounds.minY, x: .greatestFiniteMagnitude)
    case "+": zoomBy(1.1)
    case "-": zoomBy(1 / 1.1)
    case "=": zoomBy(0)
    case "o": list(headings.lastIndex { down($0.place) - 24 <= down(here) + 4 } ?? 0)
    case "f":
      following.toggle()
      note(following ? "following Zed" : "not following Zed")
      if following { alignToZed(asked: true) }
    case "s": remember(); alignToZed(asked: true)
    case "?": show(text(Overlay.keys))
    case "/": openSearch()
    case "n": remember(); go(to: marks.current + times)
    case "N": remember(); go(to: marks.current - times)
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
  func release() { held = [:]; leader = false; prefix = ""; count = 0 }
  override func scrollWheel(with e: NSEvent) {
    target = nil
    if e.modifierFlags.contains(.command) {  // a mouse wheel's steps are big, a trackpad's small
      zoomGoal = nil
      let d = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 0.005 : e.scrollingDeltaY * 0.06
      if e.momentumPhase.isEmpty { zoomNow(zoom * exp(d), at: pointer(e)) }
      return
    }
    if settling != nil { settle() }
    super.scrollWheel(with: e)
  }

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
    if let (z, p) = zoomGoal {
      let left = log(z / zoom), next = abs(left) < 0.002 ? z : zoom * exp(left * (1 - exp(-dt / 0.06)))
      if next == z { zoomGoal = nil }
      zoomNow(next, at: p)
      if next == z { settle() }
    }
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
    if held.isEmpty && target == nil && zoomGoal == nil { ticker?.invalidate(); ticker = nil }
  }

  /// For tests: pages on view that have no picture yet.
  var blanks: Int { layers.filter { $0.frame.intersects(contentView.bounds) && $0.contents == nil }.count }
  var pageCount: Int { layers.count }
  var page: Int { here.page }
  var overlayUp: Bool { overlay != nil }
  var zoomed: CGFloat { zoom }
  func frameOfPage(_ i: Int) -> CGRect { layers[i].frame }
  /// Whether everything on view is drawn at its real size.
  var isSharp: Bool { settling == nil && zoomGoal == nil && (zoom <= 1.001 ? pictures[here.page]?.width == pixels : !details.isEmpty && !sharp.isNull && shown.contains(contentView.bounds.intersection(sheet.frame))) }
  func y(_ p: Place) -> CGFloat { down(p) }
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
