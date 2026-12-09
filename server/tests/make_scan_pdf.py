"""Build a Genius-Scan-like PDF: every page one JPEG photo of "handwriting", no text layer. Needs Pillow.

    python tests/make_scan_pdf.py out.pdf [pages=6] [--big]

Each page carries a different page number and a few scribbled lines, so a reader can tell the pages apart.
`--big` uses photo-sized pages (3000 px, noisy) so the file is large, like a real scan.
"""
from __future__ import annotations

import random
import sys
from pathlib import Path


def make_scan_pdf(path: Path, pages: int = 6, big: bool = False, seed: int = 7) -> Path:
    from PIL import Image, ImageDraw, ImageFont

    rng = random.Random(seed)
    w, h = (2250, 3000) if big else (900, 1200)
    images = []
    for n in range(1, pages + 1):
        img = Image.new("RGB", (w, h), (238, 232, 218))
        d = ImageDraw.Draw(img)
        if big:  # paper grain: makes the JPEG realistically heavy
            for _ in range(60000):
                x, y = rng.randrange(w), rng.randrange(h)
                g = rng.randrange(200, 245)
                d.point((x, y), fill=(g, g - 4, g - 12))
        try:
            font = ImageFont.load_default(size=h // 20)
        except TypeError:
            font = ImageFont.load_default()
        d.text((w // 12, h // 24), f"Page {n}", fill=(20, 30, 90), font=font)
        d.text((w // 12, h // 24 + h // 14), f"Definition {n}: P(A|B) = P(A and B)/P(B)", fill=(20, 30, 90), font=font)
        for line in range(10):  # wobbly ink lines standing in for handwriting
            y = h // 4 + line * (h // 14)
            pts, x = [], w // 12
            while x < w - w // 12:
                pts.append((x, y + rng.randint(-h // 120, h // 120)))
                x += rng.randint(w // 60, w // 25)
            d.line(pts, fill=(25, 35, 100), width=max(2, w // 300))
        images.append(img)
    path.parent.mkdir(parents=True, exist_ok=True)
    images[0].save(path, "PDF", save_all=True, append_images=images[1:], resolution=150.0, quality=88)
    return path


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    out = make_scan_pdf(Path(args[0]), int(args[1]) if len(args) > 1 else 6, "--big" in sys.argv)
    print(f"{out} ({out.stat().st_size / 1024:.0f} KB)")
