// AUTO-GENERATED FILE — DO NOT EDIT BY HAND.
// Source:    contracts/protocol.json
// Generator: scripts/gen-protocol.mjs
// Verify:    node scripts/contracts-check.mjs
//
// This module is the TypeScript projection of the Vessel PDF wire/CRDT contract.
// Import constants from here; never duplicate numeric literals in feature code.

export const PROTOCOL = {
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "meta": {
    "name": "inklayer",
    "wireProtocol": "inklayer.v1",
    "wireVersion": 1,
    "crdtSchemaVersion": 1,
    "appearanceSchema": "inklayer_v1",
    "generatedNotice": "Machine-readable mirror of ARCHITECTURE.md. Edit here first, then run node scripts/gen-protocol.mjs && node scripts/contracts-check.mjs."
  },
  "wire": {
    "magic": [
      73,
      75
    ],
    "headerSize": 16,
    "byteOrder": "big-endian",
    "maxPayloadBytes": 8388608,
    "subprotocol": "inklayer.v1",
    "headerLayout": {
      "magic0": {
        "offset": 0,
        "size": 1
      },
      "magic1": {
        "offset": 1,
        "size": 1
      },
      "version": {
        "offset": 2,
        "size": 1
      },
      "frameType": {
        "offset": 3,
        "size": 1
      },
      "flags": {
        "offset": 4,
        "size": 2
      },
      "reserved": {
        "offset": 6,
        "size": 2
      },
      "payloadLen": {
        "offset": 8,
        "size": 4
      },
      "seq": {
        "offset": 12,
        "size": 4
      }
    },
    "frameTypes": {
      "HELLO": 1,
      "WELCOME": 2,
      "SYNC_STEP1": 3,
      "SYNC_STEP2": 4,
      "UPDATE": 5,
      "AWARENESS": 6,
      "INK_LIVE": 7,
      "ACK": 8,
      "DOC_EVENT": 9,
      "PING": 10,
      "PONG": 11,
      "ERROR": 12,
      "FLUSH_HINT": 13
    },
    "flags": {
      "ZSTD": 1,
      "ACK_REQUIRED": 2,
      "FULL_RESYNC": 4,
      "EPOCH_SENSITIVE": 8
    },
    "docEventKinds": {
      "EXTERNAL_MODIFIED": 0,
      "ANNOTS_RESTORED": 1,
      "GEOMETRY_CHANGED": 2,
      "FILE_MISSING": 3,
      "FILE_REACQUIRED": 4,
      "BAKE_COMPLETED": 5,
      "ENCRYPTED_QUARANTINED": 6,
      "REPLICA_DETECTED": 7,
      "COMPACTED": 8,
      "UPDATE_AVAILABLE": 9
    },
    "errorCodes": {
      "E_PROTO": 1000,
      "E_DOC_NOT_FOUND": 1001,
      "E_EPOCH_STALE": 1002,
      "E_PAYLOAD_TOO_LARGE": 1003,
      "E_DECODE": 1004,
      "E_DOC_LOCKED": 1005,
      "E_ENCRYPTED": 1006,
      "E_RATE_LIMITED": 1007,
      "E_QUARANTINED": 1008,
      "E_INTERNAL": 1999
    },
    "closeCodes": {
      "UNAUTHORIZED": 4401,
      "DOC_NOT_FOUND": 4404,
      "EPOCH_CONFLICT": 4409,
      "RATE_LIMITED": 4429,
      "SERVER_OVERLOAD": 1013
    },
    "deviceKinds": {
      "web": 0,
      "windows": 1,
      "macos": 2,
      "linux": 3,
      "ios": 4,
      "android": 5
    },
    "capabilities": {
      "zstd": 1,
      "liveInk": 2,
      "cropLink": 4,
      "experimental": 8
    }
  },
  "crdt": {
    "schemaVersion": 1,
    "maps": {
      "meta": "meta",
      "pages": "pages",
      "strokes": "strokes",
      "texts": "texts",
      "tombstones": "tombstones",
      "presence": "presence"
    },
    "strokeFields": [
      "page",
      "tool",
      "color",
      "width",
      "points",
      "bbox",
      "created",
      "author"
    ],
    "tools": [
      "pen",
      "highlighter",
      "marker"
    ],
    "pointEncoding": {
      "name": "f32x2_u16x2_le_v1",
      "bytesPerPoint": 12,
      "layout": [
        "x:f32le",
        "y:f32le",
        "pressure:u16le",
        "t_ms:u16le"
      ],
      "coordinateSpace": "canonical-pdf-user-space",
      "quantumPt": 0.001
    },
    "strokeIdFormat": "uuidv7",
    "tombstoneGcDays": 7,
    "snapshotEveryUpdates": 100,
    "textFields": [
      "page",
      "x",
      "y",
      "width",
      "font",
      "color",
      "text",
      "created",
      "author",
      "rot"
    ]
  },
  "geometry": {
    "rotations": [
      0,
      90,
      180,
      270
    ],
    "matrices": {
      "0": {
        "abcd": [
          1,
          0,
          0,
          1
        ],
        "ef": [
          "0",
          "0"
        ]
      },
      "90": {
        "abcd": [
          0,
          -1,
          1,
          0
        ],
        "ef": [
          "0",
          "W"
        ]
      },
      "180": {
        "abcd": [
          -1,
          0,
          0,
          -1
        ],
        "ef": [
          "W",
          "H"
        ]
      },
      "270": {
        "abcd": [
          0,
          1,
          -1,
          0
        ],
        "ef": [
          "H",
          "0"
        ]
      }
    },
    "matrixNote": "PDF cm matrix [a b c d e f]: x' = a*x + c*y + e, y' = b*x + d*y + f. W/H are CropBox width/height and are substituted at runtime; the ef entries above are symbolic.",
    "bboxPaddingPt": 1,
    "annotationRectPaddingPt": 1,
    "inkGeom": {
      "version": "INK_GEOM_V2",
      "thinning": 0.8,
      "smoothing": 0.5,
      "streamline": 0.5,
      "simplifyTolerancePt": 0.15,
      "maxVerticesPerAnnotation": 192
    }
  },
  "bake": {
    "softDebounceMs": 3000,
    "hardCapMs": 10000,
    "parseCacheThresholdBytes": 67108864,
    "compactionMinGrowthBytes": 8388608,
    "compactionGrowthRatio": 0.25,
    "idleBeforeCompactMs": 60000,
    "maxRetryBackoffMs": 5000
  },
  "tiles": {
    "tilePx": 512,
    "zMin": 0,
    "zMax": 10,
    "scaleBase": 0.5,
    "webpQuality": 82,
    "cacheCapacityBytes": 536870912
  },
  "crop": {
    "defaultScale": 2,
    "maxScale": 6,
    "defaultPadRatio": 0.04,
    "maxPadPt": 24,
    "maxOutputPx": 4096,
    "defaultFormat": "png",
    "defaultBackground": "transparent",
    "waitForBakeMs": 2000
  },
  "identity": {
    "docIdHexLength": 64,
    "hash": "blake3",
    "headBytes": 65536,
    "tailBytes": 65536,
    "infoKey": "InkLayerDocId",
    "nmPrefix": "inklayer_v1_",
    "infoRevKey": "InkLayerRev",
    "infoSchemaKey": "InkLayerSchema"
  },
  "limits": {
    "maxPointsPerStroke": 16384,
    "maxStrokesPerUpdate": 1024,
    "maxLiveInkPoints": 4096,
    "maxStateVectorBytes": 1048576,
    "maxFileBytes": 2147483648,
    "maxActiveDocs": 256,
    "maxFramesPerSecond": 4096,
    "maxRenderConcurrencyPerIp": 8,
    "maxStrokesQuery": 5000,
    "maxDocsPageSize": 200
  },
  "deeplink": {
    "scheme": "vesselpdf",
    "host": "open",
    "highlightMs": 1800,
    "paddingRatio": 0.15,
    "webRoute": "/open",
    "legacyScheme": "inklayer"
  },
  "api": {
    "basePath": "/api/v1",
    "wsPathTemplate": "/api/v1/docs/{doc_id}/ws",
    "tilePathTemplate": "/api/v1/docs/{doc_id}/pages/{page}/tile",
    "cropPathTemplate": "/api/v1/docs/{doc_id}/crop",
    "strokesPathTemplate": "/api/v1/docs/{doc_id}/strokes",
    "manifestPathTemplate": "/api/v1/docs/{doc_id}/manifest",
    "flushPathTemplate": "/api/v1/docs/{doc_id}/flush",
    "reindexPathTemplate": "/api/v1/docs/{doc_id}/reindex"
  }
} as const;

export const META = PROTOCOL.meta;
export const WIRE = PROTOCOL.wire;
export const CRDT = PROTOCOL.crdt;
export const GEOMETRY = PROTOCOL.geometry;
export const BAKE = PROTOCOL.bake;
export const TILES = PROTOCOL.tiles;
export const CROP = PROTOCOL.crop;
export const IDENTITY = PROTOCOL.identity;
export const LIMITS = PROTOCOL.limits;
export const DEEPLINK = PROTOCOL.deeplink;
export const API = PROTOCOL.api;

export const FRAME_TYPES = PROTOCOL.wire.frameTypes;
export const FLAGS = PROTOCOL.wire.flags;
export const DOC_EVENT_KINDS = PROTOCOL.wire.docEventKinds;
export const ERROR_CODES = PROTOCOL.wire.errorCodes;
export const CLOSE_CODES = PROTOCOL.wire.closeCodes;
export const DEVICE_KINDS = PROTOCOL.wire.deviceKinds;
export const CAPABILITIES = PROTOCOL.wire.capabilities;
export const FRAME_HEADER = PROTOCOL.wire.headerLayout;
export const FRAME_HEADER_SIZE = PROTOCOL.wire.headerSize;
export const MAX_PAYLOAD_BYTES = PROTOCOL.wire.maxPayloadBytes;
export const MAGIC = PROTOCOL.wire.magic;
export const SUBPROTOCOL = PROTOCOL.wire.subprotocol;

export const FRAME_TYPE_NAMES = {
  1: "HELLO",
  2: "WELCOME",
  3: "SYNC_STEP1",
  4: "SYNC_STEP2",
  5: "UPDATE",
  6: "AWARENESS",
  7: "INK_LIVE",
  8: "ACK",
  9: "DOC_EVENT",
  10: "PING",
  11: "PONG",
  12: "ERROR",
  13: "FLUSH_HINT",
} as const;

export const ERROR_CODE_NAMES = {
  1000: "E_PROTO",
  1001: "E_DOC_NOT_FOUND",
  1002: "E_EPOCH_STALE",
  1003: "E_PAYLOAD_TOO_LARGE",
  1004: "E_DECODE",
  1005: "E_DOC_LOCKED",
  1006: "E_ENCRYPTED",
  1007: "E_RATE_LIMITED",
  1008: "E_QUARANTINED",
  1999: "E_INTERNAL",
} as const;

export type FrameTypeName = keyof typeof FRAME_TYPES;
export type FrameTypeValue = (typeof FRAME_TYPES)[FrameTypeName];
export type ErrorCodeName = keyof typeof ERROR_CODES;
export type ErrorCodeValue = (typeof ERROR_CODES)[ErrorCodeName];
export type DocEventKindName = keyof typeof DOC_EVENT_KINDS;
export type DocEventKindValue = (typeof DOC_EVENT_KINDS)[DocEventKindName];
export type StrokeTool = (typeof CRDT.tools)[number];
export type Rotation = (typeof GEOMETRY.rotations)[number];
export type DeviceKindName = keyof typeof DEVICE_KINDS;
export type CapabilityName = keyof typeof CAPABILITIES;
