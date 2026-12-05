"""Draws the app icons into web/ and the mock's test frames into mock/frames/."""
import os, sys, math
from PIL import Image, ImageDraw, ImageFont

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WEB = os.path.join(ROOT, "web")
FRAMES = os.path.join(ROOT, "mock", "frames")
os.makedirs(FRAMES, exist_ok=True)

def font(size, bold=False):
    for p in ("/System/Library/Fonts/SFNS.ttf", "/System/Library/Fonts/Helvetica.ttc"):
        try:
            return ImageFont.truetype(p, size)
        except Exception:
            pass
    return ImageFont.load_default()

def icon(size=1024):
    S = size
    im = Image.new("RGB", (S, S))
    px = im.load()
    for y in range(S):
        for x in range(S):
            t = (x * 0.45 + y) / (S * 1.45)
            px[x, y] = (int(22 + 30 * (1 - t)), int(34 + 70 * (1 - t)), int(70 + 150 * (1 - t)))
    d = ImageDraw.Draw(im)
    # laptop screen
    sx0, sy0, sx1, sy1 = S * 0.20, S * 0.25, S * 0.80, S * 0.635
    d.rounded_rectangle((sx0, sy0, sx1, sy1), radius=S * 0.045, fill=(245, 248, 255))
    d.rounded_rectangle((sx0 + S * 0.03, sy0 + S * 0.03, sx1 - S * 0.03, sy1 - S * 0.03), radius=S * 0.022, fill=(18, 24, 44))
    # base
    d.rounded_rectangle((S * 0.12, S * 0.665, S * 0.88, S * 0.725), radius=S * 0.03, fill=(245, 248, 255))
    # pointer arrow on the screen
    ax, ay, k = S * 0.415, S * 0.335, S * 0.0125
    pts = [(0, 0), (0, 17), (4.6, 13.2), (7.6, 19.6), (10.4, 18.3), (7.4, 12), (13.2, 12)]
    d.polygon([(ax + x * k, ay + y * k) for x, y in pts], fill=(92, 156, 255))
    # tap ring under the pointer tip
    r = S * 0.05
    d.ellipse((ax - r, ay - r, ax + r, ay + r), outline=(92, 156, 255), width=max(2, int(S * 0.012)))
    return im

big = icon(1024)
for n in (180, 192, 512):
    big.resize((n, n), Image.LANCZOS).save(os.path.join(WEB, f"icon-{n}.png"), optimize=True)

# ---- fake desktop frames for the mock ----
W, H = 1512, 982
N = 24
f13, f15, f22 = font(13), font(15), font(22)
bg = Image.new("RGB", (W, H))
bp = bg.load()
for y in range(H):
    for x in range(0, W):
        t = y / H
        u = x / W
        bp[x, y] = (int(40 + 90 * u * (1 - t)), int(60 + 60 * (1 - t)), int(120 + 90 * t))
base = bg.copy()
d = ImageDraw.Draw(base)
d.rectangle((0, 0, W, 26), fill=(28, 30, 38))
d.text((14, 5), "  Finder   File   Edit   View   Go   Window   Help", font=f13, fill=(235, 235, 240))
d.text((W - 150, 5), "Tue 1 Dec  11:42", font=f13, fill=(235, 235, 240))
# window
d.rounded_rectangle((180, 120, 1100, 760), radius=14, fill=(250, 250, 252))
d.rounded_rectangle((180, 120, 1100, 164), radius=14, fill=(226, 228, 234))
d.rectangle((180, 150, 1100, 164), fill=(226, 228, 234))
for i, c in enumerate(((255, 95, 87), (254, 188, 46), (40, 200, 64))):
    d.ellipse((198 + i * 22, 135, 212 + i * 22, 149), fill=c)
d.text((560, 132), "Telehand test window", font=f15, fill=(60, 62, 70))
for i in range(14):
    d.text((210, 190 + i * 38), f"{i + 1:02d}   The quick brown fox jumps over the lazy dog  ·  row {i + 1}", font=f15, fill=(40, 42, 50))
# grid marks so taps can be checked by eye
for gx in range(0, W, 252):
    d.line((gx, 26, gx, H), fill=(255, 255, 255, 40), width=1)
    d.text((gx + 4, 30), str(gx), font=f13, fill=(255, 255, 255))
# dock
d.rounded_rectangle((420, H - 78, 1092, H - 10), radius=20, fill=(200, 205, 220))
cols = [(52, 120, 246), (255, 149, 0), (52, 199, 89), (255, 59, 48), (175, 82, 222), (90, 200, 250), (255, 204, 0), (142, 142, 147), (48, 176, 199)]
for i, c in enumerate(cols):
    d.rounded_rectangle((440 + i * 72, H - 68, 492 + i * 72, H - 20), radius=12, fill=c)
for i in range(N):
    im = base.copy()
    dd = ImageDraw.Draw(im)
    a = i / N * math.tau
    cx, cy = 1290 + math.cos(a) * 120, 430 + math.sin(a) * 220
    dd.rounded_rectangle((cx - 60, cy - 40, cx + 60, cy + 40), radius=12, fill=(255, 214, 10))
    dd.text((cx - 40, cy - 14), f"frame {i:02d}", font=f22, fill=(30, 30, 30))
    im.save(os.path.join(FRAMES, f"f{i:02d}.jpg"), quality=72)
print("ok", len(os.listdir(FRAMES)), "frames")
