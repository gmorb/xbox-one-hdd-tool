# Original app icon: Xbox-green Metro tile with a white "platter" ring and spindle.
from PIL import Image, ImageDraw
import sys, struct, io

def tile(size):
    s = 1024
    im = Image.new('RGBA', (s, s), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    # subtle vertical gradient green tile, square corners (Metro)
    for y in range(s):
        t = y / s
        c = (int(0x1E + (0x0E - 0x1E) * t), int(0x9A + (0x6B - 0x9A) * t), int(0x1E + (0x0E - 0x1E) * t), 255)
        d.line([(0, y), (s, y)], fill=c)
    cx, cy = s // 2, s // 2
    R = int(s * 0.33); w = int(s * 0.075)
    d.ellipse([cx - R, cy - R, cx + R, cy + R], outline=(255, 255, 255, 255), width=w)
    r = int(s * 0.085)
    d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=(255, 255, 255, 255))
    return im.resize((size, size), Image.LANCZOS)

sizes = [16, 20, 24, 32, 40, 48, 64, 128, 256]
pngs = []
for z in sizes:
    b = io.BytesIO(); tile(z).save(b, 'PNG'); pngs.append(b.getvalue())
# ICO file (PNG entries)
hdr = struct.pack('<HHH', 0, 1, len(sizes))
off = 6 + 16 * len(sizes); dirs = b''; data = b''
for z, p in zip(sizes, pngs):
    dirs += struct.pack('<BBBBHHII', z % 256, z % 256, 0, 0, 1, 32, len(p), off + len(data)); data += p
open(sys.argv[1], 'wb').write(hdr + dirs + data)
tile(512).save(sys.argv[2])
