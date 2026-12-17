"""Ordering and presentation of synchronous Metal passes."""

from contextlib import ExitStack
import os
import struct
import subprocess
import sys
import unittest

from scene import Scene, Sprite, gpu


KERNEL = """
#include <metal_stdlib>
using namespace metal;

kernel void increment(device uint *data [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    data[i] += i;
}

kernel void paint(texture2d<float, access::write> image [[texture(0)]]) {
    image.write(float4(1, 0, 0, 1), uint2(0));
}

kernel void read_pixel(texture2d<float, access::read> image [[texture(0)]],
                       device float4 *pixel [[buffer(0)]]) {
    pixel[0] = image.read(uint2(0));
}
"""


def check_pass(kind):
    with ExitStack() as cleanup:
        window = gpu.Window("Metal pass completion")
        cleanup.callback(window.close)
        scene = Scene()
        scene._init(window, "#000000")
        cleanup.callback(scene._close)
        data = gpu.Buffer(256)
        cleanup.callback(data.close)
        if kind == "compute":
            data.write(bytes(256))
            library = gpu.Library(KERNEL)
            cleanup.callback(library.close)
            pipeline = gpu.ComputePipeline(library, function="increment")
            cleanup.callback(pipeline.close)
        else:
            texture = gpu.Texture.render_target(64, 1)
            cleanup.callback(texture.close)
            with window.frame(clear_color=(1, 0, 0, 1), target_texture=texture):
                pass

        for frame in range(1, 33):
            # Acquiring a slot installs the completion handler on presentation.
            window.acquire_frame_slot()
            with window.frame():
                pass
            if kind == "compute":
                with scene.compute() as encoder:
                    encoder.set_pipeline(pipeline)
                    encoder.set_buffer(data, 0)
                    encoder.dispatch((2, 1), (32, 1))
                expected = struct.pack("64I", *(i * frame for i in range(64)))
            else:
                with window.blit() as encoder:
                    encoder.copy_texture_to_buffer(texture, data, bytes_per_row=256)
                expected = bytes((0, 0, 255, 255)) * 64
            if data.read() != expected:
                raise AssertionError(f"Incorrect {kind} result after frame {frame}")


@unittest.skipUnless(os.environ.get("COCOA_PY_UI_TESTS") == "1", "Requires a desktop Metal window.")
class PassCompletionTests(unittest.TestCase):
    def test_readback_after_presentation(self):
        # Bound a regression to the child process if the completion queue deadlocks.
        for kind in ("compute", "blit"):
            with self.subTest(kind=kind):
                result = subprocess.run([sys.executable, __file__, kind], timeout=20,
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)


@unittest.skipUnless(os.environ.get("COCOA_PY_UI_TESTS") == "1", "Requires a desktop Metal window.")
class ComputeTextureTests(unittest.TestCase):
    def setUp(self):
        self.window = gpu.Window("Compute textures")
        self.addCleanup(self.window.close)
        self.library = gpu.Library(KERNEL)
        self.addCleanup(self.library.close)
        self.texture = gpu.Texture.render_target(1, 1)
        self.addCleanup(self.texture.close)
        self.data = gpu.Buffer(16)
        self.addCleanup(self.data.close)
        with self.window.frame(clear_color=(0, 0, 1, 1), target_texture=self.texture):
            pass
        self.assertEqual(self.texture.to_image(self.window).rgba, bytes((0, 0, 255, 255)))

    def pipeline(self, function):
        pipeline = gpu.ComputePipeline(self.library, function=function)
        self.addCleanup(pipeline.close)
        return pipeline

    def test_compute_reads_the_latest_offscreen_render(self):
        read = self.pipeline("read_pixel")
        for color in ((1, 0, 0, 1), (0, 1, 0, 1)):
            with self.window.frame(clear_color=color, target_texture=self.texture):
                pass
            with self.window.compute() as encoder:
                encoder.set_pipeline(read)
                encoder.set_texture(self.texture, 0)
                encoder.set_buffer(self.data, 0)
                encoder.dispatch((1, 1), (1, 1))
            self.assertEqual(struct.unpack("4f", self.data.read()), color)

    def test_compute_requires_a_finished_render_pass(self):
        with self.window.frame(target_texture=self.texture):
            with self.assertRaisesRegex(RuntimeError, "render pass"):
                with self.window.compute():
                    pass

    def test_open_compute_does_not_delay_prior_draws_until_exit(self):
        pixels = gpu.Buffer(256)
        self.addCleanup(pixels.close)
        with self.window.frame(clear_color=(1, 0, 0, 1), target_texture=self.texture):
            pass
        with self.window.compute():
            with self.window.blit() as encoder:
                encoder.copy_texture_to_buffer(self.texture, pixels, bytes_per_row=256)
            self.assertEqual(pixels.read(length=4), bytes((0, 0, 255, 255)))  # BGRA

    def static_sprite(self):
        scene = Scene()
        scene._init(self.window, "#000000")
        self.addCleanup(scene._close)
        scene.add(Sprite(self.texture, x=32, y=32, size=(32, 32)))
        scene._render()
        return scene

    def test_read_only_texture_dispatch_preserves_static_frame_skipping(self):
        scene = self.static_sprite()
        paint = self.pipeline("paint")
        read = self.pipeline("read_pixel")
        submitted = gpu.resource_counts()["submitted_frames"]
        with scene.compute() as encoder:
            encoder.set_texture(self.texture, 0)
            encoder.set_buffer(self.data, 0)
            # Selecting a writable pipeline without dispatching it changes no pixels.
            encoder.set_pipeline(paint)
            encoder.set_pipeline(read)
            encoder.dispatch((1, 1), (1, 1))
        self.assertEqual(struct.unpack("4f", self.data.read()), (0, 0, 1, 1))
        scene._render()
        self.assertEqual(gpu.resource_counts()["submitted_frames"], submitted)

    def test_texture_dispatch_redraws_a_static_sprite_once(self):
        scene = self.static_sprite()
        paint = self.pipeline("paint")
        read = self.pipeline("read_pixel")
        increment = self.pipeline("increment")
        submitted = gpu.resource_counts()["submitted_frames"]

        compute = scene.compute()
        with compute as encoder:
            encoder.set_pipeline(paint)
            encoder.set_texture(self.texture, 0)
            encoder.dispatch((1, 1), (1, 1))
            # A later read must not hide the earlier write in this pass.
            encoder.set_pipeline(read)
            encoder.set_buffer(self.data, 0)
            encoder.dispatch((1, 1), (1, 1))
        self.assertEqual(struct.unpack("4f", self.data.read()), (1, 0, 0, 1))
        scene._render()
        self.assertEqual(gpu.resource_counts()["submitted_frames"], submitted + 1)

        # Reusing the pass for buffer-only work must preserve static frame skipping.
        with compute as encoder:
            encoder.set_pipeline(increment)
            encoder.set_buffer(self.data, 0)
            encoder.dispatch((1, 1), (4, 1))
        scene._render()
        self.assertEqual(gpu.resource_counts()["submitted_frames"], submitted + 1)


if __name__ == "__main__":
    check_pass(sys.argv[1])
