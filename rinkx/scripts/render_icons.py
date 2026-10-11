#!/usr/bin/env python3
"""Render the editable orange icon with librsvg's rsvg-convert (no resizing loss)."""
import json
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'assets/branding/orange-half.svg'
RENDERER = shutil.which('rsvg-convert')
if not RENDERER:
    raise SystemExit('Install librsvg to provide rsvg-convert, then rerun this script.')


def render(target, size):
    subprocess.run([RENDERER, '--width', str(size), '--height', str(size), '--output', str(target), str(SOURCE)], check=True)


for platform in ['ios', 'macos']:
    catalog = ROOT / platform / 'Runner/Assets.xcassets/AppIcon.appiconset'
    for entry in json.loads((catalog / 'Contents.json').read_text())['images']:
        size = round(float(entry['size'].split('x')[0]) * float(entry['scale'].removesuffix('x')))
        render(catalog / entry['filename'], size)
for density, size in [('mdpi', 48), ('hdpi', 72), ('xhdpi', 96), ('xxhdpi', 144), ('xxxhdpi', 192)]:
    render(ROOT / f'android/app/src/main/res/mipmap-{density}/ic_launcher.png', size)
print('Rendered orange icons for iOS, Android and macOS.')
