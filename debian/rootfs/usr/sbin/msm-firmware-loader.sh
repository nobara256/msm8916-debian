#!/bin/sh
# SPDX-License-Identifier: MIT
# Copyright (c) 2022 Nikita Travkin

#
# This script is responsible for loading firmware blobs from firmware
# partitions on qcom devices. It will make a dir in tmp, mount all of the
# interesting partitions there and then symlink blobs to a single dir that can
# be then provided to the kernel. (At this time only single additional
# directory can be provided)
#
# This script attempts to load everything at runtime and be as generic
# as possible between the target devices: It should allow a single rootfs
# to be used on multiple different devices as long as all the blobs
# are present on dedicated partitions.
# (Usually the case, Samsung devices ship all blobs, other devices may miss
# venus but that still allows for WiFi and modem to work)
#
# From postmarketOS; the steps after "Set the new custom firmware path" were
# added for this dongle by the OpenStick image; ab_get_slot, blockdev --setro and
# noload were added for our boards.
#
# msm-firmware-loader.service runs it once per boot, as root. Step by step:
#   1. Mount a tmpfs (a filesystem in RAM) on $BASEDIR, with two directories:
#        mnt/<partition>/   the firmware partitions, mounted read-only
#        target/            links to all firmware files, in one place
#   2. Mount the partitions from FW_PARTITIONS.
#   3. Fill target/ with links, and add the names and subdirectories that
#      different kernel versions expect.
#   4. Tell the kernel to look for firmware in target/.
#   5. Copy the Wi-Fi calibration file to /lib/firmware as well, start the
#      processors that are still off, and reload the Wi-Fi driver.
#
# Shell notation used below:
#   ${name##*/}   the value without everything up to the last "/"
#   ${name%.*}    the value without the last "." and what follows
#   cmd || :      carry on if cmd fails (":" does nothing, successfully)
#   continue 2    go on with the next round of the outer of two loops
#

# Get the slot suffix for A/B devices.
# https://source.android.com/docs/core/architecture/bootloader/updating#slots
# On non-A/B devices the return value will be empty.
#
# Changed for our boards: the kernel command line comes first, then qbootctl,
# and qbootctl only where a partition boot_a exists. lk2nd's extlinux boot does
# not add androidboot.slot_suffix. qbootctl finds the partitions in
# /dev/disk/by-partlabel, which udev makes, and this script runs before udev:
# without those links qbootctl answers "_a" whatever the active slot is. So the
# links are made here for that one call, and removed again.
ab_get_slot() {
	ab_slot_suffix=$(grep -o 'androidboot\.slot_suffix=..' /proc/cmdline |  cut -d "=" -f2) || :
	if [ -z "$ab_slot_suffix" ] && command -v qbootctl > /dev/null &&
		grep -qx 'PARTNAME=boot_a' /sys/block/mmcblk*/mmcblk*p*/uevent
	then
		ab_links=/dev/disk/by-partlabel
		ab_made_links=
		if ! [ -d "$ab_links" ]; then
			ab_made_links=yes
			mkdir -p "$ab_links"
			for ab_part in /sys/block/mmcblk*/mmcblk*p*; do
				ab_name="$(sed -n 's/^PARTNAME=//p' "$ab_part"/uevent)"
				ab_dev="$(sed -n 's/^DEVNAME=//p' "$ab_part"/uevent)"
				if [ -n "$ab_name" ] && ! [ -e "$ab_links/$ab_name" ]; then
					ln -s "../../$ab_dev" "$ab_links/$ab_name"
				fi
			done
		fi
		ab_slot_suffix=$(qbootctl -a | grep -o 'Active slot: ..' | cut -d ":" -f2 | xargs) || :
		if [ -n "$ab_made_links" ]; then
			rm -f "$ab_links"/*
			rmdir "$ab_links"
		fi
	fi
	echo "$ab_slot_suffix"
}

# Configurations:

# List of partitions to be mounted and inspected for blobs.
FW_PARTITIONS="
	apnhlos
	bluetooth
	modem$(ab_get_slot)
	persist
"

# Base directory to be used to unfold the partitions into.
BASEDIR="/lib/firmware/msm-firmware-loader"

# Preparations:

# This script is intended to run before udev. This means that writeable fs
# may not be available yet. Since this script only creates symlinks, it
# uses tmpfs to work around the early-run limitations as well as to reduce
# disk wear slightly.
mount -o mode=755,nodev,noexec,nosuid -t tmpfs none "$BASEDIR"

mkdir "$BASEDIR/mnt"
mkdir "$BASEDIR/target"

# Scanning and mounting partitions we're interested in:

# /dev/disk/by-partlabel symlinks don't exist yet, scan sysfs for names instead
for part in /sys/block/mmcblk*/mmcblk*p*
do
	DEVNAME="$(grep DEVNAME "$part"/uevent | sed 's/DEVNAME=//g')"
	PARTNAME="$(grep PARTNAME "$part"/uevent | sed 's/PARTNAME=//g')"

	# True if PARTNAME occurs in FW_PARTITIONS: then "##" removes the whole
	# list and nothing is left
	if [ -z "${FW_PARTITIONS##*"$PARTNAME"*}" ] && [ -n "$PARTNAME" ]
	then
		mkdir "$BASEDIR/mnt/$PARTNAME"

		# Added for our boards: make the partition read-only in the kernel
		# first. "mount -o ro" alone still lets ext4 replay an unfinished
		# journal, which writes. These partitions hold the board's calibration
		# and firmware, and nothing here may change them. With an unfinished
		# journal the mount then fails. "noload" makes ext4 ignore the journal:
		# it reads the files as they are, and the partition stays unchanged.
		blockdev --setro "/dev/$DEVNAME"
		mount -o ro,nodev,noexec,nosuid \
			"/dev/$DEVNAME" "$BASEDIR/mnt/$PARTNAME" 2>/dev/null ||
		mount -t ext4 -o ro,noload,nodev,noexec,nosuid \
			"/dev/$DEVNAME" "$BASEDIR/mnt/$PARTNAME" || :
	fi
done

# Linking blobs from all partitions:

# Backup the preselected path, link all of the installed blobs.
# This is needed for devices that require blobs either not present
# on the partitions (e.g. venus on many msm8916 devices) or if
# the device has secure-boot disabled and can run newer blobs.
EXTRA_PATH="$(cat /sys/module/firmware_class/parameters/path)"

if [ -d "$EXTRA_PATH" ]
then
	for blob in "$EXTRA_PATH"/*
	do
		if ! [ -e "$blob" ]; then break; fi
		ln -s "$blob" "$BASEDIR/target/$(basename "$blob")"
	done
fi

# Scan through mounted partitions and symlink all of the blobs.
# This loop ignores blobs with names already present in the
# target to allow preinstalled blobs to override ones in the partitions.
for blob in "$BASEDIR"/mnt/*/image/*
do
	# Firmware comes in pieces: wcnss.mdt, wcnss.b00, wcnss.b01, ...
	# BLOBBASE is the common part, "wcnss"
	BLOBBASE="${blob##*/}"
	BLOBBASE="${BLOBBASE%.*}"

	# Skip blob prefix if it's already present.
	for prefix in "$BASEDIR/target/$BLOBBASE."*
	do
		if [ -e "$prefix" ]; then continue 2; fi
	done

	for part in "$BASEDIR"/mnt/*/image/"$BLOBBASE"*
	do
		ln -s "$part" "$BASEDIR/target/$(basename "$part")"
	done
done

# WCNSS_qcom_wlan_nv.bin is the Wi-Fi calibration data of this very device.
# It is on the persist partition, outside the image/ directory searched above.
if [ -f "$BASEDIR"/mnt/persist/WCNSS_qcom_wlan_nv.bin ]
then
	ln -s "$BASEDIR"/mnt/persist/WCNSS_qcom_wlan_nv.bin "$BASEDIR"/target/WCNSS_qcom_wlan_nv.bin
fi

# Fixup the directory structure:

# venus (video encoder/decoder) blobs are expected to be in a subdir.
# Re-link the blobs if the venus firmware wasn't already preinstalled.
# Different platforms expect firmware in different subdirs
# (as in linux-firmware-qcom) so the venus dir is duplicated multiple times
# under possible names for the script to be generic without complex detection.

if [ -f "$BASEDIR/target/venus.mdt" ] && ! [ -d "$BASEDIR/target/qcom" ]
then
	mkdir -p "$BASEDIR/target/qcom/venus-x"
	for part in "$BASEDIR"/target/venus.*
	do
		ln -s "$part" "$BASEDIR/target/qcom/venus-x/$(basename "$part")"
	done
fi

VENUS_DIRS="
	venus-1.8
	venus-3.0
	venus-4.2
	venus-4.4
	venus-5.2
	venus-5.4
	vpu-1.0
	vpu-2.0
"

for vdir in $VENUS_DIRS
do
	if ! [ -d "$BASEDIR/target/qcom/$vdir" ] && [ -f "$BASEDIR/target/venus.mdt" ]
	then
		ln -s "$BASEDIR/target/qcom/venus-x" \
			"$BASEDIR/target/qcom/$vdir"
	fi
done

# WCNSS_qcom_wlan_nv.bin needs to be relocated too
if [ -h "$BASEDIR"/target/WCNSS_qcom_wlan_nv.bin ]
then
	if ! [ -f "$BASEDIR"/target/wlan/prima/WCNSS_qcom_wlan_nv.bin ]
	then
		mkdir -p "$BASEDIR"/target/wlan/prima
		ln -s "$BASEDIR"/target/WCNSS_qcom_wlan_nv.bin "$BASEDIR"/target/wlan/prima/
	fi
fi

# Devices with ath10k wcn3990 wifi/bt have bluetooth firmware on a separate
# "bluetooth" partition. Files from it need to be placed into qca/ subdir.
# Check if bluetooth partition was mounted, and if so, link files into qca/
if [ -d "$BASEDIR"/mnt/bluetooth ]
then
	mkdir -p "$BASEDIR"/target/qca
	for btblob in "$BASEDIR"/mnt/bluetooth/image/*
	do
		ln -s "$btblob" "$BASEDIR"/target/qca/
	done
fi

# Some kernel versions expect .mbn instead of legacy .mdt
# Symlink these files together, the kernel can autodetect the type.
find "$BASEDIR"/target/ \
	-name '*.mdt' \
	-exec sh -c 'ln -s $0 ${0%.mdt}.mbn' {} \;

# Set the new custom firmware path:
# (the kernel searches this directory before /lib/firmware)
printf "%s" "$BASEDIR/target" > /sys/module/firmware_class/parameters/path

# Additions for this dongle:

# Also copy the Wi-Fi calibration data to /lib/firmware, the kernel's normal
# place, for drivers that do not find it through the custom path. Errors are
# ignored, because / may still be read-only this early in the boot.
mkdir -p /lib/firmware/wlan/prima 2>/dev/null || :
if [ -f "$BASEDIR/target/WCNSS_qcom_wlan_nv.bin" ]; then
	cp -f "$BASEDIR/target/WCNSS_qcom_wlan_nv.bin" /lib/firmware/wlan/prima/ 2>/dev/null || :
	cp -f "$BASEDIR/target/WCNSS_qcom_wlan_nv.bin" /lib/firmware/ 2>/dev/null || :
fi

# Start the remote processors that are off. The Wi-Fi and Bluetooth chip is
# one: it has its own processor, which needs the firmware linked above.
for rproc in /sys/class/remoteproc/remoteproc*
do
	if [ -f "$rproc/state" ]; then
		state="$(cat "$rproc/state" 2>/dev/null)"
		if [ "$state" = "offline" ]; then
			echo start > "$rproc/state" 2>/dev/null || :
		fi
	fi
done

# Reload the Wi-Fi drivers, in case they were loaded before the firmware was
# there. qcom_wcnss_pil starts the chip, wcn36xx is the network driver on top.
modprobe -r wcn36xx 2>/dev/null || :
modprobe -r qcom_wcnss_pil 2>/dev/null || :
modprobe qcom_wcnss_pil 2>/dev/null || :
modprobe wcn36xx 2>/dev/null || :
