#pragma once
// Plain C bridge between the settings window (app/Settings.swift) and the game.
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif

enum { avatarActionCount = 24, avatarKeySlots = 2 }; // 16 buttons, then left and right stick: up, down, left, right

typedef enum { AvatarUpscalingOriginal, AvatarUpscalingPixels, AvatarUpscalingMetalFX, AvatarUpscalingAI } AvatarUpscaling;
typedef enum { AvatarShape4x3, AvatarShape16x9, AvatarShapeFill } AvatarShape;

// Implemented by the game. Call these on the main thread.
void avatarSetUpscaling(int mode);
bool avatarUpscalingAvailable(int mode);
const char *avatarUpscalingProblem(void); // empty while the chosen method works
void avatarSetShape(int shape);
void avatarSetShowRate(bool on);
void avatarSetWindowSize(int width, int height); // in points, without the title bar
void avatarGetWindowSize(int *width, int *height);
void avatarGetScreenSize(int *width, int *height); // the largest picture area that fits
void avatarSetFullScreen(bool on);
bool avatarIsFullScreen(void);
void avatarSetPaused(const char *hint); // shows "Paused" and how to go on; NULL lets the game run
void avatarSetPadEnabled(bool on); // off while the settings window has the keyboard

void avatarSetVolume(float volume); // 0...1
void avatarSetMuted(bool muted);
void avatarSetSkipLogos(bool skip);

// Keys are raylib/GLFW numbers: positions on a US keyboard. 0 is "none". Controller buttons are raylib numbers.
void avatarSetKey(int action, int slot, int key);
int avatarDefaultKey(int action, int slot);
void avatarSetButton(int action, int button);
int avatarDefaultButton(int action);
void avatarSetDeadZone(float zone);
int avatarKeyFromMac(unsigned short macKeyCode);
const char *avatarKeyLabel(int key); // what the user's keyboard prints on that key; empty for special keys
int avatarPressedButton(void);
const char *avatarControllerName(void); // empty when none is connected
const char *avatarSaveFolder(void);
bool avatarIsTest(void); // hidden automated run

// Implemented in Swift.
void avatarSetup(const char *folder); // first start: copies the game files from the disc into that folder; does not return
void avatarSettingsStart(void); // loads and applies the saved settings, adds the menu items
void avatarSettingsSnapshot(const char *folder); // tests: draws every page into a picture, without opening a window

#ifdef __cplusplus
}
#endif
