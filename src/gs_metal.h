// Draws the PS2 GS command stream with Metal, working directly on a copy of GS local memory.
#pragma once
#include "runtime/gs/gs_backend.h"
#include <memory>

std::unique_ptr<GSRasterBackend> makeMetalBackend(); // null if this Mac cannot run it
void metalBackendStats(GSRasterBackend &backend);    // prints counters since the last call
