"""Build an arm64 iOS device or simulator wheel with a matching CPython framework.

Run with CPython 3.14 or 3.15 on macOS and a full Xcode installation. The build frontend
creates an isolated environment for setuptools and NumPy. It does not launch
Simulator, sign an application, or upload the resulting wheel.
Use --no-isolation to reuse an environment that already has the build tools.
"""

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys


def validate_python_framework(framework, target):
    framework = Path(framework).resolve()
    if target not in {"iphoneos", "iphonesimulator"}:
        raise ValueError("The target must be iphoneos or iphonesimulator.")
    binary = framework / "Python"
    if framework.name != "Python.framework" or not binary.is_file():
        raise ValueError("--python-framework must point to an existing Python.framework")
    if not (framework / "Headers" / "Python.h").is_file():
        raise ValueError("The framework must include its CPython headers")
    if sys.version_info[:2] not in {(3, 14), (3, 15)}:
        raise ValueError("Build with CPython 3.14 or 3.15.")
    headers = framework / "Headers"
    try:
        version = (headers / "patchlevel.h").read_text()
        config = (headers / "pyconfig.h").read_text()
    except OSError as error:
        raise ValueError("The framework must include patchlevel.h and pyconfig.h") from error
    for name, expected in zip(("MAJOR", "MINOR"), sys.version_info[:2]):
        if not re.search(rf"#define\s+PY_{name}_VERSION\s+{expected}\b", version):
            raise ValueError(
                f"The framework headers must match the build interpreter: CPython {sys.version_info.major}.{sys.version_info.minor}."
            )
    if re.search(r"^#define\s+Py_GIL_DISABLED\s+1\b", config, re.MULTILINE):
        raise ValueError("Free-threaded iOS Python frameworks are not supported.")
    architectures = subprocess.check_output(["lipo", "-archs", str(binary)], text=True).split()
    if "arm64" not in architectures:
        raise ValueError("The Python.framework must contain an arm64 slice")
    build = subprocess.check_output(["xcrun", "vtool", "-arch", "arm64", "-show-build", str(binary)], text=True)
    platform = "IOSSIMULATOR" if target == "iphonesimulator" else "IOS"
    if f"platform {platform}\n" not in build:
        raise ValueError(f"The Python.framework arm64 slice must target {platform}")
    return framework


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--python-framework", required=True, type=Path,
                        help="Path to a Python.framework matching the build interpreter's major/minor version")
    parser.add_argument("--target", choices=("iphoneos", "iphonesimulator"), default="iphoneos")
    parser.add_argument("--outdir", type=Path, default=Path("dist"))
    parser.add_argument("--no-isolation", action="store_true",
                        help="Use installed build dependencies without downloading them")
    args = parser.parse_args()
    try:
        framework = validate_python_framework(args.python_framework, args.target)
    except (ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    environment = os.environ.copy()
    environment["COCOA_PY_IOS_FRAMEWORK"] = str(framework)
    environment["COCOA_PY_IOS_TARGET"] = args.target
    command = [
        sys.executable, "-m", "build", "--wheel", "--outdir", str(args.outdir.resolve()),
    ]
    if args.no_isolation:
        command.append("--no-isolation")
    subprocess.run(command, cwd=Path(__file__).resolve().parents[1], env=environment, check=True)


if __name__ == "__main__":
    main()
