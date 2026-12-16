"""Live playback ownership, reuse and controls with a running desktop loop."""

from array import array
import math
import os
from pathlib import Path
import tempfile
import time
import unittest
import wave

import audio
from _cocoa import _audio
from scene import Scene, run


@unittest.skipUnless(os.environ.get("COCOA_PY_UI_TESTS") == "1", "Set COCOA_PY_UI_TESTS=1 for live playback tests.")
class AudioPlaybackTests(unittest.TestCase):
    def setUp(self):
        audio.close()

    def tearDown(self):
        audio.close()

    def drive(self, check, timeout=5):
        class Finished(Exception):
            pass

        class PlaybackScene(Scene):
            def setup(self):
                self.deadline = time.monotonic() + timeout

            def update(self, dt):
                if check():
                    raise Finished
                if time.monotonic() > self.deadline:
                    raise AssertionError(f"Playback did not finish within {timeout} seconds")

        with self.assertRaises(Finished):
            run(PlaybackScene, title="cocoa-py playback validation", background="#000000")

    def test_completed_handles_cannot_control_a_reused_voice(self):
        sound = audio.tone(440, duration=.2, volume=.01, sample_rate=22050)
        following = audio.tone(660, duration=.8, volume=.01, sample_rate=22050)
        self.addCleanup(sound.close)
        self.addCleanup(following.close)
        previous = sound.play()
        current = None
        count = 0

        def check():
            nonlocal current, count
            if current is None:
                if not previous.finished:
                    return False
                current = following.play(loop=True, rate=1.25, semitones=4, volume=.2, pan=.4)
                previous.volume, previous.pan, previous.rate, previous.semitones = .9, -.8, .5, -12
                previous.pause()
                previous.resume()
                previous.stop()
            count += 1
            if count < 4:
                return False
            self.assertTrue(current.playing)
            self.assertAlmostEqual(current.volume, .2)
            self.assertAlmostEqual(current.pan, .4)
            self.assertAlmostEqual(current.rate, 1.25)
            self.assertAlmostEqual(current.semitones, 4)
            self.assertLess(current.position, .15)
            self.assertGreater(_audio._voice_cache_info()["reused"], 0)
            current.stop()
            return True

        self.drive(check)

    def test_short_resampled_sounds_finish_and_reuse_one_slot(self):
        # Alternate shared playback and dedicated pitch processing on one slot.
        sound = audio.tone(440, duration=.04, volume=.005, sample_rate=22050)
        self.addCleanup(sound.close)
        shifts = (0, -4, -4, 4, 0, -12, 12, 0) * 2
        before = _audio._voice_cache_info()
        channel = None
        count = 0

        def check():
            nonlocal channel, count
            if channel is not None:
                if not channel.finished:
                    return False
                self.assertEqual(channel.state, "finished")
            if count == len(shifts):
                after = _audio._voice_cache_info()
                self.assertEqual(after["created"] - before["created"], 1)
                self.assertEqual(after["reused"] - before["reused"], len(shifts) - 1)
                return True
            semitones = shifts[count]
            channel = sound.play(rate=2 ** (semitones / 12), semitones=semitones)
            count += 1
            return False

        self.drive(check, timeout=15)

    def test_reuse_across_formats_keeps_pause_seek_and_pitch_controls(self):
        first = audio.tone(220, duration=.3, volume=.01, sample_rate=22050)
        second = audio.Sound.from_pcm(array("f", [.001, -.001] * 13230).tobytes(), channels=2, sample_rate=44100)
        self.addCleanup(first.close)
        self.addCleanup(second.close)
        count = 0

        def check():
            nonlocal count
            sound = first if count % 2 else second
            channel = sound.play(loop=True, volume=.1)
            channel.pause()
            self.assertTrue(channel.paused)
            channel.rate, channel.semitones = 1.1, 2
            channel.seek(.02)
            channel.resume()
            self.assertTrue(channel.playing)
            channel.rate, channel.semitones = 1, 0
            channel.stop()
            count += 1
            if count < 12:
                return False
            info = _audio._voice_cache_info()
            self.assertGreater(info["reused"], 0)
            self.assertLessEqual(info["idle"], info["capacity"])
            audio.stop_all()
            self.assertEqual(_audio._voice_cache_info()["idle"], 0)
            return True

        self.drive(check)

    def test_automatic_routing_keeps_live_controls(self):
        sound = audio.tone(330, duration=.6, volume=.005, sample_rate=22050)
        self.addCleanup(sound.close)
        before = _audio._voice_cache_info()
        initial = sound.play(loop=True, rate=2, semitones=12)
        self.assertEqual(_audio._voice_cache_info()["processed"], 1)
        initial.stop()
        channel = sound.play(loop=True, volume=.4, pan=.3)
        info = _audio._voice_cache_info()
        self.assertEqual(info["processed"], 0)
        self.assertEqual(info["pcm_active"], 1)
        self.assertEqual(info["created"] - before["created"], 1)
        self.assertEqual(info["reused"] - before["reused"], 1)
        channel.pause()
        channel.seek(.12)
        channel.semitones = -12
        self.assertTrue(channel.paused)
        self.assertAlmostEqual(channel.position, .12, delta=.001)
        self.assertEqual(_audio._voice_cache_info()["stretching"], 1)
        channel.rate = .5
        self.assertEqual(_audio._voice_cache_info()["resampling"], 1)
        channel.resume()

        def check():
            self.assertTrue(channel.playing)
            self.assertAlmostEqual(channel.volume, .4)
            self.assertAlmostEqual(channel.pan, .3)
            if channel.position < .17:
                return False
            channel.stop()
            return True

        self.drive(check)

    def test_live_gain_and_pan_validation(self):
        sound = audio.tone(330, duration=.25, volume=.001)
        self.addCleanup(sound.close)
        channel = sound.play(loop=True)
        for value in (-1, 0, 1):
            channel.pan = value
            self.assertEqual(channel.pan, value)
        for value in (2, -2, math.inf, math.nan):
            with self.assertRaises(ValueError):
                channel.pan = value
            self.assertEqual(channel.pan, 1)
        for value in (-1, math.inf, math.nan):
            with self.assertRaises(ValueError):
                channel.volume = value
            with self.assertRaises(ValueError):
                channel.fade(value, .025)
        channel.volume = 2
        self.assertEqual(channel.volume, 2)
        channel.fade(1.5, .025)
        self.assertTrue(channel.playing)
        channel.stop()

    def test_burst_pools_follow_demand_and_release_idle_resources(self):
        sound = audio.tone(440, duration=.1, volume=.001, sample_rate=22050)
        other = audio.tone(220, duration=.1, volume=.001, sample_rate=48000)
        self.addCleanup(sound.close)
        self.addCleanup(other.close)
        held = sound.play(loop=True, semitones=3)
        voices = [sound.play(loop=True) for _ in range(80)]
        voices.append(other.play(loop=True))
        info = _audio._voice_cache_info()
        self.assertEqual(info["pcm_sources"], 2)
        self.assertEqual(info["pcm_active"], len(voices) + 1)
        self.assertEqual(info["processed"], 1)
        for voice in voices:
            voice.fade_out(.025)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            info = _audio._voice_cache_info()
            if info["pcm_sources"] == 1 and info["pcm_idle"] == 0:
                break
            time.sleep(.02)
        self.assertEqual(info["pcm_sources"], 1)
        self.assertEqual(info["pcm_active"], 1)
        self.assertEqual(info["pcm_idle"], 0)
        self.assertTrue(held.playing)
        self.assertTrue(all(v.state == "stopped" for v in voices))
        held.stop()
        audio.stop_all()
        self.assertEqual(_audio._voice_cache_info()["pcm_sources"], 0)

    def test_live_automation_uses_the_same_timeline_and_releases_processing(self):
        sound = audio.tone(440, duration=.25, volume=.002, sample_rate=48000)
        self.addCleanup(sound.close)
        channel = sound.play(loop=True, rate=1, semitones=0)
        self.assertEqual(_audio._voice_cache_info()["processed"], 0)
        for i in range(24):
            channel.rate = 1 + (i % 4) * .1
            channel.semitones = (i % 7) - 3
            if i == 8:
                channel.eq(low=2)
            if i == 16:
                channel.reverb(mix=10)
            time.sleep(.005)
            self.assertTrue(channel.playing)
            self.assertLess(channel.position, channel.duration)
        channel.rate, channel.semitones = 1, 0
        self.assertEqual(_audio._voice_cache_info()["processed"], 1)
        channel.stop()
        plain = sound.play()
        self.assertEqual(_audio._voice_cache_info()["processed"], 0)
        self.assertTrue(plain.wait(timeout=2))

    def test_repeated_effect_controls_survive_presets_and_bypass(self):
        sound = audio.tone(440, duration=.5, volume=.001)
        self.addCleanup(sound.close)
        channel = sound.play(loop=True)
        for i in range(8):
            channel.reverb(mix=5 + i, preset=audio.REVERB_SMALL_ROOM if i < 4 else audio.REVERB_LARGE_HALL)
            channel.distortion(mix=10 - i, preset=audio.DISTORTION_DRUMS_BUFFER_BEATS if i < 4 else
                               audio.DISTORTION_DRUMS_BIT_BRUSH)
            channel.delay(time=.02, feedback=5, mix=i)
            channel.eq(mid=-i)
            time.sleep(.01)
            if i % 2:
                channel.eq_off()
                channel.distortion_off()
                channel.reverb_off()
                channel.delay_off()
        for update in (channel.reverb, channel.distortion, channel.delay):
            with self.assertRaises(ValueError):
                update(mix=math.nan)
        with self.assertRaises(ValueError):
            channel.eq(mid=math.inf)
        self.assertTrue(channel.playing)
        self.assertGreater(channel.position, 0)
        channel.stop()

    def test_mixed_channel_lifetime_events_and_effect_transition(self):
        sound = audio.tone(220, duration=.12, volume=.001, sample_rate=24000)
        self.addCleanup(sound.close)
        ended = sound.play()
        self.assertTrue(ended.wait(timeout=2))
        self.assertTrue(ended.finished)
        current = sound.play(loop=True)
        ended.stop()
        current.pause()
        current.seek(.08)
        current.fade_out(.025)
        time.sleep(.05)
        self.assertTrue(current.paused)
        self.assertAlmostEqual(current.position, .08, delta=.001)
        current.resume()
        self.assertTrue(current.wait(timeout=2))
        self.assertEqual(current.state, "stopped")
        reasons = [e["reason"] for e in audio.get_events() if e["type"] == "playback_ended"]
        self.assertEqual(reasons, ["finished", "stopped"])
        effect = sound.play(loop=True)
        effect.pause()
        effect.seek(.04)
        effect.delay(time=.02, feedback=0, mix=5)
        self.assertEqual(_audio._voice_cache_info()["processed"], 1)
        self.assertTrue(effect.paused)
        self.assertAlmostEqual(effect.position, .04, delta=.001)
        effect.resume()
        self.assertTrue(effect.playing)
        effect.stop()
        audio.stop_all()
        self.assertEqual(_audio._voice_cache_info()["pcm_sources"], 0)

    def test_effect_rebuild_and_shutdown_release_cached_voices(self):
        sound = audio.tone(330, duration=.3, volume=.005)
        self.addCleanup(sound.close)
        warm = sound.play(loop=True)
        warm.stop()
        channel = sound.play(loop=True, volume=.1)
        channel.delay(time=.02, feedback=10, mix=5)
        channel.reverb(mix=5)
        count = 0

        def check():
            nonlocal count
            self.assertTrue(channel.playing)
            count += 1
            if count < 4:
                return False
            channel.stop()
            voices = [sound.play(loop=True, volume=.01) for _ in range(18)]
            for voice in voices:
                voice.stop()
            info = _audio._voice_cache_info()
            self.assertGreater(info["idle"], 0)
            self.assertLessEqual(info["idle"], info["capacity"])
            audio.close()
            self.assertEqual(_audio._voice_cache_info()["idle"], 0)
            self.assertFalse(audio.get_device_info()["engine_running"])
            return True

        self.drive(check)

    def test_file_stream_keeps_an_independent_timeline_after_pcm_completion(self):
        directory = tempfile.TemporaryDirectory(prefix="cocoa_audio_stream_")
        self.addCleanup(directory.cleanup)
        path = Path(directory.name) / "stream.wav"
        with wave.open(str(path), "wb") as output:
            output.setparams((1, 2, 22050, 0, "NONE", "not compressed"))
            output.writeframes(bytes(22050 * 2))
        sound = audio.tone(220, duration=.2, volume=.005, sample_rate=22050)
        stream = audio.Stream(str(path))
        self.addCleanup(sound.close)
        self.addCleanup(stream.close)
        previous = sound.play()
        current = None
        count = 0

        def check():
            nonlocal current, count
            if current is None:
                if not previous.finished:
                    return False
                reused = _audio._voice_cache_info()["reused"]
                current = stream.play()
                self.assertEqual(_audio._voice_cache_info()["reused"], reused)
            count += 1
            if count < 4:
                return False
            self.assertTrue(current.playing)
            self.assertLess(current.position, .15)
            current.stop()
            return True

        self.drive(check)

    def test_live_rate_pitch_changes_switch_processors_and_survive_reuse(self):
        sound = audio.tone(220, duration=.8, volume=.005)
        self.addCleanup(sound.close)
        semitones = 3.71
        channel = sound.play(loop=True, rate=2 ** (semitones / 12), semitones=semitones)
        count = 0

        def routes(resampling, stretching):
            info = _audio._voice_cache_info()
            self.assertEqual(info["resampling"], resampling)
            self.assertEqual(info["stretching"], stretching)

        def check():
            nonlocal count, channel
            count += 1
            if count == 2:
                routes(1, 0)
                channel.semitones = 0
                routes(0, 1)
            elif count == 4:
                channel.pause()
                channel.rate = .5
                channel.semitones = -12
                channel.seek(.2)
                channel.resume()
                routes(1, 0)
                self.assertTrue(channel.playing)
                self.assertAlmostEqual(channel.position, .2, delta=.06)
            elif count == 6:
                channel.delay(time=.02, feedback=0, mix=5)
                routes(1, 0)
            elif count == 8:
                channel.stop()
                routes(0, 0)
                warm = sound.play(loop=True, rate=2, semitones=12)
                warm.stop()
                reused = _audio._voice_cache_info()["reused"]
                channel = sound.play(loop=True, rate=1, semitones=0)
                self.assertGreater(_audio._voice_cache_info()["reused"], reused)
                routes(0, 0)
                self.assertTrue(channel.playing)
                channel.rate = 1.3
                channel.semitones = 12 * math.log2(1.3)
                routes(1, 0)
            elif count == 10:
                channel.stop()
                routes(0, 0)
                audio.stop_all()
                self.assertEqual(_audio._voice_cache_info()["idle"], 0)
                return True
            return False

        self.drive(check)


if __name__ == "__main__":
    unittest.main()
