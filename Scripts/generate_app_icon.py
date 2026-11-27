#!/usr/bin/env python3
"""Deterministic 1024x1024 Arctic Prism AppIcon generator for Kryos Signal.
Produces Light, Dark, and Tinted iOS 18+/26 universal AppIcon PNGs using Pillow
with 2x supersampled anti-aliasing.
"""

import math
import os
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter

OUT_DIR = Path(__file__).resolve().parent.parent / "Sources" / "Resources" / "Assets.xcassets" / "AppIcon.appiconset"
FINAL_SIZE = 1024
SCALE = 2
S = FINAL_SIZE * SCALE


def lerp_color(c1, c2, t):
    return tuple(int(round(a + (b - a) * t)) for a, b in zip(c1, c2))


def make_vertical_gradient(top, mid, bottom):
    img = Image.new("RGBA", (S, S))
    px = img.load()
    for y in range(S):
        t = y / (S - 1)
        if t < 0.48:
            c = lerp_color(top, mid, t / 0.48)
        else:
            c = lerp_color(mid, bottom, (t - 0.48) / 0.52)
        for x in range(S):
            px[x, y] = (*c, 255)
    return img


def add_radial_aura(base, center, radius, rgb, max_alpha):
    overlay = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    px = overlay.load()
    cx, cy = center
    r2 = float(radius * radius)
    x0 = max(0, int(cx - radius))
    x1 = min(S, int(cx + radius))
    y0 = max(0, int(cy - radius))
    y1 = min(S, int(cy + radius))
    for y in range(y0, y1):
        dy2 = (y - cy) ** 2
        for x in range(x0, x1):
            d2 = (x - cx) ** 2 + dy2
            if d2 < r2:
                falloff = (1.0 - math.sqrt(d2) / radius) ** 2
                a = int(round(max_alpha * falloff))
                if a > 0:
                    px[x, y] = (*rgb, a)
    return Image.alpha_composite(base, overlay)


def hex_points(cx, cy, r):
    pts = []
    for i in range(6):
        angle = math.radians(60 * i - 90)
        pts.append((cx + r * math.cos(angle), cy + r * math.sin(angle)))
    return pts


def draw_icon(variant: str) -> Image.Image:
    if variant == "light":
        bg = make_vertical_gradient((4, 13, 30), (9, 30, 60), (14, 50, 89))
        bg = add_radial_aura(bg, (S * 0.36, S * 0.30), S * 0.58, (25, 136, 184), 62)
        shield_fill = (11, 29, 56, 165)
        rim_color = (140, 225, 255, 128)
        spine_color = (244, 249, 255, 255)
        mint_color = (30, 245, 168, 255)
        cyan_color = (41, 214, 255, 255)
        notch_color = (140, 225, 255, 170)
    elif variant == "dark":
        bg = make_vertical_gradient((2, 8, 20), (7, 22, 44), (10, 34, 64))
        bg = add_radial_aura(bg, (S * 0.38, S * 0.30), S * 0.60, (41, 214, 255), 54)
        shield_fill = (6, 18, 38, 190)
        rim_color = (140, 225, 255, 175)
        spine_color = (244, 249, 255, 255)
        mint_color = (30, 245, 168, 255)
        cyan_color = (60, 227, 255, 255)
        notch_color = (140, 225, 255, 200)
    else:  # tinted
        bg = make_vertical_gradient((14, 18, 24), (24, 30, 38), (34, 42, 52))
        shield_fill = (255, 255, 255, 26)
        rim_color = (235, 244, 255, 190)
        spine_color = (255, 255, 255, 255)
        mint_color = (230, 240, 250, 255)
        cyan_color = (190, 208, 225, 255)
        notch_color = (220, 232, 245, 180)

    layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    draw = ImageDraw.Draw(layer)

    cx, cy = S * 0.5, S * 0.5
    outer_hex = hex_points(cx, cy, S * 0.385)
    draw.polygon(outer_hex, fill=shield_fill)

    # Crisp hexagonal specular rim
    for i in range(6):
        p1 = outer_hex[i]
        p2 = outer_hex[(i + 1) % 6]
        draw.line([p1, p2], fill=rim_color, width=int(4 * SCALE))

    # Inner subtle calibration bevel
    inner_hex = hex_points(cx, cy, S * 0.345)
    inner_rim = (*rim_color[:3], int(rim_color[3] * 0.35))
    for i in range(6):
        draw.line([inner_hex[i], inner_hex[(i + 1) % 6]], fill=inner_rim, width=int(1.5 * SCALE))

    # Geometric "K" left vertical monolith spine
    spine_x0 = S * 0.355
    spine_x1 = S * 0.425
    spine_y0 = S * 0.285
    spine_y1 = S * 0.715
    draw.rounded_rectangle(
        [spine_x0, spine_y0, spine_x1, spine_y1],
        radius=int(12 * SCALE),
        fill=spine_color,
    )

    # Ascending electric-mint breakout ray (upper K arm)
    pivot = (S * 0.435, S * 0.505)
    upper_tip = (S * 0.665, S * 0.295)
    glow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    gdraw = ImageDraw.Draw(glow)
    gdraw.line([pivot, upper_tip], fill=(*mint_color[:3], 130), width=int(40 * SCALE), joint="curve")
    glow = glow.filter(ImageFilter.GaussianBlur(radius=18 * SCALE))
    bg = Image.alpha_composite(bg, glow)

    draw.line([pivot, upper_tip], fill=mint_color, width=int(28 * SCALE))
    # Rounded caps for mint ray
    r_cap = 14 * SCALE
    for pt in (pivot, upper_tip):
        draw.ellipse([pt[0] - r_cap, pt[1] - r_cap, pt[0] + r_cap, pt[1] + r_cap], fill=mint_color)

    # Icy-cyan damped Kalman mean-reversion curve (lower K leg)
    curve_pts = []
    steps = 40
    x_start, y_start = S * 0.445, S * 0.515
    x_end, y_end = S * 0.675, S * 0.705
    for i in range(steps + 1):
        t = i / steps
        x = x_start + (x_end - x_start) * t
        damped = math.exp(-2.8 * t) * math.sin(2.0 * math.pi * t) * (S * 0.022)
        y = y_start + (y_end - y_start) * (t ** 0.92) + damped
        curve_pts.append((x, y))
    draw.line(curve_pts, fill=cyan_color, width=int(26 * SCALE), joint="curve")
    r_cap2 = 13 * SCALE
    for pt in (curve_pts[0], curve_pts[-1]):
        draw.ellipse([pt[0] - r_cap2, pt[1] - r_cap2, pt[0] + r_cap2, pt[1] + r_cap2], fill=cyan_color)

    # Three precision instrument calibration notches along lower inner arc
    arc_r = S * 0.29
    for deg in (72, 90, 108):
        rad = math.radians(deg)
        p_in = (cx + (arc_r - 12 * SCALE) * math.cos(rad), cy + (arc_r - 12 * SCALE) * math.sin(rad))
        p_out = (cx + (arc_r + 12 * SCALE) * math.cos(rad), cy + (arc_r + 12 * SCALE) * math.sin(rad))
        draw.line([p_in, p_out], fill=notch_color, width=int(5 * SCALE))

    composed = Image.alpha_composite(bg, layer)
    final_img = composed.resize((FINAL_SIZE, FINAL_SIZE), Image.Resampling.LANCZOS)
    return final_img.convert("RGB") if variant != "tinted" else final_img.convert("RGBA")


def main():
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    targets = [
        ("light", "AppIcon-1024.png"),
        ("dark", "AppIcon-Dark-1024.png"),
        ("tinted", "AppIcon-Tinted-1024.png"),
    ]
    for variant, filename in targets:
        img = draw_icon(variant)
        out_path = OUT_DIR / filename
        img.save(out_path, format="PNG", optimize=True)
        print(f"Generated {out_path} ({img.size}, {img.mode})")


if __name__ == "__main__":
    main()
