"""Source-contract checks; device timing and scaling still require hardware tests."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
CONTROLLER = ROOT / "DeviceKit/View/ScreenCaptureController.swift"
VIEW = ROOT / "DeviceKit/View/NativeCaptureSection.swift"


class CapturePresetTests(unittest.TestCase):
    def test_fixed_60_fps_without_saved_override(self):
        source = CONTROLLER.read_text(encoding="utf-8")
        self.assertIn("private let fps = 60", source)
        self.assertNotIn('"sckFps"', source)

    def test_scaled_short_side_and_even_width(self):
        source = CONTROLLER.read_text(encoding="utf-8")
        self.assertIn("let shortSide = 1080", source)
        self.assertIn("nativeLong / nativeShort", source)
        self.assertIn("/ 2.0).rounded()) * 2", source)

    def test_flip_processing_removed(self):
        source = CONTROLLER.read_text(encoding="utf-8")
        self.assertNotIn("flip180", source)
        self.assertIn("orientation: .up", source)

    def test_simple_capture_ui(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertNotIn("Toggle(", source)
        self.assertNotIn("Picker(", source)
        self.assertIn("1080p", source)
        self.assertIn("60 fps", source)


if __name__ == "__main__":
    unittest.main()
