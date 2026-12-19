#!/bin/bash
#
# Build lk1st, the bootloader of the MSM8916 dongle.
#
# Usage: scripts/build-lk1st-bootloader.sh STEP
#
# The steps, in the order to run them:
#
#   fetch       Download the source of lk1st and of the signing tool.
#   compile     Build lk1st for our board.
#   sign        Add the test signature that the dongle's firmware expects.
#   package     Check the result and write its checksums.
#
# The results are in out/bootloader/dist/. The lk1st-bootloader workflow on
# GitHub runs these same steps.
#
# lk1st and lk2nd come from the same source. lk1st replaces the bootloader in the
# "aboot" partition. lk2nd would be started by the factory bootloader instead.
#
# WARNING: with a bad bootloader the dongle does not start, and can only be
# repaired in EDL mode. Keep a backup of the aboot partition that worked. This
# script only builds. It never writes to a dongle.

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

# The number at the end of the version name, as in 23.1-nobara-1.
BUILD_NUMBER=${BUILD_NUMBER:-1}

# The compiler's name starts with this: arm-none-eabi-gcc. The bootloader is a
# 32-bit program, so this is not the compiler that builds the kernel.
COMPILER_PREFIX=${COMPILER_PREFIX:-arm-none-eabi-}


# ------------------------------------------------------------------------------
# Sources
# ------------------------------------------------------------------------------

lk1st_repo=https://github.com/msm8916-mainline/lk2nd.git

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

# The size of the aboot partition.
aboot_partition_bytes=$((1024 * 1024))


# ------------------------------------------------------------------------------
# Directories and files
# ------------------------------------------------------------------------------

repo_dir=$(cd "$(dirname "$0")/.." && pwd)
output_dir=${OUTPUT_DIR:-$repo_dir/out/bootloader}

lk1st_dir=$output_dir/lk2nd                 # the source of lk1st
qtestsign_dir=$output_dir/qtestsign         # the signing tool
results_dir=$output_dir/dist                # the finished files

# What lk1st's own build creates. Despite its name, this file is not signed yet.
unsigned_bootloader=$lk1st_dir/build-lk1st-msm8916/emmc_appsboot.mbn

# The name that lk1st shows as its version, and the file to flash.
version_name=$LK1ST_VERSION-nobara-$BUILD_NUMBER
signed_bootloader=$results_dir/lk1st-msm8916-hmuf02-v5-$version_name.mbn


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

# Stop if the bootloader does not contain a text that must be in it.
# Usage: check_contains TEXT
check_contains() {
	local text=$1

	if ! grep --quiet --text --fixed-strings -- "$text" "$signed_bootloader"; then
		die "'$text' is missing in the bootloader"
	fi
}


# ------------------------------------------------------------------------------
# Step: fetch
# ------------------------------------------------------------------------------

fetch() {
	local commit

	mkdir -p "$output_dir"
	download_source "$lk1st_repo" "refs/tags/$LK1ST_VERSION" "$lk1st_dir"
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

	ls -l "$unsigned_bootloader"
}


# ------------------------------------------------------------------------------
# Step: sign
# ------------------------------------------------------------------------------

sign() {
	rm -rf "$results_dir"
	mkdir -p "$results_dir"

	# "aboot" is the kind of firmware. It becomes part of the signature.
	python3 "$qtestsign_dir/qtestsign.py" \
		aboot "$unsigned_bootloader" \
		--output "$signed_bootloader"
}


# ------------------------------------------------------------------------------
# Step: package
# ------------------------------------------------------------------------------

package() {
	check_bootloader
	add_build_information

	cd "$results_dir"
	sha256sum -- *.mbn SOURCE > SHA256SUMS
	ls -l
	cat SOURCE SHA256SUMS
}

# Look for mistakes that would leave a dongle without a working bootloader. This
# cannot prove that it starts: only a dongle can.
check_bootloader() {
	local file_bytes
	local file_start

	file_bytes=$(stat --format=%s "$signed_bootloader")
	if [ "$file_bytes" -gt "$aboot_partition_bytes" ]; then
		die "the bootloader has $file_bytes bytes, too many for the aboot partition"
	fi

	# The dongle's firmware only loads 32-bit ELF programs, which start with the
	# byte 7f, the letters ELF, and a 1 for "32-bit".
	file_start=$(head --bytes=5 "$signed_bootloader" | od -An -tx1 | tr -d ' \n')
	if [ "$file_start" != 7f454c4601 ]; then
		die "the bootloader is not a 32-bit ELF file"
	fi

	check_contains "$version_name"
	check_contains "$board_compatible"
	check_contains "extlinux"                   # it can read our boot partition
	check_contains "qtestsign Root CA"          # it has the test signature

	echo "The bootloader is fine: $version_name, $((file_bytes / 1024)) KB"
}

# Write down what the bootloader was built from.
add_build_information() {
	{
		echo "lk1st:     $lk1st_repo"
		echo "           $LK1ST_VERSION ($(git -C "$lk1st_dir" rev-parse HEAD))"
		echo "qtestsign: $qtestsign_repo"
		echo "           $(git -C "$qtestsign_dir" rev-parse HEAD)"
		echo "Board:     $board_compatible"
		echo "Compiler:  $("${COMPILER_PREFIX}gcc" --version | head -n 1)"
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
