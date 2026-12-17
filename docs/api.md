# Module API guide

All names below are top-level imports. Parameters and full docstrings are also
available through Python `help()`. Platform and lifetime details are in
[architecture](architecture.md), [macOS](macos.md), and [embedding](embedding.md).

## Audio

`audio` exposes `Sound`, `Stream`, `Channel`, `Recorder`, `InputStream`, `OutputStream` and
`Track`, plus `play`, `mix`, `export`, global controls and device/event queries.

- `Sound(path)` decodes a file; `Stream(path)` reads long files in
  bounded chunks. `Sound(encoded_bytes)` accepts in-memory audio and
  `Sound.from_pcm(...)` accepts PCM. Wait for `loaded` before accessing decoded
  PCM. `duration`, `sample_rate`, `channels` and `frames` describe the source.
- `sound.play(...)` returns a `Channel`. It supports pause/resume/stop, seeking,
  volume/pan, playback rate and independent semitone shifting, effects and fades.
  `state`, `error`, `finished` and `wait(timeout=...)` distinguish natural
  completion, explicit stop, pause and failure.
- For interactive sounds, load the source ahead of time and call `sound.play()`
  for each trigger. Decoded mono and stereo sounds share a mixer. Fades
  start when the source can play, advance with the rendered samples and
  pause with the channel. Both `sound.play(...)` and `audio.play(...)`
  attach processing automatically
  when you change speed, shift pitch or add a channel effect. During
  playback, the sound continues while the first processor is prepared and
  blends into its output. The renderer takes the latest PCM channel settings
  at the beginning of each block. Several updates to a control before that
  boundary collapse to the last value. A new processor or preset can take
  time to prepare. Turning a PCM channel's delay or reverb off and back on
  clears its old echoes. Processing and device output can add audible latency.
  Natural completion accounts for sample-rate conversion and the output
  latency reported by the system. File streams keep their own player and
  decoding queue.
- `Channel.pan` accepts values from -1 to 1. Initial playback volume is
  limited to 0 through 1. Live `Channel.volume` and `Channel.fade()` targets
  accept finite nonnegative gains, including gains above 1. Leave enough
  headroom to avoid clipping.
- `Recorder` supports in-memory recording and direct file recording. PCM stream
  input/output supports bounded capacity, read/write backpressure, and observable
  overflow/underrun counters. Their context managers release microphone and
  playback resources. On iOS, recording reuses the host's duplex audio session
  when available. With the system default session, playback uses the mixable
  playback category. Stopping input releases this module's microphone I/O and
  leaves the shared session active for other players. If recording temporarily
  changed the category, it restores the prior configuration unless the host
  has since changed the category, mode or options.
- `Track` describes a source region, placement, gain, pan, rate and pitch.
  `mix(tracks, ...)` creates an in-memory Sound. `export(tracks, path, ...)`
  renders incrementally to WAV, CAF or M4A; `tail` includes effect decay.
- `get_device_info()` returns routes, sample rate, latency, permission and engine
  state without starting the engine. `get_events()` consumes the bounded event
  queue. `close()` releases the module's active audio resources.

PCM arrays are interleaved by frame at the native boundary. NumPy helpers are
optional. Use the returned recording format rather than assuming the device
accepted a requested sample rate. Duration and seek positions refer to source
seconds, including after changing playback speed.

## Scene

```python
from scene import Circle, Label, Scene, run

class Demo(Scene):
    def setup(self):
        self.add(Circle(40, position=(120, 120), fill="#43b9ee"))
        self.add(Label("Hello", position=(240, 200), size=28))

run(Demo, title="cocoa-py")
```

Scenes provide lifecycle callbacks, a node hierarchy, shapes/sprites/text,
actions, hit testing, touch/mouse events and a physics world. `PhysicsBody`
creates Box2D bodies. `scene.gpu` exposes Metal windows, buffers, textures,
render/compute pipelines and blit operations for lower-level work.

Use `Scene.compute()` from a running scene to submit work on its existing
window. For example, given a `gpu.ComputePipeline` and a `gpu.Buffer` created
in `setup()`, a kernel can write 256 values in four groups of 64 threads.

```python
with self.compute() as encoder:
    encoder.set_pipeline(self.pipeline)
    encoder.set_buffer(self.output, 0)
    encoder.dispatch((4, 1), (64, 1))
data = self.output.read()
```

The first argument to `dispatch` counts threadgroups, and the second gives
the threads per group. Exiting a compute or blit pass waits for completion.
Batch related work in one pass to limit the number of waits per frame.

Start a compute pass after leaving the render pass. It sees the latest
offscreen draws on that window. Dispatching a kernel with a writable texture
triggers one redraw of an otherwise static scene. Buffer-only work and
read-only texture access preserve static frame skipping.

`Node.affine_transform` accepts `(a, b, c, d, tx, ty)` or `None`. It maps local
points to `(a*x + c*y + tx, b*x + d*y + ty)` before the node's scale, rotation
and position, with the same transform composition as an equivalent parent
hierarchy. This lets sprite rigs provide shear and reflection directly without
extra transform nodes. The matrix is copied to six finite floats; assigning
`None` restores component-only transforms. Clipping, coordinate conversion,
layout, cached Layers and capture use the composed transform.
`HStack`, `VStack` and `ZStack` measure each child's local bounds after its affine
matrix, scale and rotation. Spacing and alignment use the enclosing rectangle
in the stack's coordinates. The stack sets the child's position on each layout
pass; it compensates for translation within the affine matrix when aligning
those bounds.
As with other content changes inside a `Layer`, call `layer.invalidate()` after
changing a child's transform.
Layer caches align their raster bounds to local pixels, so equivalent transform
chains do not shift the sampling grid when their enclosing bounds differ.
The cached texture retains nonuniform scale, shear and reflection when drawn;
its clipping and hit testing use that same transform. Changing the layer's own
transform does not require invalidation.

`SpriteBatch` stores many explicitly updated images in one scene node. Append
a `Texture` or `SpriteFrame` with `batch.add_sprite(source, ...)`, which returns
a `BatchSprite` handle with a stable `index`. Handles expose `frame`,
`sprite_size`, `anchor`, `affine_transform`, `opacity`, `visible`, `z`, `tint`,
`blend`, `flip_x`, `flip_y`, and `clip`. Replacing `frame` changes the texture and
UVs; it does not resize the record. Textures are retained but remain owned by
the caller.

```python
batch = scene.SpriteBatch()
scene_root.add(batch)
left = batch.add_sprite(frame, anchor=(0, 0))
right = batch.add_sprite(frame, anchor=(0, 0))
batch.set_transforms((left.index, right.index),
                     ((1, 0, .2, 1, 20, 30), (1, 0, -.2, 1, 80, 30)))
```

`set_transforms(indices, matrices, transform=None)` validates and copies the
entire update before changing any record. The optional keyword `transform`
is prepended to every matrix. `set_poses(indices, poses)` accepts
`(x, y, rotation, scale_x, scale_y)` rows, with rotation in radians. Inputs and
resulting coefficients must be finite. Repeated indices use the final value.
These APIs accept ordinary sequences and do not require NumPy.

`update_sprites(indices, *, transforms=None, poses=None, sizes=None, tints=None,
opacities=None, depths=None, visible=None, transform=None)` combines geometry
and appearance edits in one atomic call. Each supplied column has one value
per index: matrix or pose rows use the formats above, sizes have two components,
tints have four, and the remaining columns contain scalar values. Supply either
transforms or poses; the shared transform requires one of them. Omitted columns
retain their current values. The whole update is validated before any supplied
field changes, and repeated indices use their final values. Sequences and
numeric conversions may execute Python; inputs are snapshotted before reading
their elements so callbacks cannot invalidate the sequence storage being read.

An optional `parent` passed to `add_sprite` must be an earlier handle in the
same batch. Its transform, opacity, visibility and clipping apply to the child;
depth and tint remain independent. Equal depths follow each parent and its
descendants before the next sibling. A record's `ClipRect` uses **batch local
coordinates**, before the record's transform, and intersects inherited clips.
Ordinary Node transforms, scene stacking contexts and screen layers also apply.
`clear()` detaches all records; existing handles no longer affect the batch.
Invalidate an enclosing `Layer` after changes to its cached content.

Rendering callbacks must not edit a batch being collected or recursively
collect that same batch; those operations raise `RuntimeError`. Texture
finalizers follow the same rule. Batch records and their native drawing caches
participate in Python garbage collection, including cycles through custom
textures or clips. Changes in a custom clip's rendered state invalidate a
stationary frame.

Batch records have no actions, input callbacks or scene children. Use ordinary
nodes for those features. Batching reduces CPU traversal and property updates;
texture, blend and clip changes still follow the renderer's existing draw
batching rules, so a SpriteBatch does not guarantee a single GPU draw call.

`gpu.Frame.draw_many(primitive, draws, texture_index=0)` submits an ordered
sequence of `(pipeline, texture, vertex_start, vertex_count)` entries using the
currently bound vertex and fragment buffers. A `None` pipeline or texture keeps
the preceding binding. The complete batch is validated before any draw is
encoded, and its final bindings remain available to subsequent frame calls.
Scene batches adjacent quad draws through this API without changing their
depth, blend or clipping order.

`Path` and `Polygon` tessellate curves and round strokes at the rendering
resolution, accounting for display scale, node/parent and camera transforms,
and capture size. Existing path commands need no changes. `curve_tolerance`
remains an upper bound in local points; rendering refines it toward a subpixel
error target. `curve_depth` bounds recursive subdivision (default 10), and
round arcs are limited to 4096 segments, so extreme magnification can still
reach a quality limit. Small scale changes reuse sufficiently detailed meshes.
Actual corners between curve commands retain their shape.
Curve bounds are measured from the original commands before Layer allocation,
so increasing tessellation quality does not change the measured extent. Stroke
bounds conservatively cover square caps and miter joins. Thumbnail textures use
the requested pixel scale, including scales below one pixel per local point.

`Scene.capture()` and `Node.capture(rect=...)` return an owned `ImageData` with
RGBA pixels, in-memory PNG encoding, PNG saving and optional NumPy/Pillow
conversion. `gpu.Texture.to_image(window)` provides low-level image readback.
See [scene capture and image export](scene-capture.md) for coordinates, alpha,
resolution and lifetime rules, and a drawing/export example.

`TextField` and `TextView` add single-line and multiline native text editing,
including input methods, selection, secure entry, undo/redo and iOS keyboard
configuration. See [scene text input](scene-text-input.md) for options,
callbacks, keyboard avoidance and native overlay behavior.

`TextInputSession` exposes the same editing model without a drawable input
component. Call `session.begin(scene)` / `session.end()` and draw the text,
selection and caret yourself. Its `caret_rect` positions input-method UI, while
`Scene.keyboard_changed()` lets a custom interface respond to the keyboard.

`ClipRect`, `ScreenLayer`, `ScrollView`, `Button`, `Slider`, and `Toggle` support
scene-based interfaces. `Label` supports shaped paragraphs and truncation;
Scene exposes hardware key events, control focus, safe-area and window-state
changes. See [Scene UI foundations](scene-ui.md) for APIs and interaction rules.

macOS uses mouse input and resizable AppKit windows. iOS keeps UIKit touch input.
Window orientation options select an initial desktop aspect ratio. Close windows
and GPU resources explicitly, or use their supported context managers.

## Core ML

| Function | Purpose |
| --- | --- |
| `compile(model_path, output_dir=None)` | Compile a `.mlmodel` or `.mlpackage`. |
| `load(path, compute_units="all")` | Load a compiled model and return a Model. |
| `describe(model)` | Inspect names, shapes, types and optional inputs/outputs. |
| `predict(model, inputs)` | Infer from a dictionary of named inputs. |
| `batch_predict(model, inputs_list)` | Infer a batch of input dictionaries. |
| `metadata(model)` | Read author, license, version and description. |

`compute_units` accepts `all`, `cpuAndNeuralEngine`, `cpuAndGPU` and `cpuOnly`.
Tensor inputs support NumPy float16/32/64 and int32; image inputs use uint8
RGB/RGBA or the model's grayscale dtype. Color outputs are RGBA. Models are
caller-supplied. Stateful inference, training and sequence features are not
exposed by this preview.

## Photos

`pick_media`, `pick_image(s)` and `pick_video(s)` open the system picker and
return typed records containing copied temporary paths and media metadata.
Cancellation returns the wrapper's empty result rather than selecting a file.
Picker calls accept `timeout=300` and cancel pending selection when it expires.
On iOS, dismissal during presentation also completes cancellation. After a
selection, the UI can disappear while the selected files continue loading.
Saving uses `save_image` and `save_video` and returns a typed success record.

Save operations request add permission when needed. Picking selected files does
not require broad Photos access. Temporary selected files are owned by the
caller after return; copy them to permanent storage when needed. A timed-out
Photos save may still complete in the background because the framework does not
provide cancellation of an already-submitted change transaction.

## Location

| API | Result |
| --- | --- |
| `status()` / `permission()` | `LocationStatus` / permission string, without prompting. |
| `request_permission(timeout=120)` | Foreground permission status. |
| `current(timeout=30, accuracy=10, max_age=15)` | One `Coordinates` fix, then stops updates. |
| `watch(accuracy=10, max_age=15, distance_filter=0, capacity=128)` | Context-managed `Watch`. |
| `heading_available()` | Whether this device provides compass headings; does not start sensors. |
| `heading(timeout=10, max_age=5, true_north=False, orientation="portrait")` | One valid `Heading`, then stops its sensors. |
| `watch_heading(angle_filter=1, max_age=5, true_north=False, orientation="portrait", capacity=128)` | Context-managed `HeadingWatch`. |
| `geocode(address, timeout=30)` | A list of `Place` records from Apple. |
| `reverse_geocode(latitude, longitude, timeout=30)` | Address records for supplied coordinates. |

`Coordinates` contains latitude/longitude in degrees, altitude and accuracy in
meters, speed in m/s, course in degrees, and a Unix timestamp. Unavailable
altitude/speed/course values are None. Requested accuracy is a preference;
inspect `horizontal_accuracy` on each fix.

`current()` chooses the newest valid fix within each delivered batch. A positive
`max_age` limits sample age in seconds; zero rejects measurements made before
this request starts updating, while allowing normal delivery latency.

`status()` returns an immutable `LocationStatus` with `permission`, `enabled`
and `precise` attributes. It does not guarantee a usable fix.

`Watch.read(timeout=1)` returns one sample or None. `stats` is an immutable
`StreamStats` with `capacity`, `buffered` and `dropped` attributes. Old samples
are dropped when the queue is full.
Close the watch to stop updates. Permission refusal raises `PermissionError`;
no fix before the deadline raises `TimeoutError` for `current`.

Geocoding uses Apple's regional network service and does not read the device's
location. Results can be ambiguous or absent. `Place` contains optional address
components, coordinates and a time-zone name.

Compass headings describe device orientation, while `Coordinates.course`
describes movement. Magnetic mode does not request location access. Setting
`true_north=True` also starts foreground location updates and waits for a valid
true heading. `Heading` contains `magnetic_heading`, optional `true_heading`,
`accuracy` in degrees, and a Unix `timestamp`. Unsupported devices, including
native macOS, report `heading_available() == False`; starting a compass request
then raises `NotImplementedError`. See [location and compass usage](location.md)
for freshness, orientation, permissions and cleanup.

## Motion

`available()` returns `MotionAvailability` with boolean `accelerometer`,
`gyroscope`, `magnetometer` and fused `device` attributes.
`watch(sensor="device", interval=1/60, capacity=128, reference_frame=None)`
returns a context-managed stream with the same read/stats/close contract as
location. Intervals range from 0.01 through 1 second; device delivery is best
effort. Multiple watches share one native manager, with independent bounded
buffers and delivery intervals. Closing one watch does not stop other watches.

Samples are immutable `AccelerometerSample`, `GyroscopeSample`,
`MagnetometerSample` or `DeviceMotionSample` records, according to the sensor.
Vectors are `Vector3` records with `x`, `y`, `z` attributes; orientation uses
`Attitude` and `Quaternion`. Acceleration and gravity use m/s², rotation uses rad/s,
magnetic fields use microteslas, attitude angles use radians, and timestamps use
seconds since system boot. Device motion also provides an orientation quaternion,
`reference_frame`, optional calibrated `magnetic_field`, and `magnetic_accuracy`.
Raw accelerometer readings include gravity; device-motion `acceleration` excludes it.

`reference_frames()` lists supported device-motion frames: `arbitrary`,
`arbitrary_corrected`, `magnetic_north`, and `true_north`. Select a frame with
`watch(reference_frame=...)`; the default is `arbitrary`. Simultaneous device
watches must use the same frame; conflicting requests raise `ValueError`.
Frame availability does not guarantee calibration or a usable true-north fix.
Native macOS raises `NotImplementedError` when starting phone sensors.
See [motion streams](motion.md) for sample fields, axes, timing, and cleanup.

## Clipboard

`read_text()` and `read_url()` return the first item's text or typed URL, or
`None`. `write_text(text)` and `write_url(url)` replace all items; URL writes
include a plain-text fallback. `read_image()` returns a Pillow image, while
`read_image(as_bytes=True)` returns PNG bytes without Pillow. `write_image(image)`
accepts a Pillow image or encoded image buffer and writes a still PNG.

The OS may add a URL representation after `write_text()`; `read_url()` and
`has_urls()` honor the types it advertises. Use `write_url()` to explicitly
supply a URL and its text fallback on both platforms.

`types()` lists the first item's UTI strings. `read_bytes(type)` and
`write_bytes(data, type="public.png")` transfer binary buffers directly.
`write_item({type: data, ...})` writes several representations of one item, such
as HTML and plain text together. Every write replaces all previous items;
`clear()` removes them. Empty bytes are distinct from a missing representation.

All writes accept `local_only=True` on iOS and macOS to prevent Universal
Clipboard transfer. `expires_in=60` adds an iOS expiration; macOS rejects
expiration before changing the clipboard.

`has_text()`, `has_image()`, and `has_urls()` inspect advertised types across
all items without fetching their contents. `change_count()` reports the OS
change counter. Content reads may invoke system paste permission. Importing the
module does not inspect the clipboard or import Pillow.

See the [clipboard guide](clipboard.md) for examples, format handling, validation,
optional Pillow installation and platform details.

## Sharing

`present(text=None, files=(), urls=(), images=(), attachments=None, timeout=300)`
waits for the system share UI and returns `ShareResult(completed, activity)`.
Put local paths in `files` and absolute non-file URLs in `urls`. `images` accepts
Pillow images and encoded image buffers; `attachments` maps filenames to exact
binary buffers, such as `{"report.pdf": pdf_bytes}`. No destination is chosen
automatically. Binary data is copied directly into native-owned storage.

`open(...)` returns a `ShareRequest` immediately for callers that need explicit
`done`, `wait(timeout)`, and `close()` control. Retain the request. On iOS,
closing cancels visible sharing UI and removes temporary attachments after the
asynchronous dismissal finishes. If UIKit already removed the local sheet for
a handoff, or a macOS service was selected, native completion releases the files.
Closing an unselected macOS picker cancels it immediately. Original files from
`files` are never removed.

User cancellation, including cancellation within a macOS service, returns
`completed=False`; an actual service error raises `OSError`. `activity` contains
an iOS activity type, a localized macOS service title, or `None`. It is not a
portable service identifier or proof that a recipient received the content.
See the [sharing guide](sharing.md) for data formats, ownership and examples.

## Device

`info()` returns an immutable `DeviceInfo` with `platform`, `system_version`,
`machine`, `cpu_count`, `active_cpu_count`, `physical_memory` (bytes), `uptime`
(seconds), `low_power` and `thermal_state` attributes.
`battery()` returns `BatteryInfo(level, state)`; level is 0..1 or None. States
include `charging`, `full`, `unplugged`, `unknown`, `unavailable` and macOS
`not_charging`. Desktops without a battery report `level=None` and
`state="unavailable"`. `storage(path=".")` returns `StorageInfo(total, free)`
in filesystem bytes. No persistent device identifier is returned.

See [system module types](typing.md) for result fields, static checking and
conversion of records to dictionaries.
