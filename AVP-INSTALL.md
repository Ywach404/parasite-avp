# Installing Parasite AVP on Apple Vision Pro

Parasite AVP is a native visionOS port of Parasite Eve (PlayStation, 1998)
by A. Cervantez. Each room of the game stands on your table as a small
model, with the game's own screen mounted beside it.

## Requirements

- A Mac with Apple silicon and Xcode 27.0 or later (visionOS SDK)
- Apple Vision Pro on visionOS 26.0 or later
- An Apple developer account that can sign apps for your headset
- CMake 3.28 or later (`brew install cmake`) and Python 3 (the one in
  Xcode's command line tools is enough)
- A game controller paired with the headset. A PlayStation VR2 Sense
  controller pair is what the port was built and played with; a
  DualShock 4 or DualSense is declared and mapped but untested
- Your own copy of Parasite Eve for PlayStation, US release, as disc
  images (see Game files)
- About 2 GB of free disk space for the sources and the build

## Game files

You need to supply your own game files, legally obtained from a copy you
own. This repository contains none, and the build refuses to produce an
app that carries anything but code.

- The port runs the US release only (SLUS-00662, with SLUS-00668 for
  Disc 2).
- The app looks for these exact file names in its Documents folder, each
  `.cue` with its `.bin` beside it:
  - `Parasite Eve (USA) (Disc 1).cue` and `Parasite Eve (USA) (Disc 1).bin`
  - `Parasite Eve (USA) (Disc 2).cue` and `Parasite Eve (USA) (Disc 2).bin`
- Disc 1 is enough to start. Copy Disc 2 as well to play on past the
  change of disc.
- Everything the game writes (settings, memory cards, quick saves, the
  log) goes to the app's own storage. Your images are only ever read.

## Build

Start from a checkout of this repository and run every command from its
root. All output goes under `.hostbuild/`, which is gitignored.

1. **Fetch the bases** at their pinned commits into `third_party/`: the
   native port this app wraps and its PlayStation runtime library.

   ```sh
   Scripts/fetch-bases.sh
   ```

2. **Build and sign the app** with your team ID (Xcode, Settings,
   Accounts, or the Membership page of your developer account) and a
   bundle identifier of your own. Bundle identifiers are unique across
   Apple developer teams, so pick one such as `com.yourname.parasite-avp`.

   ```sh
   DIORAMA_TEAM=<your team id> DIORAMA_BUNDLE_ID=<your bundle id> \
       Scripts/build-visionos.sh device
   ```

   The script applies this repository's patches to the bases first
   (`UPSTREAM.md` lists each one and why), then builds. The first signed
   build registers your bundle identifier with Apple, so an Apple account
   in that team must be signed in to Xcode.

   The app is at
   `.hostbuild/xros/pe1/RelWithDebInfo-xros/parasite-eve-pc.app`.

## Install on Apple Vision Pro

1. Pair the headset with your Mac (on the headset: Settings, General,
   Remote Devices; Developer Mode on), and find its name or identifier
   with `xcrun devicectl list devices`.
2. Install the app, copy your disc images into its Documents and launch
   it, in one step:

   ```sh
   XRDEVICE=<device> \
       PE1_DISC1="<folder>/Parasite Eve (USA) (Disc 1).cue" \
       PE1_DISC2="<folder>/Parasite Eve (USA) (Disc 2).cue" \
       Scripts/run-device.sh
   ```

   `PE1_DISC2` is optional. The images are copied once; later runs skip
   files already on the headset. The Documents folder also shows in the
   Files app under On My Apple Vision Pro, Parasite AVP, if you would
   rather copy them there yourself.

## First launch

Open Parasite AVP from the Home View and choose Play. The game's screen
appears in your room and the first room's model stands in front of you.

- Move the diorama by its bar. Pinch the bar with both hands and turn
  them to turn the room.
- The buttons over the screen: **Walls** and **Scenery** show or hide
  those parts of the model; **Compass** marks which way up on the stick
  goes; **Follow camera** turns the room on each of the game's camera
  cuts, so the camera's side faces you and up on the stick points away
  from you; **Mount screen** fixes the screen over the room so the two move
  together; **Quick save** and **Quick load** use the port's own
  quick save, kept apart from the game's memory cards.

## Controls and known issues

- A PS VR2 Sense pair plays as one controller: the left stick also works
  as the d-pad, and the grips are L1 and R1.
- Create (Share on a DualShock 4) opens the port's Settings. Clicking the
  right stick toggles 4x fast forward.
- In battle the range dome stands in the room around Aya, the target
  marker and its box hang at the enemy, and menus and dialogue stand in
  front of the room.
- Only what the game's camera has shown of a room is painted. Floor the
  camera never looks at stays dark, and a room's painting reads best
  from near the angle the game drew it from.
- The HD background pack of the desktop port has not been tried on the
  headset yet. Trying it is planned.
- The debugging log is off. To turn it on for a run, put
  `DEVICECTL_CHILD_DIORAMA_LOG=1` before the `Scripts/run-device.sh`
  command, then read it with `XRDEVICE=<device> Scripts/device-log.sh`.

## In the visionOS Simulator

```sh
Scripts/build-visionos.sh sim
PE1_DISC1="<folder>/Parasite Eve (USA) (Disc 1).cue" Scripts/run-xrsim.sh
```

The simulator is for checking that the build starts; the port was made
and played on the headset.
