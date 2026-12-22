"""The iOS app's icons, drawn in the Mac's VGA cell font.

Writes into ../TurboKodRemote/Assets.xcassets: the default ``AppIcon`` and the
alternates (``AppIcon-<Name>``, picked in the app's Settings), each one opaque
1024 px image, plus an ``IconPreview-<Name>`` image of each for that picker.
The list must match ``AppIcon.all`` in AppIcons.swift.

Needs Pillow: ``python3 -m venv tmp/icons-venv && tmp/icons-venv/bin/pip
install pillow``, then ``tmp/icons-venv/bin/python app/ios/icons/make_icons.py``.
``--sheet DIR`` also writes masked previews and a contact sheet there.
"""
import json
import math
import os
import sys

from PIL import Image, ImageChops, ImageDraw, ImageFilter, ImageFont

ROOT = os.path.dirname(os.path.abspath(__file__))
FONT_PATH = os.path.join(ROOT, "../../assets/TurboKodVGA16x32.ttf")
FONT = ImageFont.truetype(FONT_PATH, 32)
ASSETS = os.path.join(ROOT, "../TurboKodRemote/Assets.xcassets")
S = 1024

# Turbo C++ 3.0 theme
BLACK = (0, 0, 0)
RED = (0xCD, 0, 0)
GREEN = (0, 0xCD, 0)
BROWN = (0xCD, 0xCD, 0)  # caret yellow
BLUE = (0x00, 0x21, 0xAA)
CYAN = (0, 0xCD, 0xCD)
LGRAY = (0xE5, 0xE5, 0xE5)
GRAY = (0xAA, 0xAA, 0xAA)
DGRAY = (0x7F, 0x7F, 0x7F)
LRED = (0xFF, 0x30, 0x30)
LGREEN = (0, 0xFF, 0)
YELLOW = (0xFF, 0xFF, 0)
LBLUE = (0x5C, 0x5C, 0xFF)
LCYAN = (0, 0xFF, 0xFF)
WHITE = (0xFF, 0xFF, 0xFF)
SHADOW = (0x10, 0x10, 0x30)


class Grid:
    """A cell grid rendered at 16x32 px per cell (the font's native pixels x2)."""

    def __init__(self, cols, rows, bg=BLUE, fg=WHITE):
        self.cols, self.rows = cols, rows
        self.cells = [[(" ", fg, bg) for _ in range(cols)] for _ in range(rows)]

    def put(self, c, r, text, fg, bg=None):
        for col, ch in enumerate(text, c):
            if 0 <= col < self.cols and 0 <= r < self.rows:
                old = self.cells[r][col]
                self.cells[r][col] = (ch, fg, old[2] if bg is None else bg)

    def fill(self, c0, r0, c1, r1, ch, fg, bg):
        for r in range(r0, r1):
            for c in range(c0, c1):
                self.put(c, r, ch, fg, bg)

    def recolor(self, c0, r0, c1, r1, fg, bg):
        for r in range(max(0, r0), min(self.rows, r1)):
            for c in range(max(0, c0), min(self.cols, c1)):
                ch = self.cells[r][c][0]
                self.cells[r][c] = (ch, fg, bg)

    def box(self, c0, r0, c1, r1, fg, bg, double=True, fill=True):
        h, v, tl, tr, bl, br = ("═║╔╗╚╝" if double else "─│┌┐└┘")
        if fill:
            self.fill(c0, r0, c1, r1, " ", fg, bg)
        self.put(c0, r0, tl + h * (c1 - c0 - 2) + tr, fg, bg)
        self.put(c0, r1 - 1, bl + h * (c1 - c0 - 2) + br, fg, bg)
        for r in range(r0 + 1, r1 - 1):
            self.put(c0, r, v, fg, bg)
            self.put(c1 - 1, r, v, fg, bg)

    def shadow(self, c0, r0, c1, r1):
        """Turbo Vision shadow: 2 cols right, 1 row down, dimmed."""
        for r in range(r0 + 1, r1 + 1):
            for c in range(c1, c1 + 2):
                self._dim(c, r)
        for c in range(c0 + 2, c1 + 2):
            self._dim(c, r1)

    def _dim(self, c, r):
        if 0 <= c < self.cols and 0 <= r < self.rows:
            ch, fg, bg = self.cells[r][c]
            self.cells[r][c] = (ch, DGRAY, BLACK)

    def render(self):
        im = Image.new("RGB", (self.cols * 16, self.rows * 32))
        d = ImageDraw.Draw(im)
        d.fontmode = "1"
        for r, row in enumerate(self.cells):
            for c, (ch, fg, bg) in enumerate(row):
                d.rectangle([c * 16, r * 32, c * 16 + 15, r * 32 + 31], fill=bg)
                if ch != " ":
                    d.text((c * 16, r * 32), ch, font=FONT, fill=fg, anchor="la")
        return im


def place(grid, scale, bg=BLUE, base=None, offset=None):
    """Scale a grid by an integer and center it on a 1024 canvas."""
    g = grid.render()
    g = g.resize((g.width * scale // 2, g.height * scale // 2), Image.NEAREST)
    im = base if base is not None else Image.new("RGB", (S, S), bg)
    x, y = offset if offset else ((S - g.width) // 2, (S - g.height) // 2)
    im.paste(g, (x, y))
    return im


def glyph_bitmap(ch):
    """The 8x16 VGA bitmap of a glyph as a list of rows of bools."""
    im = Image.new("1", (16, 32), 0)
    d = ImageDraw.Draw(im)
    d.fontmode = "1"
    d.text((0, 0), ch, font=FONT, fill=1, anchor="la")
    return [[im.getpixel((x * 2, y * 2)) for x in range(8)] for y in range(16)]


def window_title(g, c0, r0, c1, num="1", fg=WHITE, bg=BLUE, close=GREEN):
    """Turbo Vision title row: ╔═[■]════ 1 ═[↕]═╗"""
    g.put(c0 + 1, r0, "[", fg, bg)
    g.put(c0 + 2, r0, "■", close, bg)
    g.put(c0 + 3, r0, "]", fg, bg)
    g.put(c1 - 5, r0, "[", fg, bg)
    g.put(c1 - 4, r0, "↕", close, bg)
    g.put(c1 - 3, r0, "]", fg, bg)
    if num:
        g.put(c1 - 7, r0, num, fg, bg)


# ---------------------------------------------------------------------------

def icon1():
    """Current icon, fixed: centered, inside the corner mask, real glyphs."""
    g = Grid(12, 6)
    g.box(0, 0, 12, 6, WHITE, BLUE)
    window_title(g, 0, 0, 12)
    g.put(1, 1, "1", DGRAY)
    g.put(3, 1, "█", BROWN)
    return place_frac(g, 1024 - 2 * 112)


def place_frac(grid, width, bg=BLUE, base=None, center=(512, 512)):
    """Fit a grid to a pixel width by an integer pixel multiple of the font."""
    g = grid.render()  # 16 px per 8 font px -> 2 px per font px
    font_px_w = grid.cols * 8
    k = max(1, width // font_px_w)
    g = g.resize((font_px_w * k, grid.rows * 16 * k), Image.NEAREST)
    im = base if base is not None else Image.new("RGB", (S, S), bg)
    im.paste(g, (center[0] - g.width // 2, center[1] - g.height // 2))
    return im


def icon2():
    """Editor with a few lines of syntax-colored code and a TV shadow."""
    g = Grid(18, 10)
    g.box(0, 0, 16, 9, WHITE, BLUE)
    window_title(g, 0, 0, 16)
    code = [
        [("def ", WHITE), ("turbo", LGREEN), ("():", YELLOW)],
        [("  kod ", LGRAY), ("= ", YELLOW), ("42", LCYAN)],
        [("  ", LGRAY), ("return ", WHITE), ("kod", LGRAY)],
        [],
        [("# ", CYAN), ("☺", CYAN)],
    ]
    for row, parts in enumerate(code, 2):
        c = 2
        for text, fg in parts:
            g.put(c, row, text, fg)
            c += len(text)
    g.put(2, 7, "█", BROWN)
    g.shadow(0, 0, 16, 9)
    return place_frac(g, 1024 - 2 * 88, center=(512 + 8, 520))


def icon3():
    """A Turbo Vision desktop: menu bar, ░ background, shadowed window, status line."""
    g = Grid(16, 8, bg=BLUE)
    g.fill(0, 0, 16, 8, "░", BLUE, GRAY)
    g.fill(0, 0, 16, 1, " ", BLACK, GRAY)
    g.put(3, 0, "≡", BLACK, GRAY)
    g.put(5, 0, "File", BLACK, GRAY)
    g.put(5, 0, "F", RED, GRAY)
    g.put(10, 0, "Edit", BLACK, GRAY)
    g.put(10, 0, "E", RED, GRAY)
    g.box(2, 2, 13, 6, WHITE, BLUE)
    window_title(g, 2, 2, 13, num="")
    g.put(3, 3, ">", WHITE)
    g.put(4, 3, "█", BROWN)
    g.shadow(2, 2, 13, 6)
    g.fill(0, 7, 16, 8, " ", BLACK, GRAY)
    g.put(3, 7, "F1", RED, GRAY)
    g.put(6, 7, "Help", BLACK, GRAY)
    return place_frac(g, 1024, bg=GRAY)


def icon4():
    """TK monogram with a Turbo Vision drop shadow."""
    im = Image.new("RGB", (S, S), BLUE)
    d = ImageDraw.Draw(im)
    k = 40  # px per font pixel
    letters = [glyph_bitmap("T"), glyph_bitmap("K")]
    # ink box rows 3..12 in the VGA font
    rows = [y for y in range(16) if any(any(b[y]) for b in letters)]
    y0 = rows[0]
    h = (rows[-1] - y0 + 1) * k
    total_w = 2 * 7 * k + k
    x0 = (S - total_w) // 2
    top = (S - h) // 2 + 10
    for li, bm in enumerate(letters):
        lx = x0 + li * 8 * k
        for y in range(16):
            for x in range(8):
                if bm[y][x]:
                    px, py = lx + x * k, top + (y - y0) * k
                    d.rectangle([px + k // 2, py + k // 2, px + k + k // 2 - 1, py + k + k // 2 - 1], fill=SHADOW)
    for li, bm in enumerate(letters):
        lx = x0 + li * 8 * k
        for y in range(16):
            for x in range(8):
                if bm[y][x]:
                    px, py = lx + x * k, top + (y - y0) * k
                    d.rectangle([px, py, px + k - 1, py + k - 1], fill=YELLOW)
    # cursor underscore after K
    cx = x0 + 2 * 8 * k - k // 2
    return im


def icon5():
    """Minimal: a prompt and the yellow block cursor."""
    g = Grid(2, 1)
    g.put(0, 0, "›" if False else ">", WHITE)
    g.put(1, 0, "█", BROWN)
    return place_frac(g, 640, center=(512, 512))


def icon6():
    """Remote: the Mac's window, with a phone holding the same editor in front."""
    g = Grid(20, 10, bg=BLUE)
    g.fill(0, 0, 20, 10, "░", BLUE, GRAY)
    g.box(1, 1, 13, 7, WHITE, BLUE)
    window_title(g, 1, 1, 13, num="")
    g.put(3, 3, "def", WHITE)
    g.put(7, 3, "go", LGREEN)
    g.put(3, 4, "█", BROWN)
    g.shadow(1, 1, 13, 7)
    g.box(12, 3, 18, 9, BLACK, LGRAY, double=False)
    g.fill(13, 4, 17, 8, " ", WHITE, BLUE)
    g.put(13, 5, "def", WHITE, BLUE)
    g.put(13, 6, "█", BROWN, BLUE)
    g.put(14, 8, "∙", BLACK, LGRAY)
    g.shadow(12, 3, 18, 9)
    desk = Grid(26, 14)
    desk.fill(0, 0, 26, 14, "░", BLUE, GRAY)
    base = place_frac(desk, 1040, center=(516, 504))
    return place_frac(g, 880, base=base, center=(512 + 4, 512 - 8))


def icon7():
    """ANSI-art: big block letters over a ░▒▓ gradient."""
    g = Grid(64, 32)
    shades = [" ", "░", "▒", "▓", "█"]
    for r in range(32):
        for c in range(64):
            t = (c / 64 * 0.55 + r / 32 * 0.45)
            v = t * 8
            band = int(v)
            frac = v - band
            ramp = [BLACK, BLUE, LBLUE, CYAN, LCYAN, WHITE, WHITE, WHITE, WHITE]
            a, b = ramp[min(band, 8)], ramp[min(band + 1, 8)]
            index = min(4, int(frac * 5))
            g.cells[r][c] = (shades[index], b, a)
    letters = [glyph_bitmap("T"), glyph_bitmap("K")]
    rows = [y for y in range(16) if any(any(b[y]) for b in letters)]
    y0, y1 = rows[0], rows[-1]
    hgt = y1 - y0 + 1  # font px -> 2 rows each
    top = (32 - hgt * 2) // 2
    left = (64 - (7 + 1 + 7) * 3) // 2
    for pass_ in ("shadow", "ink"):
        for li, bm in enumerate(letters):
            lx = left + li * 8 * 3
            for y in range(y0, y1 + 1):
                for x in range(8):
                    if not bm[y][x]:
                        continue
                    for dy in range(2):
                        for dx in range(3):
                            c, r = lx + x * 3 + dx, top + (y - y0) * 2 + dy
                            if pass_ == "shadow":
                                g.cells[r + 1][c + 2] = ("▓", BLACK, SHADOW) if r + 1 < 32 and c + 2 < 64 else g.cells[r][c]
                            else:
                                g.cells[r][c] = ("█", YELLOW, YELLOW)
    return place_frac(g, 1024 + 128)


def icon8():
    """Mac OS 9 Platinum window holding the Turbo Vision editor."""
    im = Image.new("RGB", (S, S), (0x66, 0x66, 0xCC))
    d = ImageDraw.Draw(im)
    # desktop pattern
    for y in range(0, S, 8):
        for x in range(0, S, 8):
            if (x // 8 + y // 8) % 2 == 0:
                d.rectangle([x, y, x + 3, y + 3], fill=(0x5A, 0x5A, 0xBE))
    x0, y0, x1, y1 = 120, 150, 904, 880
    plat, hi, lo = (0xDD, 0xDD, 0xDD), WHITE, (0x88, 0x88, 0x88)
    d.rectangle([x0 + 14, y0 + 14, x1 + 14, y1 + 14], fill=(0x22, 0x22, 0x55))
    d.rectangle([x0, y0, x1, y1], fill=plat, outline=BLACK, width=6)
    d.line([x0 + 6, y0 + 6, x1 - 6, y0 + 6], fill=hi, width=4)
    d.line([x0 + 6, y0 + 6, x0 + 6, y1 - 6], fill=hi, width=4)
    d.line([x0 + 6, y1 - 8, x1 - 6, y1 - 8], fill=lo, width=4)
    d.line([x1 - 8, y0 + 6, x1 - 8, y1 - 6], fill=lo, width=4)
    # title bar pinstripes
    tb0, tb1 = y0 + 22, y0 + 92
    for y in range(tb0, tb1, 10):
        d.line([x0 + 24, y, x1 - 24, y], fill=lo, width=4)
        d.line([x0 + 24, y + 4, x1 - 24, y + 4], fill=hi, width=3)
    # close box
    def bevel_box(bx, by, sz):
        d.rectangle([bx - 8, tb0, bx + sz + 8, tb1 - 4], fill=plat)
        d.rectangle([bx, by, bx + sz, by + sz], fill=plat, outline=BLACK, width=5)
        d.line([bx + 6, by + 6, bx + sz - 6, by + 6], fill=hi, width=4)
        d.line([bx + 6, by + 6, bx + 6, by + sz - 6], fill=hi, width=4)
        d.line([bx + 6, by + sz - 7, bx + sz - 6, by + sz - 7], fill=lo, width=4)
        d.line([bx + sz - 7, by + 6, bx + sz - 7, by + sz - 6], fill=lo, width=4)
    bevel_box(x0 + 44, tb0 + 6, 52)
    bevel_box(x1 - 96, tb0 + 6, 52)
    # content: TV editor in VGA
    cx0, cy0, cx1, cy1 = x0 + 28, tb1 + 16, x1 - 28, y1 - 28
    d.rectangle([cx0 - 4, cy0 - 4, cx1 + 4, cy1 + 4], fill=BLACK)
    g = Grid(9, 4)
    g.put(0, 0, "1", DGRAY)
    g.put(2, 0, "def", WHITE)
    g.put(6, 0, "go", LGREEN)
    g.put(0, 1, "2", DGRAY)
    g.put(2, 1, "█", BROWN)
    sub = g.render().resize((9 * 8 * 5, 4 * 16 * 5), Image.NEAREST)
    area = Image.new("RGB", (cx1 - cx0 + 1, cy1 - cy0 + 1), BLUE)
    area.paste(sub, (36, 30))
    im.paste(area, (cx0, cy0))
    return im


def barrel(im, k, scale=1.0, n=48):
    """CRT-style bulge: a destination point d samples the source at
    d * (1 + k r^2) / (1 + k), so the edge midpoints stay put and the corners
    fall off the picture into black."""
    w, h = im.size

    def src(x, y):
        nx, ny = x / w * 2 - 1, y / h * 2 - 1
        f = (1 + k * (nx * nx + ny * ny)) / (1 + k) * scale
        return ((nx * f + 1) * w / 2, (ny * f + 1) * h / 2)

    mesh = []
    for row in range(n):
        for col in range(n):
            x0, y0 = col * w // n, row * h // n
            x1, y1 = (col + 1) * w // n, (row + 1) * h // n
            quad = src(x0, y0) + src(x0, y1) + src(x1, y1) + src(x1, y0)
            mesh.append(((x0, y0, x1, y1), quad))
    return im.transform((w, h), Image.MESH, mesh, Image.BILINEAR, fillcolor=0)


def icon9():
    """The icon is the CRT: a warped Turbo Vision desktop with scanlines,
    color fringes, bloom, a shadow mask and glare."""
    g = Grid(16, 8)
    g.fill(0, 0, 16, 8, "░", BLUE, GRAY)
    g.fill(0, 0, 16, 1, " ", BLACK, GRAY)
    g.put(2, 0, "≡", BLACK, GRAY)
    g.put(4, 0, "File", BLACK, GRAY)
    g.put(4, 0, "F", RED, GRAY)
    g.put(9, 0, "Edit", BLACK, GRAY)
    g.put(9, 0, "E", RED, GRAY)
    g.box(1, 1, 14, 7, WHITE, BLUE)
    window_title(g, 1, 1, 14, num="1")
    g.put(3, 2, "def", WHITE)
    g.put(7, 2, "go", LGREEN)
    g.put(9, 2, "():", YELLOW)
    g.put(4, 3, "kod", LGRAY)
    g.put(8, 3, "=", YELLOW)
    g.put(10, 3, "42", LCYAN)
    g.put(3, 4, "█", BROWN)
    g.shadow(1, 1, 14, 7)
    g.fill(0, 7, 16, 8, " ", BLACK, GRAY)
    g.put(2, 7, "F1", RED, GRAY)
    g.put(5, 7, "Help", BLACK, GRAY)
    im = place_frac(g, 1024, bg=GRAY)

    # Scanlines before the warp, so they curve with the glass: one dark gap
    # per font pixel row (8 px).
    lines = Image.new("L", (S, S), 255)
    ld = ImageDraw.Draw(lines)
    for y in range(0, S, 8):
        ld.rectangle([0, y + 5, S, y + 5], fill=150)
        ld.rectangle([0, y + 6, S, y + 7], fill=40)
    im = ImageChops.multiply(im, Image.merge("RGB", [lines] * 3))
    # A little smear along the beam.
    im = im.filter(ImageFilter.BoxBlur(1))

    # Bulge, each gun a touch off the others: red and blue fringes.
    # (zoomed out a little, so a dark rim of tube shows all the way round)
    k, z = 0.22, 1.07
    r, gch, b = im.split()
    im = Image.merge("RGB", [barrel(r, k, z * 1.012), barrel(gch, k, z), barrel(b, k, z * 0.988)])

    # Bloom: the bright parts glow over their neighbors.
    glow = im.filter(ImageFilter.GaussianBlur(14))
    im = ImageChops.screen(im, ImageChops.multiply(glow, Image.new("RGB", (S, S), (170, 170, 190))))
    halo = im.filter(ImageFilter.GaussianBlur(40))
    im = ImageChops.screen(im, ImageChops.multiply(halo, Image.new("RGB", (S, S), (90, 90, 120))))

    # Aperture grille: vertical R, G, B stripes.
    grille = Image.new("RGB", (S, S))
    gd = ImageDraw.Draw(grille)
    tri = [(255, 190, 190), (190, 255, 190), (190, 190, 255)]
    for x in range(S):
        gd.line([x, 0, x, S], fill=tri[x % 3])
    im = ImageChops.multiply(im, grille)

    # Vignette, and the curved edge of the picture fading into the bezel.
    vig = Image.radial_gradient("L").resize((S, S), Image.BILINEAR)
    vig = vig.point(lambda v: max(0, min(255, int(255 - max(0, v - 70) * 1.5))))
    edge = barrel(Image.new("L", (S, S), 255), k, z).filter(ImageFilter.GaussianBlur(10))
    im = ImageChops.multiply(im, Image.merge("RGB", [ImageChops.multiply(vig, edge)] * 3))

    # Glare across the glass, top left.
    glare = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(glare).ellipse([-120, -160, 620, 400], fill=(255, 255, 255, 34))
    glare = glare.filter(ImageFilter.GaussianBlur(50))
    im = Image.alpha_composite(im.convert("RGBA"), glare)
    # A faint rolling band.
    band = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(band).rectangle([0, 600, S, 680], fill=(255, 255, 255, 14))
    im = Image.alpha_composite(im, band.filter(ImageFilter.GaussianBlur(24)))
    return im.convert("RGB")


def icon10():
    """The window has a face: a cursor eye, a winking one, a half-block smile."""
    g = Grid(14, 8)
    g.box(0, 0, 12, 7, WHITE, BLUE)
    window_title(g, 0, 0, 12, num="")
    g.put(3, 2, "█", BROWN)
    g.put(8, 2, "▄", BROWN)
    g.put(3, 4, "▀▄▄▄▄▀", BROWN)
    g.shadow(0, 0, 12, 7)
    return place_frac(g, 784, center=(512 + 44, 512 + 40))


# (asset suffix, label, drawing); "" is the default AppIcon.
ICONS = [
    ("", "Classic", icon1),
    ("Code", "Code", icon2),
    ("Desktop", "Desktop", icon3),
    ("Monogram", "Monogram", icon4),
    ("Prompt", "Prompt", icon5),
    ("Remote", "Mac + phone", icon6),
    ("ANSI", "ANSI art", icon7),
    ("Platinum", "Platinum", icon8),
    ("CRT", "CRT", icon9),
    ("Face", "Face", icon10),
]

PREVIEW = 180


def squircle_mask(size):
    """Approximation of the iOS continuous-corner mask (superellipse n=5)."""
    big = size * 4
    m = Image.new("L", (big, big), 0)
    d = ImageDraw.Draw(m)
    n = 5.0
    pts = []
    for step in range(720):
        t = 2 * math.pi * step / 720
        ct, st = math.cos(t), math.sin(t)
        x = abs(ct) ** (2 / n) * (1 if ct >= 0 else -1)
        y = abs(st) ** (2 / n) * (1 if st >= 0 else -1)
        pts.append((big / 2 + x * big / 2, big / 2 + y * big / 2))
    d.polygon(pts, fill=255)
    return m.resize((size, size), Image.LANCZOS)


def write_set(folder, contents, files):
    os.makedirs(folder, exist_ok=True)
    for name in os.listdir(folder):
        os.remove(os.path.join(folder, name))
    for name, im in files.items():
        im.save(os.path.join(folder, name), optimize=True)
    with open(os.path.join(folder, "Contents.json"), "w") as f:
        json.dump(contents, f, indent=2)
        f.write("\n")


def main():
    sheet_dir = None
    if "--sheet" in sys.argv:
        sheet_dir = sys.argv[sys.argv.index("--sheet") + 1]
        os.makedirs(sheet_dir, exist_ok=True)
    mask = squircle_mask(S)
    masked = []
    info = {"author": "xcode", "version": 1}
    for suffix, label, fn in ICONS:
        im = fn().convert("RGB")
        name = "AppIcon" + ("-" + suffix if suffix else "")
        write_set(os.path.join(ASSETS, name + ".appiconset"), {
            "images": [{"filename": "icon-1024.png", "idiom": "universal",
                        "platform": "ios", "size": "1024x1024"}],
            "info": info,
        }, {"icon-1024.png": im})
        m = Image.new("RGBA", (S, S), (0, 0, 0, 0))
        m.paste(im, (0, 0), mask)
        write_set(os.path.join(ASSETS, "IconPreview-" + (suffix or "Classic") + ".imageset"), {
            "images": [{"filename": "preview.png", "idiom": "universal"}],
            "info": info,
        }, {"preview.png": m.resize((PREVIEW, PREVIEW), Image.LANCZOS)})
        masked.append((label, m))
    if sheet_dir is None:
        return
    # contact sheet: big + home-screen size
    cols, cell = 5, 300
    sheet = Image.new("RGB", (cols * cell, 2 * (cell + 60)), (0x1C, 0x1C, 0x22))
    d = ImageDraw.Draw(sheet)
    lab = ImageFont.truetype(FONT_PATH, 16)
    for position, (label, m) in enumerate(masked):
        m.save(os.path.join(sheet_dir, f"{position + 1:02d}-{label}.png"))
        cx, cy = (position % cols) * cell, (position // cols) * (cell + 60)
        big = m.resize((200, 200), Image.LANCZOS)
        sheet.paste(big, (cx + 20, cy + 30), big)
        small = m.resize((60, 60), Image.LANCZOS)
        sheet.paste(small, (cx + 230, cy + 170), small)
        d.text((cx + 20, cy + 245), f"{position + 1}. {label}", font=lab, fill=WHITE)
    sheet.save(os.path.join(sheet_dir, "00-contact-sheet.png"))


main()
