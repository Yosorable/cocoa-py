"""Photo picker dismissal and selection lifetimes without accessing a library."""

import gc
import importlib.util
from pathlib import Path
import subprocess
import sys
import sysconfig
import tempfile
import threading
import time
import unittest

from PIL import Image


@unittest.skipUnless(sys.platform == "darwin", "Requires Apple's macOS SDK")
class PhotoPickerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory(prefix="cocoa_py_photos_test_")
        cls.addClassCleanup(cls.temporary.cleanup)
        root = Path(__file__).resolve().parents[1]
        binary = Path(cls.temporary.name) / ("_photos_fixture" + sysconfig.get_config_var("EXT_SUFFIX"))
        build = subprocess.run([
            "xcrun", "clang++", "-std=c++17", "-fobjc-arc", "-O2", "-Wall", "-Wextra",
            "-Wno-unused-function", "-Wno-unused-parameter", "-mmacosx-version-min=14.0",
            "-dynamiclib", "-undefined", "dynamic_lookup", "-I" + sysconfig.get_paths()["include"],
            *[arg for name in ("Foundation", "AppKit", "AVFoundation", "CoreMedia", "Photos",
                               "PhotosUI", "UniformTypeIdentifiers", "ImageIO")
              for arg in ("-framework", name)],
            str(root / "tests/native/photos_fixture.mm"), "-o", str(binary),
        ], capture_output=True, text=True, timeout=90)
        if build.returncode:
            raise AssertionError(build.stdout + build.stderr)
        spec = importlib.util.spec_from_file_location("_photos_fixture", binary)
        cls.fixture = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.fixture)

    def tearDown(self):
        self.fixture.pump()
        gc.collect()
        self.fixture.pump()
        self.assertEqual(self.fixture.counts(), 0, "A picker session survived cleanup")

    def test_cancel_callback_and_picker_destruction_complete_once(self):
        for action in ("cancel", "disappear"):
            with self.subTest(action=action):
                session = self.fixture.create()
                self.fixture.action(session, action)
                started = time.monotonic()
                self.assertTrue(self.fixture.wait(session, 1))
                self.assertLess(time.monotonic() - started, 0.5)
                self.fixture.pump()
                self.assertEqual(self.fixture.snapshot(session), {
                    "completions": 1, "cancelled": True, "results": [], "error": None,
                })
                del session
                self.fixture.pump()

    def test_dismissal_wakes_a_blocked_native_wait_without_stop(self):
        session = self.fixture.create()
        ready = threading.Event()
        finished = threading.Event()
        results = []

        def wait():
            ready.set()
            results.append(self.fixture.wait(session, 1))
            finished.set()

        thread = threading.Thread(target=wait, daemon=True)
        thread.start()
        self.assertTrue(ready.wait(1))
        self.fixture.action(session, "disappear")
        self.fixture.pump()
        self.assertTrue(finished.wait(0.5))
        thread.join(1)
        self.assertEqual(results, [True])
        self.assertEqual(self.fixture.snapshot(session)["completions"], 1)

    def test_duplicate_cancel_and_disappearance_do_not_repeat_completion(self):
        session = self.fixture.create()
        self.fixture.action(session, "cancel")
        self.fixture.action(session, "cancel")
        self.fixture.action(session, "disappear")
        self.fixture.pump()
        self.assertTrue(self.fixture.wait(session, 0.1))
        self.assertFalse(self.fixture.wait(session, 0.02))
        self.assertEqual(self.fixture.snapshot(session)["completions"], 1)

    def test_presentation_error_is_not_replaced_by_disappearance(self):
        session = self.fixture.create()
        self.fixture.action(session, "error")
        self.assertTrue(self.fixture.wait(session, 1))
        self.fixture.pump()
        state = self.fixture.snapshot(session)
        self.assertEqual(state["completions"], 1)
        self.assertEqual(state["error"], "Test presentation failure")
        self.assertFalse(state["cancelled"])

    def test_selected_image_continues_loading_after_picker_disappears(self):
        session = self.fixture.create()
        self.fixture.action(session, "select")
        self.fixture.pump()
        self.assertFalse(self.fixture.wait(session, 0.02))
        self.assertEqual(self.fixture.snapshot(session)["completions"], 0)
        path = Path(self.temporary.name) / "selected.png"
        with Image.new("RGB", (12, 8), "orange") as image:
            image.save(path)
        self.fixture.finish_load(str(path))
        self.assertTrue(self.fixture.wait(session, 1))
        state = self.fixture.snapshot(session)
        self.assertEqual(state["completions"], 1)
        self.assertFalse(state["cancelled"])
        self.assertIsNone(state["error"])
        self.assertEqual(len(state["results"]), 1)
        selected = state["results"][0]
        self.assertEqual((selected["width"], selected["height"]), (12, 8))
        with Image.open(selected["path"]) as image:
            self.assertEqual(image.size, (12, 8))
        Path(selected["path"]).unlink()


if __name__ == "__main__":
    unittest.main()
