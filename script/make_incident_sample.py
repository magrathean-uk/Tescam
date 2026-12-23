#!/usr/bin/env python3
"""Create small, entirely synthetic Tesla-shaped acceptance footage."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess
import sys

WIDTH, HEIGHT, FPS, DURATION = 320, 180, 5, 12
# A tiny built-in font avoids depending on FFmpeg's optional drawtext filter.
FONT = {
    'A': '01110/10001/10001/11111/10001/10001/10001',
    'B': '11110/10001/10001/11110/10001/10001/11110',
    'C': '01111/10000/10000/10000/10000/10000/01111',
    'D': '11110/10001/10001/10001/10001/10001/11110',
    'E': '11111/10000/10000/11110/10000/10000/11111',
    'F': '11111/10000/10000/11110/10000/10000/10000',
    'G': '01111/10000/10000/10111/10001/10001/01111',
    'H': '10001/10001/10001/11111/10001/10001/10001',
    'I': '11111/00100/00100/00100/00100/00100/11111',
    'K': '10001/10010/10100/11000/10100/10010/10001',
    'L': '10000/10000/10000/10000/10000/10000/11111',
    'M': '10001/11011/10101/10101/10001/10001/10001',
    'N': '10001/11001/10101/10011/10001/10001/10001',
    'O': '01110/10001/10001/10001/10001/10001/01110',
    'P': '11110/10001/10001/11110/10000/10000/10000',
    'R': '11110/10001/10001/11110/10100/10010/10001',
    'S': '01111/10000/10000/01110/00001/00001/11110',
    'T': '11111/00100/00100/00100/00100/00100/00100',
    'U': '10001/10001/10001/10001/10001/10001/01110',
    'Y': '10001/10001/01010/00100/00100/00100/00100',
    '0': '01110/10001/10011/10101/11001/10001/01110',
    '1': '00100/01100/00100/00100/00100/00100/01110',
    '2': '01110/10001/00001/00010/00100/01000/11111',
    '3': '11110/00001/00001/01110/00001/00001/11110',
    '4': '00010/00110/01010/10010/11111/00010/00010',
    '5': '11111/10000/10000/11110/00001/00001/11110',
    '6': '01110/10000/10000/11110/10001/10001/01110',
    '7': '11111/00001/00010/00100/01000/01000/01000',
    '8': '01110/10001/10001/01110/10001/10001/01110',
    '9': '01110/10001/10001/01111/00001/00001/01110',
    ':': '00000/00100/00100/00000/00100/00100/00000',
    ' ': '00000/00000/00000/00000/00000/00000/00000',
}


def rectangle(frame: bytearray, x: int, y: int, width: int, height: int, colour: bytes) -> None:
    row = colour * width
    for line in range(y, y + height):
        start = (line * WIDTH + x) * 3
        frame[start:start + width * 3] = row


def text(frame: bytearray, value: str, x: int, y: int) -> None:
    for character in value:
        for row, pixels in enumerate(FONT[character].split('/')):
            for column, pixel in enumerate(pixels):
                if pixel == '1':
                    rectangle(frame, x + column * 2, y + row * 2, 2, 2, b'\xff\xff\xff')
        x += 12


def make_clip(path: Path, camera: str, start_second: int, colour: bytes) -> None:
    process = subprocess.Popen([
        'ffmpeg', '-nostdin', '-hide_banner', '-loglevel', 'error', '-n',
        '-f', 'rawvideo', '-pixel_format', 'rgb24', '-video_size', f'{WIDTH}x{HEIGHT}',
        '-framerate', str(FPS), '-i', 'pipe:0', '-an', '-c:v', 'libx264',
        '-pix_fmt', 'yuv420p', str(path),
    ], stdin=subprocess.PIPE)
    try:
        assert process.stdin is not None
        for number in range(FPS * DURATION):
            frame = bytearray(b'\x14\x1c\x30' * WIDTH * HEIGHT)
            rectangle(frame, 0, 125, WIDTH, 55, b'\x2b\x3c\x40')
            rectangle(frame, 20 + (number * 4) % 260, 95, 32, 24, colour)
            text(frame, camera.replace('_', ' ').upper(), 10, 10)
            text(frame, f'FRAME {number:03d}', 10, 32)
            text(frame, f'TIME 00:00:{start_second + number // FPS:02d}', 10, 54)
            process.stdin.write(frame)
        process.stdin.close()
        if process.wait() != 0:
            raise RuntimeError(f'FFmpeg failed for {path}')
    except BaseException:
        if process.stdin and not process.stdin.closed:
            process.stdin.close()
        process.wait()
        raise


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path, help='new directory outside any Git checkout; parent must exist')
    args = parser.parse_args()
    destination = args.destination.absolute()
    parent = destination.parent.resolve(strict=True)
    check = subprocess.run(['git', '-C', str(parent), 'rev-parse', '--show-toplevel'],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if check.returncode == 0:
        parser.error('destination must be outside a Git checkout')
    destination = parent / destination.name
    try:
        destination.mkdir()  # exclusive: do not replace or merge existing content
    except FileExistsError:
        parser.error(f'destination already exists: {destination}')

    cases = {
        'four-camera': ['front', 'back', 'left_repeater', 'right_repeater'],
        'six-camera': ['front', 'back', 'left_repeater', 'right_repeater', 'left_pillar', 'right_pillar'],
    }
    colours = [b'\xf0\x60\x50', b'\x50\xb0\xf0', b'\xf0\xb0\x40',
               b'\x80\xd0\x70', b'\xc0\x80\xe0', b'\x40\xd0\xc0']
    for case, cameras in cases.items():
        for second, trigger, reason in [(0, 6, 'user_interaction_honk'),
                                        (20, 26, 'sentry_aware_object_detection')]:
            folder = destination / case / 'SavedClips' / f'2026-01-01_00-00-{second:02d}'
            folder.mkdir(parents=True)
            (folder / 'event.json').write_text(json.dumps({
                'timestamp': f'2026-01-01T00:00:{trigger:02d}', 'reason': reason,
            }, indent=2) + '\n', encoding='utf-8')
            # The second event deliberately has one missing angle.
            for index, camera in enumerate(cameras if second == 0 else cameras[:-1]):
                make_clip(folder / f'2026-01-01_00-00-{second:02d}-{camera}.mp4',
                          camera, second, colours[index])
    print(f'Created synthetic samples in {destination}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
