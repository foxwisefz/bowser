import datetime
import os
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch


BIN = Path(__file__).resolve().parents[1] / 'bin'
signing = runpy.run_path(str(BIN / 'browser-entitlements'))
bundle = 'com.example.browser'
now = datetime.datetime(2026, 1, 1)


class BrowserSigningTests(unittest.TestCase):
    def setUp(self):
        self.profile = dict(TeamIdentifier=['TEAM'], DeveloperCertificates=[b'certificate'],
                            ProvisionsAllDevices=True, ExpirationDate=now + datetime.timedelta(days=1),
                            Entitlements={signing['PASSKEY']: True, signing['TEAM']: 'TEAM',
                                          signing['APP_ID']: 'TEAM.' + bundle,
                                          'com.apple.security.get-task-allow': True})

    def test_only_required_entitlements(self):
        result = signing['validate'](self.profile, bundle, b'certificate', now)
        self.assertEqual(set(result), {signing['PASSKEY'], signing['TEAM'], signing['APP_ID']})

    def test_reject_invalid_profiles(self):
        for changes in [dict(ProvisionsAllDevices=False),dict(ExpirationDate=now),dict(TeamIdentifier=['OTHER']),
                        dict(DeveloperCertificates=[b'other']),dict(Entitlements={**self.profile['Entitlements'],
                                                                               signing['PASSKEY']:False})]:
            with self.assertRaises(ValueError):
                signing['validate']({**self.profile, **changes}, bundle, b'certificate', now)
        with self.assertRaises(ValueError):
            signing['validate'](self.profile, 'com.example.other', b'certificate', now)

    def test_no_profile_keeps_existing_signature_inputs(self):
        with tempfile.TemporaryDirectory() as folder, patch.dict(os.environ, {'BOWSER_PASSKEY_PROFILE':''}):
            root = Path(folder)
            out = root / 'entitlements.plist'
            signing['prepare'](root, out)
            self.assertEqual(out.read_bytes(), (BIN / 'shell-entitlements.plist').read_bytes())
