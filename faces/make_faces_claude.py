"""Claude-case faces: plain glyph expressions (| |, ^ ^, >_, > <, pixel shades).

The whole screen is the case's yellow and the face is drawn in dark lines, so the screen
looks like part of the yellow body. Same 23 expression names as face_map_v7.py.

Burn-in care (OLED): the whole face drifts a few pixels all the time, eyes blink, and the
sleep face uses a much dimmer yellow.

Screen 456 x 280 (landscape); the board stores GIFs portrait (rotated like v7).

Run:  python3 make_faces_claude.py stills   -> 전체표정.png (preview only)
      python3 make_faces_claude.py          -> gif/<name>.gif + stills
"""

import json
import math
import os
import sys

from PIL import Image, ImageDraw, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "gif")
W, H = 456, 280
SS = 4
DT = 80                      # ms per frame
BG = (242, 190, 48)          # case yellow (Bambu PLA Matte yellow, sampled from the print photo)
BG_SLEEP = (110, 86, 22)     # dim yellow while asleep
INK = (30, 22, 8)            # dark lines
LW = 15                      # stroke width in screen pixels
EX = 78                      # eye centre distance from the middle
EY = 120                     # eye centre height


class C:
    """Draws white-on-black at SS x; mask() gives the line coverage (0..255)."""

    def __init__(self):
        self.im = Image.new("L", (W * SS, H * SS), 0)
        self.d = ImageDraw.Draw(self.im)

    def line(self, pts, w=LW):
        p = [(x * SS, y * SS) for x, y in pts]
        self.d.line(p, fill=255, width=int(w * SS), joint="curve")
        r = w * SS / 2
        for x, y in (p[0], p[-1]):
            self.d.ellipse((x - r, y - r, x + r, y + r), fill=255)

    def dot(self, x, y, r):
        self.d.ellipse(((x - r) * SS, (y - r) * SS, (x + r) * SS, (y + r) * SS), fill=255)

    def ring(self, x, y, r, w=LW):
        self.d.ellipse(((x - r) * SS, (y - r) * SS, (x + r) * SS, (y + r) * SS), outline=255, width=int(w * SS))

    def rect(self, x0, y0, x1, y1, v=255):
        self.d.rectangle((x0 * SS, y0 * SS, x1 * SS, y1 * SS), fill=v)

    def arc(self, x, y, r, a0, a1, w=LW, n=24):
        pts = [(x + r * math.cos(math.radians(a)), y + r * math.sin(math.radians(a)))
               for a in [a0 + (a1 - a0) * i / n for i in range(n + 1)]]
        self.line(pts, w)

    def text(self, x, y, s, size):
        f = ImageFont.truetype("/System/Library/Fonts/Menlo.ttc", int(size * SS))
        self.d.text((x * SS, y * SS), s, font=f, fill=255, anchor="mm")

    def mask(self):
        return self.im.resize((W, H), Image.Resampling.LANCZOS)


L, R, MID = W / 2 - EX, W / 2 + EX, W / 2


# ------------------------------------------------------------ glyph pieces (one eye)
def bar(c, x, h=62, dy=0, k=1.0):                 # k = blink (1 open, ~0 shut)
    hh = max(1.0, h * k)
    c.line([(x, EY - hh / 2 + dy), (x, EY + hh / 2 + dy)])


def flat(c, x, w=46, dy=8):
    c.line([(x - w / 2, EY + dy), (x + w / 2, EY + dy)])


def caret(c, x, w=50, h=28, dy=0):
    c.line([(x - w / 2, EY + dy + h / 2), (x, EY + dy - h / 2), (x + w / 2, EY + dy + h / 2)])


def chev(c, x, right=True, w=26, h=50, dy=0):     # >  or  <
    s = 1 if right else -1
    c.line([(x - s * w / 2, EY + dy - h / 2), (x + s * w / 2, EY + dy), (x - s * w / 2, EY + dy + h / 2)])


def slant(c, x, inner_down, side, w=44, h=22, dy=0):
    xi, xo = x - side * w / 2, x + side * w / 2
    yi, yo = (EY + dy + h / 2, EY + dy - h / 2) if inner_down else (EY + dy - h / 2, EY + dy + h / 2)
    c.line([(xo, yo), (xi, yi)])


def dot_eye(c, x, r=20, k=1.0):
    if k > 0.5:
        c.dot(x, EY, r)
    else:
        c.line([(x - r, EY), (x + r, EY)], w=10)


def heart(c, x, s=1.0):
    px = 9 * s
    rows = ["0110110", "1111111", "1111111", "0111110", "0011100", "0001000"]
    x0, y0 = x - 3.5 * px, EY - 3 * px
    for j, r in enumerate(rows):
        for i, ch in enumerate(r):
            if ch == "1":
                c.rect(x0 + i * px, y0 + j * px, x0 + (i + 1) * px - 0.5, y0 + (j + 1) * px - 0.5)


def shades(c, dy=0):
    px = 11
    rows = ["1111111111111111111111111111",
            "1111111111111111111111111111",
            "0111111111100001111111111100",
            "0011111111000000111111111000",
            "0001111110000000011111110000"]
    x0, y0 = MID - len(rows[0]) * px / 2, EY - 28 + dy
    for j, r in enumerate(rows):
        for i, ch in enumerate(r):
            if ch == "1":
                c.rect(x0 + i * px, y0 + j * px, x0 + (i + 1) * px - 0.5, y0 + (j + 1) * px - 0.5)
    for lx in (3, 18):                     # the two shine squares in each lens
        for k in range(2):
            xx, yy = x0 + (lx + k) * px, y0 + (2 + k) * px
            c.rect(xx, yy, xx + px - 0.5, yy + px - 0.5, v=0)


# ------------------------------------------------------------ timing helpers
def blink(t, times, half=0.08):
    k = 1.0
    for b in times:
        d = abs(t - b)
        if d < half:
            k = min(k, 0.12 + 0.88 * d / half)
    return k


def ease(x):
    x = min(1.0, max(0.0, x))
    return x * x * (3 - 2 * x)


def hop(t, t0, dur, h):
    x = (t - t0) / dur
    return -h * 4 * x * (1 - x) if 0 <= x <= 1 else 0.0


# ------------------------------------------------------------ the faces: name -> (seconds, draw(c, t) -> (dx, dy))
def f_idle(c, t):
    k = blink(t, [1.4, 4.2])
    bar(c, L, k=k), bar(c, R, k=k)


def f_idle2(c, t):                         # glance right, then left
    g = 22 * (ease((t - 0.6) / 0.25) - ease((t - 2.4) / 0.3) * 2 + ease((t - 4.0) / 0.25))
    k = blink(t, [3.3])
    bar(c, L + g, k=k), bar(c, R + g, k=k)


def f_calm(c, t):
    flat(c, L), flat(c, R)


def f_content(c, t):
    caret(c, L), caret(c, R)


def f_bored(c, t):
    k = blink(t, [2.0], half=0.25)
    bar(c, L, h=30, dy=12, k=k), bar(c, R, h=30, dy=12, k=k)
    c.line([(MID - 15, EY + 66), (MID + 15, EY + 66)], w=10)


def f_listen_in(c, t):
    k = 0.3 + 0.7 * ease(t / 0.4)
    c.dot(L, EY, 20 * k), c.dot(R, EY, 20 * k)


def f_listen(c, t):
    k = blink(t, [2.6])
    dot_eye(c, L, k=k), dot_eye(c, R, k=k)
    ph = (t % 1.2) / 1.2                   # sound waves appear one by one
    if ph > 0.2:
        c.arc(MID + 175, EY, 22, -50, 50, w=9)
    if ph > 0.5:
        c.arc(MID + 175, EY, 40, -50, 50, w=9)


def prompt(c, cursor=True, grow=1.0):
    chev(c, MID - 50, w=40 * grow, h=72 * grow)
    if cursor:
        c.line([(MID + 5, EY + 36), (MID + 75, EY + 36)])


def f_think_in(c, t):
    prompt(c, cursor=t > 0.5, grow=0.4 + 0.6 * ease(t / 0.35))


def f_think(c, t):
    prompt(c, cursor=(t % 1.0) < 0.55)


def f_nervous(c, t):
    k = blink(t, [1.0, 1.3])
    bar(c, L, h=48, k=k), bar(c, R, h=48, k=k)
    c.line([(MID - 30, EY + 66), (MID - 15, EY + 58), (MID, EY + 66), (MID + 15, EY + 58), (MID + 30, EY + 66)], w=8)
    s = (t % 1.6) / 1.6                    # sweat drop slides down
    c.line([(R + 50, EY - 44 + 40 * s), (R + 50, EY - 26 + 40 * s)], w=8)


def f_talk(c, t):
    k = blink(t, [2.2])
    bar(c, L, k=k), bar(c, R, k=k)
    r = 6 + 8 * abs(math.sin(t * math.pi / 0.26))
    c.ring(MID, EY + 70, r, w=8)


def f_idea(c, t):
    dot_eye(c, L, 18), dot_eye(c, R, 18)
    p = ease(t / 0.3)
    c.line([(MID, EY - 75 - 30 * p), (MID, EY - 75)], w=10)
    if p > 0.6:
        c.dot(MID, EY - 58, 6)


def f_happy(c, t):
    caret(c, L, w=60, h=34), caret(c, R, w=60, h=34)
    c.arc(MID, EY + 46, 22, 20, 160, w=9)


def f_excited(c, t):
    chev(c, L, True), chev(c, R, False)


def f_wink(c, t):                          # shades slide down into place
    shades(c, dy=-160 * (1 - ease(t / 0.9)))


def f_love(c, t):
    s = 1.0 + 0.15 * max(0.0, math.sin(t * 2 * math.pi / 0.8)) ** 4
    heart(c, L, s), heart(c, R, s)


def f_shy(c, t):
    flat(c, L, w=40, dy=0), flat(c, R, w=40, dy=0)
    for k in range(3):
        c.line([(L - 36 + 14 * k, EY + 50), (L - 26 + 14 * k, EY + 36)], w=6)
        c.line([(R - 10 + 14 * k, EY + 50), (R + 14 * k, EY + 36)], w=6)


def f_surprised(c, t):
    r = 16 + 10 * ease(t / 0.2)
    c.ring(L, EY, r), c.ring(R, EY, r)


def f_shock(c, t):
    c.ring(L, EY, 30), c.ring(R, EY, 30), c.ring(MID, EY + 78, 12, w=8)


def f_angry(c, t):
    slant(c, L, True, -1, dy=-40), slant(c, R, True, 1, dy=-40)
    bar(c, L, h=34, dy=10), bar(c, R, h=34, dy=10)


def f_sad(c, t):
    d = 6 * ease(t / 1.5)
    slant(c, L, False, -1, dy=-40 + d), slant(c, R, False, 1, dy=-40 + d)
    bar(c, L, h=34, dy=10 + d), bar(c, R, h=34, dy=10 + d)


def f_sob(c, t):
    for x in (L, R):
        c.line([(x - 28, EY - 26), (x + 28, EY - 26)]), c.line([(x, EY - 26), (x, EY + 40)])
        for j in range(2):                 # tears falling
            s = ((t / 0.9) + j * 0.5) % 1.0
            c.line([(x, EY + 60 + 70 * s), (x, EY + 72 + 70 * s)], w=7)


def f_sleep(c, t):
    flat(c, L, dy=10), flat(c, R, dy=10)
    for j, (size, x0) in enumerate(((26, R + 70), (36, R + 105))):
        s = ((t / 3.2) + j * 0.5) % 1.0
        if s < 0.85:
            c.text(x0 + 10 * s, EY - 40 - 70 * s, "z" if j == 0 else "Z", size)


#            name:      (seconds, draw, drift px, bob: (t0, dur, height) or None)
FACES = {
    "idle":      (4.8, f_idle, 5, None),
    "calm":      (4.8, f_calm, 5, None),
    "idle2":     (4.8, f_idle2, 4, None),
    "content":   (4.8, f_content, 5, None),
    "bored":     (4.8, f_bored, 5, None),
    "listen_in": (0.48, f_listen_in, 0, None),
    "listen":    (4.8, f_listen, 3, None),
    "think_in":  (0.96, f_think_in, 0, None),
    "think":     (4.0, f_think, 3, None),
    "nervous":   (3.2, f_nervous, 2, None),
    "talk":      (2.08, f_talk, 2, None),
    "idea":      (1.6, f_idea, 0, (0.0, 0.4, 12)),
    "happy":     (2.4, f_happy, 0, (0.2, 0.5, 18)),
    "excited":   (2.4, f_excited, 0, "bounce"),
    "wink":      (2.4, f_wink, 0, None),
    "love":      (2.4, f_love, 3, None),
    "shy":       (3.2, f_shy, 4, None),
    "surprised": (1.6, f_surprised, 0, (0.0, 0.3, 14)),
    "shock":     (1.6, f_shock, 0, "shake"),
    "angry":     (2.4, f_angry, 0, "tremble"),
    "sad":       (3.2, f_sad, 2, None),
    "sob":       (2.7, f_sob, 0, None),
    "sleep":     (6.4, f_sleep, 4, None),
}


def frame(name, t):
    dur, fn, drift, bob = FACES[name]
    c = C()
    fn(c, t)
    m = c.mask()
    ph = 2 * math.pi * t / dur             # one full drift loop per animation -> seamless
    dx, dy = drift * math.sin(ph), 0.6 * drift * math.sin(2 * ph)
    if bob == "bounce":
        dy += hop(t % 0.6, 0, 0.6, 14)
    elif bob == "shake":
        dx += 8 * math.sin(t * 60) * max(0.0, 1 - t / 0.5)
    elif bob == "tremble":
        dx += 2 * math.sin(t * 50)
    elif bob:
        dy += hop(t, *bob)
    m = m.transform(m.size, Image.Transform.AFFINE, (1, 0, -round(dx), 0, 1, -round(dy)), fillcolor=0)
    bg = BG_SLEEP if name == "sleep" else BG
    return Image.composite(Image.new("RGB", (W, H), INK), Image.new("RGB", (W, H), bg), m)


def save_gif(name):
    dur = FACES[name][0]
    n = max(1, int(round(dur * 1000 / DT)))
    port = [frame(name, i * DT / 1000).transpose(Image.Transpose.ROTATE_270) for i in range(n)]
    strip = Image.new("RGB", (len(port[::max(1, n // 12)]) * 280, 456))
    for i, fr in enumerate(port[::max(1, n // 12)]):
        strip.paste(fr, (i * 280, 0))
    pal = strip.quantize(colors=16, method=Image.Quantize.MEDIANCUT)
    q = [fr.quantize(palette=pal, dither=Image.Dither.NONE) for fr in port]
    frames, durs = [], []
    for fr in q:                           # a still stretch becomes one long frame
        if frames and fr.tobytes() == frames[-1].tobytes():
            durs[-1] += DT
        else:
            frames.append(fr)
            durs.append(DT)
    path = os.path.join(OUT, f"{name}.gif")
    frames[0].save(path, save_all=True, append_images=frames[1:], duration=durs, loop=0, disposal=1, optimize=False)
    return path, n


def stills_sheet():
    names = list(FACES)
    cols, pad, lab = 4, 10, 26
    rows = math.ceil(len(names) / cols)
    sheet = Image.new("RGB", (cols * (W + pad) + pad, rows * (H + lab + pad) + pad), (40, 40, 40))
    d = ImageDraw.Draw(sheet)
    f = ImageFont.truetype("/System/Library/Fonts/Menlo.ttc", 18)
    for i, n in enumerate(names):
        x, y = pad + (i % cols) * (W + pad), pad + (i // cols) * (H + lab + pad)
        t = {"wink": 2.0, "think_in": 0.9, "idea": 1.0, "listen_in": 0.45}.get(n, 0.0)
        sheet.paste(frame(n, t), (x, y + lab))
        d.text((x + 4, y + 3), n, font=f, fill=(220, 220, 220))
    sheet.save(os.path.join(HERE, "전체표정.png"))


if __name__ == "__main__":
    stills_sheet()
    if len(sys.argv) > 1 and sys.argv[1] == "stills":
        sys.exit(0)
    os.makedirs(OUT, exist_ok=True)
    info, total = {}, 0
    for name in sys.argv[1:] or list(FACES):
        path, n = save_gif(name)
        kb = os.path.getsize(path) // 1024
        total += kb
        info[name] = dict(frames=n, ms=n * DT, kb=kb)
        print(f"{name:10} {n:4} frames {n * DT:6} ms {kb:5} KB")
    json.dump(info, open(os.path.join(OUT, "info.json"), "w"), indent=1)
    print(f"total {total} KB")
