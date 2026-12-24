// The connection to the engine (src/link.rs): one JSON object per line, and pixels after a
// "page". Reads on its own thread, so a big page never holds up scrolling.
import AppKit
import IOSurface

/// A page's pixels, in memory the graphics card reads as it is: showing one costs nothing. (Core
/// Animation copies a CGImage first, on the main thread: 8 ms a page, most of a frame.)
func newPicture(_ w: Int, _ h: Int) -> IOSurface? {
  let row = (w * 4 + 63) / 64 * 64
  let p = IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .bytesPerRow: row, .allocSize: row * h,
    .pixelFormat: 0x42475241])  // BGRA
  if let p, let c = CGColorSpace(name: CGColorSpace.sRGB)?.copyPropertyList() { IOSurfaceSetValue(p, kIOSurfaceColorSpace, c) }
  return p
}

/// The rows arrive end to end; move them to where the picture wants them, last one first.
func spread(_ p: IOSurface) {
  let from = p.width * 4, to = p.bytesPerRow
  if from == to { return }
  for y in stride(from: p.height - 1, to: 0, by: -1) { memmove(p.baseAddress + y * to, p.baseAddress + y * from, from) }
}

final class Link {
  private var path: String?
  var onMessage: ([String: Any], IOSurface?) -> Void = { _, _ in }
  var onConnect: (Bool) -> Void = { _ in }
  private var fd: Int32 = -1
  private let lock = NSLock()

  init(path: String? = nil) { self.path = path }

  /// Another engine, or none.
  func use(_ p: String?) {
    lock.withLock {
      if p == path { return }
      path = p
      if fd >= 0 { shutdown(fd, SHUT_RDWR) }
    }
  }

  func start() {
    Thread.detachNewThread { [self] in
      while true {
        let at = lock.withLock { path }
        if let s = open() {
          lock.withLock { fd = s }
          if lock.withLock({ path }) != at { shutdown(s, SHUT_RDWR) }  // it changed meanwhile
          DispatchQueue.main.async { self.onConnect(true) }
          read(s)
          lock.withLock { fd = -1 }
          close(s)
          DispatchQueue.main.async { self.onConnect(false) }
        }
        Thread.sleep(forTimeInterval: 0.05)
      }
    }
  }

  func send(_ msg: [String: Any]) {
    guard var d = try? JSONSerialization.data(withJSONObject: msg) else { return }
    d.append(10)
    lock.withLock {
      guard fd >= 0 else { return }
      d.withUnsafeBytes { _ = Darwin.write(fd, $0.baseAddress!, $0.count) }
    }
  }

  private func open() -> Int32? {
    guard let path = lock.withLock({ path }) else { return nil }
    let s = socket(AF_UNIX, SOCK_STREAM, 0)
    guard s >= 0 else { return nil }
    var on: Int32 = 1
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
    var a = sockaddr_un()
    a.sun_family = sa_family_t(AF_UNIX)
    let fits = path.utf8.count < MemoryLayout.size(ofValue: a.sun_path)
    if fits { withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: path.utf8) } }
    let ok = fits && withUnsafePointer(to: &a) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
    }
    if !ok { close(s); return nil }
    var room: Int32 = 4 << 20
    setsockopt(s, SOL_SOCKET, SO_RCVBUF, &room, 4)
    return s
  }

  private func read(_ s: Int32) {
    var buf = [UInt8](repeating: 0, count: 1 << 16), have = 0, at = 0
    func more() -> Bool {
      at = 0
      have = Darwin.read(s, &buf, buf.count)
      return have > 0
    }
    while true {
      var line = Data()
      while true {
        if at == have, !more() { return }
        if let end = buf[at..<have].firstIndex(of: 10) { line.append(contentsOf: buf[at..<end]); at = end + 1; break }
        line.append(contentsOf: buf[at..<have])
        at = have
      }
      guard let msg = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
      var picture: IOSurface?
      if let n = msg["bytes"] as? Int, let w = msg["width"] as? Int, let h = msg["height"] as? Int {
        guard n == w * h * 4, let p = newPicture(w, h) else { return }
        p.lock(options: [], seed: nil)
        defer { p.unlock(options: [], seed: nil) }
        var got = min(n, have - at)
        buf.withUnsafeBytes { p.baseAddress.copyMemory(from: $0.baseAddress! + at, byteCount: got) }
        at += got
        while got < n {
          let r = Darwin.read(s, p.baseAddress + got, n - got)
          if r <= 0 { return }
          got += r
        }
        spread(p)
        picture = p
      }
      DispatchQueue.main.async { self.onMessage(msg, picture) }
    }
  }
}
