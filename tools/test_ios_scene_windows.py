"""Check Metal window appearance and teardown on a booted arm64 iOS Simulator.

Pass --device with the simulator UUID. The test switches to Settings and back
to exercise deactivation and backgrounding without modifying any preferences.
"""

import argparse
from pathlib import Path
import plistlib
import subprocess
import tempfile
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    device = parser.parse_args().device
    source = Path(__file__).resolve().parents[1] / "tests/native/scene_windows_ios.mm"
    bundle = "org.cocoapy.SceneWindowTests"
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()
    with tempfile.TemporaryDirectory(prefix="cocoa_py_scene_windows_") as temporary:
        app = Path(temporary) / "SceneWindowTests.app"
        app.mkdir()
        (app / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": bundle, "CFBundleExecutable": app.stem,
            "CFBundleName": app.stem, "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1", "MinimumOSVersion": "17.0", "UILaunchScreen": {},
            "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False,
                "UISceneConfigurations": {"UIWindowSceneSessionRoleApplication": [{
                    "UISceneConfigurationName": "Tests", "UISceneDelegateClassName": "TestScene",
                }]}},
        }))
        subprocess.run([
            "xcrun", "clang++", "-std=c++17", "-target", "arm64-apple-ios17.0-simulator",
            "-isysroot", sdk, "-fobjc-arc", "-framework", "UIKit", "-framework", "Foundation",
            "-framework", "CoreGraphics", "-framework", "QuartzCore", str(source), "-o", str(app / app.stem),
        ], check=True)
        subprocess.run(["codesign", "--sign", "-", str(app)], check=True)
        simctl = ["xcrun", "simctl"]
        subprocess.run([*simctl, "install", device, str(app)], check=True)
        log = Path(temporary) / "console.log"
        try:
            with log.open("w") as output, subprocess.Popen(
                [*simctl, "launch", "--console", device, bundle], stdout=output, stderr=subprocess.STDOUT,
            ) as run:
                try:
                    for signal, target in (("WINDOWS_READY", "com.apple.Preferences"), ("WINDOWS_BACKGROUND", bundle)):
                        deadline = time.monotonic() + 20
                        while signal not in log.read_text():
                            if run.poll() is not None or time.monotonic() > deadline:
                                raise AssertionError(f"Missing {signal}\n{log.read_text()}")
                            time.sleep(.05)
                        subprocess.run([*simctl, "launch", device, target], check=True)
                    result = run.wait(timeout=20)
                finally:
                    if run.poll() is None:
                        run.terminate()
            text = log.read_text()
            if result or "WINDOWS_OK 27" not in text or "Unbalanced calls" in text:
                raise AssertionError(text)
            print("All 27 Metal windows completed appearance, disappeared and were released.")
        finally:
            subprocess.run([*simctl, "uninstall", device, bundle], check=True)


if __name__ == "__main__":
    main()
