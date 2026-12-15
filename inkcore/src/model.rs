//! Shared record model: ink points, tools, strokes and text annotations.
//!
//! Field names, types and derives are frozen to match the on-disk CRDT
//! encoding and the PDF annotation output produced by the server.

/// Prefix for annotation `/NM` values (`inklayer_v1_<id>`).
pub const NM_PREFIX: &str = "inklayer_v1_";

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct InkPoint {
    pub x: f32,
    pub y: f32,
    /// Normalized device pressure in `0.0..=1.0` (already divided by 65535).
    pub pressure: f32,
    pub t_ms: u32,
}

impl InkPoint {
    pub fn new(x: f32, y: f32, pressure: f32, t_ms: u32) -> Self {
        Self {
            x,
            y,
            pressure: pressure.clamp(0.0, 1.0),
            t_ms,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tool {
    Pen,
    Highlighter,
    Marker,
}

impl Tool {
    pub fn from_code(code: u8) -> Self {
        match code {
            1 => Tool::Highlighter,
            2 => Tool::Marker,
            _ => Tool::Pen,
        }
    }

    pub fn code(self) -> u8 {
        match self {
            Tool::Pen => 0,
            Tool::Highlighter => 1,
            Tool::Marker => 2,
        }
    }

    pub fn alpha(self) -> f32 {
        match self {
            Tool::Highlighter => 0.32,
            Tool::Marker => 0.85,
            Tool::Pen => 1.0,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct StrokeRecord {
    pub id: String,
    pub page: u32,
    pub tool: Tool,
    pub color_rgba: u32,
    pub width_pt: f32,
    pub points: Vec<InkPoint>,
    pub bbox: [f32; 4],
    pub created_ms: i64,
    pub author: String,
}

impl StrokeRecord {
    pub fn nm(&self) -> String {
        format!("{NM_PREFIX}{}", self.id)
    }

    pub fn alpha(&self) -> f32 {
        self.tool.alpha()
    }

    pub fn shift(&mut self, dx: f32, dy: f32) {
        for point in &mut self.points {
            point.x -= dx;
            point.y -= dy;
        }
        self.bbox[0] -= dx;
        self.bbox[1] -= dy;
        self.bbox[2] -= dx;
        self.bbox[3] -= dy;
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct TextRecord {
    pub id: String,
    pub page: u32,
    /// Canonical top-left corner relative to the CropBox origin.
    pub x: f32,
    pub y: f32,
    pub width_pt: f32,
    pub font_size: f32,
    pub color_rgba: u32,
    pub text: String,
    pub created_ms: i64,
    pub author: String,
    /// Object rotation in canonical radians, counter-clockwise around the
    /// text box centre. Absent in older records, so decode defaults to 0.
    pub rotation: f32,
}

impl TextRecord {
    pub fn nm(&self) -> String {
        format!("{NM_PREFIX}{}", self.id)
    }

    pub fn shift(&mut self, dx: f32, dy: f32) {
        self.x -= dx;
        self.y -= dy;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ink_point_clamps_pressure() {
        assert_eq!(InkPoint::new(1.0, 2.0, 1.5, 3).pressure, 1.0);
        assert_eq!(InkPoint::new(1.0, 2.0, -0.5, 3).pressure, 0.0);
        assert_eq!(InkPoint::new(1.0, 2.0, 0.5, 3).pressure, 0.5);
    }

    #[test]
    fn tool_codes_round_trip() {
        for tool in [Tool::Pen, Tool::Highlighter, Tool::Marker] {
            assert_eq!(Tool::from_code(tool.code()), tool);
        }
        assert_eq!(Tool::from_code(9), Tool::Pen);
    }

    #[test]
    fn records_use_the_v1_nm_prefix_and_shift() {
        assert!(StrokeRecord {
            id: "x".to_string(),
            page: 1,
            tool: Tool::Pen,
            color_rgba: 0,
            width_pt: 1.0,
            points: vec![InkPoint::new(1.0, 2.0, 0.5, 0)],
            bbox: [0.0, 1.0, 2.0, 3.0],
            created_ms: 0,
            author: String::new(),
        }
        .nm()
        .starts_with(NM_PREFIX));
        let mut text = TextRecord {
            id: "y".to_string(),
            page: 1,
            x: 10.0,
            y: 20.0,
            width_pt: 30.0,
            font_size: 12.0,
            color_rgba: 0,
            text: "t".to_string(),
            created_ms: 0,
            author: String::new(),
            rotation: 0.0,
        };
        text.shift(1.5, 2.5);
        assert_eq!((text.x, text.y), (8.5, 17.5));
        assert!(text.nm().starts_with(NM_PREFIX));
    }
}
