#!/bin/bash
#
# Build lk1st, the bootloader of the MSM8916 dongle, and qhypstub, a small program
# that runs before it.
#
# Usage: scripts/build-lk1st-bootloader.sh STEP
#
# The steps, in the order to run them:
#
#   fetch       Download the sources of lk1st, qhypstub and the signing tool.
#   compile     Build lk1st for our board, and qhypstub.
#   sign        Add the test signature that the dongle's firmware expects.
#   package     Check the result and write its checksums.
#
# The results are in ~/msm8916-debian-dongle/build/lk1st-bootloader/dist/. The
# lk1st-bootloader workflow on GitHub runs these same steps.
#
# lk1st and lk2nd come from the same source. lk1st replaces the bootloader in the
# "aboot" partition. lk2nd would be started by the factory bootloader instead.
#
# qhypstub goes to the "hyp" partition. It replaces a program of Qualcomm that keeps
# the processor's virtualization features for itself, and leaves them to Linux. Only
# a dongle that still has Android needs it: our Debian dongles have it already.
#
# WARNING: with a bad bootloader the dongle does not start, and can only be
# repaired in EDL mode. The same is true for qhypstub. Keep a backup of the
# partitions that worked. This script only builds. It never writes to a dongle.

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

# The version of lk1st to build: a tag of the lk2nd repository, such as 23.1
LK1ST_VERSION=${LK1ST_VERSION:-23.1}

# The commit that this tag must point to. A tag can be moved, a commit cannot
# change. Empty means: do not check.
LK1ST_COMMIT=${LK1ST_COMMIT-e9c8b21735c13dd7ace808b1e35451638f0a0c6d}

# The number in the version name, as in 23.1-1-nobara. It is not in the file's
# name.
BUILD_NUMBER=${BUILD_NUMBER:-1}

# The compiler's name starts with this: arm-none-eabi-gcc. The bootloader is a
# 32-bit program, so this is not the compiler that builds the kernel.
COMPILER_PREFIX=${COMPILER_PREFIX:-arm-none-eabi-}

# The same for qhypstub, which is a 64-bit program: aarch64-linux-gnu-as. It only
# needs an assembler and a linker.
ASSEMBLER_PREFIX=${ASSEMBLER_PREFIX:-aarch64-linux-gnu-}


# ------------------------------------------------------------------------------
# Sources
# ------------------------------------------------------------------------------

lk1st_repo=https://github.com/msm8916-mainline/lk2nd.git

# qhypstub has no releases, so we name a commit. This one is from October 2022 and
# runs on our dongles.
qhypstub_repo=https://github.com/msm8916-mainline/qhypstub.git
qhypstub_commit=fca3c513b6fb5e5b8fabae21dac1f4a5c0b51bc6

# qtestsign adds a signature made with a public test key. It only works on
# dongles that do not insist on a signature of the manufacturer.
qtestsign_repo=https://github.com/msm8916-mainline/qtestsign.git
qtestsign_commit=0eef3b552b1ada848f22bad38ab2e40407307c5b


# ------------------------------------------------------------------------------
# The dongle
# ------------------------------------------------------------------------------

# The HMUF02 is based on the UZ801 v3, and lk1st knows that board. A bootloader
# in the aboot partition cannot find out which board it is on, so the board is
# fixed when it is built.
board_compatible=yiming,uz801-v3

# The file in lk1st's source that describes this board, and similar ones.
board_device_tree=msm8916-512mb-mtp.dtb

# The sizes of the two partitions.
aboot_partition_bytes=$((1024 * 1024))
hyp_partition_bytes=$((512 * 1024))


# ------------------------------------------------------------------------------
# Directories and files
# ------------------------------------------------------------------------------

# Everything we create goes here, outside of the repository. The workflow sets
# OUTPUT_DIR to another place.
dongle_dir=${DONGLE_DIR:-$HOME/msm8916-debian-dongle}
output_dir=$(realpath --canonicalize-missing "${OUTPUT_DIR:-$dongle_dir/build/lk1st-bootloader}")

lk1st_dir=$output_dir/lk2nd                 # the source of lk1st
qhypstub_dir=$output_dir/qhypstub           # the source of qhypstub
qtestsign_dir=$output_dir/qtestsign         # the signing tool
results_dir=$output_dir/dist                # the finished files

# What lk1st's own build creates. Despite its name, this file is not signed yet.
unsigned_bootloader=$lk1st_dir/build-lk1st-msm8916/emmc_appsboot.mbn

# What qhypstub's own build creates
unsigned_qhypstub=$qhypstub_dir/qhypstub.elf

# The name that lk1st shows as its version, and the file to flash.
version_name=$LK1ST_VERSION-$BUILD_NUMBER-nobara
signed_bootloader=$results_dir/lk1st-msm8916-hmuf02-v5-$LK1ST_VERSION-nobara.mbn

# qhypstub is the same for all boards with this chip.
signed_qhypstub=$results_dir/qhypstub-msm8916.mbn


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

# Stop if a file is too big for its partition, or is not the kind of program that
# the dongle's firmware loads there: an ELF file for 32 or 64 bits.
# Usage: check_program FILE PARTITION_BYTES 32|64
check_program() {
	local file=$1
	local partition_bytes=$2
	local bits=$3
	local file_bytes
	local file_start
	local wanted_start

	file_bytes=$(stat --format=%s "$file")
	if [ "$file_bytes" -gt "$partition_bytes" ]; then
		die "$(basename "$file") has $file_bytes bytes, too many for its partition"
	fi

	# ELF files start with the byte 7f, the letters ELF, and a 1 for 32-bit or a 2
	# for 64-bit.
	case $bits in
		32) wanted_start=7f454c4601 ;;
		64) wanted_start=7f454c4602 ;;
	esac
	file_start=$(head --bytes=5 "$file" | od -An -tx1 | tr -d ' \n')
	if [ "$file_start" != "$wanted_start" ]; then
		die "$(basename "$file") is not a $bits-bit ELF file"
	fi
}


# ------------------------------------------------------------------------------
# Step: fetch
# ------------------------------------------------------------------------------

fetch() {
	local commit

	mkdir -p "$output_dir"
	download_source "$lk1st_repo" "refs/tags/$LK1ST_VERSION" "$lk1st_dir"
	download_source "$qhypstub_repo" "$qhypstub_commit" "$qhypstub_dir"
	download_source "$qtestsign_repo" "$qtestsign_commit" "$qtestsign_dir"

	commit=$(git -C "$lk1st_dir" rev-parse HEAD)
	if [ -n "$LK1ST_COMMIT" ] && [ "$commit" != "$LK1ST_COMMIT" ]; then
		die "tag $LK1ST_VERSION is commit $commit, not $LK1ST_COMMIT"
	fi
}


# ------------------------------------------------------------------------------
# Step: compile
# ------------------------------------------------------------------------------

compile() {
	make \
		-C "$lk1st_dir" \
		-j "$(nproc)" \
		TOOLCHAIN_PREFIX="$COMPILER_PREFIX" \
		LK2ND_BUNDLE_DTB="$board_device_tree" \
		LK2ND_COMPATIBLE="$board_compatible" \
		LK2ND_VERSION="$version_name" \
		lk1st-msm8916

	make -C "$qhypstub_dir" CROSS_COMPILE="$ASSEMBLER_PREFIX" qhypstub.elf

	ls -l "$unsigned_bootloader" "$unsigned_qhypstub"
}


# ------------------------------------------------------------------------------
# Step: sign
# ------------------------------------------------------------------------------

sign() {
	rm -rf "$results_dir"
	mkdir -p "$results_dir"

	# "aboot" and "hyp" are kinds of firmware. They become part of the signature.
	python3 "$qtestsign_dir/qtestsign.py" \
		aboot "$unsigned_bootloader" \
		--output "$signed_bootloader"
	python3 "$qtestsign_dir/qtestsign.py" \
		hyp "$unsigned_qhypstub" \
		--output "$signed_qhypstub"
}


# ------------------------------------------------------------------------------
# Step: package
# ------------------------------------------------------------------------------

package() {
	check_bootloader
	check_qhypstub
	add_qhypstub_source
	add_build_information

	cd "$results_dir"
	sha256sum -- *.mbn SOURCE qhypstub-source/* > SHA256SUMS
	ls -l
	cat SOURCE SHA256SUMS
}

# Look for mistakes that would leave a dongle without a working bootloader. This
# cannot prove that it starts: only a dongle can.
check_bootloader() {
	check_program "$signed_bootloader" "$aboot_partition_bytes" 32
	check_contains "$signed_bootloader" "$version_name"
	check_contains "$signed_bootloader" "$board_compatible"
	check_contains "$signed_bootloader" "extlinux"            # it can read our boot partition
	check_contains "$signed_bootloader" "qtestsign Root CA"   # it has the test signature

	echo "The bootloader is fine: $version_name"
}

check_qhypstub() {
	check_program "$signed_qhypstub" "$hyp_partition_bytes" 64
	check_contains "$signed_qhypstub" "qhypstub"
	check_contains "$signed_qhypstub" "qtestsign Root CA"

	echo "qhypstub is fine"
}

# The license of qhypstub, GPL-2.0, says that whoever gets the program must also get
# its source and the license. Both are tiny, so they go into the download.
add_qhypstub_source() {
	mkdir "$results_dir/qhypstub-source"
	cp "$qhypstub_dir"/{qhypstub.s,qhypstub.ld,Makefile,COPYING} "$results_dir/qhypstub-source/"
}

# Write down what the two programs were built from.
add_build_information() {
	{
		echo "lk1st:     $lk1st_repo"
		echo "           $LK1ST_VERSION ($(git -C "$lk1st_dir" rev-parse HEAD))"
		echo "qhypstub:  $qhypstub_repo"
		echo "           $(git -C "$qhypstub_dir" rev-parse HEAD)"
		echo "qtestsign: $qtestsign_repo"
		echo "           $(git -C "$qtestsign_dir" rev-parse HEAD)"
		echo "Board:     $board_compatible"
		echo "Compiler:  $("${COMPILER_PREFIX}gcc" --version | head -n 1)"
		echo "Assembler: $("${ASSEMBLER_PREFIX}as" --version | head -n 1)"
	} > "$results_dir/SOURCE"
}


# ------------------------------------------------------------------------------
# Start here
# ------------------------------------------------------------------------------

check_setting LK1ST_VERSION '[0-9]+\.[0-9]+(\.[0-9]+)?'
check_setting LK1ST_COMMIT '([0-9a-f]{40})?'
check_setting BUILD_NUMBER '[0-9]+'

case ${1:-} in
	fetch)   fetch ;;
	compile) compile ;;
	sign)    sign ;;
	package) package ;;
	*)       die "usage: $0 fetch|compile|sign|package" ;;
esac
