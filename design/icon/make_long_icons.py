"""把「龙」字金色原图按猛人学习 design/recolor_icon.py 与 recolor_full.py 完全相同的算法换色，
输出与「猛字图标」文件夹一一对应的龙字图标。"""
import shutil
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

SRC = Path(sys.argv[1])
OUT = Path(sys.argv[2])
OUT.mkdir(parents=True, exist_ok=True)
ICO_SIZES = [(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)]

src = Image.open(SRC).convert('RGB')
assert src.size == (1024, 1024), src.size
S = src.size[0]
rgb = np.asarray(src).astype(np.float32) / 255
hsv = np.asarray(src.convert('HSV')).astype(np.float32) / 255
sat, val = hsv[..., 1], hsv[..., 2]
lum = rgb @ np.array([0.299, 0.587, 0.114], dtype=np.float32)


def smooth(x, a, b):
    t = np.clip((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)


gold = np.maximum(smooth(val, 0.20, 0.46) * smooth(sat, 0.28, 0.52), smooth(val, 0.72, 0.9))
gold = np.asarray(Image.fromarray((gold * 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(1.2))).astype(np.float32) / 255

mask = Image.new('L', (S, S), 0)
ImageDraw.Draw(mask).rounded_rectangle((4, 4, S - 5, S - 5), int(S * 0.165), fill=255)
mask = mask.filter(ImageFilter.GaussianBlur(1.5))


def gradient_map(l, stops):
    xs = np.array([s[0] for s in stops], dtype=np.float32)
    out = np.zeros(l.shape + (3,), dtype=np.float32)
    for c in range(3):
        out[..., c] = np.interp(l, xs, np.array([s[1][c] for s in stops], dtype=np.float32) / 255)
    return out


def finish(arr):
    res = Image.new('RGBA', (S, S), (0, 0, 0, 0))
    res.paste(Image.fromarray((np.clip(arr, 0, 1) * 255).astype(np.uint8)), (0, 0), mask)
    return res


# recolor_icon.py：只换背景，字保持金色
def recolor_bg(stops, gold_boost=1.0):
    tinted = gradient_map(np.clip(lum * 1.15, 0, 1), stops)
    g = gold[..., None]
    return finish(tinted * (1 - g) + np.clip(rgb * gold_boost, 0, 1) * g)


# recolor_full.py：字、龙、边框和背景整体换色
def recolor_full(metal, bg):
    m = gradient_map(np.clip((lum - 0.08) / 0.88, 0, 1), metal)
    b = gradient_map(np.clip(lum * 1.15, 0, 1), bg)
    g = gold[..., None]
    return finish(b * (1 - g) + m * g)


SILVER = [(0, (40, 44, 52)), (0.4, (130, 140, 156)), (0.75, (215, 224, 236)), (1, (255, 255, 255))]
JADE = [(0, (6, 40, 24)), (0.4, (40, 160, 90)), (0.75, (140, 240, 170)), (1, (235, 255, 240))]
RUBY = [(0, (60, 4, 10)), (0.4, (200, 30, 40)), (0.75, (255, 120, 100)), (1, (255, 230, 220))]
AMETHYST = [(0, (40, 10, 60)), (0.4, (160, 80, 230)), (0.75, (225, 180, 255)), (1, (250, 240, 255))]
INK = [(0, (4, 4, 6)), (0.35, (24, 24, 28)), (0.75, (80, 80, 90)), (1, (210, 210, 220))]
FOREST = [(0, (2, 12, 8)), (0.35, (8, 50, 32)), (0.75, (50, 120, 80)), (1, (200, 240, 215))]
PURPLE = [(0, (10, 3, 20)), (0.35, (50, 16, 85)), (0.75, (120, 80, 180)), (1, (230, 210, 255))]
CRIMSON = [(0, (20, 2, 4)), (0.35, (110, 12, 16)), (0.75, (190, 50, 40)), (1, (255, 190, 170))]

made = {}
# 与「猛-1..4」相同：1024 PNG + ICO
for name, stops in [
    ('龙-1-朱砂红', [(0, (18, 2, 4)), (0.35, (110, 12, 16)), (0.75, (200, 50, 40)), (1, (255, 190, 170))]),
    ('龙-2-帝王紫', [(0, (12, 4, 22)), (0.35, (70, 22, 112)), (0.75, (150, 95, 210)), (1, (230, 210, 255))]),
    ('龙-3-深海蓝', [(0, (2, 8, 22)), (0.35, (14, 48, 120)), (0.75, (70, 140, 220)), (1, (210, 235, 255))]),
    ('龙-4-翡翠绿', [(0, (2, 16, 12)), (0.35, (8, 80, 56)), (0.75, (60, 170, 120)), (1, (210, 255, 230))]),
]:
    im = recolor_bg(stops, 1.05)
    im.save(OUT / f'{name}.png')
    im.save(OUT / f'{name}.ico', sizes=ICO_SIZES)
    made[name] = im

# 与「猛-整体换色-*」相同：512 PNG + ICO
for name, metal, bg in [
    ('龙-整体换色-2-翡翠', JADE, FOREST),
    ('龙-整体换色-4-紫晶', AMETHYST, PURPLE),
    ('龙-整体换色-6-红宝石', RUBY, INK),
    ('龙-整体换色-8-银白红底', SILVER, CRIMSON),
]:
    im = recolor_full(metal, bg)
    im.resize((512, 512), Image.LANCZOS).save(OUT / f'{name}.png')
    im.save(OUT / f'{name}.ico', sizes=ICO_SIZES)
    made[name] = im

if len(sys.argv) > 3:  # 软件用的 1024 红宝石源图
    made['龙-整体换色-6-红宝石'].save(sys.argv[3])
shutil.copyfile(SRC, OUT / '龙字图标.jpg')

# 预览图
cols = 4
sheet = Image.new('RGB', (cols * 260, 2 * 260), (24, 24, 27))
for i, im in enumerate(made.values()):
    t = im.resize((240, 240), Image.LANCZOS)
    sheet.paste(t, ((i % cols) * 260 + 10, (i // cols) * 260 + 10), t)
sheet.save(Path(__file__).parent / 'long-preview.png')
print('done', len(made))
