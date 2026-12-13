import { describe, expect, it } from "vitest";
import { parseDeepLink } from "../deeplink/DeepLinkRouter";
import { computeFocusViewport } from "../deeplink/ViewportFocusAnimator";
import { CoordTransformer } from "../engine/coord/CoordTransformer";

const DOC = "a".repeat(64);
const STROKE = "0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b7c";

describe("deep links", () => {
  it("parses the native scheme", () => {
    const link = parseDeepLink(
      `vesselpdf://open?doc=${DOC}&page=3&rect=10,20,30,40&strokes=${STROKE}`,
    );
    expect(link).not.toBeNull();
    expect(link?.doc).toBe(DOC);
    expect(link?.page).toBe(3);
    expect(link?.rect).toEqual([10, 20, 30, 40]);
    expect(link?.strokes).toEqual([STROKE]);
  });

  it("parses the web fallback route", () => {
    const link = parseDeepLink(`https://app.example.com/open?doc=${DOC}&page=2`);
    expect(link?.page).toBe(2);
    expect(link?.rect).toBeNull();
  });

  it("accepts the Android WebView path form", () => {
    const link = parseDeepLink(`vesselpdf://open?doc=${DOC}&page=4`);
    expect(link?.page).toBe(4);
    const bare = parseDeepLink(`inklayer:open?doc=${DOC}&page=5`);
    expect(bare?.page).toBe(5);
  });

  it("rejects malformed doc ids and rects", () => {
    expect(parseDeepLink("inklayer://open?doc=nope&page=1")).toBeNull();
    const link = parseDeepLink(`vesselpdf://open?doc=${DOC}&page=1&rect=1,2,-3,4`);
    expect(link?.rect).toBeNull();
  });
});

describe("focus viewport", () => {
  it("centers the target rect and leaves 15% margin", () => {
    const transformer = new CoordTransformer(
      { index: 1, crop: [0, 0, 600, 800], rotation: 0 },
      { scale: 1, panX: 0, panY: 0 },
    );
    const rect: [number, number, number, number] = [100, 200, 200, 100];
    const viewport = computeFocusViewport(transformer, rect, {
      viewportWidth: 1000,
      viewportHeight: 800,
    });
    const check = new CoordTransformer(
      { index: 1, crop: [0, 0, 600, 800], rotation: 0 },
      viewport,
    );
    const screen = check.canonicalRectToScreen(rect);
    const centerX = screen.x + screen.width / 2;
    const centerY = screen.y + screen.height / 2;
    expect(centerX).toBeCloseTo(500, 3);
    expect(centerY).toBeCloseTo(400, 3);
    // 1000 / (200 * 1.15) = 4.347..., 800 / (100 * 1.15) = 6.956...
    expect(viewport.scale).toBeCloseTo(1000 / (200 * 1.15), 6);
  });
});
