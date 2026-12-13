use inklayer_server::ws::frame::{encode, frame_type, Frame};
use inklayer_server::ws::protocol::Hello;

#[test]
fn hello_frame_header_matches_appendix_a() {
    let mut payload = Vec::new();
    payload.extend_from_slice(&1u16.to_be_bytes());
    payload.extend_from_slice(&0x0100u16.to_be_bytes());
    payload.extend_from_slice(&[0u8; 16]);
    payload.extend_from_slice(&[0xAAu8; 32]);
    payload.extend_from_slice(&0u32.to_be_bytes());
    payload.extend_from_slice(&0u32.to_be_bytes());
    payload.push(4);
    payload.push(0x03);
    payload.extend_from_slice(&4u16.to_be_bytes());
    payload.extend_from_slice(b"iPad");

    let bytes = encode(&Frame {
        frame_type: frame_type::HELLO,
        flags: 0,
        seq: 0,
        payload: payload.clone(),
    });
    assert_eq!(payload.len(), 68);
    assert_eq!(
        &bytes[..16],
        &[0x49, 0x4b, 0x01, 0x01, 0, 0, 0, 0, 0, 0, 0, 0x44, 0, 0, 0, 0]
    );
    let hello = Hello::decode(&payload).unwrap();
    assert_eq!(hello.name, "iPad");
    assert_eq!(hello.doc_id, [0xAA; 32]);
}
