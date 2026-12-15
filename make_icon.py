#!/usr/bin/env python3
"""Generate the 1024x1024 app icon (run in CI, so no binary file in the repo)."""
import os
from PIL import Image, ImageDraw, ImageFont

S = 1024
img = Image.new("RGB", (S, S), (37, 99, 235))
d = ImageDraw.Draw(img, "RGBA")
for y in range(S):
    t = y / S
    d.line([(0, y), (S, y)],
           fill=(int(37 + 30 * t), int(99 - 20 * t), int(235 - 40 * t)))
d.ellipse([172, 172, 852, 852], outline=(255, 255, 255, 230), width=28)
d.ellipse([352, 172, 672, 852], outline=(255, 255, 255, 160), width=18)
d.line([(172, 512), (852, 512)], fill=(255, 255, 255, 160), width=18)

font = None
for candidate in [
    "/System/Library/Fonts/PingFang.ttc",
    "/System/Library/Fonts/Hiragino Sans GB.ttc",
    "/System/Library/Fonts/STHeiti Medium.ttc",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
]:
    if os.path.exists(candidate):
        try:
            font = ImageFont.truetype(candidate, 300)
            break
        except Exception:
            pass
if font is None:
    font = ImageFont.load_default()

d.rounded_rectangle([512, 512, 952, 952], radius=90, fill=(255, 255, 255, 255))
d.text((732, 732), "译", font=font, fill=(37, 99, 235), anchor="mm")

out = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                   "WebTranslate/Assets.xcassets/AppIcon.appiconset/icon-1024.png")
os.makedirs(os.path.dirname(out), exist_ok=True)
img.save(out)
print("icon written to", out)
