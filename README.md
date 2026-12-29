# msm8916-debian

Debian 13 and a current Linux kernel for cheap 4G modem dongles with Qualcomm's MSM8916 chip. GitHub builds the
kernel and the system, a script on your computer adds your settings, and you flash two images.

[![kernel](https://github.com/nobara256/msm8916-debian/actions/workflows/kernel.yml/badge.svg)](https://github.com/nobara256/msm8916-debian/actions/workflows/kernel.yml)
[![debian-rootfs](https://github.com/nobara256/msm8916-debian/actions/workflows/debian-rootfs.yml/badge.svg)](https://github.com/nobara256/msm8916-debian/actions/workflows/debian-rootfs.yml)
[![lk1st-bootloader](https://github.com/nobara256/msm8916-debian/actions/workflows/lk1st-bootloader.yml/badge.svg)](https://github.com/nobara256/msm8916-debian/actions/workflows/lk1st-bootloader.yml)

| | |
|---|---|
| **Board** | HMUF02, sold as a "4G WiFi dongle" (512 MB RAM, 4 GB eMMC) |
| **System** | Debian 13 "trixie", arm64, 271 packages |
| **Kernel** | 7.3.9, from [msm8916-mainline/linux](https://github.com/msm8916-mainline/linux) |
| **Bootloader** | lk1st 23.1, from [msm8916-mainline/lk2nd](https://github.com/msm8916-mainline/lk2nd) |
| **Start-up** | about 12 seconds |
| **In use when idle** | about 100 MB of RAM and 280 MB of storage |

**Contents:** [What works](#what-works) · [Quick start](#quick-start) ·
[Changing the system](#changing-the-system-on-a-dongle) · [Settings](#settings) ·
[Using the dongle](#using-the-dongle) · [If something goes wrong](#if-something-goes-wrong) ·
[The bootloader](#the-bootloader) · [How it works](#how-it-works) · [Changing things](#changing-things)

## What works

| Feature | State | Notes |
|---|:---:|---|
| Wi-Fi | ✅ | 2.4 GHz. May reconnect now and then, which takes about a second |
| SSH | ✅ | With your key from the first boot |
| USB serial console | ✅ | Works without Wi-Fi |
| Bluetooth | ✅ | The adapter is detected; BlueZ and our own build of PipeWire, with LDAC, are installed for audio |
| Battery voltage | ⚠️ | Raw values only |
| USB network | ⚠️ | Set up with a link-local address, not tested much |
| 4G modem, SIM | ❌ | Turned off, to free 86 MB of memory. You can [turn it on](#turn-on-the-4g-modem), but nobody has tested it yet |
| Video decoder | ❌ | Turned off in the device tree, to free memory |

## Quick start

> [!WARNING]
> **Back up your dongle first, before you change anything: step 1.** Some of its data, such as the IMEI and the radio
> calibration, exists only on that one dongle. If it is lost, nobody can give it back to you.

### What you need

- **An HMUF02 dongle** that either runs this Debian already, or still has Android. Android needs one thing more:
  [a reference](#from-android-to-debian).
- **A Linux computer** with `e2fsprogs`, `util-linux`, the OpenSSH client and [`gh`](https://cli.github.com), logged in
  to GitHub. No root, no QEMU.
- **[`edl`](https://github.com/bkerler/edl)** to read and write the dongle in Qualcomm's emergency download mode (EDL).

### 1. Back up your dongle

Do this for every dongle, also for one that still has Android. The script only reads, so it cannot break anything.

**Get this project:**

```bash
git clone https://github.com/nobara256/msm8916-debian.git
cd msm8916-debian
```

**Put the dongle in EDL mode:** hold its button while you plug it into the computer. Connect only one dongle. `lsusb` then
shows `05c6:9008`.

**Start the backup,** with a name for this dongle:

```bash
scripts/dongle-edl-backup.sh my-dongle
```

It shows what is installed, for example:

```
== This dongle
System:      Android
Version:     Android 4.4.4
Model:       HiMI_UFI
Bootloader:  factory
Chip serial: 0x01234567
Signatures:  probably not checked, so it can run other bootloaders
```

To see only this, without a backup, run `scripts/edl-utils.sh info`.

Then the backup script asks what to include. **Answer `y` to every question.** Only then can you go back to what you have now. It takes
about 6 minutes.

| Part | In the backup |
|---|---|
| Partition table, low-level firmware, Wi-Fi and modem firmware | always |
| Calibration data and IMEI | always |
| Bootloader, boot partition, Android or Debian | if you answer `y` |

The backup is in `~/dongle-backups/my-dongle-<date>-<time>/`. Its `README.txt` describes the dongle, and
tells how to [write it back](#back-to-a-backup).

> [!IMPORTANT]
> Copy that folder to a second place, such as a USB drive. Keep it private, and never write one dongle's calibration
> data to another dongle.

<details>
<summary><b>"this program is missing on your computer: edl"</b></summary>

Install [`edl`](https://github.com/bkerler/edl) first. If you have it in a folder of its own, tell the script how to
start it, with full paths:

```bash
export EDL_COMMAND="/path/to/edl/venv/bin/python /path/to/edl/edl.py"
```
</details>

### 2. Enter your settings

```bash
cp dongle.conf.example dongle.conf
nano dongle.conf
```

Your Wi-Fi name and password are enough. [Settings](#settings) lists the rest.

### 3. Prepare the images

```bash
scripts/prepare-edl-images.sh
```

It asks which of your SSH keys may log in. Then it finds the latest kernel, Debian and bootloader builds, and asks once
before it downloads what you do not have yet (about 120 MB). The images are ready a few seconds after that, in
`~/msm8916-debian-dongle/images/<date>-<time>/`, together with the bootloader.

> [!CAUTION]
> The images and `dongle.conf` contain your Wi-Fi password, and the images also the dongle's private SSH key. Git
> ignores them. Never publish them.

### 4. Write the images

> [!WARNING]
> This replaces the system on the dongle, and everything that is stored on it.

Put the dongle in EDL mode again. The script of step 3 prints this command with the right directory:

```bash
scripts/write-edl-images.sh write-images --img-dir ~/msm8916-debian-dongle/images/<date>-<time>
```

It looks at what is on the dongle and decides what to do:

| On the dongle now | What is replaced |
|---|---|
| This Debian | The partitions `boot` and `rootfs`. The rest stays |
| Android | Everything, except the dongle's own calibration data and IMEI. See [From Android to Debian](#from-android-to-debian) |

First it shows the plan. It writes nothing until you type a word to confirm. Then it reads everything back, and restarts
the dongle only if all of it is right.

### 5. Log in

Give the first start a minute. Find the dongle's address on your router's settings page, then:

```bash
ssh debian@<address>
```

The first login asks you to choose a password.

## Changing the system on a dongle

### From Android to Debian

Debian needs other partitions and other firmware than Android:

| Part | What it is | Where it comes from |
|---|---|---|
| `aboot` | lk1st, the bootloader | The `lk1st-bootloader` build of this project. Step 3 puts it next to the images |
| `hyp` | `qhypstub`, a small program that runs before it | The same build |
| `sbl1`, `rpm`, `tz` | Low-level firmware that belongs to Qualcomm, and is not part of this project | Another HMUF02 that already runs this Debian, the **reference** |
| Partition table | A GPT with 14 partitions. `rootfs` gets all the space that is left | [`dongle/msm8916-hmuf02-v5-gpt-layout.sfdisk`](dongle/msm8916-hmuf02-v5-gpt-layout.sfdisk) |

> [!NOTE]
> If all your dongles still have Android, this project alone cannot convert them.

1. Back up the reference dongle with `scripts/dongle-edl-backup.sh reference`. You can say no to every question: what is
   needed is always included.
2. Back up the Android dongle, and answer `y` to every question. Do not let Android start after that.
3. Prepare the images and write them, as in steps 2 to 4 above.

The script finds both backups in `~/dongle-backups`. You can also name them with `--reference-dir` and `--backup-dir`.

> [!CAUTION]
> Only for boards with `HMUF02` printed on them. Make sure that you can enter EDL mode with the button on the dongle: it is
> the way back if something fails.
>
> These steps have converted a real dongle. `write-edl-images.sh`, which now does them for you, has so far only been
> tested with copies of a dongle's storage.

### Back to a backup

```bash
scripts/write-edl-images.sh restore-backup --backup-dir ~/dongle-backups/my-dongle-<date>-<time>
```

If the dongle has other partitions now, the old partition table is restored too. This is how a dongle goes back from Debian
to Android. It needs a complete backup and takes about 12 minutes. The script refuses the backup of another dongle.

This too has so far only been tested with copies of a dongle's storage.

### Without questions

With `-y`, the scripts ask nothing:

| Script | With `-y` |
|---|---|
| `dongle-edl-backup.sh` | Backs up every partition |
| `prepare-edl-images.sh` | Downloads the latest builds, and lets every SSH key log in whose private part is on your computer |
| `write-edl-images.sh` | **Starts writing at once.** It still stops if a backup may be from another dongle, or if the Wi-Fi firmware is different from the reference |

## Settings

All of them are in `dongle.conf`, and [`dongle.conf.example`](dongle.conf.example) explains each one. Only `WIFI_NAME`
is required.

| Setting | Example | If empty |
|---|---|---|
| `WIFI_NAME` | `'MyWiFi'` | *required* |
| `WIFI_PASSWORD` | `'correct horse'` | open network |
| `WIFI_COUNTRY` | `'IN'` | channels that are allowed everywhere |
| `STATIC_IP` | `'192.168.1.50/24'` | the router chooses the address |
| `GATEWAY` | `'192.168.1.1'` | *required with `STATIC_IP`* |
| `DNS_SERVER` | `'1.1.1.1'` | the gateway; used only with `STATIC_IP` |
| `DONGLE_HOSTNAME` | `'dongle'` | `dongle` |
| `TIMEZONE` | `'Asia/Kolkata'` | UTC |
| `SSH_HOST_KEY` | `'~/.ssh/dongle_host_key'` | a new SSH identity for every build |
| `EXTRA_KERNEL_CMDLINE` | `'quiet'` | nothing extra |
| `KERNEL_TARBALL`, `ROOTFS_TARBALL` | `'~/Downloads/linux-….tar.gz'` | the latest GitHub builds |
| `BOOTLOADER_DIR` | `'~/Downloads/lk1st-bootloader'` | the latest GitHub build |

> [!TIP]
> Keep the `ssh_host_ed25519_key` of your first build and set `SSH_HOST_KEY` to it. Otherwise your computer warns you
> about a changed identity after every flash.

## Using the dongle

**Accounts**

| User | Login | Rights |
|---|---|---|
| `debian` | SSH key; also a password, once you have set one | `sudo` without a password |
| `root` | automatically, on the serial consoles only | everything |

> [!IMPORTANT]
> Anyone who can plug the dongle into a computer gets a root shell over USB serial.

**USB serial console.** Plug the dongle into a computer. This works without Wi-Fi:

```bash
picocom /dev/ttyACM0        # Ctrl-A, then Ctrl-X, to leave
```

**Installing software.** The daily package list downloads are off, because they are heavy for this device. Run
`sudo apt update` before `sudo apt install`.

**Good to know**

- To unplug the dongle safely, run `sudo halt` and wait 10 seconds. `sudo poweroff` does not keep it off: it starts again
  while it has USB power.
- `/` grows to fill its partition at the first start.
- A hardware watchdog restarts the dongle if the system hangs for 30 seconds.
- Logs may take up to 64 MB, and are written to storage every 15 seconds.

### Turn on the 4G modem

> [!WARNING]
> Nobody has tested this yet. The modem takes 86 MB of memory. With a mistake in `extlinux.conf` the dongle does not start,
> and you need EDL mode to repair it. [Back up your dongle](#1-back-up-your-dongle) first, also because the modem uses the
> partitions with your calibration data.

This needs lk1st 23.1, and a kernel build that has the file `/boot/dtbs/qcom/msm8916-hmuf02-v5-modem-<version>.dtbo`.

1. Install the programs that the modem needs. `rmtfs` starts it and gives it access to its data, and `modemmanager`
   manages the connection:

   ```bash
   sudo apt update
   sudo apt install rmtfs modemmanager
   ```

2. See the exact name of the file, and keep a copy of the boot configuration:

   ```bash
   ls /boot/dtbs/qcom/
   sudo cp /boot/extlinux/extlinux.conf /boot/extlinux/extlinux.conf.bak
   ```

3. Open `/boot/extlinux/extlinux.conf` with `sudo nano`, and add the `fdtoverlays` line below the `fdt` line:

   ```
   fdt /dtbs/qcom/msm8916-hmuf02-v5-7.3.9-msm8916-nobara.dtb
   fdtoverlays /dtbs/qcom/msm8916-hmuf02-v5-modem-7.3.9-msm8916-nobara.dtbo
   ```

   The path starts with `/dtbs`, not with `/boot`. Both files must have the same version.

4. Restart with `sudo reboot`, and look for the modem with `mmcli -L`.

To turn it off again, remove that line and restart.

### Turn on the second serial port

UART1 is off by default. The overlay `uart1` turns it on as `/dev/ttyMSM1`, on two pins: **GPIO 0 is TX** (out of the
dongle) and **GPIO 1 is RX**. There is no flow control. The console stays on `/dev/ttyMSM0`.

> [!WARNING]
> The pins work at 1.8 V. Use a 1.8 V adapter: 3.3 V or 5 V can damage the chip. Where GPIO 0 and 1 can be reached on
> the circuit board has not been checked yet.

Tested on a dongle: lk1st loads the overlay, and `/dev/ttyMSM1` appears with both pins. Sending data has not been
tested yet. Open the port with `picocom -b 115200 /dev/ttyMSM1`; the user `debian` may use it without `sudo`.

Kernel builds have the file `/boot/dtbs/qcom/msm8916-hmuf02-v5-uart1-<version>.dtbo`. Add it with an `fdtoverlays` line,
as in [Turn on the 4G modem](#turn-on-the-4g-modem). To use both overlays, put both paths on one line, separated by a
space.

To build the overlay on the dongle itself, without a new kernel:

```bash
sudo apt install device-tree-compiler
dtc -@ -I dts -O dtb -o uart1.dtbo kernel/dts/overlays/msm8916-hmuf02-v5/optional/uart1.dtso
fdtoverlay -i /boot/dtbs/qcom/msm8916-hmuf02-v5-<version>.dtb -o /tmp/test.dtb uart1.dtbo   # checks that it fits
sudo cp uart1.dtbo /boot/dtbs/qcom/msm8916-hmuf02-v5-uart1-<version>.dtbo
```

## If something goes wrong

| Problem | What to do |
|---|---|
| Not on the Wi-Fi | Open the USB serial console and run `nmcli device` and `journalctl -b -u NetworkManager` |
| SSH refuses your key | On the serial console: `passwd debian`, then log in with that password |
| `REMOTE HOST IDENTIFICATION HAS CHANGED` | Expected after flashing with a new identity: `ssh-keygen -R <address>` |
| Does not start at all | Flash the last `boot.img` that worked, or write your [backup](#back-to-a-backup) back. There is no fallback kernel on the dongle |

## The bootloader

lk1st is the program that loads the kernel from the `boot` partition. It is in a partition of its own, `aboot`, and
**most updates do not touch it**. Skip this section unless you want a newer lk1st.

> [!CAUTION]
> With a bad bootloader the dongle does not start, and only EDL mode can repair it. Before you flash one, make sure that
> you can enter EDL mode with the button or contacts on the dongle. A command such as `reboot edl` does not help when
> the system no longer starts.

1. Run `scripts/prepare-edl-images.sh`. It puts the latest build next to the images. The file for this partition is
   `lk1st-….mbn`.

   ```bash
   cd ~/msm8916-debian-dongle/images/<date>-<time>
   sha256sum -c SHA256SUMS
   ```

2. Put the dongle in EDL mode, and make a backup of the bootloader that works:

   ```bash
   edl r aboot backup-aboot.img
   ```

3. Flash the new one and restart:

   ```bash
   edl w aboot lk1st-msm8916-hmuf02-v5-*.mbn
   edl reset
   ```

4. On the dongle, check the version:

   ```bash
   cat /proc/device-tree/chosen/lk2nd,version
   ```

To go back, enter EDL mode and run `edl w aboot backup-aboot.img`.

**Good to know**

- The directory also has `qhypstub-msm8916.mbn`, for the partition `hyp`. This small program runs before lk1st and leaves
  the processor's virtualization features to Linux. A dongle that runs this Debian has it already, so do not flash it.
- The build is for the UZ801 v3 board, which the HMUF02 is based on. Do not flash it on other boards.
- Both are signed with a public test key. Dongles that insist on the manufacturer's signature do not start with them.
- lk1st 23.1 needs a `label` line in `/boot/extlinux/extlinux.conf`. `prepare-edl-images.sh` writes one. Add it yourself if
  your file is older, *before* you flash the bootloader.
- It is not enough for a dongle with Android. See [From Android to Debian](#from-android-to-debian).

## The Mi A1 (xiaomi-mia1)

Work in progress on the branch `msm-xiaomi-mia1`: the same system for a bare Xiaomi Mi A1 board (MSM8953). So far only its
bootloader is built here.

The Mi A1 keeps its own bootloader, which is unlocked. That bootloader starts **lk2nd** from the `boot_a` or `boot_b`
partition, and lk2nd starts the kernel named in `/extlinux/extlinux.conf`. lk2nd needs no signature, no qhypstub and no
change to the partition table. `build-lk2nd-bootloader.sh` builds it from the same source and tag as lk1st, and makes
two images:

| File | What it does |
|---|---|
| `lk2nd-msm8953-23.1-nobara.img` | starts the kernel from `/extlinux/extlinux.conf` |
| `lk2nd-msm8953-23.1-nobara-fastboot.img` | always stops in its fastboot mode, and changes nothing |

**Good to know**

- Use the fastboot image while the board has no `/boot` with an `extlinux.conf`. The normal image then falls back to
  Android's way of starting. When that fails too, it marks its own slot "unbootable" in the partition table, and the
  phone's bootloader stops starting it.
- Each image must fit into 512 KiB: `fastboot flash boot` through lk2nd writes behind that, so lk2nd itself is kept. The
  build checks it.
- From lk2nd's fastboot, `fastboot oem reboot-edl` enters EDL mode without opening anything.
- The phone's bootloader shows a splash even without a display. Linux does not know about it, and RAM then gets about 30
  times slower. So our lk2nd switches the splash off, with the patch in `lk2nd/patches/`, and shows nothing itself. **With a
  display connected**, use the normal lk2nd: the project's own release, or a build with `stop_splash` turned off.
- lk2nd 23.1 does not understand `fastboot set_active a`: it answers "unknown command".

## How it works

```mermaid
flowchart LR
    subgraph github [GitHub Actions]
        K[build-kernel.sh]
        R[build-debian-rootfs.sh]
        L[build-lk1st-bootloader.sh]
    end
    subgraph computer [Your computer]
        C[dongle.conf] --> M[prepare-edl-images.sh]
    end
    K -- kernel, modules --> M
    R -- Debian --> M
    L -- lk1st, qhypstub --> M
    M --> B[boot.img]
    M --> D[debian-rootfs.img]
    B --> W[write-edl-images.sh]
    D --> W
    M --> X[lk1st, qhypstub]
    X -- only for Android dongles --> W
    W -- EDL --> S[(Dongle)]
```

The GitHub builds are public, so they contain nothing personal. Your settings are added on your own computer. The Wi-Fi
firmware is Qualcomm's and not part of this project: the dongle loads it from its own `modem` and `persist` partitions,
which an update does not touch.

When the dongle starts, lk1st reads `extlinux/extlinux.conf` from the `boot` partition. It loads the kernel and device
tree named there, and the kernel starts Debian from the `rootfs` partition.

### Files

```
msm8916-debian
├── dongle.conf.example            settings, to copy to dongle.conf
├── xiaomi-mia1.conf.example       the same for the Mi A1 (--device xiaomi-mia1)
├── debian
│   ├── packages-list              packages to install
│   └── rootfs/                    files copied to / as they are
├── dongle
│   └── <board>-gpt-layout.sfdisk  the partitions, for dongles that still have Android
├── kernel
│   ├── config/linux-X.Y.config    kernel configuration, one for each major.minor version
│   ├── dts/<board>.dts            device tree: what hardware the board has
│   ├── dts/overlays/<board>/      small changes to it, merged in by the build
│   │   └── optional/              changes that you can turn on yourself
│   └── stable/SHA256SUMS          checksums of kernel.org's stable patches
├── lk2nd/patches                 our changes to lk2nd, for the Mi A1
├── pipewire
│   ├── README.md                  what it needs, how to install it; also in the tarball
│   ├── patches/                   our changes to PipeWire
│   └── check-codec.c              checks that the build can receive a Bluetooth codec
├── scripts
│   ├── build-kernel.sh            fetch → patch → configure → dtb → compile → package
│   ├── build-debian-rootfs.sh     build → verify → package
│   ├── build-pipewire.sh          fetch → patch → compile → verify → package
│   ├── build-lk1st-bootloader.sh  fetch → compile → sign → package
│   ├── build-lk2nd-bootloader.sh  fetch → compile → package, for the Mi A1
│   ├── dongle-edl-backup.sh       backs up a dongle to your computer
│   ├── edl-utils.sh               shows what is on a dongle; functions for the EDL scripts
│   ├── prepare-edl-images.sh      downloads the builds, and makes the images with your settings
│   └── write-edl-images.sh        writes the images, or a backup, to a dongle
└── .github/workflows              run the build scripts on GitHub
```

The scripts keep everything they download or create out of this repository:

```
~/msm8916-debian-dongle
├── downloads                      builds from GitHub
├── images/<date>-<time>           boot.img, debian-rootfs.img and the bootloader
└── build                          only if you run a build script on your own computer
~/dongle-backups                   backups of your dongles
```

To use other places, set the variables `DONGLE_DIR` and `BACKUP_DIR`.

Every script starts with a description, followed by its settings. They are meant to be read.

## Changing things

Fork this repository to run your own builds, and set `github_repo` in `scripts/prepare-edl-images.sh` to your fork.

| Workflow | Script | Download | Time |
|---|---|---|---|
| `kernel` | `build-kernel.sh` | `kernel-<version>-msm8916` | 15 minutes |
| `debian-rootfs` | `build-debian-rootfs.sh` | `debian-rootfs` | 1 minute |
| `pipewire` | `build-pipewire.sh` | `pipewire-<version>-wireplumber-<version>`, with LDAC | 2 minutes |
| `lk1st-bootloader` | `build-lk1st-bootloader.sh` | `lk1st-bootloader` | 1 minute |
| `lk2nd-bootloader` | `build-lk2nd-bootloader.sh` | `lk2nd-bootloader`, for the Mi A1 | 1 minute |

Start them on the Actions page, or from a terminal:

```bash
gh workflow run kernel.yml
gh workflow run pipewire.yml --ref msm-xiaomi-mia1  # before debian-rootfs, which contains it
gh workflow run debian-rootfs.yml --ref msm-xiaomi-mia1
gh workflow run lk1st-bootloader.yml
gh workflow run lk2nd-bootloader.yml --ref msm-xiaomi-mia1
```

<details>
<summary><b>Add a package or a file to the system</b></summary>

Add the package's name to `debian/packages-list`. Put files into `debian/rootfs/` under the path they have on the
dongle: `debian/rootfs/etc/example.conf` becomes `/etc/example.conf`.

To start a service at boot, add it to `enabled_units` in `scripts/build-debian-rootfs.sh`. Other units are turned off on
the first start, unless their package enables them.
</details>

<details>
<summary><b>Update to a new kernel patch release, such as 7.3.10</b></summary>

1. Find the line for `patch-7.3.10.xz` in <https://cdn.kernel.org/pub/linux/kernel/v7.x/sha256sums.asc> and add it to
   `kernel/stable/SHA256SUMS`.
2. Run the `kernel` workflow with `stable_version` set to `7.3.10`.

The configuration stays the same within a major.minor version.
</details>

<details>
<summary><b>Build a test kernel next to the normal one</b></summary>

Run the `kernel` workflow with `extra_version`, for example:

```bash
gh workflow run kernel.yml --ref msm-xiaomi-mia1 -f soc=msm8953 -f extra_version=-devel-0
```

Its version is then `7.3.10-msm8953-nobara-devel-0`. The kernel, the device trees and the modules all have that name, so
they do not replace those of the normal kernel. `prepare-edl-images.sh` never picks a test kernel by itself. To use one
in an image, set `KERNEL_TARBALL`.
</details>

<details>
<summary><b>Move to a new kernel version, such as 7.4</b></summary>

1. Copy the closest configuration to `kernel/config/linux-7.4.config`.
2. In a checkout of that kernel, run `make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig` on it and review
   the changes.
3. Run the `kernel` workflow with the new `kernel_ref`. Use a commit id rather than a `wip/` branch, because those change.
</details>

<details>
<summary><b>Change the device tree</b></summary>

Leave the board's `.dts` alone and add an overlay with only the change:
`kernel/dts/overlays/<board>/<target>.dtso`. [`battery.dtso`](kernel/dts/overlays/msm8916-hmuf02-v5/battery.dtso) is an
example. The build merges all of a board's overlays into one `.dtb`. Delete an overlay to undo its change.

Overlays in the subfolder `optional/` are not merged. They go to the boot partition as
`dtbs/qcom/<board>-<target>-<version>.dtbo`, and do nothing until you name them in `extlinux.conf`.
</details>

<details>
<summary><b>Add another board</b></summary>

1. Add its device tree as `kernel/dts/<board>.dts`. The kernel build includes every board in that folder.
2. Set `board` and the partition sizes at the top of `scripts/prepare-edl-images.sh`.
   If the board needs other partitions, write a layout file for it in `dongle/`, and set `layout_file` in
   `scripts/write-edl-images.sh`.
3. Set `board_compatible` and `board_device_tree` in `scripts/build-lk1st-bootloader.sh`, if you build the bootloader.
</details>

## Credits

- [msm8916-mainline](https://github.com/msm8916-mainline) for the kernel and the lk1st/lk2nd bootloader
- [qhypstub](https://github.com/msm8916-mainline/qhypstub) by Stephan Gerhold, for the `hyp` partition
- [postmarketOS](https://postmarketos.org) for the firmware loader and the base of the 6.12 kernel configuration
- [OpenStick](https://github.com/OpenStick) for bringing Debian to these dongles

## License

[MIT](LICENSE), with two exceptions:

- The files in `kernel/` are under the Linux kernel's license, GPL-2.0.
- `debian/rootfs/usr/sbin/msm-firmware-loader.sh` is also MIT, but copyright 2022 Nikita Travkin (postmarketOS).

The builds contain Debian's packages, the Linux kernel, lk1st and qhypstub, each under its own license.
