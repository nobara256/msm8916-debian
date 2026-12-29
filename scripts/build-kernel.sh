#!/bin/bash
#
# Build the Linux kernel for one of our chips: the MSM8916 of the 4G dongles,
# or the MSM8953 of the Xiaomi Mi A1 (xiaomi-mia1). SOC chooses which.
#
# Usage: [SOC=msm8916|msm8953] scripts/build-kernel.sh STEP
#
# The steps, in the order to run them:
#
#   fetch       Download the kernel source.
#   patch       Optional: update the source to a kernel.org stable release, and
#               apply our own fixes for it, if there are any. Then apply our own
#               changes to the source, if the chip has any.
#   configure   Create the kernel configuration and check it.
#   dtb         Build the device trees of our boards, with their overlays.
#   compile     Build the kernel and its modules.
#   package     Put everything into one tarball, ready to unpack on the board.
#
# The results are in ~/msm8916-debian-dongle/build/kernel/dist/ for msm8916, and
# in ~/msm8953-debian-tissot/build/kernel/dist/ for msm8953. The kernel workflow
# on GitHub runs these same steps.
#
# Our files for each chip have its name in front:
#
#   kernel/config/<soc>-linux-X.Y.config         the configuration
#   kernel/dts/<soc>-<board>.dts                 the boards
#   kernel/dts/overlays/<soc>-<board>-<name>.dtso            merged into the board
#   kernel/dts/overlays/optional/<soc>-<board>-<name>.dtso   only built
#   kernel/patches/<soc>-<stable version>/*.patch            our fixes, see "patch"
#   kernel/patches/<soc>/*.patch                 our changes, see "patch"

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

# The chip to build for:
#   msm8916   the 4G modem dongles
#   msm8953   the Xiaomi Mi A1 (xiaomi-mia1)
SOC=${SOC:-msm8916}

# The defaults of the next settings depend on the chip.
case $SOC in
	msm8916)
		# Version 7.3.0 with the patches for MSM8916
		default_kernel_repo=https://github.com/msm8916-mainline/linux.git
		default_kernel_ref=9dcac30e515c81993275c85ed0eca02a5fd2548e
		default_stable_version=7.3.9
		;;
	msm8953)
		# Version 7.3.0 with the patches for MSM8953, from the branch
		# barni2000/7.3/develop. postmarketOS builds from this repository too.
		# The branch is rebased now and then, so we name a commit.
		default_kernel_repo=https://github.com/msm8953-mainline/linux.git
		default_kernel_ref=9e921a3c1eeba9c9826824c8aad6b288227c2682
		default_stable_version=7.3.10
		;;
	*)
		echo "ERROR: bad SOC: '$SOC', must be msm8916 or msm8953" >&2
		exit 1
		;;
esac

KERNEL_REPO=${KERNEL_REPO:-$default_kernel_repo}

# The tag, branch or commit to build. Empty means the chip's default.
KERNEL_REF=${KERNEL_REF:-$default_kernel_ref}

# The kernel.org stable release to update the source to, such as 7.3.9.
# "none" means: build the source as it is. Empty means the chip's default.
STABLE_VERSION=${STABLE_VERSION:-$default_stable_version}

# The end of the kernel's version name, as in 7.3.9-msm8916-nobara. Kernels with
# different names can be installed side by side.
VERSION_SUFFIX=${VERSION_SUFFIX:--$SOC-nobara}

# For a test kernel: goes behind VERSION_SUFFIX. "-devel-0" gives
# 7.3.10-msm8953-nobara-devel-0, with modules in a directory of its own, so the
# normal kernel stays as it is. Empty for a normal kernel.
EXTRA_VERSION=${EXTRA_VERSION:-}

# The compiler's name starts with this: aarch64-linux-gnu-gcc
COMPILER_PREFIX=${COMPILER_PREFIX:-aarch64-linux-gnu-}


# ------------------------------------------------------------------------------
# Directories
# ------------------------------------------------------------------------------

repo_dir=$(cd "$(dirname "$0")/.." && pwd)

# Our own files for the kernel
config_dir=$repo_dir/kernel/config
device_tree_dir=$repo_dir/kernel/dts
overlay_dir=$repo_dir/kernel/dts/overlays
optional_overlay_dir=$repo_dir/kernel/dts/overlays/optional
our_patches_dir=$repo_dir/kernel/patches
stable_checksums=$repo_dir/kernel/stable/SHA256SUMS

# Everything we create goes here, outside of the repository: in the dongle's
# folder for msm8916, in the Mi A1's for msm8953. The workflow sets OUTPUT_DIR
# to another place.
case $SOC in
	msm8916) device_dir=${DONGLE_DIR:-$HOME/msm8916-debian-dongle} ;;
	msm8953) device_dir=${XIAOMI_MIA1_DIR:-$HOME/msm8953-debian-tissot} ;;
esac
output_dir=$(realpath --canonicalize-missing "${OUTPUT_DIR:-$device_dir/build/kernel}")
source_dir=${SOURCE_DIR:-$output_dir/linux}   # the downloaded kernel source
build_dir=$output_dir/build                 # compiled files
staged_modules_dir=$output_dir/stage        # modules, as "make modules_install" leaves them
package_dir=$output_dir/root                # the contents of the tarball
results_dir=$output_dir/dist                # the finished files

# Where the kernel keeps the device trees of Qualcomm boards. This path is the
# same in source_dir (sources) and in build_dir (results).
qualcomm_dts_path=arch/arm64/boot/dts/qcom


# ------------------------------------------------------------------------------
# What each chip's boards need from the kernel configuration
#
# options_built_in: these must be built into the kernel (=y), not be modules
# (=m). There is no initramfs, so the kernel has to find and mount the root
# filesystem on its own, before it can load any module.
#
# options_enabled: these may be built in or be modules.
# ------------------------------------------------------------------------------

case $SOC in
	msm8916)
		options_built_in=(
			# Storage: the eMMC chip and the filesystem on it
			MMC_BLOCK
			MMC_SDHCI_MSM
			EXT4_FS

			# Power, clocks and pins, which the eMMC depends on
			MSM_GCC_8916
			PINCTRL_MSM8916
			SPMI_MSM_PMIC_ARB
			RPMSG_QCOM_SMD
			QCOM_SMD_RPM
			QCOM_CLK_SMD_RPM
			REGULATOR_QCOM_SMD_RPM

			# The /dev directory and the serial console
			DEVTMPFS
			DEVTMPFS_MOUNT
			SERIAL_MSM_CONSOLE
		)

		options_enabled=(
			# Wi-Fi and Bluetooth
			QCOM_WCNSS_PIL
			QCOM_WCNSS_CTRL
			WCN36XX
			BT_QCOMSMD

			# USB, with the network card and serial port the dongle offers to a computer
			PHY_QCOM_USB_HS
			USB_CHIPIDEA_MSM
			USB_CHIPIDEA_UDC
			USB_CONFIGFS
			USB_CONFIGFS_NCM
			USB_CONFIGFS_ACM
		)

		# The boot partition has only 64 MB, and must also hold a fallback kernel.
		max_kernel_bytes=$((16 * 1024 * 1024))

		# lk1st unpacks the kernel itself and has no limit we know of.
		max_unpacked_kernel_bytes=

		# Part of the kernel's version text, as in "build@msm8916-debian"
		build_host=msm8916-debian
		;;
	msm8953)
		options_built_in=(
			# Storage: the eMMC chip and the filesystem on it
			MMC_BLOCK
			MMC_SDHCI_MSM
			EXT4_FS

			# Power, clocks and pins, which the eMMC depends on. The CPU clock
			# (APCS) and its voltage control (CPR4) must be there from the start:
			# without them the processor stays at its slowest.
			MSM_GCC_8953
			PINCTRL_MSM8953
			QCOM_CLK_APCS_MSM8953
			QCOM_CPR4PD
			INTERCONNECT_QCOM_MSM8953
			SPMI_MSM_PMIC_ARB
			HWSPINLOCK_QCOM
			QCOM_SMEM
			RPMSG_QCOM_SMD
			QCOM_SMD_RPM
			QCOM_CLK_SMD_RPM
			REGULATOR_QCOM_SMD_RPM

			# The /dev directory and the serial console
			DEVTMPFS
			DEVTMPFS_MOUNT
			SERIAL_MSM_CONSOLE
		)

		options_enabled=(
			# Wi-Fi and Bluetooth: the same driver family as on MSM8916
			QCOM_WCNSS_PIL
			QCOM_WCNSS_CTRL
			WCN36XX
			BT_QCOMSMD

			# USB: here a DWC3 controller, not ChipIdea. It learns from the
			# charger whether a cable is plugged in.
			USB_DWC3
			USB_DWC3_QCOM
			PHY_QCOM_QUSB2
			CHARGER_QCOM_SMBCHG
			USB_CONFIGFS
			USB_CONFIGFS_NCM
			USB_CONFIGFS_ACM
		)

		# /boot is the 3 GB system_a partition, so the file size hardly matters.
		max_kernel_bytes=$((32 * 1024 * 1024))

		# lk2nd unpacks the kernel into 50 MB, together with the device tree.
		max_unpacked_kernel_bytes=$((48 * 1024 * 1024))

		build_host=msm8953-debian
		;;
esac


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

# Run the kernel's own "make" for the board's processor.
# The results go to build_dir, so the source directory stays clean.
make_kernel() {
	# LOCALVERSION is empty on purpose: otherwise the build may add a "+" to the
	# version name. The user and host names end up in the kernel's version text.
	make \
		-C "$source_dir" \
		-j "$(nproc)" \
		O="$build_dir" \
		ARCH=arm64 \
		CROSS_COMPILE="$COMPILER_PREFIX" \
		LOCALVERSION= \
		KBUILD_BUILD_USER=build \
		KBUILD_BUILD_HOST="$build_host" \
		"$@"
}

# Print one part of the source's version. The kernel's Makefile starts with lines
# such as "VERSION = 7", "PATCHLEVEL = 3" and "SUBLEVEL = 9", which means 7.3.9.
# Usage: source_version_part VERSION|PATCHLEVEL|SUBLEVEL
source_version_part() {
	sed -n "s/^$1 = //p" "$source_dir/Makefile"
}

# Print the source's major.minor version, such as "7.3".
source_major_minor() {
	echo "$(source_version_part VERSION).$(source_version_part PATCHLEVEL)"
}

# Print the names of this chip's boards, one per line: every <soc>-*.dts file
# is a board.
list_boards() {
	local dts_file

	for dts_file in "$device_tree_dir/$SOC"-*.dts; do
		[ -e "$dts_file" ] || die "no device trees for $SOC in $device_tree_dir"
		basename "$dts_file" .dts
	done
}

# Print the names of a board's overlays in a directory, one per line: the part
# of <board>-<name>.dtso after the board. A board may have none.
# Usage: list_overlays_in DIRECTORY BOARD
list_overlays_in() {
	local directory=$1
	local board=$2
	local overlay_file
	local name

	for overlay_file in "$directory/$board"-*.dtso; do
		if [ -e "$overlay_file" ]; then
			name=$(basename "$overlay_file" .dtso)
			echo "${name#"$board"-}"
		fi
	done
}

# The overlays that the build merges into the board.
# Usage: list_overlays BOARD
list_overlays() {
	list_overlays_in "$overlay_dir" "$1"
}

# The optional overlays, in the directory "optional": we build them, but do not
# merge them. The user names them in extlinux.conf to turn them on.
# Usage: list_optional_overlays BOARD
list_optional_overlays() {
	list_overlays_in "$optional_overlay_dir" "$1"
}

# Stop if the file names would mix up boards: one board's name followed by "-"
# must not start another board's name, or its overlays would be taken for the
# other's. And every overlay of this chip must belong to one of its boards.
check_board_names() {
	local boards
	local board
	local other
	local overlay_file
	local name
	local owner

	boards=$(list_boards)

	for board in $boards; do
		for other in $boards; do
			if [[ $other == "$board"-* ]]; then
				die "board names $board and $other: overlays of one would be taken for the other"
			fi
		done
	done

	for overlay_file in "$overlay_dir/$SOC"-*.dtso "$optional_overlay_dir/$SOC"-*.dtso; do
		[ -e "$overlay_file" ] || continue
		name=$(basename "$overlay_file" .dtso)
		owner=
		for board in $boards; do
			if [[ $name == "$board"-* ]]; then
				owner=$board
			fi
		done
		if [ -z "$owner" ]; then
			die "${overlay_file#"$repo_dir"/} belongs to no board in kernel/dts"
		fi
	done
}

# Print the file name of a board's finished device tree: the one with the
# overlays merged in, if the board has any.
# Usage: finished_dtb BOARD
finished_dtb() {
	local board=$1

	if [ -n "$(list_overlays "$board")" ]; then
		echo "$board-merged.dtb"
	else
		echo "$board.dtb"
	fi
}


# ------------------------------------------------------------------------------
# Step: fetch
# ------------------------------------------------------------------------------

# Download one revision of the kernel source, without its history.
# Unlike "git clone", this works for tags, branches and commit ids alike.
fetch() {
	git init --quiet "$source_dir"
	git -C "$source_dir" fetch --quiet --depth 1 "$KERNEL_REPO" "$KERNEL_REF"
	git -C "$source_dir" checkout --quiet --detach FETCH_HEAD

	git -C "$source_dir" log -1 --format='Source: %H %s'
}


# ------------------------------------------------------------------------------
# Step: patch
# ------------------------------------------------------------------------------

# Update the source to the stable release in STABLE_VERSION. kernel.org's patch
# for X.Y.Z contains all changes since X.Y.0, so it only fits an X.Y.0 source.
#
# Our kernel sources have changes of their own, and a few of kernel.org's
# changes may not fit them. Each such file gets a fix of ours in
# kernel/patches/<soc>-<stable version>/: a patch that makes kernel.org's change
# by hand, on top of the source's own. For the files it touches, it replaces
# kernel.org's patch, which then skips them. Without such a directory, every
# change must fit.
#
# Then apply our own changes to the source, from kernel/patches/<soc>/, in the
# order of their names, with or without a stable release. Each one says in its
# header why it is needed.
patch() {
	if [ "$STABLE_VERSION" = none ]; then
		echo "No stable release requested, the source stays as it is"
	else
		update_to_stable
	fi
	apply_our_changes
}

# Apply kernel.org's stable patch and our fixes for it. Used by patch.
update_to_stable() {

	local stable_major=${STABLE_VERSION%%.*}            # 7.3.9 -> 7
	local stable_major_minor=${STABLE_VERSION%.*}       # 7.3.9 -> 7.3
	local stable_patchlevel=${STABLE_VERSION##*.}       # 7.3.9 -> 9

	# Does the patch fit this source?
	if [ "$stable_major_minor" != "$(source_major_minor)" ]; then
		die "stable release $STABLE_VERSION does not fit a $(source_major_minor) source"
	fi
	if [ "$(source_version_part SUBLEVEL)" != 0 ]; then
		die "the source is not an X.Y.0 version, cannot update it to $STABLE_VERSION"
	fi

	# Only accept patches whose checksum is in our repository.
	local patch_name=patch-$STABLE_VERSION
	local expected_checksum
	expected_checksum=$(awk -v name="$patch_name.xz" '$2 == name { print $1 }' "$stable_checksums")
	if [ -z "$expected_checksum" ]; then
		die "no checksum for $patch_name.xz in kernel/stable/SHA256SUMS"
	fi

	# Download it, check it, and unpack it.
	mkdir -p "$output_dir"
	curl --fail --silent --show-error --location --retry 3 \
		--output "$output_dir/$patch_name.xz" \
		"https://cdn.kernel.org/pub/linux/kernel/v$stable_major.x/$patch_name.xz"
	echo "$expected_checksum  $output_dir/$patch_name.xz" | sha256sum --check
	xz --decompress --keep --force "$output_dir/$patch_name.xz"

	# Apply it, without the files that our fixes take care of. Then apply those.
	local fixes_dir=$our_patches_dir/$SOC-$STABLE_VERSION
	local fixes=()
	local fixed_files=()
	local skip_options=()
	local fix
	local file

	if [ -d "$fixes_dir" ]; then
		for fix in "$fixes_dir"/*.patch; do
			[ -e "$fix" ] && fixes+=("$fix")
		done
	fi

	for fix in "${fixes[@]}"; do
		while read -r file; do
			# A fix may only touch files that kernel.org's patch changes too.
			if ! grep --quiet --line-regexp --fixed-strings \
				"diff --git a/$file b/$file" "$output_dir/$patch_name"; then
				die "${fix#"$repo_dir"/} changes $file, which $patch_name does not touch"
			fi
			fixed_files+=("$file")
			skip_options+=("--exclude=$file")
		done < <(git -C "$source_dir" apply --numstat "$fix" | cut -f 3)
	done

	git -C "$source_dir" apply --whitespace=nowarn "${skip_options[@]}" "$output_dir/$patch_name"
	if [ "$(source_version_part SUBLEVEL)" != "$stable_patchlevel" ]; then
		die "the patch did not update the source to $STABLE_VERSION"
	fi

	for fix in "${fixes[@]}"; do
		echo "Our fix: ${fix#"$repo_dir"/}"
		git -C "$source_dir" apply --whitespace=nowarn "$fix"
	done
	if [ ${#fixed_files[@]} -gt 0 ]; then
		echo "These files have our fix instead of kernel.org's change: ${fixed_files[*]}"
	fi

	echo "The source is now $STABLE_VERSION"
}

# Apply our own changes from kernel/patches/<soc>/. Used by patch.
apply_our_changes() {
	local changes_dir=$our_patches_dir/$SOC
	local change

	for change in "$changes_dir"/*.patch; do
		[ -e "$change" ] || continue
		echo "Our change: ${change#"$repo_dir"/}"
		git -C "$source_dir" apply --whitespace=nowarn "$change"
	done
}


# ------------------------------------------------------------------------------
# Step: configure
# ------------------------------------------------------------------------------

# Create the kernel configuration from ours. There is one for each chip and
# major.minor version, which is used for all of its patch releases.
configure() {
	local our_config
	our_config=$config_dir/$SOC-linux-$(source_major_minor).config
	local final_config=$build_dir/.config

	if [ ! -s "$our_config" ]; then
		die "there is no ${our_config#"$repo_dir"/}, add one for this kernel version first"
	fi
	echo "Using ${our_config#"$repo_dir"/}"

	mkdir -p "$build_dir" "$results_dir"
	cp "$our_config" "$final_config"

	# Set the end of the version name, and stop the build from adding the commit id.
	"$source_dir/scripts/config" --file "$final_config" \
		--set-str LOCALVERSION "$VERSION_SUFFIX" \
		--disable LOCALVERSION_AUTO

	# Give every option that our configuration does not mention its default value.
	make_kernel olddefconfig

	echo "Differences from our configuration:"
	"$source_dir/scripts/diffconfig" "$our_config" "$final_config" | tee "$results_dir/config.diff"

	check_config "$final_config"
}

# Stop if the configuration lacks something the boards need.
# Usage: check_config CONFIG_FILE
check_config() {
	local config_file=$1
	local option

	for option in "${options_built_in[@]}"; do
		if ! grep --quiet --line-regexp "CONFIG_$option=y" "$config_file"; then
			die "CONFIG_$option must be built in (=y)"
		fi
	done

	for option in "${options_enabled[@]}"; do
		if ! grep --quiet --line-regexp "CONFIG_$option=[ym]" "$config_file"; then
			die "CONFIG_$option must be enabled (=y or =m)"
		fi
	done
}


# ------------------------------------------------------------------------------
# Step: dtb
# ------------------------------------------------------------------------------

# Build the device tree of every board. A device tree (.dtb) tells the kernel
# what hardware there is. An overlay is a small change to it. Merging them here
# means the bootloader gets one ordinary file and needs no overlay support.
# Only the optional overlays stay files of their own, for the bootloader to load.
dtb() {
	local boards
	local board
	local overlay
	local target
	local make_targets=()

	check_board_names
	boards=$(list_boards)

	for board in $boards; do
		add_board_to_source "$board"
		make_targets+=("qcom/$(finished_dtb "$board")")
		for overlay in $(list_optional_overlays "$board"); do
			make_targets+=("qcom/$board-with-$overlay.dtb")
		done
	done

	# One at a time: make would start them in parallel, and both the merged device
	# tree and the ones for optional overlays first build the same <board>.dtb.
	for target in "${make_targets[@]}"; do
		make_kernel "$target"
	done

	for board in $boards; do
		echo "Device tree: $board, overlays: $(list_overlays "$board" | paste -sd ' ')," \
			"optional: $(list_optional_overlays "$board" | paste -sd ' ')"
		sha256sum "$build_dir/$qualcomm_dts_path/$(finished_dtb "$board")"
	done
}

# Copy a board's device tree and overlays into the kernel source, and tell the
# kernel's build how to merge them.
# Usage: add_board_to_source BOARD
add_board_to_source() {
	local board=$1
	local kernel_dts_dir=$source_dir/$qualcomm_dts_path
	local merged_parts="$board.dtb"
	local overlay

	cp "$device_tree_dir/$board.dts" "$kernel_dts_dir/"

	# The kernel keeps all boards in one directory, so an overlay's file name gets
	# the board's name in front there.
	for overlay in $(list_overlays "$board"); do
		cp "$overlay_dir/$board-$overlay.dtso" "$kernel_dts_dir/$board-$overlay.dtso"
		merged_parts+=" $board-$overlay.dtbo"
	done

	# Without overlays there is nothing to merge.
	if [ "$merged_parts" != "$board.dtb" ]; then
		add_merge_rule "$board-merged" "$merged_parts"
	fi

	# For each optional overlay, make a device tree with it too. Nobody uses that
	# file: it proves that the overlay fits, and the kernel's build makes the .dtbo
	# file that we want on the way.
	for overlay in $(list_optional_overlays "$board"); do
		cp "$optional_overlay_dir/$board-$overlay.dtso" "$kernel_dts_dir/$board-$overlay.dtso"
		add_merge_rule "$board-with-$overlay" "$merged_parts $board-$overlay.dtbo"
	done
}

# In the kernel's Makefiles, "NAME-dtbs := A.dtb B.dtbo" means: make NAME.dtb by
# applying overlay B to A. Add such a rule once, even if this step runs again.
# Usage: add_merge_rule NAME PARTS
add_merge_rule() {
	local makefile=$source_dir/$qualcomm_dts_path/Makefile
	local merge_rule="$1-dtbs := $2"

	if ! grep --quiet --line-regexp --fixed-strings "$merge_rule" "$makefile"; then
		{
			echo
			echo "dtb-\$(CONFIG_ARCH_QCOM) += $1.dtb"
			echo "$merge_rule"
		} >> "$makefile"
	fi
}


# ------------------------------------------------------------------------------
# Step: compile
# ------------------------------------------------------------------------------

# Build the kernel and its modules. This is the step that takes long.
compile() {
	make_kernel Image.gz modules

	# Collect the modules in one place. Stripping removes their debugging
	# information, which makes them much smaller.
	rm -rf "$staged_modules_dir"
	make_kernel \
		INSTALL_MOD_PATH="$staged_modules_dir" \
		INSTALL_MOD_STRIP=1 \
		modules_install
}


# ------------------------------------------------------------------------------
# Step: package
# ------------------------------------------------------------------------------

# Create the tarball. The files in it have the same paths as on the dongle:
#
#   boot/vmlinuz-<version>                    the kernel
#   boot/dtbs/qcom/<board>-<version>.dtb      the device trees
#   boot/dtbs/qcom/<board>-<overlay>-<version>.dtbo   the optional overlays
#   usr/lib/modules/<version>/                the modules
package() {
	# The full version name, such as 7.3.9-msm8916-nobara
	local kernel_version
	kernel_version=$(cat "$build_dir/include/config/kernel.release")
	if [[ $kernel_version != *"$VERSION_SUFFIX" ]]; then
		die "unexpected kernel version: $kernel_version"
	fi

	rm -rf "$package_dir"
	mkdir -p "$package_dir" "$results_dir"

	package_kernel "$kernel_version"
	package_device_trees "$kernel_version"
	package_modules "$kernel_version"

	# Directories can be entered and files read by everyone, changed by root only.
	find "$package_dir" -type d -exec chmod 755 {} +
	find "$package_dir" -type f -exec chmod 644 {} +

	create_tarball "$results_dir/linux-$kernel_version.tar.gz"
	add_build_information "$kernel_version"
	write_checksums
}

# Usage: package_kernel KERNEL_VERSION
package_kernel() {
	local kernel_file=$package_dir/boot/vmlinuz-$1

	install -D "$build_dir/arch/arm64/boot/Image.gz" "$kernel_file"

	# Is the compressed file intact, and small enough for the boot partition?
	gzip --test "$kernel_file"
	if [ "$(stat --format=%s "$kernel_file")" -ge "$max_kernel_bytes" ]; then
		die "the kernel file is larger than $max_kernel_bytes bytes"
	fi

	# Does the unpacked kernel fit into the bootloader's memory?
	if [ -n "$max_unpacked_kernel_bytes" ] &&
		[ "$(gzip --decompress --stdout "$kernel_file" | wc --bytes)" -ge "$max_unpacked_kernel_bytes" ]; then
		die "the unpacked kernel is larger than $max_unpacked_kernel_bytes bytes"
	fi
}

# Usage: package_device_trees KERNEL_VERSION
package_device_trees() {
	local kernel_version=$1
	local boards
	local board
	local overlay

	boards=$(list_boards)

	for board in $boards; do
		install -D \
			"$build_dir/$qualcomm_dts_path/$(finished_dtb "$board")" \
			"$package_dir/boot/dtbs/qcom/$board-$kernel_version.dtb"
		for overlay in $(list_optional_overlays "$board"); do
			install -D \
				"$build_dir/$qualcomm_dts_path/$board-$overlay.dtbo" \
				"$package_dir/boot/dtbs/qcom/$board-$overlay-$kernel_version.dtbo"
		done
	done
}

# Usage: package_modules KERNEL_VERSION
package_modules() {
	local kernel_version=$1
	local packaged_modules=$package_dir/usr/lib/modules/$kernel_version

	# Write the index that says which module needs which other modules.
	depmod -b "$staged_modules_dir" "$kernel_version"

	# Wi-Fi does not start without a correct index, so check one entry that must
	# be in there: the Wi-Fi chip's driver needs the firmware loader mdt_loader.
	local wifi_dependencies
	wifi_dependencies=$(modprobe \
		--dirname "$staged_modules_dir" \
		--set-version "$kernel_version" \
		--show-depends qcom_wcnss_pil)
	if [[ $wifi_dependencies != */mdt_loader.ko* ]]; then
		die "the module index is wrong: Wi-Fi's dependencies are missing"
	fi

	mkdir -p "$packaged_modules"
	cp --recursive "$staged_modules_dir/lib/modules/$kernel_version/." "$packaged_modules/"

	# Links to directories that exist only on the build machine
	rm -f "$packaged_modules/build" "$packaged_modules/source"
}

# Usage: create_tarball FILE
create_tarball() {
	local tarball=$1

	rm -f "$results_dir"/*.tar.gz        # from earlier runs

	# Everything belongs to root. The kernel and the modules are compressed
	# already, so gzip's fastest level is enough.
	tar \
		--directory="$package_dir" \
		--sort=name \
		--owner=0 --group=0 --numeric-owner \
		--use-compress-program='gzip -1 --no-name' \
		--create --file="$tarball" \
		boot usr
}

# Put files next to the tarball that help to find out later how it was built.
# Usage: add_build_information KERNEL_VERSION
add_build_information() {
	local kernel_version=$1
	local source_commit

	cp "$build_dir/.config" "$results_dir/config-$kernel_version"

	# The symbol table translates addresses in kernel error messages to names.
	if [ -f "$build_dir/System.map" ]; then
		cp "$build_dir/System.map" "$results_dir/System.map-$kernel_version"
	fi

	source_commit=$(git -C "$source_dir" rev-parse HEAD)
	{
		echo "SoC:    $SOC"
		echo "Source: $KERNEL_REPO"
		echo "Ref:    $KERNEL_REF ($source_commit)"
		echo "Stable: $STABLE_VERSION"
	} > "$results_dir/SOURCE"
}

# Write SHA256SUMS for all result files, and show them.
write_checksums() {
	local checksums

	cd "$results_dir"
	rm -f SHA256SUMS
	checksums=$(sha256sum -- *)
	echo "$checksums" > SHA256SUMS

	ls -l
	cat SHA256SUMS
}


# ------------------------------------------------------------------------------
# Start here
# ------------------------------------------------------------------------------

check_setting KERNEL_REF '[A-Za-z0-9][A-Za-z0-9._/-]*'
check_setting STABLE_VERSION 'none|[0-9]+\.[0-9]+\.[1-9][0-9]*'
check_setting VERSION_SUFFIX '-[a-z0-9][a-z0-9.-]*'
check_setting EXTRA_VERSION '(-[a-z0-9][a-z0-9.-]*)?'
VERSION_SUFFIX+=$EXTRA_VERSION

case ${1:-} in
	fetch)     fetch ;;
	patch)     patch ;;
	configure) configure ;;
	dtb)       dtb ;;
	compile)   compile ;;
	package)   package ;;
	*)         die "usage: $0 fetch|patch|configure|dtb|compile|package" ;;
esac
