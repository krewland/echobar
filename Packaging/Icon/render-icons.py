#!/usr/bin/env python3
"""Renders EchoBar's icons from the two source SVGs.

Needs cairosvg and Pillow (python3 -m pip install cairosvg pillow). Run it from
anywhere; it writes next to itself. The build turns AppIcon.iconset into AppIcon.icns.
"""
import io
from pathlib import Path

import cairosvg
from PIL import Image, ImageFilter

HERE = Path(__file__).resolve().parent
APP_SVG = (HERE / "EchoBar.svg").read_text()
MENU_SVG = (HERE / "EchoBar-MenuBar.svg").read_text()

CANVAS = 1024
ART = 824          # macOS icon grid: 824 px artwork centred on a 1024 px canvas
INSET = (CANVAS - ART) // 2


def render(svg: str, size: int) -> Image.Image:
    png = cairosvg.svg2png(bytestring=svg.encode(), output_width=size, output_height=size)
    return Image.open(io.BytesIO(png)).convert("RGBA")


def master_icon() -> Image.Image:
    """The supplied artwork, unchanged, on Apple's icon grid with the standard soft shadow."""
    art = render(APP_SVG, ART)
    canvas = Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 0))
    shadow = Image.new("RGBA", (CANVAS, CANVAS), (0, 0, 0, 0))
    alpha = art.getchannel("A").point(lambda a: a * 0.30)
    shadow.paste(Image.new("RGBA", art.size, (0, 0, 0, 255)), (INSET, INSET + 10), alpha)
    shadow = shadow.filter(ImageFilter.GaussianBlur(14))
    canvas.alpha_composite(shadow)
    canvas.alpha_composite(art, (INSET, INSET))
    return canvas


def main() -> None:
    master = master_icon()

    iconset = HERE / "AppIcon.iconset"
    iconset.mkdir(exist_ok=True)
    for points in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            px = points * scale
            name = f"icon_{points}x{points}{'@2x' if scale == 2 else ''}.png"
            master.resize((px, px), Image.LANCZOS).save(iconset / name)

    pngs = HERE / "png"
    pngs.mkdir(exist_ok=True)
    for px in (16, 32, 64, 128, 256, 512, 1024):
        master.resize((px, px), Image.LANCZOS).save(pngs / f"EchoBar-{px}.png")

    # Menu bar: black on transparent, used as a template image so macOS colours it.
    render(MENU_SVG, 18).save(HERE / "MenuBarIcon.png")
    render(MENU_SVG, 36).save(HERE / "MenuBarIcon@2x.png")


if __name__ == "__main__":
    main()
