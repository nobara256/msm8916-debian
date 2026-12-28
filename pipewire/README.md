# PipeWire and WirePlumber for the Xiaomi Mi A1 and the MSM8916 dongles

Built from source by <https://github.com/nobara256/msm8916-debian>, for Debian 13 "trixie" on arm64, without a
desktop. Compared to Debian's packages, it can also receive LDAC over Bluetooth.

@VERSIONS@

Everything is in `/usr/local`. Programs, libraries and services there come before those in `/usr`, so it also works
next to Debian's packages.

## Install

As root:

```bash
tar -C / --keep-directory-symlink --no-overwrite-dir -xzf pipewire-*-arm64.tar.gz
ldconfig
```

Then as the user: `systemctl --user daemon-reload`, and
`systemctl --user restart pipewire pipewire-pulse wireplumber`.

## Remove

As root:

```bash
cd / && xargs -d '\n' rm -f < /usr/local/share/pipewire-build/FILES
ldconfig
```

Then the two commands as the user again.

## Libraries it needs

This table comes from the finished files: every library that they are linked to, and the Debian package it is in. The
build fails if one of these packages is not in `debian/packages-list`.

@LIBRARIES@

## Other packages it needs

No file is linked to these, but without them something does not work.

| Package | For what | Asked for by |
|---|---|---|
| `dbus-user-session` | the user's message bus, which WirePlumber uses | Debian: depends |
| `bluez` | Bluetooth itself. PipeWire only does the sound | nobody, but no Bluetooth sound without it |
| `alsa-ucm-conf` | describes sound cards. The Mi A1's headphones and microphones are not found without it | ALSA |
| `rtkit` | realtime priority for users who are not in the group `pipewire` | Debian: recommends |
| `pulseaudio-utils` | only the tool `pactl` | Debian: suggests |

## Settings it needs

Debian's packages do this when they are installed. Without them, the root filesystem of this project does it:

- The group `pipewire` with the user in it, and `/etc/security/limits.d/25-pw-rlimits.conf`: realtime priority.
- `systemctl --global enable pipewire.socket pipewire.service pipewire-pulse.socket pipewire-pulse.service
  wireplumber.service`: start with the user's session.
- `/etc/alsa/conf.d/`: programs that use ALSA play through PipeWire. ALSA has to be told where our plugin is.

## What the projects themselves say

- **PipeWire** has no list of required packages. Its `INSTALL.md` refers to the build options: almost everything is
  optional. Always needed are only the C library and, for what we use, ALSA (1.2.6 or newer), D-Bus, BlueZ's library
  with GLib, and SBC.
- **WirePlumber** needs GLib 2.68 or newer, PipeWire 1.0 or newer, and Lua 5.3 or 5.4.

## What Debian has and we left out

| Debian's packages also need | For what |
|---|---|
| `libonnxruntime`, `libebur128`, `liblilv`, `libmysofa`, `libfftw3` | effects: neural networks, loudness, LV2, 3D sound |
| `libwebrtc-audio-processing` | removing echo in calls |
| `libspandsp`, `libusb` | Bluetooth calls |
| `libldacbt-enc2`, `libldacbt-abr2` | LDAC, only sending. Ours is built in, with the decoder |
| `libopus` | Opus over Bluetooth and the network. Phones do not use it for music |
| `libavahi`, `libroc`, `libpulse`, `libssl` | sound over the network |
| `libffado` | FireWire sound cards |
| `libselinux` | SELinux, which Debian does not turn on |

SBC cannot be left out of PipeWire. LC3 is for Bluetooth LE Audio, which needs a newer Bluetooth chip than these boards
have.

The licenses are in `licenses/`. Sony asks for a certification of products that use LDAC, see `licenses/ldac`.
