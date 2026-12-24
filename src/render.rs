//! Pages to pixels.
use typst::utils::{Scalar, hash128};
use typst_layout::Page;
use typst_render::RenderOptions;

/// Changes only when what's on the page does.
pub fn fingerprint(page: &Page) -> u128 {
    hash128(page)
}

/// A page as RGBA pixels, `width` pixels wide.
pub fn page(page: &Page, width: u32) -> (u32, u32, Vec<u8>) {
    let scale = width as f64 / page.frame.width().to_pt();
    let map = typst_render::render(page, &RenderOptions { pixel_per_pt: Scalar::new(scale), render_bleed: false });
    (map.width(), map.height(), map.take())
}

/// RGBA to BGRA, the order the graphics card takes, recoloured on the way.
pub fn finish(rgba: &mut [u8], tint: Option<&Tint>) {
    match tint {
        Some(Tint([r, g, b])) => for px in rgba.as_chunks_mut::<4>().0 {
            *px = [b[px[2] as usize], g[px[1] as usize], r[px[0] as usize], 255];
        },
        None => rgba.as_chunks_mut::<4>().0.iter_mut().for_each(|px| px.swap(0, 2)),
    }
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
