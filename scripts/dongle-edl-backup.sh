#!/bin/bash
#
# Back up a dongle over EDL, Qualcomm's emergency download mode.
#
# Usage: scripts/dongle-edl-backup.sh [-y] [NAME]
#
# With -y, it asks nothing and backs up every partition.
#
# NAME is for you, to tell your dongles apart: dongle-2, for example.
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
# Its file backup-info.txt describes the dongle and the partitions, so that
# write-edl-images.sh can write the backup back.
#
# This script only reads. It never writes to a dongle and never restarts it.

# Stop at the first error, also inside functions and pipes, and treat unset
# variables as errors.
set -Eeuo pipefail

# When a command fails, say which one and where.
trap 'echo "ERROR: line $LINENO failed: $BASH_COMMAND" >&2' ERR

# Detecting the system and reading from the dongle. Also the settings EDL_COMMAND,
# how to run the edl program, and BACKUP_DIR, where the backups go.
source "$(dirname "$0")/edl-utils.sh"

# Partitions up to this size are read twice, to compare the two copies.
read_twice_up_to_mb=100

# The partitions to back up.
chosen_partitions=()


# ------------------------------------------------------------------------------
# 1. Look at the dongle
# ------------------------------------------------------------------------------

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

# Print the partitions for one purpose, separated by spaces.
partitions_for() {
	local purpose=$1
	local name

	for name in "${partition_names[@]}"; do
		if [ "$(purpose_of "$name" "${sector_count[$name]}")" = "$purpose" ]; then
			printf '%s ' "$name"
		fi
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
	offer system     "the ${dongle_info[system]} system, with all its files and settings"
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

# Ask for a few words about the dongle, for the backup's description.
ask_description() {
	description=
	[ "$assume_yes" != yes ] || return 0

	echo
	echo "Describe this dongle in a few words, such as the name printed on its circuit board."
	read -r -p "Description (or just press Enter): " description || description=
	description=$(clean_text <<< "$description")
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

# Were all partitions backed up?
is_complete() {
	[ "${#chosen_partitions[@]}" = "${#partition_names[@]}" ]
}

# Print "yes" or "no".
is_saved() {
	[ -f "$backup_dir/$1.img" ] && echo yes || echo no
}

# Describe this backup for programs: one name=value in each line, and then one line
# for each partition: name, first sector, sector count, purpose, saved or not.
write_backup_info() {
	local name

	{
		echo "format=1"
		echo "created=$(date '+%Y-%m-%d %H:%M')"
		echo "name=$dongle_name"
		echo "description=$description"
		echo "complete=$(is_complete && echo yes || echo no)"
		echo "storage_sectors=$storage_sectors"
		for name in layout system version build built_on model board host_name kernel \
			bootloader signatures chip_serial; do
			echo "$name=${dongle_info[$name]:-}"
		done
		for name in "${partition_names[@]}"; do
			echo "partition=$name ${first_sector[$name]} ${sector_count[$name]}" \
				"$(purpose_of "$name" "${sector_count[$name]}") $(is_saved "$name")"
		done
	} > "$backup_dir/$backup_info_name"
}

# Describe this backup for people, with how to use it.
write_readme() {
	local name

	{
		echo "Backup of a dongle, made by dongle-edl-backup.sh on $(date '+%Y-%m-%d %H:%M')"
		echo
		echo "Name:        $dongle_name"
		[ -z "$description" ] || echo "Description: $description"
		describe_system dongle_info
		echo
		echo "PARTITION                    FIRST SECTOR     SECTORS  BACKED UP"
		for name in "${partition_names[@]}"; do
			printf '%-28s %12s %11s  %s\n' "$name" \
				"${first_sector[$name]}" "${sector_count[$name]}" "$(is_saved "$name")"
		done
		echo
		echo "To write it back, with the dongle in EDL mode:"
		echo "  scripts/write-edl-images.sh restore-backup --backup-dir $final_dir"
		if ! is_complete; then
			echo
			echo "This backup is not complete. It can only be written to a dongle that still has"
			echo "the same partitions."
		fi
		echo
		echo "Never write it to another dongle: the calibration data is only for this one."
	} > "$backup_dir/README.txt"
}

finish() {
	(
		cd "$backup_dir"
		sha256sum -- *.img *.bin "$backup_info_name" README.txt > SHA256SUMS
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

usage() {
	die "usage: $0 [-y] [NAME]       (NAME: letters, numbers, and the characters - _ .)"
}

dongle_name=
for argument in "$@"; do
	case $argument in
		-y | --yes) assume_yes=yes ;;
		*)
			[ -z "$dongle_name" ] || usage
			[[ $argument =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || usage
			dongle_name=$argument
			;;
	esac
done
dongle_name=${dongle_name:-dongle}

read -r -a edl <<< "$EDL_COMMAND"
check_programs fallocate
check_dongle_in_edl_mode

final_dir=$BACKUP_DIR/$dongle_name-$(date +%Y-%m-%d-%H%M%S)
backup_dir=$final_dir.incomplete
mkdir -p "$backup_dir"
prepare_edl "$(mktemp --directory "$BACKUP_DIR/.work-XXXXXX")"
trap clean_up EXIT
trap 'echo; echo "Stopped. The incomplete backup was deleted." >&2; exit 130' INT TERM

echo "Looking at the dongle. This only reads, and takes up to a minute ..."
read_partition_table "$backup_dir/partition-table.bin" "$backup_dir/partition-table-copy.bin"
detect_system
show_dongle

choose_partitions
ask_description
confirm

back_up_partitions
write_backup_info
write_readme
finish
