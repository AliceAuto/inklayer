//! CRDT schema v1: strokes as immutable values + a separate tombstone map.
//!
//! Why tombstones are separate from stroke records: deleting a stroke must not
//! require re-uploading its point buffer. The stroke map stays append-only (the
//! value never changes), while `tombstones` holds `id -> true`. Undo is a
//! tombstone removal; GC deletes the stroke value after the retention window.

use crate::model::{InkPoint, StrokeRecord, TextRecord, Tool};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use yrs::updates::decoder::Decode;
use yrs::updates::encoder::Encode;
use yrs::{Any, Doc, Map, MapRef, ReadTxn, Transact, Update, Value};

pub const STROKES_MAP: &str = "strokes";
pub const TEXTS_MAP: &str = "texts";
pub const TOMBSTONES_MAP: &str = "tombstones";
pub const META_MAP: &str = "meta";
pub const POINTS_BYTES_PER_POINT: usize = 12;

pub fn strokes_map(doc: &Doc) -> MapRef {
    doc.get_or_insert_map(STROKES_MAP)
}

pub fn texts_map(doc: &Doc) -> MapRef {
    doc.get_or_insert_map(TEXTS_MAP)
}

pub fn tombstones_map(doc: &Doc) -> MapRef {
    doc.get_or_insert_map(TOMBSTONES_MAP)
}

pub fn meta_map(doc: &Doc) -> MapRef {
    doc.get_or_insert_map(META_MAP)
}

/// Encode a stroke as a plain Y.Map value (immutable once inserted).
pub fn stroke_to_any(record: &StrokeRecord) -> Any {
    let mut map: HashMap<String, Any> = HashMap::new();
    map.insert("page".to_string(), Any::Number(record.page as f64));
    map.insert("tool".to_string(), Any::Number(record.tool.code() as f64));
    map.insert("color".to_string(), Any::Number(record.color_rgba as f64));
    map.insert("width".to_string(), Any::Number(record.width_pt as f64));
    map.insert(
        "points".to_string(),
        Any::Buffer(encode_points(&record.points).into()),
    );
    map.insert(
        "bbox".to_string(),
        Any::Array(
            record
                .bbox
                .iter()
                .map(|value| Any::Number(*value as f64))
                .collect::<Vec<_>>()
                .into(),
        ),
    );
    map.insert("created".to_string(), Any::Number(record.created_ms as f64));
    map.insert(
        "author".to_string(),
        Any::String(record.author.as_str().into()),
    );
    Any::Map(Arc::new(map))
}

pub fn encode_points(points: &[InkPoint]) -> Vec<u8> {
    let mut out = Vec::with_capacity(points.len() * POINTS_BYTES_PER_POINT);
    for point in points {
        out.extend_from_slice(&point.x.to_le_bytes());
        out.extend_from_slice(&point.y.to_le_bytes());
        out.extend_from_slice(
            &((point.pressure.clamp(0.0, 1.0) * 65535.0).round() as u16).to_le_bytes(),
        );
        out.extend_from_slice(&(point.t_ms.min(u16::MAX as u32) as u16).to_le_bytes());
    }
    out
}

pub fn decode_points(bytes: &[u8]) -> Vec<InkPoint> {
    let mut points = Vec::with_capacity(bytes.len() / POINTS_BYTES_PER_POINT);
    for chunk in bytes.chunks_exact(POINTS_BYTES_PER_POINT) {
        let x = f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
        let y = f32::from_le_bytes([chunk[4], chunk[5], chunk[6], chunk[7]]);
        let pressure = u16::from_le_bytes([chunk[8], chunk[9]]) as f32 / 65535.0;
        let t_ms = u16::from_le_bytes([chunk[10], chunk[11]]) as u32;
        points.push(InkPoint::new(x, y, pressure, t_ms));
    }
    points
}

pub fn decode_stroke(id: &str, value: &Value) -> Option<StrokeRecord> {
    let Value::Any(Any::Map(map)) = value else {
        return None;
    };
    let points_bytes = match map.get("points")? {
        Any::Buffer(bytes) => bytes.as_ref(),
        _ => return None,
    };
    let bbox = match map.get("bbox")? {
        Any::Array(values) => {
            if values.len() < 4 {
                return None;
            }
            let mut out = [0.0f32; 4];
            for (index, value) in values.iter().take(4).enumerate() {
                out[index] = number(value)? as f32;
            }
            out
        }
        _ => return None,
    };
    Some(StrokeRecord {
        id: id.to_string(),
        page: number(map.get("page")?)? as u32,
        tool: Tool::from_code(number(map.get("tool")?)? as u8),
        color_rgba: number(map.get("color")?)? as u32,
        width_pt: number(map.get("width")?)? as f32,
        points: decode_points(points_bytes),
        bbox,
        created_ms: number(map.get("created")?)? as i64,
        author: match map.get("author")? {
            Any::String(value) => value.to_string(),
            _ => String::new(),
        },
    })
}

fn number(value: &Any) -> Option<f64> {
    match value {
        Any::Number(value) => Some(*value),
        Any::BigInt(value) => Some(*value as f64),
        _ => None,
    }
}

pub fn text_to_any(record: &TextRecord) -> Any {
    let mut map: HashMap<String, Any> = HashMap::new();
    map.insert("page".to_string(), Any::Number(record.page as f64));
    map.insert("x".to_string(), Any::Number(record.x as f64));
    map.insert("y".to_string(), Any::Number(record.y as f64));
    map.insert("width".to_string(), Any::Number(record.width_pt as f64));
    map.insert("font".to_string(), Any::Number(record.font_size as f64));
    map.insert("color".to_string(), Any::Number(record.color_rgba as f64));
    map.insert("text".to_string(), Any::String(record.text.as_str().into()));
    map.insert("created".to_string(), Any::Number(record.created_ms as f64));
    map.insert("rot".to_string(), Any::Number(record.rotation as f64));
    map.insert(
        "author".to_string(),
        Any::String(record.author.as_str().into()),
    );
    Any::Map(Arc::new(map))
}

pub fn decode_text(id: &str, value: &Value) -> Option<TextRecord> {
    let Value::Any(Any::Map(map)) = value else {
        return None;
    };
    let text = match map.get("text")? {
        Any::String(value) => value.to_string(),
        _ => return None,
    };
    Some(TextRecord {
        id: id.to_string(),
        page: number(map.get("page")?)? as u32,
        x: number(map.get("x")?)? as f32,
        y: number(map.get("y")?)? as f32,
        width_pt: number(map.get("width")?)? as f32,
        font_size: number(map.get("font")?)? as f32,
        color_rgba: number(map.get("color")?)? as u32,
        text,
        created_ms: number(map.get("created")?)? as i64,
        author: match map.get("author")? {
            Any::String(value) => value.to_string(),
            _ => String::new(),
        },
        rotation: map.get("rot").and_then(number).unwrap_or(0.0) as f32,
    })
}

pub fn read_live_texts(doc: &Doc) -> Vec<TextRecord> {
    let texts = texts_map(doc);
    let tombstones = tombstones_map(doc);
    let txn = doc.transact();
    let dead: HashSet<String> = tombstones
        .iter(&txn)
        .filter(|(_, value)| matches!(value, Value::Any(Any::Bool(true))))
        .map(|(id, _)| id.to_string())
        .collect();
    let mut out: Vec<TextRecord> = texts
        .iter(&txn)
        .filter(|(id, _)| !dead.contains(*id))
        .filter_map(|(id, value)| decode_text(id, &value))
        .collect();
    out.sort_by(|a, b| (a.created_ms, &a.author, &a.id).cmp(&(b.created_ms, &b.author, &b.id)));
    out
}

pub fn insert_text(doc: &Doc, record: &TextRecord) {
    let map = texts_map(doc);
    let mut txn = doc.transact_mut();
    map.insert(&mut txn, record.id.as_str(), text_to_any(record));
}

pub fn read_tombstones(doc: &Doc) -> HashSet<String> {
    let map = tombstones_map(doc);
    let txn = doc.transact();
    map.iter(&txn)
        .filter(|(_, value)| matches!(value, Value::Any(Any::Bool(true))))
        .map(|(id, _)| id.to_string())
        .collect()
}

/// Cheap change detector for delete-only Yjs updates (undo/restore), which do
/// not advance the state vector.
pub fn tombstone_count(doc: &Doc) -> usize {
    let map = tombstones_map(doc);
    let txn = doc.transact();
    map.iter(&txn)
        .filter(|(_, value)| matches!(value, Value::Any(Any::Bool(true))))
        .count()
}

/// Materialize all live strokes (ordered by `(created, author, id)` for a
/// deterministic PDF annotation order).
pub fn read_live_strokes(doc: &Doc) -> Vec<StrokeRecord> {
    let strokes = strokes_map(doc);
    let tombstones = tombstones_map(doc);
    let txn = doc.transact();
    let dead: HashSet<String> = tombstones
        .iter(&txn)
        .filter(|(_, value)| matches!(value, Value::Any(Any::Bool(true))))
        .map(|(id, _)| id.to_string())
        .collect();
    let mut out: Vec<StrokeRecord> = strokes
        .iter(&txn)
        .filter(|(id, _)| !dead.contains(*id))
        .filter_map(|(id, value)| decode_stroke(id, &value))
        .collect();
    out.sort_by(|a, b| (a.created_ms, &a.author, &a.id).cmp(&(b.created_ms, &b.author, &b.id)));
    out
}

pub fn insert_stroke(doc: &Doc, record: &StrokeRecord) {
    let map = strokes_map(doc);
    let mut txn = doc.transact_mut();
    map.insert(&mut txn, record.id.as_str(), stroke_to_any(record));
}

pub fn mark_tombstone(doc: &Doc, id: &str) {
    let map = tombstones_map(doc);
    let mut txn = doc.transact_mut();
    map.insert(&mut txn, id, true);
}

pub fn clear_tombstone(doc: &Doc, id: &str) {
    let map = tombstones_map(doc);
    let mut txn = doc.transact_mut();
    map.remove(&mut txn, id);
}

pub fn set_meta(doc: &Doc, doc_id: &str) {
    let map = meta_map(doc);
    let mut txn = doc.transact_mut();
    map.insert(&mut txn, "schema", 1);
    map.insert(&mut txn, "doc_id", doc_id);
}

/// Full document state as a v1 update (for snapshots and state-vector diffs).
pub fn encode_full_state(doc: &Doc) -> Vec<u8> {
    let txn = doc.transact();
    txn.encode_state_as_update_v1(&yrs::StateVector::default())
}

pub fn state_vector(doc: &Doc) -> Vec<u8> {
    let txn = doc.transact();
    txn.state_vector().encode_v1()
}

pub fn diff_from_state_vector(
    doc: &Doc,
    state_vector: &[u8],
) -> Result<Vec<u8>, yrs::encoding::read::Error> {
    use yrs::updates::decoder::Decode as _;
    let vector = if state_vector.is_empty() {
        yrs::StateVector::default()
    } else {
        yrs::StateVector::decode_v1(state_vector)?
    };
    let txn = doc.transact();
    Ok(txn.encode_state_as_update_v1(&vector))
}

pub fn apply_update(doc: &Doc, update: &[u8]) -> Result<(), yrs::encoding::read::Error> {
    let decoded = Update::decode_v1(update)?;
    let mut txn = doc.transact_mut();
    txn.apply_update(decoded);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stroke(id: &str) -> StrokeRecord {
        StrokeRecord {
            id: id.to_string(),
            page: 1,
            tool: Tool::Highlighter,
            color_rgba: 0x33AA55FF,
            width_pt: 4.0,
            points: vec![
                InkPoint::new(10.0, 20.0, 0.5, 0),
                InkPoint::new(30.0, 40.0, 0.9, 15),
            ],
            bbox: [10.0, 20.0, 30.0, 40.0],
            created_ms: 1_796_947_200_000,
            author: "tester".to_string(),
        }
    }

    #[test]
    fn round_trips_points() {
        let points = stroke("x").points;
        let encoded = encode_points(&points);
        assert_eq!(encoded.len(), 24);
        let decoded = decode_points(&encoded);
        assert_eq!(decoded.len(), 2);
        assert!((decoded[0].pressure - 0.5).abs() < 0.01);
        assert_eq!(decoded[1].t_ms, 15);
    }

    #[test]
    fn tombstone_hides_stroke() {
        let doc = Doc::new();
        let record = stroke("aaaaaaaa-0000-7000-8000-000000000001");
        insert_stroke(&doc, &record);
        assert_eq!(read_live_strokes(&doc).len(), 1);
        mark_tombstone(&doc, &record.id);
        assert_eq!(read_live_strokes(&doc).len(), 0);
        clear_tombstone(&doc, &record.id);
        assert_eq!(read_live_strokes(&doc).len(), 1);
    }

    #[test]
    fn round_trips_text_annotation() {
        let doc = Doc::new();
        let record = TextRecord {
            id: "aaaaaaaa-0000-7000-8000-0000000000aa".to_string(),
            page: 2,
            x: 12.5,
            y: 640.0,
            width_pt: 180.0,
            font_size: 14.0,
            color_rgba: 0x111827FF,
            text: "编辑后 v5\nsecond line".to_string(),
            created_ms: 1_796_947_200_000,
            author: "tester".to_string(),
            rotation: 0.5,
        };
        insert_text(&doc, &record);
        let texts = read_live_texts(&doc);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].text, record.text);
        assert_eq!(texts[0].page, 2);
        assert!((texts[0].rotation - 0.5).abs() < 1e-6);
        mark_tombstone(&doc, &record.id);
        assert!(read_live_texts(&doc).is_empty());
    }

    #[test]
    fn legacy_text_without_rotation_decodes_to_zero() {
        let record = TextRecord {
            id: "aaaaaaaa-0000-7000-8000-0000000000ab".to_string(),
            page: 1,
            x: 1.0,
            y: 2.0,
            width_pt: 30.0,
            font_size: 12.0,
            color_rgba: 0,
            text: "legacy".to_string(),
            created_ms: 0,
            author: "tester".to_string(),
            rotation: 0.0,
        };
        let Any::Map(map) = text_to_any(&record) else {
            panic!("expected an Any::Map");
        };
        let mut legacy = (*map).clone();
        legacy.remove("rot");
        let decoded = decode_text(
            &record.id,
            &Value::Any(Any::Map(Arc::new(legacy))),
        )
        .expect("legacy text should decode");
        assert_eq!(decoded.rotation, 0.0);
        assert_eq!(decoded.text, "legacy");
    }

    #[test]
    fn merges_two_replicas() {
        let a = Doc::new();
        let b = Doc::new();
        insert_stroke(&a, &stroke("aaaaaaaa-0000-7000-8000-00000000000a"));
        insert_stroke(&b, &stroke("aaaaaaaa-0000-7000-8000-00000000000b"));
        let update_a = encode_full_state(&a);
        let update_b = encode_full_state(&b);
        apply_update(&a, &update_b).unwrap();
        apply_update(&b, &update_a).unwrap();
        assert_eq!(read_live_strokes(&a).len(), 2);
        assert_eq!(read_live_strokes(&b).len(), 2);
        let vector_a = yrs::StateVector::decode_v1(&state_vector(&a)).unwrap();
        let vector_b = yrs::StateVector::decode_v1(&state_vector(&b)).unwrap();
        assert_eq!(vector_a, vector_b);
    }
}
