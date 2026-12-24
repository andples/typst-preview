// What Zed is showing. Zed doesn't tell language servers when a view scrolls, but it saves
// every view's top line in its own database (to restore it), some 10 ms after each scroll.
// Only read here, and without it the preview still follows the cursor.
import Foundation
import SQLite3

final class ZedView {
  struct Top: Equatable { var file: String, line: Double }
  /// The view of a Typst file scrolled. On the main thread.
  var onScroll: (Top) -> Void = { _ in }
  private let db: String
  private let lock = NSLock()
  private var on = false
  private var rows: [String: Top] = [:]  // by editor
  private var latest: [String: Top] = [:]  // by file: the view of it that moved last

  init(db: String? = nil) {
    self.db = db ?? ProcessInfo.processInfo.environment["TYPST_PREVIEW_ZED_DB"]
      ?? NSHomeDirectory() + "/Library/Application Support/Zed/db/0-stable/db.sqlite"
    Thread.detachNewThread { [weak self] in
      Thread.current.qualityOfService = .userInteractive
      var seen = timespec(), first = true
      while let self {
        guard self.lock.withLock({ self.on }) else { first = true; Thread.sleep(forTimeInterval: 0.1); continue }
        // the log Zed writes changes to: looking at its time costs next to nothing
        var s = stat()
        if stat(self.db + "-wal", &s) == 0, first || s.st_mtimespec.tv_nsec != seen.tv_nsec || s.st_mtimespec.tv_sec != seen.tv_sec {
          seen = s.st_mtimespec
          self.read(quietly: first)
          first = false
        }
        Thread.sleep(forTimeInterval: 0.012)
      }
    }
  }

  func watch(_ on: Bool) { lock.withLock { self.on = on } }
  func top(of file: String) -> Top? { lock.withLock { latest[file] } }

  private func read(quietly: Bool) {
    // opened anew each time and closed at once: a reader left open would keep Zed from tidying its log
    var c: OpaquePointer?
    guard sqlite3_open_v2(db, &c, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { sqlite3_close(c); return }
    defer { sqlite3_close(c) }
    var q: OpaquePointer?
    let sql = "SELECT item_id || '/' || workspace_id, CAST(path AS TEXT), scroll_top_row, scroll_vertical_offset FROM editors "
      + "WHERE CAST(path AS TEXT) LIKE '%.typ' ORDER BY workspace_id, item_id"
    guard sqlite3_prepare_v2(c, sql, -1, &q, nil) == SQLITE_OK else { return }  // another version of Zed's
    defer { sqlite3_finalize(q) }
    var now: [String: Top] = [:], moved: Top?
    lock.lock()
    while sqlite3_step(q) == SQLITE_ROW {
      guard let id = sqlite3_column_text(q, 0), let path = sqlite3_column_text(q, 1) else { continue }
      let key = String(cString: id)
      let t = Top(file: String(cString: path), line: Double(sqlite3_column_int64(q, 2)) + min(max(sqlite3_column_double(q, 3), 0), 1))
      now[key] = t
      if rows[key] != t {
        latest[t.file] = t
        if rows[key] != nil { moved = t }
      }
    }
    rows = now
    lock.unlock()
    if !quietly, let moved { DispatchQueue.main.async { self.onScroll(moved) } }
  }
}
