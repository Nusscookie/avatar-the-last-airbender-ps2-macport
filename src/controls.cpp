// Keys and controller buttons chosen in the settings window.
#include "settings.h"
#include "runtime/ps2_pad.h"
#include <raylib.h>
#include <algorithm>

extern "C" int glfwGetKeyScancode(int key);
extern "C" const char *glfwGetKeyName(int key, int scancode);

void avatarSetPadEnabled(bool on) { g_hostPadMap.enabled = on; }
void avatarSetKey(int action, int slot, int key) { g_hostPadMap.keys[action][slot] = key; }
int avatarDefaultKey(int action, int slot) { return g_defaultHostPadMap.keys[action][slot]; }
void avatarSetButton(int action, int button) { g_hostPadMap.buttons[action] = button; }
int avatarDefaultButton(int action) { return g_defaultHostPadMap.buttons[action]; }
void avatarSetDeadZone(float zone) { g_hostPadMap.deadZone = std::clamp(zone, 0.0f, 0.9f); }

int avatarKeyFromMac(unsigned short code)
{
    for (int key = 32; key <= 348; ++key) // GLFW's own table, read backwards
        if (glfwGetKeyScancode(key) == code) return key;
    return 0;
}
const char *avatarKeyLabel(int key)
{
    const char *name = glfwGetKeyName(key, 0);
    return name ? name : "";
}
static int controller()
{
    for (int i = 0; i < 4; ++i) if (IsGamepadAvailable(i)) return i;
    return -1;
}
int avatarPressedButton(void)
{
    const int pad = controller();
    for (int b = 1; pad >= 0 && b <= GAMEPAD_BUTTON_RIGHT_THUMB; ++b) if (IsGamepadButtonDown(pad, b)) return b;
    return 0;
}
const char *avatarControllerName(void)
{
    const int pad = controller();
    return pad >= 0 ? GetGamepadName(pad) : "";
}
