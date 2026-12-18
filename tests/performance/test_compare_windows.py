import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from compare_safari import Bowser, window_bounds


class ComparisonWindowTests(unittest.TestCase):
    @patch('compare_safari.subprocess.check_output', return_value='0 0 768 1024 744\n')
    def test_small_desktop_preserves_all_available_height(self, probe):
        safari, bowser = window_bounds()
        self.assertEqual(safari, dict(x=0, y=24, width=1024, height=744))
        self.assertEqual(bowser, '{{0, 0}, {1024, 744}}')

    @patch('compare_safari.subprocess.check_output', return_value='48 55 1200 1552 1121\n')
    def test_larger_desktop_places_capped_windows_in_same_rectangle(self, probe):
        safari, bowser = window_bounds()
        self.assertEqual(safari, dict(x=48, y=245, width=1200, height=900))
        self.assertEqual(bowser, '{{48, 55}, {1200, 900}}')

    @unittest.skipUnless(sys.platform == 'darwin', 'AppKit argument parsing requires macOS')
    def test_launch_frame_survives_user_defaults_parsing(self):
        client = Bowser(None, None, '{{0, 0}, {1024, 744}}')
        args = client.launch_args(Path('BowserCompare.app'))
        probe = """
        import AppKit
        let value = UserDefaults.standard.string(forKey: "BowserWindowFrame") ?? ""
        let frame = NSRectFromString(value)
        print(Int(frame.width), Int(frame.height))
        """
        # Swift treats flags after -e as compiler options, so use a script.
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / 'frame.swift'
            source.write_text(probe)
            result = subprocess.check_output(['xcrun', 'swift', source, *args[1:]], text=True)
        self.assertEqual(result.strip(), '1024 744')
