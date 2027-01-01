#pragma once
#include <cstddef>
#include <string>
class PS2Runtime;
void installNativeFmod(PS2Runtime &rt, const std::string &dataRoot);
// Movie soundtrack: queue interleaved stereo float at 48 kHz.
void soundPushPcm(const float *stereo, size_t frames);
size_t soundQueuedPcm();
void soundClearPcm();
