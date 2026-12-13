/**
 * Offline-first sync: y-indexeddb for durability, WebSocket for fan-out.
 *
 * The server is a single-writer CRDT replica. Local edits are applied to the
 * Y.Doc immediately (zero-latency ink) and streamed as `UPDATE` frames; on
 * reconnect the state-vector diff repairs anything missed while offline.
 */

import { IndexeddbPersistence } from "y-indexeddb";
import * as Y from "yjs";
import { uuidv7, type InkPoint } from "../model";
import * as frames from "./frames";
import { StrokeStore } from "./StrokeStore";
import { resolveWebSocketBase } from "../platform/base";

export type SyncStatus = "local" | "connecting" | "syncing" | "live" | "offline" | "readonly";

export interface Presence {
  clientId: string;
  name: string;
  page: number;
  tool: string;
  cursor: { x: number; y: number } | null;
  ts: number;
}

export interface DocEvent {
  epoch: number;
  kind: number;
  pageCount: number;
  pdfSize: number;
  inkRev: number;
  message: string;
}

export interface LiveStroke {
  strokeId: string;
  page: number;
  tool: number;
  width: number;
  color: number;
  points: InkPoint[];
  final: boolean;
  cancelled: boolean;
}

export interface SyncManagerOptions {
  serverUrl: string;
  docId: string;
  token: string;
  name?: string;
  onStatus?: (status: SyncStatus) => void;
  onPresence?: (peers: Presence[]) => void;
  onDocEvent?: (event: DocEvent) => void;
  onError?: (message: string) => void;
  onLiveStroke?: (live: LiveStroke) => void;
  /** Fired on every successful WELCOME, including reconnects. */
  onServerWelcome?: (info: { epoch: number; pageCount: number; inkRev: number }) => void;
}

function hexToBytes(hex: string): Uint8Array {
  const clean = hex.trim();
  if (clean.length % 2 !== 0) throw new Error("hex string must have even length");
  const out = new Uint8Array(clean.length / 2);
  for (let index = 0; index < out.length; index += 1) {
    const byte = Number.parseInt(clean.slice(index * 2, index * 2 + 2), 16);
    if (Number.isNaN(byte)) throw new Error("invalid hex string");
    out[index] = byte;
  }
  return out;
}

function randomBytes(length: number): Uint8Array {
  const out = new Uint8Array(length);
  crypto.getRandomValues(out);
  return out;
}

const MAX_LIVE_POINTS = 512;

/**
 * Live ink is a stateless preview that is resent on every frame; sending the
 * full growing point list is quadratic in bandwidth for long strokes. The
 * committed stroke always arrives through the CRDT, so a uniform sub-sample is
 * visually sufficient for the 2.5 s preview.
 */
function downsampleLive(points: readonly InkPoint[]): readonly InkPoint[] {
  if (points.length <= MAX_LIVE_POINTS) return points;
  const stride = points.length / MAX_LIVE_POINTS;
  const out: InkPoint[] = [];
  for (let index = 0; index < MAX_LIVE_POINTS - 1; index += 1) {
    const point = points[Math.floor(index * stride)];
    if (point) out.push(point);
  }
  const last = points[points.length - 1];
  if (last) out.push(last);
  return out;
}

export class SyncManager {
  readonly doc = new Y.Doc();

  readonly store: StrokeStore;

  readonly clientId: string;

  private readonly options: SyncManagerOptions;

  private readonly persistence: IndexeddbPersistence;

  private socket: WebSocket | null = null;

  private status: SyncStatus = "local";

  private seq = 0;

  private handshakeComplete = false;

  private reconnectAttempts = 0;

  private reconnectTimer: number | null = null;

  private destroyed = false;

  private outbox: Uint8Array[] = [];

  private peers = new Map<string, Presence>();

  private presence: Presence;

  private presenceSignature = "";

  private presenceTimer: number | null = null;

  private lastLiveSent = 0;

  private readonly docIdBytes: Uint8Array;

  private readonly clientIdBytes: Uint8Array;

  constructor(options: SyncManagerOptions) {
    this.options = options;
    this.clientIdBytes = randomBytes(16);
    this.clientId = Array.from(this.clientIdBytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
    this.docIdBytes = hexToBytes(options.docId);
    this.store = new StrokeStore(this.doc);
    this.persistence = new IndexeddbPersistence(`inklayer:${options.docId}`, this.doc);
    this.presence = {
      clientId: this.clientId,
      name: options.name ?? "device",
      page: 1,
      tool: "pen",
      cursor: null,
      ts: Date.now(),
    };

    this.doc.on("update", this.onDocUpdate);
  }

  get currentStatus(): SyncStatus {
    return this.status;
  }

  get peerList(): Presence[] {
    return [...this.peers.values()];
  }

  async connect(): Promise<void> {
    if (this.destroyed || this.socket) return;
    this.setStatus("connecting");
    await this.persistence.whenSynced.catch(() => undefined);
    if (this.destroyed) return;
    const url = `${resolveWebSocketBase(this.options.serverUrl)}/api/v1/docs/${this.options.docId}/ws?token=${encodeURIComponent(this.options.token)}`;
    const socket = new WebSocket(url, "inklayer.v1");
    socket.binaryType = "arraybuffer";
    this.socket = socket;

    socket.onopen = () => {
      this.seq = 0;
      this.handshakeComplete = false;
      const hello = frames.encodeHello({
        docId: this.docIdBytes,
        clientId: this.clientIdBytes,
        stateVector: Y.encodeStateVector(this.doc),
        name: this.options.name ?? "device",
        caps: 0b0111,
      });
      socket.send(frames.encodeFrame(frames.FrameType.HELLO, hello, 0));
    };

    socket.onmessage = (event) => {
      if (event.data instanceof ArrayBuffer) {
        this.handleFrame(event.data);
      }
    };

    socket.onerror = () => {
      this.options.onError?.("WebSocket error");
    };

    socket.onclose = () => {
      this.socket = null;
      this.handshakeComplete = false;
      if (this.destroyed) return;
      this.setStatus("offline");
      this.scheduleReconnect();
    };
  }

  private scheduleReconnect(): void {
    if (this.destroyed || this.reconnectTimer !== null) return;
    const attempt = this.reconnectAttempts;
    this.reconnectAttempts = Math.min(attempt + 1, 6);
    const base = Math.min(8000, 250 * 2 ** attempt);
    const jitter = base * (0.8 + Math.random() * 0.4);
    this.reconnectTimer = window.setTimeout(() => {
      this.reconnectTimer = null;
      void this.connect();
    }, jitter);
  }

  private handleFrame(buffer: ArrayBuffer): void {
    let frame: frames.DecodedFrame;
    try {
      frame = frames.decodeFrame(buffer);
    } catch (error) {
      this.options.onError?.(error instanceof Error ? error.message : "bad frame");
      return;
    }

    switch (frame.type) {
      case frames.FrameType.WELCOME: {
        const welcome = frames.decodeWelcome(frame.payload);
        this.reconnectAttempts = 0;
        this.handshakeComplete = true;
        this.setStatus("syncing");
        // A reconnect may follow an external file change (or a restored
        // server). Tell the viewer so stale immutable tile URLs are dropped.
        this.options.onServerWelcome?.({
          epoch: welcome.epoch,
          pageCount: welcome.pageCount,
          inkRev: welcome.inkRev,
        });
        // Send everything the server is missing relative to its vector.
        const diff = Y.encodeStateAsUpdate(this.doc, welcome.stateVector);
        this.send(frames.FrameType.SYNC_STEP2, frames.blobPayload(diff));
        for (const queued of this.outbox) {
          this.send(frames.FrameType.UPDATE, queued);
        }
        this.outbox = [];
        this.setStatus("live");
        this.sendPresence(true);
        break;
      }
      case frames.FrameType.SYNC_STEP2: {
        try {
          const update = frames.parseBlobPayload(frame.payload);
          if (update.byteLength > 0) {
            Y.applyUpdate(this.doc, update, "remote");
          }
        } catch (error) {
          this.options.onError?.(error instanceof Error ? error.message : "bad sync payload");
        }
        break;
      }
      case frames.FrameType.UPDATE: {
        try {
          Y.applyUpdate(this.doc, frame.payload, "remote");
        } catch (error) {
          this.options.onError?.(error instanceof Error ? error.message : "bad update");
        }
        break;
      }
      case frames.FrameType.ACK: {
        const ack = frames.decodeAck(frame.payload);
        if (ack.status === 2) {
          this.options.onError?.(ack.message || "update rejected");
        }
        break;
      }
      case frames.FrameType.AWARENESS: {
        this.handlePresence(frame.payload);
        break;
      }
      case frames.FrameType.INK_LIVE: {
        const live = this.decodeLive(frame.payload);
        if (live) this.options.onLiveStroke?.(live);
        break;
      }
      case frames.FrameType.DOC_EVENT: {
        this.options.onDocEvent?.(frames.decodeDocEvent(frame.payload));
        break;
      }
      case frames.FrameType.PING: {
        this.send(frames.FrameType.PONG, frame.payload);
        break;
      }
      case frames.FrameType.ERROR: {
        const error = frames.decodeError(frame.payload);
        this.options.onError?.(`${error.code}: ${error.message}`);
        if (error.code === 1002) {
          this.socket?.close();
        }
        break;
      }
      default:
        break;
    }
  }

  private decodeLive(payload: Uint8Array): LiveStroke | null {
    try {
      const view = new DataView(payload.buffer, payload.byteOffset, payload.byteLength);
      if (payload.byteLength < 28) return null;
      const strokeId = Array.from(payload.subarray(0, 16), (byte) =>
        byte.toString(16).padStart(2, "0"),
      ).join("");
      const page = view.getUint16(16, false);
      const count = view.getUint16(18, false);
      const tool = payload[20] ?? 0;
      const flags = payload[21] ?? 0;
      const width = view.getUint16(22, false) / 1000;
      const color = view.getUint32(24, false);
      if (payload.byteLength < 28 + count * 12) return null;
      const points: InkPoint[] = [];
      for (let index = 0; index < count; index += 1) {
        const offset = 28 + index * 12;
        points.push({
          x: view.getFloat32(offset, true),
          y: view.getFloat32(offset + 4, true),
          pressure: view.getUint16(offset + 8, true) / 65535,
          t: view.getUint16(offset + 10, true),
        });
      }
      return {
        strokeId,
        page,
        tool,
        width,
        color,
        points,
        final: (flags & 1) !== 0,
        cancelled: (flags & 2) !== 0,
      };
    } catch {
      return null;
    }
  }

  private handlePresence(payload: Uint8Array): void {
    try {
      const text = new TextDecoder().decode(payload);
      const parsed: unknown = JSON.parse(text);
      if (typeof parsed !== "object" || parsed === null) return;
      const record = parsed as Record<string, unknown>;
      if (typeof record["clientId"] !== "string") return;
      const presence: Presence = {
        clientId: record["clientId"],
        name: typeof record["name"] === "string" ? record["name"] : "peer",
        page: typeof record["page"] === "number" ? record["page"] : 1,
        tool: typeof record["tool"] === "string" ? record["tool"] : "pen",
        cursor:
          typeof record["cursor"] === "object" && record["cursor"] !== null
            ? (record["cursor"] as { x: number; y: number })
            : null,
        ts: Date.now(),
      };
      if (presence.clientId === this.clientId) return;
      this.peers.set(presence.clientId, presence);
      this.options.onPresence?.(this.peerList);
    } catch {
      // Ignore malformed presence updates.
    }
  }

  private onDocUpdate = (update: Uint8Array, origin: unknown): void => {
    if (origin === "remote") return;
    if (this.handshakeComplete && this.socket?.readyState === WebSocket.OPEN) {
      this.send(frames.FrameType.UPDATE, update);
    } else {
      this.outbox.push(update);
      // Keep offline memory bounded: CRDT updates merge, so a long offline
      // session collapses into one pending update instead of thousands.
      if (this.outbox.length > 64) {
        this.outbox = [Y.mergeUpdates(this.outbox)];
      }
    }
  };

  sendLiveStroke(input: {
    strokeId: string;
    page: number;
    tool: number;
    width: number;
    color: number;
    points: readonly InkPoint[];
    final: boolean;
    cancelled?: boolean;
  }): void {
    if (input.points.length === 0 || input.points.length > 16384) return;
    const points = downsampleLive(input.points);
    const now = performance.now();
    if (!input.final && now - this.lastLiveSent < 33) return;
    this.lastLiveSent = now;
    const strokeId = hexToBytes(input.strokeId.replace(/-/g, "").padEnd(32, "0").slice(0, 32));
    let payload: Uint8Array;
    try {
      payload = frames.encodeInkLive({
        strokeId,
        page: input.page,
        tool: input.tool,
        width: input.width,
        color: input.color,
        points,
        final: input.final,
        cancelled: input.cancelled ?? false,
      });
    } catch {
      return;
    }
    this.send(frames.FrameType.INK_LIVE, payload);
  }

  setPresence(patch: Partial<Omit<Presence, "clientId" | "ts">>): void {
    this.presence = { ...this.presence, ...patch, ts: Date.now() };
    const signature = JSON.stringify([
      this.presence.page,
      this.presence.tool,
      this.presence.cursor?.x.toFixed(1),
      this.presence.cursor?.y.toFixed(1),
    ]);
    if (signature === this.presenceSignature) return;
    this.presenceSignature = signature;
    if (this.presenceTimer !== null) return;
    this.presenceTimer = window.setTimeout(() => {
      this.presenceTimer = null;
      this.sendPresence(false);
    }, 50);
  }

  private sendPresence(force: boolean): void {
    if (!this.handshakeComplete) return;
    if (!force && this.socket?.readyState !== WebSocket.OPEN) return;
    const payload = new TextEncoder().encode(JSON.stringify(this.presence));
    this.send(frames.FrameType.AWARENESS, payload);
  }

  private send(type: number, payload: Uint8Array): void {
    if (!this.socket || this.socket.readyState !== WebSocket.OPEN) return;
    this.socket.send(frames.encodeFrame(type, payload, this.seq));
    this.seq = (this.seq + 1) >>> 0;
  }

  private setStatus(status: SyncStatus): void {
    if (this.status === status) return;
    this.status = status;
    this.options.onStatus?.(status);
  }

  async destroy(): Promise<void> {
    this.destroyed = true;
    if (this.reconnectTimer !== null) {
      window.clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.presenceTimer !== null) {
      window.clearTimeout(this.presenceTimer);
      this.presenceTimer = null;
    }
    this.doc.off("update", this.onDocUpdate);
    this.socket?.close();
    this.socket = null;
    await this.persistence.destroy().catch(() => undefined);
    this.doc.destroy();
  }
}

/** Convenience for UI: stable per-browser display name. */
export function defaultDeviceName(): string {
  const key = "inklayer:device-name";
  const existing = localStorage.getItem(key);
  if (existing) return existing;
  const name = `device-${uuidv7().slice(-4)}`;
  localStorage.setItem(key, name);
  return name;
}
