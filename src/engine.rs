//! Compiles the document as it changes and keeps the window's pages up to date.
use std::collections::{HashMap, HashSet};
use std::num::NonZeroUsize;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::time::{Duration, Instant, SystemTime};

use rayon::prelude::*;
use serde_json::{Value, json};
use typst::diag::{Severity, SourceDiagnostic};
use typst::syntax::{DiagSpan, Side};
use typst::{World, WorldExt};
use typst::introspection::PagedPosition;
use typst::layout::{Abs, Point};
use typst_ide::{CompletionKind, Definition, Jump, Tooltip};
use typst_layout::PagedDocument;

use crate::render::{self, Tint};
use crate::text::{PageText, Rect};
use crate::world::PreviewWorld;
use crate::{link, map, names};

pub enum Event {
    /// A file's text in the editor, and where the last edit left the cursor (a byte offset).
    Text { path: PathBuf, text: String, cursor: Option<usize> },
    Closed(PathBuf),
    Window(UnixStream),
    FromWindow(Value),
    /// The file was saved: write the PDF, if asked to.
    Saved(PathBuf),
    /// A question from the editor about a place in a file.
    Ask { id: Value, what: Ask, path: PathBuf, position: Value },
    ExportPdf(bool),
    /// The cursor moved, without an edit: line and UTF-16 column.
    Cursor { path: PathBuf, line: u64, column: u64 },
}

pub enum Ask { Definition, Hover, Complete, References, CanRename, Rename(String) }

/// What the engine tells the editor.
pub trait Editor: Send {
    /// Open a file at a line and UTF-16 column, counted from 0.
    fn jump(&self, path: &Path, line: usize, column: usize);
    /// The problems in one file, replacing the last ones (LSP diagnostics).
    fn problems(&self, _path: &Path, _list: Vec<Value>) {}
    fn answer(&self, _id: Value, _result: Value) {}
    fn refuse(&self, _id: Value, _why: &str) {}
}

/// Pixels the window keeps at most. The pages nearest the view are kept, so this only matters
/// in long documents.
const KEEP_BYTES: usize = 1500 << 20;
const DISK_CHECK: Duration = Duration::from_millis(700);

struct Detail { id: u64, width: u32, parts: Vec<(usize, [u32; 4])>, sent: Vec<u128> }

impl Detail {
    fn read(m: &Value) -> Option<Self> {
        let width = m["width"].as_u64().filter(|w| (1..=40_000).contains(w))? as u32;
        let parts = m["parts"].as_array()?.iter().take(8).filter_map(|p| {
            let n = |i: usize| p[i].as_u64().and_then(|v| u32::try_from(v).ok());
            let part = [n(1)?, n(2)?, n(3)?, n(4)?];
            ((1..=8192).contains(&part[2]) && (1..=8192).contains(&part[3])).then_some((n(0)? as usize, part))
        }).collect();
        Some(Self { id: m["id"].as_u64()?, width, parts, sent: vec![] })
    }
}

pub struct Engine {
    pub roots: Vec<PathBuf>,
    editor: Box<dyn Editor>,
    world: Option<PreviewWorld>,
    open: HashMap<PathBuf, String>,
    main: Option<PathBuf>,
    doc: Option<PagedDocument>,
    prints: Vec<u128>,
    window: Option<UnixStream>,
    sent: HashMap<usize, u128>,
    width: u32,
    view: (usize, usize),
    /// Zoomed in: the parts on view, drawn sharp over the whole pages.
    detail: Option<Detail>,
    tint: Option<Tint>,
    disk: HashMap<PathBuf, Option<SystemTime>>,
    cursor: Option<(PathBuf, usize)>,
    texts: HashMap<u128, PageText>,
    query: String,
    troubled: HashSet<PathBuf>,
    export: bool,
    saved: bool,
    good: bool,
    /// Whether the window has the map (src/map.rs) of these pages.
    mapped: bool,
    asks: Vec<(Value, Ask, PathBuf, Value)>,
}

impl Engine {
    pub fn new(roots: Vec<PathBuf>, editor: Box<dyn Editor>) -> Self {
        Self {
            roots, editor, world: None, open: HashMap::new(), main: None, doc: None, prints: vec![], window: None,
            sent: HashMap::new(), width: 0, view: (0, 0), detail: None, tint: None, disk: HashMap::new(), cursor: None,
            texts: HashMap::new(), query: String::new(), troubled: HashSet::new(), export: false, saved: false, good: false,
            mapped: true, asks: vec![],
        }
    }

    pub fn run(mut self, events: Receiver<Event>) {
        let mut checked = Instant::now();
        loop {
            // Drawing goes a few pages at a time, so an edit never waits for a long document
            let first = if self.next_pages().is_empty() {
                match events.recv_timeout(DISK_CHECK) {
                    Ok(e) => Some(e),
                    Err(RecvTimeoutError::Timeout) => None,
                    Err(RecvTimeoutError::Disconnected) => return,
                }
            } else {
                events.try_recv().ok()
            };
            // everything that's waiting, then one compile for all of it
            let mut dirty = false;
            for e in first.into_iter().chain(std::iter::from_fn(|| events.try_recv().ok())) {
                dirty |= self.handle(e);
            }
            if checked.elapsed() > DISK_CHECK {
                dirty |= self.disk_changed();
                checked = Instant::now();
            }
            if dirty {
                self.compile();
            }
            if std::mem::take(&mut self.saved) && self.export && self.good {
                self.write_pdf();
            }
            // after the compile: a question about what was just typed needs it
            for (id, what, path, position) in std::mem::take(&mut self.asks) {
                match self.ask(what, &path, &position) {
                    Ok(answer) => self.editor.answer(id, answer.unwrap_or(Value::Null)),
                    Err(why) => self.editor.refuse(id, &why),
                }
            }
            self.draw();
            // last: nothing waits for it
            if !self.mapped && self.next_pages().is_empty() && self.window.is_some()
                && let (Some(w), Some(doc)) = (&self.world, &self.doc)
            {
                let map = map::of(w, doc);
                self.tell(&map, &[]);
                self.mapped = true;
            }
        }
    }

    /// Whether to compile again.
    fn handle(&mut self, event: Event) -> bool {
        match event {
            Event::Text { path, text, cursor } => {
                let opened = self.open.insert(path.clone(), text.clone()).is_none();
                // a file the document includes is part of it; any other becomes the document
                let part = self.main.as_ref() == Some(&path) || self.world.as_mut().is_some_and(|w| w.uses(&path));
                if !part && (opened || cursor.is_some()) {
                    self.switch(&path);
                }
                if let Some(w) = &mut self.world {
                    let _ = w.set_text(&path, Some(text));
                }
                if let Some(at) = cursor {
                    self.cursor = Some((path, at));
                }
                true
            }
            Event::Closed(path) => {
                self.open.remove(&path);
                if let Some(w) = &mut self.world {
                    let _ = w.set_text(&path, None);
                }
                true
            }
            Event::Saved(path) => {
                self.saved |= self.main.as_ref() == Some(&path) || self.world.as_mut().is_some_and(|w| w.uses(&path));
                false
            }
            Event::ExportPdf(on) => {
                self.export = on;
                false
            }
            Event::Ask { id, what, path, position } => {
                self.asks.push((id, what, path, position));
                false
            }
            Event::Cursor { path, line, column } => {
                let file = path.display().to_string();
                self.tell(&json!({"type": "cursor", "file": file, "line": line, "column": column}), &[]);
                false
            }
            Event::Window(out) => {
                self.window = Some(out);
                self.detail = None;
                self.sent.clear();
                self.mapped = false;
                // it may have connected just before the document was opened
                if self.doc.is_none() && let Some(main) = &self.main {
                    let file = main.display().to_string();
                    self.tell(&json!({"type": "opening", "file": file}), &[]);
                }
                self.send_layout();
                false
            }
            Event::FromWindow(m) => {
                match m["type"].as_str().unwrap_or("") {
                    "view" => {
                        let width = m["width"].as_u64().unwrap_or(0).min(8192) as u32;
                        if width != self.width {
                            self.width = width;
                            self.sent.clear();
                        }
                        self.view = (m["first"].as_u64().unwrap_or(0) as usize, m["last"].as_u64().unwrap_or(0) as usize);
                    }
                    "detail" => self.detail = Detail::read(&m),
                    "theme" => {
                        if let Some(d) = &mut self.detail {
                            d.sent.clear();
                        }
                        self.tint = Tint::new(m["bg"].as_str().unwrap_or(""), m["fg"].as_str().unwrap_or(""));
                        self.sent.clear();
                    }
                    "click" => self.click(&m),
                    "search" => {
                        self.query = m["q"].as_str().unwrap_or("").to_owned();
                        self.search();
                    }
                    "select" => self.select(&m),
                    "hover" => {
                        let (i, x, y) = place(&m);
                        let rect = self.text(i).and_then(|t| t.run_at(x, y)).map(|r| flat(i, &r));
                        self.tell(&json!({"type": "hover", "rect": rect}), &[]);
                    }
                    _ => {}
                }
                false
            }
        }
    }

    fn switch(&mut self, main: &Path) {
        if self.main.as_deref() != Some(main) {
            // Before anything slow (fonts, the first compile), so the window has something to
            // show meanwhile
            let file = main.display().to_string();
            link::set_opening(Some(file.clone()));
            self.tell(&json!({"type": "opening", "file": file}), &[]);
        }
        let root = self.roots.iter().filter(|r| main.starts_with(r)).max_by_key(|r| r.as_os_str().len()).cloned()
            .or_else(|| main.parent().map(Path::to_path_buf)).unwrap_or_default();
        let done = match &mut self.world {
            Some(w) => w.open(&root, main),
            None => PreviewWorld::new(&root, main).map(|w| self.world = Some(w)),
        };
        if let Err(e) = done {
            eprintln!("typst-preview: {e}");
            return;
        }
        if self.main.as_deref() != Some(main) {
            self.sent.clear();
            self.doc = None; // or its pages would go out as the new document's
            self.prints.clear();
        }
        self.main = Some(main.to_path_buf());
        if let Some(w) = &mut self.world {
            for (path, text) in &self.open {
                let _ = w.set_text(path, Some(text.clone()));
            }
        }
    }

    fn compile(&mut self) {
        let Some(world) = &mut self.world else { return };
        world.refresh();
        let start = Instant::now();
        // a crash in the compiler (or a plugin) shouldn't take the preview down with it
        let world: &PreviewWorld = world;
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| typst::compile::<PagedDocument>(world)));
        comemo::evict(10);
        let Ok(result) = result else {
            self.good = false;
            self.tell(&json!({"type": "error", "errors": ["the Typst compiler crashed"]}), &[]);
            return;
        };
        let problems = result.output.as_ref().err().into_iter().flatten().chain(&result.warnings)
            .filter_map(|d| problem(world, d)).collect::<Vec<_>>();
        self.good = result.output.is_ok();
        let Some(world) = &mut self.world else { return };
        self.disk = world.disk_files().into_iter().map(|p| { let t = modified(&p); (p, t) }).collect();
        match result.output {
            Ok(doc) => {
                link::set_opening(None);
                self.prints = doc.pages().par_iter().map(render::fingerprint).collect();
                self.doc = Some(doc);
                self.mapped = false;
                self.texts.retain(|k, _| self.prints.contains(k));
                self.send_layout();
                self.follow();
                if !self.query.is_empty() {
                    self.search();
                }
                self.tell(&json!({"type": "compiled", "ms": start.elapsed().as_secs_f64() * 1000.0}), &[]);
            }
            // the last good pages stay up
            Err(errors) => {
                let text: Vec<_> = errors.iter().map(|e| e.message.to_string()).collect();
                self.tell(&json!({"type": "error", "errors": text}), &[]);
            }
        }
        let mut by_file: HashMap<PathBuf, Vec<Value>> = HashMap::new();
        for (path, p) in problems {
            by_file.entry(path).or_default().push(p);
        }
        for gone in std::mem::take(&mut self.troubled).into_iter().filter(|p| !by_file.contains_key(p)) {
            self.editor.problems(&gone, vec![]);
        }
        for (path, list) in by_file {
            self.editor.problems(&path, list);
            self.troubled.insert(path);
        }
    }

    fn disk_changed(&self) -> bool {
        self.disk.iter().any(|(p, t)| modified(p) != *t)
    }

    /// Page sizes in points, so the window can lay out pages it hasn't been sent yet.
    fn send_layout(&mut self) {
        let Some(doc) = &self.doc else { return };
        let pages: Vec<_> = doc.pages().iter().map(|p| json!([p.frame.width().to_pt(), p.frame.height().to_pt()])).collect();
        let file = self.main.as_ref().map(|p| p.display().to_string());
        self.tell(&json!({"type": "layout", "pages": pages, "file": file}), &[]);
    }

    /// Show the place just edited (the window scrolls only if it's out of view).
    fn follow(&mut self) {
        let Some((path, at)) = self.cursor.take() else { return };
        let (Some(w), Some(doc)) = (&self.world, &self.doc) else { return };
        let Some(source) = w.id(&path).and_then(|id| w.source(id).ok()) else { return };
        // after a space or a new line, the word before it: those aren't text on the page
        let at = source.text()[..source.text().floor_char_boundary(at)].trim_end().len();
        let Some(p) = typst_ide::jump_from_cursor(doc, &source, at).into_iter().next() else { return };
        self.tell(&json!({"type": "follow", "page": p.page.get() - 1, "x": p.point.x.to_pt(), "y": p.point.y.to_pt()}), &[]);
    }

    fn click(&mut self, m: &Value) {
        let (Some(w), Some(doc)) = (&self.world, &self.doc) else { return };
        let Some(page) = NonZeroUsize::new(m["page"].as_u64().unwrap_or(0) as usize + 1) else { return };
        let point = Point::new(Abs::pt(m["x"].as_f64().unwrap_or(0.0)), Abs::pt(m["y"].as_f64().unwrap_or(0.0)));
        match typst_ide::jump_from_click(w, doc, &PagedPosition { page, point }) {
            Some(Jump::File(id, at)) => {
                let (Some(path), Ok(source)) = (w.path(id), w.source(id)) else { return };
                let (line, column) = line_column(source.text(), at);
                self.editor.jump(&path, line, column);
            }
            Some(Jump::Url(url)) => {
                let url = url.as_str().to_owned();
                self.tell(&json!({"type": "url", "url": url}), &[]);
            }
            Some(Jump::Position(p)) => self.tell(
                &json!({"type": "goto", "page": p.page.get() - 1, "x": p.point.x.to_pt(), "y": p.point.y.to_pt()}), &[]),
            None => {}
        }
    }

    fn text(&mut self, i: usize) -> Option<&PageText> {
        let page = self.doc.as_ref()?.pages().get(i)?;
        Some(self.texts.entry(*self.prints.get(i)?).or_insert_with(|| PageText::new(&page.frame)))
    }

    fn search(&mut self) {
        let q = self.query.clone();
        let mut found = vec![];
        for i in 0..self.prints.len() {
            let Some(t) = self.text(i) else { continue };
            found.extend(t.find(&q).iter().map(|m| m.iter().map(|r| flat(i, r)).collect::<Vec<_>>()));
        }
        self.tell(&json!({"type": "matches", "q": q, "list": found}), &[]);
    }

    fn select(&mut self, m: &Value) {
        let (mut a, mut b) = (place(&m["from"]), place(&m["to"]));
        let (mut text, mut rects) = (String::new(), vec![]);
        if m["word"] == true {
            if let Some(t) = self.text(a.0) {
                let (s, r) = t.word(a.1, a.2);
                text = s;
                rects.extend(r.iter().map(|r| flat(a.0, r)));
            }
        } else {
            if b.0 < a.0 {
                std::mem::swap(&mut a, &mut b);
            }
            for i in a.0..=b.0.min(self.prints.len().saturating_sub(1)) {
                let Some(t) = self.text(i) else { continue };
                let (s, r) = t.select((i == a.0).then_some((a.1, a.2)), (i == b.0).then_some((b.1, b.2)));
                if !text.is_empty() {
                    text.push('\n');
                }
                text.push_str(&s);
                rects.extend(r.iter().map(|r| flat(i, r)));
            }
        }
        self.tell(&json!({"type": "selection", "text": text, "rects": rects}), &[]);
    }

    fn ask(&mut self, what: Ask, path: &Path, position: &Value) -> Result<Option<Value>, String> {
        let Some(w) = self.world.as_mut() else { return Ok(None) };
        let files = w.project_files();
        let w: &PreviewWorld = w;
        let Some(source) = w.id(path).and_then(|id| w.source(id).ok()) else { return Ok(None) };
        let at = crate::lsp::offset(source.text(), position, false);
        let doc = self.doc.as_ref();
        let sides = [Side::After, Side::Before];
        Ok(match what {
            Ask::Definition => sides.into_iter().find_map(|side| match typst_ide::definition(w, doc, &source, at, side)? {
                Definition::Span(span) => location(w, span),
                Definition::File(id) => {
                    let zero = json!({"line": 0, "character": 0});
                    Some(json!({"uri": crate::lsp::uri_of(&w.path(id)?), "range": {"start": zero, "end": zero}}))
                }
                Definition::Std(_) => None,
            }),
            Ask::Hover => sides.into_iter().find_map(|side| {
                let text = match typst_ide::tooltip(w, doc, &source, at, side)? {
                    Tooltip::Text(t) => t.to_string(),
                    Tooltip::Code(c) => format!("```typc\n{c}\n```"),
                };
                Some(json!({"contents": {"kind": "markdown", "value": text}}))
            }),
            Ask::Complete => typst_ide::autocomplete(w, doc, &source, at, false).map(|(from, list)| {
                let place = |i| { let (line, character) = line_column(source.text(), i); json!({"line": line, "character": character}) };
                let range = json!({"start": place(from), "end": place(at)});
                list.into_iter().filter(|c| c.kind == CompletionKind::Label).map(|c| json!({
                    "label": c.label.as_str(), "kind": 18, "detail": c.detail.as_deref(), "filterText": c.label.as_str(),
                    "textEdit": {"range": range, "newText": c.apply.as_deref().unwrap_or(&c.label)},
                })).collect()
            }),
            Ask::References => names::find(w, doc, &files, &source, at)
                .map(|f| f.spots.iter().filter_map(|s| spot(w, s)).collect()),
            Ask::CanRename => names::find(w, doc, &files, &source, at).and_then(|f| Some(spot(w, &f.here)?["range"].clone())),
            Ask::Rename(new) => {
                if !self.good {
                    return Err("fix the document's errors first: with them, uses could be missed".into());
                }
                let found = names::find(w, doc, &files, &source, at).ok_or("nothing to rename here")?;
                if let Some(why) = found.refuse(&new, w, &files) {
                    return Err(why);
                }
                self.try_rename(&found, &new)?;
                let w = self.world.as_ref().ok_or("no document")?;
                let mut changes = serde_json::Map::new();
                for s in &found.spots {
                    let at = spot(w, s).ok_or("a file can't be read")?;
                    changes.entry(at["uri"].as_str().unwrap_or("").to_owned()).or_insert_with(|| json!([])).as_array_mut().unwrap()
                        .push(json!({"range": at["range"], "newText": new}));
                }
                Some(json!({"changes": changes}))
            }
        })
    }

    /// Compile with the names changed, in memory only: a rename must leave the pages saying the
    /// same.
    fn try_rename(&mut self, found: &names::Found, new: &str) -> Result<(), String> {
        let (Some(w), Some(doc)) = (&mut self.world, &self.doc) else { return Err("no document".into()) };
        let mut files: HashMap<_, Vec<_>> = HashMap::new();
        for s in &found.spots {
            files.entry(s.file).or_default().push((s.from, s.to));
        }
        let mut before = vec![];
        for (id, mut spots) in files {
            let path = w.path(id).ok_or("a file can't be found")?;
            let bytes = w.file(id).map_err(|e| e.to_string())?;
            let mut text = bytes.as_str().map_err(|e| e.to_string())?.to_owned();
            spots.sort();
            for (a, b) in spots.into_iter().rev() {
                text.replace_range(a..b, new);
            }
            before.push((path, text));
        }
        for (path, text) in &before {
            w.set_text(path, Some(text.clone()))?;
        }
        w.refresh();
        let world: &PreviewWorld = w;
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| typst::compile::<PagedDocument>(world).output));
        let same = match &result {
            Ok(Ok(d)) => d.pages().len() == doc.pages().len()
                && d.pages().par_iter().zip(doc.pages()).all(|(a, b)| PageText::new(&a.frame).same_as(&PageText::new(&b.frame))),
            _ => false,
        };
        // as it was, compiled again so the world knows its files
        for (path, _) in &before {
            w.set_text(path, self.open.get(path).cloned())?;
        }
        w.refresh();
        let world: &PreviewWorld = w;
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| typst::compile::<PagedDocument>(world).output));
        if same { Ok(()) } else { Err(format!("renaming to “{new}” would change or break the document, so nothing was renamed")) }
    }

    /// Next to the source, on its own thread: a PDF takes longer than a preview.
    fn write_pdf(&self) {
        let (Some(doc), Some(main)) = (self.doc.clone(), &self.main) else { return };
        let to = main.with_extension("pdf");
        std::thread::spawn(move || match typst_pdf::pdf(&doc, &typst_pdf::PdfOptions::default()) {
            Ok(pdf) => {
                if let Err(e) = std::fs::write(&to, pdf) {
                    eprintln!("typst-preview: {}: {e}", to.display());
                }
            }
            Err(e) => eprintln!("typst-preview: no PDF: {}", e.first().map_or("", |e| e.message.as_str())),
        });
    }

    fn far(&self, i: usize) -> usize {
        self.view.0.saturating_sub(i).max(i.saturating_sub(self.view.1))
    }

    /// The pages the window should have, nearest the view first, as many as fit in KEEP_BYTES.
    fn wanted(&self) -> Vec<usize> {
        let Some(doc) = &self.doc else { return vec![] };
        if self.window.is_none() || self.width == 0 {
            return vec![];
        }
        let mut order: Vec<usize> = (0..self.prints.len()).collect();
        order.sort_by_key(|&i| self.far(i));
        let mut kept = 0;
        order.into_iter().take_while(|&i| {
            let size = doc.pages()[i].frame.size();
            kept += (self.width as f64 * self.width as f64 * size.y.to_pt() / size.x.to_pt()) as usize * 4;
            kept <= KEEP_BYTES || self.far(i) == 0
        }).collect()
    }

    /// Pages to draw next: those on view all at once, then a few at a time.
    fn next_pages(&self) -> Vec<usize> {
        let todo: Vec<usize> = self.wanted().into_iter().filter(|i| self.sent.get(i) != Some(&self.prints[*i])).collect();
        let on_view = todo.iter().filter(|&&i| self.far(i) == 0).count();
        todo.into_iter().take(if on_view > 0 { on_view } else { 8 }).collect()
    }

    /// The sharp parts, all in one go, so the window can swap them for the old ones at once.
    fn draw_detail(&mut self) {
        let (Some(d), Some(doc)) = (&mut self.detail, &self.doc) else { return };
        let prints: Vec<u128> = d.parts.iter().map(|(i, _)| self.prints.get(*i).copied().unwrap_or(0)).collect();
        if d.sent == prints || self.window.is_none() {
            return;
        }
        d.sent = prints;
        let drawn: Vec<_> = d.parts.par_iter().filter_map(|(i, part)| {
            Some((*i, *part, render::part(doc.pages().get(*i)?, d.width, *part, self.tint.as_ref())))
        }).collect();
        let (id, width, count) = (d.id, d.width, drawn.len());
        for (i, [x, y, ..], (w, h, px)) in drawn {
            self.tell(&json!({"type": "detail", "id": id, "of": count, "page": i, "full": width, "x": x, "y": y,
                "width": w, "height": h, "bytes": px.len()}), &px);
        }
    }

    fn draw(&mut self) {
        self.draw_detail();
        let pages = self.next_pages();
        let Some(doc) = self.doc.take() else { return };
        let drawn: Vec<_> = pages.par_iter().map(|&i| {
            let (w, h, px) = render::page(&doc.pages()[i], self.width, self.tint.as_ref());
            (i, w, h, px)
        }).collect();
        self.doc = Some(doc);
        for (i, w, h, px) in drawn {
            self.sent.insert(i, self.prints[i]);
            self.tell(&json!({"type": "page", "page": i, "width": w, "height": h, "bytes": px.len()}), &px);
        }
        // Free pages that are now too far away. Only ones not wanted, so nothing is sent and
        // dropped over and over.
        let wanted: HashSet<usize> = self.wanted().into_iter().collect();
        let gone: Vec<usize> = self.sent.keys().copied().filter(|i| !wanted.contains(i)).collect();
        if !gone.is_empty() {
            for i in &gone {
                self.sent.remove(i);
            }
            self.tell(&json!({"type": "drop", "pages": gone}), &[]);
        }
    }

    fn tell(&mut self, msg: &Value, pixels: &[u8]) {
        if let Some(out) = &mut self.window
            && link::send(out, msg, pixels).is_err()
        {
            self.window = None;
        }
    }
}

fn modified(p: &Path) -> Option<SystemTime> {
    std::fs::metadata(p).and_then(|m| m.modified()).ok()
}

/// A box as the window takes it: page, x, y, width, height.
fn flat(page: usize, r: &Rect) -> Value {
    json!([page, r.x0, r.y0, r.x1 - r.x0, r.y1 - r.y0])
}

fn place(m: &Value) -> (usize, f64, f64) {
    (m["page"].as_u64().unwrap_or(0) as usize, m["x"].as_f64().unwrap_or(0.0), m["y"].as_f64().unwrap_or(0.0))
}

/// Line and UTF-16 column, from 0.
pub fn line_column(text: &str, at: usize) -> (usize, usize) {
    let before = &text[..text.floor_char_boundary(at)];
    let start = before.rfind('\n').map_or(0, |i| i + 1);
    (before.matches('\n').count(), before[start..].encode_utf16().count())
}

fn spot(w: &PreviewWorld, s: &names::Spot) -> Option<Value> {
    let bytes = w.file(s.file).ok()?;
    let text = bytes.as_str().ok()?;
    let at = |i| { let (line, character) = line_column(text, i); json!({"line": line, "character": character}) };
    Some(json!({"uri": crate::lsp::uri_of(&w.path(s.file)?), "range": {"start": at(s.from), "end": at(s.to)}}))
}

/// Where a span is, as an LSP location. None in a package or a file that isn't text.
fn location(w: &PreviewWorld, span: impl Into<DiagSpan>) -> Option<Value> {
    let span = span.into();
    let (id, range) = (span.id()?, w.range(span)?);
    let (path, source) = (w.path(id)?, w.source(id).ok()?);
    let at = |i| { let (line, character) = line_column(source.text(), i); json!({"line": line, "character": character}) };
    Some(json!({"uri": crate::lsp::uri_of(&path), "range": {"start": at(range.start), "end": at(range.end)}}))
}

fn problem(w: &PreviewWorld, d: &SourceDiagnostic) -> Option<(PathBuf, Value)> {
    // one inside a package shows at the line of the project that led to it
    let ours = |s: &DiagSpan| s.id().is_some_and(|id| *id.root() == typst::syntax::VirtualRoot::Project);
    let trace = d.trace.iter().map(|t| DiagSpan::from(t.span));
    let place = std::iter::once(d.span).chain(trace).find(ours).and_then(|s| {
        Some((w.path(s.id()?)?, location(w, s)?["range"].clone()))
    });
    let zero = json!({"line": 0, "character": 0});
    let (path, range) = place.or_else(|| Some((w.path(w.main())?, json!({"start": zero, "end": zero}))))?;
    let mut message = d.message.to_string();
    for h in &d.hints {
        message.push_str(&format!("\nhint: {}", h.v));
    }
    let severity = if d.severity == Severity::Error { 1 } else { 2 };
    Some((path, json!({"range": range, "severity": severity, "source": "typst", "message": message})))
}
