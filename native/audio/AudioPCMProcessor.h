#pragma once

#include <algorithm>
#include <atomic>
#include <array>
#include <cmath>
#include <list>
#include <memory>
#include <thread>
#include <vector>

// Only the control thread writes these values. The rendering thread submits
// the whole group at offset zero of the next Audio Unit render call.
struct PCMParameters {
    struct Value { AudioUnitParameterID id; float value; };
    std::array<Value, 3> values{};
    unsigned count = 0;

    void add(AudioUnitParameterID id, float value) { values[count++] = {id, value}; }

    bool apply(AudioUnit unit) const noexcept {
        if (!count) return true;
        AudioUnitParameterEvent events[3]{};
        for (unsigned i = 0; i < count; ++i) {
            events[i].scope = kAudioUnitScope_Global;
            events[i].parameter = values[i].id;
            events[i].eventType = kParameterEvent_Immediate;
            events[i].eventValues.immediate.value = values[i].value;
        }
        if (AudioUnitScheduleParameters(unit, events, count) == noErr) return true;
        // Some units only support setting a parameter at the buffer boundary.
        for (unsigned i = 0; i < count; ++i) {
            if (AudioUnitSetParameter(unit, values[i].id, kAudioUnitScope_Global, 0,
                                      values[i].value, 0) != noErr) return false;
        }
        return true;
    }
};

// Host the fixed-rate effects after the time units. Each effect owns its
// state across time-graph resets and insertions of other effects. These
// audio units are never attached to an AVAudioEngine.
struct PCMEffect {
    __strong AVAudioUnit *node = nil;
    AudioUnit unit = nullptr;
    __strong AVAudioPCMBuffer *scratch = nil;
    AudioBufferList *wet = nullptr;
    AudioBufferList *input = nullptr;
    AudioTimeStamp time{};
    uint32_t transition = 0;

    ~PCMEffect() {
        if (unit) AudioUnitUninitialize(unit);
    }

    // Built-in channel effects are fixed-rate stereo units. The input of
    // each unit is the processed signal produced by the previous stage.
    static OSStatus supply(void *context, AudioUnitRenderActionFlags *, const AudioTimeStamp *,
                           UInt32, UInt32 count, AudioBufferList *buffers) {
        const auto *input = static_cast<PCMEffect *>(context)->input;
        if (!input || buffers->mNumberBuffers != 2) return kAudio_ParamError;
        const auto bytes = count * sizeof(float);
        for (unsigned c = 0; c < 2; ++c) {
            const auto &src = input->mBuffers[c];
            auto &dst = buffers->mBuffers[c];
            if (src.mDataByteSize != bytes) return kAudio_ParamError;
            if (!dst.mData) dst = src;
            else {
                if (dst.mDataByteSize < bytes) return kAudio_ParamError;
                if (dst.mData != src.mData) memcpy(dst.mData, src.mData, bytes);
                dst.mDataByteSize = UInt32(bytes);
            }
        }
        return noErr;
    }

    NSString *prepare(AVAudioUnit *effect, AVAudioFormat *format,
                      uint32_t capacity, uint32_t fadeIn) {
        node = effect;
        unit = node.audioUnit;
        AURenderCallbackStruct callback = {supply, this};
        auto *stream = format.streamDescription;
        OSStatus error = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global, 0, &capacity, sizeof(capacity));
        for (auto scope : {kAudioUnitScope_Output, kAudioUnitScope_Input}) {
            if (!error) error = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                scope, 0, stream, sizeof(*stream));
        }
        if (!error) error = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input, 0, &callback, sizeof(callback));
        if (!error) error = AudioUnitInitialize(unit);
        if (error) return [NSString stringWithFormat:@"Cannot prepare channel effect (OSStatus %d).", int(error)];
        scratch = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:capacity];
        if (!scratch) return @"Cannot allocate channel effect buffers.";
        scratch.frameLength = capacity;
        wet = scratch.mutableAudioBufferList;
        time.mFlags = kAudioTimeStampSampleTimeValid;
        transition = fadeIn;
        return nil;
    }

    bool process(AudioBufferList *signal, uint32_t count) noexcept {
        input = signal;
        for (unsigned c = 0; c < 2; ++c) wet->mBuffers[c].mDataByteSize = count * sizeof(float);
        AudioUnitRenderActionFlags flags = 0;
        const auto status = AudioUnitRender(unit, &flags, &time, 0, count, wet);
        input = nullptr;
        if (status != noErr) return false;
        time.mSampleTime += count;
        return true;
    }

    void mix(AudioBufferList *signal, uint32_t count, uint32_t fadeLength) noexcept {
        const auto blend = std::min(count, transition);
        for (unsigned c = 0; c < 2; ++c) {
            auto *dst = static_cast<float *>(signal->mBuffers[c].mData);
            const auto *src = static_cast<float *>(wet->mBuffers[c].mData);
            for (unsigned i = 0; i < blend; ++i) {
                float t = 1.f - float(transition - i - 1) / fadeLength;
                dst[i] += (src[i] - dst[i]) * t * t * (3.f - 2.f * t);
            }
            std::copy_n(src + blend, count - blend, dst + blend);
        }
        transition -= blend;
    }

    bool render(AudioBufferList *signal, uint32_t count, uint32_t fadeLength, PCMEffect *old) noexcept {
        if (!process(signal, count)) return false;
        if (old) {
            // Both units process the same input. Continue any unfinished
            // fade on the old unit before blending in the new preset.
            if (!old->process(signal, count)) return false;
            const auto overlap = std::min(count, transition);
            old->mix(signal, overlap, fadeLength);
            fadeLength = transition = overlap;
        }
        mix(signal, count, fadeLength);
        return true;
    }
};

// An engine's connections and bypass settings are fixed while it is in use.
// Only the render thread touches its sample data and live parameters.
struct PCMTimeStage {
    enum class Mode { neutral, resample, stretch };
    Mode mode = Mode::neutral;
    double idleSince = 0;
    AudioUnit activeUnit = nullptr;
    static constexpr uint32_t blockSize = 2048;
    __strong AVAudioEngine *engine = nil;
    __strong AVAudioSourceNode *source = nil;
    __strong AVAudioUnitVarispeed *speed = nil;
    __strong AVAudioUnitTimePitch *pitch = nil;
    __strong AVAudioEngineManualRenderingBlock renderBlock = nil;
    __strong AVAudioPCMBuffer *scratch = nil;
    AudioBufferList *output = nullptr;
    const float *left = nullptr, *right = nullptr;
    uint32_t frames = 0;
    bool loop = false;
    uint32_t inputFrame = 0;
    uint32_t dryFrame = 0;
    uint32_t transition = 0;
    const double sampleRate;
    const uint32_t transitionLength;
    uint32_t latency = 0;
    uint32_t primedFrames = 0;
    std::atomic<bool> prime{true};
    enum class Blend { none, original, processed };
    Blend blend = Blend::none;
    std::vector<float> previous;

    float rate = 1, semitones = 0;
    bool failed = false;

    bool setPitch(float speedRatio, float shift) noexcept {
        PCMParameters changes;
        if (mode == Mode::resample) {
            if (rate != speedRatio) changes.add(kVarispeedParam_PlaybackRate, speedRatio);
        } else if (mode == Mode::stretch) {
            if (rate != speedRatio) changes.add(kNewTimePitchParam_Rate, speedRatio);
            if (semitones != shift) changes.add(kNewTimePitchParam_Pitch, shift * 100.f);
        }
        if (!changes.apply(activeUnit)) return false;
        rate = speedRatio;
        semitones = shift;
        return true;
    }

    explicit PCMTimeStage(double hz)
        : sampleRate(hz),
          transitionLength(uint32_t(std::clamp(std::round(hz * .005), 1., double(blockSize)))),
          previous(2 * transitionLength) {}

    ~PCMTimeStage() { [engine stop]; }

    bool readPCM(AudioBufferList *buffers, uint32_t count) noexcept {
        auto *l = static_cast<float *>(buffers->mBuffers[0].mData);
        auto *r = static_cast<float *>(buffers->mBuffers[1].mData);
        uint32_t written = 0;
        while (written < count && inputFrame < frames) {
            auto n = std::min(count - written, frames - inputFrame);
            std::copy_n(left + inputFrame, n, l + written);
            std::copy_n(right + inputFrame, n, r + written);
            written += n;
            inputFrame += n;
            if (loop && inputFrame == frames) inputFrame = 0;
        }
        std::fill_n(l + written, count - written, 0.f);
        std::fill_n(r + written, count - written, 0.f);
        return written != 0;
    }

    bool allocate(AVAudioFormat *format) {
        scratch = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:blockSize];
        if (!scratch) return false;
        scratch.frameLength = blockSize;
        output = scratch.mutableAudioBufferList;
        return true;
    }

    void attach(AVAudioFormat *format) {
        engine = [AVAudioEngine new];
        PCMTimeStage *input = this;
        source = [[AVAudioSourceNode alloc] initWithFormat:format renderBlock:
            ^OSStatus(BOOL *silence, const AudioTimeStamp *, AVAudioFrameCount count, AudioBufferList *buffers) {
                *silence = !input->readPCM(buffers, count);
                return noErr;
            }];
        [engine attachNode:source];
    }

    NSString *start(AVAudioFormat *format) {
        [engine connect:engine.mainMixerNode to:engine.outputNode format:format];
        NSError *error = nil;
        if (![engine enableManualRenderingMode:AVAudioEngineManualRenderingModeRealtime format:format
                             maximumFrameCount:blockSize error:&error] || ![engine startAndReturnError:&error])
            return error.localizedDescription ?: @"Cannot prepare channel processing.";
        renderBlock = engine.manualRenderingBlock;
        if (!renderBlock) return @"Cannot prepare real-time audio rendering.";
        return nil;
    }

    void prepare(Mode route, float speedRatio, float shift) {
        mode = route;
        activeUnit = route == Mode::neutral ? nullptr : route == Mode::resample ? speed.audioUnit : pitch.audioUnit;
        rate = speedRatio;
        semitones = shift;
        primedFrames = 0;
        prime = true;
        failed = false;
        blend = Blend::none;
        latency = activeUnit ? uint32_t(std::llround((speed.latency + pitch.latency) * sampleRate)) : 0;
    }

    bool pull(uint32_t count) noexcept {
        for (unsigned channel = 0; channel < 2; ++channel)
            output->mBuffers[channel].mDataByteSize = count * sizeof(float);
        // An effect-only voice needs no time-stretching engine or preroll.
        if (mode == Mode::neutral) {
            readPCM(output, count);
            return true;
        }
        OSStatus error = noErr;
        auto status = renderBlock(count, output, &error);
        if (status == AVAudioEngineManualRenderingStatusSuccess &&
            output->mNumberBuffers == 2 &&
            output->mBuffers[0].mDataByteSize == count * sizeof(float) &&
            output->mBuffers[1].mDataByteSize == count * sizeof(float)) return true;
        if (status != AVAudioEngineManualRenderingStatusCannotDoInCurrentContext)
            failed = true;
        return false;
    }

    // A route change consumes the old stage one last time, before effects.
    // Both stages start at the same source frame and share one public cursor.
    void transitionFrom(PCMTimeStage &old) noexcept {
        if (old.prime) {
            // A retried preroll hasn't consumed any of its overlap yet.
            blend = old.blend;
            if (blend == Blend::processed) previous.swap(old.previous);
            return;
        }
        if (old.renderNext(transitionLength)) {
            for (unsigned c = 0; c < 2; ++c)
                std::copy_n(static_cast<float *>(old.output->mBuffers[c].mData), transitionLength,
                            previous.data() + c * transitionLength);
            blend = Blend::processed;
        }
    }

    bool render(uint32_t index, uint32_t count) noexcept {
        if (prime) {
            // Read ahead from the exact handoff frame and discard processor
            // latency, without advancing the public playback position.
            if (!primedFrames) {
                inputFrame = dryFrame = index;
                transition = blend == Blend::none ? transitionLength : 0;
            }
            // Successful pulls already advanced the unit and its input.
            while (primedFrames < latency) {
                const auto chunk = std::min(latency - primedFrames, blockSize);
                if (!pull(chunk)) return false;
                primedFrames += chunk;
            }
            prime = false;
        }
        return renderNext(count);
    }

    // A second change during a fade must continue from the mixed waveform.
    bool renderNext(uint32_t count) noexcept {
        if (!pull(count)) return false;
        auto *l = static_cast<float *>(output->mBuffers[0].mData);
        auto *r = static_cast<float *>(output->mBuffers[1].mData);
        for (uint32_t i = 0; i < count && transition < transitionLength && dryFrame < frames; ++i) {
            const float a = blend == Blend::processed ? previous[transition] : left[dryFrame];
            const float b = blend == Blend::processed ? previous[transitionLength + transition] : right[dryFrame];
            const float t = float(++transition) / transitionLength;
            const float wet = t * t * (3.f - 2.f * t);
            l[i] = a + (l[i] - a) * wet;
            r[i] = b + (r[i] - b) * wet;
            ++dryFrame;
            if (loop && dryFrame == frames) dryFrame = 0;
        }
        return true;
    }
};

struct PCMProcessor {
    static constexpr uint32_t blockSize = PCMTimeStage::blockSize;
    enum EffectIndex : unsigned { reverb, delay, distortion, eq, effectCount };
    struct Effect {
        std::shared_ptr<PCMEffect> stage;
        PCMParameters parameters;
        bool enabled = true;
        uint64_t revision = 0;
    };
    struct State {
        std::shared_ptr<PCMTimeStage> time;
        float rate = 1, semitones = 0;
        std::array<Effect, effectCount> effects;
    };

    // Producers serialize under gMutex. The callback owns the current and
    // previous slots so both graphs survive a transition. A third slot is
    // being written, and a fourth exchanges hands atomically. The callback
    // never copies or releases a shared_ptr, allocates or waits for a writer.
    State target;
    std::array<State, 4> states;
    static constexpr unsigned pending = 4;
    unsigned writer = 0, reader = 1, previous = 2;
    std::atomic<unsigned> published{3};
    std::atomic<unsigned> retired{0};
    bool switching = false;
    using Cache = std::list<std::shared_ptr<PCMTimeStage>>;
    Cache &idle;
    std::atomic<bool> failed{false};
    std::atomic<bool> seeking{false}, rendering{false};
    double fraction = 0;
    bool afterSeek = false;

    explicit PCMProcessor(Cache &cache) : idle(cache) {}

    // Only the control thread changes ownership. A sole reference here
    // means the stage has left both renderer slots and the pending settings.
    void retire(std::shared_ptr<PCMTimeStage> time) {
        if (!time || time.use_count() != 1 || !time->engine || time->failed) return;
        time->left = time->right = nullptr;
        time->frames = 0;
        time->idleSince = CACurrentMediaTime();
        idle.push_front(std::move(time));
    }

    // The renderer returns finished slots even if no further edit arrives.
    // A writer also collects its exchanged slot before reusing the index.
    void collect(unsigned slots = 0) {
        if (retired.load()) slots |= retired.exchange(0);
        for (unsigned i = 0; slots; ++i, slots >>= 1) {
            if (!(slots & 1)) continue;
            retire(std::move(states[i].time));
            states[i] = {};
        }
    }

    void publish() {
        states[writer] = target;
        writer = published.exchange(writer | pending) & ~pending;
        collect(1u << writer);
    }

    void setEffect(EffectIndex index, const PCMParameters &values, bool enabled = true) {
        auto &effect = target.effects[index];
        effect.enabled = enabled;
        if (enabled) effect.parameters = values;
        ++effect.revision;
        publish();
    }

    // Called after all readers have left the pool. Effects stay with this
    // playback and are never cached with a time stage.
    void recycle() {
        target.time.reset();
        for (auto &state : states) retire(std::move(state.time));
    }

    // Explicit seeking is discontinuous and must clear retained filter state.
    // Parameter changes and graph publication never acquire this guard.
    struct Seek {
        PCMProcessor &processor;
        explicit Seek(PCMProcessor &p) : processor(p) {
            processor.seeking = true;
            while (processor.rendering.load()) std::this_thread::yield();
        }
        ~Seek() { processor.seeking = false; }
    };

    void reset() {
        afterSeek = true;
        fraction = 0;
        auto &time = *target.time;
        // A seek can overtake a pending rate command. Prime from the
        // requested settings and their new latency, even in the same mode.
        if (time.mode == PCMTimeStage::Mode::resample) time.speed.rate = target.rate;
        if (time.mode == PCMTimeStage::Mode::stretch) {
            time.pitch.rate = target.rate;
            time.pitch.pitch = target.semitones * 100.f;
        }
        if (!time.prime || time.primedFrames) [time.engine reset];
        time.prepare(time.mode, target.rate, target.semitones);
        for (auto &effect : target.effects) {
            if (!effect.stage) continue;
            AudioUnitReset(effect.stage->unit, kAudioUnitScope_Global, 0);
            effect.stage->transition = 0;
        }
    }

    bool begin() noexcept {
        if (!(published.load() & pending)) return true;
        // A new edit overtook a retry. The time stage already holds its
        // overlap, but the last audible effects are still in the older slot.
        if (switching) states[reader].effects.swap(states[previous].effects);
        unsigned next = published.exchange(previous) & ~pending;
        previous = reader;
        reader = next;
        switching = true;
        const auto &current = states[reader];
        const auto &old = states[previous];
        if (old.time && old.time != current.time) {
            if (afterSeek) current.time->blend = PCMTimeStage::Blend::none;
            else current.time->transitionFrom(*old.time);
        }
        return current.time->setPitch(current.rate, current.semitones);
    }

    float rate() const noexcept { return states[reader].rate; }

    AudioBufferList *render(uint32_t index, uint32_t count) noexcept {
        const auto &current = states[reader];
        auto &time = *current.time;
        if (!time.render(index, count)) {
            if (time.failed) failed = true;
            return nullptr;
        }
        for (unsigned i = 0; i < effectCount; ++i) {
            const auto &fx = current.effects[i];
            if (!fx.stage || !fx.enabled) continue;
            PCMEffect *old = nullptr;
            if (switching) {
                // A retry may supersede settings on a still-audible unit.
                // Submit them only when the time stage has produced samples.
                const auto &prior = states[previous].effects[i];
                const bool changed = fx.revision != prior.revision || fx.stage != prior.stage;
                if (changed && !fx.parameters.apply(fx.stage->unit)) {
                    failed = true;
                    return nullptr;
                }
                if (afterSeek && states[previous].time) fx.stage->transition = 0;
                if (fx.stage->transition && prior.enabled && prior.stage != fx.stage) old = prior.stage.get();
            }
            if (!fx.stage->render(time.output, count, time.transitionLength, old)) {
                failed = true;
                return nullptr;
            }
        }
        // Later chunks in this callback use the same settings.
        if (switching) retired.fetch_or(1u << previous);
        switching = false;
        afterSeek = false;
        return time.output;
    }
};
