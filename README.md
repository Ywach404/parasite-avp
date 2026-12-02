<img src="media/icon.png" alt="Parasite AVP app icon: a white apple with the PE mark, opalescent, glowing teal" width="200">

# Parasite AVP

[![Listed in the AVP Ports Index](https://img.shields.io/badge/AVP_Ports_Index-listed-0A84FF)](https://github.com/edgytoast/avp-ports-index/blob/main/ports/parasite-avp.md)

**A PlayStation classic as a model on your table, on Apple Vision Pro.**

<img src="media/museum.gif" alt="A long blue museum hall as a model on the table, the gauge over it and the game's screen above" width="480">

<img src="media/battle-and-results.gif" alt="A battle in a corridor stood up on a coffee table: the range dome, the target card at the enemy, then the results window in front of the room, with the game's screen mounted above" width="236"> <img src="media/soho-street.gif" alt="A Soho street on the table, a police car and the painted shop fronts in 3D, under the game's own screen" width="236">

Parasite AVP is a native visionOS port of Parasite Eve (PlayStation, 1998)
by A. Cervantez. The game runs on the headset itself, with no emulator in
the path, and each room it shows is stood up in front of you as a small
3D model: the floor you walk on, the walls around it, the characters
moving through it, with the game's own screen mounted beside it.

## What it is

Parasite Eve paints each room once, as a flat picture from a fixed
camera, and draws its 3D characters over the painting. The painting has
no depth. But the game keeps the shape of every room for its own
reasons: a floor to walk on, a camera for each view, a depth for every
piece of scenery it draws in front of a character.

This port reads that shape while the game runs and projects the painting
back onto it. The result is a diorama you can lean over and walk around,
built live from the game you are playing, not from prepared assets.

The app wraps the native port by khasinski (see Credits) and adds the
headset: the RealityKit scene, the capture of the game's geometry, and
everything that turns a frame into a room.

## Features

**The room on the table**

- The floor comes from the game's walkable floor, painted with the room's
  own picture as the game's camera sees it.
- Walls stand up from the floor's edge, their heights read from the
  painting, and take the painting where the camera shows them.
- Scenery the game draws in front of characters stands as cards at its
  painted depth, so a character still passes behind a counter or a
  column.
- Characters, enemies and props are the game's own models, whole: the
  port also captures the faces the game's camera would never draw, so a
  figure has a back when you walk around it.
- Spells, sparks and muzzle flashes appear in the room where the game
  placed them.

**Battle, in the room**

- The range dome stands around Aya in 3D while she aims.
- The target marker and its box of bullets hang at the enemy and face you.
- The gauge, menus, the inventory and dialogue stand in front of the
  room, built from the game's own shapes, not copied from the picture.

**The headset**

- The game's screen is in your room too. Mounted, it rides over the
  room's tallest wall and moves with the diorama as one piece.
- Turn the room with two hands, or let it turn itself on each camera cut
  so that up on the stick always points away from you.
- Show or hide the walls and the scenery cards. Quick save and quick
  load from buttons over the screen.
- PlayStation VR2 Sense controllers: the pair plays as one controller.
- Rendered at four times the PlayStation's resolution, with 4x fast
  forward on the right stick click.

## Status

Played on Apple Vision Pro in rooms across the game, battles included:
Carnegie Hall, the streets and shops of Soho, the museum. It has not been
played from start to finish in the diorama yet, and Disc 2 has not been
reached. Known limits:

- Only what the game's camera has shown of a room is painted; floor it
  never looks at stays dark.
- A room's painting reads best from near the angle the game drew it
  from, as any projected painting does.
- The HD background pack of the desktop port has not been tried on the
  headset yet. Trying it is planned.

## No game data included

This repository contains no game data: no disc images, no extracted
files, nothing derived from them. To play you supply your own disc
images, legally obtained from a copy of the game you own. The build
refuses to produce an app that carries anything but code.

## Build and install

[AVP-INSTALL.md](AVP-INSTALL.md) has the requirements, the build and the
install on the headset.

## How it is put together

```
visionos/      the headset app: the RealityKit scene, the capture of the
               game's rooms and models, the bake of the painting
patches/       changes to the bases, applied by Scripts/apply-patches.sh
UPSTREAM.md    every one of those patches, with its reason
Scripts/       fetch the bases, build, install, run, read the log
third_party/   the bases land here at pinned commits (not committed)
```

The bases are never edited in place by hand. Each change is a patch, and
`UPSTREAM.md` says what it does and why the port needs it, so a pin can
move and the patches can be carried forward.

## Credits

- **A. Cervantez**: the Apple Vision Pro port, the diorama and the capture
  behind it.
- **[parasite-eve-pc](https://github.com/khasinski/parasite-eve-pc)** by
  khasinski: the native port of the game that this app wraps.
- **[PsyZ](https://github.com/khasinski/parasite-eve-psyz)**: the
  PlayStation runtime library the native port is built on.
- **[SDL](https://github.com/libsdl-org/SDL)**: the platform layer.
- Square: the original game.

## Licence

The code written for this port (`visionos/`, `Scripts/`) is under the MIT
licence; see [LICENSE](LICENSE). The files under `patches/` are changes
to other projects and stay under the terms of the files they change.
