# ETA Receiver image for Raspberry Pi 4 and 5

An operating system for Raspberry Pi 4 and 5 that runs the [ETA](https://github.com/etaaudio/ETA)
network audio receiver: Debian trixie (arm64) with Raspberry Pi's real-time kernel and boot
firmware, and ETA, built from scratch by `pi-image.sh`. On first boot it sets itself up: Ethernet,
the USB DAC or audio HAT it finds, and the user, SSH and Wi-Fi you set in Raspberry Pi Imager
(through cloud-init).

Only the kernel, `linux-base` and `raspi-firmware` come from Raspberry Pi's archive (apt pins
everything else to Debian, and the build fails if anything else slips in): their kernel carries
the HAT drivers and overlays that Debian's lacks.

## Install

In Raspberry Pi Imager 2.0 or later: **App options → Content repository**, and enter

```
https://github.com/etaaudio/eta-pi-image/releases/latest/download/os_list_eta.json
```

Then choose your Raspberry Pi (4 or 5), **ETA Receiver**, set your user, SSH and Wi-Fi, and write the card.
Plug in the DAC and Ethernet before powering on. Full instructions:
[ETA's INSTALL.md](https://github.com/etaaudio/ETA/blob/main/docs/INSTALL.md).

## The control panel

`http://<name>.local/` (the name you set in Imager; `eta-receiver` if you set none) opens
[ODE](https://github.com/etaaudio/open-design-endpoint-gentoo)'s control panel: ETA's settings, live
performance, network and Wi-Fi, and a certificate for `https://`. The first password is `audio`; the panel
asks you to change it.

The panel's code stays in ODE's repository. `pi-image.sh` fetches it at the commit in `ODE_COMMIT`, and
`panel/install.sh` installs it with what differs on Debian, all in `panel/`: `host.py` (systemd and
NetworkManager), `features/` and `systemd/`. To take a newer panel, change `ODE_COMMIT` and run
`python3 tests/test_host.py <checkout of that commit>`.

## Source

Each image release lists the packages it contains (`*.packages.txt`) and carries the source of
every one of them, fetched from Debian in the same build, as `.tar.part-*` files (join them with
`cat <name>.tar.part-* > <name>.tar`). Releases are never deleted. ETA's own source is its
release in [etaaudio/ETA](https://github.com/etaaudio/ETA/releases).

## How images are built

`.github/workflows/build.yml` runs `pi-image.sh` on a GitHub arm64 runner:

- **On an ETA release.** Publishing a release in etaaudio/ETA starts a build. The build makes a
  draft release here, which is tested on a Pi 4 and a Pi 5 and then published.
- **By hand.** Actions → build → Run workflow, with an ETA tag. To rebuild the same ETA version,
  for example for Debian updates, use the next suffix: `v0.5.0-2`.
- **Test build.** Run workflow with `eta_ref` (an ETA branch or commit) instead: it builds the
  `.deb` from that source and uploads the image as a workflow artifact, with no release. With a
  tag `vX.Y.Z-testN` as well, it publishes a pre-release (never "latest"); load it in Imager with
  `https://github.com/etaaudio/eta-pi-image/releases/download/<tag>/os_list_eta.json`.

## Licence

The MIT licence (`LICENSE`) covers this repository's own scripts only. The image's packages keep
their own licences, found in `/usr/share/doc/*/copyright` on the image.

Raspberry Pi is a trademark of Raspberry Pi Ltd. Debian is a registered trademark of Software in
the Public Interest, Inc. This image is not made or endorsed by either.
