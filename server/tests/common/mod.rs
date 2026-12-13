//! Shared fixtures for integration tests.
#![allow(dead_code)]

use inklayer_server::pdf::appearance::{StrokeRecord, Tool};
use inklayer_server::pdf::ink_geom::InkPoint;
use lopdf::{dictionary, Document, Stream};
use std::path::Path;

/// Minimal one-page PDF (612×792) written with classic xref.
pub fn write_fixture(path: &Path) {
    let mut doc = Document::with_version("1.7");
    let pages_id = doc.new_object_id();
    let page_id = doc.new_object_id();
    let content_id = doc.add_object(Stream::new(
        dictionary! {},
        b"BT /F1 24 Tf 72 720 Td (InkLayer fixture) Tj ET".to_vec(),
    ));
    let font_id = doc.add_object(dictionary! {
        "Type" => "Font",
        "Subtype" => "Type1",
        "BaseFont" => "Helvetica",
    });
    doc.objects.insert(
        page_id,
        lopdf::Object::Dictionary(dictionary! {
            "Type" => "Page",
            "Parent" => pages_id,
            "MediaBox" => vec![0.into(), 0.into(), 612.into(), 792.into()],
            "Contents" => content_id,
            "Resources" => dictionary! {
                "Font" => dictionary! { "F1" => font_id },
            },
        }),
    );
    doc.objects.insert(
        pages_id,
        lopdf::Object::Dictionary(dictionary! {
            "Type" => "Pages",
            "Kids" => vec![page_id.into()],
            "Count" => 1,
        }),
    );
    let catalog_id = doc.add_object(dictionary! {
        "Type" => "Catalog",
        "Pages" => pages_id,
    });
    doc.trailer.set("Root", catalog_id);
    doc.save(path).expect("saving fixture");
}

pub fn stroke(id: &str) -> StrokeRecord {
    StrokeRecord {
        id: id.to_string(),
        page: 1,
        tool: Tool::Pen,
        color_rgba: 0x1A2B3CFF,
        width_pt: 2.5,
        points: vec![
            InkPoint::new(100.0, 120.0, 0.35, 0),
            InkPoint::new(140.0, 160.0, 0.8, 16),
            InkPoint::new(190.0, 130.0, 0.6, 31),
            InkPoint::new(230.0, 170.0, 0.95, 47),
        ],
        bbox: [98.0, 118.0, 232.0, 172.0],
        created_ms: 1_796_947_200_000,
        author: "integration".to_string(),
    }
}

pub fn options() -> inklayer_server::pdf::incremental::AppendOptions<'static> {
    inklayer_server::pdf::incremental::AppendOptions {
        doc_id_hex: "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff",
        ink_rev: 1,
        now_ms: 1_796_947_200_000,
    }
}
