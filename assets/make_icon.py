"""Draws the app icon: headphones around a three-bar level meter. Needs Pillow."""
import os
from PIL import Image, ImageDraw, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
S = 4096                       # draw big, downscale for smooth edges


def gradient(size, top, bottom):
    g = Image.new('RGB', (1, 256))
    for y in range(256):
        t = y / 255
        g.putpixel((0, y), tuple(round(a + (b - a) * t) for a, b in zip(top, bottom)))
    return g.resize((size, size), Image.BICUBIC).convert('RGBA')


def rounded(box, r):
    m = Image.new('L', (S, S), 0)
    ImageDraw.Draw(m).rounded_rectangle(box, r, fill=255)
    return m


def k(v):                      # design units are on a 1024 grid
    return round(v * S / 1024)


icon = Image.new('RGBA', (S, S), (0, 0, 0, 0))
tile = rounded((k(100), k(100), k(924), k(924)), k(186))

shadow = Image.new('RGBA', (S, S), (0, 0, 0, 0))
shadow.paste((0, 0, 0, 110), (0, k(14)), tile)
icon.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(k(18))))
icon.paste(gradient(S, (66, 36, 140), (16, 14, 40)), (0, 0), tile)

# headphones
mask = Image.new('L', (S, S), 0)
d = ImageDraw.Draw(mask)
d.arc((k(250), k(236), k(774), k(760)), 180, 360, fill=255, width=k(58))
for x in (250, 716):                                       # band legs
    d.rectangle((k(x), k(497), k(x + 58), k(580)), fill=255)
d.rounded_rectangle((k(214), k(540), k(352), k(790)), k(62), fill=255)
d.rounded_rectangle((k(672), k(540), k(810), k(790)), k(62), fill=255)
icon.paste(gradient(S, (255, 255, 255), (203, 196, 240)), (0, 0), mask)

# level bars
bars = Image.new('L', (S, S), 0)
d = ImageDraw.Draw(bars)
for cx, h in ((430, 130), (512, 230), (594, 170)):
    d.rounded_rectangle((k(cx - 28), k(665 - h / 2), k(cx + 28), k(665 + h / 2)), k(28), fill=255)
colour = gradient(S, (255, 92, 170), (40, 224, 214)).resize((S, k(230)))
layer = Image.new('RGBA', (S, S), (0, 0, 0, 0))
layer.paste(colour, (0, k(550)))
icon.paste(layer, (0, 0), bars)

big = icon.resize((1024, 1024), Image.LANCZOS)
big.save(os.path.join(HERE, 'icon.png'))

iconset = os.path.join(HERE, 'AppIcon.iconset')
os.makedirs(iconset, exist_ok=True)
for n in (16, 32, 128, 256, 512):
    icon.resize((n, n), Image.LANCZOS).save(os.path.join(iconset, f'icon_{n}x{n}.png'))
    icon.resize((n * 2, n * 2), Image.LANCZOS).save(os.path.join(iconset, f'icon_{n}x{n}@2x.png'))

# Windows icons have no padding around the tile.
win = icon.crop((k(90), k(90), k(934), k(934))).resize((256, 256), Image.LANCZOS)
win.save(os.path.join(HERE, 'app.ico'), sizes=[(n, n) for n in (16, 24, 32, 48, 64, 128, 256)])
