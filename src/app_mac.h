#pragma once
#include <string>
// Keeps the round icon in the Dock while the game runs: the given picture, or else the one in the app.
void useAppIcon(const std::string &picture);
// Tests: presses ⌘ and a letter, as if typed.
void pressCommandKey(char letter);
