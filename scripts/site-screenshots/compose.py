#!/usr/bin/env python3
"""compose.py <raw dir> <out dir>

Turns capture.sh's raw window captures (2x, no shadow, transparent rounded corners)
into the images vjdeck.github.io uses. Only whole windows are placed beside or over each
other; nothing inside a window is edited.
"""
import sys
from pathlib import Path
from PIL import Image, ImageFilter

raw, out = Path(sys.argv[1]), Path(sys.argv[2])
out.mkdir(parents=True, exist_ok=True)
HERO_BG = (8, 9, 11)
SITE_BG = (14, 16, 20)   # behind the detail images on the site
EDGE = (255, 255, 255, 40)  # a hairline, so a window over another one stands out


def load(name):
    return Image.open(raw / f'{name}.png').convert('RGBA')


def compose(name, windows, margin, bg, width=None, lift=False):
    """Places (capture, x, y) windows, back to front, in points. `lift` adds a shadow and an edge."""
    windows = [(load(n), x * 2, y * 2) for n, x, y in windows]
    left, top = min(x for _, x, _ in windows) - margin * 2, min(y for _, _, y in windows) - margin * 2
    size = (max(x + im.width for im, x, _ in windows) + margin * 2 - left,
            max(y + im.height for im, _, y in windows) + margin * 2 - top)
    canvas = Image.new('RGBA', size, bg + (255,))
    for im, x, y in windows:
        at = (x - left, y - top)
        if lift:
            shape = Image.new('L', size)
            shape.paste(im.getchannel('A'), at)
            shadow = Image.new('RGBA', size, (0, 0, 0, 0))
            shadow.putalpha(shape.filter(ImageFilter.GaussianBlur(28)).point(lambda a: a * 7 // 10))
            canvas.alpha_composite(shadow, (0, 12), (0, 0, size[0], size[1] - 12))
            edge = Image.new('RGBA', size, EDGE)
            edge.putalpha(shape.filter(ImageFilter.MaxFilter(5)).point(lambda a: a * EDGE[3] // 255))
            canvas.alpha_composite(edge)
        canvas.alpha_composite(im, at)
    if width:
        canvas = canvas.resize((width, round(size[1] * width / size[0])), Image.LANCZOS)
    canvas.convert('RGB').save(out / f'{name}.png', optimize=True)
    print(f'{name}.png {canvas.width}x{canvas.height}')


# The places the windows have in capture.sh.
compose('hero', [
    ('hero-master', 40, 40), ('hero-deck1', 40, 592), ('hero-deck2', 40, 768), ('hero-layers', 630, 592),
    ('hero-effects', 966, 40), ('hero-clock', 966, 509), ('hero-dashboard', 966, 669),
], 18, HERO_BG)

detail = dict(margin=24, bg=SITE_BG, width=1400, lift=True)
compose('master-output', [('master', 0, 0), ('layers', 400, 330)], **detail)
compose('effects', [('effects-master', 0, 0), ('effects-deck', -40, 400), ('effects', 500, 126)], **detail)
compose('web-browser', [('browser', 0, 0), ('browser-deck', -28, 548)], **detail)
compose('waveform', [('waveform', 0, 0), ('waveform-clock', 0, 212)], **detail)
compose('cue-list', [('cue-list', 0, 0), ('timecode', 190, 358)], **detail)
compose('dashboard', [('dashboard-mapping', 110, 0), ('hero-dashboard', 0, 150)], **detail)
