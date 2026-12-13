//! WebSocket session: `inklayer.v1` handshake, CRDT updates, awareness and the
//! server-side downward event stream.

use crate::state::AppState;
pub mod frame;
pub mod protocol;

use self::frame::frame_type;
use self::frame::{decode as decode_frame, encode as encode_frame, Frame};
use self::protocol::{Ack, DocEvent, Hello, Welcome};
use crate::sync_hub::ServerFrame;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Path, State};
use axum::response::Response;
use bytes::Bytes;
use futures_util::{SinkExt, StreamExt};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::broadcast::error::RecvError;
use tokio::time::{interval, timeout, MissedTickBehavior};

pub async fn handler(
    State(state): State<Arc<AppState>>,
    Path(doc_id): Path<String>,
    ws: WebSocketUpgrade,
) -> Response {
    ws.protocols(["inklayer.v1"])
        .on_upgrade(move |socket| session(state, doc_id, socket))
}

async fn session(state: Arc<AppState>, doc_id: String, socket: WebSocket) {
    let slot = match state.hub.open_doc(&doc_id).await {
        Ok(slot) => slot,
        Err(error) => {
            tracing::warn!(%doc_id, %error, "ws open failed");
            let (mut sender, _receiver) = socket.split();
            let payload = protocol::encode_error(
                protocol::error_code::E_DOC_NOT_FOUND,
                0,
                &error.to_string(),
            );
            let _ = send_raw(&mut sender, frame_type::ERROR, 0, 0, payload).await;
            let _ = sender.send(Message::Close(None)).await;
            return;
        }
    };

    let (mut sender, mut receiver) = socket.split();

    // ---- HELLO must arrive within 5 s -------------------------------------
    let hello = match timeout(Duration::from_secs(5), receiver.next()).await {
        Ok(Some(Ok(Message::Binary(bytes)))) => match decode_frame(&bytes)
            .and_then(|frame| {
                if frame.frame_type != frame_type::HELLO {
                    return Err(frame::FrameError::BadMagic);
                }
                Ok(frame)
            })
            .map_err(|error| error.to_string())
            .and_then(|frame| Hello::decode(&frame.payload).map_err(|error| error.to_string()))
        {
            Ok(hello) => hello,
            Err(error) => {
                tracing::debug!(%doc_id, %error, "bad hello");
                let _ = send_error(&mut sender, protocol::error_code::E_DECODE, 0, &error).await;
                let _ = sender.send(Message::Close(None)).await;
                return;
            }
        },
        _ => {
            let _ = send_error(
                &mut sender,
                protocol::error_code::E_PROTO,
                0,
                "expected HELLO binary frame",
            )
            .await;
            let _ = sender.send(Message::Close(None)).await;
            return;
        }
    };

    if hello.doc_id_hex() != doc_id {
        let _ = send_error(
            &mut sender,
            protocol::error_code::E_PROTO,
            0,
            "HELLO doc_id does not match path",
        )
        .await;
        let _ = sender.send(Message::Close(None)).await;
        return;
    }

    tracing::info!(%doc_id, client = %hello.name, "ws hello");
    if let Err(error) = handshake(&slot, &mut sender, &hello).await {
        tracing::warn!(%doc_id, %error, "handshake failed");
        let _ = send_error(&mut sender, protocol::error_code::E_DECODE, 0, &error).await;
        let _ = sender.send(Message::Close(None)).await;
        return;
    }

    let mut server_seq: u32 = 1;
    let epoch = slot.meta.read().await.epoch;
    let mut versions = Vec::new();
    if let Some(version) = crate::api::releases::latest_version_for(&state.config, "desktop").await
    {
        versions.push(version);
    }
    if let Some(version) = crate::api::releases::latest_version_for(&state.config, "flutter").await
    {
        if !versions.iter().any(|existing| existing == &version) {
            versions.push(version);
        }
    }
    for version in versions {
        let event = DocEvent {
            epoch,
            kind: protocol::doc_event::UPDATE_AVAILABLE,
            page_count: 0,
            pdf_size: 0,
            ink_rev: 0,
            message: version,
        };
        let _ = send_frame(
            &mut sender,
            frame_type::DOC_EVENT,
            0,
            &mut server_seq,
            event.encode(),
        )
        .await;
    }

    let mut rx = slot.subscribe();
    let mut ticker = interval(Duration::from_secs(20));
    ticker.set_missed_tick_behavior(MissedTickBehavior::Skip);

    loop {
        tokio::select! {
            incoming = receiver.next() => {
                match incoming {
                    Some(Ok(Message::Binary(bytes))) => {
                        let decoded = match decode_frame(&bytes) {
                            Ok(frame) => frame,
                            Err(error) => {
                                let _ = send_error(&mut sender, protocol::error_code::E_DECODE, 0, &error.to_string()).await;
                                break;
                            }
                        };
                        match decoded.frame_type {
                            frame_type::UPDATE => {
                                tracing::debug!(%doc_id, bytes = decoded.payload.len(), "ws update");
                                match slot.apply_update(&decoded.payload).await {
                                    Ok(()) => {
                                        state.hub.trigger_bake(&doc_id);
                                        let ack = Ack {
                                            acked_seq: decoded.seq,
                                            server_seq,
                                            epoch: slot.meta.read().await.epoch,
                                            status: 0,
                                            message: String::new(),
                                        };
                                        let _ = send_frame(&mut sender, frame_type::ACK, 0, &mut server_seq, ack.encode()).await;
                                    }
                                    Err(error) => {
                                        let _ = send_error(&mut sender, protocol::error_code::E_DECODE, decoded.seq, &error).await;
                                    }
                                }
                            }
                            frame_type::SYNC_STEP2 => {
                                tracing::debug!(%doc_id, bytes = decoded.payload.len(), "ws sync_step2");
                                match protocol::decode_sync_payload(&decoded.payload) {
                                    Ok(update) => {
                                        if let Err(error) = slot.apply_update(&update).await {
                                            let _ = send_error(&mut sender, protocol::error_code::E_DECODE, decoded.seq, &error).await;
                                        } else {
                                            state.hub.trigger_bake(&doc_id);
                                        }
                                    }
                                    Err(error) => {
                                        let _ = send_error(&mut sender, protocol::error_code::E_DECODE, decoded.seq, &error.to_string()).await;
                                    }
                                }
                            }
                            frame_type::SYNC_STEP1 => {
                                match protocol::decode_sync_payload(&decoded.payload) {
                                    Ok(vector) => {
                                        match slot.delta_since(&vector).await {
                                            Ok(update) => {
                                                let payload = protocol::encode_blob_payload(&update);
                                                let _ = send_frame(&mut sender, frame_type::SYNC_STEP2, 0, &mut server_seq, payload).await;
                                            }
                                            Err(error) => {
                                                let _ = send_error(&mut sender, protocol::error_code::E_DECODE, decoded.seq, &error).await;
                                            }
                                        }
                                    }
                                    Err(error) => {
                                        let _ = send_error(&mut sender, protocol::error_code::E_DECODE, decoded.seq, &error.to_string()).await;
                                    }
                                }
                            }
                            frame_type::AWARENESS => {
                                let _ = slot.broadcast(ServerFrame::Awareness(decoded.payload)).await;
                            }
                            frame_type::INK_LIVE => {
                                if protocol::validate_ink_live(&decoded.payload).is_ok() {
                                    let _ = slot.broadcast(ServerFrame::InkLive(decoded.payload)).await;
                                }
                            }
                            frame_type::PING => {
                                let _ = send_frame(&mut sender, frame_type::PONG, 0, &mut server_seq, decoded.payload).await;
                            }
                            frame_type::PONG => {}
                            frame_type::FLUSH_HINT => {
                                state.hub.trigger_bake(&doc_id);
                            }
                            frame_type::HELLO => {
                                let _ = send_error(&mut sender, protocol::error_code::E_PROTO, decoded.seq, "duplicate HELLO").await;
                            }
                            _ => {}
                        }
                    }
                    Some(Ok(Message::Ping(payload))) => {
                        let _ = sender.send(Message::Pong(payload)).await;
                    }
                    Some(Ok(Message::Close(_))) | None => break,
                    Some(Err(error)) => {
                        tracing::debug!(%doc_id, %error, "ws receive error");
                        break;
                    }
                    _ => {}
                }
            }
            broadcast = rx.recv() => {
                match broadcast {
                    Ok(ServerFrame::Update(update)) => {
                        let _ = send_frame(&mut sender, frame_type::UPDATE, 0, &mut server_seq, update).await;
                    }
                    Ok(ServerFrame::Awareness(update)) => {
                        let _ = send_frame(&mut sender, frame_type::AWARENESS, 0, &mut server_seq, update).await;
                    }
                    Ok(ServerFrame::InkLive(payload)) => {
                        let _ = send_frame(&mut sender, frame_type::INK_LIVE, 0, &mut server_seq, payload).await;
                    }
                    Ok(ServerFrame::DocEvent { epoch, kind, page_count, pdf_size, ink_rev, message }) => {
                        let event = DocEvent { epoch, kind, page_count, pdf_size, ink_rev, message };
                        let _ = send_frame(&mut sender, frame_type::DOC_EVENT, 0, &mut server_seq, event.encode()).await;
                    }
                    Err(RecvError::Lagged(skipped)) => {
                        tracing::warn!(%doc_id, skipped, "client outbox lagged; forcing resync");
                        let _ = send_error(&mut sender, protocol::error_code::E_EPOCH_STALE, 0, "outbox lagged; reconnect to resync").await;
                        break;
                    }
                    Err(RecvError::Closed) => break,
                }
            }
            _ = ticker.tick() => {
                let mut payload = Vec::with_capacity(8);
                payload.extend_from_slice(&crate::pdf::appearance::now_ms().to_be_bytes());
                let _ = send_frame(&mut sender, frame_type::PING, 0, &mut server_seq, payload).await;
            }
        }
    }

    let _ = sender.send(Message::Close(None)).await;
}

async fn handshake(
    slot: &Arc<crate::sync_hub::DocSlot>,
    sender: &mut futures_util::stream::SplitSink<WebSocket, Message>,
    hello: &Hello,
) -> Result<(), String> {
    let meta = slot.meta.read().await.clone();
    let server_vector = slot.state_vector().await;
    let delta = slot.delta_since(&hello.state_vector).await?;
    let sync_mode = if delta.is_empty() { 3 } else { 1 };
    let welcome = Welcome {
        epoch: meta.epoch,
        server_seq: 0,
        server_time_ms: crate::pdf::appearance::now_ms() as u64,
        page_count: meta.page_count,
        sync_mode,
        caps: 0b0110, // live ink + crop links
        ink_rev: meta.ink_rev,
        pdf_size: meta.pdf_size,
        state_vector: server_vector,
        server_version: format!("inklayer-server/{}", env!("CARGO_PKG_VERSION")),
    };
    sender
        .send(Message::Binary(Bytes::from(encode_frame(&Frame {
            frame_type: frame_type::WELCOME,
            flags: 0,
            seq: 0,
            payload: welcome.encode(),
        }))))
        .await
        .map_err(|error| error.to_string())?;
    if !delta.is_empty() {
        sender
            .send(Message::Binary(Bytes::from(encode_frame(&Frame {
                frame_type: frame_type::SYNC_STEP2,
                flags: 0,
                seq: 0,
                payload: protocol::encode_blob_payload(&delta),
            }))))
            .await
            .map_err(|error| error.to_string())?;
    }
    Ok(())
}

async fn send_frame(
    sender: &mut futures_util::stream::SplitSink<WebSocket, Message>,
    frame_type: u8,
    flags: u16,
    seq: &mut u32,
    payload: Vec<u8>,
) -> Result<(), ()> {
    let frame = Frame {
        frame_type,
        flags,
        seq: *seq,
        payload,
    };
    *seq = seq.wrapping_add(1);
    sender
        .send(Message::Binary(Bytes::from(encode_frame(&frame))))
        .await
        .map_err(|_| ())
}

async fn send_raw(
    sender: &mut futures_util::stream::SplitSink<WebSocket, Message>,
    frame_type: u8,
    flags: u16,
    seq: u32,
    payload: Vec<u8>,
) -> Result<(), ()> {
    let frame = Frame {
        frame_type,
        flags,
        seq,
        payload,
    };
    sender
        .send(Message::Binary(Bytes::from(encode_frame(&frame))))
        .await
        .map_err(|_| ())
}

async fn send_error(
    sender: &mut futures_util::stream::SplitSink<WebSocket, Message>,
    code: u16,
    ref_seq: u32,
    message: &str,
) -> Result<(), ()> {
    send_raw(
        sender,
        frame_type::ERROR,
        0,
        ref_seq,
        protocol::encode_error(code, ref_seq, message),
    )
    .await
}
