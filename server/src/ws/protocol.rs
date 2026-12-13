//! Payload codecs for `inklayer.v1` (ARCHITECTURE §6.4). All integers are
//! big-endian and every variable-length blob is prefixed with a `u32` length.

use crate::ws::frame::{HEADER_SIZE, MAX_PAYLOAD};

pub mod error_code {
    pub const E_PROTO: u16 = 1000;
    pub const E_DOC_NOT_FOUND: u16 = 1001;
    pub const E_EPOCH_STALE: u16 = 1002;
    pub const E_PAYLOAD_TOO_LARGE: u16 = 1003;
    pub const E_DECODE: u16 = 1004;
    pub const E_DOC_LOCKED: u16 = 1005;
    pub const E_ENCRYPTED: u16 = 1006;
    pub const E_RATE_LIMITED: u16 = 1007;
    pub const E_QUARANTINED: u16 = 1008;
    pub const E_INTERNAL: u16 = 1999;
}

pub mod doc_event {
    pub const EXTERNAL_MODIFIED: u8 = 0;
    pub const ANNOTS_RESTORED: u8 = 1;
    pub const GEOMETRY_CHANGED: u8 = 2;
    pub const FILE_MISSING: u8 = 3;
    pub const FILE_REACQUIRED: u8 = 4;
    pub const BAKE_COMPLETED: u8 = 5;
    pub const ENCRYPTED_QUARANTINED: u8 = 6;
    pub const REPLICA_DETECTED: u8 = 7;
    pub const COMPACTED: u8 = 8;
    pub const UPDATE_AVAILABLE: u8 = 9;
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum ProtocolError {
    #[error("payload too short")]
    TooShort,
    #[error("payload length out of range")]
    Length,
    #[error("invalid utf-8")]
    Utf8,
    #[error("unsupported protocol version {0}")]
    Version(u16),
    #[error("incorrect hello doc id")]
    DocIdMismatch,
    #[error("point count does not match payload")]
    PointCount,
}

struct Reader<'a> {
    data: &'a [u8],
    position: usize,
}

impl<'a> Reader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, position: 0 }
    }

    fn remaining(&self) -> usize {
        self.data.len().saturating_sub(self.position)
    }

    fn u8(&mut self) -> Result<u8, ProtocolError> {
        let value = *self
            .data
            .get(self.position)
            .ok_or(ProtocolError::TooShort)?;
        self.position += 1;
        Ok(value)
    }

    fn u16(&mut self) -> Result<u16, ProtocolError> {
        let bytes = self.bytes(2)?;
        Ok(u16::from_be_bytes([bytes[0], bytes[1]]))
    }

    fn u32(&mut self) -> Result<u32, ProtocolError> {
        let bytes = self.bytes(4)?;
        Ok(u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
    }

    fn bytes(&mut self, length: usize) -> Result<&'a [u8], ProtocolError> {
        if self.remaining() < length {
            return Err(ProtocolError::TooShort);
        }
        let slice = &self.data[self.position..self.position + length];
        self.position += length;
        Ok(slice)
    }

    fn blob(&mut self) -> Result<Vec<u8>, ProtocolError> {
        let length = self.u32()? as usize;
        if length > MAX_PAYLOAD {
            return Err(ProtocolError::Length);
        }
        Ok(self.bytes(length)?.to_vec())
    }

    fn string(&mut self) -> Result<String, ProtocolError> {
        let length = self.u16()? as usize;
        let bytes = self.bytes(length)?;
        String::from_utf8(bytes.to_vec()).map_err(|_| ProtocolError::Utf8)
    }
}

fn put_u16(out: &mut Vec<u8>, value: u16) {
    out.extend_from_slice(&value.to_be_bytes());
}

fn put_u32(out: &mut Vec<u8>, value: u32) {
    out.extend_from_slice(&value.to_be_bytes());
}

fn put_u64(out: &mut Vec<u8>, value: u64) {
    out.extend_from_slice(&value.to_be_bytes());
}

fn put_blob(out: &mut Vec<u8>, value: &[u8]) {
    put_u32(out, value.len() as u32);
    out.extend_from_slice(value);
}

fn put_string(out: &mut Vec<u8>, value: &str) {
    let bytes = value.as_bytes();
    put_u16(out, bytes.len().min(u16::MAX as usize) as u16);
    out.extend_from_slice(&bytes[..bytes.len().min(u16::MAX as usize)]);
}

#[derive(Debug, Clone)]
pub struct Hello {
    pub client_build: u16,
    pub client_uuid: [u8; 16],
    pub doc_id: [u8; 32],
    pub last_ack_server_seq: u32,
    pub state_vector: Vec<u8>,
    pub device_kind: u8,
    pub caps: u8,
    pub name: String,
}

impl Hello {
    pub fn decode(payload: &[u8]) -> Result<Self, ProtocolError> {
        let mut reader = Reader::new(payload);
        let proto = reader.u16()?;
        if proto != 1 {
            return Err(ProtocolError::Version(proto));
        }
        let client_build = reader.u16()?;
        let mut client_uuid = [0u8; 16];
        client_uuid.copy_from_slice(reader.bytes(16)?);
        let mut doc_id = [0u8; 32];
        doc_id.copy_from_slice(reader.bytes(32)?);
        let last_ack_server_seq = reader.u32()?;
        let state_vector = reader.blob()?;
        if state_vector.len() > 1024 * 1024 {
            return Err(ProtocolError::Length);
        }
        let device_kind = reader.u8()?;
        let caps = reader.u8()?;
        let name = reader.string().unwrap_or_default();
        Ok(Self {
            client_build,
            client_uuid,
            doc_id,
            last_ack_server_seq,
            state_vector,
            device_kind,
            caps,
            name,
        })
    }

    pub fn doc_id_hex(&self) -> String {
        hex::encode(self.doc_id)
    }
}

#[derive(Debug, Clone)]
pub struct Welcome {
    pub epoch: u32,
    pub server_seq: u32,
    pub server_time_ms: u64,
    pub page_count: u16,
    pub sync_mode: u8,
    pub caps: u8,
    pub ink_rev: u64,
    pub pdf_size: u64,
    pub state_vector: Vec<u8>,
    pub server_version: String,
}

impl Welcome {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(64 + self.state_vector.len());
        put_u32(&mut out, self.epoch);
        put_u32(&mut out, self.server_seq);
        put_u64(&mut out, self.server_time_ms);
        put_u16(&mut out, self.page_count);
        out.push(self.sync_mode);
        out.push(self.caps);
        put_u32(&mut out, self.ink_rev as u32);
        put_u64(&mut out, self.pdf_size);
        put_blob(&mut out, &self.state_vector);
        put_string(&mut out, &self.server_version);
        put_u32(&mut out, 0); // reserved trailer for forward compatibility
        out
    }
}

#[derive(Debug, Clone)]
pub struct Ack {
    pub acked_seq: u32,
    pub server_seq: u32,
    pub epoch: u32,
    pub status: u8,
    pub message: String,
}

impl Ack {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(24);
        put_u32(&mut out, self.acked_seq);
        put_u32(&mut out, self.server_seq);
        put_u32(&mut out, self.epoch);
        out.push(self.status);
        put_string(&mut out, &self.message);
        out
    }
}

#[derive(Debug, Clone)]
pub struct DocEvent {
    pub epoch: u32,
    pub kind: u8,
    pub page_count: u16,
    pub pdf_size: u64,
    pub ink_rev: u64,
    pub message: String,
}

impl DocEvent {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(48);
        put_u32(&mut out, self.epoch);
        out.push(self.kind);
        put_u16(&mut out, self.page_count);
        put_u64(&mut out, self.pdf_size);
        put_u64(&mut out, self.ink_rev);
        put_string(&mut out, &self.message);
        out
    }
}

pub fn encode_error(code: u16, ref_seq: u32, message: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity(8 + message.len());
    put_u16(&mut out, code);
    put_u32(&mut out, ref_seq);
    put_string(&mut out, message);
    out
}

pub fn decode_flush_hint(payload: &[u8]) -> Result<(u16, u8), ProtocolError> {
    let mut reader = Reader::new(payload);
    Ok((reader.u16()?, reader.u8()?))
}

pub fn validate_ink_live(payload: &[u8]) -> Result<(), ProtocolError> {
    if payload.len() < 28 {
        return Err(ProtocolError::TooShort);
    }
    let mut reader = Reader::new(payload);
    let _stroke_id = reader.bytes(16)?;
    let _page = reader.u16()?;
    let point_count = reader.u16()? as usize;
    if point_count > 4096 {
        return Err(ProtocolError::Length);
    }
    let expected = 28 + point_count * 12;
    if payload.len() != expected {
        return Err(ProtocolError::PointCount);
    }
    Ok(())
}

pub fn decode_sync_payload(payload: &[u8]) -> Result<Vec<u8>, ProtocolError> {
    let mut reader = Reader::new(payload);
    reader.blob()
}

/// Encode a length-prefixed blob payload (`SYNC_STEP1` / `SYNC_STEP2`).
pub fn encode_blob_payload(bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(4 + bytes.len());
    put_blob(&mut out, bytes);
    out
}

/// Error payload used by `ERROR` frames.
pub fn decode_error(payload: &[u8]) -> Result<(u16, u32, String), ProtocolError> {
    let mut reader = Reader::new(payload);
    let code = reader.u16()?;
    let ref_seq = reader.u32()?;
    let message = reader.string().unwrap_or_default();
    Ok((code, ref_seq, message))
}

pub const GREETING_HEADER_SIZE: usize = HEADER_SIZE;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hello_matches_appendix_a_length() {
        let mut payload = Vec::new();
        put_u16(&mut payload, 1);
        put_u16(&mut payload, 0x0100);
        payload.extend_from_slice(&[0u8; 16]);
        payload.extend_from_slice(&[0xAA; 32]);
        put_u32(&mut payload, 0);
        put_u32(&mut payload, 0);
        payload.push(4);
        payload.push(0x03);
        put_string(&mut payload, "iPad");
        assert_eq!(payload.len(), 68);

        let hello = Hello::decode(&payload).unwrap();
        assert_eq!(hello.device_kind, 4);
        assert_eq!(hello.caps, 3);
        assert_eq!(hello.name, "iPad");
        assert_eq!(hello.doc_id, [0xAA; 32]);
    }

    #[test]
    fn ink_live_requires_exact_point_count() {
        let mut payload = vec![0u8; 28];
        payload[16] = 0; // page hi
        payload[17] = 1; // page = 1
        payload[18] = 0; // count hi
        payload[19] = 2; // count = 2
        payload.extend_from_slice(&[0u8; 12]);
        assert_eq!(validate_ink_live(&payload), Err(ProtocolError::PointCount));
        payload.extend_from_slice(&[0u8; 12]);
        assert_eq!(validate_ink_live(&payload), Ok(()));
    }

    #[test]
    fn error_round_trip() {
        let payload = encode_error(error_code::E_DOC_NOT_FOUND, 7, "nope");
        assert_eq!(
            decode_error(&payload).unwrap(),
            (error_code::E_DOC_NOT_FOUND, 7, "nope".to_string())
        );
    }
}
