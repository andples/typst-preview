//! Labels, citations and names: where they're used, and renaming them everywhere.
use typst::World;
use typst::syntax::ast::AstNode;
use typst::syntax::{FileId, LinkedNode, Side, Source, Span, SyntaxKind, VirtualRoot, ast, is_ident, is_valid_label_literal_id};
use typst_ide::{Definition, NamedItem, definition, named_items};
use typst_layout::PagedDocument;

use crate::world::PreviewWorld;

/// A place in a file, as bytes.
#[derive(Clone, Debug, PartialEq)]
pub struct Spot { pub file: FileId, pub from: usize, pub to: usize, pub declares: bool }

pub enum Name { Label(String), Item { name: String, defined: Span } }

pub struct Found { pub name: Name, pub here: Spot, pub spots: Vec<Spot>, unsure: bool }

fn leaves<'a>(node: &LinkedNode<'a>, out: &mut Vec<LinkedNode<'a>>) {
    if node.children().len() == 0 {
        out.push(node.clone());
    }
    for c in node.children() {
        leaves(&c, out);
    }
}

/// `@x`, `<x>`: the label's name and where it starts. Punctuation after an @ isn't part of it.
fn label(leaf: &LinkedNode) -> Option<(String, usize)> {
    let text = leaf.leaf_text();
    match leaf.kind() {
        SyntaxKind::RefMarker => Some((text.strip_prefix('@')?.to_owned(), leaf.offset() + 1)),
        SyntaxKind::Label => Some((text.strip_prefix('<')?.strip_suffix('>')?.to_owned(), leaf.offset() + 1)),
        _ => None,
    }
}

/// Whether this is where a name is made: a variable, function or parameter, not a use of one.
fn declares(leaf: &LinkedNode) -> bool {
    let Some(parent) = leaf.parent() else { return false };
    let after = |kind| parent.children().take_while(|c| c.offset() < leaf.offset()).any(|c| c.kind() == kind);
    match parent.kind() {
        SyntaxKind::Params => true,
        SyntaxKind::Named => leaf.index() == 0 && parent.parent_kind() == Some(SyntaxKind::Params),
        SyntaxKind::LetBinding => !after(SyntaxKind::Eq),
        SyntaxKind::Closure => leaf.index() == 0,
        SyntaxKind::ForLoop => !after(SyntaxKind::In),
        SyntaxKind::Destructuring => parent.parent_kind() != Some(SyntaxKind::DestructAssignment),
        _ => false,
    }
}

fn defined(world: &PreviewWorld, doc: Option<&PagedDocument>, source: &Source, leaf: &LinkedNode) -> Option<Definition> {
    if declares(leaf) {
        return Some(Definition::Span(leaf.span()));
    }
    if leaf.kind() == SyntaxKind::MathIdent {  // which `definition` doesn't look up
        let name = leaf.leaf_text();
        return named_items(world, leaf.clone(), |i| {
            let (n, span) = match &i {
                NamedItem::Var(i) | NamedItem::Fn(i) => (i.as_str(), i.span()),
                NamedItem::Import(n, span, _) => (n.as_str(), *span),
                _ => return None,
            };
            (n == name).then_some(Definition::Span(span))
        });
    }
    definition(world, doc, source, leaf.offset(), Side::After)
}

/// Entries of a bibliography file with this key.
fn entries(name: &str, text: &str, yaml: bool) -> Vec<(usize, usize)> {
    let mut out = vec![];
    let mut at = 0;
    for line in text.split_inclusive('\n') {
        let key = if yaml {
            line.split_once(':').map(|(k, _)| (0, k)).filter(|(_, k)| !k.starts_with([' ', '#', '-']))
                .map(|(i, k)| if k.starts_with(['"', '\'']) { (i + 1, k.trim_matches(['"', '\''])) } else { (i, k) })
        } else {
            let lead = line.len() - line.trim_start().len();
            line.trim_start().strip_prefix('@').and_then(|l| l.split_once('{')).filter(|(kind, _)| kind.trim().chars().all(char::is_alphabetic))
                .and_then(|(kind, rest)| {
                    let pad = rest.len() - rest.trim_start().len();
                    let key = rest.trim_start().split([',', '\n']).next()?.trim_end();
                    Some((lead + 1 + kind.len() + 1 + pad, key))
                })
        };
        if let Some((i, k)) = key && k == name {
            out.push((at + i, at + i + k.len()));
        }
        at += line.len();
    }
    out
}

pub fn find(world: &PreviewWorld, doc: Option<&PagedDocument>, files: &[FileId], source: &Source, at: usize) -> Option<Found> {
    let root = LinkedNode::new(source.root());
    let named = |l: &LinkedNode| label(l).is_some() || matches!(l.kind(), SyntaxKind::Ident | SyntaxKind::MathIdent);
    let leaf = [Side::After, Side::Before].into_iter().filter_map(|s| root.leaf_at(at, s)).find(named)?;
    let spot = |file, from, len, declares| Spot { file, from, to: from + len, declares };
    let (name, here) = match label(&leaf) {
        Some((n, i)) => { let len = n.len(); (Name::Label(n), spot(source.id(), i, len, false)) }
        None => {
            let span = match defined(world, doc, source, &leaf) {
                Some(Definition::Span(s)) if s.id().is_some_and(|i| *i.root() == VirtualRoot::Project) => s,
                Some(_) => return None, // from the standard library or a package
                None => leaf.span(),
            };
            let name = leaf.leaf_text().to_string();
            (Name::Item { name, defined: span }, spot(source.id(), leaf.offset(), leaf.leaf_text().len(), false))
        }
    };
    let (mut spots, mut unsure) = (vec![], false);
    for &id in files {
        let extension = id.vpath().extension().unwrap_or("").to_lowercase();
        if let (Name::Label(n), "bib" | "yml" | "yaml") = (&name, extension.as_str()) {
            let Some(text) = world.file(id).ok().and_then(|b| b.as_str().map(str::to_owned).ok()) else { continue };
            spots.extend(entries(n, &text, extension != "bib").into_iter().map(|(from, to)| Spot { file: id, from, to, declares: true }));
        }
        if extension != "typ" {
            continue;
        }
        let Ok(source) = world.source(id) else { continue };
        let mut all = vec![];
        leaves(&LinkedNode::new(source.root()), &mut all);
        for leaf in all {
            match &name {
                Name::Label(n) => if let Some((m, i)) = label(&leaf) && m == *n {
                    // `<x>` after something names it; inside brackets it refers to it
                    let declares = leaf.kind() == SyntaxKind::Label && !matches!(leaf.parent_kind(), Some(SyntaxKind::Args));
                    spots.push(spot(id, i, n.len(), declares));
                },
                Name::Item { name, defined: d } => {
                    if !matches!(leaf.kind(), SyntaxKind::Ident | SyntaxKind::MathIdent) || leaf.leaf_text() != name {
                        continue;
                    }
                    if leaf.span() == *d {
                        spots.push(spot(id, leaf.offset(), name.len(), true));
                        // a parameter callers pass by name
                        unsure |= leaf.parent_kind() == Some(SyntaxKind::Named);
                        continue;
                    }
                    match defined(world, doc, &source, &leaf) {
                        Some(Definition::Span(s)) if s == *d => spots.push(spot(id, leaf.offset(), name.len(), false)),
                        Some(_) => {}
                        // may be this one: a field of a module, an argument passed by name
                        None => unsure |= leaf.cast::<ast::Ident>().is_some(),
                    }
                }
            }
        }
    }
    Some(Found { name, here, spots, unsure })
}

impl Found {
    /// Why it can't be renamed to this, if it can't.
    pub fn refuse(&self, new: &str, world: &PreviewWorld, files: &[FileId]) -> Option<String> {
        let taken = |ok: &dyn Fn(&LinkedNode) -> bool| files.iter().filter(|f| f.vpath().extension() == Some("typ"))
            .filter_map(|&f| world.source(f).ok()).any(|s| { let mut all = vec![]; leaves(&LinkedNode::new(s.root()), &mut all); all.iter().any(ok) });
        match &self.name {
            Name::Label(old) => {
                if !is_valid_label_literal_id(new) { return Some(format!("“{new}” can't be a label")) }
                if !self.spots.iter().any(|s| s.declares) { return Some(format!("can't find where “{old}” is defined")) }
                if new != old && (taken(&|l| label(l).is_some_and(|(n, _)| n == new))
                    || files.iter().any(|&f| matches!(f.vpath().extension(), Some("bib" | "yml" | "yaml")) && world.file(f).ok()
                        .and_then(|b| b.as_str().map(|t| !entries(new, t, f.vpath().extension() != Some("bib")).is_empty()).ok()).unwrap_or(false))) {
                    return Some(format!("“{new}” is already used"));
                }
            }
            Name::Item { name, .. } => {
                if !is_ident(new) { return Some(format!("“{new}” can't be a name")) }
                if self.unsure { return Some(format!("some uses of “{name}” can't be told apart, so nothing was renamed")) }
                if new != name && taken(&|l| l.leaf_text() == new && matches!(l.kind(), SyntaxKind::Ident | SyntaxKind::MathIdent)) {
                    return Some(format!("“{new}” is already used"));
                }
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn finds_entries() {
        let t = "% x\n@article{smith2020,\n title={smith2020}\n}\n  @book{ jones ,\n";
        assert_eq!(super::entries("smith2020", t, false).iter().map(|r| &t[r.0..r.1]).collect::<Vec<_>>(), ["smith2020"]);
        assert_eq!(super::entries("jones", t, false).iter().map(|r| &t[r.0..r.1]).collect::<Vec<_>>(), ["jones"]);
        let y = "smith:\n  title: smith\njones:\n  smith: 1\n";
        assert_eq!(super::entries("smith", y, true), [(0, 5)]);
    }
}
