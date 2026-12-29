#!/bin/bash
#
# Build lk2nd for the Xiaomi Mi A1 (xiaomi-mia1, MSM8953): the bootloader that starts
# our kernel there.
#
# Usage: scripts/build-lk2nd-bootloader.sh STEP
#
# The steps, in the order to run them:
#
#   fetch       Download the source of lk2nd, and apply our patches to it.
#   compile     Build two images of lk2nd: the normal one, and one that always
#               stops in its fastboot mode.
#   package     Check the results and write their checksums.
#
# The results are in ~/msm8953-debian-tissot/build/lk2nd-bootloader/dist/. The
# lk2nd-bootloader workflow on GitHub runs these same steps.
#
# lk2nd and lk1st come from the same source, but they are used differently:
#
#   - lk1st (build-lk1st-bootloader.sh) replaces the factory bootloader of the
#     MSM8916 dongle in its "aboot" partition, and must carry a signature.
#   - lk2nd is started by the factory bootloader of the Mi A1, which is unlocked.
#     It goes to the "boot_a" or "boot_b" partition, as an Android boot image,
#     and needs no signature. It finds out by itself which phone it is on.
#
# The two images:
#
#   lk2nd-msm8953-<version>-nobara.img    Starts the kernel named in
#                                         /extlinux/extlinux.conf. This is the one
#                                         to use once the system is installed.
#   lk2nd-msm8953-<version>-nobara-fastboot.img
#                                         Always stops in fastboot, and never
#                                         tries to start anything. For a board
#                                         that has no /boot partition yet.
#
# Why the second one: when the normal lk2nd finds no extlinux.conf, it tries to
# start an Android image instead, and if there is none, it marks its own slot
# "unbootable" in the partition table. After that, the factory bootloader no
# longer starts it. The fastboot image skips all of this.
#
# WARNING: with a bad lk2nd the board stops before Linux. It can be repaired in
# EDL mode, or from the factory fastboot. This script only builds. It never
# writes to a board.

# Stop at the first error, also inside functions and pipes, and treat unset
# variables as errors.
set -Eeuo pipefail

# When a command fails, say which one and where.
trap 'echo "ERROR: line $LINENO failed: $BASH_COMMAND" >&2' ERR


# ------------------------------------------------------------------------------
# Settings
#
# Each one can be set as an environment variable of the same name. The workflow
# does that. The value after ":-" is the default.
# ------------------------------------------------------------------------------

# The version of lk2nd to build: a tag of the lk2nd repository, such as 23.1
LK2ND_VERSION=${LK2ND_VERSION:-23.1}

# The commit that this tag must point to. A tag can be moved, a commit cannot
# change. Empty means: do not check.
LK2ND_COMMIT=${LK2ND_COMMIT-e9c8b21735c13dd7ace808b1e35451638f0a0c6d}

# The number in the version name, as in 23.1-1-nobara. It is not in the files'
# names.
BUILD_NUMBER=${BUILD_NUMBER:-1}

# The compiler's name starts with this: arm-none-eabi-gcc. lk2nd is a 32-bit
# program, so this is not the compiler that builds the kernel.
COMPILER_PREFIX=${COMPILER_PREFIX:-arm-none-eabi-}

# 1: switch off the splash that the factory bootloader shows, for a board without
# a display. Linux does not know about that splash when its device tree has no
# display: it stays on, and makes RAM about 30 times slower once Linux switches
# off the bus it is read through.
# 0: leave the splash alone and use it for lk2nd's own menu, as lk2nd normally
# does. For a board with a display.
STOP_SPLASH=${STOP_SPLASH:-1}


# ------------------------------------------------------------------------------
# Sources
# ------------------------------------------------------------------------------

# msm8953-mainline/lk2nd is archived. Its README sends users here.
lk2nd_repo=https://github.com/msm8916-mainline/lk2nd.git

# Our changes to lk2nd, applied in the order of their names. They change nothing
# until an option turns them on.
patch_dir=$(realpath "$(dirname "$0")/../lk2nd/patches")


# ------------------------------------------------------------------------------
# The board
# ------------------------------------------------------------------------------

# lk2nd's build target for this chip
lk2nd_target=lk2nd-msm8953

# lk2nd recognises the Mi A1 by this part of the factory bootloader's name, which
# is MSM8953_TISSOT2.0_... on our board.
board_compatible=xiaomi,tissot
board_bootloader_match='*TISSOT*'

# Through lk2nd, "fastboot flash boot" writes 512 KiB into the partition, so
# that lk2nd itself is kept. lk2nd must therefore fit into those 512 KiB.
lk2nd_max_bytes=$((512 * 1024))

# Since lk2nd 21, other MSM8953 phones hang at the first screen when the image
# has the old Qualcomm device tree list ("QCDT"). postmarketOS builds without it,
# and so do we. Empty means: none.
qcdt_dtbs=""


# ------------------------------------------------------------------------------
# Directories and files
# ------------------------------------------------------------------------------

# Everything we create goes here, outside of the repository. The workflow sets
# OUTPUT_DIR to another place.
xiaomi_mia1_dir=${XIAOMI_MIA1_DIR:-$HOME/msm8953-debian-tissot}
output_dir=$(realpath --canonicalize-missing "${OUTPUT_DIR:-$xiaomi_mia1_dir/build/lk2nd-bootloader}")

lk2nd_dir=$output_dir/lk2nd                 # the source of lk2nd
results_dir=$output_dir/dist                # the finished files

# lk2nd's own build directories, one for each image. lk2nd also copies a file
# "emmc_appsboot.mbn" two directories above the one we name, as in Android's
# build tree. So we name a directory two levels deep, to keep that copy in
# $output_dir/normal or $output_dir/fastboot. We do not use it.
normal_build_dir=$output_dir/normal/build/out
fastboot_build_dir=$output_dir/fastboot/build/out

# What lk2nd's own build creates
built_image_name=build-$lk2nd_target/lk2nd.img

# The names that lk2nd shows as its version: they have the build number, so
# that "fastboot getvar version-bootloader" tells two builds apart.
version_name=$LK2ND_VERSION-$BUILD_NUMBER-nobara
fastboot_version_name=$version_name-fastboot

# The files to flash. Their names leave the build number out.
normal_image=$results_dir/lk2nd-msm8953-$LK2ND_VERSION-nobara.img
fastboot_image=$results_dir/lk2nd-msm8953-$LK2ND_VERSION-nobara-fastboot.img

# What lk2nd prints when it was built to stop in fastboot
fastboot_message="Fastboot mode was forced with compile-time flag."

# What lk2nd prints when it was built with STOP_SPLASH=1
stop_splash_message="Continuous splash stopped"


# ------------------------------------------------------------------------------
# Helper functions
# ------------------------------------------------------------------------------

# Print an error message and stop.
die() {
	echo "ERROR: $*" >&2
	exit 1
}

# Stop if a setting has a value we do not expect.
# Usage: check_setting NAME PATTERN       (the pattern is a regular expression)
check_setting() {
	local name=$1
	local pattern=$2
	local value=${!name}        # the value of the variable whose name is in $name

	if [[ ! $value =~ ^($pattern)$ ]]; then
		die "bad $name: '$value'"
	fi
}

# Download one tag or commit of a git repository, without its history.
# Usage: download_source REPOSITORY TAG_OR_COMMIT DIRECTORY
download_source() {
	local repository=$1
	local wanted=$2
	local directory=$3

	rm -rf "$directory"
	git init --quiet "$directory"
	git -C "$directory" fetch --quiet --depth 1 "$repository" "$wanted"
	git -C "$directory" checkout --quiet FETCH_HEAD
	echo "$repository: $(git -C "$directory" rev-parse HEAD)"
}

# Stop if a file does not contain a text that must be in it.
# Usage: check_contains FILE TEXT
check_contains() {
	local file=$1
	local text=$2

	if ! grep --quiet --text --fixed-strings -- "$text" "$file"; then
		die "'$text' is missing in $(basename "$file")"
	fi
}

# The opposite: stop if a file contains a text that must not be in it.
# Usage: check_not_contains FILE TEXT
check_not_contains() {
	local file=$1
	local text=$2

	if grep --quiet --text --fixed-strings -- "$text" "$file"; then
		die "'$text' must not be in $(basename "$file")"
	fi
}

# Print a 32-bit number from a file, at a byte offset. Android boot images store
# their numbers with the lowest byte first, as does od on this processor.
# Usage: read_number FILE OFFSET
read_number() {
	od --address-radix=n --format=u4 --skip-bytes="$2" --read-bytes=4 "$1" | tr -d ' '
}

# Stop if a file is not the kind of image that the factory bootloader starts: an
# Android boot image, version 0, with 2048-byte pages, small enough for lk2nd's
# part of the boot partition. The field at byte 40 is the header version in
# newer images, and the size of a QCDT list in Qualcomm's: it must be 0 here.
# Usage: check_boot_image FILE
check_boot_image() {
	local file=$1
	local file_bytes

	file_bytes=$(stat --format=%s "$file")
	if [ "$file_bytes" -gt "$lk2nd_max_bytes" ]; then
		die "$(basename "$file") has $file_bytes bytes, more than $lk2nd_max_bytes"
	fi
	if [ "$(head --bytes=8 "$file")" != "ANDROID!" ]; then
		die "$(basename "$file") is not an Android boot image"
	fi
	if [ "$(read_number "$file" 36)" != 2048 ]; then
		die "$(basename "$file") does not have 2048-byte pages"
	fi
	if [ "$(read_number "$file" 40)" != 0 ]; then
		die "$(basename "$file") has a QCDT list or a newer header"
	fi
}


# ------------------------------------------------------------------------------
# Step: fetch
# ------------------------------------------------------------------------------

fetch() {
	local commit
	local patch

	mkdir -p "$output_dir"
	download_source "$lk2nd_repo" "refs/tags/$LK2ND_VERSION" "$lk2nd_dir"

	commit=$(git -C "$lk2nd_dir" rev-parse HEAD)
	if [ -n "$LK2ND_COMMIT" ] && [ "$commit" != "$LK2ND_COMMIT" ]; then
		die "tag $LK2ND_VERSION is commit $commit, not $LK2ND_COMMIT"
	fi

	for patch in "$patch_dir"/*.patch; do
		echo "Our change: $(basename "$patch")"
		git -C "$lk2nd_dir" apply "$patch"
	done
}


# ------------------------------------------------------------------------------
# Step: compile
# ------------------------------------------------------------------------------

compile() {
	rm -rf "$output_dir/normal" "$output_dir/fastboot" "$results_dir"
	mkdir -p "$normal_build_dir" "$fastboot_build_dir" "$results_dir"

	build_lk2nd "$normal_build_dir" "$version_name" 0
	cp "$normal_build_dir/$built_image_name" "$normal_image"

	build_lk2nd "$fastboot_build_dir" "$fastboot_version_name" 1
	cp "$fastboot_build_dir/$built_image_name" "$fastboot_image"

	ls -l "$normal_image" "$fastboot_image"
}

# Run lk2nd's own build once.
# Usage: build_lk2nd BUILD_DIRECTORY VERSION_NAME FORCE_FASTBOOT(0|1)
build_lk2nd() {
	local build_dir=$1
	local name=$2
	local force_fastboot=$3

	make \
		-C "$lk2nd_dir" \
		-j "$(nproc)" \
		BOOTLOADER_OUT="$build_dir" \
		TOOLCHAIN_PREFIX="$COMPILER_PREFIX" \
		LK2ND_QCDTBS="$qcdt_dtbs" \
		LK2ND_FORCE_FASTBOOT="$force_fastboot" \
		LK2ND_STOP_SPLASH="$STOP_SPLASH" \
		LK2ND_VERSION="$name" \
		"$lk2nd_target"
}


# ------------------------------------------------------------------------------
# Step: package
# ------------------------------------------------------------------------------

package() {
	check_lk2nd "$normal_image" "$version_name"
	check_not_contains "$normal_image" "$fastboot_message"

	check_lk2nd "$fastboot_image" "$fastboot_version_name"
	check_contains "$fastboot_image" "$fastboot_message"

	add_build_information

	cd "$results_dir"
	sha256sum -- *.img SOURCE > SHA256SUMS
	ls -l
	cat SOURCE SHA256SUMS
}

# Look for mistakes that would leave the board without a working lk2nd. This
# cannot prove that it starts: only the board can.
# Usage: check_lk2nd FILE VERSION_NAME
check_lk2nd() {
	local file=$1
	local name=$2

	check_boot_image "$file"
	check_contains "$file" "$name"
	check_contains "$file" "$board_compatible"          # it knows the Mi A1
	check_contains "$file" "$board_bootloader_match"    # and how to recognise it
	check_contains "$file" "extlinux"                   # it can read our boot partition
	if [ "$STOP_SPLASH" = 1 ]; then
		check_contains "$file" "$stop_splash_message"
	else
		check_not_contains "$file" "$stop_splash_message"
	fi

	echo "lk2nd is fine: $name"
}

# Write down what the images were built from.
add_build_information() {
	{
		echo "lk2nd:     $lk2nd_repo"
		echo "           $LK2ND_VERSION ($(git -C "$lk2nd_dir" rev-parse HEAD))"
		echo "Patches:   $(cd "$patch_dir" && echo *.patch)"
		echo "Splash:    STOP_SPLASH=$STOP_SPLASH"
		echo "Target:    $lk2nd_target, LK2ND_QCDTBS=\"$qcdt_dtbs\""
		echo "Board:     $board_compatible"
		echo "Compiler:  $("${COMPILER_PREFIX}gcc" --version | head -n 1)"
		echo "dtc:       $(dtc --version | head -n 1)"
	} > "$results_dir/SOURCE"
}


# ------------------------------------------------------------------------------
# Start here
# ------------------------------------------------------------------------------

check_setting LK2ND_VERSION '[0-9]+\.[0-9]+(\.[0-9]+)?'
check_setting LK2ND_COMMIT '([0-9a-f]{40})?'
check_setting BUILD_NUMBER '[0-9]+'
check_setting STOP_SPLASH '[01]'

case ${1:-} in
	fetch)   fetch ;;
	compile) compile ;;
	package) package ;;
	*)       die "usage: $0 fetch|compile|package" ;;
esac
