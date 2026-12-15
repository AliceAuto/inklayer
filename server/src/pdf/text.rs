//! Text annotations (`/FreeText`) rendered as vector glyph outlines.
//!
//! A PDF text annotation normally depends on an embedded/subset font. To keep
//! the server dependency-light and support CJK without shipping a font, glyph
//! outlines are converted to PDF paths in the appearance stream. `/Contents`
//! still carries the original Unicode text for copy/paste and accessibility.
//! The source font is selected from the host at bake time (see
//! `INKLAYER_TEXT_FONT`) and is never redistributed.

use ab_glyph::{Font, FontVec, OutlineCurve, Point};
use lopdf::{Dictionary, Object, Stream};
use std::fmt::Write as _;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};

use super::appearance::{pdf_date_from_ms, rgba_to_rgb, AnnotationObjects};
use super::geometry::PageBox;

pub use inklayer_core::model::TextRecord;

const TEXT_PADDING_PT: f32 = 2.0;
const MAX_TEXT_WIDTH_PT: f32 = 2000.0;

/// Convert one text record into a `/FreeText` annotation + Form XObject.
pub fn build_text_annotation(
    text: &TextRecord,
    page: &PageBox,
    page_ref: Object,
    now_ms: i64,
) -> Option<AnnotationObjects> {
    if text.text.trim().is_empty() || text.font_size <= 0.0 {
        return None;
    }
    if text.text.chars().count() > 4000 {
        return None;
    }
    let font = text_font()?;
    let units = font.units_per_em().unwrap_or(1000.0).max(1.0);
    let scale = text.font_size / units;
    let ascent = font.ascent_unscaled() * scale;
    let descent = font.descent_unscaled() * scale;
    let line_gap = font.line_gap_unscaled() * scale;
    let line_height = (ascent - descent + line_gap).max(text.font_size * 1.15);
    let cleaned = text.text.replace('\r', "");
    let lines: Vec<&str> = cleaned.split('\n').collect();

    let mut advance_max = 0.0f32;
    for line in &lines {
        let mut advance = 0.0f32;
        for ch in line.chars() {
            let glyph = font.glyph_id(ch);
            let mut width = font.h_advance_unscaled(glyph) * scale;
            if width <= 0.0 && !ch.is_whitespace() {
                width = text.font_size * 0.55;
            }
            advance += width;
        }
        advance_max = advance_max.max(advance);
    }
    let width = text
        .width_pt
        .max(advance_max + TEXT_PADDING_PT * 2.0)
        .clamp(1.0, MAX_TEXT_WIDTH_PT);
    let height = (lines.len().max(1) as f32 * line_height + TEXT_PADDING_PT * 2.0).max(1.0);

    // Object rotation in canonical radians (counter-clockwise). The glyphs are
    // drawn unrotated into `width x height`; a `cm` around the box centre maps
    // them into the rotated appearance box.
    let rotation = text.rotation;
    let (cos, sin) = (rotation.cos(), rotation.sin());
    let rotated = rotation.abs() > 1e-4;
    let box_width = if rotated {
        width * cos.abs() + height * sin.abs()
    } else {
        width
    };
    let box_height = if rotated {
        width * sin.abs() + height * cos.abs()
    } else {
        height
    };

    let mut content = String::with_capacity(text.text.len() * 64 + 160);
    let (r, g, b) = rgba_to_rgb(text.color_rgba);
    content.push_str("q\n");
    if rotated {
        let e = box_width / 2.0 - (cos * width / 2.0 - sin * height / 2.0);
        let f = box_height / 2.0 - (sin * width / 2.0 + cos * height / 2.0);
        let _ = writeln!(
            content,
            "{cos:.6} {sin:.6} {:.6} {cos:.6} {e:.6} {f:.6} cm",
            -sin
        );
    }
    let _ = writeln!(content, "{r:.3} {g:.3} {b:.3} rg");
    for (line_index, line) in lines.iter().enumerate() {
        let baseline = height - TEXT_PADDING_PT - ascent - line_index as f32 * line_height;
        let mut pen_x = TEXT_PADDING_PT;
        for ch in line.chars() {
            let glyph = font.glyph_id(ch);
            let advance = {
                let value = font.h_advance_unscaled(glyph) * scale;
                if value <= 0.0 && !ch.is_whitespace() {
                    text.font_size * 0.55
                } else {
                    value
                }
            };
            if let Some(outline) = font.outline(glyph) {
                emit_glyph(&mut content, &outline.curves, pen_x, baseline, scale);
            }
            pen_x += advance;
        }
    }
    content.push('Q');

    let mut appearance_dict = Dictionary::new();
    appearance_dict.set("Type", Object::Name(b"XObject".to_vec()));
    appearance_dict.set("Subtype", Object::Name(b"Form".to_vec()));
    appearance_dict.set("FormType", Object::Integer(1));
    appearance_dict.set(
        "BBox",
        Object::Array(vec![
            Object::Integer(0),
            Object::Integer(0),
            Object::Real(round3(box_width)),
            Object::Real(round3(box_height)),
        ]),
    );
    appearance_dict.set("Resources", Object::Dictionary(Dictionary::new()));
    let appearance = Stream::new(appearance_dict, content.into_bytes());

    let rect = [
        page.crop[0] + text.x + (width - box_width) / 2.0,
        page.crop[1] + text.y - height + (height - box_height) / 2.0,
        page.crop[0] + text.x + (width + box_width) / 2.0,
        page.crop[1] + text.y - height + (height + box_height) / 2.0,
    ];
    let mut annot = Dictionary::new();
    annot.set("Type", Object::Name(b"Annot".to_vec()));
    annot.set("Subtype", Object::Name(b"FreeText".to_vec()));
    annot.set(
        "Rect",
        Object::Array(vec![
            Object::Real(round3(rect[0])),
            Object::Real(round3(rect[1])),
            Object::Real(round3(rect[2])),
            Object::Real(round3(rect[3])),
        ]),
    );
    annot.set(
        "NM",
        Object::String(text.nm().into_bytes(), lopdf::StringFormat::Literal),
    );
    annot.set("F", Object::Integer(4));
    annot.set(
        "Contents",
        Object::String(utf16be_bytes(&text.text), lopdf::StringFormat::Hexadecimal),
    );
    annot.set(
        "C",
        Object::Array(vec![
            Object::Real(round3(r)),
            Object::Real(round3(g)),
            Object::Real(round3(b)),
        ]),
    );
    annot.set(
        "DA",
        Object::String(
            format!("{r:.3} {g:.3} {b:.3} rg /Helv {:.1} Tf", text.font_size).into_bytes(),
            lopdf::StringFormat::Literal,
        ),
    );
    annot.set("Q", Object::Integer(0));
    annot.set("BS", {
        let mut bs = Dictionary::new();
        bs.set("W", Object::Integer(0));
        Object::Dictionary(bs)
    });
    annot.set(
        "M",
        Object::String(
            pdf_date_from_ms(now_ms).into_bytes(),
            lopdf::StringFormat::Literal,
        ),
    );
    if !text.author.is_empty() {
        annot.set(
            "T",
            Object::String(
                text.author.as_bytes().to_vec(),
                lopdf::StringFormat::Literal,
            ),
        );
    }
    annot.set("P", page_ref);
    Some(AnnotationObjects {
        nm: text.nm(),
        annot,
        appearance,
    })
}

fn emit_glyph(
    content: &mut String,
    curves: &[OutlineCurve],
    pen_x: f32,
    baseline: f32,
    scale: f32,
) {
    let map =
        |point: Point| -> (f32, f32) { (pen_x + point.x * scale, baseline + point.y * scale) };
    let mut last: Option<(f32, f32)> = None;
    let mut started = false;
    for curve in curves {
        let (start, end) = match curve {
            OutlineCurve::Line(a, b) => (map(*a), map(*b)),
            OutlineCurve::Quad(a, _, b) => (map(*a), map(*b)),
            OutlineCurve::Cubic(a, _, _, b) => (map(*a), map(*b)),
        };
        let discontinuity = match last {
            Some(previous) => {
                (previous.0 - start.0).abs() > 1e-3 || (previous.1 - start.1).abs() > 1e-3
            }
            None => true,
        };
        if discontinuity {
            if started {
                content.push_str("h\n");
            }
            let _ = writeln!(content, "{:.3} {:.3} m", start.0, start.1);
            started = true;
        }
        match curve {
            OutlineCurve::Line(_, b) => {
                let end = map(*b);
                let _ = writeln!(content, "{:.3} {:.3} l", end.0, end.1);
            }
            OutlineCurve::Quad(_, control, b) => {
                let control = map(*control);
                let end = map(*b);
                let c1 = (
                    start.0 + (control.0 - start.0) * 2.0 / 3.0,
                    start.1 + (control.1 - start.1) * 2.0 / 3.0,
                );
                let c2 = (
                    end.0 + (control.0 - end.0) * 2.0 / 3.0,
                    end.1 + (control.1 - end.1) * 2.0 / 3.0,
                );
                let _ = writeln!(
                    content,
                    "{:.3} {:.3} {:.3} {:.3} {:.3} {:.3} c",
                    c1.0, c1.1, c2.0, c2.1, end.0, end.1
                );
            }
            OutlineCurve::Cubic(_, c1, c2, b) => {
                let c1 = map(*c1);
                let c2 = map(*c2);
                let end = map(*b);
                let _ = writeln!(
                    content,
                    "{:.3} {:.3} {:.3} {:.3} {:.3} {:.3} c",
                    c1.0, c1.1, c2.0, c2.1, end.0, end.1
                );
            }
        }
        last = Some(end);
    }
    if started {
        content.push_str("h\nf\n");
    }
}

fn utf16be_bytes(text: &str) -> Vec<u8> {
    let mut bytes = vec![0xFE, 0xFF];
    for unit in text.encode_utf16() {
        bytes.extend_from_slice(&unit.to_be_bytes());
    }
    bytes
}

fn round3(value: f32) -> f32 {
    (value * 1000.0).round() / 1000.0
}

fn text_font() -> Option<&'static Arc<FontVec>> {
    static FONT: OnceLock<Option<Arc<FontVec>>> = OnceLock::new();
    FONT.get_or_init(|| {
        let explicit = std::env::var("INKLAYER_TEXT_FONT")
            .ok()
            .filter(|value| !value.is_empty())
            .map(PathBuf::from);
        let index = std::env::var("INKLAYER_TEXT_FONT_INDEX")
            .ok()
            .and_then(|value| value.parse::<u32>().ok())
            .unwrap_or(0);
        let candidates = explicit.into_iter().chain(default_font_paths());
        for path in candidates {
            let Ok(bytes) = std::fs::read(&path) else {
                continue;
            };
            let indices: Vec<u32> = if index == 0 {
                vec![0, 1, 2]
            } else {
                vec![index]
            };
            for index in indices {
                if let Ok(font) = FontVec::try_from_vec_and_index(bytes.clone(), index) {
                    tracing::info!(font = %path.display(), index, "text font loaded");
                    return Some(Arc::new(font));
                }
            }
        }
        tracing::warn!(
            "no usable text font found; set INKLAYER_TEXT_FONT to a TTF/OTF/TTC with CJK glyphs"
        );
        None
    })
    .as_ref()
}

fn default_font_paths() -> Vec<PathBuf> {
    let mut paths = Vec::new();
    #[cfg(target_os = "windows")]
    {
        for name in [
            "msyh.ttc",
            "msyhbd.ttc",
            "simhei.ttf",
            "simsun.ttc",
            "arial.ttf",
        ] {
            paths.push(PathBuf::from(format!("C:/Windows/Fonts/{name}")));
        }
    }
    #[cfg(target_os = "macos")]
    {
        paths.push(PathBuf::from("/System/Library/Fonts/PingFang.ttc"));
        paths.push(PathBuf::from("/System/Library/Fonts/STHeiti Medium.ttc"));
        paths.push(PathBuf::from("/Library/Fonts/Arial Unicode.ttf"));
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        for path in [
            "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/opentype/noto/NotoSansCJKsc-Regular.otf",
            "/usr/share/fonts/truetype/noto/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        ] {
            paths.push(PathBuf::from(path));
        }
    }
    paths
}

/// Shared helper for tests and callers that only need a rough estimate.
pub fn estimate_text_width(text: &str, font_size: f32) -> f32 {
    text.chars()
        .map(|ch| {
            if ch.is_whitespace() {
                font_size * 0.3
            } else {
                font_size * 0.6
            }
        })
        .sum()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn utf16_contains_bom() {
        let bytes = utf16be_bytes("中A");
        assert_eq!(&bytes[..2], &[0xFE, 0xFF]);
        assert_eq!(bytes.len(), 2 + 2 * 2);
    }

    #[test]
    fn estimate_is_positive() {
        assert!(estimate_text_width("hello", 12.0) > 0.0);
    }
}
