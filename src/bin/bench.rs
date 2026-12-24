//! bench ROOT MAIN.typ WIDTH: compile, draw and type into a document (in memory only).
use rayon::prelude::*;
use std::{path::PathBuf, time::Instant};
use typst_layout::PagedDocument;
use typst_preview::{render, world::PreviewWorld};

fn ms(t: Instant) -> f64 { t.elapsed().as_secs_f64() * 1000.0 }
fn compile(w: &PreviewWorld) -> Option<PagedDocument> {
    let r = typst::compile::<PagedDocument>(w);
    match r.output { Ok(d) => Some(d), Err(e) => { for x in e.iter().take(3) { println!("error: {}", x.message) } None } }
}
fn rss() -> String {
    let o = std::process::Command::new("ps").args(["-o", "rss=", "-p", &std::process::id().to_string()]).output().unwrap();
    format!("{} MB", String::from_utf8_lossy(&o.stdout).trim().parse::<u64>().unwrap_or(0) / 1024)
}
fn main() {
    let a: Vec<String> = std::env::args().collect();
    let (root, main, width) = (PathBuf::from(&a[1]), PathBuf::from(&a[2]), a[3].parse::<u32>().unwrap());
    let t = Instant::now(); let mut w = PreviewWorld::new(&root, &main).unwrap(); println!("start-up (fonts)      {:7.1} ms", ms(t));
    let t = Instant::now(); let doc = compile(&w).expect("compiles"); println!("first compile         {:7.1} ms, {} pages, {}", ms(t), doc.pages().len(), rss());
    let mut each: Vec<f64> = doc.pages().iter().map(|p| { let t = Instant::now(); std::hint::black_box(render::page(p, width, None)); ms(t) }).collect();
    each.sort_by(f64::total_cmp);
    println!("draw one page @{width}px  median {:.1} ms, slowest {:.1} ms", each[each.len() / 2], each.last().unwrap());
    let t = Instant::now(); let img: Vec<_> = doc.pages().par_iter().map(|p| render::page(p, width, None)).collect();
    println!("draw all pages        {:7.1} ms (all cores), {} MB of pixels, {}", ms(t), img.iter().map(|i| i.2.len()).sum::<usize>() >> 20, rss());
    if let Some(dir) = a.get(4) { std::fs::create_dir_all(dir).unwrap(); for (i, p) in img.iter().enumerate() { std::fs::write(format!("{dir}/{i}-{}x{}.rgba", p.0, p.1), &p.2).unwrap() } return }
    drop(img);
    let text = std::fs::read_to_string(&main).unwrap();
    let mut prints: Vec<u128>;
    // prose lines at the start, middle and end; type a sentence into each, one letter at a time
    let lines: Vec<usize> = text.match_indices('\n').map(|(i, _)| i + 1).filter(|&i| {
        let l = text[i..].lines().next().unwrap_or(""); l.len() > 80 && l.starts_with(|c: char| c.is_ascii_uppercase()) }).collect();
    for (name, at) in [("start", lines[lines.len() / 20]), ("middle", lines[lines.len() / 2]), ("end", lines[lines.len() * 19 / 20])] {
        let at = at + text[at..].find(' ').unwrap();
        let (mut c, mut h, mut d, mut tot, mut n) = (vec![], vec![], vec![], vec![], vec![]);
        // moving to a new place isn't typing: undo the last place's edit first, untimed
        w.set_text(&main, Some(text.clone())).unwrap(); w.refresh(); prints = compile(&w).unwrap().pages().iter().map(render::fingerprint).collect();
        let typed = " and here is a longer stretch of typing that wraps over several lines of the paragraph so that the text after it has to move down";
        let mut slow = vec![];
        for k in 1..=typed.len() {
            let mut s = text.clone(); s.insert_str(at, &typed[..k]);
            let all = Instant::now();
            w.set_text(&main, Some(s)).unwrap(); w.refresh();
            let t = Instant::now(); let Some(doc) = compile(&w) else { continue }; c.push(ms(t));
            let t = Instant::now(); let new: Vec<u128> = doc.pages().par_iter().map(render::fingerprint).collect(); h.push(ms(t));
            let changed: Vec<usize> = (0..new.len()).filter(|&i| prints.get(i) != Some(&new[i])).collect();
            // what must be on screen: the edited page and one neighbour
            let t = Instant::now(); changed.par_iter().take(2).for_each(|&i| { std::hint::black_box(render::page(&doc.pages()[i], width, None)); }); d.push(ms(t));
            tot.push(ms(all)); if ms(all) > 60.0 { slow.push(format!("#{k} {:.0}ms/{}p", ms(all), changed.len())) } n.push(changed.len() as f64); prints = new; comemo::evict(10);
        }
        let q = |v: &mut Vec<f64>| { v.sort_by(f64::total_cmp); format!("{:.0} (max {:.0})", v[v.len() / 2], v[v.len() - 1]) };
        println!("typing at {name:6}: keystroke to pixels {} ms = compile {} + compare {} + draw {}; pages changed {}", q(&mut tot), q(&mut c), q(&mut h), q(&mut d), q(&mut n));
        println!("    over 60 ms: {}", if slow.is_empty() { "none".into() } else { slow.join(", ") });
    }
    println!("memory after typing   {}", rss());
}
