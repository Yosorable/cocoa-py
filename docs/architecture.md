# Architecture

`cocoa-py` owns the implementations; host applications consume a versioned wheel.
Source integration is optional. Public APIs use top-level Python imports and have no Pythona runtime,
Pro entitlement, file-browser, or Rubicon dependency.

## Source layout

- `python/`: public Python wrappers, the `scene` package and private request helpers.
- `native/audio/`: AVAudioEngine playback, PCM I/O and offline rendering.
- `native/coreml/`: Core ML and NumPy conversion.
- `native/metal/`: shared Metal rendering with UIKit and AppKit window adapters.
- `native/scene/`: scene acceleration; shaders live in `python/scene/_resources/`.
- `native/physics/`: Box2D bridge and vendored Box2D C sources.
- `native/photos/`: system photo picker and Photos saving.
- `native/system/`: location, motion, clipboard, device and sharing.
- `native/common/`: shared thread/file-access helpers and embedded registration.
- `native/runner/`: optional macOS app executable for permission-aware Python.
- `tools/install_embedded.py`: copy Python wrappers and distribution metadata into a host bundle.
- `tools/build_ios_wheel.py`: compile and package an arm64 iOS device or simulator wheel.

## Installed layout

Public imports remain top-level: `audio`, `photos`, `scene`, `coreml`, and the
system modules. The private `_cocoa` package contains shared Python request
helpers, launcher resources, and six independently built native extensions:
`_audio`, `_photos`, `_metal`, `_physics`, `_scene_accel`, and `_system`.
Core ML remains a top-level native `coreml` module.

`_cocoa/__init__.py` does not import its extensions or request helpers. Each
public wrapper imports the backend it needs using ordinary package imports;
no search-path changes or top-level extension aliases are installed. Physics
continues to load when its public scene classes are first requested. Grouping
these binaries in a directory does not combine their engine state or dependencies.

## Native boundaries

Scene node updates use native traversal while actions, sprite animation and
custom update callbacks execute in Python. Traversal preserves inherited speed,
callback order and the child snapshot taken after each node's own update. Only
the original idle Node and Sprite callbacks can be skipped; overridden hooks,
hidden nodes and zero-speed nodes keep their existing update behavior.

Rebuilding layout, event, text-input and focus registries also uses native
traversal. It preserves postorder, each parent's child snapshot and Python
descriptor access, including errors and mutations during inspection. Registry
lists are replaced only after a successful scan.

SpriteBatch stores image records in compact native storage, with Python
handles for individual edits and atomic bulk updates for affine matrices,
component poses and appearance columns. Bulk edits validate all requested
columns before committing; mutable input sequences are snapshotted before
element conversions can run Python callbacks. The collector emits quads without traversing
one Scene node per image. Parent records preserve inherited geometry,
visibility, opacity and clipping; ordinary scene depth sorting still applies.
Animation selection, simulation and application state remain outside this
storage layer. The Python collection path supports cached Layers and capture.
Record storage and SpriteBatch drawing caches expose their owned references
to Python's cyclic garbage collector. Native collection retains each batch,
its cache and its storage until commands have been packed, rejecting edits or
recursive collection during that interval. This includes callbacks from old
texture finalizers. Per-record clipping states participate in frame change
detection even when geometry is unchanged.

Python handles composition, typed results, timeout policy and blocking PCM
backpressure. Native code validates input and owns Apple framework resources.
Delegate and render callbacks do not call Python. Asynchronous system services
return serializable snapshots to a Python wait loop that releases the GIL
while waiting and checks interrupts between bounded waits. Clipboard calls use
a synchronous typed bridge in the same extension: buffers become owned native
data before releasing the GIL, and results become Python bytes after reacquiring
it. They do not encode binary content as JSON or Base64. All clipboard framework
access stays on the main thread.

Request waits return to Python at intervals of up to 50 milliseconds so injected
interrupts can be delivered. Background threads block on a semaphore for each
interval and wake early on notification; the main thread services its event
loop while waiting. A sample's pending wake is retired when its queue becomes
empty, under the same lock as the producer's notification. Waiting for completion
does not treat unread stream samples as a completed operation.

Location Services availability checks run on a background queue so their system
queries do not block the UI thread. Location manager creation, authorization
requests and delegate callbacks remain on the main run loop. Python calls keep
their synchronous interface through the request wait loop. Availability results
are delivered through the run loop so waits can complete even when Python was
called from a main-queue task. Closing a request during an availability check
prevents its later completion from starting updates.

Each system request owns its resources or a subscription to a shared resource.
Motion streams share one native manager and the sampling source for each sensor,
while retaining independent bounded queues. Sensor streams discard their oldest
samples on overflow, with an observable counter. A context manager or `close()`
ends the request's subscription; a shared motion source stops after its final
subscriber closes. Capsule destruction also arranges native cleanup without
blocking a Python finalizer on the UI thread.

Playback and recording resources keep their existing explicit lifecycle APIs.
Active one-shot audio playback can outlive an unreferenced Python Channel until
native playback completes. Offline audio uses its own rendering engine and does
not require a live audio device.

### Playback scheduling and voice lifetime

Decoded mono and stereo PCM share one stereo `AVAudioSourceNode` per sample
rate. Each channel has its own source cursor, gain, pan and fade envelope.
The node converts the combined signal to the mixer rate. File streams and
other formats use individual `AVAudioPlayerNode` transports.

A voice starts with direct sample mixing when speed and pitch are neutral.
A speed change, pitch shift or per-channel effect requires a private
processing graph. The control thread prepares it at playback or on the
first live change, and publishes it when ready. The voice keeps its cursor
across loops, pauses and seeks. Coupled speed and pitch changes use
varispeed resampling. Independent changes use time stretching. At neutral
settings the voice feeds PCM directly to any channel effects, so adding
an EQ alone requires no time-stretching engine.

The audio thread pulls the time units through a cached real-time manual
rendering block. At handoff it reads ahead from the current frame to
compensate for their latency and crossfades for five milliseconds. If a
preroll pull needs a retry, the next callback resumes at the interrupted
chunk. The public cursor and fade stay at the last rendered sample. A second
change during that interval continues from the blended signal. The fixed-rate
channel effects then process this output in order. Each effect has its own
Audio Unit and render buffers. Replacing a preset blends the outputs of the
old and new units for up to five milliseconds in the first block that
produces audio. The old unit continues any fade already in progress.
Disabling and re-enabling a delay or reverb starts it with empty history.
Changes to other stages preserve its delay line or reverb tail.

The control thread publishes complete settings for a voice. Four slots
hold the active settings, the previous settings for the crossfade, the
writer's copy and an atomic handoff. The render thread accepts the latest
snapshot once per callback. It never copies or releases ownership of a
graph. It keeps the last audible effects across retryable pulls and marks
the old slot for collection once the new settings produce samples. Effect
parameters are submitted only after the time stage supplies their input.
The control thread collects these slots on edits and timer ticks, so unused
time stages can return to the sample-rate pool during long playbacks.
Channel effects stay with their own playback.

Within a stage the renderer schedules changed Audio Unit parameters at
frame zero of the next block with `AudioUnitScheduleParameters`, falling
back to `AudioUnitSetParameter` for immediate updates. It advances the
source cursor using the same snapshot without keeping an extra block of
processed audio. Changing the time processing mode or an effect preset
prepares a replacement stage on the control thread. A seek resets the
current stage and its filter history. Presets queued across the seek start
at the new position without blending in audio from the old position.

The callback traverses an atomic list of active voices. A seek changes the
cursor generation so an earlier block cannot overwrite it. Three envelope
slots let the control thread publish a new fade while the renderer uses
the current one. Fades advance with rendered samples and freeze on pause.
The final source frame is recorded on the group's sample clock. Before
reporting natural completion, the control thread checks that the clock has
advanced past the source converter and downstream presentation latency.
The control thread unlinks stopped voices and releases their buffers once
all readers have left. A timer delivers completion events and retires idle
voice slots and idle time stages after two seconds. Empty
sample-rate groups then leave the graph. Stop-all and engine close clear
the pools immediately.

## Hosts and file access

An iOS host installs the wheel into its bundled packages at build time. CPython's
standard iOS packager moves extensions into signed frameworks and leaves `.fwork`
import markers. There is no built-in registration or library source dependency.
The wheel includes a precompiled scene shader library and the SDK privacy manifest.

A host can export two optional C file-access hooks, resolved with `dlsym`,
that retain and release its own security-scoped bookmarks. Tokens cover preflight
checks and asynchronous I/O, including source and destination where required.
Without a complete pair of hooks, the implementation uses Foundation scoped-URL access.
Host callbacks must remain loaded for the process lifetime. Each token stores its
matching release function; worker-thread operations do not call Python.

A sharing service may continue copying files after Python stops waiting. Its
request retains file-access tokens through native completion or cancellation.
Sharing adds a typed buffer argument to the private request bridge: Python
containers are snapshotted and buffer contents are copied with the GIL held,
before any UI or asynchronous service starts. Images become native image
objects. Named buffers become files in a private `cocoa_py_share_*` temporary
directory owned by the request; preparation failures, cancellation and service
completion clean up that directory. Closing visible iOS UI dismisses it and
retains files until the dismissal completes. A close during presentation is
applied after presentation finishes; item-fetch callbacks are not selection
notifications. An iOS handoff that already removed the sheet, or a selected
macOS service, retains files until the service's completion callback.
Other location, motion and picker requests stop or dismiss when closed.

## Platforms and import behavior

Apple frameworks are linked in native extensions, but importing a wrapper does
not open a window, activate a microphone, read the clipboard, or request location.
System modules share `_cocoa._system`; `audio`, `coreml`, `photos`, and scene components
use separate extensions. NumPy is initialized only by Core ML or an explicit
array conversion helper.

macOS scene windows use AppKit, mouse events, CADisplayLink and Metal. On iOS,
UIKit touch input and app windows are retained. Desktop scripts service the
main run loop during native waits and rendering; scripts called from a secondary
thread need an independently running AppKit loop.

An optional macOS launcher gives the selected Python environment an application
identity and permission descriptions. It loads that environment's CPython
library, preserves virtual-environment discovery and does not run an additional
interpreter or alter the user's package installation.

## Boundaries of this preview

Native macOS does not provide the iPhone motion sensors. Location remains a
foreground service. The project does not implement a general UI toolkit,
contacts/reminders, Bluetooth, speech, or Pythonista API compatibility.

The original `0.1.0a1` release contained Core ML only; its historical release
record remains in `docs/releases/0.1.0a1.md`.
