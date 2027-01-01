# Avatar: The Legend of Aang for the Mac

A native Apple silicon port of the PlayStation 2 game (European disc, SLES-54188). There is no emulator inside: the
game's program is translated to C++ ahead of time and compiled for the Mac. The picture is drawn with Metal, and sound,
movies, files and controls run on native Mac code.

**This repository contains no game files, and no code or data from the disc.** You need your own disc. The setup
script reads it and builds the app on your Mac. The app copies the game files from the disc when you first open it.

![The settings window](docs/settings.png)

## What you need

- A Mac with Apple silicon and macOS 15 or later (tested on macOS 26 only). AI upscaling needs macOS 26.
- Xcode or its command line tools, `cmake` and `python3`
- Your own European disc **SLES-54188**, mounted, or an `.iso` image of it. Other releases have different code and do not work.
- About 5 GB of free space while building

## Build

```sh
tools/setup.sh /Volumes/YOUR_DISC     # or: tools/setup.sh game.iso
```

The script copies the disc, downloads the pinned third-party sources, translates the game and builds
`Avatar The Legend of Aang.app` in this folder. Run it again after a failure; finished steps are skipped.

`gamedata/`, `generated/` and `generated_vu/` contain the copyrighted game. **Do not publish or share them.** They are
listed in `.gitignore`.

## First start

![The first start](docs/first-start.png)

The app holds no files from the disc. Without them it asks for your disc or an `.iso` image of it, checks that it is the
right release, and copies the files to `~/Library/Application Support/Avatar The Legend of Aang/Game Files` (1.4 GB).
After that the disc is not needed any more. `tools/setup.sh` does this copy for you. To start over, delete that folder;
saved games are beside it in `mc0`.

## Passing the app on

`tools/make_app.sh release` builds an app with a neutral icon and a `.zip` of it in `build/release`, and checks that no
file from the disc and no path of your Mac is in it. Before you give it to anybody, know that:

- **The app still contains the game's program**, translated to machine code for the Mac. That is a copy of the
  publisher's work, even without pictures, sound and levels. Sharing it needs their permission.
- PS2Recomp is under the GPL 3, which asks for the complete source of a shared app. The translated game code is part of
  it and cannot be given away under that licence.
- The app is not signed by a registered developer. macOS blocks it after a download until the user allows it under
  System Settings ▸ Privacy & Security ▸ Open Anyway.

## Playing

Keyboard and controller work at the same time. Everything can be changed under **Avatar ▸ Settings…** (⌘,).

| PlayStation 2 | Keyboard | | PlayStation 2 | Keyboard |
|---|---|---|---|---|
| Left stick | W A S D | | L1 / R1 | Q / E |
| Directional pad | Arrow keys | | L2 / R2 | 1 / 3 |
| Cross | K or Space | | Start | Return or Esc |
| Circle | L | | Select | Tab |
| Square | J | | | |
| Triangle | I | | | |

Keys are named by their place on a US keyboard; the settings window shows the names on yours.

The settings:

- **Picture**: original, sharp pixels, MetalFX or AI upscaling (Apple's super resolution network), picture shape, frame rate display
- **Window**: size, full screen
- **Sound**: volume, mute in the background
- **Controls**: two keys for every action, controller buttons, stick dead zone
- **Game**: pause in the background, skip the company logos, memory card folder

By default you get the original picture, 640 × 512 as the console draws it, with nothing added. Saved games are in
`~/Library/Application Support/Avatar The Legend of Aang`.

## State

Tested: the start of the first level, menus, movies, saving and loading, and the extras. The game has not been played
through to the end, so later levels may have problems. Controllers are supported but have not been tested. Vibration is
not supported.

## How it works

| | |
|---|---|
| `config/avatar.toml` | tells the translator where functions start and which library calls are replaced |
| `tools/vugen.py` | translates the vector unit programs (geometry) to C++ |
| `src/gs_metal.mm` | the graphics chip, in Metal shaders; `tools/gsreplay` compares it with a CPU reference |
| `src/present.mm` | scales the finished picture to the window, including upscaling |
| `src/fmod_native.cpp`, `src/bink_native.cpp` | sound mixer and movie back end |
| `src/iop_native.cpp` | reads the game's files in place of the console's I/O processor |
| `app/Settings.swift`, `app/Setup.swift` | the settings window and the first start (SwiftUI) |
| `patches/` | changes to PS2Recomp and raylib |

Tests run hidden and muted: `tools/run.sh SECONDS` for a development build, `tools/app_test.sh` for the app (needs a
saved game in `build/saves`). The test switches are environment variables, described where they are read, mostly in
`src/main.cpp`.

## Licence

GNU General Public License, version 3: see [LICENSE](LICENSE). The port is built on
[PS2Recomp](https://github.com/ran-j/PS2Recomp) (GPL 3) and also uses [raylib](https://github.com/raysan5/raylib),
[sse2neon](https://github.com/DLTcollab/sse2neon), [ELFIO](https://github.com/serge1/ELFIO),
[toml11](https://github.com/ToruNiina/toml11), [fmt](https://github.com/fmtlib/fmt),
[libdwarf](https://github.com/davea42/libdwarf-code) and [rabbitizer](https://github.com/Decompollaborate/rabbitizer),
each under its own licence. They are downloaded, not included.

This is an unofficial fan project. It is not connected with or approved by the game's publisher, its developer or the
owners of Avatar: The Legend of Aang. All names and trademarks belong to their owners.
