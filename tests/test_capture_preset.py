"""Source-contract checks; device timing and scaling still require hardware tests."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
CONTROLLER = ROOT / "DeviceKit/View/ScreenCaptureController.swift"
VIEW = ROOT / "DeviceKit/View/NativeCaptureSection.swift"
ROTATOR = ROOT / "h264-codec/Sources/h264-codec/CVImageBuffer+Extension.swift"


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
        self.assertIn("return (shortSide, longSide)", source)
        self.assertNotIn("scene.interfaceOrientation.isLandscape", source)

    def test_encoder_downscales_native_to_1080_short_side(self):
        source = CONTROLLER.read_text(encoding="utf-8")
        self.assertIn("scaleFactor: Self.scaleFactor", source)
        self.assertIn("Float(1080.0 / nativeShort)", source)
        self.assertNotIn("scaleFactor: 1.0", source)

    def test_quality_does_not_override_bitrate(self):
        # Quality = 1.0 made VideoToolbox ignore AverageBitRate/DataRateLimits
        # and emit ~395 Mbps. A balanced quality keeps the bitrate bounded.
        source = CONTROLLER.read_text(encoding="utf-8")
        self.assertIn("qualityFactor: 0.5", source)
        self.assertNotIn("qualityFactor: 1.0", source)

    def test_flip_processing_removed(self):
        source = CONTROLLER.read_text(encoding="utf-8")
        self.assertNotIn("flip180", source)
        self.assertIn(".videoOrientation", source)
        self.assertIn("orientation: orientation", source)
        self.assertIn("useReportedOrientation: true", source)

    def test_orientation_read_robustly_and_device_fallback(self):
        source = CONTROLLER.read_text(encoding="utf-8")
        self.assertIn("SCStreamFrameInfo.videoOrientation.rawValue", source)
        self.assertIn("rawOrientation", source)
        self.assertIn("deviceOrientation()", source)
        # The old cast bridged to [[SCStreamFrameInfo: Any]] and yielded nil.
        self.assertNotIn("as? [[SCStreamFrameInfo: Any]]", source)
        # A .up metadata value must not override the physical device orientation.
        self.assertIn("reported != .up", source)

    def test_capture_clock_not_callback_arrival_controls_pacing(self):
        source = CONTROLLER.read_text(encoding="utf-8")
        self.assertIn("CMSampleBufferGetPresentationTimeStamp(sampleBuffer)", source)
        self.assertIn("pacer.shouldEncode", source)
        self.assertNotIn("lastEncodeTime", source)
        self.assertNotIn("forcedFrameInterval", source)

    def test_diagnostics_distinguish_input_submission_and_output(self):
        source = CONTROLLER.read_text(encoding="utf-8")
        for field in ("received=", "submitted=", "encoded="):
            self.assertIn(field, source)

    def test_simple_capture_ui(self):
        source = VIEW.read_text(encoding="utf-8")
        self.assertNotIn("Toggle(", source)
        self.assertNotIn("Picker(", source)
        self.assertIn("1080p", source)
        self.assertIn("60 fps", source)

    def test_vimage_rotation_direction_matches_coreimage(self):
        # The vImage fast path and the CoreImage fallback must rotate in the
        # same direction. A mismatch here was the cause of upside-down output.
        source = ROTATOR.read_text(encoding="utf-8")
        # .right -> 270deg clockwise (i.e. 90deg counterclockwise), matching
        # flip(.right) -> oriented(.left); .left -> 90deg clockwise.
        self.assertRegex(
            source,
            r"case \.right, \.rightMirrored:\s*\n\s*rotation = 3",
        )
        self.assertRegex(
            source,
            r"case \.left, \.leftMirrored:\s*\n\s*rotation = 1",
        )

    @unittest.skipUnless(shutil.which("swift"), "Swift execution requires the macOS CI toolchain")
    def test_real_swift_pacer_handles_60_120_duplicates_and_resets(self):
        source = CONTROLLER.read_text(encoding="utf-8")
        start = source.index("struct CaptureFramePacer {")
        end = source.index("\n#if canImport(ScreenCaptureKit)", start)
        code = source[start:end] + """
        var sixty = CaptureFramePacer()
        assert((0..<600).filter { sixty.shouldEncode(Double($0) / 60.0) }.count == 600)
        var fast = CaptureFramePacer()
        assert((0..<120).filter { fast.shouldEncode(Double($0) / 120.0) }.count == 60)
        var reset = CaptureFramePacer()
        assert(reset.shouldEncode(20.0))
        assert(!reset.shouldEncode(20.0))
        assert(reset.shouldEncode(0.0))
        assert(reset.shouldEncode(1.0 / 60.0))
        assert(!reset.shouldEncode(Double.nan))
        print("Swift pacer checks passed")
        """
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "pacer.swift"
            p.write_text(code, encoding="utf-8")
            subprocess.run(["swift", str(p)], check=True, timeout=90)


if __name__ == "__main__":
    unittest.main()
