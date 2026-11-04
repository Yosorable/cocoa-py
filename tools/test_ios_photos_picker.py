"""Exercise real picker dismissal races in an existing arm64 iOS Simulator.

Pass --device with a booted simulator UUID and --python-framework with its
matching simulator Python.framework. Only the isolated test app is installed.
The test opens and cancels pickers without selecting or reading library items.
"""

import argparse
import json
from pathlib import Path
import plistlib
import shutil
import subprocess

from build_ios_wheel import validate_python_framework


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True, help="Booted iOS Simulator UUID")
    parser.add_argument("--python-framework", required=True, type=Path)
    args = parser.parse_args()
    framework = validate_python_framework(args.python_framework, "iphonesimulator")
    root = Path(__file__).resolve().parents[1]
    output = root / "build/photos-picker-ios"
    app = output / "PhotosPickerTests.app"
    bundled = app / "Frameworks/Python.framework"
    bundled.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(framework, bundled, dirs_exist_ok=True)
    bundle = "org.cocoapy.PhotosPickerTests"
    info = {
        "CFBundleIdentifier": bundle, "CFBundleExecutable": "PhotosPickerTests",
        "CFBundleName": "PhotosPickerTests", "CFBundlePackageType": "APPL",
        "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0",
        "MinimumOSVersion": "17.0", "UIDeviceFamily": [1, 2], "UILaunchScreen": {},
        "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False,
            "UISceneConfigurations": {"UIWindowSceneSessionRoleApplication": [{
                "UISceneConfigurationName": "Tests", "UISceneDelegateClassName": "PhotoPickerTestScene",
            }]}},
    }
    (app / "Info.plist").write_bytes(plistlib.dumps(info))
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()
    build = subprocess.run([
        "xcrun", "clang++", "-std=c++17", "-target", "arm64-apple-ios17.0-simulator",
        "-isysroot", sdk, "-fobjc-arc", "-g", "-O0", "-I" + str(framework / "Headers"),
        "-F" + str(framework.parent), "-Wl,-rpath,@executable_path/Frameworks",
        *[arg for name in ("UIKit", "AVFoundation", "CoreMedia", "Photos", "PhotosUI",
                           "UniformTypeIdentifiers", "ImageIO", "Python")
          for arg in ("-framework", name)],
        str(root / "tests/native/photos_picker_ios.mm"), "-o", str(app / "PhotosPickerTests"),
    ], text=True, capture_output=True)
    (output / "build.log").write_text(build.stdout + build.stderr)
    if build.returncode:
        raise RuntimeError(build.stdout + build.stderr)
    for item in (bundled, app):
        subprocess.run(["codesign", "--force", "--sign", "-", str(item)], check=True)
    subprocess.run(["xcrun", "simctl", "install", args.device, str(app)], check=True)
    result = subprocess.run([
        "xcrun", "simctl", "launch", "--terminate-running-process", "--console", args.device, bundle,
    ], text=True, capture_output=True, timeout=120)
    (output / "console.log").write_text(result.stdout + result.stderr)
    records = [json.loads(line) for line in result.stdout.splitlines() if line.startswith("{")]
    (output / "results.json").write_text(json.dumps(records, indent=2) + "\n")
    if result.returncode or len(records) != 21 or not all(record.get("passed") for record in records):
        raise AssertionError(result.stdout + result.stderr)
    if not any(record.get("presented_at_action") for record in records):
        raise AssertionError("No test exercised an already-presented photo picker")
    print(f"Passed {len(records)} picker lifecycle cases on {args.device}")
    print(output / "results.json")


if __name__ == "__main__":
    main()
