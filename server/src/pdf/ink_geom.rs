//! Deterministic stroke-outline generation (shared shape language with the
//! TypeScript client's `strokeOutline.ts`).
//!
//! The server does not need pixel-identical output to the client — it needs a
//! closed, non-self-intersecting polygon that preserves the pressure taper so
//! external readers see the same stroke shape. Parameters are frozen under
//! `INK_GEOM_V2` in `contracts/protocol.json`.

pub const INK_THINNING: f32 = 0.8;
pub const SIMPLIFY_TOLERANCE_PT: f32 = 0.15;
pub const MAX_VERTICES_PER_ANNOTATION: usize = 192;
pub const MIN_RADIUS_PT: f32 = 0.15;
pub const CAP_SEGMENTS: usize = 6;

pub use inklayer_core::model::InkPoint;

/// Build a closed outline polygon (canonical PDF user space, pt).
pub fn stroke_outline(points: &[InkPoint], width_pt: f32) -> Vec<[f32; 2]> {
    let pts = dedupe(points);
    if pts.is_empty() {
        return Vec::new();
    }
    let width = width_pt.max(0.05);
    let base_radius = width * 0.5;
    if pts.len() == 1 {
        return circle(pts[0].x, pts[0].y, radius_for(base_radius, pts[0].pressure));
    }

    let radii: Vec<f32> = pts
        .iter()
        .map(|p| radius_for(base_radius, p.pressure))
        .collect();
    let mut tangents: Vec<[f32; 2]> = Vec::with_capacity(pts.len());
    for i in 0..pts.len() {
        let tangent = if i == 0 {
            sub(pts[1], pts[0])
        } else if i == pts.len() - 1 {
            sub(pts[i], pts[i - 1])
        } else {
            sub(pts[i + 1], pts[i - 1])
        };
        tangents.push(normalize(tangent));
    }

    let mut left: Vec<[f32; 2]> = Vec::with_capacity(pts.len());
    let mut right: Vec<[f32; 2]> = Vec::with_capacity(pts.len());
    for i in 0..pts.len() {
        let (tx, ty) = (tangents[i][0], tangents[i][1]);
        let nx = -ty;
        let ny = tx;
        let r = radii[i];
        left.push([pts[i].x + nx * r, pts[i].y + ny * r]);
        right.push([pts[i].x - nx * r, pts[i].y - ny * r]);
    }

    let mut polygon: Vec<[f32; 2]> = Vec::with_capacity(pts.len() * 2 + CAP_SEGMENTS * 2);
    polygon.extend_from_slice(&left);

    // End cap: sweep from left normal to right normal through the forward tangent.
    let end = pts[pts.len() - 1];
    let end_left_angle =
        tangents[pts.len() - 1][1].atan2(tangents[pts.len() - 1][0]) + std::f32::consts::FRAC_PI_2;
    let end_radius = radii[radii.len() - 1];
    for k in 1..=CAP_SEGMENTS {
        let angle = end_left_angle - (k as f32) * std::f32::consts::PI / (CAP_SEGMENTS as f32);
        polygon.push([
            end.x + end_radius * angle.cos(),
            end.y + end_radius * angle.sin(),
        ]);
    }

    for i in (0..right.len()).rev() {
        polygon.push(right[i]);
    }

    // Start cap: sweep from right normal to left normal through the backward tangent.
    let start = pts[0];
    let start_right_angle = tangents[0][1].atan2(tangents[0][0]) - std::f32::consts::FRAC_PI_2;
    let start_radius = radii[0];
    for k in 1..=CAP_SEGMENTS {
        let angle = start_right_angle - (k as f32) * std::f32::consts::PI / (CAP_SEGMENTS as f32);
        polygon.push([
            start.x + start_radius * angle.cos(),
            start.y + start_radius * angle.sin(),
        ]);
    }

    drop_duplicate_tail(&mut polygon);
    polygon
}

fn radius_for(base_radius: f32, pressure: f32) -> f32 {
    let pressure = pressure.clamp(0.0, 1.0);
    (base_radius * (1.0 - INK_THINNING + INK_THINNING * pressure)).max(MIN_RADIUS_PT)
}

fn circle(cx: f32, cy: f32, radius: f32) -> Vec<[f32; 2]> {
    const SEGMENTS: usize = 20;
    (0..SEGMENTS)
        .map(|i| {
            let angle = (i as f32) * std::f32::consts::TAU / (SEGMENTS as f32);
            [cx + radius * angle.cos(), cy + radius * angle.sin()]
        })
        .collect()
}

fn dedupe(points: &[InkPoint]) -> Vec<InkPoint> {
    let mut out: Vec<InkPoint> = Vec::with_capacity(points.len());
    for point in points {
        if point.x.is_finite() && point.y.is_finite() {
            if let Some(last) = out.last() {
                let dx = point.x - last.x;
                let dy = point.y - last.y;
                if dx * dx + dy * dy < 0.0025 {
                    continue;
                }
            }
            out.push(*point);
        }
    }
    out
}

fn drop_duplicate_tail(polygon: &mut Vec<[f32; 2]>) {
    while polygon.len() > 3 {
        let first = polygon[0];
        let last = polygon[polygon.len() - 1];
        let dx = first[0] - last[0];
        let dy = first[1] - last[1];
        if dx * dx + dy * dy < 0.0001 {
            polygon.pop();
        } else {
            break;
        }
    }
}

fn sub(a: InkPoint, b: InkPoint) -> [f32; 2] {
    [a.x - b.x, a.y - b.y]
}

fn normalize(v: [f32; 2]) -> [f32; 2] {
    let len = (v[0] * v[0] + v[1] * v[1]).sqrt();
    if len <= f32::EPSILON {
        [1.0, 0.0]
    } else {
        [v[0] / len, v[1] / len]
    }
}

/// Axis-aligned bounds of a polygon, padded by `pad` points.
pub fn outline_bounds(polygon: &[[f32; 2]], pad: f32) -> [f32; 4] {
    if polygon.is_empty() {
        return [0.0, 0.0, 0.0, 0.0];
    }
    let mut min_x = f32::INFINITY;
    let mut min_y = f32::INFINITY;
    let mut max_x = f32::NEG_INFINITY;
    let mut max_y = f32::NEG_INFINITY;
    for point in polygon {
        min_x = min_x.min(point[0]);
        min_y = min_y.min(point[1]);
        max_x = max_x.max(point[0]);
        max_y = max_y.max(point[1]);
    }
    [min_x - pad, min_y - pad, max_x + pad, max_y + pad]
}

/// Douglas–Peucker simplification of a polyline (endpoints preserved).
pub fn simplify_polyline(points: &[[f32; 2]], tolerance: f32) -> Vec<[f32; 2]> {
    if points.len() <= 2 {
        return points.to_vec();
    }
    let mut keep = vec![false; points.len()];
    keep[0] = true;
    keep[points.len() - 1] = true;
    simplify_range(points, 0, points.len() - 1, tolerance, &mut keep);
    points
        .iter()
        .enumerate()
        .filter_map(|(index, point)| keep[index].then_some(*point))
        .collect()
}

fn simplify_range(
    points: &[[f32; 2]],
    start: usize,
    end: usize,
    tolerance: f32,
    keep: &mut [bool],
) {
    if end <= start + 1 {
        return;
    }
    let mut max_distance = 0.0f32;
    let mut max_index = start;
    for index in (start + 1)..end {
        let distance = point_segment_distance(points[index], points[start], points[end]);
        if distance > max_distance {
            max_distance = distance;
            max_index = index;
        }
    }
    if max_distance > tolerance {
        keep[max_index] = true;
        simplify_range(points, start, max_index, tolerance, keep);
        simplify_range(points, max_index, end, tolerance, keep);
    }
}

fn point_segment_distance(p: [f32; 2], a: [f32; 2], b: [f32; 2]) -> f32 {
    let (px, py) = (p[0], p[1]);
    let (ax, ay) = (a[0], a[1]);
    let (bx, by) = (b[0], b[1]);
    let dx = bx - ax;
    let dy = by - ay;
    let len_sq = dx * dx + dy * dy;
    if len_sq <= f32::EPSILON {
        return ((px - ax).powi(2) + (py - ay).powi(2)).sqrt();
    }
    let t = (((px - ax) * dx + (py - ay) * dy) / len_sq).clamp(0.0, 1.0);
    let cx = ax + t * dx;
    let cy = ay + t * dy;
    ((px - cx).powi(2) + (py - cy).powi(2)).sqrt()
}

/// Simplify a closed ring to at most `max_points`, keeping its shape.
pub fn simplify_ring(points: &[[f32; 2]], tolerance: f32, max_points: usize) -> Vec<[f32; 2]> {
    let mut simplified = simplify_polyline(points, tolerance);
    let mut current_tolerance = tolerance;
    while simplified.len() > max_points && simplified.len() > 3 {
        current_tolerance *= 1.6;
        simplified = simplify_polyline(points, current_tolerance);
        if current_tolerance > 4.0 {
            break;
        }
    }
    if simplified.len() > max_points {
        // Uniform decimation as a hard cap.
        let step = simplified.len() as f32 / max_points as f32;
        let mut decimated = Vec::with_capacity(max_points);
        let mut cursor = 0.0f32;
        while (cursor as usize) < simplified.len() && decimated.len() < max_points {
            decimated.push(simplified[cursor as usize]);
            cursor += step;
        }
        return decimated;
    }
    simplified
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line() -> Vec<InkPoint> {
        (0..20)
            .map(|i| InkPoint::new(i as f32 * 2.0, 0.0, 0.8, i as u32))
            .collect()
    }

    #[test]
    fn outline_is_closed_and_bounded() {
        let polygon = stroke_outline(&line(), 3.0);
        assert!(polygon.len() > 20);
        let bounds = outline_bounds(&polygon, 1.0);
        assert!(bounds[0] < -1.0);
        assert!(bounds[2] > 38.0);
        assert!(bounds[1] <= -1.0);
        assert!(bounds[3] >= 1.0);
    }

    #[test]
    fn single_point_produces_circle() {
        let polygon = stroke_outline(&[InkPoint::new(5.0, 5.0, 1.0, 0)], 2.0);
        assert_eq!(polygon.len(), 20);
    }

    #[test]
    fn simplification_respects_cap() {
        let polygon = stroke_outline(&line(), 4.0);
        let simplified = simplify_ring(&polygon, 0.15, 32);
        assert!(simplified.len() <= 32);
        assert!(simplified.len() >= 3);
    }

    #[test]
    fn pressure_range_has_strong_taper() {
        let base = 10.0;
        let low = radius_for(base, 0.2);
        let high = radius_for(base, 0.8);
        // 0.2+0.8p gives a 0.48*base difference between light and heavy.
        assert!((high - low) / base > 0.45, "low={low} high={high}");
        assert!(low < base * 0.4);
        assert!(high > base * 0.8);
    }

    #[test]
    fn duplicate_points_do_not_break_normals() {
        let points = vec![
            InkPoint::new(0.0, 0.0, 1.0, 0),
            InkPoint::new(0.0, 0.0, 1.0, 0),
            InkPoint::new(10.0, 0.0, 1.0, 1),
        ];
        let polygon = stroke_outline(&points, 2.0);
        assert!(polygon.len() > 6);
    }
}
