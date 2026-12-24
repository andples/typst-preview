//! Pages to pixels.
use std::collections::HashMap;

use parking_lot::Mutex;
use rayon::prelude::*;
use typst::foundations::Smart;
use typst::layout::{Frame, FrameItem, Point, Size};
use typst::utils::{Scalar, hash128};
use typst::visualize::{Color, Geometry, Image, ImageKind, Paint};
use typst_layout::Page;
use typst_render::RenderOptions;

/// Changes only when what's on the page does.
pub fn fingerprint(page: &Page) -> u128 {
    hash128(page)
}

/// Part of a page, `width` pixels wide if it were whole: what's on view when zoomed in.
pub fn part(page: &Page, width: u32, [x, y, w, h]: [u32; 4], tint: Option<&Tint>) -> (u32, u32, Vec<u8>) {
    let pt = |px: u32| page.frame.width() * (px as f64 / width as f64);
    // in bands, one for each core
    let tall = h.div_ceil(rayon::current_num_threads() as u32).max(64);
    let bands: Vec<_> = (0..h).step_by(tall as usize).collect::<Vec<_>>().into_par_iter().map(|top| {
        let mut frame = Frame::hard(Size::new(pt(w), pt(tall.min(h - top))));
        frame.push_frame(Point::new(-pt(x), -pt(y + top)), page.frame.clone());
        self::page(&Page { frame, ..page.clone() }, w, tint)
    }).collect();
    let high = bands.iter().map(|b| b.1).sum();
    (w, high, bands.into_iter().map(|b| b.2).collect::<Vec<_>>().concat())
}

/// A page as BGRA pixels, the order the graphics card takes, `width` pixels wide. Recoloured for
/// the theme, but not photos and screenshots.
pub fn page(page: &Page, width: u32, tint: Option<&Tint>) -> (u32, u32, Vec<u8>) {
    let scale = width as f64 / page.frame.width().to_pt();
    let options = RenderOptions { pixel_per_pt: Scalar::new(scale), render_bleed: false };
    let map = typst_render::render(page, &options);
    let (w, h) = (map.width(), map.height());
    let mut px = map.take();
    // where the photos are: the same page with only them on it, as black boxes. That way it's
    // right for turned and cropped ones too.
    let photos = tint.and_then(|_| only_photos(&page.frame)).map(|frame| {
        typst_render::render(&Page { frame, fill: Smart::Custom(None), ..page.clone() }, &options).take()
    });
    match tint {
        Some(Tint([r, g, b])) => {
            let tinted = |p: [u8; 4]| [b[p[2] as usize], g[p[1] as usize], r[p[0] as usize], 255];
            let pixels = px.as_chunks_mut::<4>().0;
            match &photos {
                None => pixels.iter_mut().for_each(|p| *p = tinted(*p)),
                Some(m) => for (p, m) in pixels.iter_mut().zip(m.as_chunks::<4>().0) {
                    // at a photo's edge a pixel is part photo, part white paper: only the
                    // paper's part changes
                    let part = 255 - m[3] as u32;
                    let edge = |v: u8, t: &[u8; 256]| v.saturating_sub(((255 - t[255] as u32) * part / 255) as u8);
                    *p = if part == 255 { tinted(*p) } else { [edge(p[2], b), edge(p[1], g), edge(p[0], r), 255] };
                },
            }
        }
        None => px.as_chunks_mut::<4>().0.iter_mut().for_each(|p| p.swap(0, 2)),
    }
    (w, h, px)
}

/// The frame with every photo as a black box and nothing else. None without photos.
fn only_photos(frame: &Frame) -> Option<Frame> {
    let mut out = Frame::new(frame.size(), frame.kind());
    for (pos, item) in frame.items() {
        match item {
            FrameItem::Group(g) => if let Some(f) = only_photos(&g.frame) {
                let mut g = g.clone();
                g.frame = f;
                out.push(*pos, FrameItem::Group(g));
            },
            FrameItem::Image(image, size, span) if is_photo(image) => {
                out.push(*pos, FrameItem::Shape(Geometry::Rect(*size).filled(Paint::Solid(Color::BLACK)), *span));
            }
            _ => {}
        }
    }
    (!out.is_empty()).then_some(out)
}

/// Photos and screenshots, not drawings. A plot saved as a PNG is mostly white (or see-through):
/// that's recoloured like the text, or it would glare on a dark page.
fn is_photo(image: &Image) -> bool {
    static KNOWN: Mutex<Option<HashMap<u128, bool>>> = Mutex::new(None);
    let ImageKind::Raster(raster) = image.kind() else { return false };
    let key = hash128(image);
    if let Some(&known) = KNOWN.lock().get_or_insert_default().get(&key) {
        return known;
    }
    let pixels = raster.dynamic();
    let (w, h) = (pixels.width(), pixels.height());
    let (across, down) = ((w / 64).max(1), (h / 64).max(1));
    let (mut paper, mut all) = (0, 0);
    for y in (0..h).step_by(down as usize) {
        for x in (0..w).step_by(across as usize) {
            let p = image::GenericImageView::get_pixel(&**pixels, x, y).0;
            all += 1;
            paper += (p[3] < 32 || p[..3].iter().all(|&c| c > 240)) as u32;
        }
    }
    let photo = paper * 2 < all;
    KNOWN.lock().get_or_insert_default().insert(key, photo);
    photo
}

/// Recolours a page for the editor's theme: white becomes the background, black the text colour.
pub struct Tint([[u8; 256]; 3]);

impl Tint {
    /// `#rrggbb` colours. None if they can't be read, or change nothing.
    pub fn new(bg: &str, fg: &str) -> Option<Self> {
        let rgb = |s: &str| {
            let v = u32::from_str_radix(s.strip_prefix('#')?.get(..6)?, 16).ok()?;
            Some([(v >> 16) as u8, (v >> 8) as u8, v as u8])
        };
        let (b, f) = (rgb(bg)?, rgb(fg)?);
        if b == [255; 3] && f == [0; 3] {
            return None;
        }
        Some(Self(std::array::from_fn(|c| {
            std::array::from_fn(|v| {
                let v = v as f32 / 255.0;
                (f[c] as f32 + (b[c] as f32 - f[c] as f32) * v).round() as u8
            })
        })))
    }
}
