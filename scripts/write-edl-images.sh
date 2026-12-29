#!/bin/bash
#
# Write Debian, or a backup, to a dongle or the Mi A1 over EDL, Qualcomm's emergency
# download mode.
#
# Usage:
#
#   scripts/write-edl-images.sh write-images --img-dir DIR
#       [--reference-dir DIR] [--backup-dir DIR]
#   scripts/write-edl-images.sh write-images --device xiaomi-mia1 --img-dir DIR
#
#       Install the images that prepare-edl-images.sh made. What happens depends
#       on what is on the dongle now:
#
#         our Debian   Only the partitions boot and rootfs are replaced.
#         Android      The dongle is converted: new partition table, low-level
#                      firmware, bootloader, boot and rootfs. It keeps its own
#                      calibration data and IMEI.
#
#       The bootloader is in DIR too. A conversion needs two more things. They are
#       looked for in ~/dongle-backups, or you can name them:
#
#         --backup-dir      the complete backup of this dongle. It is the way back.
#         --reference-dir   a backup of another dongle of the same board that runs
#                           our Debian. The low-level firmware sbl1, rpm and tz
#                           comes from there. It belongs to Qualcomm, so it is not
#                           part of this project.
#
#       The new partition table is made from the layout file in dongle/.
#
#       With --device xiaomi-mia1, for the Xiaomi Mi A1: the images from
#       "prepare-edl-images.sh --device xiaomi-mia1". Its partition table, firmware,
#       stock bootloader and calibration data stay. Only three partitions of the
#       active slot X are written: userdata (Debian), system_X (/boot) and boot_X
#       (lk2nd, last). The board must already be unlocked.
#
#   scripts/write-edl-images.sh restore-backup --backup-dir DIR
#
#       Write a backup from dongle-edl-backup.sh back. What happens depends on the
#       partitions on the dongle:
#
#         same as in the backup   They stay, and get the contents from the backup.
#         different               The partition table is restored too. This is how a
#                                 dongle goes back from Debian to Android. It needs
#                                 a complete backup.
#
# restore-backup is only for the dongles: the Mi A1's backups are made another way.
#
# For the Mi A1, the edl program must send the Xiaomi loader that fits the board.
# Set EDL_LOADER to it. If it is not set, the loader is looked for in
# ~/msm8953-debian-tissot/tools/edl/Loaders/xiaomi/ (XIAOMI_MIA1_DIR sets another
# folder than ~/msm8953-debian-tissot), and so is the edl program, when
# EDL_COMMAND is not set.
#
# With -y, after either command, it asks nothing: it starts without the word to
# confirm, and you vouch that the board and the button are right. It still stops when
# it is not sure that a backup is from this dongle, or that the firmware fits.
#
# The script downloads nothing. It first shows what is installed on the dongle and
# what it is going to do. Without -y, it writes nothing until you type a word. Then it
# reads everything back, and restarts the dongle only if all of it is right.

# Stop at the first error, also inside functions and pipes, and treat unset
# variables as errors.
set -Eeuo pipefail

# When a command fails, say which one and where.
trap 'echo "ERROR: line $LINENO failed: $BASH_COMMAND" >&2' ERR

# Which settings were given, before edl-utils.sh fills in those of the dongle.
edl_command_given=${EDL_COMMAND:+yes}
backup_dir_given=${BACKUP_DIR:+yes}

# Detecting the system and reading from the dongle. Also the settings EDL_COMMAND,
# how to run the edl program, EDL_LOADER, and BACKUP_DIR, where the backups are.
source "$(dirname "$0")/edl-utils.sh"


# ------------------------------------------------------------------------------
# The layout of our Debian: where the content of each partition comes from when an
# Android dongle is converted
# ------------------------------------------------------------------------------

# The name that is printed on the circuit board of the dongles this is for.
board_name=HMUF02

# The partitions of our Debian, as input for sfdisk
layout_file=$(cd "$(dirname "$0")/.." && pwd)/dongle/msm8916-hmuf02-v5-gpt-layout.sfdisk

# Qualcomm's firmware, the same for every dongle of this board: from the reference.
partitions_from_reference=(sbl1 tz rpm)

# From our own bootloader build, which is next to the images. A * stands for the version.
declare -A bootloader_files=(
	[aboot]='lk1st-msm8916-hmuf02-v5-*.mbn'
	[hyp]='qhypstub-msm8916.mbn'
)

# These belong to one dongle only, or were made for it: from its own backup.
partitions_from_backup=(modem modemst1 modemst2 fsg fsc persist sec)

# The system: from the images.
declare -A image_files=(
	[boot]=boot.img
	[rootfs]=debian-rootfs.img
)


# ------------------------------------------------------------------------------
# The Mi A1 (xiaomi-mia1): what is written there
# ------------------------------------------------------------------------------

# The folder of the downloads, images, tools and backups.
xiaomi_mia1_dir=${XIAOMI_MIA1_DIR:-$HOME/msm8953-debian-tissot}

# The chip, as edl reports it: MSM8953.
xiaomi_mia1_chip_id=0x000460e1

# The Xiaomi loader for this board (its signature fits the board's key), and the
# edl program, if they are not named.
xiaomi_mia1_loader=$xiaomi_mia1_dir/tools/edl/Loaders/xiaomi/000460e100000000_57158eaf1814d78f.bin
xiaomi_mia1_edl=$xiaomi_mia1_dir/tools/venv-edl/bin/edl

# lk2nd, in the image folder. Not the "-fastboot" build: it never starts a kernel.
xiaomi_mia1_lk2nd_pattern='lk2nd-msm8953-*-nobara.img'

# Partitions that only this board has, so that the table is recognised as the Mi A1's.
xiaomi_mia1_partitions=(persist modemst1 modemst2 fsg devinfo modem_a modem_b dsp)

# The only partitions that are written, with X the active slot. Set by plan_xiaomi_mia1.
xiaomi_mia1_writable=()

# The device: dongle or xiaomi-mia1. Set by --device.
device=dongle
device_name="the dongle"


# ------------------------------------------------------------------------------
# What is going to be written
# ------------------------------------------------------------------------------

# One entry for each file: where it goes, the file, and a name and text to show.
write_sectors=()
write_files=()
write_names=()
write_texts=()

# The new partition table and its copy, and where they come from. Empty when the old
# one stays.
new_table=
new_table_copy=
new_table_text=

# Set while the dongle is only partly written.
dongle_is_changing=

# What the backup says about itself: the same names as in dongle_info, and more.
declare -A backup_info
backup_names=()
declare -A backup_first
declare -A backup_count


# ------------------------------------------------------------------------------
# Check files on this computer
# ------------------------------------------------------------------------------

# Stop if a directory is incomplete, or a file in it was changed or damaged.
# Usage: check_directory DIRECTORY FILE...
check_directory() {
	local directory=$1
	local file
	shift

	for file in SHA256SUMS "$@"; do
		[ -f "$directory/$file" ] || die "$directory has no $file"
	done
	(
		cd "$directory"
		sha256sum --check --quiet SHA256SUMS
	) || die "the files in $directory are damaged or were changed"

	# A file that is not in the list would not have been checked.
	for file in "$@"; do
		if ! awk '{ print $2 }' "$directory/SHA256SUMS" | grep --quiet --line-regexp --fixed-strings -- "$file"; then
			die "$directory/SHA256SUMS does not list $file"
		fi
	done
}

# Fill in the backup variables. Everything about the partitions comes from the
# backed-up partition table itself. The rest comes from backup-info.txt. Backups
# that are older than this file only have README.txt, which has less.
# Usage: load_backup DIRECTORY
load_backup() {
	local directory=$1
	local name
	local value
	local text

	backup_names=()
	backup_first=()
	backup_count=()
	backup_info=()
	parse_partition_table "$directory/partition-table.bin" "$directory/partition-table-copy.bin" \
		backup_names backup_first backup_count

	if [ -f "$directory/$backup_info_name" ]; then
		text=$(< "$directory/$backup_info_name")
		if [ "$(value_of format "$text")" != 1 ]; then
			die "$directory/$backup_info_name has a format that this script does not know"
		fi
		for name in created name description system version build built_on model board \
			host_name kernel bootloader signatures chip_serial; do
			backup_info[$name]=$(value_of "$name" "$text")
		done
	elif [ -f "$directory/README.txt" ]; then
		while IFS=: read -r name value; do
			value=$(sed 's/^ *//' <<< "$value" | clean_text)
			case $name in
				System)     backup_info[system]=$value ;;
				Version)    backup_info[version]=$value ;;
				Build)      backup_info[build]=$value ;;
				'Built on') backup_info[built_on]=$value ;;
				Model)      backup_info[model]=$value ;;
				'Host name') backup_info[host_name]=$value ;;
				Kernel)     backup_info[kernel]=$value ;;
				Serial)     backup_info[chip_serial]=$value ;;
				Signatures)
					case $value in
						'probably not checked'*) backup_info[signatures]=not-checked ;;
						*)                       backup_info[signatures]=may-be-checked ;;
					esac
					;;
			esac
		done < <(sed '/^PARTITION/,$d' "$directory/README.txt")
	fi

	# These we can see for ourselves.
	backup_info[storage_sectors]=$(storage_sectors_of "$directory/partition-table.bin")
	backup_info[layout]=$(layout_of "${backup_names[@]}")
	if [ -f "$directory/aboot.img" ]; then
		backup_info[bootloader]=factory
		if grep --quiet --text --fixed-strings lk1st-msm8916 "$directory/aboot.img"; then
			backup_info[bootloader]=lk1st
		fi
	fi
	backup_info[complete]=yes
	for name in "${backup_names[@]}"; do
		[ -f "$directory/$name.img" ] || backup_info[complete]=no
	done
}

# Check that every file of a backup is listed, undamaged, and as big as its
# partition. Usage: check_backup DIRECTORY       (after load_backup)
check_backup() {
	local directory=$1
	local name
	local files=(partition-table.bin partition-table-copy.bin)

	for name in "${backup_names[@]}"; do
		if [ -f "$directory/$name.img" ]; then
			files+=("$name.img")
			if [ "$(stat --format=%s "$directory/$name.img")" != $((backup_count[$name] * sector_bytes)) ]; then
				die "$directory/$name.img is not as big as its partition"
			fi
		fi
	done
	[ "${#files[@]}" -gt 2 ] || die "$directory has no partitions"
	check_directory "$directory" "${files[@]}"
}


# ------------------------------------------------------------------------------
# Does the backup belong to the connected dongle?
# ------------------------------------------------------------------------------

# Read the modem data of the dongle, which no other dongle has. Only once.
read_own_modem_data() {
	local name

	for name in modemst1 modemst2; do
		if has_partition "$name" && [ ! -f "$work_dir/own-$name" ]; then
			read_sectors "${first_sector[$name]}" "${sector_count[$name]}" "$work_dir/own-$name"
		fi
	done
}

# Print "yes", "no", or "unknown" if there is no proof.
# Usage: is_from_this_dongle DIRECTORY       (after load_backup)
is_from_this_dongle() {
	local directory=$1
	local name

	# The serial number of the chip never changes.
	if [ -n "${dongle_info[chip_serial]:-}" ] && [ -n "${backup_info[chip_serial]:-}" ]; then
		if [ "${dongle_info[chip_serial]}" = "${backup_info[chip_serial]}" ]; then
			echo yes
		else
			echo no
		fi
		return
	fi

	# The modem data changes while Android runs. So only equal data proves anything.
	for name in modemst1 modemst2; do
		if [ -f "$work_dir/own-$name" ] && [ -f "$directory/$name.img" ] &&
			! is_empty "$directory/$name.img" &&
			cmp --quiet "$work_dir/own-$name" "$directory/$name.img"; then
			echo yes
			return
		fi
	done
	echo unknown
}

# Stop if a backup is from another dongle: its calibration data would be wrong.
# Usage: require_own_backup DIRECTORY
require_own_backup() {
	case $(is_from_this_dongle "$1") in
		yes)
			echo "The backup is from this dongle."
			;;
		no)
			die "the backup is from another dongle. Its calibration data and IMEI must not be written to this one"
			;;
		unknown)
			if [ -z "${dongle_info[chip_serial]:-}" ]; then
				die "cannot tell whether the backup is from this dongle. Unplug it, enter EDL mode again, and start over. Then it tells its serial number"
			fi
			echo "WARNING: this backup does not have the serial number of its chip, and the modem data"
			echo "is different. So it may be from another dongle. Its calibration data and IMEI would"
			echo "then be wrong for this one."
			ask_person "Are you sure that this backup is from this dongle?" || die "stopped. Nothing was written"
			;;
	esac
}

# Do the dongle and the loaded backup have the same partitions at the same places?
same_layout_as_backup() {
	local name

	[ "$storage_sectors" = "${backup_info[storage_sectors]}" ] || return 1
	[ "${partition_names[*]}" = "${backup_names[*]}" ] || return 1
	for name in "${backup_names[@]}"; do
		[ "${first_sector[$name]}" = "${backup_first[$name]}" ] || return 1
		[ "${sector_count[$name]}" = "${backup_count[$name]}" ] || return 1
	done
}


# ------------------------------------------------------------------------------
# Plan: restore-backup
# ------------------------------------------------------------------------------

plan_restore() {
	local name

	[ -n "$backup_dir" ] || usage
	[ "$device" = dongle ] || die "restore-backup is only for the dongles"
	[ "${dongle_info[layout]}" != ab ] ||
		die "this board has A/B slots, so it is not a dongle. restore-backup is only for the dongles"
	[ -f "$backup_dir/partition-table.bin" ] || die "$backup_dir is not a backup from dongle-edl-backup.sh"

	headline "The backup"
	load_backup "$backup_dir"
	describe_system backup_info
	[ -z "${backup_info[description]:-}" ] || echo "Description: ${backup_info[description]}"
	echo "Complete:    ${backup_info[complete]}"
	echo "Checking its files ..."
	check_backup "$backup_dir"
	read_own_modem_data
	require_own_backup "$backup_dir"

	if [ "$storage_sectors" != "${backup_info[storage_sectors]}" ]; then
		die "the storage of this dongle has another size than that in the backup"
	fi

	if same_layout_as_backup; then
		plan_text="The partitions are the same as in the backup, so the partition table stays."
	else
		if [ "${backup_info[complete]}" != yes ]; then
			die "the dongle has other partitions than the backup. To change them, the backup must be complete, but this one is not"
		fi
		new_table=$backup_dir/partition-table.bin
		new_table_copy=$backup_dir/partition-table-copy.bin
		new_table_text=backup
		plan_text="The partitions are different from the backup, so the partition table is restored too."
	fi

	for name in "${backup_names[@]}"; do
		if [ -f "$backup_dir/$name.img" ]; then
			add_write "${backup_first[$name]}" "$backup_dir/$name.img" "$name" 'backup'
		fi
	done
	confirm_word=restore
	result_text="The dongle has the ${backup_info[system]:-unknown} system from the backup again."
	if [ -f "$backup_dir/rootfs.img" ] || [ -f "$backup_dir/system.img" ]; then
		loss_text="The ${dongle_info[system]} system that is on the dongle now, with all its files, will be replaced."
	else
		loss_text="Only the partitions above are replaced. The backup does not have the system itself."
		result_text="The partitions from the backup are restored."
	fi
}


# ------------------------------------------------------------------------------
# Plan: write-images
# ------------------------------------------------------------------------------

plan_images() {
	[ -n "$img_dir" ] || usage

	headline "The images"
	check_images
	echo "Debian images for the host name $new_host_name, kernel $new_kernel"
	echo "Kernel options: $new_options"

	if [ "$device" = xiaomi-mia1 ]; then
		plan_xiaomi_mia1
		return
	fi
	case ${dongle_info[layout]}-${dongle_info[bootloader]} in
		debian-lk1st) plan_update ;;
		android-*)    plan_conversion ;;
		debian-*)
			die "the dongle has partitions for Debian, but not the bootloader lk1st. It would not start our images"
			;;
		ab-*)
			die "this board has A/B slots, so it is not a dongle. For the Mi A1, add --device xiaomi-mia1"
			;;
		*)
			die "this script does not know the partitions on this dongle, so it cannot tell what to keep"
			;;
	esac
}

check_images() {
	local boot_config

	check_directory "$img_dir" "${image_files[@]}"
	e2fsck -f -n "$img_dir/boot.img" > /dev/null 2>&1 || die "boot.img has a damaged filesystem"
	e2fsck -f -n "$img_dir/debian-rootfs.img" > /dev/null 2>&1 || die "debian-rootfs.img has a damaged filesystem"

	boot_config=$(debugfs -R 'cat /extlinux/extlinux.conf' "$img_dir/boot.img" 2> /dev/null)
	grep --quiet '^label ' <<< "$boot_config" ||
		die "boot.img has no label in extlinux.conf, so the bootloader would not start it. Make new images with prepare-edl-images.sh"
	new_kernel=$(awk '$1 == "linux" { print $2; exit }' <<< "$boot_config" | clean_text)

	# The device tree's name starts with the chip's: msm8916-... or msm8953-...
	if ! awk '$1 == "fdt" { print $2 }' <<< "$boot_config" | grep --quiet "/$images_soc-"; then
		die "boot.img is not for $device_name: its device tree is not for $images_soc. Make new images with prepare-edl-images.sh --device $device"
	fi

	new_options=$(sed -n 's/^ *append //p' <<< "$boot_config" | tr -cd '[:print:]')
	new_host_name=$(debugfs -R 'cat /etc/hostname' "$img_dir/debian-rootfs.img" 2> /dev/null | clean_text)
}

# Our Debian is there already: replace boot and rootfs, and nothing else.
plan_update() {
	local name

	for name in boot rootfs; do
		add_image "$name" "${first_sector[$name]}" "${sector_count[$name]}"
	done
	plan_text="The dongle has the partitions and the bootloader for our Debian, so both stay."
	loss_text="The system that is on the dongle now, with all its files, will be replaced."
	result_text="The new Debian is installed."
	confirm_word=write
}

# The Mi A1: write Debian into the active slot, and keep everything else.
plan_xiaomi_mia1() {
	local slot=${dongle_info[slot]:-}
	local other
	local name
	local found
	local lk2nd

	[ "${dongle_info[layout]}" = ab ] || die "this board has no A/B slots, so it is not the Mi A1"
	for name in "${xiaomi_mia1_partitions[@]}"; do
		has_partition "$name" || die "this board has no partition $name, so it is not the Mi A1"
	done
	if [ -n "${dongle_info[chip_id]:-}" ] && [ "${dongle_info[chip_id]}" != "$xiaomi_mia1_chip_id" ]; then
		die "the chip is ${dongle_info[chip_id]}, not MSM8953 ($xiaomi_mia1_chip_id). This is not the Mi A1"
	fi
	case $slot in
		a) other=b ;;
		b) other=a ;;
		*)
			die "it is not clear which slot starts: the flags and type ids of boot_a and boot_b do not agree. Nothing was written"
			;;
	esac

	headline "Slot $slot"
	xiaomi_mia1_writable=("boot_$slot" "system_$slot" userdata)
	echo "The stock bootloader starts slot $slot. Written: ${xiaomi_mia1_writable[*]}"

	# lk2nd looks for extlinux.conf on all ext2 filesystems, and may start the first
	# one it finds. So the other slot and the root filesystem must have none.
	if print_file "system_$other" /extlinux/extlinux.conf > /dev/null 2>&1; then
		die "system_$other has an extlinux.conf too, so lk2nd might start that one. Erase it first (it is not the active slot)"
	fi
	if [ -n "$(debugfs -R 'cat /extlinux/extlinux.conf' "$img_dir/debian-rootfs.img" 2> /dev/null)" ]; then
		die "debian-rootfs.img has an /extlinux/extlinux.conf, so lk2nd might start that one"
	fi

	# lk2nd: the normal build, which starts the kernel. It needs whole sectors.
	# shellcheck disable=SC2206              # the shell looks for the file
	found=("$img_dir"/$xiaomi_mia1_lk2nd_pattern)
	if [ "${#found[@]}" != 1 ] || [ ! -f "${found[0]}" ]; then
		die "$img_dir must have exactly one file $xiaomi_mia1_lk2nd_pattern. Make new images with prepare-edl-images.sh --device xiaomi-mia1"
	fi
	check_directory "$img_dir" "$(basename "${found[0]}")"
	lk2nd=$work_dir/new-boot
	cp "${found[0]}" "$lk2nd"
	truncate --size=%$sector_bytes "$lk2nd"
	grep --quiet --text --fixed-strings lk2nd-msm8953 "$lk2nd" || die "$(basename "${found[0]}") is not lk2nd for MSM8953"
	if grep --quiet --text --fixed-strings 'Fastboot mode was forced' "$lk2nd"; then
		die "$(basename "${found[0]}") is the lk2nd build that only enters fastboot. It would not start Debian"
	fi

	# Our device tree has the display off, so lk2nd must stop the splash of the
	# phone's bootloader. Otherwise RAM gets about 30 times slower.
	grep --quiet --text --fixed-strings 'Continuous splash stopped' "$lk2nd" ||
		die "$(basename "${found[0]}") does not switch off the splash, so RAM may get very slow. Use a newer lk2nd build, with stop_splash on"
	echo "Bootloader:  $(basename "${found[0]}")"

	# The bootloader comes last: if the writing stops before it, the lk2nd that is
	# there now still starts.
	add_slot_file userdata "$img_dir/debian-rootfs.img" 'new image'
	add_slot_file "system_$slot" "$img_dir/boot.img" 'new image (/boot)'
	add_slot_file "boot_$slot" "$lk2nd" 'lk2nd'

	plan_text="The Mi A1 keeps its partitions, its firmware, its stock bootloader and its calibration data. Only slot $slot and userdata are written."
	loss_text="What is in userdata now (${dongle_info[version]:-${dongle_info[system]}}), system_$slot and boot_$slot will be replaced."
	result_text="Debian is installed in slot $slot."
	confirm_word=write
}

# Usage: add_slot_file PARTITION FILE TEXT
add_slot_file() {
	if [ "$(stat --format=%s "$2")" -gt $((sector_count[$1] * sector_bytes)) ]; then
		die "$(basename "$2") is too big for the partition $1"
	fi
	add_write "${first_sector[$1]}" "$2" "$1" "$3"
}

# Usage: add_image PARTITION FIRST_SECTOR SECTOR_COUNT
add_image() {
	local file=$img_dir/${image_files[$1]}

	if [ "$(stat --format=%s "$file")" -gt $(($3 * sector_bytes)) ]; then
		die "${image_files[$1]} is too big for the partition $1"
	fi
	add_write "$2" "$file" "$1" 'new image'
}

# Android is there: everything is replaced except what belongs to this dongle only.
plan_conversion() {
	local name
	local new_names=()
	local -A new_first=()
	local -A new_count=()
	local file
	local known

	headline "Looking for what a conversion needs"
	read_own_modem_data
	[ -n "$backup_dir" ] || find_own_backup
	load_backup "$backup_dir"
	[ "${backup_info[layout]}" = android ] || die "$backup_dir is not the backup of a dongle with Android"
	[ "${backup_info[complete]}" = yes ] ||
		die "the backup is not complete, so there would be no way back to Android. Make a new one, and answer yes to every question"
	echo "Backup:      $backup_dir"
	check_backup "$backup_dir"
	require_own_backup "$backup_dir"
	check_calibration_data
	check_signatures

	prepare_bootloader

	[ -n "$reference_dir" ] || find_reference
	echo "Reference:   $reference_dir"
	check_reference

	make_partition_table
	parse_partition_table "$new_table" "$new_table_copy" new_names new_first new_count
	for name in "${new_names[@]}"; do
		known=" ${partitions_from_reference[*]} / ${partitions_from_backup[*]} "
		if [ -n "${image_files[$name]:-}" ]; then
			add_image "$name" "${new_first[$name]}" "${new_count[$name]}"
			continue
		elif [[ ${known%/*} == *" $name "* ]]; then
			file=$reference_dir/$name.img
			add_write "${new_first[$name]}" "$file" "$name" 'reference'
		elif [ -n "${bootloader_files[$name]:-}" ]; then
			file=$work_dir/new-$name
			add_write "${new_first[$name]}" "$file" "$name" 'our bootloader build'
		elif [[ ${known#*/} == *" $name "* ]]; then
			file=$backup_dir/$name.img
			add_write "${new_first[$name]}" "$file" "$name" 'its own, from the backup'
		else
			die "$layout_file has a partition that this script does not know: $name"
		fi
		if [ "$(stat --format=%s "$file")" -gt $((new_count[$name] * sector_bytes)) ]; then
			die "$file is too big for its partition"
		fi
	done
	if [ "${#new_names[@]}" != $((${#partitions_from_reference[@]} + ${#bootloader_files[@]} +
		${#partitions_from_backup[@]} + ${#image_files[@]})) ]; then
		die "$layout_file does not have all the partitions that Debian needs"
	fi

	ask "Is $board_name printed on the circuit board of this dongle?" ||
		die "the conversion is only for $board_name boards. Nothing was written"
	plan_text="The dongle has Android, so it is converted: it gets the partitions and the bootloader for Debian."
	loss_text="Android and everything that is stored on the dongle will be replaced."
	result_text="The dongle is converted to Debian. Keep the backup: it is the way back to Android."
	confirm_word=convert
}

# Find the newest complete Android backup of the connected dongle.
find_own_backup() {
	local directory

	while read -r directory; do
		load_backup "$directory"
		if [ "${backup_info[layout]}" = android ] && [ "${backup_info[complete]}" = yes ] &&
			[ "$(is_from_this_dongle "$directory")" = yes ]; then
			backup_dir=$directory
			return
		fi
	done < <(list_backups)
	die "found no complete backup of this dongle in $BACKUP_DIR. Make one first with dongle-edl-backup.sh, and answer yes to every question"
}

# Check lk1st and qhypstub. The dongle can only write whole sectors, so make copies
# that are filled up with zeros: the files new-aboot and new-hyp in work_dir.
prepare_bootloader() {
	local name
	local found

	for name in "${!bootloader_files[@]}"; do
		# The pattern is not in quotes, so that the shell looks for the file.
		# shellcheck disable=SC2206
		found=("$img_dir"/${bootloader_files[$name]})
		if [ "${#found[@]}" != 1 ] || [ ! -f "${found[0]}" ]; then
			die "$img_dir must have exactly one file ${bootloader_files[$name]}, which Android dongles need. Make new images with prepare-edl-images.sh"
		fi
		check_directory "$img_dir" "$(basename "${found[0]}")"
		echo "Bootloader:  $(basename "${found[0]}")"
		cp "${found[0]}" "$work_dir/new-$name"
		truncate --size=%$sector_bytes "$work_dir/new-$name"
	done
	grep --quiet --text --fixed-strings lk1st-msm8916 "$work_dir/new-aboot" || die "the bootloader is not lk1st"
	grep --quiet --text --fixed-strings qhypstub "$work_dir/new-hyp" || die "the file for hyp is not qhypstub"
}

# Make the partition table for Debian from the layout file, with new unique ids. The
# results are the files new_table and new_table_copy.
make_partition_table() {
	local whole_disk=$work_dir/new-table-disk

	[ -f "$layout_file" ] || die "the layout file $layout_file is missing"

	# sfdisk wants a whole disk. This empty file is as big as the dongle's storage, but
	# takes almost no space here.
	truncate --size=$((storage_sectors * sector_bytes)) "$whole_disk"
	sfdisk --quiet --no-reread --no-tell-kernel "$whole_disk" < "$layout_file" ||
		die "sfdisk cannot make a partition table from $layout_file"
	sfdisk --quiet --verify "$whole_disk" > /dev/null || die "the new partition table has errors"

	new_table=$work_dir/new-table.bin
	new_table_copy=$work_dir/new-table-copy.bin
	new_table_text=$(basename "$layout_file")
	dd if="$whole_disk" of="$new_table" bs="$sector_bytes" count="$table_sectors" status=none
	dd if="$whole_disk" of="$new_table_copy" bs="$sector_bytes" \
		skip=$((storage_sectors - table_copy_sectors)) count="$table_copy_sectors" status=none
	rm -f "$whole_disk"
}

# Find the newest backup with everything that a conversion takes from a reference.
find_reference() {
	local directory
	local name
	local found_names=()
	local -A found_first=()
	local -A found_count=()

	while read -r directory; do
		found_names=()
		found_first=()
		found_count=()
		parse_partition_table "$directory/partition-table.bin" "$directory/partition-table-copy.bin" \
			found_names found_first found_count
		[ "$(layout_of "${found_names[@]}")" = debian ] || continue
		for name in "${partitions_from_reference[@]}" modem; do
			[ -f "$directory/$name.img" ] || continue 2
		done
		reference_dir=$directory
		return
	done < <(list_backups)
	die "found no reference in $BACKUP_DIR: a backup of a $board_name dongle that runs our Debian"
}

# Print the directories with a backup, the newest first.
list_backups() {
	find "$BACKUP_DIR" -mindepth 2 -maxdepth 2 -name partition-table.bin \
		-not -path '*.incomplete/*' -printf '%T@ %h\n' |
		sort --numeric-sort --reverse | cut -d ' ' -f 2-
}

check_calibration_data() {
	local name

	for name in modemst1 modemst2 persist modem; do
		if is_empty "$backup_dir/$name.img"; then
			die "$name in the backup is empty. Without it, the radio may not work"
		fi
	done

	# The backup can be older than what is on the dongle.
	for name in modemst1 modemst2; do
		if ! cmp --quiet "$work_dir/own-$name" "$backup_dir/$name.img"; then
			echo "WARNING: $name on the dongle is not the same as in the backup. Either Android ran"
			echo "after the backup, or a conversion was interrupted. The data from the backup is used."
			ask "Continue?" || die "stopped. Nothing was written"
			break
		fi
	done
}

check_signatures() {
	local signatures=${dongle_info[signatures]}

	[ "$signatures" != unknown ] || signatures=${backup_info[signatures]:-unknown}
	case $signatures in
		not-checked) ;;
		may-be-checked)
			die "this dongle may insist on the manufacturer's signature, and would then not start our bootloader"
			;;
		*)
			die "it is not known whether this dongle accepts our bootloader. Unplug it, enter EDL mode again, and start over. Then it tells"
			;;
	esac
}

# The firmware must come from a dongle that runs our Debian: that of Android does not
# fit. The partitions in the backup tell.
check_reference() {
	local reference_names=()
	local -A reference_first=()
	local -A reference_count=()

	check_directory "$reference_dir" partition-table.bin partition-table-copy.bin \
		"${partitions_from_reference[@]/%/.img}" modem.img
	parse_partition_table "$reference_dir/partition-table.bin" "$reference_dir/partition-table-copy.bin" \
		reference_names reference_first reference_count
	[ "$(layout_of "${reference_names[@]}")" = debian ] || die "the reference is not from a dongle with our Debian"
	if ! cmp --quiet "$backup_dir/modem.img" "$reference_dir/modem.img"; then
		echo "WARNING: the Wi-Fi firmware of this dongle is another version than that of the"
		echo "reference. It may work, but nobody has tried this combination."
		ask_person "Continue?" || die "stopped. Nothing was written"
	fi
}


# ------------------------------------------------------------------------------
# Show the plan, and ask
# ------------------------------------------------------------------------------

# Usage: add_write FIRST_SECTOR FILE NAME TEXT
add_write() {
	local file_bytes

	# On the Mi A1 only a few partitions may be written, and only at their start:
	# never persist, the modem's data or the firmware.
	if [ "$device" = xiaomi-mia1 ]; then
		if [[ " ${xiaomi_mia1_writable[*]} " != *" $3 "* ]] || [ "$1" != "${first_sector[$3]:-}" ]; then
			die "refusing to write $3 at sector $1 of the Mi A1: not one of ${xiaomi_mia1_writable[*]}"
		fi
	fi
	file_bytes=$(stat --format=%s "$2")
	if [ $((file_bytes % sector_bytes)) != 0 ]; then
		die "the size of $2 is not a multiple of $sector_bytes bytes"
	fi
	write_sectors+=("$1")
	write_files+=("$2")
	write_names+=("$3")
	write_texts+=("$4")
}

show_plan_and_confirm() {
	local i
	local megabytes
	local total=0
	local largest=0
	local free_mb
	local answer

	headline "The plan"
	echo "$plan_text"
	echo
	printf '%-28s %8s  %s\n' WRITE SIZE FROM
	for i in "${!write_files[@]}"; do
		megabytes=$(sectors_to_mb $(($(stat --format=%s "${write_files[$i]}") / sector_bytes)))
		total=$((total + megabytes))
		[ "$megabytes" -le "$largest" ] || largest=$megabytes
		printf '%-28s %5s MB  %s\n' "${write_names[$i]}" "$megabytes" "${write_texts[$i]}"
	done
	if [ -n "$new_table" ]; then
		printf '%-28s %5s MB  %s\n' 'partition table' 1 "$new_table_text"
	fi

	# What is read back needs space on this computer, one partition at a time.
	free_mb=$(df --output=avail --block-size=1M "$work_dir" | tail -n 1 | tr -d ' ')
	[ "$free_mb" -gt $((largest + 200)) ] || die "this needs $largest MB of free space in $BACKUP_DIR"

	echo
	echo "$loss_text"
	if [ "$device" = xiaomi-mia1 ]; then
		ask "Can you enter EDL mode by the test points? It is the way back if Debian does not start" ||
			die "without it, a board that does not start could not be repaired. Nothing was written"
	elif [ -n "$new_table" ]; then
		ask "Can you enter EDL mode with the button on the dongle? It is the way back if this fails" ||
			die "without it, you could not repair the dongle. Nothing was written"
	fi
	echo "Writing and reading back takes $(estimated_time $((total * 2)))."
	[ "$assume_yes" != yes ] || return 0
	read -r -p "Type the word $confirm_word to start: " answer || answer=
	[ "$answer" = "$confirm_word" ] || die "stopped. Nothing was written"
}


# ------------------------------------------------------------------------------
# Write, and check
# ------------------------------------------------------------------------------

write_everything() {
	local i

	headline "Writing. Do not unplug $device_name"
	dongle_is_changing=yes
	for i in "${!write_files[@]}"; do
		write_and_check "${write_sectors[$i]}" "${write_files[$i]}" "${write_names[$i]}"
	done

	# The table comes last. If something goes wrong before, the dongle still has its
	# old table, and running this script again makes the same plan.
	if [ -n "$new_table" ]; then
		write_and_check $((storage_sectors - table_copy_sectors)) "$new_table_copy" 'copy of the partition table'
		write_and_check 0 "$new_table" 'partition table'
	fi
	dongle_is_changing=
}

# Write a file, read it back, and compare. This is the only function that writes to
# the dongle. Usage: write_and_check FIRST_SECTOR FILE NAME
write_and_check() {
	local first=$1
	local file=$2
	local file_bytes

	file_bytes=$(stat --format=%s "$file")
	printf '%-28s %5s MB  ' "$3" "$(sectors_to_mb $((file_bytes / sector_bytes)))"

	# "ws" means: write sectors.
	if ! run_edl $((60 + file_bytes / 1000000)) ws "$first" "$file"; then
		echo
		tail -n 5 "$edl_log" >&2
		die "writing $3 failed"
	fi
	printf 'written, '
	read_sectors "$first" $((file_bytes / sector_bytes)) "$work_dir/read-back"
	if ! cmp --quiet "$work_dir/read-back" "$file"; then
		echo
		die "$3 on $device_name is not what was written. Try another USB port or cable"
	fi
	rm -f "$work_dir/read-back"
	echo "checked"
}

finish() {
	headline "Done"
	echo "$result_text"
	if run_edl 60 reset; then
		echo "${device_name^} restarts now. The first start can take some minutes."
	else
		echo "${device_name^} did not restart by itself. Unplug it and plug it in again."
	fi
	if [ "$command" = write-images ] && [ "$device" = xiaomi-mia1 ]; then
		echo "Log in over USB: scripts/usb-console.py --board xiaomi-mia1 shell, or ssh to its"
		echo "link-local address. If it stays in lk2nd's fastboot, lk2nd's log tells why:"
		echo "fastboot oem log && fastboot get_staged log.txt"
	elif [ "$command" = write-images ]; then
		echo "Find $new_host_name on your router's page, and log in: ssh debian@<address>"
	fi
}

# Delete our temporary files. If the dongle is half written, say what to do.
clean_up() {
	rm -rf "$work_dir"
	if [ -n "$dongle_is_changing" ] && [ "$device" = xiaomi-mia1 ]; then
		echo >&2
		echo "IMPORTANT: the Mi A1 is only partly written. lk2nd is written last, so the one that" >&2
		echo "was there still starts: enter EDL with 'fastboot oem reboot-edl' or by the test" >&2
		echo "points, and run the same command again." >&2
	elif [ -n "$dongle_is_changing" ]; then
		echo >&2
		echo "IMPORTANT: the dongle is only partly written, and may not start like this. It is not" >&2
		echo "lost: unplug it, enter EDL mode with the button, and run the same command again." >&2
	fi
}


# ------------------------------------------------------------------------------
# Start here
# ------------------------------------------------------------------------------

usage() {
	echo "Usage:" >&2
	echo "  $0 write-images --img-dir DIR [--reference-dir DIR] [--backup-dir DIR] [-y]" >&2
	echo "  $0 write-images --device xiaomi-mia1 --img-dir DIR [-y]" >&2
	echo "  $0 restore-backup --backup-dir DIR [-y]" >&2
	exit 1
}

# Print the full path of a directory, or stop if it does not exist.
existing_directory() {
	[ -n "$1" ] && [ -d "$1" ] || die "the directory '$1' does not exist"
	realpath "$1"
}

command=${1:-}
[[ $command =~ ^(write-images|restore-backup)$ ]] || usage
shift

img_dir=
backup_dir=
reference_dir=
while [ $# -gt 0 ]; do
	# Both "--option value" and "--option=value" are fine.
	case $1 in
		-y | --yes)
			assume_yes=yes
			shift
			continue
			;;
		--*=*)
			option=${1%%=*}
			value=${1#*=}
			shift
			;;
		--*)
			[ $# -ge 2 ] || usage
			option=$1
			value=$2
			shift 2
			;;
		*) usage ;;
	esac

	case $command$option in
		write-images--device) device=$value ;;
		write-images--img-dir) img_dir=$(existing_directory "$value") || exit 1 ;;
		write-images--reference-dir) reference_dir=$(existing_directory "$value") || exit 1 ;;
		write-images--backup-dir | restore-backup--backup-dir) backup_dir=$(existing_directory "$value") || exit 1 ;;
		*) usage ;;
	esac
done
if [ "$command" = write-images ]; then
	[ -n "$img_dir" ] || usage
else
	[ -n "$backup_dir" ] || usage
fi

case $device in
	dongle)
		images_soc=msm8916
		;;
	xiaomi-mia1)
		images_soc=msm8953
		device_name="the Mi A1"
		[ -z "$reference_dir$backup_dir" ] || die "the Mi A1 needs no --reference-dir or --backup-dir: its own partitions stay"
		[ -n "$edl_command_given" ] || [ ! -x "$xiaomi_mia1_edl" ] || EDL_COMMAND=$xiaomi_mia1_edl
		[ -n "$backup_dir_given" ] || BACKUP_DIR=$xiaomi_mia1_dir/backups
		EDL_LOADER=${EDL_LOADER:-$xiaomi_mia1_loader}
		[ -f "$EDL_LOADER" ] || die "the loader for the Mi A1 is missing: $EDL_LOADER. Set EDL_LOADER"
		;;
	*)
		die "unknown --device: '$device', must be dongle or xiaomi-mia1"
		;;
esac

read -r -a edl <<< "$EDL_COMMAND"
check_programs e2fsck sfdisk
check_dongle_in_edl_mode

mkdir -p "$BACKUP_DIR"
prepare_edl "$(mktemp --directory "$BACKUP_DIR/.work-XXXXXX")"
trap clean_up EXIT
trap 'echo; echo "Stopped." >&2; exit 130' INT TERM

echo "Looking at $device_name. This only reads, and takes up to a minute ..."
read_partition_table "$work_dir/partition-table.bin" "$work_dir/partition-table-copy.bin"
detect_system
headline "On $device_name now"
describe_system dongle_info

case $command in
	write-images)   plan_images ;;
	restore-backup) plan_restore ;;
esac
show_plan_and_confirm
write_everything
finish
