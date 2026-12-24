//! The words on a page and where they are: for search, selecting and highlighting.
use typst::layout::{Abs, Frame, FrameItem, Point, Transform};

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rect { pub x0: f64, pub y0: f64, pub x1: f64, pub y1: f64 }

impl Rect {
    fn join(self, o: Rect) -> Rect {
        Rect { x0: self.x0.min(o.x0), y0: self.y0.min(o.y0), x1: self.x1.max(o.x1), y1: self.y1.max(o.y1) }
    }
    /// Mostly at the same height: on one line.
    fn level(&self, o: &Rect) -> bool {
        let over = self.y1.min(o.y1) - self.y0.max(o.y0);
        over > 0.5 * (self.y1 - self.y0).min(o.y1 - o.y0)
    }
    /// How far a point is, up and down counting more, so the line it's level with wins.
    fn distance(&self, x: f64, y: f64) -> f64 {
        let dx = (self.x0 - x).max(x - self.x1).max(0.0);
        let dy = (self.y0 - y).max(y - self.y1).max(0.0);
        dx + dy * 8.0
    }
}

/// One glyph's text (a ligature has several letters), or a space or line break between runs.
struct Piece { text: String, rect: Option<Rect>, run: usize }

#[derive(Default)]
pub struct PageText { pieces: Vec<Piece>, runs: usize }

impl PageText {
    pub fn new(frame: &Frame) -> Self {
        let mut t = Self::default();
        t.collect(frame, Transform::identity());
        t
    }

    /// The same words in the same order.
    pub fn same_as(&self, o: &Self) -> bool {
        self.pieces.iter().map(|p| &p.text).eq(o.pieces.iter().map(|p| &p.text))
    }

    fn collect(&mut self, frame: &Frame, ts: Transform) {
        for (pos, item) in frame.items() {
            let ts = ts.pre_concat(Transform::translate(pos.x, pos.y));
            match item {
                FrameItem::Group(g) => self.collect(&g.frame, ts.pre_concat(g.transform)),
                FrameItem::Text(item) => {
                    self.runs += 1;
                    let mut x = Abs::zero();
                    for (n, g) in item.glyphs.iter().enumerate() {
                        let w = g.x_advance.at(item.size);
                        let a = Point::new(x, item.size * -0.78).transform(ts);
                        let b = Point::new(x + w, item.size * 0.24).transform(ts);
                        x += w;
                        let r = Rect {
                            x0: a.x.min(b.x).to_pt(), y0: a.y.min(b.y).to_pt(),
                            x1: a.x.max(b.x).to_pt(), y1: a.y.max(b.y).to_pt(),
                        };
                        if n == 0 {
                            self.separate(&r);
                        }
                        let text = item.text.get(g.range.start as usize..g.range.end as usize).unwrap_or("").to_owned();
                        self.pieces.push(Piece { text, rect: Some(r), run: self.runs });
                    }
                }
                _ => {}
            }
        }
    }

    /// Runs of text don't say what's between them: a new line, a space, or nothing.
    fn separate(&mut self, next: &Rect) {
        let Some(last) = self.pieces.last() else { return };
        let Some(r) = last.rect else { return };
        let blank = last.text.ends_with(char::is_whitespace);
        let gap = next.x0 - r.x1;
        let between = if !r.level(next) || gap < -(r.y1 - r.y0) { "\n" }
            else if gap > 0.12 * (r.y1 - r.y0) && !blank { " " } else { return };
        self.pieces.push(Piece { text: between.into(), rect: None, run: 0 });
    }

    fn rects(&self, pieces: &[Piece]) -> Vec<Rect> {
        let mut out: Vec<Rect> = vec![];
        for r in pieces.iter().filter_map(|p| p.rect) {
            match out.last_mut() {
                Some(l) if l.level(&r) && r.x0 - l.x1 < 2.0 * (r.y1 - r.y0) && r.x0 > l.x0 - 1.0 => *l = l.join(r),
                _ => out.push(r),
            }
        }
        out
    }

    /// Every match, each as its boxes (two when it goes over a line end). Words broken with a
    /// hyphen are found whole; a capital in the query makes it case-sensitive.
    pub fn find(&self, query: &str) -> Vec<Vec<Rect>> {
        let cased = query.chars().any(char::is_uppercase);
        let fold = |c: char| if cased { c } else { c.to_lowercase().next().unwrap_or(c) };
        let words: Vec<String> = query.split_whitespace().map(|w| w.chars().map(fold).collect()).collect();
        let needle: Vec<char> = words.join(" ").chars().collect();
        if needle.is_empty() {
            return vec![];
        }
        let mut hay: Vec<(char, usize)> = vec![];
        for (i, p) in self.pieces.iter().enumerate() {
            if p.text == "\n" && self.hyphenated(i) {
                while hay.last().is_some_and(|(c, _)| is_hyphen(*c)) {
                    hay.pop();
                }
                continue;
            }
            for c in p.text.chars().filter(|&c| c != '\u{ad}') {
                if !c.is_whitespace() {
                    hay.push((fold(c), i));
                } else if hay.last().is_some_and(|(c, _)| *c != ' ') {
                    hay.push((' ', i));
                }
            }
        }
        let (mut out, mut at) = (vec![], 0);
        while at + needle.len() <= hay.len() {
            if hay[at..at + needle.len()].iter().zip(&needle).all(|(h, n)| h.0 == *n) {
                out.push(self.rects(&self.pieces[hay[at].1..=hay[at + needle.len() - 1].1]));
                at += needle.len();
            } else {
                at += 1;
            }
        }
        out
    }

    /// Whether the line break at `i` is inside a word: a hyphen before, a small letter after.
    fn hyphenated(&self, i: usize) -> bool {
        let before = i.checked_sub(1).and_then(|k| self.pieces[k].text.chars().last());
        let after = self.pieces.get(i + 1).and_then(|p| p.text.chars().next());
        before.is_some_and(is_hyphen) && after.is_some_and(char::is_lowercase)
    }

    fn nearest(&self, x: f64, y: f64) -> Option<(usize, f64)> {
        self.pieces.iter().enumerate().filter_map(|(i, p)| Some((i, p.rect?.distance(x, y))))
            .min_by(|a, b| a.1.total_cmp(&b.1))
    }

    /// The text between two places (None: from the start, or to the end), and its boxes.
    pub fn select(&self, from: Option<(f64, f64)>, to: Option<(f64, f64)>) -> (String, Vec<Rect>) {
        let at = |p: Option<(f64, f64)>, or: usize| p.map_or(Some(or), |(x, y)| self.nearest(x, y).map(|n| n.0));
        let (Some(a), Some(b)) = (at(from, 0), at(to, self.pieces.len().saturating_sub(1))) else { return Default::default() };
        self.slice(a.min(b), a.max(b))
    }

    pub fn word(&self, x: f64, y: f64) -> (String, Vec<Rect>) {
        let Some((i, d)) = self.nearest(x, y) else { return Default::default() };
        let part = |k: usize| self.pieces[k].text.chars().any(|c| c.is_alphanumeric() || c == '_');
        if d > 3.0 || !part(i) {
            return Default::default();
        }
        let a = (0..i).rev().take_while(|&k| part(k)).last().unwrap_or(i);
        let b = (i..self.pieces.len()).take_while(|&k| part(k)).last().unwrap_or(i);
        self.slice(a, b)
    }

    fn slice(&self, a: usize, b: usize) -> (String, Vec<Rect>) {
        let Some(range) = self.pieces.get(a..=b) else { return Default::default() };
        let mut text = String::new();
        for (k, p) in range.iter().enumerate() {
            if p.text == "\n" && k > 0 && self.hyphenated(a + k) {
                while text.ends_with(is_hyphen) {
                    text.pop();
                }
            } else {
                text.push_str(&p.text);
            }
        }
        (text, self.rects(range))
    }

    /// The run of text at a place: what a click there would go to.
    pub fn run_at(&self, x: f64, y: f64) -> Option<Rect> {
        let (i, d) = self.nearest(x, y)?;
        if d > 1.0 {
            return None;
        }
        let run = self.pieces[i].run;
        self.pieces.iter().filter(|p| p.run == run).filter_map(|p| p.rect).reduce(Rect::join)
    }
}

fn is_hyphen(c: char) -> bool {
    matches!(c, '-' | '\u{2010}' | '\u{ad}')
}

#[cfg(test)]
mod tests {
    use super::*;

    fn page(lines: &[&str]) -> PageText {
        let mut t = PageText::default();
        for (n, l) in lines.iter().enumerate() {
            t.runs += 1;
            for (i, c) in l.chars().enumerate() {
                let (x, y) = (i as f64 * 5.0, n as f64 * 12.0);
                let r = Rect { x0: x, y0: y, x1: x + 5.0, y1: y + 10.0 };
                if i == 0 { t.separate(&r) }
                t.pieces.push(Piece { text: c.into(), rect: Some(r), run: t.runs });
            }
        }
        t
    }

    #[test]
    fn finds_across_lines_and_hyphens() {
        let t = page(&["The charac-", "ters live in Two", "lines"]);
        assert_eq!(t.find("characters").len(), 1);
        assert_eq!(t.find("characters")[0].len(), 2);
        assert_eq!(t.find("two lines").len(), 1);
        assert_eq!(t.find("two").len(), 1);
        assert_eq!(t.find("TWO").len(), 0);
        assert_eq!(t.find("li").len(), 2);
        assert_eq!(t.find("  ").len(), 0);
    }

    #[test]
    fn selects_words_and_ranges() {
        let t = page(&["The charac-", "ters live"]);
        assert_eq!(t.word(6.0, 5.0).0, "The");
        assert_eq!(t.select(Some((21.0, 5.0)), Some((18.0, 17.0))).0, "characters");
        assert_eq!(t.select(None, None).0, "The characters live");
        assert!(t.run_at(200.0, 5.0).is_none());
    }
}
