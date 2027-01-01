#pragma once
#include <cstdint>
#include <string>
// Answers a remote call from the game to its I/O processor module; false if the server is not ours.
bool nativeIopRpc(uint8_t *ram, uint32_t server, uint32_t function, uint32_t send, uint32_t receive, uint32_t receiveSize);
void setIopFileRoot(const std::string &dataRoot);
