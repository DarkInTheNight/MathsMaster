#!/usr/bin/env python3
"""Render the MathsMaster app icon (Cambridge heraldic shield + maths motifs) with Pillow.

Pure vector drawing, 4x supersampled, no fonts needed. Output: opaque RGB PNGs.
Usage: python3 tools/generate-app-icon.py   (run from repo root)
"""
import math
from PIL import Image, ImageDraw, ImageFilter

NAVY, NAVY2 = (14, 27, 46), (22, 42, 69)
BLUE, GOLD, PARCH = (163, 193, 173), (216, 180, 84), (248, 243, 228)
DARKBLUE = (92, 128, 108)
S = 4096  # supersampled canvas; design units are 0..1024
k = S / 1024


def P(x, y): return (x * k, y * k)


def bez(p0, p1, p2, p3, n=60):
    pts = []
    for i in range(n + 1):
        t = i / n; u = 1 - t
        pts.append((u**3*p0[0]+3*u*u*t*p1[0]+3*u*t*t*p2[0]+t**3*p3[0],
                    u**3*p0[1]+3*u*u*t*p1[1]+3*u*t*t*p2[1]+t**3*p3[1]))
    return pts


def stroke(d, pts, w, col):
    r = w * k / 2
    for x, y in pts:
        d.ellipse((x*k-r, y*k-r, x*k+r, y*k+r), fill=col)


def integral(d, cx, cy, h, w, col):
    """Bold ∫ centred at cx,cy with total height h."""
    t, b = cy - h/2, cy + h/2
    top = bez((cx+h*.02, t+h*.12), (cx+h*.02, t-h*.03), (cx+h*.16, t-h*.03), (cx+h*.19, t+h*.07))
    mid = bez((cx+h*.02, t+h*.12), (cx+h*.02, t+h*.3), (cx, cy-h*.2), (cx, cy))
    mid2 = bez((cx, cy), (cx, cy+h*.2), (cx-h*.02, b-h*.3), (cx-h*.02, b-h*.12))
    bot = bez((cx-h*.02, b-h*.12), (cx-h*.02, b+h*.03), (cx-h*.16, b+h*.03), (cx-h*.19, b-h*.07))
    for seg in (top, mid, mid2, bot): stroke(d, seg, w, col)
    for x, y in (top[-1], bot[-1]):  # terminal balls
        r = w * 0.8 * k / 2 * 1.3
        d.ellipse((x*k-r, y*k-r, x*k+r, y*k+r), fill=col)


def star(d, cx, cy, r, col):
    pts = []
    for i in range(8):
        a = i * math.pi / 4 - math.pi / 2
        rr = r if i % 2 == 0 else r * .28
        pts.append(P(cx + rr*math.cos(a), cy + rr*math.sin(a)))
    d.polygon(pts, fill=col)


def render():
    img = Image.new("RGB", (S, S), NAVY)
    # radial-ish navy gradient
    px = Image.new("RGB", (64, 64))
    for y in range(64):
        for x in range(64):
            dd = math.hypot(x-32, y-26) / 45
            f = max(0, 1 - dd)
            px.putpixel((x, y), tuple(int(NAVY[i] + (NAVY2[i]-NAVY[i])*f) for i in range(3)))
    img.paste(px.resize((S, S), Image.BICUBIC))
    d = ImageDraw.Draw(img, "RGBA")
    # faint grid and concentric arcs
    for g in range(0, 1025, 64):
        d.line([P(g, 0), P(g, 1024)], fill=(163, 193, 173, 18), width=int(2*k))
        d.line([P(0, g), P(1024, g)], fill=(163, 193, 173, 18), width=int(2*k))
    for r in (330, 430, 530, 640):
        d.ellipse((512*k-r*k, 540*k-r*k, 512*k+r*k, 540*k+r*k), outline=(216, 180, 84, 55), width=int(3*k))
    # shield
    sh = bez((222, 190), (222, 560), (300, 780), (512, 880), 80) + \
         bez((512, 880), (724, 780), (802, 560), (802, 190), 80)
    outline = [P(x, y) for x, y in [(212, 175)] + sh + [(812, 175)]]
    d.polygon([(x+0, y+14*k) for x, y in outline], fill=(0, 0, 0, 90))  # drop shadow
    d.polygon(outline, fill=GOLD)
    inner = Image.new("L", (S, S), 0)
    idr = ImageDraw.Draw(inner)
    shin = bez((246, 200), (246, 545), (318, 750), (512, 846), 80) + bez((512, 846), (706, 750), (778, 545), (778, 200), 80)
    idr.polygon([P(246, 200)] + [P(x, y) for x, y in shin] + [P(778, 200)], fill=255)
    fill = Image.new("RGB", (S, S), BLUE)
    img.paste(fill, mask=inner)
    d = ImageDraw.Draw(img, "RGBA")
    # clip drawing of interior to shield: draw on a layer then mask
    layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ld = ImageDraw.Draw(layer)
    ld.rectangle([P(0, 0), P(1024, 1024)], fill=(0, 0, 0, 0))
    # quarter motifs: navy-tinted panels
    cx, cy = 512, 470
    for (x0, y0, x1, y1), c in [((246, 200, 500, 458), BLUE), ((524, 200, 778, 458), BLUE), ((246, 482, 500, 860), NAVY2), ((524, 482, 778, 860), NAVY2)]:
        ld.rectangle([P(x0, y0), P(x1, y1)], fill=c + (255,))
    integral(ld, 372, 330, 190, 26, NAVY)       # ∫  (top-left)
    # compass arcs (top-right)
    ld.arc([P(600, 250), P(700, 350)], 200, 340, fill=NAVY, width=int(10*k))
    ld.arc([P(560, 230), P(740, 410)], 200, 340, fill=NAVY, width=int(8*k))
    ld.line([P(650, 252), P(612, 400)], fill=NAVY, width=int(10*k)); ld.line([P(650, 252), P(690, 400)], fill=NAVY, width=int(10*k))
    ld.ellipse([P(638, 240), P(662, 264)], fill=NAVY)
    star(ImageDraw.Draw(layer), 372, 665, 52, GOLD)  # stars (bottom quarters)
    star(ImageDraw.Draw(layer), 652, 665, 52, GOLD)
    star(ImageDraw.Draw(layer), 372, 665, 13, NAVY); star(ImageDraw.Draw(layer), 652, 665, 13, NAVY)
    # heraldic cross
    ld.rectangle([P(488, 190), P(536, 870)], fill=GOLD)
    ld.rectangle([P(236, 446), P(788, 494)], fill=GOLD)
    ld.rectangle([P(498, 190), P(526, 870)], fill=(200, 160, 62, 255))
    # open book at centre
    bx, by = 512, 470
    ld.ellipse([P(bx-100, by-100), P(bx+100, by+100)], fill=NAVY)
    ld.ellipse([P(bx-100, by-100), P(bx+100, by+100)], outline=GOLD, width=int(8*k))
    L = bez((bx, by-30), (bx-30, by-52), (bx-60, by-52), (bx-80, by-40), 20)
    R = bez((bx, by-30), (bx+30, by-52), (bx+60, by-52), (bx+80, by-40), 20)
    ld.polygon([P(x, y) for x, y in L] + [P(bx-80, by+40)] + [P(bx-60, by+34), P(bx-30, by+34), P(bx, by+44)], fill=PARCH)
    ld.polygon([P(x, y) for x, y in R] + [P(bx+80, by+40)] + [P(bx+60, by+34), P(bx+30, by+34), P(bx, by+44)], fill=PARCH)
    ld.line([P(bx, by-30), P(bx, by+44)], fill=GOLD, width=int(5*k))
    for i in range(3):
        yy = by - 16 + i*14
        ld.line([P(bx-70, yy-4), P(bx-14, yy+4)], fill=(120, 140, 130, 255), width=int(3*k))
        ld.line([P(bx+70, yy-4), P(bx+14, yy+4)], fill=(120, 140, 130, 255), width=int(3*k))
    img.paste(layer, mask=Image.composite(layer.split()[3], Image.new("L", (S, S), 0), inner))
    # chief line / gold rim re-stroke
    d = ImageDraw.Draw(img)
    d.line([P(246, 200), P(778, 200)], fill=GOLD, width=int(6*k))
    # big integral flourish bottom? sparkle stars on navy
    star(d, 150, 150, 26, GOLD); star(d, 880, 120, 18, BLUE); star(d, 905, 900, 24, GOLD); star(d, 125, 880, 16, BLUE)
    return img.resize((1024, 1024), Image.LANCZOS).convert("RGB")


if __name__ == "__main__":
    icon = render()
    icon.save("ios-app/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
    icon.resize((512, 512), Image.LANCZOS).save("sidestore/icon.png")
    icon.resize((60, 60), Image.LANCZOS).resize((240, 240), Image.NEAREST).save("/tmp/icon-60x4.png")
    print("wrote icons")
