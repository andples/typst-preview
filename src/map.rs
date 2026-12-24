//! Which place in the source is where on the pages: for following the editor's view, and the
//! headings to move between.
use std::collections::HashMap;

use serde_json::{Value, json};
use typst::foundations::{NativeElement, StyleChain};
use typst::introspection::Introspector;
use typst::layout::{Abs, Frame, FrameItem, Point, Transform};
use typst::model::HeadingElem;
use typst::syntax::{FileId, Source, Span, VirtualRoot};
use typst::{World, WorldExt};
use typst_layout::PagedDocument;

use crate::world::PreviewWorld;

/// Where a run of text starts: byte offset in the file, page, and height on it in points.
struct Start { at: usize, page: usize, y: f64 }

fn collect(frame: &Frame, ts: Transform, page: usize, out: &mut Vec<(Span, usize, usize, f64)>) {
    for (pos, item) in frame.items() {
        let ts = ts.pre_concat(Transform::translate(pos.x, pos.y));
        match item {
            FrameItem::Group(g) => collect(&g.frame, ts.pre_concat(g.transform), page, out),
            FrameItem::Text(t) => {
                let top = Point::new(Abs::zero(), t.size * -0.78).transform(ts).y.to_pt();
                if let Some(g) = t.glyphs.iter().find(|g| !g.span.0.is_detached()) {
                    out.push((g.span.0, g.span.1 as usize, page, top));
                }
            }
            _ => {}
        }
    }
}

/// Keeps the longest run of places that come in the same order in the source and on the pages.
/// What's left out is shown away from where it's written: headings in the table of contents,
/// page headers, footnotes, floating figures, text from functions.
fn in_order(starts: Vec<Start>) -> Vec<Start> {
    // `starts` is in page order (columns too: that's the order things are laid out in)
    let (mut tails, mut before): (Vec<usize>, Vec<Option<usize>>) = (vec![], vec![None; starts.len()]);
    for i in 0..starts.len() {
        let n = tails.partition_point(|&t| starts[t].at < starts[i].at);
        before[i] = n.checked_sub(1).map(|n| tails[n]);
        if n == tails.len() { tails.push(i) } else { tails[n] = i }
    }
    let (mut keep, mut next) = (vec![false; starts.len()], tails.last().copied());
    while let Some(i) = next {
        keep[i] = true;
        next = before[i];
    }
    starts.into_iter().zip(keep).filter_map(|(s, k)| k.then_some(s)).collect()
}

/// The starts of every line, so a place's line isn't counted from the top each time.
struct Lines { source: Source, starts: Vec<usize> }

impl Lines {
    fn new(source: Source) -> Self {
        let starts = std::iter::once(0).chain(source.text().match_indices('\n').map(|(i, _)| i + 1)).collect();
        Self { source, starts }
    }
    /// Line, and characters into it.
    fn place(&self, at: usize) -> (usize, usize) {
        let line = self.starts.partition_point(|&s| s <= at) - 1;
        let text = self.source.text();
        (line, text[self.starts[line]..text.floor_char_boundary(at.min(text.len()))].chars().count())
    }
}

/// `files`: for each file of the project, [line, column, page, y] in order. `headings`: [level,
/// title, page, y].
pub fn of(world: &PreviewWorld, doc: &PagedDocument) -> Value {
    let mut found = vec![];
    for (i, page) in doc.pages().iter().enumerate() {
        collect(&page.frame, Transform::identity(), i, &mut found);
    }
    let mut spans: HashMap<Span, Option<usize>> = HashMap::new();
    let mut files: HashMap<FileId, Vec<Start>> = HashMap::new();
    for (span, offset, page, y) in found {
        let Some(id) = span.id().filter(|id| *id.root() == VirtualRoot::Project) else { continue };
        let start = *spans.entry(span).or_insert_with(|| world.range(span).map(|r| r.start));
        if let Some(at) = start {
            files.entry(id).or_default().push(Start { at: at + offset, page, y });
        }
    }
    let round = |y: f64| (y * 10.0).round() / 10.0;
    let files: serde_json::Map<String, Value> = files.into_iter().filter_map(|(id, starts)| {
        let lines = Lines::new(world.source(id).ok()?);
        let list: Vec<_> = in_order(starts).into_iter().map(|s| {
            let (line, column) = lines.place(s.at);
            json!([line, column, s.page, round(s.y)])
        }).collect();
        Some((world.path(id)?.display().to_string(), Value::from(list)))
    }).collect();
    let introspector = doc.introspector();
    let headings: Vec<_> = introspector.query(&HeadingElem::ELEM.select()).iter().filter_map(|h| {
        let level = h.to_packed::<HeadingElem>()?.resolve_level(StyleChain::default()).get();
        let at = introspector.position(h.location()?)?;
        let title = h.to_packed::<HeadingElem>()?.body.plain_text();
        Some(json!([level, title.as_str(), at.page.get() - 1, round(at.point.y.to_pt())]))
    }).collect();
    json!({"type": "map", "files": files, "headings": headings})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_what_is_in_order() {
        // a table of contents (90, 200) before the text, a footnote (50) after it
        let s = [90, 200, 10, 40, 90, 120, 50, 200, 230].map(|at| Start { at, page: 0, y: 0.0 });
        let got: Vec<_> = in_order(s.into()).iter().map(|s| s.at).collect();
        assert_eq!(got, [10, 40, 90, 120, 200, 230]);
    }
}
