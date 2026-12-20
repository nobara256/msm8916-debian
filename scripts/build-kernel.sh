#!/bin/bash
#
# Build the Linux kernel for the MSM8916 dongle.
#
# Usage: scripts/build-kernel.sh STEP
#
# The steps, in the order to run them:
#
#   fetch       Download the kernel source.
#   patch       Optional: update the source to a kernel.org stable release.
#   configure   Create the kernel configuration and check it.
#   dtb         Build the device trees of our boards, with their overlays.
#   compile     Build the kernel and its modules.
#   package     Put everything into one tarball, ready to unpack on the dongle.
#
# The results are in ~/msm8916-debian-dongle/build/kernel/dist/. The kernel workflow
# on GitHub runs these same steps.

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

KERNEL_REPO=${KERNEL_REPO:-https://github.com/msm8916-mainline/linux.git}

# The tag, branch or commit to build. This commit is version 7.3.0 with the
# patches for MSM8916.
KERNEL_REF=${KERNEL_REF:-9dcac30e515c81993275c85ed0eca02a5fd2548e}

# The kernel.org stable release to update the source to, such as 7.3.9.
# Empty means: build the source as it is. (There is no ":" before the "-" here, so
# that an empty value stays empty.)
STABLE_VERSION=${STABLE_VERSION-7.3.9}

# The end of the kernel's version name, as in 7.3.9-msm8916-nobara. Kernels with
# different names can be installed side by side.
VERSION_SUFFIX=${VERSION_SUFFIX:--msm8916-nobara}

# The number at the end of the tarball's name.
BUILD_NUMBER=${BUILD_NUMBER:-1}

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
stable_checksums=$repo_dir/kernel/stable/SHA256SUMS

# Everything we create goes here, outside of the repository. The workflow sets
# OUTPUT_DIR to another place.
dongle_dir=${DONGLE_DIR:-$HOME/msm8916-debian-dongle}
output_dir=$(realpath --canonicalize-missing "${OUTPUT_DIR:-$dongle_dir/build/kernel}")
source_dir=${SOURCE_DIR:-$output_dir/linux}   # the downloaded kernel source
build_dir=$output_dir/build                 # compiled files
staged_modules_dir=$output_dir/stage        # modules, as "make modules_install" leaves them
package_dir=$output_dir/root                # the contents of the tarball
results_dir=$output_dir/dist                # the finished files

# Where the kernel keeps the device trees of Qualcomm boards. This path is the
# same in source_dir (sources) and in build_dir (results).
qualcomm_dts_path=arch/arm64/boot/dts/qcom


# ------------------------------------------------------------------------------
# What the dongle needs from the kernel configuration
# ------------------------------------------------------------------------------

# These must be built into the kernel (=y), not be modules (=m). There is no
# initramfs, so the kernel has to find and mount the root filesystem on its own,
# before it can load any module.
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

# These may be built in or be modules.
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

# Run the kernel's own "make" for the dongle's processor.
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
		KBUILD_BUILD_HOST=msm8916-debian \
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

# Print the names of our boards, one per line: every .dts file is a board.
list_boards() {
	local dts_file

	for dts_file in "$device_tree_dir"/*.dts; do
		[ -e "$dts_file" ] || die "no device trees in $device_tree_dir"
		basename "$dts_file" .dts
	done
}

# Print the names of a board's overlays, one per line. A board may have none.
# Usage: list_overlays BOARD
list_overlays() {
	local board=$1
	local overlay_file

	for overlay_file in "$overlay_dir/$board"/*.dtso; do
		if [ -e "$overlay_file" ]; then
			basename "$overlay_file" .dtso
		fi
	done
}

# The same for the optional overlays in the directory "optional": we build them, but
# do not merge them. The user names them in extlinux.conf to turn them on.
# Usage: list_optional_overlays BOARD
list_optional_overlays() {
	list_overlays "$1/optional"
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
patch() {
	if [ -z "$STABLE_VERSION" ]; then
		echo "No stable release requested, the source stays as it is"
		return
	fi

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

	# Apply it, and make sure the source now has the version we wanted.
	git -C "$source_dir" apply --whitespace=nowarn "$output_dir/$patch_name"
	if [ "$(source_version_part SUBLEVEL)" != "$stable_patchlevel" ]; then
		die "the patch did not update the source to $STABLE_VERSION"
	fi
	echo "The source is now $STABLE_VERSION"
}


# ------------------------------------------------------------------------------
# Step: configure
# ------------------------------------------------------------------------------

# Create the kernel configuration from ours. There is one for each major.minor
# version, which is used for all of its patch releases.
configure() {
	local our_config
	our_config=$config_dir/linux-$(source_major_minor).config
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

# Stop if the configuration lacks something the dongle needs.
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
		cp "$overlay_dir/$board/$overlay.dtso" "$kernel_dts_dir/$board-$overlay.dtso"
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
		cp "$overlay_dir/$board/optional/$overlay.dtso" "$kernel_dts_dir/$board-$overlay.dtso"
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

	create_tarball "$results_dir/linux-$kernel_version-$BUILD_NUMBER.tar.gz"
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
		die "the kernel is too large for the 64 MB boot partition"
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
		echo "Source: $KERNEL_REPO"
		echo "Ref:    $KERNEL_REF ($source_commit)"
		echo "Stable: ${STABLE_VERSION:-none}"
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
check_setting STABLE_VERSION '([0-9]+\.[0-9]+\.[1-9][0-9]*)?'
check_setting VERSION_SUFFIX '-[a-z0-9][a-z0-9.-]*'
check_setting BUILD_NUMBER '[0-9]+'

case ${1:-} in
	fetch)     fetch ;;
	patch)     patch ;;
	configure) configure ;;
	dtb)       dtb ;;
	compile)   compile ;;
	package)   package ;;
	*)         die "usage: $0 fetch|patch|configure|dtb|compile|package" ;;
esac
