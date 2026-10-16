#!/usr/bin/env python3
"""Render deterministic full-resolution demo image sequences with Catalyst.
Build first using Q3_BUILD_CONFIGURATION=Release script/build_and_run.sh --build-only.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / 'build/local-catalyst/DerivedData/Build/Products/Release-maccatalyst/Q3_RT.app'
BINARY = APP / 'Contents/MacOS/Q3_RT'
DEMOS = {'nv15demo': 'nv15', 'four': 'q3dm6'}


def atomic_json(path, value):
    temp = path.with_suffix('.tmp')
    temp.write_text(json.dumps(value, indent=2) + '\n')
    temp.replace(path)


def verify_frames(directory, expected, width, height, fps, samples):
    files = sorted(directory.glob('frame_*.png'))
    if len(files) != expected or expected == 0:
        raise RuntimeError(f'Frame count {len(files)} != expected {expected}')
    start = None
    for i, path in enumerate(files):
        if path.name != f'frame_{i:06d}.png':
            raise RuntimeError(f'Non-contiguous frames at {path.name}')
        with path.open('rb') as f:
            header = f.read(24)
        if header[:8] != b'\x89PNG\r\n\x1a\n' or struct.unpack('>II', header[16:24]) != (width, height):
            raise RuntimeError(f'Invalid PNG geometry: {path}')
        meta = json.loads(path.with_suffix('.json').read_text())
        if meta['frame'] != i or meta['samples'] != samples or meta['gpuStatus'] != 4:
            raise RuntimeError(f'Invalid frame metadata: {path}')
        if start is None:
            start = meta['serverTime']
        if meta['serverTime'] - start != i * 1000 // fps:
            raise RuntimeError(f'Demo timeline drift at {path}: {meta["serverTime"] - start}')
    return dict(frames=expected, width=width, height=height, timeline='verified rational 60-fps schedule', contiguous=True)


def collect_frames(staging, directory):
    # App writes within its sandbox. Host moves only completed PNG+metadata
    # pairs to Movies; same filesystem rename adds no second image copy.
    for meta in sorted(staging.glob('frame_*.json')):
        png = meta.with_suffix('.png')
        if not png.exists():
            raise RuntimeError(f'Missing staged image for {meta}')
        for source in (png, meta):
            target = directory / source.name
            if target.exists():
                raise RuntimeError(f'Refusing to overwrite {target}')
            shutil.move(str(source), str(target))
    status = staging / 'capture.json'
    if status.exists():
        atomic_json(directory / 'capture.json', json.loads(status.read_text()))


def run_demo(args, demo, digest):
    directory = args.output / demo
    directory.mkdir(parents=True, exist_ok=False)
    staging = Path.home() / 'Library/Containers/com.quake3ios.rt/Data/Documents/OfflineRenders' / str(uuid.uuid4())
    staging.mkdir(parents=True, exist_ok=False)
    command = ('set r_pbr_displacement_factor 1;set r_rt_trace_scale 1;set r_pbr_parallax_scale .02;'
               'set r_rt_normal_scale 1;set r_rt_gi 1;set r_rt_reflections 1;set r_rt_hdr 1;'
               'set r_rt_direct_scale 1;set r_rt_gamma 1.15;set r_rt_bloom .35;set r_rt_ambient .08;'
               'set r_rt_lightmap_scale 1;set r_rt_debug_view 0;set r_rt_debug_gbuffer 0;'
               'set r_postprocess_autoexposure 0;set r_postprocess_intensity 1;'
               'set r_postprocess_tonemap 0;set r_postprocess_gamma 1;set r_rt_taa 1;set r_rt_denoise 0;'
               'set r_rt_perf_hud 0;set r_metal_frame_diag 0;developer 0;con_notifytime 0;'
               'cg_draw2D 1;cg_drawGun 1;cg_drawFPS 0;cg_fov 90;sensitivity 0;in_joystick 0;'
               'fixedtime 16;timescale 1;timedemo 0;cl_timeNudge 0;com_maxfps 0;com_maxfpsUnfocused 0;'
               'set nextdemo "";-scores;demo ' + demo)
    if args.hide_hud:
        command = command.replace('cg_draw2D 1;cg_drawGun 1;', 'cg_draw2D 0;cg_drawGun 0;')
    expected_map = args.map or DEMOS[demo]
    if len(command.encode()) > 1022:
        raise RuntimeError('Launch command too long')
    env = {k: v for k, v in os.environ.items() if not k.startswith(('Q3_', 'MTL_'))}
    overrides = dict(Q3_LAUNCH_COMMAND=command, Q3_OFFLINE_DIR=str(staging),
        Q3_OFFLINE_DEMO=demo, Q3_OFFLINE_EXPECT_MAP=expected_map, Q3_OFFLINE_FPS='60',
        Q3_OFFLINE_WIDTH=str(args.width), Q3_OFFLINE_HEIGHT=str(args.height),
        Q3_OFFLINE_SAMPLES=str(args.samples), Q3_OFFLINE_LIMIT=str(args.limit),
        Q3_RT_MIX='1', Q3_UPSCALE_QUALITY='native', Q3_FRAME_INTERPOLATION='off',
        Q3_TELEMETRY_HOST='127.0.0.1', Q3_RT_REACTIVE_FX='0',
        MTL_DEBUG_LAYER='1' if args.validate else '0',
        MTL_SHADER_VALIDATION='1' if args.validate else '0')
    env.update(overrides)
    if hashlib.sha256(BINARY.read_bytes()).hexdigest() != digest:
        raise RuntimeError('Renderer binary changed during batch; refusing mixed-build output')
    manifest = dict(demo=demo, expected_map=expected_map, environment=overrides,
                    binary=str(BINARY), binary_sha256=digest, started=time.time())
    atomic_json(directory / 'launch.json', manifest)
    with (directory / 'render.log').open('w') as log:
        proc = subprocess.Popen([str(BINARY), '-ApplePersistenceIgnoreState', 'YES'],
                                env=env, cwd=ROOT, stdin=subprocess.DEVNULL,
                                stdout=log, stderr=subprocess.STDOUT)
        manifest['pid'] = proc.pid
        atomic_json(directory / 'launch.json', manifest)
        print(f'Rendering {demo}: PID {proc.pid}, {directory}', flush=True)
        last_stamp = None
        last_progress = time.monotonic()
        try:
            while proc.poll() is None:
                time.sleep(5)
                collect_frames(staging, directory)
                status_path = staging / 'capture.json'
                if status_path.exists():
                    stamp = status_path.stat().st_mtime_ns
                    if stamp != last_stamp:
                        last_stamp, last_progress = stamp, time.monotonic()
                if time.monotonic() - last_progress > 600:
                    raise RuntimeError('No completed-frame progress for 10 minutes')
        except BaseException:
            proc.terminate()
            try: proc.wait(timeout=10)
            except subprocess.TimeoutExpired: proc.kill(); proc.wait()
            raise
    collect_frames(staging, directory)
    if proc.returncode:
        raise RuntimeError(f'{demo} renderer exited {proc.returncode}; see {directory / "render.log"}')
    status = json.loads((directory / 'capture.json').read_text())
    wanted = 'preview-complete' if args.limit else 'complete'
    if status['status'] != wanted:
        raise RuntimeError(f'{demo}: unexpected completion: {status}')
    verification = verify_frames(directory, status['frames'], args.width, args.height, 60, args.samples)
    atomic_json(directory / 'verified.json', verification)
    (staging / 'capture.json').unlink()
    staging.rmdir()
    if not args.no_video:
        ffmpeg = shutil.which('ffmpeg')
        if not ffmpeg:
            raise RuntimeError('ffmpeg unavailable (frames are complete)')
        with (directory / 'encode.log').open('w') as log:
            subprocess.run([ffmpeg, '-nostdin', '-v', 'warning', '-n', '-framerate', '60',
                '-start_number', '0', '-i', str(directory / 'frame_%06d.png'),
                '-frames:v', str(status['frames']), '-c:v', 'libx264', '-preset', 'slow',
                '-crf', '16', '-pix_fmt', 'yuv420p', '-movflags', '+faststart',
                str(directory / (demo + '-60fps.mp4'))], check=True, stdout=log, stderr=subprocess.STDOUT)
    print(f'Finished {demo}: {status["frames"]} frames, {status["videoSeconds"]:.3f}s', flush=True)
    return dict(demo=demo, directory=str(directory), **verification)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--demo', default='both', help='Demo name, or both bundled demos')
    parser.add_argument('--map', help='Expected map (required for a custom demo)')
    parser.add_argument('--hide-hud', action='store_true', help='Hide HUD and first-person weapon')
    parser.add_argument('--width', type=int, default=2868)
    parser.add_argument('--height', type=int, default=1320)
    parser.add_argument('--samples', type=int, default=32)
    parser.add_argument('--limit', type=int, default=0, help='Preview frame count; 0 renders until demo EOF')
    parser.add_argument('--validate', action='store_true')
    parser.add_argument('--no-video', action='store_true')
    args = parser.parse_args()
    if not all(c.isalnum() or c in '_-' for c in args.demo):
        parser.error('Demo name must contain only letters, numbers, underscores or hyphens')
    if args.demo not in ['both', *DEMOS] and not args.map:
        parser.error('Custom demos require --map')
    if args.demo == 'both' and args.map:
        parser.error('--map requires a single --demo')
    if not (1 <= args.width <= 8192 and 1 <= args.height <= 8192 and 1 <= args.samples <= 1024 and args.limit >= 0):
        parser.error('Invalid capture dimensions, samples, or limit')
    args.output = args.output.expanduser().resolve()
    args.output.mkdir(parents=True, exist_ok=True)
    if (args.output / 'batch.json').exists():
        parser.error('Output already contains a batch; choose a fresh directory')
    if not BINARY.is_file():
        parser.error('Build Catalyst Release with script/build_and_run.sh --build-only first')
    digest = hashlib.sha256(BINARY.read_bytes()).hexdigest()
    batch = dict(status='rendering', started=time.time(), results=[])
    atomic_json(args.output / 'batch.json', batch)
    awake = subprocess.Popen(['/usr/bin/caffeinate', '-di', '-w', str(os.getpid())])
    try:
        for demo in (list(DEMOS) if args.demo == 'both' else [args.demo]):
            batch['results'].append(run_demo(args, demo, digest))
            atomic_json(args.output / 'batch.json', batch)
        batch['status'] = 'complete'
    except BaseException as error:
        batch.update(status='failed', error=str(error))
        raise
    finally:
        batch['finished'] = time.time()
        atomic_json(args.output / 'batch.json', batch)
        awake.terminate()


if __name__ == '__main__':
    main()
