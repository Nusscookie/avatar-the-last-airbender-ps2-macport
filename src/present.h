#pragma once
#include <string>
class PS2Runtime;
// Shows the finished PS2 picture in the window with Metal, optionally upscaled.
bool startPresenter(PS2Runtime &rt);
// Tests: writes what the window shows to a PNG file.
bool savePresentedPicture(const std::string &file);
