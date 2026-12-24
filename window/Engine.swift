import Foundation

// ── The engines: one for each project open in Zed (src/link.rs) ──
struct Engine {
  let socket: String, roots: [String], since: Date

  static func all() -> [Engine] {
    let dir = cacheDir + "/engines", fm = FileManager.default
    return ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") }.compactMap { f in
      guard let pid = Int32(f.dropLast(5)), kill(pid, 0) == 0, let d = fm.contents(atPath: dir + "/" + f),
        let m = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
      let since = (try? fm.attributesOfItem(atPath: dir + "/" + f)[.modificationDate] as? Date) ?? .distantPast
      return Engine(socket: "\(dir)/\(pid).sock", roots: m["roots"] as? [String] ?? [], since: since)
    }.sorted { $0.since > $1.since }
  }

  /// The one whose project a file is in, the closest if several are.
  static func pick(_ all: [Engine], file: String?, now: String?) -> Engine? {
    let fits = { (e: Engine) in e.roots.filter { r in file?.hasPrefix(r.hasSuffix("/") ? r : r + "/") == true }.map(\.count).max() ?? 0 }
    let best = all.map(fits).max() ?? 0
    let mine = best > 0 ? all.filter { fits($0) == best } : all
    return mine.first { $0.socket == now } ?? mine.first  // no telling: the one in use, or the newest
  }
}
