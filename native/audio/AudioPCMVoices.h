#pragma once

#include <list>
#include <memory>
#include "AudioPCMProcessor.h"

// One source node per sample rate. The control side holds gMutex and owns all
// allocations and ARC references. The audio thread only reads published voices,
// advances their cursors and mixes into the buffers supplied by the engine.
struct PCMVoicePool;
struct PCMVoice {
    PCMVoicePool *pool;
    std::list<PCMVoice>::iterator entry;
    std::atomic<PCMVoice *> next{nullptr};
    __strong AVAudioPCMBuffer *buffer = nil;
    const float *left, *right;
    uint32_t frames;
    bool looping;
    double retiredAt = 0;

    struct Gains { float left, right; };
    std::atomic<Gains> pan;
    std::atomic<bool> playing{false};
    // The upper bits distinguish a seek from the render that was in flight
    // when it happened. A cursor equal to frames signals natural completion.
    static constexpr uint64_t stopped = uint64_t(1) << 63;
    std::atomic<uint64_t> cursor{0};
    std::atomic<uint64_t> endFrame{0};
    std::unique_ptr<PCMProcessor> processing;
    std::atomic<PCMProcessor *> publishedProcessor{nullptr};

    // Only the latest envelope is relevant at the next block boundary. The
    // producer and consumer each own a slot and exchange with a third slot.
    struct Ramp { float from, to; uint64_t length, serial; };
    Ramp ramps[3]{};
    static constexpr unsigned pending = 4;
    unsigned writer = 0, reader = 1;
    std::atomic<unsigned> published{2};
    uint64_t submitted = 0;
    std::atomic<uint64_t> rendered{0};
    std::atomic<float> level{0};
    std::atomic<uint64_t> elapsed{0};

    void setPan(float value) {
        if (left == right) {
            float angle = (value + 1) * float(M_PI_4);
            pan.store({cosf(angle), sinf(angle)});
        } else {
            pan.store({std::min(1.f, 1 - value), std::min(1.f, 1 + value)});
        }
    }

    void setRamp(float from, float target, uint64_t length) {
        ramps[writer] = {from, target, length, ++submitted};
        writer = published.exchange(writer | pending) & ~pending;
    }

    void prepare(AVAudioPCMBuffer *pcm, bool loop, float volume, float balance) {
        buffer = pcm;
        auto samples = pcm.floatChannelData;
        left = samples[0];
        right = pcm.format.channelCount == 1 ? left : samples[1];
        frames = pcm.frameLength;
        looping = loop;
        playing = false;
        cursor = 0;
        level = volume;
        elapsed = 0;
        setPan(balance);
        setRamp(volume, volume, 0);
    }

    void seek(uint32_t frame) {
        uint64_t version = ((cursor.load() >> 32) + 1) & 0x7fffffff;
        uint64_t position = (version << 32) | frame;
        if (processing) {
            PCMProcessor::Seek guard(*processing);
            processing->reset();
            cursor = position;
        } else {
            cursor = position;
        }
    }

    bool finished() const {
        auto position = cursor.load();
        return (position & stopped) || uint32_t(position) == frames;
    }

    bool mix(float *outL, float *outR, uint32_t count, float master, uint64_t firstFrame) noexcept {
        if (!playing.load()) return false;
        auto *processor = publishedProcessor.load();
        if (processor) {
            processor->rendering = true;
            if (processor->seeking.load()) {
                processor->rendering = false;
                return false;
            }
        }
        uint64_t initial = cursor.load();
        uint32_t index = uint32_t(initial);
        if ((initial & stopped) || index == frames) {
            if (processor) processor->rendering = false;
            return false;
        }
        uint64_t offset = elapsed.load();
        if (published.load() & pending) {
            reader = published.exchange(reader) & ~pending;
            offset = 0;
        }
        const Ramp ramp = ramps[reader];
        const Gains gains = pan.load();
        float gain = ramp.to;
        const float step = ramp.length ? (ramp.to - ramp.from) / ramp.length : 0.f;
        const bool stopAtEnd = ramp.length && ramp.to < .001f;
        if (stopAtEnd) count = uint32_t(std::min<uint64_t>(count, ramp.length - offset));
        uint32_t start = 0;
        auto mixSample = [&](float l, float r) {
            if (offset < ramp.length) {
                ++offset;
                gain = offset == ramp.length ? ramp.to : ramp.from + step * offset;
            }
            const float scale = gain * master;
            outL[start] += l * scale * gains.left;
            outR[start] += r * scale * gains.right;
            ++start;
        };
        if (processor) {
            if (!processor->begin()) processor->failed = true;
            const auto rate = processor->rate();
            while (!processor->failed && start < count && index < frames) {
                auto n = std::min(count - start, PCMProcessor::blockSize);
                auto *output = processor->render(index, n);
                if (!output) break;
                auto *l = static_cast<const float *>(output->mBuffers[0].mData);
                auto *r = static_cast<const float *>(output->mBuffers[1].mData);
                if (!looping) {
                    const double remaining = (double(frames - index) - processor->fraction) / rate;
                    n = uint32_t(std::min(double(n), std::ceil(remaining)));
                }
                for (uint32_t i = 0; i < n; ++i) mixSample(l[i], r[i]);
                const double advance = processor->fraction + double(n) * rate;
                processor->fraction = advance - uint64_t(advance);
                const uint64_t next = uint64_t(index) + uint64_t(advance);
                index = next < frames ? uint32_t(next) : looping ? uint32_t(next % frames) : frames;
            }
        } else {
            while (start < count && index < frames) {
                auto block = std::min(count - start, frames - index);
                for (uint32_t i = 0; i < block; ++i)
                    mixSample(left[index + i], right[index + i]);
                index += block;
                if (looping && index == frames) index = 0;
            }
        }
        // Keep a newly accepted ramp at offset zero across a retry. Its
        // gain and serial become visible only after mixing actual samples.
        if (start) level = gain;
        elapsed = offset;
        if (start) rendered = ramp.serial;
        uint64_t result = (initial & ~uint64_t(UINT32_MAX)) | index;
        if (index == frames) endFrame = firstFrame + start;
        if (stopAtEnd && offset == ramp.length) result |= stopped;
        cursor.compare_exchange_strong(initial, result);
        if (processor) processor->rendering = false;
        return start != 0;
    }
};

static_assert(std::atomic<PCMVoice::Gains>::is_always_lock_free);
static_assert(std::atomic<PCMVoice *>::is_always_lock_free);
static_assert(std::atomic<uint64_t>::is_always_lock_free);
static_assert(std::atomic<float>::is_always_lock_free);

struct PCMVoicePool {
    const double rate;
    std::atomic<float> master;
    PCMProcessor::Cache processors;
    std::list<PCMVoice> active, retired, idle;
    std::atomic<PCMVoice *> head{nullptr};
    std::atomic<unsigned> readers{0};
    // The source clock includes silent blocks while the converter drains.
    uint64_t nextFrame = 0;
    std::atomic<uint64_t> renderedThrough{0};

    PCMVoicePool(double sampleRate, float volume) : rate(sampleRate), master(volume) {}

    // Unlinking publishes the new list before checking readers. A callback
    // that could still see the old links keeps the entire retired list alive.
    // Use sequential consistency for both the links and the reader count.
    void reclaim() {
        if (retired.empty() || readers.load() != 0) return;
        for (auto &voice : retired) {
            voice.publishedProcessor = nullptr;
            auto processor = std::move(voice.processing);
            if (processor && !processor->failed) processor->recycle();
            voice.buffer = nil;
        }
        idle.splice(idle.begin(), retired);
    }

    PCMVoice *acquire(AVAudioPCMBuffer *buffer, bool looping, float volume, float pan) {
        if (idle.empty()) active.emplace_front();
        else active.splice(active.begin(), idle, idle.begin());
        auto &voice = active.front();
        voice.pool = this;
        voice.entry = active.begin();
        voice.prepare(buffer, looping, volume, pan);
        voice.next = head.load();
        head = &voice;
        return &voice;
    }

    void release(PCMVoice *voice) {
        voice->playing = false;
        auto item = voice->entry;
        if (item == active.begin()) head = voice->next.load();
        else std::prev(item)->next = voice->next.load();
        voice->retiredAt = CACurrentMediaTime();
        retired.splice(retired.begin(), active, item);
        reclaim();
    }

    bool mix(float *left, float *right, uint32_t count, bool realtime = false) noexcept {
        readers.fetch_add(1);
        bool audible = false;
        float volume = master.load();
        for (auto *voice = head.load(); voice; voice = voice->next.load())
            audible |= voice->mix(left, right, count, volume, nextFrame);
        // On device the current block is still on its way to the output.
        // Manual rendering consumes the entire block before returning.
        renderedThrough = realtime ? nextFrame : nextFrame + count;
        nextFrame += count;
        readers.fetch_sub(1);
        return audible;
    }
};
