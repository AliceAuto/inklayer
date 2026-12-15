#!/usr/bin/env python3
"""Render the Vessel PDF icon set from one parametric drawing.

Concept: a white PDF sheet with a folded corner, a second translucent sheet
behind it (the "layer"), a highlighter band on the paper and a pressure-sensitive
ink stroke that breaks out of the page.

Outputs
  scripts/icons-src/app-icon.png          master, rounded-square background
  scripts/icons-src/app-icon-bg.png       full-bleed background (Android adaptive)
  scripts/icons-src/app-icon-fg.png       transparent foreground (Android adaptive)
  scripts/icons-src/app-icon-mono.png     single-colour silhouette (themed icons)
  client_flutter/assets/brand/app_icon.png  in-app title/connect logo

Requires Pillow + numpy. Run from anywhere:  python scripts/gen-icons.py
"""

from __future__ import annotations

import math
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "scripts" / "icons-src"
FLUTTER_ASSETS = ROOT / "client_flutter" / "assets" / "brand"

# Palette (matches the Flutter brand scheme).
INK_TOP = (11, 19, 43)  # #0B132B
INK_BOTTOM = (30, 64, 175)  # #1E40AF
GLOW = (96, 165, 250)  # #60A5FA
ACCENT = (37, 99, 235)  # #2563EB
ACCENT_LIGHT = (96, 165, 250)  # #60A5FA
PAPER_TOP = (255, 255, 255)
PAPER_BOTTOM = (238, 242, 255)
PAPER_BACK = (147, 197, 253)
FOLD = (199, 210, 254)
RULE = (203, 213, 225)
HIGHLIGHT = (255, 212, 0)

# Stroke centre line: cubic Bézier in normalised icon space.
STROKE = ((0.185, 0.725), (0.38, 0.9), (0.55, 0.25), (0.825, 0.325))
STROKE_RADIUS = 0.043

PAGE = (0.285, 0.215, 0.735, 0.795)  # x0, y0, x1, y1
PAGE_BACK_OFFSET = (-0.062, -0.058)
FOLD_SIZE = 0.115


def supersample(size: int) -> int:
    return 4 if size >= 128 else 8


def squircle_mask(n: int, exponent: float = 4.6, inset: float = 0.0) -> Image.Image:
    """Anti-aliased superellipse mask of side `n`."""
    axis = np.linspace(-1, 1, n, dtype=np.float64)
    x, y = np.meshgrid(axis, axis)
    scale = 1.0 - inset
    value = (np.abs(x / scale) ** exponent) + (np.abs(y / scale) ** exponent)
    alpha = np.clip((1.0 - value) * (n / 6.0) + 0.5, 0.0, 1.0)
    return Image.fromarray((alpha * 255).astype(np.uint8), "L")


def background(n: int, full_bleed: bool) -> Image.Image:
    axis = np.linspace(0, 1, n, dtype=np.float64)
    x, y = np.meshgrid(axis, axis)
    t = np.clip((x * 0.55 + y * 0.85), 0, 1)[..., None]
    top = np.array(INK_TOP, dtype=np.float64)
    bottom = np.array(INK_BOTTOM, dtype=np.float64)
    rgb = top + (bottom - top) * t
    # Soft highlight from the top-left corner.
    glow = np.exp(-(((x - 0.18) ** 2 + (y - 0.12) ** 2) / 0.16))[..., None]
    rgb = rgb + (np.array(GLOW, dtype=np.float64) - rgb) * glow * 0.42
    image = Image.fromarray(np.clip(rgb, 0, 255).astype(np.uint8), "RGB").convert("RGBA")
    if not full_bleed:
        image.putalpha(squircle_mask(n))
    return image


def rounded_rect(draw: ImageDraw.ImageDraw, box, radius: float, fill) -> None:
    x0, y0, x1, y1 = box
    draw.rounded_rectangle((x0, y0, x1, y1), radius=radius, fill=fill)


def bezier(t: float) -> tuple[float, float]:
    (x0, y0), (x1, y1), (x2, y2), (x3, y3) = STROKE
    u = 1 - t
    x = u**3 * x0 + 3 * u**2 * t * x1 + 3 * u * t**2 * x2 + t**3 * x3
    y = u**3 * y0 + 3 * u**2 * t * y1 + 3 * u * t**2 * y2 + t**3 * y3
    return x, y


def stroke_radius(t: float) -> float:
    """Pressure profile: thin entry, heavy middle, tapered exit."""
    return STROKE_RADIUS * (0.1 + 0.9 * math.sin(math.pi * t**0.9) ** 1.15)


def ink_layer(n: int, color_a, color_b, detail: bool) -> Image.Image:
    layer = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    draw = ImageDraw.Draw(layer)
    steps = max(480, n // 2)
    for index in range(steps + 1):
        t = index / steps
        x, y = bezier(t)
        radius = stroke_radius(t) * n
        color = tuple(
            int(color_a[channel] + (color_b[channel] - color_a[channel]) * t) for channel in range(3)
        )
        draw.ellipse(
            (x * n - radius, y * n - radius, x * n + radius, y * n + radius),
            fill=color + (255,),
        )
    return layer


def paper_layer(n: int, detail: bool) -> Image.Image:
    """Front sheet with a folded corner, plus the translucent sheet behind it."""
    x0, y0, x1, y1 = (value * n for value in PAGE)
    radius = 0.036 * n
    layer = Image.new("RGBA", (n, n), (0, 0, 0, 0))

    # Back sheet (the layer).
    dx, dy = (value * n for value in PAGE_BACK_OFFSET)
    back = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    rounded_rect(
        ImageDraw.Draw(back),
        (x0 + dx, y0 + dy, x1 + dx, y1 + dy),
        radius,
        PAPER_BACK + (92,),
    )
    layer.alpha_composite(back)

    # Front sheet: vertical gradient, corner cut by the fold.
    gradient = np.linspace(0, 1, n, dtype=np.float64)[:, None, None]
    top = np.array(PAPER_TOP, dtype=np.float64)
    bottom = np.array(PAPER_BOTTOM, dtype=np.float64)
    paper_rgb = top + (bottom - top) * np.clip((gradient - 0.2) / 0.8, 0, 1)
    paper_rgb = np.repeat(paper_rgb, n, axis=1)
    sheet = Image.fromarray(paper_rgb.astype(np.uint8), "RGB").convert("RGBA")

    mask = Image.new("L", (n, n), 0)
    mask_draw = ImageDraw.Draw(mask)
    rounded_rect(mask_draw, (x0, y0, x1, y1), radius, 255)
    fold = FOLD_SIZE * n
    mask_draw.polygon([(x1 - fold, y0 - 1), (x1 + 1, y0 - 1), (x1 + 1, y0 + fold)], fill=0)
    sheet.putalpha(mask)
    layer.alpha_composite(sheet)

    draw = ImageDraw.Draw(layer)
    # Fold flap.
    draw.polygon(
        [(x1 - fold, y0), (x1, y0 + fold), (x1 - fold, y0 + fold)],
        fill=FOLD + (255,),
    )

    if detail:
        # Two faint text rules so the sheet reads as a document.
        rule_h = max(1, int(0.012 * n))
        for row, (left, right) in enumerate(((0.335, 0.52), (0.335, 0.47))):
            top_y = (0.315 + row * 0.052) * n
            rounded_rect(
                draw,
                (left * n, top_y, right * n, top_y + rule_h),
                rule_h / 2,
                RULE + (255,),
            )
        # Highlighter band, clipped to the paper.
        band = Image.new("RGBA", (n, n), (0, 0, 0, 0))
        band_draw = ImageDraw.Draw(band)
        band_width = 0.098 * n
        start = (0.325 * n, 0.605 * n)
        end = (0.675 * n, 0.515 * n)
        band_draw.line([start, end], fill=HIGHLIGHT + (168,), width=int(band_width))
        for cx, cy in (start, end):
            band_draw.ellipse(
                (cx - band_width / 2, cy - band_width / 2, cx + band_width / 2, cy + band_width / 2),
                fill=HIGHLIGHT + (168,),
            )
        band.putalpha(Image.composite(band.getchannel("A"), Image.new("L", (n, n), 0), mask))
        layer.alpha_composite(band)

    return layer


def compose(size: int, mode: str = "app") -> Image.Image:
    """mode: app | maskable | foreground | mono | bg."""
    ss = supersample(size)
    n = size * ss
    detail = size >= 64

    if mode == "bg":
        canvas = background(n, full_bleed=True)
    elif mode == "maskable":
        # Full-bleed background, artwork inside the 80% safe circle.
        canvas = background(n, full_bleed=True)
        scale = 0.78
        art = Image.new("RGBA", (n, n), (0, 0, 0, 0))
        art.alpha_composite(paper_layer(n, detail))
        art.alpha_composite(ink_layer(n, ACCENT_LIGHT, (191, 219, 254), detail))
        art = art.resize((int(n * scale), int(n * scale)), Image.LANCZOS)
        offset = (n - art.width) // 2
        canvas.alpha_composite(art, (offset, offset))
    elif mode == "foreground":
        canvas = Image.new("RGBA", (n, n), (0, 0, 0, 0))
        art = Image.new("RGBA", (n, n), (0, 0, 0, 0))
        art.alpha_composite(paper_layer(n, detail))
        art.alpha_composite(ink_layer(n, ACCENT_LIGHT, (191, 219, 254), detail))
        scale = 0.62
        art = art.resize((int(n * scale), int(n * scale)), Image.LANCZOS)
        offset = (n - art.width) // 2
        canvas.alpha_composite(art, (offset, offset))
    elif mode == "mono":
        canvas = Image.new("RGBA", (n, n), (0, 0, 0, 0))
        paper = paper_layer(n, detail)
        alpha = paper.getchannel("A").point(lambda value: int(value * 0.55))
        white = Image.new("RGBA", (n, n), (255, 255, 255, 255))
        white.putalpha(alpha)
        canvas.alpha_composite(white)
        canvas.alpha_composite(ink_layer(n, (255, 255, 255), (255, 255, 255), detail))
    else:
        canvas = background(n, full_bleed=False)
        shadow = Image.new("RGBA", (n, n), (0, 0, 0, 0))
        x0, y0, x1, y1 = (value * n for value in PAGE)
        rounded_rect(
            ImageDraw.Draw(shadow),
            (x0, y0 + 0.02 * n, x1, y1 + 0.028 * n),
            0.036 * n,
            (3, 8, 22, 150),
        )
        shadow = shadow.filter(ImageFilter.GaussianBlur(0.022 * n))
        canvas.alpha_composite(shadow)
        canvas.alpha_composite(paper_layer(n, detail))
        canvas.alpha_composite(ink_layer(n, ACCENT, ACCENT_LIGHT, detail))

    return canvas.resize((size, size), Image.LANCZOS)


def main() -> None:
    SRC.mkdir(parents=True, exist_ok=True)
    FLUTTER_ASSETS.mkdir(parents=True, exist_ok=True)

    compose(1024, "app").save(SRC / "app-icon.png")
    compose(1024, "bg").save(SRC / "app-icon-bg.png")
    compose(1024, "foreground").save(SRC / "app-icon-fg.png")
    compose(1024, "mono").save(SRC / "app-icon-mono.png")

    compose(256, "app").save(FLUTTER_ASSETS / "app_icon.png")

    written = sorted(path.name for path in SRC.iterdir())
    print("wrote:", ", ".join(written))
    print(f"wrote: {FLUTTER_ASSETS / 'app_icon.png'}")


if __name__ == "__main__":
    main()
