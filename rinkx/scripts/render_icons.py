#!/usr/bin/env python3
"""Resize the opaque 3D orange master to each platform's required icon size."""
import json
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'assets/branding/orange-half-3d.png'
RENDERER = shutil.which('magick')
if not RENDERER:
    raise SystemExit('Install ImageMagick to provide magick, then rerun this script.')


def render(target, size):
    subprocess.run([RENDERER, str(SOURCE), '-colorspace', 'sRGB', '-filter', 'Lanczos',
                    '-resize', f'{size}x{size}', '-alpha', 'off', f'PNG24:{target}'], check=True)


for platform in ['ios', 'macos']:
    catalog = ROOT / platform / 'Runner/Assets.xcassets/AppIcon.appiconset'
    for entry in json.loads((catalog / 'Contents.json').read_text())['images']:
        size = round(float(entry['size'].split('x')[0]) * float(entry['scale'].removesuffix('x')))
        render(catalog / entry['filename'], size)
for density, size in [('mdpi', 48), ('hdpi', 72), ('xhdpi', 96), ('xxhdpi', 144), ('xxxhdpi', 192)]:
    render(ROOT / f'android/app/src/main/res/mipmap-{density}/ic_launcher.png', size)
print('Rendered orange icons for iOS, Android and macOS.')
