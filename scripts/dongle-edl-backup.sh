#!/bin/bash
#
# Back up a dongle over EDL, Qualcomm's emergency download mode.
#
# Usage: scripts/dongle-edl-backup.sh [NAME]
#
# NAME is for you, to tell your dongles apart: stick-2, for example.
#
# What it does, in this order:
#
#   1. Look at the dongle, and show which system is installed and what is there.
#   2. Ask whether to include the bootloader, the boot partition and the system.
#   3. Read it all, and check the copies.
#
# Always included, because a dongle cannot work without them and some exist only
# once: the partition table, the low-level firmware, the Wi-Fi and modem firmware,
# and the calibration data with the IMEI.
#
# The backup goes to ~/dongle-backups/NAME-<date>-<time>/. Keep it private: the
# calibration data belongs to one dongle only, and a system contains passwords.
#
# This script only reads. It never writes to a dongle and never restarts it.

# Stop at the first error, also inside functions and pipes, and treat unset
# variables as errors.
set -Eeuo pipefail

# When a command fails, say which one and where.
trap 'echo "ERROR: line $LINENO failed: $BASH_COMMAND" >&2' ERR

# The same letters, numbers and sort order on every computer.
export LC_ALL=C

# Only you may read the files this script creates.
umask 077


# ------------------------------------------------------------------------------
# Settings
#
# Each one can be set as an environment variable of the same name.
# ------------------------------------------------------------------------------

# How to run the edl program (https://github.com/bkerler/edl). It can have
# several words: EDL_COMMAND='python3 /path/to/edl.py'
EDL_COMMAND=${EDL_COMMAND:-edl}

# Where the backups go.
BACKUP_DIR=${BACKUP_DIR:-$HOME/dongle-backups}


# ------------------------------------------------------------------------------
# Facts about the dongle
# ------------------------------------------------------------------------------

sector_bytes=512

# The partition table is at the start of the storage, with a copy at the end.
table_sectors=34
table_copy_sectors=33

# Partitions up to this size are read twice, to compare the two copies.
read_twice_up_to_mb=100

# Roughly how fast EDL reads. Only used to estimate the time.
megabytes_per_second=10

# A dongle in EDL mode has these USB numbers.
edl_usb_vendor=05c6
edl_usb_product=9008
usb_devices_dir=/sys/bus/usb/devices


# ------------------------------------------------------------------------------
# What this script finds out
# ------------------------------------------------------------------------------

# The partitions, in the order on the storage, and facts about each by its name.
partition_names=()
declare -A first_sector
declare -A sector_count

# The partitions to back up.
chosen_partitions=()

# What is installed: "Debian", "Android" or "unknown", with lines of details.
system_kind=unknown
system_details=()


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

# Ask a question. Only "y" or "yes" counts as a yes.
ask() {
	local answer

	read -r -p "$* [y/N] " answer || answer=
	[[ $answer =~ ^([yY]|[yY][eE][sS])$ ]]
}

# Print the size of a partition in megabytes, at least 1.
# Usage: size_mb PARTITION
size_mb() {
	local bytes=$((${sector_count[$1]} * sector_bytes))

	echo $(((bytes + 1024 * 1024 - 1) / (1024 * 1024)))
}

# Print the sizes of several partitions added up, in megabytes.
# Usage: total_mb PARTITION...
total_mb() {
	local total=0
	local name

	for name in "$@"; do
		total=$((total + $(size_mb "$name")))
	done
	echo "$total"
}

has_partition() {
	[ -n "${first_sector[$1]:-}" ]
}


# ------------------------------------------------------------------------------
# Read from the dongle
# ------------------------------------------------------------------------------

# Read sectors into a file. This is the only function that talks to the dongle.
# Usage: read_sectors FIRST_SECTOR COUNT FILE
read_sectors() {
	local first=$1
	local count=$2
	local file=$3
	local wanted_bytes=$((count * sector_bytes))
	local seconds=$((60 + wanted_bytes / 1000000))
	local file_bytes=0

	rm -f "$file"

	# "rs" means: read sectors. The edl program waits forever when the dongle is
	# gone, so it gets a time limit. It also does not always report errors, so
	# the size of the file decides. With "--foreground", Ctrl-C reaches it too.
	timeout --foreground "$seconds" "${edl[@]}" rs "$first" "$count" "$file" \
		>> "$edl_log" 2>&1 < /dev/null || true

	if [ -f "$file" ]; then
		file_bytes=$(stat --format=%s "$file")
	fi
	if [ "$file_bytes" != "$wanted_bytes" ]; then
		tail -n 5 "$edl_log" >&2
		die "reading from the dongle failed. Unplug it, enter EDL mode again and start over"
	fi
}

# Read sectors to look at them now. They go to disk_image, a file that is as big
# as the dongle's storage but only has the parts that we have read.
# Usage: look_at_sectors FIRST_SECTOR COUNT
look_at_sectors() {
	local first=$1
	local count=$2

	read_sectors "$first" "$count" "$work_dir/piece"
	dd if="$work_dir/piece" of="$disk_image" \
		bs="$sector_bytes" seek="$first" conv=notrunc status=none
}


# ------------------------------------------------------------------------------
# Read single files from a partition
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
# Before we start
# ------------------------------------------------------------------------------

check_programs() {
	local program

	for program in "${edl[0]}" debugfs partx timeout sha256sum fallocate; do
		if ! command -v "$program" > /dev/null; then
			die "this program is missing on your computer: $program"
		fi
	done

	# Does edl itself start? This does not talk to the dongle.
	if ! "${edl[@]}" --help > /dev/null 2>&1; then
		"${edl[@]}" --help 2>&1 | tail -n 3 >&2 || true
		die "the edl program does not work on your computer: $EDL_COMMAND"
	fi
}

# Stop unless exactly one dongle is connected in EDL mode.
check_dongle_in_edl_mode() {
	local device
	local found=0

	for device in "$usb_devices_dir"/*; do
		if [ "$(cat "$device/idVendor" 2> /dev/null)" = "$edl_usb_vendor" ] &&
			[ "$(cat "$device/idProduct" 2> /dev/null)" = "$edl_usb_product" ]; then
			found=$((found + 1))
		fi
	done

	case $found in
		0) die "no dongle in EDL mode found. Its USB number in lsusb would be $edl_usb_vendor:$edl_usb_product" ;;
		1) ;;
		*) die "$found dongles in EDL mode found. Connect only one, so they cannot be mixed up" ;;
	esac
}


# ------------------------------------------------------------------------------
# 1. Look at the dongle
# ------------------------------------------------------------------------------

# Read the partition table and its copy, and fill in the partition variables.
read_partition_table() {
	local last_sector
	local start
	local count
	local name

	read_sectors 0 "$table_sectors" "$backup_dir/partition-table.bin"
	if [ "$(dd if="$backup_dir/partition-table.bin" bs=1 skip=512 count=8 status=none | tr -d '\0')" != 'EFI PART' ]; then
		die "the storage has no partition table that this script knows"
	fi

	# Byte 32 of the header in sector 1 tells where the copy ends: in the last
	# sector of the storage.
	last_sector=$(od -An -t u8 -j $((sector_bytes + 32)) -N 8 "$backup_dir/partition-table.bin" | tr -d ' ')
	if [ "$last_sector" -le "$table_sectors" ]; then
		die "the partition table does not say where its copy is. It may be damaged"
	fi
	storage_sectors=$((last_sector + 1))
	table_copy_sector=$((storage_sectors - table_copy_sectors))
	read_sectors "$table_copy_sector" "$table_copy_sectors" "$backup_dir/partition-table-copy.bin"

	truncate --size=$((storage_sectors * sector_bytes)) "$disk_image"
	dd if="$backup_dir/partition-table.bin" of="$disk_image" conv=notrunc status=none
	dd if="$backup_dir/partition-table-copy.bin" of="$disk_image" \
		bs="$sector_bytes" seek="$table_copy_sector" conv=notrunc status=none

	while read -r start count name; do
		# The names become file names, so they must be harmless.
		if [[ ! $name =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || has_partition "$name"; then
			name=unnamed-at-sector-$start
		fi
		partition_names+=("$name")
		first_sector[$name]=$start
		sector_count[$name]=$count
	done < <(partx --raw --noheadings --output START,SECTORS,NAME "$disk_image")

	[ "${#partition_names[@]}" -gt 0 ] || die "the partition table is empty"
}

# Print what a partition is for: firmware, wireless, calibration, bootloader,
# boot, system or other.
# Usage: purpose_of PARTITION
purpose_of() {
	case $1 in
		sbl1* | rpm* | tz* | hyp* | sdi* | DDR | ddr)  echo firmware ;;
		modem | wcnss)                                 echo wireless ;;
		modemst1 | modemst2 | fsg | fsc | persist)     echo calibration ;;
		aboot*)                                        echo bootloader ;;
		boot | recovery)                               echo boot ;;
		rootfs | system | vendor | userdata | cache)   echo system ;;
		*)
			# Small unknown ones are always included. A big one is a question.
			if [ "$(size_mb "$1")" -le "$read_twice_up_to_mb" ]; then
				echo other
			else
				echo system
			fi
			;;
	esac
}

# Print the partitions for one purpose, separated by spaces.
partitions_for() {
	local purpose=$1
	local name

	for name in "${partition_names[@]}"; do
		if [ "$(purpose_of "$name")" = "$purpose" ]; then
			printf '%s ' "$name"
		fi
	done
}

# Find out which system is installed, from the partitions and a few small files.
detect_system() {
	if has_partition system && has_partition userdata; then
		system_kind=Android
		detect_android
	elif has_partition rootfs; then
		system_kind=Linux
		detect_linux
	fi
	detect_bootloader
}

# Add a line to the details, unless the value is empty.
# Usage: add_detail LABEL VALUE
add_detail() {
	if [ -n "$2" ]; then
		system_details+=("$(printf '%-13s%s' "$1" "$2")")
	fi
}

# Print a value from text with lines like name=value or name="value". Anything
# that is not a printable character is left out, as it comes from the dongle.
# Usage: value_of NAME TEXT
value_of() {
	awk -F= -v name="$1" '$1 == name { sub(/^[^=]*=/, ""); print; exit }' <<< "$2" |
		tr -cd '[:print:]' | sed 's/^"\(.*\)"$/\1/' | cut -c 1-80
}

detect_android() {
	local properties

	if ! properties=$(print_file system /build.prop); then
		add_detail 'Version:' 'could not be read'
		return
	fi
	add_detail 'Version:' "Android $(value_of ro.build.version.release "$properties")"
	add_detail 'Build:' "$(value_of ro.build.display.id "$properties")"
	add_detail 'Built on:' "$(value_of ro.build.date "$properties")"
	add_detail 'Model:' "$(value_of ro.product.model "$properties")"
	add_detail 'Board:' "$(value_of ro.product.board "$properties")"
}

detect_linux() {
	local os_release
	local boot_config

	if os_release=$(print_file rootfs /usr/lib/os-release); then
		if [ "$(value_of ID "$os_release")" = debian ]; then
			system_kind=Debian
		fi
		add_detail 'Version:' "$(value_of PRETTY_NAME "$os_release")"
		add_detail 'Host name:' "$(print_file rootfs /etc/hostname | tr -cd '[:print:]' | cut -c 1-80)"
	else
		add_detail 'Version:' 'could not be read'
	fi

	if has_partition boot && boot_config=$(print_file boot /extlinux/extlinux.conf); then
		add_detail 'Kernel:' "$(awk '$1 == "linux" || $1 == "kernel" { print $2; exit }' <<< "$boot_config" | tr -cd '[:print:]')"
	fi
}

detect_bootloader() {
	local file=$work_dir/bootloader

	has_partition aboot || return 0
	read_sectors "${first_sector[aboot]}" "${sector_count[aboot]}" "$file"
	if grep --quiet --text --fixed-strings lk1st-msm8916 "$file"; then
		add_detail 'Bootloader:' 'lk1st'
	else
		add_detail 'Bootloader:' 'not lk1st, probably from the factory'
	fi
}

# The edl program sees on the first contact whether the chip insists on the
# manufacturer's signature. It does not say so again until the next restart.
detect_signature_lock() {
	if grep --quiet 'Possibly unfused device' "$edl_log"; then
		add_detail 'Signatures:' 'probably not checked, so it can run other bootloaders'
	elif grep --quiet 'PK_HASH' "$edl_log"; then
		add_detail 'Signatures:' 'may be checked, so it might refuse other bootloaders'
	fi
}

show_dongle() {
	local detail
	local name

	headline "This dongle"
	echo "System:      $system_kind"
	for detail in "${system_details[@]}"; do
		echo "$detail"
	done
	echo "Storage:     $((storage_sectors / 2048)) MB in ${#partition_names[@]} partitions"
	echo
	printf '%-28s %8s  %s\n' PARTITION SIZE PURPOSE
	for name in "${partition_names[@]}"; do
		printf '%-28s %5s MB  %s\n' "$name" "$(size_mb "$name")" "$(purpose_of "$name")"
	done
}


# ------------------------------------------------------------------------------
# 2. Choose what to back up
# ------------------------------------------------------------------------------

choose_partitions() {
	local purpose

	headline "What to back up"
	echo "Always included, with the partition table:"
	for purpose in firmware wireless calibration other; do
		include_always "$purpose"
	done

	echo
	echo "You decide. To be able to go back to this system, say yes to all:"
	offer bootloader "the bootloader"
	offer boot       "the boot partition, with the kernel"
	offer system     "the $system_kind system, with all its files and settings"
}

# Usage: include_always PURPOSE
include_always() {
	local names

	read -r -a names <<< "$(partitions_for "$1")"
	[ "${#names[@]}" -gt 0 ] || return 0
	printf '  %-12s %s\n' "$1" "${names[*]}"
	chosen_partitions+=("${names[@]}")
}

# Ask about the partitions for one purpose.
# Usage: offer PURPOSE DESCRIPTION
offer() {
	local names
	local megabytes

	read -r -a names <<< "$(partitions_for "$1")"
	[ "${#names[@]}" -gt 0 ] || return 0
	megabytes=$(total_mb "${names[@]}")

	if ask "  Back up $2? (${names[*]}: $megabytes MB, $(estimated_time "$megabytes"))"; then
		chosen_partitions+=("${names[@]}")
	fi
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

# Warn about missing partitions, check the free space, and ask one last time.
confirm() {
	local megabytes
	local free_mb
	local name

	for name in modemst1 modemst2 persist modem; do
		has_partition "$name" || echo "WARNING: this dongle has no partition $name"
	done

	megabytes=$(total_mb "${chosen_partitions[@]}")
	free_mb=$(df --output=avail --block-size=1M "$backup_dir" | tail -n 1 | tr -d ' ')
	if [ "$free_mb" -lt $((megabytes + 200)) ]; then
		die "the backup needs $megabytes MB, but $BACKUP_DIR has only $free_mb MB free"
	fi

	echo
	echo "${#chosen_partitions[@]} of ${#partition_names[@]} partitions, $megabytes MB, go to"
	echo "$final_dir"
	if ! ask "Start?"; then
		echo "Nothing was backed up."
		exit 0
	fi
}


# ------------------------------------------------------------------------------
# 3. Back up and check
# ------------------------------------------------------------------------------

back_up_partitions() {
	local name

	headline "Reading. Do not unplug the dongle"
	for name in "${chosen_partitions[@]}"; do
		back_up_partition "$name"
	done
}

# Usage: back_up_partition PARTITION
back_up_partition() {
	local name=$1
	local image=$backup_dir/$name.img
	local second_copy=$work_dir/second-copy
	local result='read once'

	printf '%-28s %5s MB  ' "$name" "$(size_mb "$name")"
	if [ "$(size_mb "$name")" -gt "$read_twice_up_to_mb" ]; then
		printf '%s ... ' "$(estimated_time "$(size_mb "$name")")"
	fi
	read_sectors "${first_sector[$name]}" "${sector_count[$name]}" "$image"

	# The dongle runs nothing in EDL mode, so two copies must be the same.
	if [ "$(size_mb "$name")" -le "$read_twice_up_to_mb" ]; then
		read_sectors "${first_sector[$name]}" "${sector_count[$name]}" "$second_copy"
		if ! cmp --quiet "$image" "$second_copy"; then
			echo
			die "two copies of $name are different. Try another USB port or cable"
		fi
		rm -f "$second_copy"
		result='ok, read twice'
	fi
	if is_empty "$image"; then
		result="$result, but it is empty"
	fi
	echo "$result"

	# Long runs of zeros do not need space on your disk.
	fallocate --dig-holes "$image" 2> /dev/null || true
}

# Is there nothing but zeros (or nothing but ones) in a file?
is_empty() {
	[ "$(tr -d '\0' < "$1" | head --bytes=1 | wc --bytes)" = 0 ] ||
		[ "$(tr -d '\377' < "$1" | head --bytes=1 | wc --bytes)" = 0 ]
}

# Write down what this backup is, and how to use it.
write_information() {
	local detail
	local name

	{
		echo "Backup of a dongle, made by dongle-edl-backup.sh on $(date '+%Y-%m-%d %H:%M')"
		echo
		echo "System:      $system_kind"
		for detail in "${system_details[@]}"; do
			echo "$detail"
		done
		# The chip's identity. The edl program shows it on the first contact only.
		sed 's/\x1b\[[0-9;]*m//g' "$edl_log" | grep -E '^(HWID|PK_HASH|Serial):' | sort --unique || true
		echo
		echo "PARTITION                    FIRST SECTOR     SECTORS  BACKED UP"
		for name in "${partition_names[@]}"; do
			printf '%-28s %12s %11s  %s\n' "$name" \
				"${first_sector[$name]}" "${sector_count[$name]}" \
				"$([ -f "$backup_dir/$name.img" ] && echo yes || echo no)"
		done
		echo
		echo "To write one partition back, in EDL mode, when the partition table is the same:"
		echo "  edl w NAME NAME.img"
		echo "To write the partition table back first, if it was changed:"
		echo "  edl ws 0 partition-table.bin"
		echo "  edl ws $table_copy_sector partition-table-copy.bin"
		echo
		echo "Never write modemst1, modemst2, fsg, fsc or persist to another dongle."
	} > "$backup_dir/README.txt"
}

finish() {
	(
		cd "$backup_dir"
		sha256sum -- *.img *.bin README.txt > SHA256SUMS
	)
	mv "$backup_dir" "$final_dir"

	headline "Done"
	echo "Backup: $final_dir ($(du --summarize --human-readable "$final_dir" | cut -f 1) on disk)"
	echo "What is in it, and how to write it back: README.txt"
	echo "To check it later: cd into it and run: sha256sum -c SHA256SUMS"
	echo
	echo "The dongle was not changed, and is still in EDL mode. Keep the backup private."
}

# Delete our temporary files, also after an error. A backup that is not complete
# is deleted too, so that nobody relies on it.
clean_up() {
	rm -rf "$work_dir" "$backup_dir"
}


# ------------------------------------------------------------------------------
# Start here
# ------------------------------------------------------------------------------

dongle_name=${1:-dongle}
if [ $# -gt 1 ] || [[ ! $dongle_name =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
	die "usage: $0 [NAME]       (NAME: letters, numbers, and the characters - _ .)"
fi

read -r -a edl <<< "$EDL_COMMAND"
check_programs
check_dongle_in_edl_mode

final_dir=$BACKUP_DIR/$dongle_name-$(date +%Y-%m-%d-%H%M%S)
backup_dir=$final_dir.incomplete
mkdir -p "$backup_dir"
work_dir=$(mktemp --directory "$BACKUP_DIR/.work-XXXXXX")
trap clean_up EXIT
trap 'echo; echo "Stopped. The incomplete backup was deleted." >&2; exit 130' INT TERM

edl_log=$work_dir/edl.log
disk_image=$work_dir/disk
touch "$edl_log"

echo "Looking at the dongle. This only reads, and takes up to a minute ..."
read_partition_table
detect_system
detect_signature_lock
show_dongle

choose_partitions
confirm

back_up_partitions
write_information
finish
