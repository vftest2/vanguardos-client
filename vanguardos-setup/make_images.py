"""Gera as imagens do assistente (Inno Setup, estilo moderno) a partir do icone do VanguardOS.
Uso: python make_images.py   (saida nesta pasta: wizard-*.bmp e wizard-small-*.bmp)"""
import math
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

HERE = Path(__file__).parent
ICON = Image.open(HERE.parent.parent / "branding" / "icon.png").convert("RGBA")
FONT_B = "C:/Windows/Fonts/segoeuib.ttf"
FONT_R = "C:/Windows/Fonts/segoeui.ttf"


def wizard(scale: int) -> None:
    w, h = 164 * scale, 314 * scale
    img = Image.new("RGB", (w, h))
    top, bottom = (12, 38, 66), (25, 92, 160)
    px = img.load()
    for y in range(h):
        t = y / (h - 1)
        for x in range(w):
            # gradiente vertical com ondas claras, no estilo da tela de login do VanguardOS
            wave = 0.5 + 0.5 * math.sin((x / w) * 5.2 + (y / h) * 7.0)
            k = min(1.0, t + 0.10 * wave * t)
            px[x, y] = tuple(int(top[i] + (bottom[i] - top[i]) * k) for i in range(3))
    d = ImageDraw.Draw(img, "RGBA")
    for i in range(3):
        r = (260 + i * 70) * scale
        cx, cy = w * 1.1, h * (0.95 + i * 0.05)
        d.ellipse([cx - r, cy - r, cx + r, cy + r], outline=(255, 255, 255, 26), width=2 * scale)
    # simbolo em branco
    size = 84 * scale
    sym = ICON.resize((size, size), Image.LANCZOS)
    white = Image.new("RGBA", sym.size, (255, 255, 255, 255))
    white.putalpha(sym.getchannel("A"))
    img.paste(white, ((w - size) // 2, 56 * scale), white)
    fb = ImageFont.truetype(FONT_B, 19 * scale)
    fr = ImageFont.truetype(FONT_R, 11 * scale)
    for text, font, y, color in (("VanguardOS", fb, 152, (255, 255, 255)),
                                 ("atech Consultoria", fr, 178, (190, 214, 240))):
        tw = d.textlength(text, font=font)
        d.text(((w - tw) / 2, y * scale), text, font=font, fill=color)
    img.save(HERE / f"wizard-{164 * scale}.bmp")


def small(px: int) -> None:
    img = Image.new("RGB", (px, px), (255, 255, 255))
    sym = ICON.resize((int(px * 0.86), int(px * 0.86)), Image.LANCZOS)
    off = (px - sym.width) // 2
    img.paste(sym, (off, off), sym)
    img.save(HERE / f"wizard-small-{px}.bmp")


for s in (1, 2):
    wizard(s)
for p in (55, 110):
    small(p)
print("ok")
