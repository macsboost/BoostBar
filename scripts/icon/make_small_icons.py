"""Simplified app icon art for the small sizes (16 to 32 px), where the full icon's chart lines and LED turn to mush:
just the bolt and the two googly eyes on the green plate.

  python3 scripts/icon/make_small_icons.py

Writes Resources/AppIcon-16.png and AppIcon-32.png (macOS grid, used by scripts/build-app.sh for the 16 and 32 point
slots) and replaces the 16, 20, 24 and 32 px images in windows/Shared/BoostBar.ico (the larger ones are kept)."""
from PIL import Image, ImageDraw

def small_icon(px, inset):
    K = 16; S = px * K
    im = Image.new('RGBA', (S, S), (0, 0, 0, 0)); d = ImageDraw.Draw(im)
    ins = S * inset
    d.rounded_rectangle([ins, ins, S - ins - 1, S - ins - 1], radius=(S - 2 * ins) * 0.24,
                        fill=(16, 52, 24, 255), outline=(8, 20, 10, 255), width=max(1, K // 2))
    u = (S - 2 * ins) / 16.0
    P = lambda x, y: (ins + x * u, ins + (16 - y) * u)
    bolt = [(8.6, 15.2), (3.2, 7.0), (7.8, 7.0), (5.4, 0.6), (13.8, 9.8), (9.9, 9.8), (13.0, 15.2)]
    d.polygon([P(*p) for p in bolt], fill=(124, 240, 60, 255))
    for cx, cy, r in [(4.7, 11.6, 3.1), (11.2, 12.0, 3.1)]:
        d.ellipse([P(cx - r, cy + r), P(cx + r, cy - r)], fill=(250, 250, 250, 255), outline=(10, 10, 10, 255), width=int(0.55 * u))
        pr = 1.45
        d.ellipse([P(cx - pr + 0.5, cy + pr + 0.3), P(cx + pr + 0.5, cy - pr + 0.3)], fill=(12, 12, 12, 255))
    return im.resize((px, px), Image.LANCZOS)

if __name__ == '__main__':
    for px in (16, 32):
        small_icon(px, 100 / 1024).save(f'Resources/AppIcon-{px}.png')
    ico = 'windows/Shared/BoostBar.ico'
    src = Image.open(ico)
    sizes = sorted(src.info['sizes'])
    frames = []
    for w, h in sizes:
        if w <= 32:
            frames.append(small_icon(w, 0.0))
        else:
            src.size = (w, h)
            frames.append(src.convert('RGBA').copy())
    big = frames[-1]
    big.save(ico, format='ICO', sizes=sizes, append_images=frames[:-1])
    print('wrote', ico, sizes)
