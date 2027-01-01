// Records the GS command stream to a file, so tools/gsreplay can draw it again with any renderer.
#pragma once
#include "runtime/gs/gs_backend.h"
#include "runtime/ps2_memory.h"
#include <cstdio>
#include <string>

namespace gsrec
{
enum Op : uint8_t { State = 1, Prim, Clut, Transfer, Upload, TexFlush, Clear, VSync, Write, Consume, Present, Vram };
struct Display { uint64_t pmode, smode2, dispfb1, display1, dispfb2, display2, bgcolor, tick; };
struct ClearArgs { GSContext context; uint32_t rgba; };
struct WriteArgs { uint32_t psm, base, bw, x, y, value; };
struct ClutArgs { GSTex0Reg tex0; GSTexClutReg texclut; };
}

// firstTick: recording starts at that vblank, with a copy of GS memory.
std::unique_ptr<GSRasterBackend> makeRecorder(std::unique_ptr<GSRasterBackend> inner, const std::string &path, uint64_t firstTick, uint64_t lastTick);
