# ETA Receiver image for Raspberry Pi 4

ETA Receiver image for Raspberry Pi 4, based on Raspberry Pi OS Lite: Raspberry Pi OS Lite with
the real-time kernel and the [ETA](https://github.com/etaaudio/ETA) network audio receiver. On
first boot it sets itself up: Ethernet, the USB DAC or HAT it finds, and the user you made in
Raspberry Pi Imager.

## Install

In Raspberry Pi Imager 2.0 or later: **App options → Content repository**, and enter

```
https://github.com/etaaudio/eta-pi-image/releases/latest/download/os_list_eta.json
```

Then choose Raspberry Pi 4, **ETA Receiver**, set your user, SSH and Wi-Fi, and write the card.
Plug in the DAC and Ethernet before powering on. Full instructions:
[ETA's INSTALL.md](https://github.com/etaaudio/ETA/blob/main/docs/INSTALL.md).

## Source

Each image release lists the packages it contains (`*.packages.txt`) and carries the source of
every package it adds to the base image, as `.tar.part-*` files (join them with
`cat <name>.tar.part-* > <name>.tar`). The source of the base image's own packages is in the
`sources-<date>` release named in the image's notes and in `/etc/eta-image`. `sources-*`
releases are never deleted. ETA's own source is its release in
[etaaudio/ETA](https://github.com/etaaudio/ETA/releases).

## How images are built

`.github/workflows/build.yml` runs `pi-image.sh` on a GitHub arm64 runner:

- **On an ETA release.** Publishing a release in etaaudio/ETA starts a build. The build makes a
  draft release here, which is tested on a Pi 4 and then published.
- **By hand.** Actions → build → Run workflow, with an ETA tag. To rebuild the same ETA version,
  for example after a new base image, use the next suffix: `v0.5.0-2`.
- **New base image.** Change only `base.env` in a pull request. After it merges, run the
  workflow once with `base_sources`, then with a tag.

## Licence

The MIT licence (`LICENSE`) covers this repository's own scripts only. The image's packages keep
their own licences, found in `/usr/share/doc/*/copyright` on the image.

Raspberry Pi is a trademark of Raspberry Pi Ltd. This image is not made or endorsed by
Raspberry Pi Ltd.
