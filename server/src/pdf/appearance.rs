//! PDF annotation + appearance-stream construction (Invariant 2).
//!
//! Every stroke becomes a `/Subtype /Polygon` annotation with:
//!   * `/AP << /N <Form XObject> >>` — vector fill path (`m`, `l`, `h`, `f`)
//!   * `/Vertices` + `/IC` — PDF.js fallback (Obsidian's engine)
//!   * `/NM (inklayer_v1_<uuidv7>)` — stable identity for precise erasure

use super::geometry::PageBox;
use super::ink_geom::{outline_bounds, simplify_ring, stroke_outline, MAX_VERTICES_PER_ANNOTATION};
use super::serializer::stream_object;
use lopdf::{Dictionary, Object, Stream};
use std::time::{SystemTime, UNIX_EPOCH};

pub use inklayer_core::model::{StrokeRecord, Tool, NM_PREFIX};

pub const INFO_DOC_ID_KEY: &str = "InkLayerDocId";
pub const INFO_REV_KEY: &str = "InkLayerRev";
pub const INFO_SCHEMA_KEY: &str = "InkLayerSchema";
pub const ANNOT_RECT_PADDING_PT: f32 = 1.0;

pub struct AnnotationObjects {
    pub nm: String,
    pub annot: Dictionary,
    pub appearance: Stream,
}

/// Build the annotation dictionary and its Form XObject.
pub fn build_annotation(
    stroke: &StrokeRecord,
    page: &PageBox,
    page_ref: Object,
    now_ms: i64,
) -> Option<AnnotationObjects> {
    if stroke.points.is_empty() {
        return None;
    }
    let outline = stroke_outline(&stroke.points, stroke.width_pt);
    if outline.len() < 3 {
        return None;
    }
    let [min_u, min_v, max_u, max_v] = outline_bounds(&outline, ANNOT_RECT_PADDING_PT);
    let rect = [
        page.crop[0] + min_u,
        page.crop[1] + min_v,
        page.crop[0] + max_u,
        page.crop[1] + max_v,
    ];
    let width = (rect[2] - rect[0]).max(0.01);
    let height = (rect[3] - rect[1]).max(0.01);

    // Appearance content lives in Rect-local coordinates.
    let mut content = String::with_capacity(outline.len() * 24 + 64);
    let alpha = stroke.alpha();
    content.push_str("q\n");
    if alpha < 1.0 {
        content.push_str("/GS0 gs\n");
    }
    let (r, g, b) = rgba_to_rgb(stroke.color_rgba);
    content.push_str(&format!("{:.3} {:.3} {:.3} rg\n", r, g, b));
    for (index, point) in outline.iter().enumerate() {
        let x = point[0] - min_u;
        let y = point[1] - min_v;
        if index == 0 {
            content.push_str(&format!("{x:.3} {y:.3} m\n"));
        } else {
            content.push_str(&format!("{x:.3} {y:.3} l\n"));
        }
    }
    content.push_str("h\nf\nQ");

    let mut appearance_dict = Dictionary::new();
    appearance_dict.set("Type", Object::Name(b"XObject".to_vec()));
    appearance_dict.set("Subtype", Object::Name(b"Form".to_vec()));
    appearance_dict.set("FormType", Object::Integer(1));
    appearance_dict.set(
        "BBox",
        Object::Array(vec![
            Object::Integer(0),
            Object::Integer(0),
            Object::Real(round2(width)),
            Object::Real(round2(height)),
        ]),
    );
    if alpha < 1.0 {
        let mut gs = Dictionary::new();
        gs.set("Type", Object::Name(b"ExtGState".to_vec()));
        gs.set("ca", Object::Real(alpha));
        gs.set("CA", Object::Real(alpha));
        let mut gs_map = Dictionary::new();
        gs_map.set("GS0", Object::Dictionary(gs));
        let mut resources = Dictionary::new();
        resources.set("ExtGState", Object::Dictionary(gs_map));
        appearance_dict.set("Resources", Object::Dictionary(resources));
    } else {
        appearance_dict.set("Resources", Object::Dictionary(Dictionary::new()));
    }
    let appearance = Stream::new(appearance_dict, content.into_bytes());

    // PDF.js fallback: simplified ring in absolute page coordinates.
    let simplified = simplify_ring(
        &outline
            .iter()
            .map(|p| [p[0] + page.crop[0], p[1] + page.crop[1]])
            .collect::<Vec<_>>(),
        super::ink_geom::SIMPLIFY_TOLERANCE_PT,
        MAX_VERTICES_PER_ANNOTATION,
    );
    let mut vertices = Vec::with_capacity(simplified.len() * 2);
    for point in &simplified {
        vertices.push(Object::Real(round3(point[0])));
        vertices.push(Object::Real(round3(point[1])));
    }

    let date = pdf_date_from_ms(now_ms);
    let nm = stroke.nm();
    let mut annot = Dictionary::new();
    annot.set("Type", Object::Name(b"Annot".to_vec()));
    annot.set("Subtype", Object::Name(b"Polygon".to_vec()));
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
        Object::String(nm.as_bytes().to_vec(), lopdf::StringFormat::Literal),
    );
    annot.set(
        "T",
        Object::String(b"inklayer".to_vec(), lopdf::StringFormat::Literal),
    );
    annot.set("P", page_ref);
    annot.set(
        "C",
        Object::Array(vec![
            Object::Real(round3(r)),
            Object::Real(round3(g)),
            Object::Real(round3(b)),
        ]),
    );
    let (ir, ig, ib) = if alpha < 1.0 {
        preblend_on_white(r, g, b, alpha)
    } else {
        (r, g, b)
    };
    annot.set(
        "IC",
        Object::Array(vec![
            Object::Real(round3(ir)),
            Object::Real(round3(ig)),
            Object::Real(round3(ib)),
        ]),
    );
    if alpha < 1.0 {
        annot.set("CA", Object::Real(alpha));
    }
    annot.set("F", Object::Integer(4));
    let mut border_style = Dictionary::new();
    border_style.set("W", Object::Integer(0));
    border_style.set("S", Object::Name(b"S".to_vec()));
    annot.set("BS", Object::Dictionary(border_style));
    annot.set(
        "Border",
        Object::Array(vec![
            Object::Integer(0),
            Object::Integer(0),
            Object::Integer(0),
        ]),
    );
    annot.set("Vertices", Object::Array(vertices));
    annot.set(
        "CreationDate",
        Object::String(date.as_bytes().to_vec(), lopdf::StringFormat::Literal),
    );
    annot.set(
        "M",
        Object::String(date.as_bytes().to_vec(), lopdf::StringFormat::Literal),
    );

    Some(AnnotationObjects {
        nm,
        annot,
        appearance,
    })
}

pub fn rgba_to_rgb(color: u32) -> (f32, f32, f32) {
    let r = ((color >> 24) & 0xff) as f32 / 255.0;
    let g = ((color >> 16) & 0xff) as f32 / 255.0;
    let b = ((color >> 8) & 0xff) as f32 / 255.0;
    (r, g, b)
}

fn preblend_on_white(r: f32, g: f32, b: f32, alpha: f32) -> (f32, f32, f32) {
    (
        1.0 - alpha * (1.0 - r),
        1.0 - alpha * (1.0 - g),
        1.0 - alpha * (1.0 - b),
    )
}

fn round2(value: f32) -> f32 {
    (value * 100.0).round() / 100.0
}

fn round3(value: f32) -> f32 {
    (value * 1000.0).round() / 1000.0
}

/// PDF date string `D:YYYYMMDDHHmmSSZ` from Unix milliseconds.
pub fn pdf_date_from_ms(ms: i64) -> String {
    let secs = ms.div_euclid(1000);
    let days = secs.div_euclid(86_400);
    let sod = secs.rem_euclid(86_400);
    let (year, month, day) = civil_from_days(days);
    format!(
        "D:{:04}{:02}{:02}{:02}{:02}{:02}Z",
        year,
        month,
        day,
        sod / 3600,
        (sod % 3600) / 60,
        sod % 60
    )
}

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Howard Hinnant's civil-from-days algorithm (days since 1970-01-01).
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let mut year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    if month <= 2 {
        year += 1;
    }
    (year, month, day)
}

pub fn appearance_object(appearance: Stream) -> Object {
    stream_object(appearance.dict, appearance.content)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pdf::ink_geom::InkPoint;

    #[test]
    fn dates_are_pdf_conformant() {
        assert_eq!(pdf_date_from_ms(0), "D:19700101000000Z");
        assert_eq!(pdf_date_from_ms(1_796_947_200_000), "D:20261211000000Z");
    }

    #[test]
    fn highlighter_preblend_lightens_color() {
        let (r, g, _b) = preblend_on_white(0.0, 0.0, 0.0, 0.5);
        assert!(r > 0.49 && r < 0.51);
        assert!((g - 0.5).abs() < 1e-6);
    }

    #[test]
    fn annotation_has_required_keys() {
        let page = PageBox {
            index: 1,
            object_id: (7, 0),
            crop: [0.0, 0.0, 612.0, 792.0],
            rotation: 0,
        };
        let stroke = StrokeRecord {
            id: "0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b7c".to_string(),
            page: 1,
            tool: Tool::Pen,
            color_rgba: 0x1A2B3CFF,
            width_pt: 2.0,
            points: vec![
                InkPoint::new(100.0, 100.0, 0.5, 0),
                InkPoint::new(140.0, 120.0, 0.9, 12),
            ],
            bbox: [100.0, 100.0, 140.0, 120.0],
            created_ms: 1_765_400_000_000,
            author: "test".to_string(),
        };
        let built = build_annotation(&stroke, &page, Object::Reference((7, 0)), 1_765_400_000_000)
            .expect("annotation");
        assert_eq!(
            built.annot.get(b"NM").unwrap().as_str().unwrap(),
            b"inklayer_v1_0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b7c"
        );
        assert!(built.annot.get(b"Vertices").is_ok());
        assert!(built.annot.get(b"Rect").is_ok());
    }
}
