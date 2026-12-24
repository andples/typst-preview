//! Messages to and from the editor. `proxy` sits between Zed and tinymist: it passes every
//! message on unchanged, and reads the edits. (`server.rs` does without tinymist.)
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};

use crate::engine::{Editor, Engine, Event};
use crate::link;

pub fn read(from: &mut impl BufRead) -> Option<Vec<u8>> {
    let mut len = 0;
    loop {
        let mut line = String::new();
        if from.read_line(&mut line).ok()? == 0 {
            return None;
        }
        let line = line.trim_end();
        if line.is_empty() {
            break;
        }
        if let Some((k, v)) = line.split_once(':')
            && k.eq_ignore_ascii_case("content-length")
        {
            len = v.trim().parse().ok()?;
        }
    }
    let mut body = vec![0; len];
    from.read_exact(&mut body).ok()?;
    Some(body)
}

pub fn write(to: &mut impl Write, body: &[u8]) -> std::io::Result<()> {
    write!(to, "Content-Length: {}\r\n\r\n", body.len())?;
    to.write_all(body)?;
    to.flush()
}

pub fn path_of(uri: &str) -> Option<PathBuf> {
    let raw = uri.strip_prefix("file://")?.as_bytes();
    let (mut out, mut i) = (Vec::with_capacity(raw.len()), 0);
    while i < raw.len() {
        let hex = |b: u8| (b as char).to_digit(16);
        if raw[i] == b'%' && i + 2 < raw.len() && let (Some(a), Some(b)) = (hex(raw[i + 1]), hex(raw[i + 2])) {
            out.push((a * 16 + b) as u8);
            i += 3;
        } else {
            out.push(raw[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok().map(PathBuf::from)
}

pub fn uri_of(path: &Path) -> String {
    let mut s = String::from("file://");
    for &b in path.to_string_lossy().as_bytes() {
        if b.is_ascii_alphanumeric() || b"/-._~".contains(&b) {
            s.push(b as char);
        } else {
            s.push_str(&format!("%{b:02X}"));
        }
    }
    s
}

/// An LSP position as a byte offset.
pub fn offset(text: &str, pos: &Value, utf8: bool) -> usize {
    let (line, col) = (pos["line"].as_u64().unwrap_or(0) as usize, pos["character"].as_u64().unwrap_or(0) as usize);
    let start = if line == 0 { 0 } else { match text.match_indices('\n').nth(line - 1) { Some((i, _)) => i + 1, None => return text.len() } };
    let row = text[start..].split('\n').next().unwrap_or("");
    let mut units = 0;
    for (i, c) in row.char_indices() {
        if units >= col {
            return start + i;
        }
        units += if utf8 { c.len_utf8() } else { c.len_utf16() };
    }
    start + row.len()
}

/// Applies a didChange. Returns where the cursor ends up.
pub fn change(text: &mut String, changes: &[Value], utf8: bool) -> Option<usize> {
    let mut cursor = None;
    for c in changes {
        let new = c["text"].as_str().unwrap_or("");
        if c["range"].is_object() {
            let (a, b) = (offset(text, &c["range"]["start"], utf8), offset(text, &c["range"]["end"], utf8));
            text.replace_range(a..b.max(a), new);
            cursor = Some(a + new.len());
        } else {
            *text = new.to_owned();
        }
    }
    cursor
}

/// What Zed says that the preview needs to know.
pub struct Listener {
    pub texts: HashMap<PathBuf, String>,
    pub utf8: Arc<AtomicBool>,
    pub events: Sender<Event>,
}

impl Listener {
    pub fn hear(&mut self, msg: &Value) {
        let doc = &msg["params"]["textDocument"];
        let Some(path) = doc["uri"].as_str().and_then(path_of) else { return };
        if path.extension().is_none_or(|e| e != "typ") {
            return;
        }
        let event = match msg["method"].as_str() {
            Some("textDocument/didOpen") => {
                let text = doc["text"].as_str().unwrap_or("").to_owned();
                self.texts.insert(path.clone(), text.clone());
                Event::Text { path, text, cursor: None }
            }
            Some("textDocument/didChange") => {
                let Some(text) = self.texts.get_mut(&path) else { return };
                let empty = vec![];
                let changes = msg["params"]["contentChanges"].as_array().unwrap_or(&empty);
                let cursor = change(text, changes, self.utf8.load(Ordering::Relaxed));
                Event::Text { path, text: text.clone(), cursor }
            }
            Some("textDocument/didSave") => Event::Saved(path),
            Some("textDocument/didClose") => {
                self.texts.remove(&path);
                Event::Closed(path)
            }
            _ => return,
        };
        let _ = self.events.send(event);
    }
}

/// Marks the ids of requests we make ourselves.
pub const OURS: &str = "typst-preview-";

/// Zed, at the other end of standard output.
pub struct Zed {
    out: Arc<Mutex<std::io::Stdout>>,
    ids: AtomicU64,
}

impl Zed {
    pub fn new(out: Arc<Mutex<std::io::Stdout>>) -> Self {
        Self { out, ids: AtomicU64::new(0) }
    }
    pub fn send(&self, msg: &Value) {
        let _ = write(&mut *self.out.lock().unwrap(), msg.to_string().as_bytes());
    }
}

impl Editor for Zed {
    fn jump(&self, path: &Path, line: usize, column: usize) {
        let at = json!({"line": line, "character": column});
        self.send(&json!({
            "jsonrpc": "2.0", "id": format!("{OURS}{}", self.ids.fetch_add(1, Ordering::Relaxed)), "method": "window/showDocument",
            "params": {"uri": uri_of(path), "takeFocus": true, "selection": {"start": at, "end": at}},
        }));
    }
}

pub fn roots(p: &Value) -> Vec<PathBuf> {
    let folders = p["workspaceFolders"].as_array().into_iter().flatten().filter_map(|f| path_of(f["uri"].as_str()?));
    folders.chain(p["rootUri"].as_str().and_then(path_of)).collect()
}

pub fn proxy(server: &Path, args: &[String]) -> std::io::Result<i32> {
    let mut child = Command::new(server).args(args).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
    let mut to_server = child.stdin.take().unwrap();
    let mut from_server = BufReader::new(child.stdout.take().unwrap());
    let zed = Arc::new(Mutex::new(std::io::stdout()));
    let utf8 = Arc::new(AtomicBool::new(false));

    let (events, inbox) = std::sync::mpsc::channel();
    if let Err(e) = link::listen(events.clone()) {
        eprintln!("typst-preview: no socket for the window: {e}");
    }
    let jump = Box::new(Zed::new(zed.clone()));

    let encoding = utf8.clone();
    std::thread::spawn(move || {
        let mut engine = Some((jump, inbox));
        let mut listener = Listener { texts: HashMap::new(), utf8: encoding, events };
        let mut from_zed = BufReader::new(std::io::stdin());
        while let Some(body) = read(&mut from_zed) {
            let msg: Value = serde_json::from_slice(&body).unwrap_or_default();
            // answers to our own requests aren't tinymist's business
            if msg["method"].is_null() && msg["id"].as_str().is_some_and(|i| i.starts_with(OURS)) {
                continue;
            }
            if write(&mut to_server, &body).is_err() {
                break;
            }
            if msg["method"] == "initialize"
                && let Some((jump, inbox)) = engine.take()
            {
                let roots = roots(&msg["params"]);
                link::announce(&roots);
                std::thread::Builder::new().stack_size(64 << 20).spawn(move || Engine::new(roots, jump).run(inbox)).unwrap();
            }
            listener.hear(&msg);
        }
        // Zed is gone: closing its input ends tinymist
    });

    while let Some(body) = read(&mut from_server) {
        if !utf8.load(Ordering::Relaxed) && body.windows(16).any(|w| w == b"positionEncoding") {
            let msg: Value = serde_json::from_slice(&body).unwrap_or_default();
            utf8.store(msg["result"]["capabilities"]["positionEncoding"] == "utf-8", Ordering::Relaxed);
        }
        write(&mut *zed.lock().unwrap(), &body)?;
    }
    Ok(child.wait()?.code().unwrap_or(0))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn edits_apply_in_order_and_count_utf16() {
        let mut t = String::from("a😀b\nsecond\n");
        let c = [
            json!({"range": {"start": {"line": 0, "character": 3}, "end": {"line": 0, "character": 4}}, "text": "X\nnew"}),
            json!({"range": {"start": {"line": 2, "character": 0}, "end": {"line": 2, "character": 3}}, "text": "SEC"}),
        ];
        let at = change(&mut t, &c, false);
        assert_eq!(t, "a😀X\nnew\nSECond\n");
        assert_eq!(&t[..at.unwrap()], "a😀X\nnew\nSEC");
    }

    #[test]
    fn uris_round_trip() {
        let p = Path::new("/a b/é#1.typ");
        assert_eq!(path_of(&uri_of(p)).unwrap(), p);
    }
}
