// Native replacement for the FMOD 3.75 EE library linked into the game.
// The game only uses 41 API calls. Sound data (FSB3 banks, PS2 ADPCM) is read straight from the disc
// archives through mmap, decoded per voice and mixed in a CoreAudio render callback.
#include "guest.h"
#include "fmod_native.h"
#include "settings.h"
#include <atomic>
#include <AudioToolbox/AudioToolbox.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <fcntl.h>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace
{
constexpr double kRate = 48000.0;
constexpr int kVoices = 48;
constexpr uint32_t kLoopOff = 1, kLoopNormal = 2, kLoopBidi = 4, k2D = 0x2000, kHw3D = 0x1000, kHw2D = 0x80000;
constexpr uint32_t kLoopMask = kLoopOff | kLoopNormal | kLoopBidi, kDimMask = k2D | kHw3D | kHw2D;

std::atomic<float> gVolume{1.0f}; // settings window
std::atomic<bool> gMuted{false};

const bool gLog = std::getenv("AVATAR_SNDLOG") != nullptr;
std::string gRoot = "gamedata";

struct Mapped { const uint8_t *p = nullptr; size_t n = 0; };
std::map<std::string, Mapped> gFiles;

Mapped mapFile(std::string name)
{
    for (char &ch : name) ch = ch == '\\' ? '/' : static_cast<char>(std::toupper(ch));
    if (auto k = name.find(':'); k != std::string::npos) name.erase(0, k + 1);
    if (auto k = name.find(';'); k != std::string::npos) name.erase(k);
    while (!name.empty() && name[0] == '/') name.erase(0, 1);
    if (auto it = gFiles.find(name); it != gFiles.end()) return it->second;
    Mapped m;
    const int fd = open((gRoot + "/" + name).c_str(), O_RDONLY);
    struct stat st{};
    if (fd >= 0 && fstat(fd, &st) == 0)
    {
        void *p = mmap(nullptr, st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
        if (p != MAP_FAILED) m = {static_cast<const uint8_t *>(p), static_cast<size_t>(st.st_size)};
    }
    if (fd >= 0) close(fd);
    if (!m.p) std::fprintf(stderr, "[snd] cannot open %s/%s\n", gRoot.c_str(), name.c_str());
    return gFiles[name] = m;
}

struct Sample
{
    const uint8_t *data = nullptr;
    uint32_t bytes = 0, length = 0, loopStart = 0, loopEnd = 0, mode = 0;
    int freq = 24000, vol = 255, pan = 128;
};

bool parseFsb(const uint8_t *b, size_t n, std::vector<Sample> &out)
{
    auto u32 = [b](size_t o) { uint32_t v; std::memcpy(&v, b + o, 4); return v; };
    auto u16 = [b](size_t o) { uint16_t v; std::memcpy(&v, b + o, 2); return v; };
    if (n < 24 || std::memcmp(b, "FSB3", 4)) return false;
    const uint32_t count = u32(4), hdr = u32(8), flags = u32(20);
    size_t o = 24, d = 24 + hdr;
    Sample s;
    for (uint32_t i = 0; i < count; ++i)
    {
        if (i == 0 || !(flags & 2))
        {
            if (o + 64 > n) return false;
            s.length = u32(o + 32); s.bytes = u32(o + 36); s.loopStart = u32(o + 40); s.loopEnd = u32(o + 44);
            s.mode = u32(o + 48); s.freq = static_cast<int>(u32(o + 52)); s.vol = u16(o + 56); s.pan = static_cast<int16_t>(u16(o + 58));
            o += u16(o);
        }
        else
        {
            s.length = u32(o); s.bytes = u32(o + 4); s.loopStart = 0; s.loopEnd = s.length ? s.length - 1 : 0;
            o += 8;
        }
        s.data = b + d;
        d += s.bytes;
        if (d > n) return false;
        out.push_back(s);
    }
    return true;
}

struct Vec { float x = 0, y = 0, z = 0; };
struct Voice
{
    bool active = false, paused = false, reserved = false, loop = false, is3d = false;
    uint32_t gen = 0;
    Sample s;
    const void *owner = nullptr; // bank or stream that owns the data
    uint32_t block = 0;          // next ADPCM block to decode
    int16_t pcm[28]{};
    int have = 0, at = 0;
    int h1 = 0, h2 = 0;
    float ring[4]{};
    double frac = 0;
    uint32_t played = 0; // source samples consumed in the current pass
    int freq = 24000;
    float vol = 1, pan = 0.5f;
    float gl = 0, gr = 0; // smoothed gains
    Vec pos, vel;
    float minD = 1, maxD = 1e6f;
};

struct Bank { std::vector<Sample> s; };
struct Stream { std::vector<Sample> s; uint32_t sub = 0, mode = kLoopOff; int voice = -1; uint32_t voiceGen = 0; };

std::mutex gM;
std::array<Voice, kVoices> gV;
std::map<uint32_t, std::unique_ptr<Bank>> gBanks;
std::map<uint32_t, std::unique_ptr<Stream>> gStreams;
std::map<uint32_t, Sample *> gSamples; // guest handle -> sample
std::map<const Sample *, uint32_t> gSampleHandle;
std::map<const Sample *, const Bank *> gSampleBank;
uint32_t gNext = 0x0f000010;
int gErr = 0;
bool gInit = false;
Vec gEar, gFwd{0, 0, 1}, gTop{0, 1, 0};
AudioUnit gUnit = nullptr;

// Interleaved stereo queue for movie audio (already at 48 kHz).
std::vector<float> gPcm;
size_t gPcmHead = 0;

void decodeBlock(Voice &v)
{
    static const int f0[5] = {0, 60, 115, 98, 122}, f1[5] = {0, 0, -52, -55, -60};
    const uint8_t *p = v.s.data + v.block * 16;
    const int shift = p[0] & 15, filt = std::min(p[0] >> 4, 4);
    for (int i = 0; i < 28; ++i)
    {
        const int nib = (p[2 + i / 2] >> ((i & 1) * 4)) & 15;
        int x = static_cast<int16_t>(nib << 12) >> shift;
        x += (v.h1 * f0[filt] + v.h2 * f1[filt] + 32) >> 6;
        x = std::clamp(x, -32768, 32767);
        v.h2 = v.h1;
        v.h1 = x;
        v.pcm[i] = static_cast<int16_t>(x);
    }
    ++v.block;
    v.have = 28;
    v.at = 0;
}

bool nextSample(Voice &v, float &out)
{
    const uint32_t end = v.loop ? std::min(v.s.loopEnd + 1, v.s.length) : v.s.length;
    if (v.played >= end || (v.at >= v.have && (v.block + 1) * 16 > v.s.bytes))
    {
        if (!v.loop || !v.s.bytes) return false;
        v.block = v.s.loopStart / 28;
        v.played = v.block * 28;
        v.have = v.at = 0;
    }
    if (v.at >= v.have)
    {
        if ((v.block + 1) * 16 > v.s.bytes) return false;
        decodeBlock(v);
    }
    out = v.pcm[v.at++] / 32768.0f;
    ++v.played;
    return true;
}

void startVoice(Voice &v, const Sample &s, uint32_t mode, bool paused, const void *owner)
{
    const uint32_t gen = v.gen + 1;
    const bool res = v.reserved;
    v = Voice{};
    v.gen = gen & 0xffff;
    v.reserved = res;
    v.s = s;
    v.owner = owner;
    v.freq = s.freq;
    v.vol = s.vol / 255.0f;
    v.pan = s.pan / 255.0f;
    v.loop = (mode & (kLoopNormal | kLoopBidi)) != 0;
    v.is3d = !(mode & (k2D | kHw2D));
    v.paused = paused;
    v.active = true;
}

void gains(const Voice &v, float &l, float &r)
{
    float vol = v.vol, pan = v.pan;
    if (v.is3d)
    {
        const Vec d{v.pos.x - gEar.x, v.pos.y - gEar.y, v.pos.z - gEar.z};
        const float dist = std::sqrt(d.x * d.x + d.y * d.y + d.z * d.z);
        if (dist > v.minD) vol *= v.minD / std::min(dist, v.maxD);
        // FMOD uses a left-handed system: right = top x forward.
        const Vec rt{gTop.y * gFwd.z - gTop.z * gFwd.y, gTop.z * gFwd.x - gTop.x * gFwd.z, gTop.x * gFwd.y - gTop.y * gFwd.x};
        const float side = dist > 1e-4f ? (d.x * rt.x + d.y * rt.y + d.z * rt.z) / dist : 0.0f;
        pan = 0.5f + 0.5f * std::clamp(side, -1.0f, 1.0f) * 0.8f;
    }
    pan = std::clamp(pan, 0.0f, 1.0f);
    l = vol * std::cos(pan * float(M_PI_2));
    r = vol * std::sin(pan * float(M_PI_2));
}

void mix(float *out, UInt32 n)
{
    std::memset(out, 0, n * 8);
    if (g_hostPaused.load(std::memory_order_relaxed)) return; // the sound waits with the game
    std::lock_guard lock(gM);
    for (Voice &v : gV)
    {
        if (!v.active || v.paused) continue;
        float tl, tr;
        gains(v, tl, tr);
        const float dl = (tl - v.gl) / n, dr = (tr - v.gr) / n; // ramp to avoid clicks
        const double step = v.freq / kRate;
        for (UInt32 i = 0; i < n; ++i)
        {
            while (v.frac >= 1.0)
            {
                float x;
                if (!nextSample(v, x)) { v.active = false; break; }
                v.ring[0] = v.ring[1]; v.ring[1] = v.ring[2]; v.ring[2] = v.ring[3]; v.ring[3] = x;
                v.frac -= 1.0;
            }
            if (!v.active) break;
            const float t = static_cast<float>(v.frac), a = v.ring[0], b = v.ring[1], c = v.ring[2], d = v.ring[3];
            const float y = b + 0.5f * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)));
            v.gl += dl; v.gr += dr;
            out[i * 2] += y * v.gl;
            out[i * 2 + 1] += y * v.gr;
            v.frac += step;
        }
    }
    const size_t avail = (gPcm.size() - gPcmHead) / 2, take = std::min<size_t>(avail, n);
    for (size_t i = 0; i < take * 2; ++i) out[i] += gPcm[gPcmHead + i];
    gPcmHead += take * 2;
    if (gPcmHead == gPcm.size()) { gPcm.clear(); gPcmHead = 0; }
    for (UInt32 i = 0; i < n * 2; ++i) out[i] = std::clamp(out[i], -1.0f, 1.0f);
    static float volume = 1.0f; // follows the setting smoothly
    const float target = gMuted.load(std::memory_order_relaxed) ? 0.0f : gVolume.load(std::memory_order_relaxed), dv = (target - volume) / n;
    for (UInt32 i = 0; i < n; ++i)
    {
        volume += dv;
        out[i * 2] *= volume;
        out[i * 2 + 1] *= volume;
    }
    volume = target;
    // Tests: AVATAR_PCM=file records the mix (48 kHz stereo float), AVATAR_HIDDEN mutes the speakers.
    static FILE *const record = std::getenv("AVATAR_PCM") ? std::fopen(std::getenv("AVATAR_PCM"), "wb") : nullptr;
    static const bool mute = std::getenv("AVATAR_HIDDEN") != nullptr;
    if (record) std::fwrite(out, 8, n, record);
    if (mute) std::memset(out, 0, n * 8);
}

OSStatus render(void *, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32 n, AudioBufferList *io)
{
    // With AVATAR_SPEED=N (tests) N times as much sound passes in the same time; only the last part is heard.
    static const int speed = std::getenv("AVATAR_SPEED") ? std::max(1, std::atoi(std::getenv("AVATAR_SPEED"))) : 1;
    for (int i = 0; i < speed; ++i) mix(static_cast<float *>(io->mBuffers[0].mData), n);
    return noErr;
}

bool startDevice()
{
    if (gUnit) return true;
    AudioComponentDescription d{kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(nullptr, &d);
    if (!comp || AudioComponentInstanceNew(comp, &gUnit)) return false;
    AudioStreamBasicDescription f{};
    f.mSampleRate = kRate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = f.mBytesPerFrame = 8;
    f.mFramesPerPacket = 1;
    f.mChannelsPerFrame = 2;
    f.mBitsPerChannel = 32;
    AudioUnitSetProperty(gUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f);
    AURenderCallbackStruct cb{render, nullptr};
    AudioUnitSetProperty(gUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb);
    return AudioUnitInitialize(gUnit) == noErr && AudioOutputUnitStart(gUnit) == noErr;
}

int voiceId(int i) { return static_cast<int>((gV[i].gen << 8) | i); }
Voice *voiceOf(int id)
{
    if (id < 0) return nullptr;
    const int i = id & 0xff;
    return i < kVoices && gV[i].active && gV[i].gen == static_cast<uint32_t>(id >> 8) ? &gV[i] : nullptr;
}
int freeVoice()
{
    for (int i = 1; i < kVoices; ++i)
        if (!gV[i].active) return i;
    return -1;
}
void fail(R5900Context *c, int err, int32_t v = 0) { gErr = err; retI(c, v); }
Stream *streamOf(uint32_t h) { auto it = gStreams.find(h); return it == gStreams.end() ? nullptr : it->second.get(); }
std::string guestStr(uint8_t *ram, uint32_t a) { return reinterpret_cast<const char *>(gp(ram, a)); }
Mapped slice(const std::string &name, uint32_t off, uint32_t len)
{
    Mapped m = mapFile(name);
    if (!m.p || off >= m.n) return {};
    return {m.p + off, len ? std::min<size_t>(len, m.n - off) : m.n - off};
}

// ---- API ----------------------------------------------------------------------------------------
GUEST_FN(Ok) { retI(c, 1); }
GUEST_FN(GetError) { retI(c, gErr); }
GUEST_FN(Init) { std::lock_guard l(gM); gInit = startDevice(); retI(c, gInit); }
GUEST_FN(Close) { std::lock_guard l(gM); for (Voice &v : gV) v.active = false; retI(c, 0); }
GUEST_FN(GetMaxChannels) { retI(c, kVoices); }
GUEST_FN(GetChannelsPlaying)
{
    std::lock_guard l(gM);
    retI(c, static_cast<int>(std::count_if(gV.begin(), gV.end(), [](const Voice &v) { return v.active; })));
}
GUEST_FN(GetNumHWChannels)
{
    for (int i = 0; i < 3; ++i)
        if (argU(c, i)) wr<int32_t>(ram, argU(c, i), kVoices);
    retI(c, 1);
}
GUEST_FN(SetReserved) { retI(c, 1); }

GUEST_FN(LoadSongEx) // (name, offset, length, mode, samplelist, count)
{
    const std::string name = guestStr(ram, argU(c, 0));
    const Mapped m = slice(name, argU(c, 1), argU(c, 2));
    auto b = std::make_unique<Bank>();
    if (gLog) std::fprintf(stderr, "[snd] bank %s +%x len %x\n", name.c_str(), argU(c, 1), argU(c, 2));
    if (!m.p || !parseFsb(m.p, m.n, b->s)) return fail(c, 8);
    std::lock_guard l(gM);
    const uint32_t h = gNext += 16;
    for (Sample &s : b->s) gSampleBank[&s] = b.get();
    gBanks[h] = std::move(b);
    retI(c, static_cast<int32_t>(h));
}
GUEST_FN(FreeSong)
{
    std::lock_guard l(gM);
    auto it = gBanks.find(argU(c, 0));
    if (it == gBanks.end()) return fail(c, 12);
    for (Voice &v : gV)
        if (v.owner == it->second.get()) v.active = false;
    for (Sample &s : it->second->s)
    {
        gSampleBank.erase(&s);
        if (auto k = gSampleHandle.find(&s); k != gSampleHandle.end()) { gSamples.erase(k->second); gSampleHandle.erase(k); }
    }
    gBanks.erase(it);
    retI(c, 1);
}
GUEST_FN(GetSample) // (module, index)
{
    std::lock_guard l(gM);
    auto it = gBanks.find(argU(c, 0));
    const uint32_t i = argU(c, 1);
    if (it == gBanks.end() || i >= it->second->s.size()) return fail(c, 12);
    Sample *s = &it->second->s[i];
    uint32_t &h = gSampleHandle[s];
    if (!h) gSamples[h = gNext += 16] = s;
    retI(c, static_cast<int32_t>(h));
}
uint32_t mergeMode(uint32_t old, uint32_t m)
{
    if (m & kLoopMask) old = (old & ~kLoopMask) | (m & kLoopMask);
    if (m & kDimMask) old = (old & ~kDimMask) | (m & kDimMask);
    return old;
}
GUEST_FN(SampleSetMode)
{
    std::lock_guard l(gM);
    auto it = gSamples.find(argU(c, 0));
    if (it == gSamples.end()) return fail(c, 12);
    it->second->mode = mergeMode(it->second->mode, argU(c, 1));
    retI(c, 1);
}
GUEST_FN(PlaySoundEx) // (channel, sample, dsp, paused)
{
    std::lock_guard l(gM);
    auto it = gSamples.find(argU(c, 1));
    const int i = freeVoice();
    if (it == gSamples.end()) return fail(c, 12, -1);
    if (i < 0) return fail(c, 9, -1);
    startVoice(gV[i], *it->second, it->second->mode, argU(c, 3) != 0, gSampleBank[it->second]);
    gV[i].frac = 2.0; // prime the interpolator
    if (gLog) std::fprintf(stderr, "[snd] play v%d len %u hz %d loop %d 3d %d\n", i, gV[i].s.length, gV[i].freq, gV[i].loop, gV[i].is3d);
    retI(c, voiceId(i));
}
#define WITH_VOICE(body)                        \
    std::lock_guard l(gM);                      \
    Voice *v = voiceOf(argI(c, 0));             \
    if (!v) return fail(c, 14);                 \
    body;                                       \
    retI(c, 1);
GUEST_FN(StopSound) { std::lock_guard l(gM); if (Voice *v = voiceOf(argI(c, 0))) v->active = false; retI(c, 1); }
GUEST_FN(SetFrequency) { WITH_VOICE(v->freq = std::clamp(std::abs(argI(c, 1)), 100, 705600)) }
GUEST_FN(SetVolume) { WITH_VOICE(v->vol = std::clamp(argI(c, 1), 0, 255) / 255.0f) }
GUEST_FN(SetPan) { WITH_VOICE(v->pan = std::clamp(argI(c, 1), 0, 255) / 255.0f) }
GUEST_FN(SetPaused) { WITH_VOICE(v->paused = (argU(c, 1) & 0xff) != 0) }
GUEST_FN(SetAttributes3D)
{
    WITH_VOICE({
        if (argU(c, 1)) v->pos = rd<Vec>(ram, argU(c, 1));
        if (argU(c, 2)) v->vel = rd<Vec>(ram, argU(c, 2));
    })
}
GUEST_FN(SetMinMax) { WITH_VOICE({ v->minD = std::max(argF(c, 0), 0.01f); v->maxD = argF(c, 1); }) }
GUEST_FN(IsPlaying) { std::lock_guard l(gM); retI(c, voiceOf(argI(c, 0)) != nullptr); }
void seek(Voice &v, uint32_t pos)
{
    v.block = std::min(pos, v.s.length) / 28;
    v.played = v.block * 28;
    v.have = v.at = 0;
    v.h1 = v.h2 = 0;
}
GUEST_FN(SetCurrentPosition) { WITH_VOICE(seek(*v, argU(c, 1))) }
GUEST_FN(GetCurrentPosition) { std::lock_guard l(gM); Voice *v = voiceOf(argI(c, 0)); retI(c, v ? static_cast<int32_t>(v->played) : 0); }
GUEST_FN(Listener) // (pos*, vel*, fx, fy, fz, tx, ty, tz)
{
    std::lock_guard l(gM);
    if (argU(c, 0)) gEar = rd<Vec>(ram, argU(c, 0));
    gFwd = {argF(c, 0), argF(c, 1), argF(c, 2)};
    gTop = {argF(c, 3), argF(c, 4), argF(c, 5)};
    leave(c);
}

GUEST_FN(StreamOpen) // (name, mode, offset, length)
{
    const std::string name = guestStr(ram, argU(c, 0));
    const Mapped m = slice(name, argU(c, 2), argU(c, 3));
    auto s = std::make_unique<Stream>();
    if (gLog) std::fprintf(stderr, "[snd] stream %s +%x len %x\n", name.c_str(), argU(c, 2), argU(c, 3));
    if (!m.p || !parseFsb(m.p, m.n, s->s) || s->s.empty()) return fail(c, 8);
    s->mode = s->s[0].mode;
    std::lock_guard l(gM);
    const uint32_t h = gNext += 16;
    gStreams[h] = std::move(s);
    retI(c, static_cast<int32_t>(h));
}
void stopStream(Stream &s)
{
    if (s.voice >= 0 && gV[s.voice].gen == s.voiceGen) gV[s.voice].active = false;
    s.voice = -1;
}
GUEST_FN(StreamClose)
{
    std::lock_guard l(gM);
    auto it = gStreams.find(argU(c, 0));
    if (it == gStreams.end()) return fail(c, 12);
    stopStream(*it->second);
    gStreams.erase(it);
    retI(c, 1);
}
#define WITH_STREAM(body)                       \
    std::lock_guard l(gM);                      \
    Stream *s = streamOf(argU(c, 0));           \
    if (!s) return fail(c, 12);                 \
    body;                                       \
    retI(c, 1);
Voice *streamVoice(Stream &s) { return s.voice >= 0 && gV[s.voice].active && gV[s.voice].gen == s.voiceGen ? &gV[s.voice] : nullptr; }
GUEST_FN(StreamStop) { WITH_STREAM(stopStream(*s)) }
GUEST_FN(StreamSetMode) { WITH_STREAM(s->mode = mergeMode(s->mode, argU(c, 1))) }
GUEST_FN(StreamSetSub) { WITH_STREAM({ if (argU(c, 1) >= s->s.size()) return fail(c, 12); stopStream(*s); s->sub = argU(c, 1); }) }
GUEST_FN(StreamOpenState) { std::lock_guard l(gM); retI(c, streamOf(argU(c, 0)) ? 0 : -1); }
GUEST_FN(StreamPlayEx) // (channel, stream, dsp, paused)
{
    std::lock_guard l(gM);
    Stream *s = streamOf(argU(c, 1));
    const int i = freeVoice();
    if (!s) return fail(c, 12, -1);
    if (i < 0) return fail(c, 9, -1);
    stopStream(*s);
    startVoice(gV[i], s->s[s->sub], s->mode, argU(c, 3) != 0, s);
    gV[i].frac = 2.0;
    s->voice = i;
    s->voiceGen = gV[i].gen;
    if (gLog) std::fprintf(stderr, "[snd] stream v%d sub %u len %u loop %d 3d %d\n", i, s->sub, gV[i].s.length, gV[i].loop, gV[i].is3d);
    retI(c, voiceId(i));
}
GUEST_FN(StreamSetTime) { WITH_STREAM({ if (Voice *v = streamVoice(*s)) seek(*v, static_cast<uint32_t>(uint64_t(argU(c, 1)) * v->s.freq / 1000)); }) }
GUEST_FN(StreamGetTime)
{
    std::lock_guard l(gM);
    Stream *s = streamOf(argU(c, 0));
    Voice *v = s ? streamVoice(*s) : nullptr;
    retI(c, v ? static_cast<int32_t>(uint64_t(v->played) * 1000 / v->s.freq) : 0);
}
} // namespace

void soundPushPcm(const float *stereo, size_t frames)
{
    std::lock_guard l(gM);
    startDevice();
    if (gPcmHead > (1u << 20)) { gPcm.erase(gPcm.begin(), gPcm.begin() + gPcmHead); gPcmHead = 0; }
    gPcm.insert(gPcm.end(), stereo, stereo + frames * 2);
}
size_t soundQueuedPcm() { std::lock_guard l(gM); return (gPcm.size() - gPcmHead) / 2; }
void soundClearPcm() { std::lock_guard l(gM); gPcm.clear(); gPcmHead = 0; }

void installNativeFmod(PS2Runtime &rt, const std::string &dataRoot)
{
    gRoot = dataRoot;
    const struct { uint32_t a; PS2Runtime::RecompiledFunction f; } t[] = {
        {0x2e1050, Ok}, {0x2e1070, Init}, {0x2e1648, Close}, {0x2e1790, Ok}, {0x2e1890, GetError}, {0x2e1930, GetMaxChannels},
        {0x2e1988, GetNumHWChannels}, {0x2e19b8, GetChannelsPlaying}, {0x2e2048, SampleSetMode}, {0x2e31b8, PlaySoundEx},
        {0x2e37b8, StopSound}, {0x2e37d8, SetFrequency}, {0x2e3918, SetVolume}, {0x2e3b68, SetPan}, {0x2e3f00, SetReserved},
        {0x2e4008, SetPaused}, {0x2e4298, SetCurrentPosition}, {0x2e4380, SetAttributes3D}, {0x2e4528, SetMinMax},
        {0x2e4648, IsPlaying}, {0x2e49e8, GetCurrentPosition}, {0x2e4d80, Listener}, {0x2e50a0, Ok}, {0x2e50f8, Ok}, {0x2e51c8, Ok},
        {0x2e5540, StreamOpen}, {0x2e59d8, StreamPlayEx}, {0x2e5ed0, StreamStop}, {0x2e5fb0, StreamClose}, {0x2e61f0, Ok},
        {0x2e6358, StreamSetTime}, {0x2e6400, StreamGetTime}, {0x2e64c0, StreamSetSub}, {0x2e6d18, StreamOpenState},
        {0x2e6d58, StreamSetMode}, {0x2e79e8, LoadSongEx}, {0x2e7e98, FreeSong}, {0x2e8a38, GetSample},
    };
    for (const auto &e : t) rt.replaceFunction(e.a, e.f);
}

void avatarSetVolume(float volume) { gVolume = std::clamp(volume, 0.0f, 1.0f); }
void avatarSetMuted(bool muted) { gMuted = muted; }
