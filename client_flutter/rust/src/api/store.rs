//! Thin FFI surface over the shared yrs document.
//!
//! Dart owns networking and rendering; this crate owns the CRDT so the mobile
//! and desktop clients cannot drift from the server schema. Point buffers stay
//! packed (12 bytes per point) to keep snapshots cheap across the bridge.

use anyhow::{anyhow, Result};
use flutter_rust_bridge::frb;
use inklayer_core::crdt::schema;
use inklayer_core::model::{InkPoint, StrokeRecord, TextRecord, Tool};
use parking_lot::Mutex;
use yrs::Doc;

const POINT_BYTES: usize = schema::POINTS_BYTES_PER_POINT;

/// Opaque handle held by Dart for the lifetime of one open document.
#[frb(opaque)]
pub struct InkStore {
    doc: Mutex<Doc>,
}

#[derive(Debug, Clone)]
pub struct StrokeView {
    pub id: String,
    pub page: u32,
    pub tool: u8,
    pub color: u32,
    pub width: f32,
    /// Packed `f32 x, f32 y, u16 pressure, u16 t_ms` little-endian samples.
    pub points: Vec<u8>,
    pub bbox: Vec<f32>,
    pub created: i64,
    pub author: String,
}

#[derive(Debug, Clone)]
pub struct TextView {
    pub id: String,
    pub page: u32,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub font_size: f32,
    pub color: u32,
    pub text: String,
    pub created: i64,
    pub author: String,
    /// Canonical radians, counter-clockwise around the text box centre.
    pub rotation: f32,
}

#[derive(Debug, Clone)]
pub struct PageSnapshot {
    pub strokes: Vec<StrokeView>,
    pub texts: Vec<TextView>,
}

#[derive(Debug, Clone, Copy)]
pub struct ApplyResult {
    pub changed: bool,
    pub tombstone_delta: i32,
}

#[frb(sync)]
pub fn create_store(_doc_id: String) -> Result<InkStore> {
    // `meta` is server-owned. Creating it here would make every client start
    // with an independent struct and produce a spurious first sync update.
    Ok(InkStore {
        doc: Mutex::new(Doc::new()),
    })
}

impl InkStore {
    #[frb(sync)]
    pub fn load_state(&self, bytes: Vec<u8>) -> Result<()> {
        if bytes.is_empty() {
            return Ok(());
        }
        let doc = self.doc.lock();
        schema::apply_update(&doc, &bytes).map_err(|error| anyhow!(error.to_string()))
    }

    #[frb(sync)]
    pub fn full_state(&self) -> Vec<u8> {
        schema::encode_full_state(&self.doc.lock())
    }

    #[frb(sync)]
    pub fn state_vector(&self) -> Vec<u8> {
        schema::state_vector(&self.doc.lock())
    }

    #[frb(sync)]
    pub fn diff_since(&self, state_vector: Vec<u8>) -> Result<Vec<u8>> {
        schema::diff_from_state_vector(&self.doc.lock(), &state_vector)
            .map_err(|error| anyhow!(error.to_string()))
    }

    #[frb(sync)]
    pub fn apply_update(&self, update: Vec<u8>) -> Result<ApplyResult> {
        if update.is_empty() {
            return Ok(ApplyResult {
                changed: false,
                tombstone_delta: 0,
            });
        }
        let doc = self.doc.lock();
        let before_vector = schema::state_vector(&doc);
        let before_tombstones = schema::tombstone_count(&doc) as i32;
        schema::apply_update(&doc, &update).map_err(|error| anyhow!(error.to_string()))?;
        let after_vector = schema::state_vector(&doc);
        let after_tombstones = schema::tombstone_count(&doc) as i32;
        Ok(ApplyResult {
            changed: before_vector != after_vector || before_tombstones != after_tombstones,
            tombstone_delta: after_tombstones - before_tombstones,
        })
    }

    #[frb(sync)]
    pub fn insert_stroke(&self, stroke: StrokeView) -> Result<Vec<u8>> {
        if stroke.id.trim().is_empty() {
            return Err(anyhow!("stroke id must not be empty"));
        }
        let record = stroke_to_record(stroke)?;
        self.mutate_with_update(|doc| {
            schema::clear_tombstone(doc, &record.id);
            schema::insert_stroke(doc, &record);
        })
    }

    #[frb(sync)]
    pub fn insert_text(&self, text: TextView) -> Result<Vec<u8>> {
        if text.id.trim().is_empty() {
            return Err(anyhow!("text id must not be empty"));
        }
        let record = TextRecord {
            id: text.id,
            page: text.page,
            x: text.x,
            y: text.y,
            width_pt: text.width.max(1.0),
            font_size: text.font_size.max(1.0),
            color_rgba: text.color,
            text: text.text,
            created_ms: text.created,
            author: text.author,
            rotation: text.rotation,
        };
        self.mutate_with_update(|doc| {
            schema::clear_tombstone(doc, &record.id);
            schema::insert_text(doc, &record);
        })
    }

    #[frb(sync)]
    pub fn delete_ids(&self, ids: Vec<String>) -> Result<Vec<u8>> {
        self.mutate_with_update(|doc| {
            for id in &ids {
                if !id.is_empty() {
                    schema::mark_tombstone(doc, id);
                }
            }
        })
    }

    #[frb(sync)]
    pub fn restore_ids(&self, ids: Vec<String>) -> Result<Vec<u8>> {
        self.mutate_with_update(|doc| {
            for id in &ids {
                if !id.is_empty() {
                    schema::clear_tombstone(doc, id);
                }
            }
        })
    }

    #[frb(sync)]
    pub fn snapshot_page(&self, page: u32) -> PageSnapshot {
        let doc = self.doc.lock();
        let strokes = schema::read_live_strokes(&doc)
            .into_iter()
            .filter(|stroke| stroke.page == page)
            .map(stroke_to_view)
            .collect();
        let texts = schema::read_live_texts(&doc)
            .into_iter()
            .filter(|text| text.page == page)
            .map(text_to_view)
            .collect();
        PageSnapshot { strokes, texts }
    }

    #[frb(sync)]
    pub fn tombstone_count(&self) -> u32 {
        schema::tombstone_count(&self.doc.lock()) as u32
    }

    fn mutate_with_update<F>(&self, mutate: F) -> Result<Vec<u8>>
    where
        F: FnOnce(&Doc),
    {
        let doc = self.doc.lock();
        let before = schema::state_vector(&doc);
        mutate(&doc);
        schema::diff_from_state_vector(&doc, &before).map_err(|error| anyhow!(error.to_string()))
    }
}

fn stroke_to_record(stroke: StrokeView) -> Result<StrokeRecord> {
    if !stroke.points.len().is_multiple_of(POINT_BYTES) {
        return Err(anyhow!(
            "packed point buffer must be a multiple of {POINT_BYTES} bytes"
        ));
    }
    let points = schema::decode_points(&stroke.points);
    if points.is_empty() {
        return Err(anyhow!("stroke must contain at least one point"));
    }
    let bbox = if stroke.bbox.len() >= 4 {
        [
            stroke.bbox[0],
            stroke.bbox[1],
            stroke.bbox[2],
            stroke.bbox[3],
        ]
    } else {
        bbox_of(&points, stroke.width.max(0.05))
    };
    Ok(StrokeRecord {
        id: stroke.id,
        page: stroke.page,
        tool: Tool::from_code(stroke.tool),
        color_rgba: stroke.color,
        width_pt: stroke.width.max(0.05),
        points,
        bbox,
        created_ms: stroke.created,
        author: stroke.author,
    })
}

fn stroke_to_view(stroke: StrokeRecord) -> StrokeView {
    StrokeView {
        id: stroke.id,
        page: stroke.page,
        tool: stroke.tool.code(),
        color: stroke.color_rgba,
        width: stroke.width_pt,
        points: schema::encode_points(&stroke.points),
        bbox: stroke.bbox.to_vec(),
        created: stroke.created_ms,
        author: stroke.author,
    }
}

fn text_to_view(text: TextRecord) -> TextView {
    TextView {
        id: text.id,
        page: text.page,
        x: text.x,
        y: text.y,
        width: text.width_pt,
        font_size: text.font_size,
        color: text.color_rgba,
        text: text.text,
        created: text.created_ms,
        author: text.author,
        rotation: text.rotation,
    }
}

fn bbox_of(points: &[InkPoint], width: f32) -> [f32; 4] {
    let mut min_x = f32::INFINITY;
    let mut min_y = f32::INFINITY;
    let mut max_x = f32::NEG_INFINITY;
    let mut max_y = f32::NEG_INFINITY;
    for point in points {
        min_x = min_x.min(point.x);
        min_y = min_y.min(point.y);
        max_x = max_x.max(point.x);
        max_y = max_y.max(point.y);
    }
    let pad = width / 2.0 + 1.0;
    [min_x - pad, min_y - pad, max_x + pad, max_y + pad]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stroke(id: &str, x: f32) -> StrokeView {
        StrokeView {
            id: id.to_string(),
            page: 1,
            tool: 0,
            color: 0x111827ff,
            width: 2.0,
            points: schema::encode_points(&[InkPoint::new(x, 10.0, 0.5, 0)]),
            bbox: vec![],
            created: 1,
            author: "test".to_string(),
        }
    }

    #[test]
    fn two_replicas_merge_and_tombstone() {
        let a = create_store("d".repeat(64)).unwrap();
        let b = create_store("d".repeat(64)).unwrap();
        let update = a.insert_stroke(stroke("s1", 1.0)).unwrap();
        assert!(b.apply_update(update).unwrap().changed);
        assert_eq!(b.snapshot_page(1).strokes.len(), 1);

        let delete = a.delete_ids(vec!["s1".to_string()]).unwrap();
        assert!(b.apply_update(delete).unwrap().changed);
        assert_eq!(b.snapshot_page(1).strokes.len(), 0);

        let restore = a.restore_ids(vec!["s1".to_string()]).unwrap();
        b.apply_update(restore).unwrap();
        assert_eq!(b.snapshot_page(1).strokes.len(), 1);
    }

    #[test]
    fn full_state_round_trip() {
        let a = create_store("d".repeat(64)).unwrap();
        a.insert_stroke(stroke("s2", 2.0)).unwrap();
        let b = create_store("d".repeat(64)).unwrap();
        b.load_state(a.full_state()).unwrap();
        assert_eq!(b.state_vector(), a.state_vector());
        assert_eq!(b.snapshot_page(1).strokes.len(), 1);
    }

    #[test]
    fn text_round_trip() {
        let store = create_store("d".repeat(64)).unwrap();
        store
            .insert_text(TextView {
                id: "t1".to_string(),
                page: 1,
                x: 10.0,
                y: 20.0,
                width: 100.0,
                font_size: 14.0,
                color: 0,
                text: "hello".to_string(),
                created: 2,
                author: "a".to_string(),
                rotation: 0.5,
            })
            .unwrap();
        let snapshot = store.snapshot_page(1);
        assert_eq!(snapshot.texts[0].text, "hello");
        assert!((snapshot.texts[0].rotation - 0.5).abs() < 1e-6);
    }
}
