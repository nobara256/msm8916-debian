#!/bin/bash
#
# Prepare everything that is written to a board in EDL mode: download the latest
# builds from GitHub, and make the images with your settings. Runs on your
# computer, without root.
#
# Usage: scripts/prepare-edl-images.sh [-y] [--device dongle|xiaomi-mia1] [CONFIG_FILE]
#
# --device chooses the board:
#
#   dongle    the 4G modem dongles (HMUF02, MSM8916). The default.
#   xiaomi-mia1    the Xiaomi Mi A1 main board (MSM8953)
#
# CONFIG_FILE is <device>.conf in the repository, unless you name another one: so
# dongle.conf or xiaomi-mia1.conf. Copy <device>.conf.example to it and fill it in first.
#
# With -y, it asks nothing. It downloads the latest builds if they are not here yet,
# and lets all SSH keys log in whose private part is on this computer too.
#
# The downloads are the kernel, the Debian root filesystem and the bootloader. They
# stay in <device folder>/downloads/, so each build is downloaded only once. The
# results go to a new directory, <device folder>/images/<date>-<time>/. The device
# folder is ~/msm8916-debian-dongle for the dongle, ~/msm8953-debian-tissot for the
# Mi A1; DONGLE_DIR or XIAOMI_MIA1_DIR set another one.
#
# For the dongle:
#
#   boot.img              for the "boot" partition: kernel, device tree, boot config
#   debian-rootfs.img     for the "rootfs" partition: Debian with your settings.
#                         Only as big as needed; it grows to the whole partition
#                         when the dongle boots.
#   lk1st-….mbn           the bootloader, and the small program that runs before it.
#   qhypstub-….mbn        Only a dongle that still has Android needs these two.
#
# For the Mi A1, which has A/B slots (X is the slot that the stock bootloader
# starts, a or b):
#
#   boot.img              for "system_X": the ext2 filesystem that lk2nd reads,
#                         with kernel, device tree and boot config. 256 MiB, much
#                         less than the partition. Debian mounts it as /boot by its
#                         UUID, so the slot does not matter.
#   debian-rootfs.img     for "userdata": Debian with your settings. It grows to the
#                         whole partition when the board boots.
#   lk2nd-….img           for "boot_X": the bootloader that the stock one starts
#
# For both:
#
#   SHA256SUMS            the checksums of the files above
#   ssh_host_ed25519_key  the board's SSH identity, if a new one was made
#
# The images may hold your Wi-Fi password, and they hold the board's private SSH
# host key, so only you can read them. Never publish them.
#
# This script never writes to a board. It prints what to do next at the end.

# Stop at the first error, also inside functions and pipes, and treat unset
# variables as errors.
set -Eeuo pipefail

# When a command fails, say which one and where.
trap 'echo "ERROR: line $LINENO failed: $BASH_COMMAND" >&2' ERR

# Files we create are readable only by you, unless we say otherwise.
umask 077


# ------------------------------------------------------------------------------
# Directories and files
# ------------------------------------------------------------------------------

repo_dir=$(cd "$(dirname "$0")/.." && pwd)

usage="usage: $0 [-y] [--device dongle|xiaomi-mia1] [CONFIG_FILE]"

# Read the arguments: the options -y and --device, and the config file.
assume_yes=
device=dongle
config_file=
while [ $# -gt 0 ]; do
	case $1 in
		-y | --yes) assume_yes=yes ;;
		--device)   [ $# -ge 2 ] || { echo "$usage" >&2; exit 1; }; device=$2; shift ;;
		--device=*) device=${1#--device=} ;;
		-*)         echo "$usage" >&2; exit 1 ;;
		*)          config_file=$1 ;;
	esac
	shift
done


# ------------------------------------------------------------------------------
# The boards
# ------------------------------------------------------------------------------

github_repo=nobara256/msm8916-debian
board_user=debian

# The bootloaders read the boot filesystem themselves, and know only old
# features of ext2. These are the ones of the dongle's original boot partition.
# lk2nd reads its ext2 with the same code as lk1st.
boot_filesystem_features="ext_attr resize_inode dir_index filetype sparse_super large_file"

case $device in
	dongle)
		device_name="the dongle"
		soc=msm8916
		board=msm8916-hmuf02-v5
		device_dir=${DONGLE_DIR:-$HOME/msm8916-debian-dongle}
		default_hostname=dongle

		# The kernel workflow's runs are named "Kernel <soc> ...". Older ones,
		# from before the Mi A1, only had the version: they were all for MSM8916.
		kernel_run_title='^Kernel (msm8916|[0-9])'

		# The bootloader: lk1st, and qhypstub, which runs before it. A * stands
		# for the version. The marker is text that each file must contain.
		bootloader_workflow=lk1st-bootloader
		bootloader_pattern="lk1st-$board-*.mbn"
		bootloader_marker=lk1st-msm8916
		extra_bootloader_file=qhypstub-msm8916.mbn
		extra_bootloader_marker=qhypstub
		bootloader_partition_bytes=1048576          # aboot

		# The partitions of the HMUF02, in bytes. boot.img fills its partition.
		boot_partition_name=boot
		boot_partition_bytes=67108864
		boot_image_bytes=$boot_partition_bytes
		rootfs_partition_name=rootfs
		rootfs_partition_bytes=3730799104

		# How Debian finds /boot: the line in the root filesystem's fstab stays.
		boot_fstab_source=

		# The dongle is reached over Wi-Fi.
		wifi_required=yes

		# What the kernel needs to boot:
		#
		#   root=PARTLABEL=rootfs   the partition named "rootfs" is /
		#   rw rootwait             mount it writable, and wait until the eMMC is ready
		#   console=, earlycon      show kernel messages on the UART serial port
		#   swiotlb=4096            a small buffer (8 MB instead of 64), to save memory
		#   no_framebuffer=true     there is no screen
		#   systemd.show_status=false   no systemd status lines on the UART: early in
		#                           the boot they say the same as its log lines there
		required_kernel_cmdline="earlycon root=PARTLABEL=rootfs console=ttyMSM0,115200 systemd.show_status=false no_framebuffer=true rw rootwait swiotlb=4096"
		;;
	xiaomi-mia1)
		device_name="the Mi A1"
		soc=msm8953
		board=msm8953-xiaomi-mia1-nobara
		device_dir=${XIAOMI_MIA1_DIR:-$HOME/msm8953-debian-tissot}
		default_hostname=xiaomi-mia1

		kernel_run_title='^Kernel msm8953'

		# lk2nd, which the stock bootloader starts from boot_a or boot_b. Not the
		# "-fastboot" build: that one never starts a kernel.
		bootloader_workflow=lk2nd-bootloader
		bootloader_pattern="lk2nd-msm8953-*-nobara.img"
		bootloader_marker=lk2nd-msm8953
		extra_bootloader_file=
		extra_bootloader_marker=
		bootloader_partition_bytes=67108864         # boot_a, boot_b

		# The partitions of xiaomi-mia1 (64 GB model), in bytes, from its partition
		# table. lk2nd looks for extlinux.conf on ext2 filesystems over 16 MiB,
		# so boot.img needs only part of the 3 GiB "system" partition.
		boot_partition_name=system_a/system_b
		boot_partition_bytes=3221225472
		boot_image_bytes=268435456
		rootfs_partition_name=userdata
		rootfs_partition_bytes=55087439360

		# system_a or system_b: either may hold /boot, so it is found by the
		# filesystem's UUID, which this script chooses.
		boot_fstab_source=UUID

		# It works without Wi-Fi: over USB (network and serial console).
		wifi_required=

		# What the kernel needs to boot:
		#
		#   root=PARTLABEL=userdata   the partition named "userdata" is /
		#   rw rootwait               mount it writable, and wait until the eMMC is ready
		#   console=, earlycon        kernel messages on the UART pads. The device tree
		#                             names no serial port for early messages, so
		#                             earlycon gets the address.
		#   systemd.show_status=false no systemd status lines on the UART: early in
		#                             the boot they say the same as its log lines
		#                             there, and they slow the start down
		required_kernel_cmdline="earlycon=msm_serial_dm,0x78af000 console=ttyMSM0,115200 systemd.show_status=false root=PARTLABEL=userdata rw rootwait"
		;;
	*)
		echo "ERROR: unknown --device: '$device', must be dongle or xiaomi-mia1" >&2
		exit 1
		;;
esac

config_file=${config_file:-$repo_dir/$device.conf}

# Everything we download and create goes here, outside of the repository.
device_dir=$(realpath --canonicalize-missing "$device_dir")
downloads_dir=$device_dir/downloads
images_dir=$device_dir/images/$(date +%Y-%m-%d-%H%M%S)

# Where the images are put together. It is deleted at the end.
work_dir=$images_dir/work
rootfs_dir=$work_dir/rootfs                     # the contents of debian-rootfs.img
boot_dir=$work_dir/boot                         # the contents of boot.img

# Free space to leave in the root image, for the time before it has grown
rootfs_free_mb=64


# ------------------------------------------------------------------------------
# Helper functions
# ------------------------------------------------------------------------------

# Print an error message and stop.
die() {
	echo "ERROR: $*" >&2
	exit 1
}

# Print a headline, to show what the script is doing.
headline() {
	echo
	echo "== $*"
}

# Ask a yes/no question. Anything but "y" or "yes" means no. With the option -y, the
# answer is yes without asking.
# Usage: if ask "Question?"; then ...
ask() {
	local answer=

	if [ "$assume_yes" = yes ]; then
		echo "$1 yes (-y)"
		return 0
	fi
	read -r -p "$1 [y/N] " answer || echo
	[[ ${answer,,} == y || ${answer,,} == yes ]]
}

# Run a command that thinks it is root. This uses a "user namespace": in there,
# your own user id looks like root's, and the other ids are spare ones that
# /etc/subuid reserves for you. That way files can belong to root or to the
# board's user, without real root rights on this computer.
as_fake_root() {
	unshare --map-auto --map-root-user --setuid 0 --setgid 0 "$@"
}

# Write a file that belongs to root into the new root filesystem. The contents
# come from standard input.
# Usage: ... | write_rootfs_file MODE PATH
write_rootfs_file() {
	local mode=$1
	local path=$2

	install -D -m "$mode" /dev/stdin "$rootfs_dir/$path"
}

# Run a debugfs command. debugfs looks into a filesystem image without mounting
# it, which would need root.
# Usage: look_into IMAGE COMMAND
look_into() {
	debugfs -R "$2" "$1" 2> /dev/null
}

# Delete the work directory when the script ends, also after an error. If there
# are no images then, delete the directory for them as well.
clean_up() {
	if [ -d "$work_dir" ]; then
		as_fake_root rm -rf "$work_dir"
	fi
	if [ -d "$images_dir" ] && [ ! -e "$images_dir/SHA256SUMS" ]; then
		rm -rf "$images_dir"
	fi
}


# ------------------------------------------------------------------------------
# Read and check the settings
# ------------------------------------------------------------------------------

setting_names=(
	WIFI_NAME WIFI_PASSWORD WIFI_COUNTRY WIFI_BAND WIFI_POWERSAVE
	STATIC_IP GATEWAY DNS_SERVER
	DONGLE_HOSTNAME TIMEZONE SSH_HOST_KEY EXTRA_KERNEL_CMDLINE RADIOS_OFF
	KERNEL_TARBALL ROOTFS_TARBALL BOOTLOADER_DIR
)

read_settings() {
	local name

	if [ ! -f "$config_file" ]; then
		die "$config_file does not exist. Copy $device.conf.example to $device.conf and fill it in"
	fi

	# It holds the Wi-Fi password, so nobody else should be able to read it.
	chmod 600 "$config_file"

	# Find spelling mistakes in the names. Otherwise such a line would do nothing.
	for name in $(sed -nE 's/^[[:space:]]*([A-Za-z_0-9]+)=.*/\1/p' "$config_file"); do
		if [[ " ${setting_names[*]} " != *" $name "* ]]; then
			die "unknown setting in $config_file: $name"
		fi
	done

	# Settings that are not in the file are empty. The file itself is shell code
	# that sets these variables.
	for name in "${setting_names[@]}"; do
		printf -v "$name" '%s' ''
	done
	# shellcheck source=/dev/null
	source "$config_file"

	DONGLE_HOSTNAME=${DONGLE_HOSTNAME:-$default_hostname}
	TIMEZONE=${TIMEZONE:-Etc/UTC}
	DNS_SERVER=${DNS_SERVER:-$GATEWAY}

	# Paths may start with ~, for your home directory.
	SSH_HOST_KEY=${SSH_HOST_KEY/#\~/$HOME}
	KERNEL_TARBALL=${KERNEL_TARBALL/#\~/$HOME}
	ROOTFS_TARBALL=${ROOTFS_TARBALL/#\~/$HOME}
	BOOTLOADER_DIR=${BOOTLOADER_DIR/#\~/$HOME}
}

# Stop if a setting has a value we do not expect. Empty values are fine.
# Usage: check_setting NAME PATTERN EXPLANATION
check_setting() {
	local name=$1
	local pattern=$2
	local explanation=$3
	local value=${!name}        # the value of the variable whose name is in $name
	local LC_ALL=C              # ranges such as a-z depend on the language otherwise

	if [ -n "$value" ] && [[ ! $value =~ ^($pattern)$ ]]; then
		die "$name in $config_file: $explanation"
	fi
}

check_settings() {
	local name
	local number='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'        # 0 to 255
	local ip_address="$number\.$number\.$number\.$number"

	if [ -z "$WIFI_NAME" ]; then
		if [ "$wifi_required" = yes ]; then
			die "WIFI_NAME in $config_file is empty"
		fi
		for name in WIFI_PASSWORD WIFI_COUNTRY STATIC_IP GATEWAY; do
			[ -z "${!name}" ] || die "$name in $config_file needs WIFI_NAME too"
		done
	fi
	if [ "$(printf '%s' "$WIFI_NAME" | wc -c)" -gt 32 ]; then
		die "WIFI_NAME in $config_file: Wi-Fi names have at most 32 characters"
	fi

	check_setting WIFI_NAME '[^[:cntrl:]]+' "must be one line of normal characters"
	check_setting WIFI_PASSWORD '[ -~]{8,63}' "must have 8 to 63 characters, without accents or emoji"
	check_setting WIFI_COUNTRY '[A-Z][A-Z]' "must be two capital letters, such as IN"
	check_setting STATIC_IP "$ip_address/([89]|[12][0-9]|30)" "must look like 192.168.1.50/24"
	check_setting GATEWAY "$ip_address" "must look like 192.168.1.1"
	check_setting DNS_SERVER "$ip_address" "must look like 192.168.1.1"
	check_setting DONGLE_HOSTNAME '[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?' "only a-z, 0-9 and - are allowed"
	check_setting TIMEZONE '[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*' "must look like Asia/Kolkata"
	check_setting EXTRA_KERNEL_CMDLINE '[ -~]+' "must be one line of normal characters"
	check_setting RADIOS_OFF 'yes|except-bluetooth|modem' "must be 'yes', 'except-bluetooth', 'modem' or empty"
	check_setting WIFI_BAND '5|2\.4' "must be '5', '2.4' or empty"
	check_setting WIFI_POWERSAVE 'yes' "must be 'yes' or empty"

	if [ -n "$RADIOS_OFF" ] && [ "$RADIOS_OFF" != modem ] && [ -n "$WIFI_NAME" ]; then
		die "RADIOS_OFF in $config_file turns Wi-Fi off too, so WIFI_NAME must be empty"
	fi

	if [ -n "$STATIC_IP" ] && [ -z "$GATEWAY" ]; then
		die "STATIC_IP also needs GATEWAY, the address of your router"
	fi
	if [ -n "$WIFI_NAME" ] && [ -z "$WIFI_PASSWORD" ]; then
		echo "WARNING: WIFI_PASSWORD is empty, so '$WIFI_NAME' must be an open network"
	fi
}

check_programs() {
	local program

	for program in unshare tar mke2fs e2fsck resize2fs dumpe2fs debugfs ssh-keygen uuidgen; do
		if ! command -v "$program" > /dev/null; then
			die "this program is missing on your computer: $program"
		fi
	done

	if ! as_fake_root true; then
		die "user namespaces do not work here. Does /etc/subuid have a line for $(id -un)?"
	fi
}


# ------------------------------------------------------------------------------
# SSH keys
# ------------------------------------------------------------------------------

# Ask which of your public keys may log in to the board. The private keys stay
# on this computer, and this script never reads them.
# The result is the file authorized_keys in work_dir.
choose_login_keys() {
	local authorized_keys=$work_dir/authorized_keys
	local public_key

	headline "SSH keys that may log in as $board_user"
	: > "$authorized_keys"

	for public_key in "$HOME"/.ssh/*.pub; do
		# Skip if there is none, or if it is not really a public key.
		if ! ssh-keygen -l -f "$public_key" > /dev/null 2>&1; then
			continue
		fi
		# Without the private part, it may be the key of somebody else.
		if [ "$assume_yes" = yes ] && [ ! -f "${public_key%.pub}" ]; then
			echo "Skipped $(basename "$public_key"): its private part is not here"
			continue
		fi
		if ask "Copy $(basename "$public_key") to $device_name?"; then
			cat "$public_key" >> "$authorized_keys"
			echo >> "$authorized_keys"        # in case the file has no newline at the end
		fi
	done

	if [ ! -s "$authorized_keys" ]; then
		echo "WARNING: no key chosen, so you cannot log in over SSH at first. Log in over the"
		echo "USB serial port instead (scripts/usb-console.py --board $device shell) and run:"
		echo "passwd $board_user"
	fi
}

# Take the board's own SSH key from SSH_HOST_KEY, or make a new one.
# The result is the file ssh_host_ed25519_key in work_dir.
prepare_host_key() {
	local host_key=$work_dir/ssh_host_ed25519_key

	headline "The SSH identity of $device_name"

	if [ -n "$SSH_HOST_KEY" ]; then
		[ -f "$SSH_HOST_KEY" ] || die "SSH_HOST_KEY: $SSH_HOST_KEY does not exist"
		install -m 600 "$SSH_HOST_KEY" "$host_key"
		echo "Using $SSH_HOST_KEY"
	else
		ssh-keygen -q -t ed25519 -N '' -C "$DONGLE_HOSTNAME" -f "$host_key"
		echo "Made a new one"
	fi

	# Calculate the public key from the private one, so the two always fit. The
	# empty password (-P '') makes this fail for a key that has a password, which
	# the board could not use.
	if ! ssh-keygen -y -P '' -f "$host_key" > "$host_key.pub" 2> /dev/null; then
		die "SSH_HOST_KEY must be a private key without a password"
	fi
	if [[ $(cat "$host_key.pub") != ssh-ed25519\ * ]]; then
		die "SSH_HOST_KEY must be an ed25519 key"
	fi
	ssh-keygen -l -f "$host_key.pub"
}


# ------------------------------------------------------------------------------
# Get the kernel, the root filesystem and the bootloader
#
# Each one comes from the latest successful build of its workflow on GitHub, unless
# the config file names a build that is on this computer.
# ------------------------------------------------------------------------------

# For each workflow whose build we need: the id of the run, and the directory for it.
declare -A build_run_id
declare -A build_dir

# Set KERNEL_TARBALL, ROOTFS_TARBALL and BOOTLOADER_DIR, if the config file does
# not. Download what is not here yet. Then check the files.
get_builds() {
	local workflow
	local needed_workflows=()

	headline "Kernel, root filesystem and bootloader"

	[ -n "$KERNEL_TARBALL" ] || needed_workflows+=(kernel)
	[ -n "$ROOTFS_TARBALL" ] || needed_workflows+=(debian-rootfs)
	[ -n "$BOOTLOADER_DIR" ] || needed_workflows+=("$bootloader_workflow")
	if [ "${#needed_workflows[@]}" -gt 0 ]; then
		if ! command -v gh > /dev/null || ! command -v jq > /dev/null; then
			die "the programs 'gh' and 'jq' are needed. Install them, or set KERNEL_TARBALL, ROOTFS_TARBALL and BOOTLOADER_DIR"
		fi
		for workflow in "${needed_workflows[@]}"; do
			find_latest_build "$workflow"
		done
		download_missing_builds "${needed_workflows[@]}"
	fi

	if [ -z "$KERNEL_TARBALL" ]; then
		find_in_build kernel 'linux-*.tar.gz'
		KERNEL_TARBALL=$found_file
	fi
	if [ -z "$ROOTFS_TARBALL" ]; then
		find_in_build debian-rootfs 'rootfs-*.tar.gz'
		ROOTFS_TARBALL=$found_file
	fi
	if [ -z "$BOOTLOADER_DIR" ]; then
		find_in_build "$bootloader_workflow" "$bootloader_pattern"
		BOOTLOADER_DIR=$(dirname "$found_file")
	fi

	[ -f "$KERNEL_TARBALL" ] || die "KERNEL_TARBALL: $KERNEL_TARBALL does not exist"
	[ -f "$ROOTFS_TARBALL" ] || die "ROOTFS_TARBALL: $ROOTFS_TARBALL does not exist"
	check_bootloader
	echo "Kernel:          $KERNEL_TARBALL"
	echo "Root filesystem: $ROOTFS_TARBALL"
	echo "Bootloader:      $BOOTLOADER_DIR"
}

# Find the latest successful build of a workflow. For the kernel, it must be one
# for this board's chip: the workflow builds for both. The results are in
# build_run_id and build_dir.
# Usage: find_latest_build WORKFLOW
find_latest_build() {
	local workflow=$1
	local title='.'
	local run_id
	local run_number

	if [ "$workflow" = kernel ]; then
		title=$kernel_run_title
	fi
	read -r run_id run_number < <(
		gh run list --repo "$github_repo" --workflow "$workflow.yml" \
			--status success --limit 50 \
			--json databaseId,number,displayTitle |
			jq -r --arg title "$title" \
				'[.[] | select(.displayTitle | test($title))][0] | "\(.databaseId) \(.number)"'
	) || die "found no successful build of $workflow"
	if [ -z "$run_id" ] || [ "$run_id" = null ]; then
		die "found no successful build of $workflow for $soc"
	fi
	build_run_id[$workflow]=$run_id
	build_dir[$workflow]=$downloads_dir/$workflow-$run_number
}

# Download the builds that are not here yet, after one question for all of them.
# Usage: download_missing_builds WORKFLOW...
download_missing_builds() {
	local workflow
	local missing_workflows=()
	local size_kb
	local total_kb=0

	for workflow in "$@"; do
		[ ! -d "${build_dir[$workflow]}" ] || continue
		size_kb=$(
			gh api "repos/$github_repo/actions/runs/${build_run_id[$workflow]}/artifacts" \
				--jq '[.artifacts[].size_in_bytes] | add / 1000 | ceil'
		)
		echo "Not here yet: $(basename "${build_dir[$workflow]}"), $(in_mb "$size_kb")"
		missing_workflows+=("$workflow")
		total_kb=$((total_kb + size_kb))
	done
	[ "${#missing_workflows[@]}" -gt 0 ] || return 0

	if ! ask "Download from $github_repo, together $(in_mb "$total_kb")?"; then
		die "cannot continue without it. You can also name builds on this computer in $config_file"
	fi

	mkdir -p "$downloads_dir"
	for workflow in "${missing_workflows[@]}"; do
		echo "Downloading $(basename "${build_dir[$workflow]}") ..."
		# The directory gets its final name when the download is complete.
		rm -rf "${build_dir[$workflow]}.partial"
		gh run download "${build_run_id[$workflow]}" --repo "$github_repo" \
			--dir "${build_dir[$workflow]}.partial"
		mv "${build_dir[$workflow]}.partial" "${build_dir[$workflow]}"
	done
}

# Print a size, given in kB, as MB with one decimal.
in_mb() {
	echo "$(($1 / 1000)).$(($1 % 1000 / 100)) MB"
}

# Find a file in a downloaded build, and check the build's checksums. The result is in
# the variable found_file.
# Usage: find_in_build WORKFLOW FILE_PATTERN
find_in_build() {
	local directory=${build_dir[$1]}
	local found_files

	# The build is in a directory of its own in there. The pattern is not in quotes, so
	# that the shell looks for the file.
	# shellcheck disable=SC2206
	found_files=("$directory"/*/$2)
	found_file=${found_files[0]}
	[ -f "$found_file" ] || die "there is no $2 in $directory"

	(
		cd "$(dirname "$found_file")"
		sha256sum --check --quiet SHA256SUMS
	) || die "the files in $directory are damaged. Delete that directory and try again"
}

# Find the file(s) of the bootloader in BOOTLOADER_DIR. The results are in
# bootloader_files: the bootloader first, then, for the dongle, qhypstub.
check_bootloader() {
	local found_files
	local extra_file
	local file

	[ -d "$BOOTLOADER_DIR" ] || die "BOOTLOADER_DIR: $BOOTLOADER_DIR does not exist"

	# shellcheck disable=SC2206
	found_files=("$BOOTLOADER_DIR"/$bootloader_pattern)
	if [ "${#found_files[@]}" != 1 ] || [ ! -f "${found_files[0]}" ]; then
		die "$BOOTLOADER_DIR must have exactly one file $bootloader_pattern"
	fi
	bootloader_files=("${found_files[0]}")
	grep --quiet --text --fixed-strings "$bootloader_marker" "${found_files[0]}" ||
		die "${found_files[0]} is not $bootloader_marker"

	if [ -n "$extra_bootloader_file" ]; then
		extra_file=$BOOTLOADER_DIR/$extra_bootloader_file
		[ -f "$extra_file" ] || die "there is no $extra_bootloader_file in $BOOTLOADER_DIR"
		grep --quiet --text --fixed-strings "$extra_bootloader_marker" "$extra_file" ||
			die "$extra_file is not $extra_bootloader_marker"
		bootloader_files+=("$extra_file")
	fi

	for file in "${bootloader_files[@]}"; do
		if [ "$(stat --format=%s "$file")" -gt "$bootloader_partition_bytes" ]; then
			die "$file is bigger than its partition"
		fi
	done
}


# ------------------------------------------------------------------------------
# Put the contents of the images together
# ------------------------------------------------------------------------------

unpack_tarballs() {
	headline "Unpacking"
	mkdir "$rootfs_dir"

	# Debian. The kernel creates the files in /dev when it boots.
	as_fake_root tar \
		--directory="$rootfs_dir" \
		--numeric-owner --same-owner --preserve-permissions \
		--exclude='./dev/*' \
		--extract --file="$ROOTFS_TARBALL"

	# The kernel's modules go to the root filesystem, the rest to the boot partition.
	as_fake_root tar \
		--directory="$rootfs_dir" \
		--numeric-owner --same-owner --preserve-permissions \
		--extract --file="$KERNEL_TARBALL" \
		usr/lib/modules
	as_fake_root tar \
		--directory="$work_dir" \
		--numeric-owner --same-owner --preserve-permissions \
		--extract --file="$KERNEL_TARBALL" \
		boot

	# The name of the only directory in there is the kernel's version.
	kernel_version=$(ls "$rootfs_dir/usr/lib/modules")
	if [ "$(wc -w <<< "$kernel_version")" != 1 ]; then
		die "expected the modules of one kernel, found: $kernel_version"
	fi
	echo "Kernel version: $kernel_version"
}

# Tell the bootloader what to start.
write_boot_config() {
	local kernel=vmlinuz-$kernel_version
	local device_tree=dtbs/qcom/$board-$kernel_version.dtb
	local file

	for file in "$kernel" "$device_tree"; do
		[ -f "$boot_dir/$file" ] || die "the kernel tarball has no boot/$file"
	done

	# lk1st 23.1 and later only accept entries that have a label. Older versions
	# ignore the first two lines.
	install -d -m 755 "$boot_dir/extlinux"
	install -m 644 /dev/stdin "$boot_dir/extlinux/extlinux.conf" <<-END
		default debian
		label debian
		    linux /$kernel
		    fdt /$device_tree
		    append $required_kernel_cmdline${EXTRA_KERNEL_CMDLINE:+ $EXTRA_KERNEL_CMDLINE}
	END
}

# Put the settings from the config file into the root filesystem.
write_system_settings() {
	headline "Adding your settings"

	write_hostname
	write_timezone
	if [ -n "$WIFI_NAME" ]; then
		write_wifi_connection | write_rootfs_file 600 \
			etc/NetworkManager/system-connections/wifi.nmconnection
	fi
	if [ -n "$WIFI_COUNTRY" ]; then
		write_wifi_country
	fi
	if [ -n "$RADIOS_OFF" ]; then
		write_radios_off
	fi
	if [ -n "$boot_fstab_source" ]; then
		write_boot_fstab
	fi
	write_ssh_keys
}

# Keep the modem and the Wi-Fi/Bluetooth chip from starting: for a board without
# antennas. "install ... /bin/false" also stops loading by alias and as a
# dependency. To turn them on again, delete the file and restart.
#
# With RADIOS_OFF=except-bluetooth, only the modem and Wi-Fi stay off. Bluetooth
# needs the chip that it shares with Wi-Fi, but not the Wi-Fi driver.
# With RADIOS_OFF=modem, only the modem stays off.
write_radios_off() {
	if [ "$RADIOS_OFF" = modem ]; then
		write_rootfs_file 644 etc/modprobe.d/radios-off.conf <<-END
			# RADIOS_OFF=modem in the image's settings: Wi-Fi and Bluetooth work.
			# Delete this file and restart to use the modem too (with its antenna
			# connected).
			# Modem (LTE and GPS)
			install qcom_q6v5_mss /bin/false
		END
		return
	fi

	if [ "$RADIOS_OFF" = except-bluetooth ]; then
		write_rootfs_file 644 etc/modprobe.d/radios-off.conf <<-END
			# RADIOS_OFF=except-bluetooth in the image's settings: only Bluetooth
			# works. Delete this file and restart to use the other radios too (with
			# antennas connected).
			# Modem (LTE and GPS)
			install qcom_q6v5_mss /bin/false
			# Wi-Fi
			install wcn36xx /bin/false
		END
		return
	fi

	write_rootfs_file 644 etc/modprobe.d/radios-off.conf <<-END
		# RADIOS_OFF in the image's settings: the radios stay off. Delete this
		# file and restart to use them (with antennas connected).
		# Modem (LTE and GPS)
		install qcom_q6v5_mss /bin/false
		# WCNSS: the chip, its control channel, Wi-Fi and Bluetooth
		install qcom_wcnss_pil /bin/false
		install wcnss_ctrl /bin/false
		install wcn36xx /bin/false
		install btqcomsmd /bin/false
	END
}

# Mount /boot by the UUID of boot.img, wherever it was written.
write_boot_fstab() {
	echo "UUID=$boot_uuid /boot ext2 defaults,nofail 0 2" | write_rootfs_file 644 etc/fstab
}

write_hostname() {
	echo "$DONGLE_HOSTNAME" | write_rootfs_file 644 etc/hostname
	sed -i "s/^127\.0\.1\.1.*/127.0.1.1 $DONGLE_HOSTNAME/" "$rootfs_dir/etc/hosts"
}

write_timezone() {
	if [ ! -f "$rootfs_dir/usr/share/zoneinfo/$TIMEZONE" ]; then
		die "TIMEZONE in $config_file: there is no time zone $TIMEZONE"
	fi
	ln -sfn "/usr/share/zoneinfo/$TIMEZONE" "$rootfs_dir/etc/localtime"
}

# Print the NetworkManager connection.
write_wifi_connection() {
	echo "[connection]"
	echo "id=wifi"
	echo "type=wifi"
	if [ "$device" = xiaomi-mia1 ]; then
		# Never give up: after a power cut the board starts faster than the router.
		echo "autoconnect-retries=0"
	fi

	echo
	echo "[wifi]"
	echo "mode=infrastructure"
	# A semicolon would separate a list here, so it needs a backslash of its own.
	echo "ssid=$(escape_connection_value "${WIFI_NAME//;/\\;}")"
	case $WIFI_BAND in
		5) echo "band=a" ;;
		2.4) echo "band=bg" ;;
	esac
	if [ "$WIFI_POWERSAVE" = yes ]; then
		# 3 is on. Without it, wifi-powersave-off.conf turns it off.
		echo "powersave=3"
	fi

	if [ -n "$WIFI_PASSWORD" ]; then
		echo
		echo "[wifi-security]"
		echo "key-mgmt=wpa-psk"
		echo "psk=$(escape_connection_value "$WIFI_PASSWORD")"
	fi

	echo
	echo "[ipv4]"
	if [ -n "$STATIC_IP" ]; then
		echo "method=manual"
		echo "address1=$STATIC_IP,$GATEWAY"
		echo "dns=$DNS_SERVER;"
	else
		echo "method=auto"
	fi

	echo
	echo "[ipv6]"
	echo "method=auto"
}

# In these files a backslash has a special meaning, and spaces at the start and
# the end get lost. Write them in the way NetworkManager reads them correctly.
# Usage: escape_connection_value TEXT
escape_connection_value() {
	printf '%s\n' "$1" | sed -e 's/\\/\\\\/g' -e 's/^ /\\s/' -e 's/ $/\\s/'
}

# Set the Wi-Fi country before NetworkManager starts. The kernel looks for the
# list of countries before / is mounted and does not find it, so "iw reg reload"
# makes it look again.
write_wifi_country() {
	local start_links=$rootfs_dir/usr/lib/systemd/system/NetworkManager.service.wants

	write_rootfs_file 644 usr/lib/systemd/system/wifi-country.service <<-END
		[Unit]
		Description=Set the Wi-Fi country to $WIFI_COUNTRY
		Before=NetworkManager.service

		[Service]
		Type=oneshot
		RemainAfterExit=yes
		ExecStart=/usr/sbin/iw reg reload
		ExecStart=/usr/sbin/iw reg set $WIFI_COUNTRY
	END

	# In /usr/lib and not in /etc, because the first boot turns off units in /etc
	# that the image's own list does not know.
	install -d -m 755 "$start_links"
	ln -sf ../wifi-country.service "$start_links/wifi-country.service"
}

write_ssh_keys() {
	local user_ssh_dir=$rootfs_dir/home/$board_user/.ssh

	write_rootfs_file 600 etc/ssh/ssh_host_ed25519_key < "$work_dir/ssh_host_ed25519_key"
	write_rootfs_file 644 etc/ssh/ssh_host_ed25519_key.pub < "$work_dir/ssh_host_ed25519_key.pub"

	# The home directory belongs to the board's user, whose id is 1000.
	if [ -s "$work_dir/authorized_keys" ]; then
		as_fake_root install -m 600 -o 1000 -g 1000 \
			"$work_dir/authorized_keys" "$user_ssh_dir/authorized_keys"
	fi
}


# ------------------------------------------------------------------------------
# Make the images
# ------------------------------------------------------------------------------

# boot.img is laid out like the dongle's original boot partition. For the dongle
# it is as big as the partition; for the Mi A1, as big as boot_image_bytes.
make_boot_image() {
	local image=$work_dir/boot.img

	headline "Making boot.img"
	truncate --size="$boot_image_bytes" "$image"
	as_fake_root mke2fs -q -F \
		-t ext2 \
		-b 4096 -I 256 -N 16384 -m 5 \
		-O "none,${boot_filesystem_features// /,}" \
		-U "$boot_uuid" \
		-E no_copy_xattrs \
		-d "$boot_dir" \
		"$image"
}

# debian-rootfs.img is only as big as its contents, so flashing it is faster.
make_rootfs_image() {
	local image=$work_dir/debian-rootfs.img
	local content_mb
	local block_count
	local block_bytes=4096

	headline "Making debian-rootfs.img"

	# First make it too big, because it is not known yet how much space the
	# filesystem needs for itself.
	content_mb=$(as_fake_root du --summarize --block-size=1M "$rootfs_dir" | cut -f 1)
	truncate --size="$((content_mb * 13 / 10 + 128))M" "$image"

	# no_copy_xattrs: leave out the SELinux labels of this computer.
	as_fake_root mke2fs -q -F \
		-t ext4 \
		-b "$block_bytes" -I 256 \
		-O metadata_csum,64bit,^orphan_file,^metadata_csum_seed \
		-E no_copy_xattrs \
		-d "$rootfs_dir" \
		"$image"

	# Then shrink it as far as possible, and add some free space again.
	check_filesystem_for_resize "$image"
	resize2fs -M "$image" > /dev/null 2>&1
	block_count=$(dumpe2fs -h "$image" 2> /dev/null | awk '/^Block count:/ { print $3 }')
	block_count=$((block_count + rootfs_free_mb * 1024 * 1024 / block_bytes))
	resize2fs "$image" "$block_count" > /dev/null 2>&1
	truncate --size="$((block_count * block_bytes))" "$image"
}

# resize2fs wants a filesystem that was just checked. e2fsck's exit code 1 means
# that it repaired something, which is fine.
check_filesystem_for_resize() {
	local exit_code=0

	e2fsck -f -y "$1" > /dev/null 2>&1 || exit_code=$?
	if [ "$exit_code" -gt 1 ]; then
		die "e2fsck cannot repair $1"
	fi
}


# ------------------------------------------------------------------------------
# Check the images
#
# Every check calls "problem" for each thing that is wrong, and then goes on, so
# you see all problems at once.
# ------------------------------------------------------------------------------

problem_count=0

# Report a problem.
problem() {
	echo "PROBLEM: $*"
	problem_count=$((problem_count + 1))
}

# Report a problem if a file is not in an image.
# Usage: check_file_in IMAGE PATH
check_file_in() {
	if [[ $(look_into "$1" "stat \"$2\"") != Inode:* ]]; then
		problem "$(basename "$1") lacks $2"
	fi
}

check_images() {
	headline "Checking the images"
	check_boot_image "$work_dir/boot.img"
	check_rootfs_image "$work_dir/debian-rootfs.img"

	if [ "$problem_count" -gt 0 ]; then
		die "found $problem_count problem(s)"
	fi
	echo "Both images are fine"
}

check_boot_image() {
	local image=$1
	local features
	local file

	e2fsck -f -n "$image" > /dev/null 2>&1 || problem "boot.img has a damaged filesystem"

	features=$(dumpe2fs -h "$image" 2> /dev/null | sed -n 's/^Filesystem features: *//p')
	if [ "$features" != "$boot_filesystem_features" ]; then
		problem "boot.img has features the bootloader may not know: $features"
	fi

	if [ "$(stat --format=%s "$image")" != "$boot_image_bytes" ]; then
		problem "boot.img is not $boot_image_bytes bytes"
	fi
	if [ "$boot_image_bytes" -gt "$boot_partition_bytes" ]; then
		problem "boot.img is bigger than the partition $boot_partition_name"
	fi
	if [ "$(dumpe2fs -h "$image" 2> /dev/null | sed -n 's/^Filesystem UUID: *//p')" != "$boot_uuid" ]; then
		problem "boot.img does not have the UUID $boot_uuid"
	fi

	# Are the files there that the bootloader is told to load?
	for file in $(look_into "$image" 'cat /extlinux/extlinux.conf' | awk '$1 == "linux" || $1 == "fdt" { print $2 }'); do
		check_file_in "$image" "$file"
	done
	check_file_in "$image" /extlinux/extlinux.conf

	if ! look_into "$image" 'cat /extlinux/extlinux.conf' | grep -q '^label '; then
		problem "extlinux.conf has no label, which new bootloaders refuse"
	fi
	check_kernel_options "$(look_into "$image" 'cat /extlinux/extlinux.conf' | sed -n 's/^ *append //p')"
}

# Are all the options there that the board needs, and does EXTRA_KERNEL_CMDLINE not
# repeat or contradict one? For most options, the kernel and systemd take the last.
# Usage: check_kernel_options "OPTION OPTION ..."
check_kernel_options() {
	local options
	local required
	local option
	local count

	read -r -a options <<< "$1"
	read -r -a required <<< "$required_kernel_cmdline"
	for option in "${required[@]}"; do
		if [[ " ${options[*]} " != *" $option "* ]]; then
			problem "extlinux.conf lacks the kernel option $option"
			continue
		fi
		# Several consoles are fine, but not the same one twice.
		case $option in
			console=* | earlycon*) count=$(printf '%s\n' "${options[@]}" | grep -cxF -- "$option") ;;
			*)                     count=$(printf '%s\n' "${options[@]%%=*}" | grep -cxF -- "${option%%=*}") ;;
		esac
		if [ "$count" != 1 ]; then
			problem "the kernel option ${option%%=*} is there $count times. Remove it from EXTRA_KERNEL_CMDLINE"
		fi
	done
}

check_rootfs_image() {
	local image=$1

	e2fsck -f -n "$image" > /dev/null 2>&1 || problem "debian-rootfs.img has a damaged filesystem"

	if [ "$(stat --format=%s "$image")" -gt "$rootfs_partition_bytes" ]; then
		problem "debian-rootfs.img is bigger than the partition $rootfs_partition_name"
	fi

	check_file_in "$image" "/usr/lib/modules/$kernel_version/modules.dep"
	check_file_in "$image" /usr/sbin/msm-firmware-loader.sh
	check_file_in "$image" /etc/systemd/system/local-fs.target.wants/systemd-growfs-root.service
	if [ -n "$WIFI_NAME" ]; then
		check_file_in "$image" /etc/NetworkManager/system-connections/wifi.nmconnection
	fi
	if [ -n "$RADIOS_OFF" ]; then
		check_file_in "$image" /etc/modprobe.d/radios-off.conf
	fi
	if [ -n "$boot_fstab_source" ] &&
		! look_into "$image" 'cat /etc/fstab' | grep -q "^UUID=$boot_uuid /boot "; then
		problem "debian-rootfs.img does not mount boot.img (UUID $boot_uuid) as /boot"
	fi
	check_file_in "$image" /etc/ssh/ssh_host_ed25519_key
	if [ -s "$work_dir/authorized_keys" ]; then
		check_file_in "$image" "/home/$board_user/.ssh/authorized_keys"
	fi

	# The "4" lets sudo run as root. It gets lost if files are copied carelessly.
	if [[ ! $(look_into "$image" 'stat /usr/bin/sudo') =~ Mode:\ +04755 ]]; then
		problem "sudo in debian-rootfs.img has the wrong mode"
	fi
}


# ------------------------------------------------------------------------------
# Finish
# ------------------------------------------------------------------------------

# Move the results out of the work directory, and say what to do with them.
finish() {
	local saved_host_key=$images_dir/ssh_host_ed25519_key

	local file
	local bootloader_names=()

	mv "$work_dir/boot.img" "$work_dir/debian-rootfs.img" "$images_dir/"
	install -m 600 "${bootloader_files[@]}" "$images_dir/"
	for file in "${bootloader_files[@]}"; do
		bootloader_names+=("$(basename "$file")")
	done
	if [ -z "$SSH_HOST_KEY" ]; then
		cp "$work_dir/ssh_host_ed25519_key" "$saved_host_key"
	fi
	(
		cd "$images_dir"
		sha256sum boot.img debian-rootfs.img "${bootloader_names[@]}" > SHA256SUMS
	)

	headline "Done: $images_dir"
	(
		cd "$images_dir"
		du --apparent-size --block-size=1M boot.img debian-rootfs.img | awk '{ print $2 ": " $1 " MB" }'
		cat SHA256SUMS
	)

	if [ -z "$SSH_HOST_KEY" ]; then
		headline "Keep the SSH identity of $device_name"
		echo "This build made a new one. If you use it again for the next build, your computer"
		echo "will not warn you that the board's identity has changed. Copy it to a safe place:"
		echo
		echo "  cp $saved_host_key ~/.ssh/${default_hostname}_host_key"
		echo
		echo "and write this in $config_file:"
		echo
		echo "  SSH_HOST_KEY='~/.ssh/${default_hostname}_host_key'"
	fi

	case $device in
		dongle)
			headline "To write it, with the dongle in EDL mode"
			echo "This replaces the system on the dongle, and everything that is stored on it."
			echo
			echo "  scripts/write-edl-images.sh write-images --img-dir $images_dir"
			;;
		xiaomi-mia1)
			headline "To write it, with the Mi A1 in EDL mode"
			echo "This replaces userdata, and boot and system of the active slot X:"
			echo
			echo "  boot_X    ${bootloader_names[0]}"
			echo "  system_X  boot.img"
			echo "  userdata  debian-rootfs.img"
			echo
			echo "  scripts/write-edl-images.sh write-images --device xiaomi-mia1 --img-dir $images_dir"
			;;
	esac
}


# ------------------------------------------------------------------------------
# Start here
# ------------------------------------------------------------------------------

read_settings
check_settings
check_programs

trap clean_up EXIT
mkdir -p "$work_dir"

# The UUID of boot.img's filesystem. The Mi A1's root filesystem finds /boot by it.
boot_uuid=$(uuidgen)

choose_login_keys
prepare_host_key
get_builds

unpack_tarballs
write_boot_config
write_system_settings

make_boot_image
make_rootfs_image
check_images
finish
