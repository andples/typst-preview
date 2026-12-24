// Text over the pages: the keys (?), the contents (o), and short notes.
import AppKit

final class Overlay: NSView {
  private let label = NSTextField(labelWithString: "")

  init(_ text: NSAttributedString, paper: NSColor, ink: NSColor) {
    super.init(frame: .zero)
    wantsLayer = true
    layer?.zPosition = 20
    layer?.backgroundColor = paper.cgColor
    layer?.cornerRadius = 10
    layer?.borderWidth = 1
    layer?.borderColor = ink.withAlphaComponent(0.27).cgColor
    label.maximumNumberOfLines = 0
    label.attributedStringValue = text
    addSubview(label)
  }
  required init?(coder: NSCoder) { fatalError() }
  func set(_ text: NSAttributedString) { label.attributedStringValue = text }

  /// As big as its text, in the middle or near the bottom of a view this size.
  func place(in s: CGSize, flipped: Bool, low: Bool) {
    let t = label.attributedStringValue.size()
    let w = min(ceil(t.width) + 36, s.width - 24), h = min(ceil(t.height) + 24, s.height - 24)
    let y = low ? (flipped ? s.height - h - 16 : 16) : (s.height - h) / 2
    frame = NSRect(x: ((s.width - w) / 2).rounded(), y: y.rounded(), width: w, height: h)
    label.frame = NSRect(x: 16, y: 12, width: w - 20, height: h - 24)
  }

  static let keys = """
    MOVE                          FIND
    j k      down, up             /        search
    d u      half a page          n N      next, previous match
    ^f ^b    a page               o        contents
    ^e ^y    a little             m a      mark this place as a
    h l 0 $  sideways             ' a      go to mark a
    gg G     start, end           ^o ^i    back, forward
    5G       page 5               ''       back to the last place
    J K      next, previous page
    H M L    top, middle, bottom  ZED
             of this page         f        follow Zed's view: on, off
    } {      next, previous       s        show what Zed shows
             heading              ⏎        go to this place in Zed
    ]] [[    next, previous       ␣v esc q keyboard back to Zed
             chapter              y        copy the selection
                                  - + =    smaller, bigger, fit (or pinch)
    A number first repeats: 3J, 10j, 2}
    """
}
