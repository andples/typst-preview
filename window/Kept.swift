// The pages as they were last time, kept on disk: shown at once when the document opens again,
// until the engine has compiled it. One file per document: a line of JSON, then each page
// compressed (mostly plain paper, so a 9 MB page takes a few hundred KB).
import AppKit
import Compression
import CryptoKit

struct Kept {
  var file: String, y: Double  // how far down, in points on paper from the top of `page`
  var page: Int
  var sizes: [CGSize], pictures: [Int: IOSurface]
  var look: String  // the theme's colours (on disk with a 2: 1 had photos recoloured)

  static let folder = cacheDir + "/pages"
  static let most = 12  // documents

  static func path(_ file: String) -> String {
    folder + "/" + SHA256.hash(data: Data(file.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
  }

  func save() {
    let list = pictures.sorted { $0.key < $1.key }
    var packed = [Data](repeating: Data(), count: list.count)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: list.count) { n in
      let p = list[n].value, size = p.bytesPerRow * p.height
      var out = Data(count: size)
      p.lock(options: .readOnly, seed: nil)
      let used = out.withUnsafeMutableBytes {
        compression_encode_buffer($0.baseAddress!, size, p.baseAddress, size, nil, COMPRESSION_LZ4)
      }
      p.unlock(options: .readOnly, seed: nil)
      out.count = used  // 0: it didn't fit, so this page isn't kept
      lock.withLock { packed[n] = out }
    }
    let head: [String: Any] = ["file": file, "look": "2 " + look, "page": page, "y": y,
      "sizes": sizes.map { [$0.width, $0.height] },
      "pages": zip(list, packed).map { [$0.key, $0.value.width, $0.value.height, $1.count] }]
    guard var all = try? JSONSerialization.data(withJSONObject: head) else { return }
    all.append(10)
    for d in packed { all.append(d) }
    let fm = FileManager.default
    try? fm.createDirectory(atPath: Self.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try? all.write(to: URL(fileURLWithPath: Self.path(file)), options: .atomic)
    // only the latest few documents
    let old = ((try? fm.contentsOfDirectory(at: URL(fileURLWithPath: Self.folder), includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
      .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
      .sorted { $0.1 > $1.1 }.dropFirst(Self.most)
    for (f, _) in old { try? fm.removeItem(at: f) }
  }

  /// The pages around the place it was at are ready at once; the rest come through `later`, on
  /// the main thread.
  static func load(_ file: String, look: String?, later: @escaping ([Int: IOSurface]) -> Void) -> Kept? {
    guard let all = try? Data(contentsOf: URL(fileURLWithPath: path(file)), options: .mappedIfSafe),
      let end = all.firstIndex(of: 10),
      let head = (try? JSONSerialization.jsonObject(with: all[..<end])) as? [String: Any],
      head["file"] as? String == file, let was = head["look"] as? String, was.hasPrefix("2 "), look == nil || was == "2 " + look!,
      let sizes = head["sizes"] as? [[Double]], let pages = head["pages"] as? [[Int]],
      sizes.allSatisfy({ $0.count == 2 && $0[0] > 0 && $0[1] > 0 }), pages.allSatisfy({ $0.count == 4 && $0.allSatisfy { $0 >= 0 } })
    else { return nil }
    var starts: [Int] = [], at = end + 1
    for p in pages { starts.append(at); at += p[3] }
    guard at == all.count else { return nil }
    let decode = { (list: [Int]) -> [Int: IOSurface] in
      var out: [Int: IOSurface] = [:]
      let lock = NSLock()
      all.withUnsafeBytes { bytes in
        DispatchQueue.concurrentPerform(iterations: list.count) { n in
          let v = pages[list[n]]
          guard v[3] > 0, let p = newPicture(v[1], v[2]) else { return }
          let size = p.bytesPerRow * p.height
          p.lock(options: [], seed: nil)
          let got = compression_decode_buffer(p.baseAddress.assumingMemoryBound(to: UInt8.self), size,
            bytes.baseAddress!.assumingMemoryBound(to: UInt8.self) + starts[list[n]], v[3], nil, COMPRESSION_LZ4)
          p.unlock(options: [], seed: nil)
          if got == size { lock.withLock { out[v[0]] = p } }
        }
      }
      return out
    }
    let at0 = head["page"] as? Int ?? 0
    let near = pages.indices.filter { (at0 - 1...at0 + 2).contains(pages[$0][0]) }
    let far = pages.indices.filter { !(at0 - 1...at0 + 2).contains(pages[$0][0]) }.sorted { abs(pages[$0][0] - at0) < abs(pages[$1][0] - at0) }
    let pictures = decode(near)
    DispatchQueue.global(qos: .userInitiated).async {
      for i in stride(from: 0, to: far.count, by: 8) {
        let some = decode(Array(far[i..<min(i + 8, far.count)]))
        DispatchQueue.main.async { later(some) }
      }
    }
    return Kept(file: file, y: head["y"] as? Double ?? 0, page: head["page"] as? Int ?? 0,
      sizes: sizes.map { CGSize(width: $0[0], height: $0[1]) }, pictures: pictures, look: String(was.dropFirst(2)))
  }
}
