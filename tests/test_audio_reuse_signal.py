"""Check native voice reuse against freshly created nodes at the PCM output."""

from array import array
import cmath
from itertools import product
import json
import math
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import sysconfig
import tempfile
import unittest
import wave


ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("xcrun"), "Requires Apple's macOS audio engine and compiler")
class AudioReuseSignalTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory(prefix="cocoa_audio_reuse_")
        cls.addClassCleanup(directory.cleanup)
        cls.directory = Path(directory.name)
        cls.executable = cls.directory / "probe"
        cls.rendered_cases = {}
        command = ["xcrun", "clang++", "-std=c++17", "-fobjc-arc", "-O1",
                   "-I", str(ROOT / "native/audio"), "-I", sysconfig.get_path("include")]
        framework = sysconfig.get_config_var("PYTHONFRAMEWORK")
        if framework:
            command += ["-F", sysconfig.get_config_var("PYTHONFRAMEWORKPREFIX"), "-framework", framework]
        else:
            library_dir = sysconfig.get_config_var("LIBDIR")
            command += [str(Path(library_dir) / sysconfig.get_config_var("LDLIBRARY")),
                        "-Wl,-rpath," + library_dir]
            command += shlex.split(sysconfig.get_config_var("LIBS") or "")
            command += shlex.split(sysconfig.get_config_var("SYSLIBS") or "")
        for name in ("AVFoundation", "AudioToolbox", "CoreAudio", "QuartzCore", "AppKit"):
            command += ["-framework", name]
        command += [str(ROOT / "tests/native_audio_reuse_probe.mm"), "-o", str(cls.executable)]
        compiled = subprocess.run(command, capture_output=True, text=True, timeout=90)
        if compiled.returncode:
            raise AssertionError(compiled.stdout + compiled.stderr)

    def render_cases(self, mode):
        if mode not in self.rendered_cases:
            directory = self.directory / mode
            directory.mkdir()
            if mode == "pending":
                samples = array("h", (int(8191 * math.sin(2 * math.pi * 1733 * i / 22050))
                                      for i in range(13230)))
                with wave.open(str(directory / "pending.wav"), "wb") as output:
                    output.setparams((1, 2, 22050, 0, "NONE", "not compressed"))
                    output.writeframes(samples.tobytes())
            rendered = subprocess.run([str(self.executable), str(directory), mode],
                                      capture_output=True, text=True, timeout=60)
            self.assertEqual(rendered.returncode, 0, rendered.stdout + rendered.stderr)
            name = "cases" if mode.isdecimal() else mode
            cases = [json.loads(line) for line in (directory / f"{name}.jsonl").read_text().splitlines()]
            self.rendered_cases[mode] = directory, cases
        return self.rendered_cases[mode]

    @staticmethod
    def read_pcm(path):
        pcm = array("f")
        pcm.frombytes(path.read_bytes())
        return pcm

    def test_stopped_and_finished_voices_do_not_leak_into_following_silence(self):
        directory, cases = self.render_cases("16")
        self.assertEqual(len(cases), 16)
        for case in cases:
            with self.subTest(**case):
                pcm = self.read_pcm(directory / case["file"])
                self.assertEqual(len(pcm), 38400)
                peak = max(abs(value) for value in pcm)
                if case["frequency"] == 0:
                    self.assertLessEqual(peak, 1e-6, "Previous sound leaked into a silent buffer")
                else:
                    self.assertGreater(peak, .1, "Audible control buffer did not reach the output")
                    self.assertLess(peak, .26, "Playback produced an unexpected output peak")
                self.assertEqual(case["reused"], not case["fresh"])

    def test_restarted_voices_preserve_position_and_signal_across_pause(self):
        directory, cases = self.render_cases("restart")
        for rate, direct in product((22050, 48000), (False, True)):
            with self.subTest(rate=rate, direct=direct):
                positions = [case["position"] for case in cases if case["rate"] == rate and case["direct"] == direct]
                self.assertEqual(len(positions), 4)
                for position in positions:
                    self.assertAlmostEqual(position, (1 if direct else 2) * 48 * 128 / 48000, delta=.015)
                name = "direct" if direct else "restart"
                pcm = self.read_pcm(directory / f"{name}-{rate}.f32")
                if direct:
                    self.assertGreater(max(map(abs, pcm[:480])), .1)
                # Measure each voice independently of its starting phase. Each
                # 128-frame window contains an integer number of cycles.
                for hz in (375, 750, 1125, 1500):
                    basis = [cmath.exp(-2j * math.pi * hz * i / 48000) for i in range(128)]
                    levels = [abs(sum(v * b for v, b in zip(pcm[i:i + 128], basis))) / 64
                              for i in range(0, len(pcm), 128)]
                    self.assertAlmostEqual(sum(v > .1 for v in levels) * 128 / 48000, .35, delta=.02)
                self.assertLess(max(map(abs, pcm[-4800:])), 1e-6)

    def test_mixed_bursts_start_together_and_fade_at_sample_resolution(self):
        directory, cases = self.render_cases("burst")
        self.assertEqual(cases, [{"created": 96, "reused": 0}, {"created": 0, "reused": 96}])
        pcm = self.read_pcm(directory / "burst.f32")
        self.assertEqual(len(pcm), 2 * 384)
        for i, value in enumerate(pcm):
            self.assertAlmostEqual(value, 96 / 256 * max(0, 1 - (i % 384 + 1) / 240), delta=2e-6)

    def test_first_live_pitch_change_preserves_the_remaining_audio(self):
        directory, cases = self.render_cases("pitch")
        self.assertEqual(len(cases), 2)
        for case in cases:
            with self.subTest(**case):
                self.assertAlmostEqual(case["before"], .2, delta=.01)
                self.assertAlmostEqual(case["after"], case["before"], delta=.01)
                pcm = self.read_pcm(directory / ("paused.f32" if case["paused"] else "playing.f32"))
                # Count from the first frame of the change, including priming.
                active = [i for i, v in enumerate(pcm) if abs(v) > .01]
                self.assertTrue(active)
                self.assertLess(active[0], 128)
                self.assertLess(max(b - a for a, b in zip(active, active[1:])), 128)
                self.assertAlmostEqual((active[-1] - active[0]) / 48000, .3, delta=.015)
                crossings = sum(a < 0 <= b for a, b in zip(pcm, pcm[1:active[-1] + 1]))
                self.assertAlmostEqual(crossings, .3 * 750, delta=8)

    def test_automatic_processing_preserves_a_continuous_source_clock(self):
        directory, cases = self.render_cases("automation")
        self.assertEqual(len(cases), 6)
        for case in cases:
            with self.subTest(**case):
                pcm = self.read_pcm(directory / case["file"])
                self.assertEqual(len(pcm), 48000)
                # Every five-millisecond window across the transitions
                # should contain the tone, including the first processed block.
                for i in range(480, len(pcm), 240):
                    self.assertGreater(max(map(abs, pcm[i:i + 240])), .025, f"Dropout at frame {i}")
                # Even the shifted tone changes by less than .02 per sample.
                # Leave room for filter transients, but catch abrupt splices.
                self.assertLess(max(abs(b - a) for a, b in zip(pcm, pcm[1:])), .04)
                if case["change"] == "effect":
                    # Inserting another effect must preserve the existing EQ
                    # attenuation throughout the overlap.
                    self.assertLess(max(map(abs, pcm[10560:])), .1)
                position = .8 if case["change"] == "rate" else .6
                self.assertAlmostEqual(case["position"], position, delta=.001)
                self.assertAlmostEqual(case["end"], position + .4, delta=.00025)
                for start in (19200, 38400):
                    window = pcm[start:start + 7200]
                    crossings = [i for i, (a, b) in enumerate(zip(window, window[1:])) if a <= 0 < b]
                    freq = (len(crossings) - 1) * 48000 / (crossings[-1] - crossings[0])
                    shifted = case["change"] == "pitch" and start == 19200
                    self.assertAlmostEqual(freq, 375 * 2 ** (7 / 12) if shifted else 375, delta=4)
                    if case["change"] == "effect":
                        self.assertAlmostEqual(max(window), .25 * 2 ** -.5 * 10 ** (-6 / 20), delta=.01)

    def test_latest_controls_reach_the_next_render_block(self):
        directory, cases = self.render_cases("parameters")
        self.assertEqual(len(cases), 5)
        for case in cases:
            with self.subTest(**case):
                self.assertEqual(case["advance"], 128 * case["rate"])
        samples = self.read_pcm(directory / "mix.f32")
        self.assertEqual(len(samples), 512)
        for block, level in enumerate((0, .125, 0, .125)):
            with self.subTest(block=block):
                self.assertAlmostEqual(samples[128 * block + 127], level, delta=.005)
        equalized = self.read_pcm(directory / "eq.f32")
        self.assertAlmostEqual(max(map(abs, equalized[-1024:])), .125 * 10 ** (-12 / 20), delta=.003)
        shifted = self.read_pcm(directory / "pitch.f32")[-4800:]
        crossings = sum(a <= 0 < b for a, b in zip(shifted, shifted[1:]))
        self.assertAlmostEqual(crossings * 10, 2000, delta=15)

    def test_rate_before_first_render_or_seek_uses_the_new_latency(self):
        directory, cases = self.render_cases("priming")
        self.assertEqual(len(cases), 8)
        for case in cases:
            with self.subTest(**case):
                pcm = self.read_pcm(directory / case["file"])
                # Allow for the test asset's initial attack and rate conversion.
                for i in range(0, len(pcm) - 480, 480):
                    self.assertGreater(max(map(abs, pcm[i:i + 480])), .01)

    def test_concurrent_parameter_and_graph_publication(self):
        _, cases = self.render_cases("concurrent")
        self.assertGreater(cases[0]["blocks"], 1)

    def test_short_blocks_continue_the_previous_crossfade(self):
        directory, _ = self.render_cases("handoff")
        samples = self.read_pcm(directory / "rapid.f32")
        self.assertGreater(max(map(abs, samples)), .1)
        # 220 Hz and 440 Hz at this level move by at most .015 per sample.
        self.assertLess(max(abs(a - b) for a, b in zip(samples, samples[1:])), .03)

    def test_preroll_retry_discards_unrelated_overlap_samples(self):
        directory, _ = self.render_cases("handoff")
        pcm = self.read_pcm(directory / "retry.f32")
        self.assertLess(max(abs(x - .125) for x in pcm), .005)

    def test_tiny_initial_shift_does_not_bypass_a_later_octave(self):
        directory, _ = self.render_cases("handoff")
        pcm = self.read_pcm(directory / "octave.f32")[-9600:]
        crossings = sum(a <= 0 < b for a, b in zip(pcm, pcm[1:]))
        self.assertAlmostEqual(crossings * 5, 440, delta=5)

    def test_time_stages_return_to_the_pool_while_the_voice_keeps_playing(self):
        _, (cached,) = self.render_cases("handoff")
        self.assertEqual(cached, {"stretch": 1, "resample": 1})

    def test_disabled_delay_discards_pending_echoes(self):
        directory, (case,) = self.render_cases("effects")
        pcm = self.read_pcm(directory / "delay.f32")
        self.assertLess(max(map(abs, pcm[:case["echo"] - 16])), 1e-6)
        self.assertGreater(max(map(abs, pcm[case["echo"] - 16:case["echo"] + 16])), .1)

    def test_wet_preset_change_keeps_the_input_impulse_out_of_the_output(self):
        directory, _ = self.render_cases("effects")
        pcm = self.read_pcm(directory / "preset.f32")
        self.assertLess(abs(pcm[0]), 1e-5)
        self.assertGreater(max(map(abs, pcm[1:])), .005)

    def test_preset_change_across_seek_discards_the_old_tail(self):
        directory, _ = self.render_cases("effects")
        self.assertLess(max(map(abs, self.read_pcm(directory / "seek.f32"))), 1e-6)

    def test_preset_change_waits_for_the_first_successful_pull(self):
        directory, _ = self.render_cases("effects")
        for mode in ("retry", "republish", "knob"):
            with self.subTest(mode=mode):
                pcm = self.read_pcm(directory / f"preset-{mode}.f32")
                self.assertLess(abs(pcm[0]), 1e-5)
                self.assertGreater(max(map(abs, pcm[1:])), .005)

    def test_retry_during_first_live_edit_keeps_the_fade_from_direct_audio(self):
        directory, _ = self.render_cases("effects")
        pcm = self.read_pcm(directory / "first-retry.f32")
        self.assertAlmostEqual(pcm[0], .25, delta=.001)
        self.assertGreater(pcm[-1], .05)
        self.assertLess(pcm[-1], .20)

    def assert_preroll_matches_reference(self, directory, prefix, reference):
        for attempt in (1, 2, 3):
            with self.subTest(attempt=attempt):
                pcm = self.read_pcm(directory / f"{prefix}-{attempt}.f32")
                self.assertEqual(len(pcm), len(reference))
                self.assertLess(max(abs(a - b) for a, b in zip(reference, pcm)), .001)

    def test_preroll_retries_resume_at_the_interrupted_pull(self):
        directory, _ = self.render_cases("retries")
        reference = self.read_pcm(directory / "preroll-0.f32")
        self.assertGreater(max(map(abs, reference)), .1)
        self.assert_preroll_matches_reference(directory, "preroll", reference)

    def test_seek_after_interrupted_preroll_discards_pre_seek_audio(self):
        directory, _ = self.render_cases("retries")
        reference = self.read_pcm(directory / "preroll-seek-0.f32")
        self.assertLess(max(map(abs, reference[:3000])), .001)
        self.assertGreater(max(map(abs, reference[6600:8600])), .1)
        self.assert_preroll_matches_reference(directory, "preroll-seek", reference)

    def test_retry_preserves_current_gain_and_start_of_the_next_fade(self):
        _, (gain,) = self.render_cases("retries")
        self.assertAlmostEqual(gain["before"], .68)
        self.assertEqual(gain["before"], gain["after"])
        self.assertAlmostEqual(gain["next"], .68 + .32 * 128 / 4800, delta=1e-5)

    def test_preset_change_continues_an_incomplete_effect_fade(self):
        directory, _ = self.render_cases("effects")
        pcm = self.read_pcm(directory / "interrupted.f32")
        self.assertAlmostEqual(pcm[0], .25, delta=.001)
        self.assertLess(abs(pcm[128] - pcm[127]), .003)
        self.assertLess(max(abs(a - b) for a, b in zip(pcm, pcm[1:])), .005)

    def test_live_edits_preserve_echo_and_processed_frame_timing(self):
        directory, cases = self.render_cases("continuity")
        self.assertEqual(len(cases), 5)
        reference = self.read_pcm(directory / "echo-control.f32")
        self.assertGreater(max(map(abs, reference[24000:26400])), .2)
        for case in cases:
            with self.subTest(**case):
                samples = self.read_pcm(directory / case["file"])
                if "rate" in case:
                    self.assertEqual(case["advance"], 128 * case["rate"])
                    self.assertLess(max(map(abs, samples)), 1e-6, "Dry PCM escaped the delay")
                else:
                    self.assertLess(max(abs(a - b) for a, b in zip(reference, samples)), .001)

    def test_completion_includes_the_last_resampled_impulse(self):
        directory, cases = self.render_cases("presentation")
        self.assertEqual(len(cases), 3)
        for case in cases:
            with self.subTest(**case):
                samples = self.read_pcm(directory / case["file"])
                end = case["end"]
                self.assertGreater(max(map(abs, samples[:end])), .15)
                self.assertLess(max(map(abs, samples[end:])), .001)
                self.assertLessEqual(end, 6144 + 128)

    def test_seek_during_loading_preserves_the_requested_position(self):
        directory, cases = self.render_cases("pending")
        self.assertEqual(len(cases), 6)
        for case in cases:
            with self.subTest(**case):
                self.assertAlmostEqual(case["pending_offset"], .2)
                self.assertAlmostEqual(case["paused_position"], .2, delta=1 / 22050)
                pcm = self.read_pcm(directory / f"{case['prefix']}-resumed.f32")
                audible = [i for i, value in enumerate(pcm) if abs(value) > .001]
                self.assertGreater(len(audible), 1000)
                duration = (audible[-1] - audible[0] + 1) / 48000
                self.assertAlmostEqual(duration, (.6 - .2) / case["rate"], delta=.015)

    def test_pause_during_loading_keeps_a_reused_player_silent_until_resume(self):
        directory, cases = self.render_cases("pending")
        self.assertEqual(len(cases), 6)
        for case in cases:
            with self.subTest(**case):
                self.assertFalse(case["playing_while_paused"])
                self.assertFalse(case["finished_while_paused"])
                self.assertEqual(case["reused"], case["warm"])
                paused = self.read_pcm(directory / f"{case['prefix']}-paused.f32")
                resumed = self.read_pcm(directory / f"{case['prefix']}-resumed.f32")
                self.assertLessEqual(max(map(abs, paused)), 1e-6)
                self.assertGreater(max(map(abs, resumed)), .1)
                self.assertTrue(case["completed"])

    def test_recording_restoration_preserves_rate_pitch_and_cached_reuse(self):
        directory, cases = self.render_cases("restored")
        self.assertEqual(len(cases), 6)
        for case in cases:
            with self.subTest(**case):
                self.assertEqual(case["reused"], 1)
                if case["paused"]:
                    pcm = self.read_pcm(directory / f"{case['prefix']}-paused.f32")
                    self.assertLessEqual(max(map(abs, pcm)), 1e-6)
                for stage in ("restored", "reused"):
                    pcm = self.read_pcm(directory / f"{case['prefix']}-{stage}.f32")
                    audible = [i for i, value in enumerate(pcm) if abs(value) > .001]
                    self.assertGreater(len(audible), 1000)
                    # Interpolate zero crossings away from the fades to measure
                    # audible pitch independently of processor properties.
                    crossings = [i - pcm[i] / (pcm[i + 1] - pcm[i])
                                 for i in range(audible[0] + 480, audible[-1] - 480)
                                 if pcm[i] <= 0 < pcm[i + 1]]
                    self.assertGreater(len(crossings), 10)
                    frequency = 48000 * (len(crossings) - 1) / (crossings[-1] - crossings[0])
                    self.assertAlmostEqual(frequency, 997 * case["rate"], delta=2)
                    duration = (audible[-1] - audible[0] + 1) / 48000
                    source_duration = .15 if stage == "reused" else .4 - case["position"]
                    self.assertAlmostEqual(duration, source_duration / case["rate"], delta=.015)


if __name__ == "__main__":
    unittest.main()
