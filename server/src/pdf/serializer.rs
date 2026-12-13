//! Minimal, byte-exact PDF object serializer.
//!
//! `lopdf` is used to *parse* the document. Writing is handled here because an
//! incremental save needs exact byte offsets for every new object, and
//! `lopdf::Document::save` performs a full rewrite (O(file)) which violates the
//! single-writer incremental-bake invariant.

use lopdf::{Dictionary, Object, ObjectId, Stream, StringFormat};
use std::io::{self, Write};

/// A writer that tracks the absolute offset of the underlying file.
///
/// The caller seeds it with the byte length of the original document; every
/// subsequent `write_all` advances `position`, which is exactly what an xref
/// entry must record.
pub struct CountingWriter<W: Write> {
    inner: W,
    position: u64,
}

impl<W: Write> CountingWriter<W> {
    pub fn new(inner: W, start_offset: u64) -> Self {
        Self {
            inner,
            position: start_offset,
        }
    }

    pub fn position(&self) -> u64 {
        self.position
    }

    pub fn into_inner(self) -> W {
        self.inner
    }

    pub fn write_all(&mut self, buf: &[u8]) -> io::Result<()> {
        self.inner.write_all(buf)?;
        self.position += buf.len() as u64;
        Ok(())
    }

    pub fn write_str(&mut self, s: &str) -> io::Result<()> {
        self.write_all(s.as_bytes())
    }
}

/// Serialize a single PDF object (no indirect header).
pub fn write_object(out: &mut Vec<u8>, obj: &Object) {
    match obj {
        Object::Null => out.extend_from_slice(b"null"),
        Object::Boolean(true) => out.extend_from_slice(b"true"),
        Object::Boolean(false) => out.extend_from_slice(b"false"),
        Object::Integer(i) => out.extend_from_slice(i.to_string().as_bytes()),
        Object::Real(f) => out.extend_from_slice(format_real(*f).as_bytes()),
        Object::Name(name) => write_name(out, name),
        Object::String(bytes, format) => write_string(out, bytes, *format),
        Object::Array(items) => {
            out.push(b'[');
            for (index, item) in items.iter().enumerate() {
                if index > 0 {
                    out.push(b' ');
                }
                write_object(out, item);
            }
            out.push(b']');
        }
        Object::Dictionary(dict) => write_dictionary(out, dict),
        Object::Stream(stream) => write_stream(out, stream),
        Object::Reference((id, gen)) => {
            out.extend_from_slice(format!("{id} {gen} R").as_bytes());
        }
    }
}

/// Write `N G obj ... endobj` and return the byte length written.
pub fn write_indirect(out: &mut Vec<u8>, (id, gen): ObjectId, obj: &Object) {
    out.extend_from_slice(format!("{id} {gen} obj\n").as_bytes());
    write_object(out, obj);
    out.extend_from_slice(b"\nendobj\n");
}

pub fn write_dictionary(out: &mut Vec<u8>, dict: &Dictionary) {
    out.extend_from_slice(b"<<");
    for (key, value) in dict.iter() {
        out.push(b' ');
        write_name(out, key);
        out.push(b' ');
        write_object(out, value);
    }
    out.extend_from_slice(b" >>");
}

/// PDF names escape whitespace, delimiters and non-ASCII bytes as `#XX`.
pub fn write_name(out: &mut Vec<u8>, name: &[u8]) {
    out.push(b'/');
    for &byte in name {
        let needs_escape = byte <= 0x20
            || byte >= 0x7f
            || matches!(
                byte,
                b'(' | b')' | b'<' | b'>' | b'[' | b']' | b'{' | b'}' | b'/' | b'%' | b'#'
            );
        if needs_escape {
            out.extend_from_slice(format!("#{byte:02X}").as_bytes());
        } else {
            out.push(byte);
        }
    }
}

pub fn write_string(out: &mut Vec<u8>, bytes: &[u8], format: StringFormat) {
    match format {
        StringFormat::Literal => {
            out.push(b'(');
            for &byte in bytes {
                match byte {
                    b'\\' => out.extend_from_slice(b"\\\\"),
                    b'(' => out.extend_from_slice(b"\\("),
                    b')' => out.extend_from_slice(b"\\)"),
                    b'\n' => out.extend_from_slice(b"\\n"),
                    b'\r' => out.extend_from_slice(b"\\r"),
                    b'\t' => out.extend_from_slice(b"\\t"),
                    0x08 => out.extend_from_slice(b"\\b"),
                    0x0c => out.extend_from_slice(b"\\f"),
                    0x20..=0x7e => out.push(byte),
                    _ => out.extend_from_slice(format!("\\{byte:03o}").as_bytes()),
                }
            }
            out.push(b')');
        }
        StringFormat::Hexadecimal => {
            out.push(b'<');
            for byte in bytes {
                out.extend_from_slice(format!("{byte:02X}").as_bytes());
            }
            out.push(b'>');
        }
    }
}

fn write_stream(out: &mut Vec<u8>, stream: &Stream) {
    let mut dict = stream.dict.clone();
    dict.set("Length", Object::Integer(stream.content.len() as i64));
    write_dictionary(out, &dict);
    out.extend_from_slice(b"\nstream\n");
    out.extend_from_slice(&stream.content);
    out.extend_from_slice(b"\nendstream");
}

/// Deterministic real formatting: at most 4 decimals, no exponent, no `-0`.
pub fn format_real(value: f32) -> String {
    if !value.is_finite() {
        return "0".to_string();
    }
    let rounded = (value * 10_000.0).round() / 10_000.0;
    if rounded == 0.0 {
        return "0".to_string();
    }
    let mut text = format!("{rounded:.4}");
    while text.ends_with('0') {
        text.pop();
    }
    if text.ends_with('.') {
        text.pop();
    }
    text
}

pub fn stream_object(dict: Dictionary, content: Vec<u8>) -> Object {
    Object::Stream(Stream::new(dict, content))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn real_rounding_is_stable() {
        assert_eq!(format_real(1.0), "1");
        assert_eq!(format_real(1.25), "1.25");
        assert_eq!(format_real(-0.0), "0");
        assert_eq!(format_real(0.00004), "0");
        assert_eq!(format_real(f32::NAN), "0");
    }

    #[test]
    fn names_are_escaped() {
        let mut out = Vec::new();
        write_name(&mut out, b"Ink Layer/#1");
        assert_eq!(String::from_utf8(out).unwrap(), "/Ink#20Layer#2F#231");
    }

    #[test]
    fn literal_strings_are_escaped() {
        let mut out = Vec::new();
        write_string(&mut out, b"a(b)c\\\n", StringFormat::Literal);
        assert_eq!(String::from_utf8(out).unwrap(), "(a\\(b\\)c\\\\\\n)");
    }
}
