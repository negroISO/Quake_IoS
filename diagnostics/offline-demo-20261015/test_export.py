"""Exercise frame completeness, timing drift, and safe collector failures."""
import importlib.util
import json
from pathlib import Path
import struct
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('export', Path(__file__).resolve().parents[2] / 'script/render_offline_demos.py')
export = importlib.util.module_from_spec(spec)
spec.loader.exec_module(export)


class ExportTests(unittest.TestCase):
    def write_frame(self, directory, i, time_ms=None):
        path = directory / f'frame_{i:06d}.png'
        path.write_bytes(b'\x89PNG\r\n\x1a\n' + b'\0' * 8 + struct.pack('>II', 2868, 1320))
        path.with_suffix('.json').write_text(json.dumps(dict(frame=i, samples=32, gpuStatus=4,
            serverTime=10000 + i * 1000 // 60 if time_ms is None else time_ms)))

    def test_full_second_rational_schedule(self):
        with tempfile.TemporaryDirectory() as temp:
            p = Path(temp)
            for i in range(61): self.write_frame(p, i)
            self.assertEqual(export.verify_frames(p, 61, 2868, 1320, 60, 32)['frames'], 61)
            self.write_frame(p, 60, time_ms=10960)
            with self.assertRaisesRegex(RuntimeError, 'timeline drift'):
                export.verify_frames(p, 61, 2868, 1320, 60, 32)

    def test_missing_and_wrong_resolution_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            p = Path(temp)
            self.write_frame(p, 0)
            self.write_frame(p, 2)
            with self.assertRaisesRegex(RuntimeError, 'Non-contiguous'):
                export.verify_frames(p, 2, 2868, 1320, 60, 32)
            with self.assertRaisesRegex(RuntimeError, 'geometry'):
                export.verify_frames(p, 2, 1920, 1080, 60, 32)

    def test_collector_waits_for_metadata_and_refuses_overwrite(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); src = root/'src'; dst = root/'dst'
            src.mkdir(); dst.mkdir()
            self.write_frame(src, 0)
            pending = src/'frame_000001.png'; pending.write_bytes(b'not committed')
            export.collect_frames(src, dst)
            self.assertTrue((dst/'frame_000000.png').exists())
            self.assertTrue(pending.exists())
            self.write_frame(src, 0)
            with self.assertRaisesRegex(RuntimeError, 'overwrite'):
                export.collect_frames(src, dst)
            self.assertTrue((src/'frame_000000.png').exists())


if __name__ == '__main__': unittest.main()
