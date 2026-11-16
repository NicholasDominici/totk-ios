"""Compile the production live-display unit and check native/fallback hysteresis."""
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
RUNTIME = ROOT / 'games/totk/runtime'


@unittest.skipUnless(platform.system() == 'Darwin' and shutil.which('xcrun'),
                     'The live-display unit uses Mach VM reads and needs the Apple toolchain')
class LiveFallbackHold(unittest.TestCase):
    def test_intermittent_rejection_does_not_alternate_shape(self):
        with tempfile.TemporaryDirectory(prefix='totk-live-hold-') as directory:
            target = Path(directory) / 'hold'
            build = subprocess.run(['xcrun', 'clang', '-std=gnu11', '-O1', '-g', '-Wall', '-Wextra', '-Werror',
                                    '-fsanitize=address,undefined', '-I', str(RUNTIME),
                                    '-I', str(RUNTIME.parent / 'third_party/d2r_gfx/gfx/nvn/include'),
                                    str(ROOT / 'tests/test_live_fallback_hold.c'), '-o', str(target), '-lm', '-pthread'],
                                   capture_output=True, text=True, timeout=120)
            self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
            result = subprocess.run([str(target)], capture_output=True, text=True, timeout=120)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr[-4000:])
            self.assertIn('live fallback hold checks passed', result.stdout)
            # Transitions are logged with the last rejected owner, bounded.
            self.assertIn('[totk-live] hold prepared fallback at interval', result.stderr)
            self.assertLess(result.stderr.count('[totk-live] '), 400)

    def test_finish_interval_uses_hold_for_next_request_only(self):
        source = (RUNTIME / 'totk_live_display.c').read_text()
        start = source.index('TotkLiveSource runtime_live_display_finish_interval(')
        body = source[start:source.index('\n}\n', start)]
        # A rejected adapted interval stays invalid regardless of the hold.
        self.assertIn('completed.valid=fabs(completed.aspect-4.0/3.0)<1e-7 || !completed.hud_misses;', body)
        self.assertLess(body.index('completed.valid='), body.index('totk_live_hold_step('))
        self.assertIn('next.fallback=requested_fallback || hold;', body)
        self.assertNotIn('next.fallback=requested_fallback || completed.hud_misses', body)


if __name__ == '__main__':
    unittest.main()
