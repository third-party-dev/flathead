#!/usr/bin/env python3
"""Render demo/flathead.cast (asciicast v2) to an animated GIF and a PNG.

    python3 demo/render.py [CAST [GIF [PNG]]]      (needs Pillow; DejaVu Sans Mono)

A deliberately small terminal model: printable text, \\r \\n \\b, SGR colours
(0, 1, 2, 30-37, 90-97, 39) and clear screen. That is all the recording uses;
anything else is ignored. The PNG is the last screen of the recording.
"""
import json
import re
import sys

from PIL import Image, ImageDraw, ImageFont

CAST = sys.argv[1] if len(sys.argv) > 1 else "demo/flathead.cast"
GIF = sys.argv[2] if len(sys.argv) > 2 else "demo/flathead.gif"
PNG = sys.argv[3] if len(sys.argv) > 3 else "demo/flathead.png"
FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"
FONT_BOLD = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf"
SIZE = 15
FPS = 10
MAX_HOLD = 1.6       # seconds; longer idle stretches are shortened
END_HOLD = 4.0
PAD = 14

BG, FG = (30, 30, 46), (205, 214, 244)
ANSI = {30: (69, 71, 90), 31: (243, 139, 168), 32: (166, 227, 161), 33: (249, 226, 175),
        34: (137, 180, 250), 35: (245, 194, 231), 36: (148, 226, 213), 37: (186, 194, 222)}

lines = open(CAST).read().splitlines()
hdr = json.loads(lines[0])
COLS, ROWS = hdr["width"], hdr["height"]
events = [json.loads(x) for x in lines[1:]]
events = [(t, d) for t, k, d in events if k == "o"]

font = ImageFont.truetype(FONT, SIZE)
bold = ImageFont.truetype(FONT_BOLD, SIZE)
CW = round(font.getlength("M"))
CH = SIZE + 4
W, H = COLS * CW + 2 * PAD, ROWS * CH + 2 * PAD


class Screen:
    def __init__(self, rows=None):
        self.rows = rows or ROWS
        self.clear()
        self.attr = (FG, False, False)  # colour, bold, dim

    def clear(self):
        self.grid = [[(" ", (FG, False, False)) for _ in range(COLS)] for _ in range(self.rows)]
        self.r = self.c = 0

    def newline(self):
        self.r += 1
        if self.r >= self.rows:
            self.grid.pop(0)
            self.grid.append([(" ", (FG, False, False)) for _ in range(COLS)])
            self.r = self.rows - 1

    def put(self, ch):
        if self.c >= COLS:
            self.c = 0
            self.newline()
        self.grid[self.r][self.c] = (ch, self.attr)
        self.c += 1

    def sgr(self, params):
        col, b, d = self.attr
        for p in params or [0]:
            if p == 0:
                col, b, d = FG, False, False
            elif p == 1:
                b = True
            elif p == 2:
                d = True
            elif 30 <= p <= 37:
                col = ANSI[p]
            elif 90 <= p <= 97:
                col = ANSI[p - 60]
            elif p == 39:
                col = FG
        self.attr = (col, b, d)

    def feed(self, s):
        i = 0
        while i < len(s):
            ch = s[i]
            if ch == "\x1b":
                m = re.compile(r"\x1b\[([0-9;?]*)([A-Za-z])").match(s, i)
                if m:
                    params = [int(x) for x in m.group(1).replace("?", "").split(";") if x]
                    f = m.group(2)
                    if f == "m":
                        self.sgr(params)
                    elif f == "J" and (params or [0])[0] in (2, 3):
                        self.clear()
                    elif f == "H":
                        self.r = self.c = 0
                    i = m.end()
                    continue
                i += 2
                continue
            if ch == "\r":
                self.c = 0
            elif ch == "\n":
                self.newline()
            elif ch == "\b":
                self.c = max(0, self.c - 1)
            elif ch >= " ":
                self.put(ch)
            i += 1

    def key(self):
        return tuple(tuple(row) for row in self.grid)

    def used_rows(self):
        n = 0
        for y, row in enumerate(self.grid):
            if any(ch != " " for ch, _ in row):
                n = y + 1
        return n

    def image(self, rows=None):
        rows = rows or self.rows
        img = Image.new("RGB", (W, rows * CH + 2 * PAD), BG)
        d = ImageDraw.Draw(img)
        for y, row in enumerate(self.grid[:rows]):
            for x, (ch, (col, b, dim)) in enumerate(row):
                if ch != " ":
                    if dim:
                        col = tuple(int(v * 0.7 + bgc * 0.3) for v, bgc in zip(col, BG))
                    d.text((PAD + x * CW, PAD + y * CH), ch, font=bold if b else font, fill=col)
        return img


scr = Screen()
frames, durations = [], []
t_end = events[-1][0]
tick = 0.0
i = 0
last_key, last_t = None, 0.0
while tick <= t_end + 1e-9:
    while i < len(events) and events[i][0] <= tick:
        scr.feed(events[i][1])
        i += 1
    k = scr.key()
    if k != last_key:
        if frames:
            durations[-1] = min(MAX_HOLD, max(1 / FPS, tick - last_t))
        frames.append(scr.image())
        durations.append(1 / FPS)
        last_key, last_t = k, tick
    tick += 1 / FPS
# whatever the last tick did not reach
while i < len(events):
    scr.feed(events[i][1])
    i += 1
if scr.key() != last_key:
    frames.append(scr.image())
    durations.append(END_HOLD)
durations[-1] = END_HOLD

# PNG: the whole session on one tall canvas, no scrolling
full = Screen(rows=400)
for _, d in events:
    full.feed(d)
full.image(rows=full.used_rows() + 1).save(PNG, optimize=True)
pal = [f.quantize(colors=48, method=Image.Quantize.MEDIANCUT, dither=Image.Dither.NONE) for f in frames]
pal[0].save(GIF, save_all=True, append_images=pal[1:], duration=[int(d * 1000) for d in durations],
            loop=0, optimize=True, disposal=1)
print(f"{GIF}: {len(frames)} frames, {sum(durations):.0f}s, {W}x{H}")
print(f"{PNG}: whole session, {full.used_rows()} lines")
