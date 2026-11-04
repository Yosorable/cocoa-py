# Running on macOS

Use standard CPython 3.14 or 3.15 with the GIL on macOS 14 or later. Published
0.1.0a10 wheels target 3.14; use a local source build for 3.15. The native extension
and Python interpreter must have matching architectures. Apple Silicon is tested;
universal2/x86_64 source builds require matching Python and NumPy installations
and have not been validated on Intel hardware.

## Ordinary Python and the permission launcher

Offline audio, Core ML and scene windows work from an ordinary terminal Python
process. Microphone, Photos and location depend on the identity
and Info.plist of the actual process. An interpreter supplied inside an app may
already provide these; a bare executable may not.

Use the installed `cocoa-py` command for a predictable app identity:

```sh
source .venv/bin/activate
cocoa-py script.py argument
cocoa-py -m package.module
python -m cocoa_run script.py
```

The command creates an ad-hoc-signed `CocoaPyRunner.app` inside
`~/Library/Application Support/cocoa-py/`. Its executable loads the current
interpreter's shared library and preserves its virtual environment, script
arguments and working directory. The app contains public usage descriptions;
Apple still asks the user to grant protected access. Importing a module does
not grant or request it.

All scripts launched this way share the `cocoa-py Python` app's permission
identity. The runner is not a sandbox or a separate security boundary. App
updates or changes to its signature can cause macOS to ask again. Permission
choices can be managed in System Settings. The command does not request
background location access.

In VS Code or PyCharm, use the same virtual environment and run
`python -m cocoa_run path/to/script.py` in the integrated terminal. The launcher
uses the same packages; it is not a debugger adapter. Debuggers that inject an
in-process helper need to start that helper explicitly under the launcher.

## Threads and windows

Call desktop system APIs and `scene.run()` on Python's main thread. Their native
waits service the macOS run loop without holding the GIL. A secondary Python
thread can use system APIs only while the main thread runs an AppKit event loop.
Do not synchronously join such a worker from the main thread while it is waiting
for a UI operation.

Photos uses Apple's system picker. Sharing opens a small window with a Share
button; clicking it opens the system service picker. Closing before selecting a
service cancels the operation. A service that has already begun may continue in
its own app after Python times out.

## Capability differences

- `motion.available()` reports false for phone sensors on native macOS.
- `device.battery()` returns an unavailable state on a desktop without a battery.
  A connected battery that is neither charging nor reported charged returns
  `not_charging`; `full` follows the OS charged flag, not just external power.
- Clipboard `local_only=True` uses AppKit's current-host-only option.
  Clipboard expiration is unavailable on macOS; `expires_in` raises
  `NotImplementedError` before changing the existing contents.
- Location quality depends on available hardware and system settings; a Mac does
  not imply GPS-quality fixes. Inspect each fix's reported accuracy.
- Geocoder results depend on Apple's service, region and network availability.

No module collects analytics or forwards user data to a cocoa-py server.
Geocoding uses Apple's service; sharing sends only the items and destination the
caller and user select.

## Fullscreen presentation

Version 0.1.0a8 adds `Scene.fullscreen` and `gpu.Window.fullscreen`.
Reading the property returns the actual macOS fullscreen state. Assigning a bool
requests an asynchronous AppKit transition; a newer assignment during the
transition replaces the pending target. Native fullscreen controls remain usable,
and normal scene resize callbacks reflect the resulting viewport. If AppKit
rejects a transition, the getter continues to reflect the actual state.

UIKit presentation belongs to the host: the property returns `True` and assigning
either value leaves that presentation unchanged. This does not request an iPad
multitasking mode or change host window geometry.
