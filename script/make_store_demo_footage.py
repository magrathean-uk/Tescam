#!/usr/bin/env python3
"""Create synthetic six-camera road footage for App Store and design captures.

Every frame is drawn by FFmpeg's `geq` filter from a few formulas: a sky gradient,
distant hills, a three-lane road in perspective with moving lane markings, and a
car ahead of and behind the vehicle. Each camera gets its own viewpoint. Nothing
comes from real footage, so there are no people, number plates, places or brands.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess
import sys

WIDTH, HEIGHT, FPS = 960, 540, 15

# name: (horizon as a fraction of the height, road centre as a fraction of the width,
#        marking direction: +1 towards the camera, -1 away,
#        car: ('ahead' | 'behind', lane offset in road half-widths) or None, hill phase, sky tint)
CAMERAS = {
    'front': (0.46, 0.50, 1, ('ahead', 0.0), 0.0, (0, 0, 0)),
    'back': (0.48, 0.50, -1, ('behind', 0.0), 2.1, (-8, -6, -4)),
    'left': (0.40, 0.92, -1, ('behind', -0.666), 4.2, (4, 2, -6)),
    'right': (0.40, 0.08, -1, ('behind', 0.666), 1.3, (4, 2, -6)),
    'left_pillar': (0.42, 0.80, 1, None, 5.0, (-4, 0, 6)),
    'right_pillar': (0.42, 0.20, 1, None, 3.3, (-4, 0, 6)),
}


def channel(index: int, horizon: float, centre: float, direction: int,
            car: tuple[str, float] | None, hill_phase: float, tint: tuple[int, int, int]) -> str:
    """One colour channel of the scene as an FFmpeg expression."""
    sky_top, sky_low = (88, 138, 206)[index] + tint[index], (196, 214, 232)[index] + tint[index]
    hill = (72, 96, 104)[index]
    grass_near, grass_far = (64, 104, 58)[index], (120, 146, 120)[index]
    asphalt_near, asphalt_far = (54, 57, 62)[index], (128, 134, 144)[index]
    paint = (236, 236, 228)[index]
    kind, lane = car if car is not None else ('ahead', 0.0)
    body = (40, 46, 58)[index] if kind == 'ahead' else (180, 184, 190)[index]
    lamp = (214, 36, 30)[index] if kind == 'ahead' else (255, 244, 196)[index]

    hy = f'(H*{horizon})'
    # 0: depth 0..1 below the horizon, 1: distance, 2: lateral position (road edges at +-1).
    setup = (
        f'st(0,(Y-{hy})/(H-{hy}));'
        f'st(1,1/max(ld(0),0.02));'
        f'st(2,(X-W*{centre})/(max(ld(0),0.002)*W*0.85));'
    )
    sky = f'({sky_top}+({sky_low}-{sky_top})*Y/{hy})'
    hills = f'gt(Y,{hy}-H*0.05*(0.55+0.45*sin(X/W*9+{hill_phase})))'
    edge = 'between(abs(ld(2)),0.92,0.97)'
    dash_phase = f'mod(ld(1)*1.4{"+" if direction > 0 else "-"}T*4+1000,2)'
    dashes = f'lt(abs(abs(ld(2))-0.333),0.022)*lt({dash_phase},1)'
    road = f'lt(abs(ld(2)),1)'
    fade = 'min(1,ld(0)*2.2)'
    asphalt = f'({asphalt_far}+({asphalt_near}-{asphalt_far})*{fade})'
    grass = f'({grass_far}+({grass_near}-{grass_far})*{fade})'
    ground = f'if({road},if({edge}+{dashes},{paint},{asphalt}),{grass})'
    scene = f'if(lt(Y,{hy}),if({hills},{hill},{sky}),{ground})'

    if car is not None:
        # 3: car distance, 4: its depth, 5: half width (px), 6: bottom row, 7: height, 8: centre x.
        car_setup = (
            f'st(3,{"7+2*sin(T*0.35)" if kind == "ahead" else ("9+1.5*sin(T*0.3+1)" if lane == 0 else "3.6+1.1*sin(T*0.3+1)")});'
            f'st(4,1/ld(3));'
            f'st(5,0.666*0.5*0.82*ld(4)*W*0.85);'
            f'st(6,{hy}+ld(4)*(H-{hy}));'
            f'st(7,ld(5)*1.45);'
            f'st(8,W*{centre}+({lane})*ld(4)*W*0.85);'
        )
        inside = 'between(X,ld(8)-ld(5),ld(8)+ld(5))*between(Y,ld(6)-ld(7),ld(6))'
        lamps = ('between(Y,ld(6)-ld(7)*0.5,ld(6)-ld(7)*0.3)'
                 '*gt(abs(X-ld(8)),ld(5)*0.62)')
        window = 'between(Y,ld(6)-ld(7)*0.95,ld(6)-ld(7)*0.62)*lt(abs(X-ld(8)),ld(5)*0.78)'
        glass = (120, 136, 156)[index]
        scene = f'if({inside},if({lamps},{lamp},if({window},{glass},{body})),{scene})'
        setup += car_setup

    return f"{setup}clip({scene},0,255)"


def make_clip(path: Path, camera: str, seconds: int) -> None:
    horizon, centre, direction, car, hill_phase, tint = CAMERAS[camera]
    expressions = [channel(i, horizon, centre, direction, car, hill_phase, tint) for i in range(3)]
    graph = (f"color=c=black:s={WIDTH}x{HEIGHT}:r={FPS}:d={seconds},format=gbrp,"
             f"geq=r='{expressions[0]}':g='{expressions[1]}':b='{expressions[2]}'")
    subprocess.run([
        'ffmpeg', '-nostdin', '-hide_banner', '-loglevel', 'error', '-n',
        '-f', 'lavfi', '-i', graph, '-an', '-c:v', 'libx264', '-preset', 'medium',
        '-crf', '20', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', str(path),
    ], check=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path, help='new directory outside any Git checkout; parent must exist')
    parser.add_argument('--seconds', type=int, default=20, help='length of each event clip (default 20)')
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

    # Two saved events ten seconds apart, so the timeline shows a real gap.
    for start, trigger, reason in [(0, 6, 'user_interaction_honk'),
                                   (args.seconds + 10, args.seconds + 16, 'sentry_aware_object_detection')]:
        stamp = f'2026-06-12_10-{start // 60:02d}-{start % 60:02d}'
        folder = destination / 'SavedClips' / stamp
        folder.mkdir(parents=True)
        (folder / 'event.json').write_text(json.dumps({
            'timestamp': f'2026-06-12T10:{trigger // 60:02d}:{trigger % 60:02d}',
            'city': 'Demo Road', 'street': 'Sample route', 'reason': reason,
        }, indent=2) + '\n', encoding='utf-8')
        for camera in CAMERAS:
            make_clip(folder / f'{stamp}-{camera}.mp4', camera, args.seconds)
    print(f'Created synthetic road footage in {destination}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
