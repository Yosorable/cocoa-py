// Compile the shipped audio implementation into an isolated rendering probe.
// No microphone, device output, game state, or production App is used.
#include "AudioModule.mm"
#include <chrono>
#include <thread>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <filesystem>

static constexpr unsigned kProbeBlock = 128;
static constexpr double kProbeOutputRate = 48000;
static AVAudioPCMBuffer *probeOutput;
static bool probeLastReused;

static void check(BOOL value, NSString *message) {
    if (!value) throw std::runtime_error(message.UTF8String ?: "audio probe failed");
}

static void beginProbeEngine() {
    gEngine = [AVAudioEngine new];
    gMixer = gEngine.mainMixerNode;
    auto format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kProbeOutputRate channels:2];
    [gEngine connect:gMixer to:gEngine.outputNode format:format];
    NSError *error = nil;
    check([gEngine enableManualRenderingMode:AVAudioEngineManualRenderingModeOffline
                                     format:format maximumFrameCount:kProbeBlock error:&error], error.localizedDescription);
    check([gEngine startAndReturnError:&error], error.localizedDescription);
    probeOutput = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:kProbeBlock];
}

static void endProbeEngine() {
    for (auto &entry : gChannels) {
        if (!entry.second.completed) disconnectChannel(&entry.second);
    }
    trimPCMSources(true);
    gChannels.clear();
    [gEngine stop];
    gMixer = nil;
    gEngine = nil;
    gEngineReady = NO;
    probeOutput = nil;
}

static long long playProbeSound(double sr, unsigned channels, double frequency, double seconds, float rate,
                               bool loop = false) {
    const auto frames = (AVAudioFrameCount)llround(sr * seconds);
    auto format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:sr channels:channels];
    auto buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
    buffer.frameLength = frames;
    for (unsigned c = 0; c < channels; ++c) {
        for (unsigned i = 0; i < frames; ++i) {
            // Fade edges so a discontinuous test asset cannot masquerade as a
            // playback-node reuse artifact. Stopped cases deliberately cut it.
            double envelope = std::min({1.0, i / (sr * .005), (frames - 1 - i) / (sr * .005)});
            buffer.floatChannelData[c][i] = frequency == 0 ? 0 : .25 * envelope * std::sin(2 * M_PI * frequency * i / sr);
        }
    }
    long long handle = nextHandle();
    ChannelRecord &channel = gChannels[handle];
    channel.handle = handle;
    channel.soundHandle = 0;
    channel.soundBuffer = buffer;
    channel.duration = seconds;
    channel.volume = 1;
    channel.pan = 0;
    channel.pitch = rate;
    channel.semitones = 12 * std::log2(rate);
    channel.looping = loop;
    channel.generation = 1;
    connectChannel(&channel);
    check(!channel.error, channel.error);
    check(rescheduleFromPosition(&channel, 0), channel.error);
    check(startChannelPlayback(&channel) == nil, channel.error);
    return handle;
}

static void renderBlock(std::vector<float> *samples = nullptr) {
    NSError *error = nil;
    auto result = [gEngine renderOffline:kProbeBlock toBuffer:probeOutput error:&error];
    check(result == AVAudioEngineManualRenderingStatusSuccess, error.localizedDescription);
    check(probeOutput.frameLength == kProbeBlock, @"partial output block");
    if (samples) {
        for (unsigned i = 0; i < probeOutput.frameLength; ++i)
            samples->push_back(probeOutput.floatChannelData[0][i]);
    }
    // Drain player callbacks and service PCM completions on the render clock.
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, .0005, false);
    std::lock_guard<std::mutex> lock(gMutex);
    if (!gPCMSources.empty()) servicePCMVoices();
}

static std::vector<float> transition(double sr, unsigned channels, float firstRate, float nextRate,
                                     bool stopEarly, bool fresh, double nextFrequency) {
    beginProbeEngine();
    auto first = playProbeSound(sr, channels, 997, .15, firstRate);
    unsigned firstBlocks = 0;
    if (stopEarly) {
        for (unsigned i = 0; i < 15; ++i) renderBlock();
        completeChannel(first, YES);
    } else {
        while (!gChannels[first].completed && firstBlocks++ < 1500) renderBlock();
        check(gChannels[first].completed, @"natural completion was not delivered");
    }
    const auto reusedBefore = gVoicesReused;
    if (fresh) trimPCMSources(true);
    auto next = playProbeSound(sr, channels, nextFrequency, .15, nextRate);
    probeLastReused = gVoicesReused - reusedBefore == 1;
    check(!fresh || !probeLastReused, @"fresh comparison unexpectedly reused a voice");
    std::vector<float> output;
    for (unsigned i = 0; i < 300; ++i) renderBlock(&output);
    check(gChannels[next].completed, @"second sound did not finish");
    endProbeEngine();
    return output;
}

static void writeSamples(const std::string &directory, const std::string &name,
                         const std::vector<float> &samples) {
    std::ofstream file(directory + "/" + name, std::ios::binary);
    file.write((const char *)samples.data(), samples.size() * sizeof(float));
    if (!file) throw std::runtime_error("cannot write rendered samples");
}

static PyObject *checkedResult(PyObject *value) {
    if (!value) {
        PyErr_Print();
        throw std::runtime_error("native Python audio call failed");
    }
    return value;
}

// Start several voices together after the engine clock has advanced. Reusing a
// stopped node must not copy that clock into the new channel's source position.
static void restartCases(const std::string &directory) {
    std::ofstream metadata(directory + "/restart.jsonl");
    for (double rate : {22050., 48000.}) {
        for (bool direct : {false, true}) {
            beginProbeEngine();
            const float speed = direct ? 1.f : 2.f;
            std::vector<long long> handles;
            for (unsigned i = 0; i < 4; ++i)
                handles.push_back(playProbeSound(rate, 1, 0, 1., speed));
            for (unsigned i = 0; i < 160; ++i) renderBlock();
            for (auto handle : handles) completeChannel(handle, YES);
            handles.clear();
            const auto before = gVoicesReused;
            for (double frequency : {375., 750., 1125., 1500.})
                handles.push_back(playProbeSound(rate, 1, frequency / speed, .35 * speed, speed));
            check(gVoicesReused - before == handles.size(), @"stopped nodes were not reused");

            std::vector<float> pcm;
            for (unsigned i = 0; i < 48; ++i) renderBlock(&pcm);
            for (auto handle : handles) pauseChannel(&gChannels.at(handle));
            for (unsigned i = 0; i < 32; ++i) renderBlock(&pcm);
            for (auto handle : handles) {
                auto &channel = gChannels.at(handle);
                metadata << "{\"rate\":" << rate << ",\"direct\":" << direct
                         << ",\"position\":" << channelPosition(&channel) << "}\n";
                check(resumeChannel(&channel) == nil, @"resume failed");
            }
            for (unsigned i = 0; i < 240; ++i) renderBlock(&pcm);
            for (auto handle : handles)
                check(gChannels.at(handle).completed, @"restarted voice did not finish");
            writeSamples(directory, (direct ? "direct-" : "restart-") + std::to_string(int(rate)) + ".f32", pcm);
            endProbeEngine();
        }
    }
}

// Submit a whole burst before rendering anything. Each source contributes a
// constant signal so missing attacks, skew and envelope steps are measurable.
static void mixedBurstCases(const std::string &directory) {
    beginProbeEngine();
    std::ofstream metadata(directory + "/burst.jsonl");
    std::vector<float> pcm;
    for (unsigned round = 0; round < 2; ++round) {
        auto created = gVoicesCreated, reused = gVoicesReused;
        std::vector<long long> handles;
        for (unsigned i = 0; i < 96; ++i) {
            auto h = playProbeSound(48000, 1, 0, .1, 1.f);
            handles.push_back(h);
            auto &ch = gChannels.at(h);
            check(ch.mixed && !ch.player, @"unexpected per-voice player");
            std::fill_n(ch.soundBuffer.floatChannelData[0], ch.soundBuffer.frameLength, 1.f / 256);
            ch.mixed->setPan(-1);
            ch.fadeActive = YES;
            ch.fadeDuration = .005;
            ch.fadeTarget = 0;
            schedulePCMFade(&ch);
        }
        check(gPCMSources.size() == 1, @"burst created extra source nodes");
        for (unsigned block = 0; block < 3; ++block) renderBlock(&pcm);
        for (auto h : handles) {
            auto &ch = gChannels.at(h);
            check(ch.completed && ch.stopped && !ch.mixed, @"release did not retire the voice");
        }
        metadata << "{\"created\":" << gVoicesCreated - created << ",\"reused\":"
                 << gVoicesReused - reused << "}\n";
    }
    writeSamples(directory, "burst.f32", pcm);
    // Mix stereo and mono on the same bus across a short loop boundary.
    auto mono = playProbeSound(48000, 1, 0, .001, 1.f, true);
    auto stereo = playProbeSound(48000, 2, 0, .001, 1.f, true);
    auto &a = gChannels.at(mono);
    auto &b = gChannels.at(stereo);
    check(a.mixed->pool == b.mixed->pool, @"mono and stereo did not share a source");
    a.mixed->pool->master = .5f;
    std::fill_n(a.soundBuffer.floatChannelData[0], 48, .25f);
    std::fill_n(b.soundBuffer.floatChannelData[0], 48, .5f);
    std::fill_n(b.soundBuffer.floatChannelData[1], 48, -.25f);
    b.mixed->setPan(.5f);
    renderBlock();
    for (unsigned i = 0; i < kProbeBlock; ++i) {
        check(std::abs(probeOutput.floatChannelData[0][i] - .125f * (M_SQRT1_2 + 1)) < 1e-5,
              @"left mix differs from native equal-power mono and stereo balance");
        check(std::abs(probeOutput.floatChannelData[1][i] - .125f * (M_SQRT1_2 - 1)) < 1e-5,
              @"right mix differs from native equal-power mono and stereo balance");
    }
    check(uint32_t(a.mixed->cursor.load()) == kProbeBlock % 48, @"inexact loop boundary");
    std::vector<long long> suspended;
    suspendChannelsForEngineStop(suspended);
    [gEngine stop];
    NSError *error = nil;
    check([gEngine startAndReturnError:&error], error.localizedDescription);
    check(restoreChannelsAfterEngineStop(suspended) == nil, @"could not restart mixed voices");
    renderBlock();
    check(uint32_t(a.mixed->cursor.load()) == (2 * kProbeBlock) % 48, @"restart lost loop position");
    endProbeEngine();
}

static void livePitchCases(const std::string &directory) {
    std::ofstream metadata(directory + "/pitch.jsonl");
    for (bool paused : {false, true}) {
        beginProbeEngine();
        auto handle = playProbeSound(22050, 1, 375, .8, 1.f);
        auto &channel = gChannels.at(handle);
        check(channel.mixed && !channel.player, @"expected shared PCM playback");
        for (unsigned i = 0; i < 75; ++i) renderBlock();
        if (paused) pauseChannel(&channel);
        double before = channelPosition(&channel);
        channel.semitones = 12;
        check(updateChannelPitch(&channel), @"cannot set pitch");
        check(channel.varispeed.bypass && !channel.timePitch.bypass, @"missing independent pitch shift");
        channel.pitch = 2;
        check(updateChannelPitch(&channel), @"cannot set rate");
        check(!channel.varispeed.bypass && channel.timePitch.bypass, @"missing coupled rate and pitch");
        check(channel.mixed->processing && channel.mixed->playing.load() == !paused,
              @"changing pitch changed playback state");
        if (paused) {
            for (unsigned i = 0; i < 10; ++i) renderBlock();
            check(resumeChannel(&channel) == nil, @"resume after pitch change failed");
        }
        metadata << "{\"paused\":" << paused << ",\"before\":" << before
                 << ",\"after\":" << channelPosition(&channel) << "}\n";
        std::vector<float> pcm;
        for (unsigned i = 0; !channel.completed && i < 1500; ++i) renderBlock(&pcm);
        check(channel.completed, @"channel did not finish after changing pitch");
        writeSamples(directory, paused ? "paused.f32" : "playing.f32", pcm);
        endProbeEngine();
    }
}

static void automationCases(const std::string &directory) {
    std::ofstream metadata(directory + "/automation.jsonl");
    for (double sr : {22050., 48000.}) {
        for (const std::string change : {"rate", "pitch", "effect"}) {
            beginProbeEngine();
            const auto handle = playProbeSound(sr, 1, 375, 2., 1.f, true);
            auto &ch = gChannels.at(handle);
            auto original = ch.mixed;
            std::vector<float> pcm;
            for (unsigned i = 0; i < 75; ++i) renderBlock(&pcm);
            if (change == "effect") {
                ch.chEQ = [[AVAudioUnitEQ alloc] initWithNumberOfBands:1];
                ch.chEQ.globalGain = -6;
                check(rebuildChannelChain(&ch), @"cannot attach EQ");
            } else {
                if (change == "rate") ch.pitch = 1.5f;
                else ch.semitones = 7;
                check(updateChannelPitch(&ch), @"cannot change playback");
            }
            for (unsigned i = 0; i < 150; ++i) {
                if (i == 45) {
                    ch.chDelay = [AVAudioUnitDelay new];
                    ch.chDelay.wetDryMix = 0;
                    check(rebuildChannelChain(&ch), @"cannot insert delay into live processing");
                }
                if (i == 100) {
                    ch.chReverb = [AVAudioUnitReverb new];
                    ch.chReverb.wetDryMix = 0;
                    check(rebuildChannelChain(&ch), @"cannot insert reverb before delay");
                }
                renderBlock(&pcm);
            }
            auto position = channelPosition(&ch);
            ch.pitch = 1;
            ch.semitones = 0;
            check(updateChannelPitch(&ch), @"cannot return to normal playback");
            for (unsigned i = 0; i < 150; ++i) renderBlock(&pcm);
            check(ch.mixed == original && original->processing && !ch.error,
                  @"automation lost the voice or its processing graph");
            const auto file = change + "-" + std::to_string(int(sr)) + ".f32";
            writeSamples(directory, file, pcm);
            metadata << "{\"change\":\"" << change << "\",\"file\":\"" << file
                     << "\",\"position\":" << position << ",\"end\":" << channelPosition(&ch) << "}\n";
            endProbeEngine();
        }
    }
}

static void presentationCases(const std::string &directory) {
    std::ofstream metadata(directory + "/presentation.jsonl");
    for (double rate : {8000., 24000., 48000.}) {
        beginProbeEngine();
        auto h = playProbeSound(rate, 2, 0, .128, 1.f);
        auto &ch = gChannels.at(h);
        auto buffer = ch.soundBuffer;
        buffer.floatChannelData[0][buffer.frameLength - 1] = .25f;
        std::vector<float> samples;
        for (unsigned i = 0; !ch.completed && i < 100; ++i) renderBlock(&samples);
        check(ch.completed, @"missing natural completion");
        const auto end = samples.size();
        for (int i = 0; i < 4; ++i) renderBlock(&samples);
        std::string file = "end-" + std::to_string(int(rate)) + ".f32";
        writeSamples(directory, file, samples);
        metadata << "{\"file\":\"" << file << "\",\"end\":" << end << "}\n";
        endProbeEngine();
    }
}

// Measure the block that hears each command. Inspecting the channel's
// requested parameters alone cannot detect an extra block of stale audio.
static void parameterCases(const std::string &directory) {
    Py_Initialize();
    std::ofstream metadata(directory + "/parameters.jsonl");
    beginProbeEngine();
    auto h = playProbeSound(48000, 2, 0, 2, 1.f, true);
    auto &ch = gChannels.at(h);
    for (unsigned c = 0; c < 2; ++c)
        std::fill_n(ch.soundBuffer.floatChannelData[c], 96000, .125f);
    auto delay = [&](float mix) {
        auto args = Py_BuildValue("(Lddd)", h, 1.5, 0., double(mix));
        Py_DECREF(checkedResult(audio_channel_delay(nullptr, args, nullptr)));
        Py_DECREF(args);
    };
    delay(0);
    for (unsigned i = 0; i < 40; ++i) renderBlock();
    std::vector<float> samples;
    for (float target : {100.f, 0.f, 100.f, 0.f}) {
        for (unsigned i = 0; i < 1000; ++i) delay(i % 100);
        delay(target);
        renderBlock(&samples);
    }
    writeSamples(directory, "mix.f32", samples);
    ch.pitch = 1.25f;
    check(updateChannelPitch(&ch), @"cannot start time stretching");
    for (unsigned i = 0; i < 40; ++i) renderBlock();
    for (float rate : {.5f, 1.5f, 1.0625f, 2.f, 1.f}) {
        auto before = uint32_t(ch.mixed->cursor.load());
        ch.pitch = rate;
        check(updateChannelPitch(&ch), @"cannot update speed");
        renderBlock();
        auto after = uint32_t(ch.mixed->cursor.load());
        metadata << "{\"rate\":" << rate << ",\"advance\":" << after - before << "}\n";
    }
    // Verify the effect and time units themselves, independently of cursor math.
    auto eq = [&](double mid) {
        auto args = Py_BuildValue("(Lddd)", h, 0., mid, 0.);
        Py_DECREF(checkedResult(audio_channel_eq(nullptr, args, nullptr)));
        Py_DECREF(args);
    };
    for (unsigned i = 0; i < 96000; ++i) {
        for (unsigned c = 0; c < 2; ++c)
            ch.soundBuffer.floatChannelData[c][i] = .125 * std::sin(2 * M_PI * 1000 * i / 48000);
    }
    eq(0);
    for (unsigned i = 0; i < 60; ++i) renderBlock();
    eq(-12);
    samples.clear();
    for (unsigned i = 0; i < 20; ++i) renderBlock(&samples);
    writeSamples(directory, "eq.f32", samples);
    eq(0);
    ch.semitones = 2;
    check(updateChannelPitch(&ch), @"cannot enable pitch shift");
    for (unsigned i = 0; i < 60; ++i) renderBlock();
    ch.semitones = 12;
    check(updateChannelPitch(&ch), @"cannot update pitch");
    samples.clear();
    for (unsigned i = 0; i < 120; ++i) renderBlock(&samples);
    writeSamples(directory, "pitch.f32", samples);
    // Revisit the same routes repeatedly, with a delay still attached.
    // Keeping a single spare used to force new engine construction on
    // each cycle when several snapshots were still in flight.
    auto &pool = *ch.mixed->pool;
    std::vector<std::weak_ptr<PCMTimeStage>> stages;
    for (int cycle = 0; cycle < 6; ++cycle) {
        for (const auto &[rate, shift] : {std::pair{1.5f, 0.f}, {1.f, 0.f}, {1.f, 3.f},
                                          {2.f, 12.f}, {2.f, 4.f}, {1.f, 0.f}}) {
            ch.pitch = rate;
            ch.semitones = shift;
            check(updateChannelPitch(&ch), @"cannot switch time stage");
            const auto &stage = ch.mixed->processing->target.time;
            if (stage->engine) {
                const bool known = std::any_of(stages.begin(), stages.end(),
                    [&](const auto &prior) { return prior.lock() == stage; });
                if (!known) {
                    check(cycle < 2, @"warm mode changes kept allocating time stages");
                    stages.push_back(stage);
                }
            }
            renderBlock();
        }
    }
    completeChannel(h, YES);
    check(!stages.empty() && pool.processors.size() >= stages.size(), @"time stages were lost");
    for (const auto &stage : pool.processors)
        check(!stage->left && !stage->right && stage->frames == 0, @"cache retained a PCM source");
    endProbeEngine();
    Py_Finalize();
}

// Leave all successful pulls to the real time unit. A retry must not
// advance the public cursor, even if part of the preroll already ran.
static void failPull(PCMVoice &voice, unsigned attempt = 1) {
    auto &stage = *voice.processing->target.time;
    auto original = stage.renderBlock;
    const auto before = voice.cursor.load();
    __block unsigned pulls = 0;
    stage.renderBlock = ^AVAudioEngineManualRenderingStatus(AVAudioFrameCount count, AudioBufferList *out,
                                                            OSStatus *error) {
        if (++pulls == attempt) return AVAudioEngineManualRenderingStatusCannotDoInCurrentContext;
        return original(count, out, error);
    };
    renderBlock();
    stage.renderBlock = original;
    check(pulls == attempt && voice.cursor.load() == before, @"retry changed the source position");
}

static void handoffCases(const std::string &directory) {
    std::ofstream metadata(directory + "/handoff.jsonl");
    beginProbeEngine();
    auto h = playProbeSound(48000, 2, 220, 1., 1.f, true);
    auto &ch = gChannels.at(h);
    auto change = [&](float rate, float shift) {
        ch.pitch = rate;
        ch.semitones = shift;
        check(updateChannelPitch(&ch), @"cannot change processing mode");
    };
    std::vector<float> pcm;
    for (int i = 0; i < 30; ++i) renderBlock();
    for (int i = 0; i < 10; ++i) {
        change(2, 12);
        renderBlock(&pcm);
        change(1, 0);
        renderBlock(&pcm);
    }
    writeSamples(directory, "rapid.f32", pcm);
    change(1, 1e-7f);
    for (int i = 0; i < 40; ++i) renderBlock();
    change(1, 12);
    pcm.clear();
    for (int i = 0; i < 150; ++i) renderBlock(&pcm);
    writeSamples(directory, "octave.f32", pcm);
    auto &time = ch.mixed->processing->target.time;
    std::weak_ptr<PCMTimeStage> stretch = time;
    change(2, 12);
    renderBlock();
    std::weak_ptr<PCMTimeStage> resample = time;
    change(1, 0);
    for (int i = 0; i < 4; ++i) renderBlock();
    auto &pool = *ch.mixed->pool;
    auto cached = [&](auto &stage) {
        return std::find(pool.processors.begin(), pool.processors.end(), stage.lock()) != pool.processors.end();
    };
    metadata << "{\"stretch\":" << cached(stretch) << ",\"resample\":" << cached(resample) << "}\n";
    endProbeEngine();

    // Force a retry during preroll. The next stage has a marked overlap
    // buffer, as if it had previously processed an unrelated sound.
    beginProbeEngine();
    auto &retry = gChannels.at(playProbeSound(48000, 2, 0, 1., 2.f, true));
    for (unsigned c = 0; c < 2; ++c)
        std::fill_n(retry.soundBuffer.floatChannelData[c], 48000, .125f);
    for (int i = 0; i < 8; ++i) renderBlock();
    retry.semitones = 0;
    check(updateChannelPitch(&retry), @"cannot start stretching");
    auto &target = retry.mixed->processing->target;
    target.time->latency = kProbeBlock;
    failPull(*retry.mixed);
    check(!retry.completed && target.time->prime, @"expected a retryable preroll");
    retry.semitones = 12;
    check(updateChannelPitch(&retry), @"cannot switch after preroll retry");
    auto &overlap = target.time->previous;
    std::fill(overlap.begin(), overlap.end(), .75f);
    pcm.clear();
    for (int i = 0; i < 3; ++i) renderBlock(&pcm);
    writeSamples(directory, "retry.f32", pcm);
    endProbeEngine();
}

static void retryCases(const std::string &directory) {
    std::ofstream metadata(directory + "/retries.jsonl");
    auto renderPreroll = [&](unsigned attempt, bool seek) {
        beginProbeEngine();
        auto &ch = gChannels.at(playProbeSound(48000, 2, 0, 2., 1.f));
        for (unsigned c = 0; c < 2; ++c) {
            auto *data = ch.soundBuffer.floatChannelData[c] + 40 * kProbeBlock;
            for (unsigned i = 1100; i < 6800; ++i) data[i] = .15 * std::sin(2 * M_PI * 330 * i / 48000.);
            // The seek lands in silence before a distinct second tone.
            auto *destination = ch.soundBuffer.floatChannelData[c] + 48000;
            for (unsigned i = 6400; i < 8800; ++i) destination[i] = .2 * std::sin(2 * M_PI * 600 * i / 48000.);
        }
        for (int i = 0; i < 40; ++i) renderBlock();
        ch.semitones = 3;
        check(updateChannelPitch(&ch), @"cannot start stretching");
        // Exercise at least three preroll pulls regardless of the host's latency.
        auto &stage = *ch.mixed->processing->target.time;
        stage.latency = std::max(stage.latency, 2 * PCMTimeStage::blockSize + 1);
        if (attempt) failPull(*ch.mixed, attempt);
        if (seek) check(rescheduleFromPosition(&ch, 1.), @"seek during preroll failed");
        std::vector<float> pcm;
        for (int i = 0; i < 100; ++i) renderBlock(&pcm);
        const auto prefix = seek ? "preroll-seek-" : "preroll-";
        writeSamples(directory, prefix + std::to_string(attempt) + ".f32", pcm);
        endProbeEngine();
    };
    for (unsigned attempt : {0, 1, 2, 3}) {
        renderPreroll(attempt, false);
        renderPreroll(attempt, true);
    }

    beginProbeEngine();
    auto &ch = gChannels.at(playProbeSound(48000, 2, 375, 1., 2.f));
    for (int i = 0; i < 10; ++i) renderBlock();
    ch.fadeActive = YES;
    ch.fadeDuration = .1;
    ch.fadeTarget = 0;
    schedulePCMFade(&ch);
    for (int i = 0; i < 12; ++i) renderBlock();
    const auto before = ch.volume;
    failPull(*ch.mixed);
    const auto after = ch.volume;
    ch.fadeElapsed = 0;
    ch.fadeTarget = 1;
    schedulePCMFade(&ch);
    failPull(*ch.mixed);
    renderBlock();
    metadata << "{\"before\":" << before << ",\"after\":" << after << ",\"next\":" << ch.volume << "}\n";
    endProbeEngine();
}

static void effectSwitchCases(const std::string &directory) {
    Py_Initialize();
    std::ofstream metadata(directory + "/effects.jsonl");
    beginProbeEngine();
    auto h = playProbeSound(48000, 2, 0, 2., 1.f, true);
    auto &ch = gChannels.at(h);
    for (unsigned c = 0; c < 2; ++c) {
        auto samples = ch.soundBuffer.floatChannelData[c];
        // A pending echo when disabled and a fresh impulse after re-enabling.
        samples[1600] = samples[56000] = .25f;
    }
    auto delay = [&] {
        auto args = Py_BuildValue("(Lddd)", h, .3, 0., 100.);
        Py_DECREF(checkedResult(audio_channel_delay(nullptr, args, nullptr)));
        Py_DECREF(args);
    };
    delay();
    for (int i = 0; i < 40; ++i) renderBlock();
    auto args = Py_BuildValue("(L)", h);
    Py_DECREF(checkedResult(audio_channel_delay_off(nullptr, args)));
    Py_DECREF(args);
    for (int i = 0; i < 375; ++i) renderBlock();
    delay();
    std::vector<float> pcm;
    for (int i = 0; i < 160; ++i) renderBlock(&pcm);
    writeSamples(directory, "delay.f32", pcm);
    metadata << "{\"echo\":" << 56000 + 14400 - 415 * kProbeBlock << "}\n";
    endProbeEngine();

    auto reverb = [&](int preset, double mix = 100.) {
        auto args = Py_BuildValue("(Ldi)", h, mix, preset);
        Py_DECREF(checkedResult(audio_channel_reverb(nullptr, args, nullptr)));
        Py_DECREF(args);
    };
    for (const std::string mode : {"preset", "preset-retry", "preset-republish", "preset-knob"}) {
        beginProbeEngine();
        h = playProbeSound(48000, 2, 0, 1., 1.f, true);
        auto &voice = *gChannels.at(h).mixed;
        for (unsigned c = 0; c < 2; ++c)
            voice.buffer.floatChannelData[c][40 * kProbeBlock] = .25f;
        reverb(AVAudioUnitReverbPresetLargeHall);
        for (int i = 0; i < 40; ++i) renderBlock();
        if (mode != "preset") {
            args = Py_BuildValue("(Ld)", h, 3.);
            Py_DECREF(checkedResult(audio_set_semitones(nullptr, args)));
            Py_DECREF(args);
        }
        if (mode == "preset-knob") reverb(AVAudioUnitReverbPresetLargeHall, 0.);
        else reverb(AVAudioUnitReverbPresetMediumRoom);
        if (mode != "preset") {
            failPull(voice);
            if (mode != "preset-retry") reverb(AVAudioUnitReverbPresetMediumRoom);
        }
        pcm.clear();
        for (int i = 0; i < 64; ++i) renderBlock(&pcm);
        writeSamples(directory, mode + ".f32", pcm);
        endProbeEngine();
    }

    // The intermediate preset is pending when the seek resets its history.
    // The previous audible preset must not supply a tail at the new position.
    beginProbeEngine();
    h = playProbeSound(48000, 2, 440, 2., 1.f);
    for (unsigned c = 0; c < 2; ++c)
        std::fill_n(gChannels.at(h).soundBuffer.floatChannelData[c] + 48000, 48000, 0.f);
    reverb(AVAudioUnitReverbPresetLargeHall);
    for (int i = 0; i < 104; ++i) renderBlock();
    reverb(AVAudioUnitReverbPresetSmallRoom);
    args = Py_BuildValue("(Ld)", h, 1.);
    Py_DECREF(checkedResult(audio_channel_seek(nullptr, args)));
    Py_DECREF(args);
    reverb(AVAudioUnitReverbPresetMediumRoom);
    pcm.clear();
    for (int i = 0; i < 4; ++i) renderBlock(&pcm);
    writeSamples(directory, "seek.f32", pcm);
    endProbeEngine();

    // Replace a fully wet reverb halfway through its fade from dry input.
    beginProbeEngine();
    h = playProbeSound(48000, 2, 0, 1., 1.f);
    for (unsigned c = 0; c < 2; ++c)
        std::fill_n(gChannels.at(h).soundBuffer.floatChannelData[c], 48000, .25f);
    for (int i = 0; i < 4; ++i) renderBlock();
    reverb(AVAudioUnitReverbPresetLargeHall);
    pcm.clear();
    renderBlock(&pcm);
    reverb(AVAudioUnitReverbPresetMediumRoom);
    renderBlock(&pcm);
    writeSamples(directory, "interrupted.f32", pcm);
    endProbeEngine();

    // A live voice entering its first processor has no previous graph.
    beginProbeEngine();
    h = playProbeSound(48000, 2, 0, 1., 1.f);
    auto &direct = gChannels.at(h);
    for (unsigned c = 0; c < 2; ++c)
        std::fill_n(direct.soundBuffer.floatChannelData[c], 48000, .25f);
    for (int i = 0; i < 40; ++i) renderBlock();
    direct.semitones = 3;
    check(updateChannelPitch(&direct), @"cannot attach time processor");
    reverb(AVAudioUnitReverbPresetLargeHall);
    failPull(*direct.mixed);
    reverb(AVAudioUnitReverbPresetLargeHall);
    pcm.clear();
    renderBlock(&pcm);
    writeSamples(directory, "first-retry.f32", pcm);
    endProbeEngine();
    Py_Finalize();
}

static void primingCases(const std::string &directory) {
    std::ofstream metadata(directory + "/priming.jsonl");
    for (double sr : {22050., 48000.}) {
        for (const std::string change : {"initial", "paused", "seek", "after-seek"}) {
            beginProbeEngine();
            auto h = playProbeSound(sr, 1, 375, 2., 1.f, true);
            auto &ch = gChannels.at(h);
            ch.pitch = 1.25f;
            check(updateChannelPitch(&ch), @"cannot enable time stretching");
            if (change == "paused") pauseChannel(&ch);
            if (change == "seek" || change == "after-seek") {
                for (int i = 0; i < 55; ++i) renderBlock();
                if (change == "after-seek")
                    check(rescheduleFromPosition(&ch, .32), @"seek before rate change failed");
            }
            ch.pitch = .25f;
            check(updateChannelPitch(&ch), @"cannot retune time stretching");
            if (change == "seek")
                check(rescheduleFromPosition(&ch, .32), @"seek after rate change failed");
            if (change == "paused") check(resumeChannel(&ch) == nil, @"resume failed");
            std::vector<float> pcm;
            for (unsigned i = 0; i < 50; ++i) renderBlock(&pcm);
            const auto file = change + "-" + std::to_string(int(sr)) + ".f32";
            writeSamples(directory, file, pcm);
            metadata << "{\"file\":\"" << file << "\"}\n";
            endProbeEngine();
        }
    }
}

// Race the real voice callback with a single serialized producer. Alternate
// graph changes and numeric updates while keeping the source speed constant.
static void concurrentCases(const std::string &directory) {
    beginProbeEngine();
    auto h = playProbeSound(48000, 2, 375, 1., .5f, true);
    auto &ch = gChannels.at(h);
    ch.chDelay = [AVAudioUnitDelay new];
    ch.chDelay.delayTime = .3;
    ch.chDelay.wetDryMix = 0;
    check(rebuildChannelChain(&ch), @"cannot attach delay");
    auto *voice = ch.mixed;
    std::atomic<bool> stop{false}, bad{false};
    std::atomic<unsigned> blocks{0};
    std::thread thread([&] {
        @autoreleasepool {
            uint32_t index = 0;
            while (!stop.load()) {
                float l[kProbeBlock]{}, r[kProbeBlock]{};
                voice->pool->mix(l, r, kProbeBlock);
                index = (index + kProbeBlock / 2) % 48000;
                if (uint32_t(voice->cursor.load()) != index || voice->processing->failed) bad = true;
                for (float x : l) if (!std::isfinite(x)) bad = true;
                ++blocks;
            }
        }
    });
    while (!blocks.load()) std::this_thread::yield();
    for (unsigned i = 0; i < 2000 && !bad; ++i) {
        std::lock_guard<std::mutex> lock(gMutex);
        ch.semitones = (i / 50) % 2 ? -12.f : float(i % 7);
        if (!updateChannelPitch(&ch)) bad = true;
        if (i % 100 == 0) {
            ch.chReverb = [AVAudioUnitReverb new];
            ch.chReverb.wetDryMix = 25;
            if (!rebuildChannelChain(&ch)) bad = true;
        }
        PCMParameters params;
        params.add(kDelayParam_WetDryMix, float(i % 25));
        voice->processing->setEffect(PCMProcessor::delay, params);
    }
    stop = true;
    thread.join();
    check(!bad, @"concurrent edits lost processed audio or changed the source clock");
    std::ofstream(directory + "/concurrent.jsonl") << "{\"blocks\":" << blocks.load() << "}\n";
    endProbeEngine();
}

static void effectContinuityCases(const std::string &directory) {
    std::ofstream metadata(directory + "/continuity.jsonl");
    for (const std::string change : {"control", "pitch", "eq"}) {
        beginProbeEngine();
        auto h = playProbeSound(48000, 2, 0, 2, 2.f, true);
        auto &ch = gChannels.at(h);
        for (unsigned i = 0; i < 4800; ++i) {
            const double t = i / 48000.;
            for (unsigned c = 0; c < 2; ++c)
                ch.soundBuffer.floatChannelData[c][19200 + i] =
                    .125 * (1 - cos(20 * M_PI * t)) * sin(1100 * M_PI * t);
        }
        ch.chDelay = [AVAudioUnitDelay new];
        ch.chDelay.delayTime = .3;
        ch.chDelay.feedback = 0;
        ch.chDelay.wetDryMix = 100;
        check(rebuildChannelChain(&ch), @"cannot prepare delay");
        std::vector<float> pcm;
        for (unsigned i = 0; i < 138; ++i) renderBlock(&pcm);
        // The burst has entered the delay line but its echo is still pending.
        if (change == "pitch") {
            ch.semitones = 0;
            check(updateChannelPitch(&ch), @"cannot change pitch");
        } else if (change == "eq") {
            ch.chEQ = [[AVAudioUnitEQ alloc] initWithNumberOfBands:1];
            check(rebuildChannelChain(&ch), @"cannot add EQ");
        }
        for (unsigned i = 0; i < 160; ++i) renderBlock(&pcm);
        const auto file = "echo-" + change + ".f32";
        writeSamples(directory, file, pcm);
        metadata << "{\"file\":\"" << file << "\"}\n";
        endProbeEngine();
    }
    for (float rate : {.25f, 2.f}) {
        beginProbeEngine();
        auto h = playProbeSound(48000, 2, 0, 1., rate, true);
        auto &ch = gChannels.at(h);
        for (unsigned c = 0; c < 2; ++c)
            std::fill_n(ch.soundBuffer.floatChannelData[c], 48000, .125f);
        ch.chDelay = [AVAudioUnitDelay new];
        ch.chDelay.delayTime = .3;
        ch.chDelay.feedback = 0;
        ch.chDelay.wetDryMix = 100;
        check(rebuildChannelChain(&ch), @"cannot prepare delayed playback");
        for (unsigned i = 0; i < 32; ++i) renderBlock();
        auto before = uint32_t(ch.mixed->cursor.load());
        std::vector<float> pcm;
        // Leave a new control snapshot half written for a block. The renderer
        // must continue playing the published speed and delay without waiting.
        auto &target = ch.mixed->processing->target;
        target.rate = 1;
        target.effects[PCMProcessor::delay].enabled = false;
        renderBlock(&pcm);
        target.rate = rate;
        target.effects[PCMProcessor::delay].enabled = true;
        ch.mixed->processing->publish();
        auto after = uint32_t(ch.mixed->cursor.load());
        for (unsigned i = 0; i < 4; ++i) renderBlock(&pcm);
        const auto file = "busy-" + std::to_string(rate) + ".f32";
        writeSamples(directory, file, pcm);
        metadata << "{\"file\":\"" << file << "\",\"rate\":" << rate
                 << ",\"advance\":" << (after - before) << "}\n";
        endProbeEngine();
    }
}

static void pendingPlaybackCases(const std::string &directory) {
    Py_Initialize();
    std::ofstream metadata(directory + "/pending.jsonl");
    unsigned index = 0;
    for (bool warm : {false, true}) {
        for (float rate : {.5f, 1.f, 2.f}) {
            beginProbeEngine();
            gEngineReady = YES;
            if (warm) {
                auto first = playProbeSound(22050, 1, 997, .15, rate);
                for (unsigned i = 0; !gChannels[first].completed && i < 1500; ++i) renderBlock();
                check(gChannels[first].completed, @"cache warm-up did not finish");
            }
            const auto reusedBefore = gVoicesReused;
            // Exercise real asynchronous file decoding while keeping the public
            // loading-state controls deterministic, without slowing file I/O.
            ensureLoadQueue();
            dispatch_suspend(gLoadQueue);
            PyObject *args = Py_BuildValue("(s)", (directory + "/pending.wav").c_str());
            PyObject *value = checkedResult(audio_load(nullptr, args));
            Py_DECREF(args);
            const auto sound = PyLong_AsLongLong(value);
            Py_DECREF(value);
            args = Py_BuildValue("(L)", sound);
            PyObject *kwargs = Py_BuildValue("{s:d,s:d}", "pitch", (double)rate,
                                            "semitones", 12 * std::log2((double)rate));
            value = checkedResult(audio_play(nullptr, args, kwargs));
            Py_DECREF(args);
            Py_DECREF(kwargs);
            const auto handle = PyLong_AsLongLong(value);
            Py_DECREF(value);
            check(!gSounds[sound].loaded && !gChannels[handle].player,
                  @"playback was not queued during loading");
            args = Py_BuildValue("(Ld)", handle, .2);
            Py_DECREF(checkedResult(audio_channel_seek(nullptr, args)));
            Py_DECREF(args);
            const auto pendingOffset = gChannels[handle].positionOffset;
            args = Py_BuildValue("(L)", handle);
            Py_DECREF(checkedResult(audio_pause(nullptr, args)));
            Py_DECREF(args);
            args = Py_BuildValue("(Ldd)", handle, .75, .025);
            Py_DECREF(checkedResult(audio_fade(nullptr, args)));
            Py_DECREF(args);
            std::this_thread::sleep_for(std::chrono::milliseconds(40));
            {
                std::lock_guard<std::mutex> lock(gMutex);
                auto &pending = gChannels.at(handle);
                check(pending.paused && pending.fadeActive && pending.volume == 1.f,
                      @"fade advanced before decoding");
            }
            dispatch_resume(gLoadQueue);
            dispatch_sync(gLoadQueue, ^{});
            auto &channel = gChannels[handle];
            check(!channel.error && channelReady(&channel), channel.error);
            const bool playingWhilePaused = channel.mixed ? channel.mixed->playing.load() : channel.player.isPlaying;
            const auto pausedPosition = channelPosition(&channel);
            std::vector<float> pausedOutput;
            for (unsigned i = 0; i < 60; ++i) renderBlock(&pausedOutput);
            const bool finishedWhilePaused = channel.completed;
            {
                std::lock_guard<std::mutex> lock(gMutex);
                check(channel.fadeActive && channel.volume == 1.f, @"fade advanced while paused");
            }
            args = Py_BuildValue("(L)", handle);
            Py_DECREF(checkedResult(audio_resume(nullptr, args)));
            Py_DECREF(args);
            std::vector<float> resumedOutput;
            for (unsigned i = 0; i < 650; ++i) renderBlock(&resumedOutput);
            check(channel.volume == .75f, @"pending fade did not finish after resume");
            const std::string prefix = "pending-" + std::to_string(index++);
            writeSamples(directory, prefix + "-paused.f32", pausedOutput);
            writeSamples(directory, prefix + "-resumed.f32", resumedOutput);
            metadata << "{\"prefix\":\"" << prefix << "\",\"warm\":" << warm
                << ",\"rate\":" << rate << ",\"pending_offset\":" << pendingOffset
                << ",\"paused_position\":" << pausedPosition
                << ",\"playing_while_paused\":" << playingWhilePaused
                << ",\"finished_while_paused\":" << finishedWhilePaused
                << ",\"completed\":" << (bool)channel.completed
                << ",\"reused\":" << (gVoicesReused - reusedBefore) << "}\n";
            // The async decoder starts the real service timer. Use normal
            // shutdown so its callbacks cannot race this or the next engine.
            Py_DECREF(checkedResult(audio_close(nullptr, nullptr)));
            probeOutput = nil;
        }
    }
    Py_Finalize();
}

static void restoredPlaybackCases(const std::string &directory) {
    beginProbeEngine();
    auto idle = playProbeSound(22050, 1, 330, .04, 2);
    for (unsigned i = 0; !gChannels[idle].completed && i < 1500; ++i) renderBlock();
    check(gChannels[idle].completed && gPCMSources.size() == 1,
          @"recording cache warm-up did not finish");
    auto &pool = *gPCMSources.front().pool;
    check(pool.active.empty() && pool.idle.size() == 1 && pool.processors.size() == 1,
          @"processed voice was not returned to the pool");
    std::vector<long long> inactive;
    suspendChannelsForEngineStop(inactive);
    check(inactive.empty() && !pool.idle.front().buffer && !pool.processors.front()->left,
          @"an idle processor retained its source during recording");
    endProbeEngine();
    std::ofstream metadata(directory + "/restored.jsonl");
    unsigned index = 0;
    for (bool paused : {false, true}) {
        for (float rate : {.5f, 1.f, 2.f}) {
            beginProbeEngine();
            const auto handle = playProbeSound(22050, 1, 997, .4, rate);
            for (unsigned i = 0; i < 15; ++i) renderBlock();
            auto &channel = gChannels[handle];
            if (paused) pauseChannel(&channel);
            const auto position = channelPosition(&channel);
            // Match recorder setup's suspension and engine restart, then invoke
            // the same restoration function. No microphone permission is used.
            std::vector<long long> suspended;
            suspendChannelsForEngineStop(suspended);
            check(channel.mixed && suspended.empty(), @"recording replaced the PCM clock");
            [gEngine stop];
            check(restartAudioEngine() == nil, @"manual engine restart failed");
            check(restoreChannelsAfterEngineStop(suspended) == nil, @"playback restoration failed");
            check(!channel.error, channel.error);
            std::vector<float> pausedOutput;
            if (paused) {
                for (unsigned i = 0; i < 60; ++i) renderBlock(&pausedOutput);
                check(resumeChannel(&channel) == nil, @"restored channel resume failed");
            }
            std::vector<float> restoredOutput;
            for (unsigned i = 0; i < 650; ++i) renderBlock(&restoredOutput);
            check(channel.completed,
                  [NSString stringWithFormat:@"restored channel did not finish (rate=%g, paused=%d, position=%g, current=%g)",
                   rate, paused, position, channelPosition(&channel)]);
            const auto reusedBefore = gVoicesReused;
            auto next = playProbeSound(22050, 1, 997, .15, rate);
            std::vector<float> reusedOutput;
            for (unsigned i = 0; i < 650; ++i) renderBlock(&reusedOutput);
            check(gChannels[next].completed,
                  [NSString stringWithFormat:@"post-restoration reuse did not finish (rate=%g, paused=%d)", rate, paused]);
            const std::string prefix = "restored-" + std::to_string(index++);
            writeSamples(directory, prefix + "-paused.f32", pausedOutput);
            writeSamples(directory, prefix + "-restored.f32", restoredOutput);
            writeSamples(directory, prefix + "-reused.f32", reusedOutput);
            metadata << "{\"prefix\":\"" << prefix << "\",\"paused\":" << paused
                << ",\"rate\":" << rate << ",\"position\":" << position
                << ",\"reused\":" << (gVoicesReused - reusedBefore) << "}\n";
            endProbeEngine();
        }
    }
}

int main(int argc, char **argv) {
    if (argc < 2 || argc > 3) return 2;
    std::filesystem::create_directories(argv[1]);
    try {
        @autoreleasepool {
            if (argc == 3 && std::string(argv[2]) == "handoff") {
                handoffCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "retries") {
                retryCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "effects") {
                effectSwitchCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "continuity") {
                effectContinuityCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "presentation") {
                presentationCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "parameters") {
                parameterCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "priming") {
                primingCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "concurrent") {
                concurrentCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "pending") {
                pendingPlaybackCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "restart") {
                restartCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "pitch") {
                livePitchCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "automation") {
                automationCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "burst") {
                mixedBurstCases(argv[1]);
                return 0;
            }
            if (argc == 3 && std::string(argv[2]) == "restored") {
                restoredPlaybackCases(argv[1]);
                return 0;
            }
            const unsigned limit = argc == 3 ? (unsigned)std::stoul(argv[2]) : 768;
            std::ofstream metadata(std::string(argv[1]) + "/cases.jsonl");
            unsigned caseIndex = 0;
            for (double sr : {22050., 44100., 48000.}) {
                for (unsigned channels : {1U, 2U}) {
                    for (float firstRate : {.5f, .7937005f, 1.f, 2.f}) {
                        for (float nextRate : {.5f, .7937005f, 1.f, 2.f}) {
                            for (bool stopped : {false, true}) {
                                for (double frequency : {0., 1733.}) {
                                    for (bool fresh : {false, true}) {
                                        auto samples = transition(sr, channels, firstRate, nextRate, stopped, fresh, frequency);
                                        std::string name = std::to_string(caseIndex++) + ".f32";
                                        writeSamples(argv[1], name, samples);
                                        double peak = 0;
                                        for (float sample : samples) peak = std::max(peak, std::abs((double)sample));
                                        metadata << "{\"file\":\"" << name << "\",\"sample_rate\":" << sr
                                            << ",\"channels\":" << channels << ",\"old_rate\":" << firstRate
                                            << ",\"new_rate\":" << nextRate << ",\"stopped\":" << stopped
                                            << ",\"fresh\":" << fresh << ",\"reused\":" << probeLastReused << ",\"frequency\":" << frequency
                                            << ",\"peak\":" << peak << "}\n";
                                        metadata.flush();
                                        std::cout << caseIndex << " " << peak << std::endl;
                                        if (caseIndex >= limit) return 0;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    } catch (const std::exception &error) {
        std::cerr << error.what() << std::endl;
        return 1;
    }
    return 0;
}
