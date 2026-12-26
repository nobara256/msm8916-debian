#!/bin/bash
#
# Look at a dongle in EDL mode, Qualcomm's emergency download mode.
#
# Usage: scripts/edl-utils.sh info
#
#   Show which system is installed, its version, the bootloader, the chip's serial
#   number and all partitions. This only reads, and the dongle stays in EDL mode.
#
# The other scripts for EDL mode, dongle-edl-backup.sh and write-edl-images.sh, load
# this file with "source" to use its functions. It has, in this order:
#
#   - settings and facts about the dongle
#   - helper functions
#   - reading from the dongle
#   - partition tables, and what the partitions are for
#   - finding out which system is installed, and showing it
#   - the command "info"
#
# Nothing in this file writes to a dongle.

# The same letters, numbers and sort order on every computer.
export LC_ALL=C

# Only you may read the files that the scripts create.
umask 077


# ------------------------------------------------------------------------------
# Settings
#
# Each one can be set as an environment variable of the same name.
# ------------------------------------------------------------------------------

# How to run the edl program (https://github.com/bkerler/edl). It can have
# several words: EDL_COMMAND='python3 /path/to/edl.py'
EDL_COMMAND=${EDL_COMMAND:-edl}

# The loader that edl sends to the chip first, for a board that only accepts its
# maker's signed loader, such as the Mi A1. Empty: edl chooses one itself, which
# works for the dongles. With a loader, edl is also told that the storage is eMMC.
EDL_LOADER=${EDL_LOADER:-}

# Where the backups are.
BACKUP_DIR=${BACKUP_DIR:-$HOME/dongle-backups}

# Where the downloads and the images are.
DONGLE_DIR=${DONGLE_DIR:-$HOME/msm8916-debian-dongle}

# The option -y sets this to "yes": answer all questions without asking.
assume_yes=


# ------------------------------------------------------------------------------
# Facts about the dongle
# ------------------------------------------------------------------------------

sector_bytes=512

# The partition table is at the start of the storage, with a copy at the end.
table_sectors=34
table_copy_sectors=33

# Roughly how fast EDL is. Only used to estimate the time.
megabytes_per_second=10

# The type id of the boot partition of the slot that starts, on a board with A/B
# slots. The other one has a different type id.
active_boot_type=20117f86-e985-4357-b9ee-374bc1d8487d

# A dongle in EDL mode has these USB numbers.
edl_usb_vendor=05c6
edl_usb_product=9008
usb_devices_dir=/sys/bus/usb/devices

# The file in a backup that describes it for programs. README.txt is for people.
backup_info_name=backup-info.txt


# ------------------------------------------------------------------------------
# What the functions below find out about the connected dongle
# ------------------------------------------------------------------------------

# The partitions, in the order on the storage, and facts about each by its name.
partition_names=()
declare -A first_sector
declare -A sector_count
declare -A partition_flags          # the attribute bits, such as 0x107f000000000000
declare -A partition_types          # the type id, such as 20117f86-...
storage_sectors=0

# What is installed. The names are those in backup-info.txt: system, version,
# build, built_on, model, board, host_name, kernel, bootloader, signatures,
# chip_serial and layout. On a board with A/B slots also slot, and for all chip_id
# when edl tells it.
declare -A dongle_info


# ------------------------------------------------------------------------------
# Helper functions
# ------------------------------------------------------------------------------

# Print an error message and stop.
die() {
	echo "ERROR: $*" >&2
	exit 1
}

headline() {
	echo
	echo "== $*"
}

# Ask a question. Only "y" or "yes" counts as a yes. With the option -y, the answer
# is yes without asking.
ask() {
	local answer

	if [ "$assume_yes" = yes ]; then
		echo "$* yes (-y)"
		return 0
	fi
	read -r -p "$* [y/N] " answer || answer=
	[[ $answer =~ ^([yY]|[yY][eE][sS])$ ]]
}

# Ask about something that can do harm if the answer is wrong, and that only a
# person can know. With the option -y, the answer is no.
ask_person() {
	if [ "$assume_yes" = yes ]; then
		echo "$* no (-y never agrees to this)"
		return 1
	fi
	ask "$@"
}

# Keep only harmless characters of a text that comes from a dongle or a file.
clean_text() {
	tr -cd '[:print:]' | cut -c 1-100
}

# Print megabytes for a number of sectors, at least 1.
sectors_to_mb() {
	echo $((($1 + 2047) / 2048))
}

# Print the size of a partition of the dongle in megabytes.
size_mb() {
	sectors_to_mb "${sector_count[$1]}"
}

# Usage: estimated_time MEGABYTES
estimated_time() {
	local seconds=$(($1 / megabytes_per_second))

	if [ "$seconds" -lt 60 ]; then
		echo "less than a minute"
	else
		echo "about $(((seconds + 59) / 60)) minutes"
	fi
}

# Is there nothing but zeros (or nothing but ones) in a file?
is_empty() {
	[ "$(tr -d '\0' < "$1" | head --bytes=1 | wc --bytes)" = 0 ] ||
		[ "$(tr -d '\377' < "$1" | head --bytes=1 | wc --bytes)" = 0 ]
}

# Stop unless all programs are there, and edl starts.
# Usage: check_programs PROGRAM...
check_programs() {
	local program

	for program in "${edl[0]}" debugfs partx timeout sha256sum "$@"; do
		if ! command -v "$program" > /dev/null; then
			die "this program is missing on your computer: $program"
		fi
	done

	# This does not talk to the dongle.
	if ! "${edl[@]}" --help > /dev/null 2>&1; then
		"${edl[@]}" --help 2>&1 | tail -n 3 >&2 || true
		die "the edl program does not work on your computer: $EDL_COMMAND"
	fi
}


# ------------------------------------------------------------------------------
# Read from the dongle
# ------------------------------------------------------------------------------

# Prepare to use edl. The directory is for temporary files. The caller deletes it.
# Usage: prepare_edl WORK_DIRECTORY
prepare_edl() {
	work_dir=$1
	edl_log=$work_dir/edl.log

	# A file as big as the storage, with only the parts that we have looked at.
	disk_image=$work_dir/disk
	touch "$edl_log"
}

# Stop unless exactly one dongle is connected in EDL mode.
check_dongle_in_edl_mode() {
	local device
	local found=0

	for device in "$usb_devices_dir"/*; do
		if [ "$(cat "$device/idVendor" 2> /dev/null)" = "$edl_usb_vendor" ] &&
			[ "$(cat "$device/idProduct" 2> /dev/null)" = "$edl_usb_product" ]; then
			found=$((found + 1))

			# The computer gives a dongle a new number each time it is connected.
			edl_connection="$(cat /proc/sys/kernel/random/boot_id "$device/busnum" "$device/devnum" 2> /dev/null | paste --serial --delimiters=-)" || true
		fi
	done

	case $found in
		0) die "no dongle in EDL mode found. Its USB number in lsusb would be $edl_usb_vendor:$edl_usb_product" ;;
		1) ;;
		*) die "$found dongles in EDL mode found. Connect only one, so they cannot be mixed up" ;;
	esac
}

# Run edl. It waits forever when the dongle is gone, so it gets a time limit. With
# "--foreground", Ctrl-C reaches it too. Its messages go to edl_log.
# Usage: run_edl SECONDS ARGUMENT...
run_edl() {
	local seconds=$1
	local options=()
	shift

	if [ -n "$EDL_LOADER" ]; then
		options+=("--loader=$EDL_LOADER")
		case $1 in
			rs | ws) options+=(--memory=emmc) ;;
		esac
	fi
	timeout --foreground "$seconds" "${edl[@]}" "$@" "${options[@]}" >> "$edl_log" 2>&1 < /dev/null
}

# Read sectors into a file.
# Usage: read_sectors FIRST_SECTOR COUNT FILE
read_sectors() {
	local first=$1
	local count=$2
	local file=$3
	local wanted_bytes=$((count * sector_bytes))
	local file_bytes=0

	rm -f "$file"

	# "rs" means: read sectors. The edl program does not always report errors, so
	# the size of the file decides.
	run_edl $((60 + wanted_bytes / 1000000)) rs "$first" "$count" "$file" || true
	if [ -f "$file" ]; then
		file_bytes=$(stat --format=%s "$file")
	fi
	if [ "$file_bytes" != "$wanted_bytes" ]; then
		tail -n 5 "$edl_log" >&2
		die "reading from the dongle failed. Unplug it, enter EDL mode again and start over"
	fi
}

# Read sectors to look at them now, into disk_image.
# Usage: look_at_sectors FIRST_SECTOR COUNT
look_at_sectors() {
	local first=$1
	local count=$2

	read_sectors "$first" "$count" "$work_dir/piece"
	dd if="$work_dir/piece" of="$disk_image" \
		bs="$sector_bytes" seek="$first" conv=notrunc status=none
}


# ------------------------------------------------------------------------------
# Partition tables
# ------------------------------------------------------------------------------

# Print how many sectors the storage has. Byte 32 of the table's header tells where
# its copy ends: in the last sector of the storage.
# Usage: storage_sectors_of TABLE_FILE
storage_sectors_of() {
	local last_sector

	if [ "$(dd if="$1" bs=1 skip="$sector_bytes" count=8 status=none | tr -d '\0')" != 'EFI PART' ]; then
		die "the storage has no partition table that this script knows"
	fi
	last_sector=$(od -An -t u8 -j $((sector_bytes + 32)) -N 8 "$1" | tr -d ' ')
	if [ "$last_sector" -le "$table_sectors" ]; then
		die "the partition table does not say where its copy is. It may be damaged"
	fi
	echo $((last_sector + 1))
}

# Read the partitions from a table file into three variables of the caller: a list
# of the names, and two maps from a name to its first sector and sector count. Two
# more maps are filled if they are named: the attribute bits and the type id.
# Usage: parse_partition_table TABLE_FILE COPY_FILE NAMES FIRST COUNT [FLAGS TYPES]
# The variables of the caller must not be called like one of the local ones here.
parse_partition_table() {
	local -n names_result=$3
	local -n first_result=$4
	local -n count_result=$5
	local -A no_flags=()
	local -A no_types=()
	local -n flags_result=${6:-no_flags}
	local -n types_result=${7:-no_types}
	local sectors
	local whole_disk=$work_dir/table-only
	local start
	local count
	local flags
	local type
	local name

	# The program partx wants to see a whole disk.
	sectors=$(storage_sectors_of "$1")
	truncate --size=$((sectors * sector_bytes)) "$whole_disk"
	dd if="$1" of="$whole_disk" conv=notrunc status=none
	dd if="$2" of="$whole_disk" bs="$sector_bytes" \
		seek=$((sectors - table_copy_sectors)) conv=notrunc status=none

	while read -r start count flags type name; do
		# The names become file names, so they must be harmless.
		if [[ ! $name =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || [ -n "${first_result[$name]:-}" ]; then
			name=unnamed-at-sector-$start
		fi
		# The flags are used in calculations, so they must be a number.
		[[ $flags =~ ^0x[0-9a-f]{1,16}$ ]] || flags=0x0
		names_result+=("$name")
		first_result[$name]=$start
		count_result[$name]=$count
		flags_result[$name]=$flags
		types_result[$name]=$type
	done < <(partx --raw --noheadings --output START,SECTORS,FLAGS,TYPE,NAME "$whole_disk")
	rm -f "$whole_disk"

	[ "${#names_result[@]}" -gt 0 ] || die "the partition table is empty"
}

# Print which kind of layout some partition names are: android, debian or other.
# Usage: layout_of NAME...
layout_of() {
	local names=" $* "

	if [[ $names == *' system '* && $names == *' userdata '* ]]; then
		echo android
	elif [[ $names == *' boot '* && $names == *' rootfs '* ]]; then
		echo debian
	elif [[ $names == *' boot_a '* && $names == *' boot_b '* && $names == *' system_a '* &&
		$names == *' system_b '* && $names == *' userdata '* ]]; then
		# A/B slots, as on the Mi A1. Its table is the same with Android and Debian.
		echo ab
	else
		echo other
	fi
}

# Read the partition table of the dongle and its copy into files, and fill in the
# partition variables. Usage: read_partition_table TABLE_FILE COPY_FILE
read_partition_table() {
	read_sectors 0 "$table_sectors" "$1"
	storage_sectors=$(storage_sectors_of "$1")
	read_sectors $((storage_sectors - table_copy_sectors)) "$table_copy_sectors" "$2"
	parse_partition_table "$1" "$2" partition_names first_sector sector_count \
		partition_flags partition_types

	truncate --size=$((storage_sectors * sector_bytes)) "$disk_image"
	dongle_info[layout]=$(layout_of "${partition_names[@]}")
}

has_partition() {
	[ -n "${first_sector[$1]:-}" ]
}

# Print what a partition is for: firmware, wireless, calibration, bootloader,
# boot, system or other.
# Usage: purpose_of NAME SECTOR_COUNT
purpose_of() {
	case $1 in
		sbl1* | rpm* | tz* | hyp* | sdi* | DDR | ddr)  echo firmware ;;
		modem | modem_a | modem_b | wcnss | dsp)       echo wireless ;;
		modemst1 | modemst2 | fsg | fsc | persist)     echo calibration ;;
		aboot*)                                        echo bootloader ;;
		boot | boot_a | boot_b | recovery)             echo boot ;;
		rootfs | system | system_a | system_b | vendor | userdata | cache) echo system ;;
		*)
			# A big partition that we do not know probably belongs to the system.
			if [ "$(sectors_to_mb "$2")" -le 100 ]; then
				echo other
			else
				echo system
			fi
			;;
	esac
}


# ------------------------------------------------------------------------------
# Read single files from a partition of the dongle
#
# A system partition has gigabytes, but the files that tell what is installed are
# tiny. So we follow the filesystem to each file and read only those blocks.
# ------------------------------------------------------------------------------

# Run a command of debugfs on what we have of a partition. The options -c and -n
# make it accept that most of the filesystem is missing.
# Usage: look_into PARTITION COMMAND
look_into() {
	local offset=$((${first_sector[$1]} * sector_bytes))

	debugfs -c -n -R "$2" "$disk_image?offset=$offset" 2> /dev/null
}

# Read blocks of a filesystem. Neighbours are read together, which is faster.
# Usage: look_at_blocks PARTITION BLOCK_BYTES BLOCK...
look_at_blocks() {
	local partition=$1
	local sectors_per_block=$(($2 / sector_bytes))
	local start
	local count
	shift 2

	while read -r start count; do
		# Not a place inside the partition: the filesystem is not what we think.
		if [ $(((start + count) * sectors_per_block)) -gt "${sector_count[$partition]}" ]; then
			return 1
		fi
		look_at_sectors \
			$((${first_sector[$partition]} + start * sectors_per_block)) \
			$((count * sectors_per_block))
	done < <(
		printf '%s\n' "$@" | sort --numeric-sort --unique | awk '
			NR == 1            { start = $1; count = 1; next }
			$1 == start + count { count++; next }
			                   { print start, count; start = $1; count = 1 }
			END                { if (NR) print start, count }'
	)
}

# Print a file from a partition. Fails if it is not there.
# Usage: print_file PARTITION PATH
print_file() {
	local partition=$1
	local path=$2
	local block_bytes
	local inode=2               # the number of the top directory
	local inode_block
	local blocks
	local part
	local path_parts

	# The start of the filesystem describes the rest. 2 MB are enough for that.
	if [ ! -e "$work_dir/start-of-$partition" ]; then
		look_at_sectors "${first_sector[$partition]}" $((2 * 1024 * 1024 / sector_bytes))
		touch "$work_dir/start-of-$partition"
	fi
	block_bytes=$(look_into "$partition" 'show_super_stats -h' | awk '/^Block size:/ { print $3 }') || return 1
	[[ $block_bytes =~ ^(1024|2048|4096)$ ]] || return 1

	# Go through the directories, and then to the file itself ("" at the end).
	IFS=/ read -r -a path_parts <<< "${path#/}"
	for part in "${path_parts[@]}" ''; do
		# Where is the description of this directory or file, the inode?
		inode_block=$(look_into "$partition" "imap <$inode>" | sed -n 's/.*located at block \([0-9]*\),.*/\1/p') || return 1
		[ -n "$inode_block" ] || return 1
		look_at_blocks "$partition" "$block_bytes" "$inode_block" || return 1

		# Where is its content? Everything we look for is small.
		blocks=$(look_into "$partition" "blocks <$inode>" | tr -s ' ' '\n' | grep -E '^[0-9]+$' | head -n 64) || true
		if [ -n "$blocks" ]; then
			# shellcheck disable=SC2086       # one argument for each number
			look_at_blocks "$partition" "$block_bytes" $blocks || return 1
		fi

		if [ -n "$part" ]; then
			# The lines look like this: /12/100644/0/0/build.prop/4021/
			inode=$(look_into "$partition" "ls -p <$inode>" | awk -F/ -v name="$part" '$6 == name { print $2; exit }') || return 1
			[[ $inode =~ ^[1-9][0-9]*$ ]] || return 1
		fi
	done

	look_into "$partition" "cat <$inode>" | tr -d '\0'
}


# ------------------------------------------------------------------------------
# Which system is installed?
# ------------------------------------------------------------------------------

# Fill in dongle_info, from the partitions and a few small files.
detect_system() {
	dongle_info[system]=unknown
	case ${dongle_info[layout]} in
		android) detect_android ;;
		debian)  detect_linux rootfs boot ;;
		ab)      detect_slot ;;
	esac
	detect_bootloader
	detect_chip
}

# On a board with A/B slots, the stock bootloader starts the slot whose boot
# partition is marked active. Qualcomm's bits in the flags: 50 active, 54 started
# successfully, 55 unbootable. The active one also has its own type id. If these do
# not agree, slot is "unclear". Our Debian has its /boot in system_X, and / in
# userdata.
detect_slot() {
	local slot
	local flags
	local active=()

	for slot in a b; do
		flags=${partition_flags[boot_$slot]}
		if (((flags >> 50) & 1)); then
			active+=("$slot")
		fi
	done
	dongle_info[slot]=unclear
	if [ "${#active[@]}" = 1 ]; then
		slot=${active[0]}
		flags=${partition_flags[boot_$slot]}
		if ((!((flags >> 55) & 1))) && [ "${partition_types[boot_$slot]}" = "$active_boot_type" ]; then
			dongle_info[slot]=$slot
		fi
	fi

	if [ "${dongle_info[slot]}" = unclear ]; then
		return 0
	fi
	detect_linux userdata "system_${dongle_info[slot]}"
	if [ "${dongle_info[version]:-}" = 'could not be read' ]; then
		# No Linux in userdata: Android's own filesystem, or nothing.
		dongle_info[system]=unknown
		unset 'dongle_info[version]'
	fi
}

# Print a value from text with lines like name=value or name="value".
# Usage: value_of NAME TEXT
value_of() {
	awk -F= -v name="$1" '$1 == name { sub(/^[^=]*=/, ""); print; exit }' <<< "$2" |
		clean_text | sed 's/^"\(.*\)"$/\1/'
}

detect_android() {
	local properties

	dongle_info[system]=Android
	if ! properties=$(print_file system /build.prop); then
		dongle_info[version]='could not be read'
		return
	fi
	dongle_info[version]="Android $(value_of ro.build.version.release "$properties")"
	dongle_info[build]=$(value_of ro.build.display.id "$properties")
	dongle_info[built_on]=$(value_of ro.build.date "$properties")
	dongle_info[model]=$(value_of ro.product.model "$properties")
	dongle_info[board]=$(value_of ro.product.board "$properties")
}

# Usage: detect_linux ROOT_PARTITION BOOT_PARTITION
detect_linux() {
	local root=$1
	local boot=$2
	local os_release
	local boot_config

	dongle_info[system]=Linux
	if os_release=$(print_file "$root" /usr/lib/os-release); then
		if [ "$(value_of ID "$os_release")" = debian ]; then
			dongle_info[system]=Debian
		fi
		dongle_info[version]=$(value_of PRETTY_NAME "$os_release")
		dongle_info[host_name]=$(print_file "$root" /etc/hostname | clean_text) || true
	else
		dongle_info[version]='could not be read'
	fi

	if boot_config=$(print_file "$boot" /extlinux/extlinux.conf); then
		dongle_info[kernel]=$(awk '$1 == "linux" || $1 == "kernel" { print $2; exit }' <<< "$boot_config" | clean_text)
	fi
}

detect_bootloader() {
	dongle_info[bootloader]=unknown
	if [ "${dongle_info[layout]}" = ab ]; then
		detect_slot_bootloader
		return 0
	fi
	has_partition aboot || return 0

	read_sectors "${first_sector[aboot]}" "${sector_count[aboot]}" "$work_dir/bootloader"
	if grep --quiet --text --fixed-strings lk1st-msm8916 "$work_dir/bootloader"; then
		dongle_info[bootloader]=lk1st
	else
		dongle_info[bootloader]=factory
	fi
}

# On the Mi A1 the stock bootloader stays, and starts lk2nd from boot_X. Only the
# start of boot_X is read: lk2nd is much smaller than 1 MB.
detect_slot_bootloader() {
	local slot=${dongle_info[slot]}

	[[ $slot =~ ^[ab]$ ]] || return 0
	read_sectors "${first_sector[boot_$slot]}" 2048 "$work_dir/bootloader"
	if grep --quiet --text --fixed-strings lk2nd-msm8953 "$work_dir/bootloader"; then
		if grep --quiet --text --fixed-strings 'Fastboot mode was forced' "$work_dir/bootloader"; then
			dongle_info[bootloader]=lk2nd-fastboot
		else
			dongle_info[bootloader]=lk2nd
		fi
	elif [ "$(head --bytes=8 "$work_dir/bootloader")" = 'ANDROID!' ]; then
		dongle_info[bootloader]=android-boot-image
	fi
}

# The edl program learns two things on its first contact with the chip, and not
# again until the dongle is connected anew: its serial number, and whether it
# insists on the manufacturer's signature. So we write them down for the next script.
detect_chip() {
	local notes=$BACKUP_DIR/.last-dongle
	local saved_connection=
	local saved_serial=
	local saved_signatures=
	local saved_chip_id=

	dongle_info[signatures]=unknown
	# The chip's model, such as 0x000460e1 for MSM8953: the first half of the HWID.
	dongle_info[chip_id]=$(
		sed 's/\x1b\[[0-9;]*m//g' "$edl_log" |
			awk '$1 == "HWID:" && $2 ~ /^0x[0-9a-f]+$/ { print substr($2, 1, 10); exit }'
	)
	dongle_info[chip_serial]=$(
		sed 's/\x1b\[[0-9;]*m//g' "$edl_log" |
			awk '$1 == "Serial:" && $2 ~ /^0x[0-9a-f]+$/ { print $2; exit }'
	)
	if [ -n "${dongle_info[chip_serial]}" ]; then
		if grep --quiet 'Possibly unfused device' "$edl_log"; then
			dongle_info[signatures]=not-checked
		else
			dongle_info[signatures]=may-be-checked
		fi
		mkdir -p "$BACKUP_DIR"
		echo "$edl_connection ${dongle_info[chip_serial]} ${dongle_info[signatures]} ${dongle_info[chip_id]}" > "$notes"
	elif [ -f "$notes" ]; then
		read -r saved_connection saved_serial saved_signatures saved_chip_id < "$notes" || true
		if [ "$saved_connection" = "$edl_connection" ]; then
			dongle_info[chip_serial]=$saved_serial
			dongle_info[signatures]=$saved_signatures
			# Older notes do not have it.
			if [[ $saved_chip_id =~ ^0x[0-9a-f]+$ ]]; then
				dongle_info[chip_id]=$saved_chip_id
			fi
		fi
	fi
}

# Print what is known about a system, for people.
# Usage: describe_system MAP       (the name of a map like dongle_info)
describe_system() {
	local -n info=$1
	local label
	local name

	while read -r name label; do
		if [ -n "${info[$name]:-}" ]; then
			printf '%-13s%s\n' "$label" "${info[$name]}"
		fi
	done <<-END
		system System:
		version Version:
		build Build:
		built_on Built on:
		model Model:
		board Board:
		host_name Host name:
		kernel Kernel:
		slot Active slot:
		bootloader Bootloader:
		chip_id Chip model:
		chip_serial Chip serial:
	END
	case ${info[signatures]:-unknown} in
		not-checked)    echo 'Signatures:  probably not checked, so it can run other bootloaders' ;;
		may-be-checked) echo 'Signatures:  may be checked, so it might refuse other bootloaders' ;;
	esac
}

# Print everything we know about the connected dongle, for people.
show_dongle() {
	local name

	headline "This dongle"
	describe_system dongle_info
	echo "Storage:     $((storage_sectors / 2048)) MB in ${#partition_names[@]} partitions"
	echo
	printf '%-28s %8s  %s\n' PARTITION SIZE PURPOSE
	for name in "${partition_names[@]}"; do
		printf '%-28s %5s MB  %s\n' "$name" "$(size_mb "$name")" \
			"$(purpose_of "$name" "${sector_count[$name]}")"
	done
}


# ------------------------------------------------------------------------------
# The command "info"
# ------------------------------------------------------------------------------

show_info() {
	read -r -a edl <<< "$EDL_COMMAND"
	check_programs
	check_dongle_in_edl_mode

	prepare_edl "$(mktemp --directory)"
	trap 'rm -rf "$work_dir"' EXIT
	trap 'exit 130' INT TERM

	echo "Looking at the dongle. This only reads, and takes up to a minute ..."
	read_partition_table "$work_dir/partition-table.bin" "$work_dir/partition-table-copy.bin"
	detect_system
	show_dongle
}

# Only when this file was started as a program, and not loaded with "source"
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	set -Eeuo pipefail
	trap 'echo "ERROR: line $LINENO failed: $BASH_COMMAND" >&2' ERR

	if [ $# != 1 ] || [ "$1" != info ]; then
		die "usage: $0 info"
	fi
	show_info
fi
