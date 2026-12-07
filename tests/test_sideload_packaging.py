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
