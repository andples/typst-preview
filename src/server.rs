//! The language server itself, without tinymist: problems, formatting, go to definition, hover
//! and PDF on save, from the same compile the preview shows.
use std::collections::HashMap;
use std::io::BufReader;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};
use typstyle_core::{Config, Typstyle};

use crate::engine::{Ask, Editor, Engine, Event, line_column};
use crate::link;
use crate::lsp::{Listener, OURS, Zed, offset, path_of, read, roots, uri_of};

struct Client(Arc<Zed>);

impl Editor for Client {
    fn jump(&self, path: &Path, line: usize, column: usize) {
        self.0.jump(path, line, column)
    }
    fn problems(&self, path: &Path, list: Vec<Value>) {
        self.0.send(&json!({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
            "params": {"uri": uri_of(path), "diagnostics": list}}));
    }
    fn refuse(&self, id: Value, why: &str) {
        self.0.send(&json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32803, "message": why}}));
    }
    fn answer(&self, id: Value, result: Value) {
        self.0.send(&json!({"jsonrpc": "2.0", "id": id, "result": result}));
    }
}

/// Whether a label or citation is being typed: `@smi`, `<sec`. Elsewhere there are no suggestions.
fn naming(text: &str, at: usize) -> bool {
    let word = |c: char| c.is_alphanumeric() || "-_.:".contains(c);
    let before = text[..at].trim_end_matches(word);
    match before.chars().next_back() {
        // not an e-mail address
        Some('@') => !before[..before.len() - 1].ends_with(word),
        // an argument: `#cite(<smi`. After text it would be a new label
        Some('<') => before[..before.len() - 1].trim_end().ends_with(['(', ',', ':']),
        _ => false,
    }
}

/// Formatted text as one edit, only around what changed, so the cursor and folds stay put.
fn format(text: &str, width: usize, tab: usize) -> Option<Value> {
    let config = Config::new().with_width(width).with_tab_spaces(tab);
    // a file that doesn't parse is left alone
    let new = Typstyle::new(config).format_text(text).render().ok()?;
    if new == text {
        return Some(json!([]));
    }
    let mut a = text.bytes().zip(new.bytes()).take_while(|(x, y)| x == y).count();
    while !text.is_char_boundary(a) || !new.is_char_boundary(a) {
        a -= 1;
    }
    let most = text.len().min(new.len()) - a;
    let mut z = text.bytes().rev().zip(new.bytes().rev()).take(most).take_while(|(x, y)| x == y).count();
    while !text.is_char_boundary(text.len() - z) || !new.is_char_boundary(new.len() - z) {
        z -= 1;
    }
    let at = |i| { let (line, character) = line_column(text, i); json!({"line": line, "character": character}) };
    Some(json!([{"range": {"start": at(a), "end": at(text.len() - z)}, "newText": &new[a..new.len() - z]}]))
}

pub fn serve() -> std::io::Result<i32> {
    let zed = Arc::new(Zed::new(Arc::new(Mutex::new(std::io::stdout()))));
    let (events, inbox) = std::sync::mpsc::channel();
    if let Err(e) = link::listen(events.clone()) {
        eprintln!("typst-preview: no socket for the window: {e}");
    }
    let mut inbox = Some(inbox);
    let mut listener = Listener { texts: HashMap::new(), utf8: Arc::new(AtomicBool::new(false)), events: events.clone() };
    let mut input = BufReader::new(std::io::stdin());
    let (mut formats, mut width, mut stopping) = (true, 80, false);
    let configure = json!({"jsonrpc": "2.0", "id": format!("{OURS}config"), "method": "workspace/configuration",
        "params": {"items": [{"section": "tinymist"}]}});

    while let Some(body) = read(&mut input) {
        let msg: Value = serde_json::from_slice(&body).unwrap_or_default();
        let (id, p) = (msg["id"].clone(), &msg["params"]);
        let reply = |result: Value| zed.send(&json!({"jsonrpc": "2.0", "id": id, "result": result}));
        let path = || p["textDocument"]["uri"].as_str().and_then(path_of);
        match msg["method"].as_str() {
            // an answer to one of ours: the settings
            None => if msg["id"] == format!("{OURS}config") {
                let s = &msg["result"][0];
                formats = s["formatterMode"].as_str() != Some("disable");
                width = s["formatterPrintWidth"].as_u64().map_or(80, |w| w as usize);
                let _ = events.send(Event::ExportPdf(matches!(s["exportPdf"].as_str(), Some("onSave" | "onType"))));
            },
            Some("initialize") => {
                if let Some(inbox) = inbox.take() {
                    let (roots, editor) = (roots(p), Box::new(Client(zed.clone())));
                    link::announce(&roots);
                    std::thread::Builder::new().stack_size(64 << 20).spawn(move || Engine::new(roots, editor).run(inbox))?;
                    link::open_window();
                }
                reply(json!({"serverInfo": {"name": "typst-preview", "version": env!("CARGO_PKG_VERSION")}, "capabilities": {
                    "positionEncoding": "utf-16",
                    "textDocumentSync": {"openClose": true, "change": 2, "save": true},
                    "documentFormattingProvider": true, "definitionProvider": true, "hoverProvider": true,
                    "referencesProvider": true, "renameProvider": {"prepareProvider": true}, "documentHighlightProvider": true,
                    "completionProvider": {"triggerCharacters": ["@", "<"]}}}));
            }
            Some("initialized" | "workspace/didChangeConfiguration") => zed.send(&configure),
            Some("textDocument/formatting") => {
                let tab = p["options"]["tabSize"].as_u64().unwrap_or(2) as usize;
                let text = path().and_then(|p: PathBuf| listener.texts.get(&p));
                reply(text.filter(|_| formats).and_then(|t| format(t, width, tab)).unwrap_or(Value::Null));
            }
            // Zed asks this whenever the cursor moves, which is why we say we can answer it
            Some("textDocument/documentHighlight") => {
                if let Some(path) = path() {
                    let n = |k: &str| p["position"][k].as_u64().unwrap_or(0);
                    let _ = events.send(Event::Cursor { path, line: n("line"), column: n("character") });
                }
                reply(json!([]));
            }
            // answered here when it's not a label, so typing never waits for it
            Some("textDocument/completion") if !path().and_then(|p| listener.texts.get(&p))
                .is_some_and(|t| naming(t, offset(t, &p["position"], false))) => reply(Value::Null),
            Some(m @ ("textDocument/definition" | "textDocument/hover" | "textDocument/completion" | "textDocument/references"
                | "textDocument/prepareRename" | "textDocument/rename")) => {
                let what = match m.rsplit('/').next() {
                    Some("definition") => Ask::Definition,
                    Some("completion") => Ask::Complete,
                    Some("references") => Ask::References,
                    Some("prepareRename") => Ask::CanRename,
                    Some("rename") => Ask::Rename(p["newName"].as_str().unwrap_or("").trim_start_matches(['@', '<']).trim_end_matches('>').to_owned()),
                    _ => Ask::Hover,
                };
                match path() {
                    Some(path) => { let _ = events.send(Event::Ask { id, what, path, position: p["position"].clone() }); }
                    None => reply(Value::Null),
                }
            }
            Some("shutdown") => { stopping = true; reply(Value::Null) }
            Some("exit") => return Ok(if stopping { 0 } else { 1 }),
            Some(_) if !id.is_null() => zed.send(&json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32601, "message": "not supported"}})),
            Some(_) => listener.hear(&msg),
        }
    }
    Ok(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn suggests_only_labels() {
        let yes = |t: &str| naming(t, t.len());
        assert!(yes("see @") && yes("see @smi") && yes("(@sec:in") && yes("#cite(<smi") && yes("#link(<a"));
        assert!(!yes("some text") && !yes("me@exa") && !yes("= Title <sec") && !yes("$a <b") && !yes("#let x"));
    }

    #[test]
    fn formatting_is_one_small_edit() {
        let text = "= Títle\n\n#let   x=1\n\nLast é\n";
        let e = format(text, 80, 2).unwrap();
        let (r, new) = (&e[0]["range"], e[0]["newText"].as_str().unwrap());
        assert_eq!(r["start"]["line"], 2);
        assert_eq!(r["end"]["line"], 2);
        let mut t = text.to_owned();
        crate::lsp::change(&mut t, &[json!({"range": r, "text": new})], false);
        assert_eq!(t, "= Títle\n\n#let x = 1\n\nLast é\n");
        assert_eq!(format(&t, 80, 2).unwrap(), json!([]));
        assert!(format("#let x = (", 80, 2).is_none());
    }
}
