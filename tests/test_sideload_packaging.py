"""Verify unsigned IPA sideloading readiness (AltStore, SideStore, Sideloadly, LiveContainer)."""
from __future__ import annotations

from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
CAN_SIGN = sys.platform == 'darwin' and bool(shutil.which('codesign')) and bool(shutil.which('cc'))


class SideloadPackagingTests(unittest.TestCase):
    def test_project_exposes_documents_for_files_app(self):
        project = (ROOT / 'games/totk/ios/project.yml').read_text()
        self.assertIn('UIFileSharingEnabled: true', project)
        self.assertIn('LSSupportsOpeningDocumentsInPlace: true', project)

    def test_cloud_save_handles_free_apple_id_without_crashing(self):
        source = (ROOT / 'games/totk/ios/Sources/TOTKCloudSave.m').read_text()
        self.assertIn('@try {', source)
        self.assertIn('[CKContainer containerWithIdentifier:', source)
        self.assertIn('if (!self.container || !self.database)', source)

    def test_build_ipa_cleans_signatures_and_embeds_memory_entitlement(self):
        script = (ROOT / 'games/totk/ios/tools/build_ipa.py').read_text()
        self.assertIn("'_CodeSignature'", script)
        self.assertIn("'embedded.mobileprovision'", script)
        self.assertIn('com.apple.developer.kernel.increased-memory-limit', script)
        self.assertIn("'--sign','-'", script)
        self.assertIn("'--romfs'", script)
        self.assertIn("if a.romfs=='bundle':", script)

    def test_ios_runtime_supports_external_documents_romfs_for_slim_ipas(self):
        source = (ROOT / 'games/totk/ios/Sources/main.m').read_text()
        self.assertIn('[docs stringByAppendingPathComponent:@"romfs"]', source)
        self.assertIn('runtime-index.bin', source)
        self.assertIn('romfs.bin.000', source)
        self.assertIn('NSURLIsExcludedFromBackupKey', source)
        self.assertIn('Game Data Required', source)

    def test_ios_build_separate_romfs_cli_and_companion_export(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location('ios_build_sideload', ROOT / 'tools/ios_build.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        args = mod.parse_args(['game.nsp', '--keys', 'prod.keys', '--romfs', 'separate', '--split-romfs', '--out', 'dist/TOTK.ipa'])
        self.assertEqual(args.romfs, 'separate')
        self.assertTrue(args.split_romfs)
        bad = mod.parse_args(['game.nsp', '--keys', 'prod.keys', '--split-romfs'])
        with self.assertRaisesRegex(mod.upstream.BuildError, '--split-romfs requires --romfs separate'):
            mod.validate_options(bad)
        with tempfile.TemporaryDirectory(prefix='totk-romfs-export-') as temp:
            root = Path(temp)
            src = root / 'src'
            src.mkdir()
            (src / 'runtime-index.bin').write_bytes(b'TOTKRFS1index')
            (src / 'romfs.bin').write_bytes(b'0123456789abcdef')
            out = mod.export_companion_romfs(src, root / 'companion', split=False)
            self.assertEqual((out / 'runtime-index.bin').read_bytes(), b'TOTKRFS1index')
            self.assertEqual((out / 'romfs.bin').read_bytes(), b'0123456789abcdef')
            out_split = mod.export_companion_romfs(src, root / 'companion-split', split=True)
            self.assertEqual((out_split / 'romfs.bin.000').read_bytes(), b'0123456789abcdef')

    @unittest.skipUnless(CAN_SIGN, 'needs macOS codesign and a C compiler')
    def test_adhoc_macho_signing_preserves_memory_entitlement_without_bundle_signature(self):
        with tempfile.TemporaryDirectory(prefix='totk-sideload-test-') as temp:
            root = Path(temp)
            app = root / 'Tears of the Kingdom.app'
            app.mkdir()
            src = root / 'main.c'
            exe = app / 'TOTK'
            ent = root / 'TOTK.entitlements'
            src.write_text('int main(void) { return 0; }\n')
            subprocess.run(['cc', '-o', str(exe), str(src)], check=True)
            ent.write_bytes(plistlib.dumps({'com.apple.developer.kernel.increased-memory-limit': True}))
            subprocess.run(['codesign', '--force', '--sign', '-', '--entitlements', str(ent), str(exe)], check=True)
            self.assertFalse((app / '_CodeSignature').exists())
            shown = subprocess.check_output(['codesign', '-d', '--entitlements', ':-', str(exe)], stderr=subprocess.DEVNULL)
            self.assertEqual(plistlib.loads(shown), {'com.apple.developer.kernel.increased-memory-limit': True})


if __name__ == '__main__':
    unittest.main()
