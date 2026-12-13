/** Vessel PDF brand mark: the app icon as inline SVG, with an optional ink draw-on. */

import { useId, type JSX } from "react";

/** Stroke centre line, normalised to the 64-unit viewBox (mirrors scripts/gen-icons.py). */
const CONTROL = [
  [11.8, 46.4],
  [24.3, 57.6],
  [35.2, 16],
  [52.8, 20.8],
] as const;

const STROKE_RADIUS = 0.043 * 64;

function centre(t: number): [number, number] {
  const [p0, p1, p2, p3] = CONTROL;
  const u = 1 - t;
  return [
    u ** 3 * p0[0] + 3 * u ** 2 * t * p1[0] + 3 * u * t ** 2 * p2[0] + t ** 3 * p3[0],
    u ** 3 * p0[1] + 3 * u ** 2 * t * p1[1] + 3 * u * t ** 2 * p2[1] + t ** 3 * p3[1],
  ];
}

function radiusAt(t: number): number {
  return STROKE_RADIUS * (0.1 + 0.9 * Math.sin(Math.PI * t ** 0.9) ** 1.15);
}

/** Tapered ink body as a closed path, so the mark matches the raster icon. */
function inkPath(): string {
  const left: string[] = [];
  const right: string[] = [];
  const steps = 48;
  for (let index = 0; index <= steps; index += 1) {
    const t = index / steps;
    const [x, y] = centre(t);
    const [x2, y2] = centre(Math.min(1, t + 0.01));
    const [x1, y1] = centre(Math.max(0, t - 0.01));
    const dx = x2 - x1;
    const dy = y2 - y1;
    const length = Math.hypot(dx, dy) || 1;
    const nx = -dy / length;
    const ny = dx / length;
    const r = radiusAt(t);
    left.push(`${(x + nx * r).toFixed(2)} ${(y + ny * r).toFixed(2)}`);
    right.unshift(`${(x - nx * r).toFixed(2)} ${(y - ny * r).toFixed(2)}`);
  }
  return `M${left.join("L")}L${right.join("L")}Z`;
}

const INK_BODY = inkPath();
const INK_CENTRE = `M${CONTROL[0][0]} ${CONTROL[0][1]}C${CONTROL[1][0]} ${CONTROL[1][1]} ${CONTROL[2][0]} ${CONTROL[2][1]} ${CONTROL[3][0]} ${CONTROL[3][1]}`;

export interface BrandMarkProps {
  size?: number;
  /** Draw the ink stroke on mount (used on the connect screen). */
  animated?: boolean;
  className?: string;
}

export function BrandMark({ size = 20, animated = false, className }: BrandMarkProps): JSX.Element {
  const uid = useId().replace(/:/g, "");
  const classes = ["brand-mark-svg", animated ? "is-animated" : "", className ?? ""]
    .filter(Boolean)
    .join(" ");
  return (
    <svg
      className={classes}
      width={size}
      height={size}
      viewBox="0 0 64 64"
      role="img"
      aria-label="Vessel PDF"
      focusable="false"
    >
      <defs>
        <linearGradient id={`bg-${uid}`} x1="0" y1="0" x2="1" y2="1">
          <stop offset="0" stopColor="#0B132B" />
          <stop offset="1" stopColor="#1E40AF" />
        </linearGradient>
        <linearGradient id={`ink-${uid}`} x1="0" y1="1" x2="1" y2="0">
          <stop offset="0" stopColor="#2563EB" />
          <stop offset="1" stopColor="#60A5FA" />
        </linearGradient>
        <mask id={`reveal-${uid}`} maskUnits="userSpaceOnUse" x="0" y="0" width="64" height="64">
          <path
            className="brand-ink-reveal"
            d={INK_CENTRE}
            fill="none"
            stroke="#fff"
            strokeWidth={STROKE_RADIUS * 2.4}
            strokeLinecap="round"
            pathLength={1}
          />
        </mask>
      </defs>
      <rect width="64" height="64" rx="15" fill={`url(#bg-${uid})`} />
      <rect className="brand-sheet-back" x="14.3" y="10" width="28.2" height="36.5" rx="2.4" fill="#93C5FD" opacity="0.36" />
      <path
        className="brand-sheet"
        d="M18.2 13.8h21.1l7.4 7.4v27.6a2.3 2.3 0 0 1-2.3 2.3H18.2a2.3 2.3 0 0 1-2.3-2.3V16.1a2.3 2.3 0 0 1 2.3-2.3z"
        fill="#fff"
      />
      <path d="M39.3 13.8l7.4 7.4h-7.4z" fill="#C7D2FE" />
      <path
        d="M21.4 22.1h11.2M21.4 25.4h8.2"
        stroke="#CBD5E1"
        strokeWidth="1"
        strokeLinecap="round"
        fill="none"
      />
      <path
        className="brand-band"
        d="M21 38.7l21.4-5.7"
        stroke="#FFD400"
        strokeWidth="6.2"
        strokeLinecap="round"
        opacity="0.66"
        fill="none"
      />
      <path d={INK_BODY} fill={`url(#ink-${uid})`} mask={`url(#reveal-${uid})`} />
    </svg>
  );
}
