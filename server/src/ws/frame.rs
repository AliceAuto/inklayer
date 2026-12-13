//! `inklayer.v1` binary frame codec (ARCHITECTURE §6.2).

use std::io::Cursor;

pub const MAGIC: [u8; 2] = [0x49, 0x4B];
pub const VERSION: u8 = 1;
pub const HEADER_SIZE: usize = 16;
pub const MAX_PAYLOAD: usize = 8 * 1024 * 1024;

pub mod frame_type {
    pub const HELLO: u8 = 0x01;
    pub const WELCOME: u8 = 0x02;
    pub const SYNC_STEP1: u8 = 0x03;
    pub const SYNC_STEP2: u8 = 0x04;
    pub const UPDATE: u8 = 0x05;
    pub const AWARENESS: u8 = 0x06;
    pub const INK_LIVE: u8 = 0x07;
    pub const ACK: u8 = 0x08;
    pub const DOC_EVENT: u8 = 0x09;
    pub const PING: u8 = 0x0A;
    pub const PONG: u8 = 0x0B;
    pub const ERROR: u8 = 0x0C;
    pub const FLUSH_HINT: u8 = 0x0D;
}

pub mod flags {
    pub const ZSTD: u16 = 1 << 0;
    pub const ACK_REQUIRED: u16 = 1 << 1;
    pub const FULL_RESYNC: u16 = 1 << 2;
    pub const EPOCH_SENSITIVE: u16 = 1 << 3;
}

#[derive(Debug, Clone, PartialEq)]
pub struct Frame {
    pub frame_type: u8,
    pub flags: u16,
    pub seq: u32,
    pub payload: Vec<u8>,
}

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum FrameError {
    #[error("frame shorter than header")]
    TooShort,
    #[error("bad magic")]
    BadMagic,
    #[error("unsupported version {0}")]
    BadVersion(u8),
    #[error("reserved header bytes must be zero")]
    Reserved,
    #[error("payload length {0} exceeds limit")]
    TooLarge(usize),
    #[error("payload is truncated")]
    Truncated,
    #[error("zstd decompression failed")]
    Decompress,
}

pub fn decode(bytes: &[u8]) -> Result<Frame, FrameError> {
    if bytes.len() < HEADER_SIZE {
        return Err(FrameError::TooShort);
    }
    if bytes[0] != MAGIC[0] || bytes[1] != MAGIC[1] {
        return Err(FrameError::BadMagic);
    }
    if bytes[2] != VERSION {
        return Err(FrameError::BadVersion(bytes[2]));
    }
    let frame_type = bytes[3];
    let flags = u16::from_be_bytes([bytes[4], bytes[5]]);
    if bytes[6] != 0 || bytes[7] != 0 {
        return Err(FrameError::Reserved);
    }
    let length = u32::from_be_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]) as usize;
    if length > MAX_PAYLOAD {
        return Err(FrameError::TooLarge(length));
    }
    let seq = u32::from_be_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]);
    let payload = &bytes[HEADER_SIZE..];
    if payload.len() < length {
        return Err(FrameError::Truncated);
    }
    let mut payload = payload[..length].to_vec();
    if flags & flags::ZSTD != 0 {
        let mut decoder = zstd::stream::read::Decoder::new(Cursor::new(payload))
            .map_err(|_| FrameError::Decompress)?;
        let mut decompressed = Vec::new();
        use std::io::Read;
        decoder
            .read_to_end(&mut decompressed)
            .map_err(|_| FrameError::Decompress)?;
        if decompressed.len() > MAX_PAYLOAD {
            return Err(FrameError::TooLarge(decompressed.len()));
        }
        payload = decompressed;
    }
    Ok(Frame {
        frame_type,
        flags,
        seq,
        payload,
    })
}

pub fn encode(frame: &Frame) -> Vec<u8> {
    let mut out = Vec::with_capacity(HEADER_SIZE + frame.payload.len());
    out.extend_from_slice(&MAGIC);
    out.push(VERSION);
    out.push(frame.frame_type);
    out.extend_from_slice(&frame.flags.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    out.extend_from_slice(&(frame.payload.len() as u32).to_be_bytes());
    out.extend_from_slice(&frame.seq.to_be_bytes());
    out.extend_from_slice(&frame.payload);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_an_arbitrary_frame() {
        let frame = Frame {
            frame_type: frame_type::UPDATE,
            flags: flags::ACK_REQUIRED,
            seq: 42,
            payload: vec![1, 2, 3, 4, 5],
        };
        let bytes = encode(&frame);
        assert_eq!(bytes.len(), HEADER_SIZE + 5);
        assert_eq!(decode(&bytes).unwrap(), frame);
    }

    #[test]
    fn rejects_reserved_bytes() {
        let mut bytes = encode(&Frame {
            frame_type: frame_type::PING,
            flags: 0,
            seq: 0,
            payload: Vec::new(),
        });
        bytes[6] = 1;
        assert_eq!(decode(&bytes), Err(FrameError::Reserved));
    }

    #[test]
    fn rejects_bad_magic_and_truncation() {
        let mut bytes = encode(&Frame {
            frame_type: frame_type::PING,
            flags: 0,
            seq: 0,
            payload: vec![9; 8],
        });
        bytes[0] = 0;
        assert_eq!(decode(&bytes), Err(FrameError::BadMagic));

        let mut bytes = encode(&Frame {
            frame_type: frame_type::UPDATE,
            flags: 0,
            seq: 1,
            payload: vec![7; 16],
        });
        bytes.truncate(HEADER_SIZE + 4);
        assert_eq!(decode(&bytes), Err(FrameError::Truncated));
    }
}
