//! Page geometry: CropBox origin, `/Rotate` normalization, page-box signature.
//!
//! Invariant 1: every persisted coordinate is expressed in the page's
//! **canonical user space** — origin at the CropBox lower-left corner,
//! unrotated, y-up, unit = PDF point. This module is the single source of the
//! display ⇄ canonical transform used by the server.

use lopdf::{Document, Object, ObjectId};

#[derive(Debug, Clone, PartialEq)]
pub struct PageBox {
    /// 1-based page number, matching the public API.
    pub index: u32,
    pub object_id: ObjectId,
    /// CropBox in absolute PDF user space: `[x0, y0, x1, y1]`.
    pub crop: [f32; 4],
    /// Normalized to 0 / 90 / 180 / 270.
    pub rotation: u16,
}

impl PageBox {
    pub fn width(&self) -> f32 {
        (self.crop[2] - self.crop[0]).abs()
    }

    pub fn height(&self) -> f32 {
        (self.crop[3] - self.crop[1]).abs()
    }

    /// Size of the page as displayed (after `/Rotate`).
    pub fn display_size(&self) -> (f32, f32) {
        match self.rotation {
            90 | 270 => (self.height(), self.width()),
            _ => (self.width(), self.height()),
        }
    }

    /// Canonical (C) → display (D), both origin bottom-left, y-up.
    pub fn to_display(&self, u: f32, v: f32) -> (f32, f32) {
        let (w, h) = (self.width(), self.height());
        match self.rotation {
            90 => (v, w - u),
            180 => (w - u, h - v),
            270 => (h - v, u),
            _ => (u, v),
        }
    }

    /// Display (D) → canonical (C). This is the only legal pointer-input path.
    pub fn to_canonical(&self, dx: f32, dy: f32) -> (f32, f32) {
        let (w, h) = (self.width(), self.height());
        match self.rotation {
            90 => (w - dy, dx),
            180 => (w - dx, h - dy),
            270 => (dy, h - dx),
            _ => (dx, dy),
        }
    }

    /// PDF `cm` matrix `[a b c d e f]` (display space → absolute page space).
    pub fn cm_matrix(&self) -> [f32; 6] {
        let (w, h) = (self.width(), self.height());
        match self.rotation {
            90 => [0.0, -1.0, 1.0, 0.0, 0.0, w],
            180 => [-1.0, 0.0, 0.0, -1.0, w, h],
            270 => [0.0, 1.0, -1.0, 0.0, h, 0.0],
            _ => [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
        }
    }

    pub fn canonical_rect_to_absolute(&self, bbox: [f32; 4]) -> [f32; 4] {
        [
            self.crop[0] + bbox[0],
            self.crop[1] + bbox[1],
            self.crop[0] + bbox[2],
            self.crop[1] + bbox[3],
        ]
    }
}

#[derive(Debug, thiserror::Error)]
pub enum GeometryError {
    #[error("page {0} has no usable CropBox/MediaBox")]
    MissingPageBox(u32),
    #[error("invalid page box on page {0}")]
    InvalidPageBox(u32),
}

/// Extract every page's canonical box and rotation.
pub fn extract_pages(doc: &Document) -> Result<Vec<PageBox>, GeometryError> {
    let pages = doc.get_pages();
    let mut out = Vec::with_capacity(pages.len());
    for (index, object_id) in pages {
        let media = inherited_array(doc, object_id, b"MediaBox")
            .ok_or(GeometryError::MissingPageBox(index))?;
        let crop = inherited_array(doc, object_id, b"CropBox").unwrap_or(media);
        let mut crop = normalize_box(crop);
        if !(crop[2] > crop[0] && crop[3] > crop[1]) {
            crop = normalize_box(media);
        }
        if !(crop[2] > crop[0] && crop[3] > crop[1]) {
            return Err(GeometryError::InvalidPageBox(index));
        }
        let rotation = inherited_integer(doc, object_id, b"Rotate")
            .map(normalize_rotation)
            .unwrap_or(0);
        out.push(PageBox {
            index,
            object_id,
            crop,
            rotation,
        });
    }
    Ok(out)
}

fn normalize_box(mut b: [f32; 4]) -> [f32; 4] {
    if b[0] > b[2] {
        b.swap(0, 2);
    }
    if b[1] > b[3] {
        b.swap(1, 3);
    }
    b
}

pub fn normalize_rotation(deg: i64) -> u16 {
    let normalized = deg.rem_euclid(360);
    match normalized {
        45..=134 => 90,
        135..=224 => 180,
        225..=314 => 270,
        _ => 0,
    }
}

/// Walk the `/Parent` chain (CropBox/MediaBox/Rotate are inheritable).
pub fn inherited<'a>(doc: &'a Document, start: ObjectId, key: &[u8]) -> Option<&'a Object> {
    let mut current = start;
    for _ in 0..64 {
        let dict = doc.get_object(current).ok()?.as_dict().ok()?;
        if let Ok(value) = dict.get(key) {
            return Some(value);
        }
        match dict.get(b"Parent") {
            Ok(Object::Reference(parent)) => current = *parent,
            _ => return None,
        }
    }
    None
}

pub fn inherited_array(doc: &Document, start: ObjectId, key: &[u8]) -> Option<[f32; 4]> {
    let value = inherited(doc, start, key)?;
    object_to_f32_quad(doc, value)
}

pub fn inherited_integer(doc: &Document, start: ObjectId, key: &[u8]) -> Option<i64> {
    match inherited(doc, start, key)? {
        Object::Integer(value) => Some(*value),
        Object::Reference(id) => match doc.get_object(*id).ok()? {
            Object::Integer(value) => Some(*value),
            _ => None,
        },
        _ => None,
    }
}

fn object_to_f32_quad(doc: &Document, object: &Object) -> Option<[f32; 4]> {
    let resolved = match object {
        Object::Reference(id) => doc.get_object(*id).ok()?,
        other => other,
    };
    let array = resolved.as_array().ok()?;
    if array.len() < 4 {
        return None;
    }
    let mut out = [0.0f32; 4];
    for (index, item) in array.iter().take(4).enumerate() {
        out[index] = number_value(doc, item)?;
    }
    Some(out)
}

fn number_value(doc: &Document, object: &Object) -> Option<f32> {
    match object {
        Object::Integer(value) => Some(*value as f32),
        Object::Real(value) => Some(*value),
        Object::Reference(id) => match doc.get_object(*id).ok()? {
            Object::Integer(value) => Some(*value as f32),
            Object::Real(value) => Some(*value),
            _ => None,
        },
        _ => None,
    }
}

/// Content hash of every page box + rotation; used to detect external geometry
/// drift without re-hashing the whole file.
pub fn page_box_sig(pages: &[PageBox]) -> String {
    let mut hasher = blake3::Hasher::new();
    for page in pages {
        hasher.update(&page.index.to_le_bytes());
        for value in page.crop {
            hasher.update(&value.to_bits().to_le_bytes());
        }
        hasher.update(&page.rotation.to_le_bytes());
    }
    hasher.finalize().to_hex().to_string()
}

/// Difference of CropBox origins between an old and new extraction, if every
/// page is otherwise compatible (same count, same rotation, same size).
pub fn origin_shift(old: &[PageBox], new: &[PageBox]) -> Option<Vec<(f32, f32)>> {
    if old.len() != new.len() {
        return None;
    }
    let mut shifts = Vec::with_capacity(old.len());
    for (a, b) in old.iter().zip(new.iter()) {
        if (a.width() - b.width()).abs() > 0.01
            || (a.height() - b.height()).abs() > 0.01
            || a.rotation != b.rotation
        {
            return None;
        }
        shifts.push((b.crop[0] - a.crop[0], b.crop[1] - a.crop[1]));
    }
    Some(shifts)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn page(rotation: u16) -> PageBox {
        PageBox {
            index: 1,
            object_id: (1, 0),
            crop: [10.0, 20.0, 410.0, 620.0],
            rotation,
        }
    }

    #[test]
    fn round_trips_for_all_rotations() {
        for rotation in [0u16, 90, 180, 270] {
            let p = page(rotation);
            for (u, v) in [(0.0, 0.0), (100.0, 50.0), (p.width(), p.height())] {
                let (dx, dy) = p.to_display(u, v);
                let (u2, v2) = p.to_canonical(dx, dy);
                assert!((u - u2).abs() < 0.001, "u mismatch r={rotation}");
                assert!((v - v2).abs() < 0.001, "v mismatch r={rotation}");
            }
        }
    }

    #[test]
    fn rotate_90_maps_bottom_left_to_top_left() {
        let p = page(90);
        assert_eq!(p.to_display(0.0, 0.0), (0.0, p.width()));
    }

    #[test]
    fn rotation_normalization() {
        assert_eq!(normalize_rotation(-90), 270);
        assert_eq!(normalize_rotation(450), 90);
        assert_eq!(normalize_rotation(540), 180);
        assert_eq!(normalize_rotation(0), 0);
    }
}
