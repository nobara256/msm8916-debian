#!/bin/bash
#
# Build a minimal Debian root filesystem for the MSM8916 dongle and the Xiaomi Mi A1
# (MSM8953): the same one serves both.
#
# Usage: scripts/build-debian-rootfs.sh STEP
#
# The steps, in the order to run them:
#
#   build       Install Debian into a directory and set it up for the dongle.
#   verify      Check the result. Lists every problem it finds.
#   package     Put it into one tarball.
#
# The results are in ~/msm8916-debian-dongle/build/debian-rootfs/dist/. The
# debian-rootfs workflow on GitHub runs these same steps, as root in a Debian arm64 container. It has to be arm64, because
# the packages' install scripts run programs of the new system.
#
# The result is public, so it has nothing that belongs to one particular dongle:
# no Wi-Fi password, SSH keys, firmware files or kernel modules. Those are added
# when the image to flash is made.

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

# The codename of the Debian release
DEBIAN_RELEASE=${DEBIAN_RELEASE:-trixie}

# The names in the dongle's prompt: debian@dongle
DONGLE_USER=${DONGLE_USER:-debian}
DONGLE_HOSTNAME=${DONGLE_HOSTNAME:-dongle}

# Our own build of PipeWire and WirePlumber: the tarball from the pipewire workflow,
# see scripts/build-pipewire.sh. Only "build" needs it.
PIPEWIRE_TARBALL=${PIPEWIRE_TARBALL:-}


# ------------------------------------------------------------------------------
# Directories and files
# ------------------------------------------------------------------------------

repo_dir=$(cd "$(dirname "$0")/.." && pwd)

# Our own files for the root filesystem
package_list=$repo_dir/debian/packages-list
device_files_dir=$repo_dir/debian/rootfs        # copied to / as they are

# Everything we create goes here, outside of the repository. The workflow sets
# OUTPUT_DIR to another place.
dongle_dir=${DONGLE_DIR:-$HOME/msm8916-debian-dongle}
output_dir=$(realpath --canonicalize-missing "${OUTPUT_DIR:-$dongle_dir/build/debian-rootfs}")
rootfs_dir=$output_dir/rootfs                   # the new system's / directory
results_dir=$output_dir/dist                    # the finished files
result_name=rootfs-debian-$DEBIAN_RELEASE-msm8916

debian_mirror=http://deb.debian.org
debian_components="main contrib non-free-firmware"

# The link that makes systemd grow / to the size of its partition at boot
grow_rootfs_link=$rootfs_dir/etc/systemd/system/local-fs.target.wants/systemd-growfs-root.service


# ------------------------------------------------------------------------------
# What systemd starts on the dongle
# ------------------------------------------------------------------------------

enabled_units=(
	# Device files of ours: Wi-Fi and Bluetooth firmware, USB network and serial
	msm-firmware-loader.service
	usb-gadget.service

	# Network
	NetworkManager.service
	ssh.service
	sshd-keygen.service                     # makes the SSH host keys on the first boot
	systemd-timesyncd.service               # sets the clock

	bluetooth.service
	serial-getty@ttyGS0.service             # login on the USB serial port
)

# The qbootctl package turns this on for every board. A udev rule of ours starts
# it instead, and only where a partition boot_a exists (the Mi A1).
ab_slot_units=(
	qbootctl.service
)

# These start with the user's session, which starts at boot.
enabled_user_units=(
	pipewire.socket
	pipewire.service
	pipewire-pulse.socket
	pipewire-pulse.service
	wireplumber.service
)

# apt would download its package lists every day, which is too heavy for a
# device with 457 MB of RAM.
apt_timers=(
	apt-daily.timer
	apt-daily-upgrade.timer
)

# These must stay off.
disabled_units=(
	"${apt_timers[@]}"
	"${ab_slot_units[@]}"
	systemd-networkd.service                # would compete with NetworkManager
	systemd-networkd-wait-online.service
	ssh.socket                              # would compete with ssh.service
)


# ------------------------------------------------------------------------------
# What "verify" looks for
# ------------------------------------------------------------------------------

required_files=(
	# Our device files
	/usr/sbin/msm-firmware-loader.sh
	/usr/sbin/usb-gadget
	/etc/profile.d/dongle-set-password.sh
	/etc/systemd/system/user@0.service.d/no-root-manager.conf

	# A/B slots
	/usr/bin/qbootctl
	/etc/udev/rules.d/90-qbootctl.rules
	/etc/systemd/system/qbootctl.service.d/ab-slots-only.conf

	# Network
	/usr/sbin/NetworkManager
	/usr/sbin/sshd
	/usr/bin/qrtr-ns
	/usr/lib/firmware/regulatory.db         # which Wi-Fi channels each country allows
	/usr/lib/sysctl.d/50-default.conf       # lets normal users run ping

	# Bluetooth and audio
	/usr/bin/bluetoothctl
	/usr/local/bin/pipewire
	/usr/local/bin/wireplumber
	/usr/local/lib/aarch64-linux-gnu/spa-0.2/bluez5/libspa-bluez5.so
	/usr/local/lib/aarch64-linux-gnu/spa-0.2/bluez5/libspa-codec-bluez5-ldac.so
	/usr/local/lib/aarch64-linux-gnu/alsa-lib/libasound_module_pcm_pipewire.so
	/etc/alsa/conf.d/50-pipewire.conf
	/etc/alsa/conf.d/99-pipewire-default.conf
	/etc/security/limits.d/25-pw-rlimits.conf
	/usr/share/dbus-1/system-services/org.freedesktop.RealtimeKit1.service
	/usr/share/alsa/ucm2/ucm.conf
	/usr/share/alsa/ucm2/conf.d/xiaomi-tissot/HiFi.conf  # headphones of the Mi A1
	/etc/wireplumber/wireplumber.conf.d/51-xiaomi-mia1-sound.conf
	/etc/wireplumber/wireplumber.conf.d/52-bluetooth-receiver.conf

	# Console and tools
	/usr/sbin/agetty
	/usr/bin/clear
	/usr/bin/btop
)

unwanted_packages=(
	lm-sensors
	modemmanager
	rmtfs

	# We have our own build of these.
	pipewire
	pipewire-bin
	libpipewire-0.3-0t64
	libspa-0.2-modules
	wireplumber
)

# Starting these finds missing libraries.
programs_to_start=(
	pipewire
	wireplumber
	NetworkManager
	btop
)

# Our shell scripts on the dongle, relative to /
dongle_scripts=(
	usr/sbin/msm-firmware-loader.sh
	usr/sbin/usb-gadget
	etc/profile.d/dongle-set-password.sh
)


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

# Run a program of the new system, inside the new system: chroot makes
# rootfs_dir its / directory, so it sees nothing of the build machine.
in_rootfs() {
	chroot "$rootfs_dir" "$@"
}

# Give the new system /proc, /sys and /dev, which package scripts and tools such
# as systemctl expect. They are removed again when the script ends, also after
# an error.
mount_kernel_filesystems() {
	local name

	trap unmount_kernel_filesystems EXIT
	mkdir -p "$rootfs_dir/proc" "$rootfs_dir/sys" "$rootfs_dir/dev"

	if ! mountpoint --quiet "$rootfs_dir/proc"; then
		mount -t proc proc "$rootfs_dir/proc"
	fi

	for name in sys dev; do
		if ! mountpoint --quiet "$rootfs_dir/$name"; then
			mount --rbind "/$name" "$rootfs_dir/$name"
			# Without this, unmounting it here would also unmount the build
			# machine's own /sys and /dev.
			mount --make-rslave "$rootfs_dir/$name"
		fi
	done
}

unmount_kernel_filesystems() {
	local name

	for name in dev sys proc; do
		if mountpoint --quiet "$rootfs_dir/$name"; then
			umount --recursive "$rootfs_dir/$name" || die "cannot unmount $rootfs_dir/$name"
		fi
	done
}


# ------------------------------------------------------------------------------
# Step: build
# ------------------------------------------------------------------------------

build() {
	if [ -e "$rootfs_dir" ]; then
		die "$rootfs_dir exists already, delete it first"
	fi
	if [ ! -f "$PIPEWIRE_TARBALL" ]; then
		die "set PIPEWIRE_TARBALL to the tarball from the pipewire workflow"
	fi
	mkdir -p "$output_dir"

	install_debian

	mount_kernel_filesystems
	copy_device_files
	install_pipewire
	choose_wifi_country_list
	write_system_config
	create_user
	choose_units
	keep_units_on_first_boot
	clean_up
}

# Print the names in packages-list, separated by commas. Comments, spaces and
# empty lines are left out.
read_package_list() {
	sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$package_list" | paste -sd ,
}

# Install the packages into rootfs_dir.
install_debian() {
	local packages
	packages=$(read_package_list)

	local apt_options=(
		# Install only what we ask for, and what that really needs.
		--aptopt='APT::Install-Recommends "false"'
		--aptopt='APT::Install-Suggests "false"'
	)

	# To save space: no manuals, no documentation except the licenses, and no
	# translations. These options stay in the image, so they also apply to
	# packages that are installed later.
	local dpkg_options=(
		--dpkgopt='path-exclude=/usr/share/man/*'
		--dpkgopt='path-exclude=/usr/share/info/*'
		--dpkgopt='path-exclude=/usr/share/doc/*'
		--dpkgopt='path-include=/usr/share/doc/*/copyright'
		--dpkgopt='path-exclude=/usr/share/locale/*'
		--dpkgopt='path-include=/usr/share/locale/locale.alias'
	)

	# The release, its updates, and its security updates
	local package_sources=(
		"deb $debian_mirror/debian $DEBIAN_RELEASE $debian_components"
		"deb $debian_mirror/debian $DEBIAN_RELEASE-updates $debian_components"
		"deb $debian_mirror/debian-security $DEBIAN_RELEASE-security $debian_components"
	)

	mmdebstrap \
		--mode=root \
		--variant=minbase \
		--format=directory \
		"${apt_options[@]}" \
		"${dpkg_options[@]}" \
		--include="$packages" \
		"$DEBIAN_RELEASE" \
		"$rootfs_dir" \
		"${package_sources[@]}"
}

# Copy debian/rootfs/ into the new system. Everything belongs to root, and
# nobody else can change it.
copy_device_files() {
	local connections_dir=$rootfs_dir/etc/NetworkManager/system-connections

	# Two tars instead of cp: they keep links to directories, such as
	# /lib -> usr/lib, and leave directories that already exist as they are.
	tar \
		--directory="$device_files_dir" \
		--owner=0 --group=0 \
		--mode='go-w' \
		--create --file=- \
		. |
	tar \
		--directory="$rootfs_dir" \
		--keep-directory-symlink \
		--no-overwrite-dir \
		--extract --file=-

	# This file is only there because git cannot store an empty directory.
	rm -f "$rootfs_dir/usr/lib/firmware/msm-firmware-loader/.keep"

	# NetworkManager ignores connections that other users can read.
	chmod 600 "$connections_dir"/*.nmconnection
}

# Unpack our PipeWire into /usr/local, and tell the system about its libraries.
install_pipewire() {
	tar \
		--directory="$rootfs_dir" \
		--keep-directory-symlink \
		--no-overwrite-dir \
		--extract --file="$PIPEWIRE_TARBALL"
	in_rootfs ldconfig

	# Create the group pipewire, from /etc/sysusers.d/pipewire.conf
	in_rootfs systemd-sysusers pipewire.conf
}

# Choose the list of Wi-Fi channels per country that our kernel accepts. Debian has
# two copies with the same contents but different signatures, and uses its own. A
# kernel from kernel.org only trusts the other one.
choose_wifi_country_list() {
	in_rootfs update-alternatives --set regulatory.db /lib/firmware/regulatory.db-upstream
}

# Write the small files in /etc that every system needs.
write_system_config() {
	local etc_dir=$rootfs_dir/etc

	echo "$DONGLE_HOSTNAME" > "$etc_dir/hostname"

	{
		echo "127.0.0.1 localhost"
		echo "127.0.1.1 $DONGLE_HOSTNAME"
		echo "::1       localhost ip6-localhost ip6-loopback"
	} > "$etc_dir/hosts"

	# Empty: NetworkManager fills it in.
	: > "$etc_dir/resolv.conf"

	# "nofail": a damaged /boot must not stop the dongle before its network is up.
	# The kernel itself mounts /, so that needs no line here.
	echo "PARTLABEL=boot /boot ext2 defaults,nofail 0 2" > "$etc_dir/fstab"

	echo "LANG=C.UTF-8" > "$etc_dir/default/locale"

	# The word "uninitialized" tells systemd that the next boot is the first one.
	# The SSH host keys are only made then. An empty file would not do.
	echo "uninitialized" > "$etc_dir/machine-id"
	rm -f "$rootfs_dir/var/lib/dbus/machine-id"
}

# Create the user: no password yet, and sudo without a password.
create_user() {
	local user_groups=sudo
	local sudoers_file=$rootfs_dir/etc/sudoers.d/$DONGLE_USER
	local group

	# Not every group exists in every selection of packages. The group pipewire
	# may use realtime priority: otherwise PipeWire gets it only from a user who is
	# logged in at a screen.
	for group in audio bluetooth netdev dialout pipewire; do
		if in_rootfs getent group "$group" > /dev/null; then
			user_groups+=",$group"
		fi
	done

	in_rootfs useradd \
		--create-home \
		--uid 1000 \
		--user-group \
		--groups "$user_groups" \
		--shell /bin/bash \
		"$DONGLE_USER"

	# "*" is a password hash that no password matches. The user sets a password at
	# the first login (dongle-set-password.sh). Root is logged in automatically,
	# but only on the serial consoles.
	in_rootfs usermod --password '*' "$DONGLE_USER"
	in_rootfs usermod --password '*' root

	echo "$DONGLE_USER ALL=(ALL:ALL) NOPASSWD: ALL" > "$sudoers_file"
	chmod 440 "$sudoers_file"
	in_rootfs visudo --check --quiet        # a mistake in this file would break sudo

	# For the SSH key. The SSH server insists that nobody else can look inside.
	install --directory --mode=700 --owner=1000 --group=1000 \
		"$rootfs_dir/home/$DONGLE_USER/.ssh"

	# Start the user's own services, such as audio, at boot and not at login.
	mkdir -p "$rootfs_dir/var/lib/systemd/linger"
	touch "$rootfs_dir/var/lib/systemd/linger/$DONGLE_USER"
}

# Turn on what the dongle needs at boot, and turn off what it does not.
choose_units() {
	in_rootfs systemctl enable "${enabled_units[@]}"
	in_rootfs systemctl disable "${apt_timers[@]}" "${ab_slot_units[@]}"
	in_rootfs systemctl --global enable "${enabled_user_units[@]}"

	# Images are flashed at the size of their contents, and / grows to the whole
	# partition at boot. Once it fills the partition, this does nothing. "systemctl
	# enable" does not work for this unit, so link it by hand.
	mkdir -p "$(dirname "$grow_rootfs_link")"
	ln -sf /usr/lib/systemd/system/systemd-growfs-root.service "$grow_rootfs_link"
}

# Make sure that the first boot keeps the units we chose.
#
# On the first boot, systemd turns units on and off according to "preset" files.
# Debian's say "enable *", which would start systemd-networkd, ssh.socket, the
# rsync server and more. So write a preset of our own, which comes first: it
# lists what is enabled now, and disables everything else.
keep_units_on_first_boot() {
	local preset_file=$rootfs_dir/etc/systemd/system-preset/00-dongle.preset
	local units
	local unit

	# An enabled unit is a link in a directory named after what starts it, such as
	# multi-user.target.wants/ssh.service
	units=$(
		find "$rootfs_dir/etc/systemd/system" \
			-mindepth 2 -maxdepth 2 \
			-path '*.wants/*' -type l \
			-printf '%f\n' |
		LC_ALL=C sort --unique
	)

	mkdir -p "$(dirname "$preset_file")"
	{
		echo "# Written by scripts/build-debian-rootfs.sh: the units of this image, and no others"
		for unit in $units; do
			preset_line "$unit"
		done
		echo "disable *"
	} > "$preset_file"
}

# Print the line of a preset file that enables a unit. For a unit made from a
# template, the part after the "@" is written separately:
#
#   ssh.service                  ->  enable ssh.service
#   serial-getty@ttyGS0.service  ->  enable serial-getty@.service ttyGS0
#
# Usage: preset_line UNIT
preset_line() {
	local unit=$1

	if [[ $unit =~ ^([^@]+)@(.+)\.([^.]+)$ ]]; then
		local template=${BASH_REMATCH[1]}
		local instance=${BASH_REMATCH[2]}
		local unit_type=${BASH_REMATCH[3]}
		echo "enable $template@.$unit_type $instance"
	else
		echo "enable $unit"
	fi
}

# Remove what the image does not need.
clean_up() {
	# Every dongle makes its own SSH host keys on its first boot.
	rm -f "$rootfs_dir"/etc/ssh/ssh_host_*

	# Build the database of known hardware now, instead of on the slow dongle.
	in_rootfs systemd-hwdb update --usr

	in_rootfs apt-get clean
	rm -rf \
		"$rootfs_dir"/var/lib/apt/lists/* \
		"$rootfs_dir"/var/log/apt/* \
		"$rootfs_dir"/var/log/*.log \
		"$rootfs_dir"/var/tmp/* \
		"$rootfs_dir"/tmp/*
}


# ------------------------------------------------------------------------------
# Step: verify
#
# Every check calls "problem" for each thing that is wrong, and then goes on. So
# one run shows all problems, not just the first. To add a check, write a
# function like these and call it in verify.
# ------------------------------------------------------------------------------

problem_count=0

# Report a problem.
problem() {
	echo "PROBLEM: $*"
	problem_count=$((problem_count + 1))
}

verify() {
	mount_kernel_filesystems

	check_required_files
	check_unwanted_packages
	check_pipewire_libraries
	check_units
	check_first_boot
	check_user
	check_system_config
	check_permissions
	check_secrets
	check_dongle_scripts
	check_programs_start

	if [ "$problem_count" -gt 0 ]; then
		die "found $problem_count problem(s)"
	fi

	echo "The root filesystem is fine:" \
		"$(in_rootfs dpkg-query --show | wc -l) packages," \
		"$(du --summarize --one-file-system --block-size=1M "$rootfs_dir" | cut -f 1) MB"
}

check_required_files() {
	local file

	# Inside the new system, because absolute links there point into it.
	for file in "${required_files[@]}"; do
		if ! in_rootfs test -e "$file"; then
			problem "missing file: $file"
		fi
	done
}

check_unwanted_packages() {
	local package

	for package in "${unwanted_packages[@]}"; do
		if in_rootfs dpkg --status "$package" > /dev/null 2>&1; then
			problem "unwanted package: $package"
		fi
	done
}

# PipeWire loads most of its files while it runs, so starting it does not show if
# one of them lacks a library.
check_pipewire_libraries() {
	local missing

	# "ldd" prints "libasound.so.2 => not found". It complains about scripts, and
	# grep fails if it finds nothing: neither is a problem.
	missing=$(
		in_rootfs find /usr/local/bin /usr/local/lib/aarch64-linux-gnu -type f -exec ldd {} + 2> /dev/null |
			grep 'not found' | LC_ALL=C sort --unique
	) || true
	if [ -n "$missing" ]; then
		problem "PipeWire lacks these libraries:"
		echo "$missing"
	fi
}

check_units() {
	local unit

	for unit in "${enabled_units[@]}"; do
		if ! in_rootfs systemctl --quiet is-enabled "$unit"; then
			problem "not enabled: $unit"
		fi
	done

	for unit in "${enabled_user_units[@]}"; do
		if ! in_rootfs systemctl --global --quiet is-enabled "$unit"; then
			problem "not enabled for users: $unit"
		fi
	done

	for unit in "${disabled_units[@]}"; do
		if in_rootfs systemctl --quiet is-enabled "$unit" 2> /dev/null; then
			problem "enabled, but must be off: $unit"
		fi
	done

	if [ ! -L "$grow_rootfs_link" ] || ! in_rootfs test -x /usr/lib/systemd/systemd-growfs; then
		problem "/ does not grow to its partition at boot"
	fi
}

# Do what the first boot does with the units. It must not change any of them.
check_first_boot() {
	local preset_output
	local changes

	# These commands may "fail" without a problem: systemctl complains about units
	# that cannot be changed, and grep fails if it finds nothing.
	preset_output=$(in_rootfs systemctl preset-all 2>&1) || true
	changes=$(grep -E '^(Created symlink|Removed)' <<< "$preset_output") || true

	if [ -n "$changes" ]; then
		problem "the first boot would change units:"
		echo "$changes"
	fi
}

check_user() {
	local password_hash

	if ! in_rootfs id --name --groups "$DONGLE_USER" | grep --word-regexp pipewire > /dev/null; then
		problem "$DONGLE_USER is not in the group pipewire, so sound gets no realtime priority"
	fi

	if [ "$(in_rootfs id --user "$DONGLE_USER")" != 1000 ]; then
		problem "$DONGLE_USER does not have user id 1000"
	fi

	if [ ! -f "$rootfs_dir/var/lib/systemd/linger/$DONGLE_USER" ]; then
		problem "$DONGLE_USER's services do not start at boot"
	fi

	# The second field of the user's line in /etc/shadow
	password_hash=$(in_rootfs getent shadow "$DONGLE_USER" | cut -d : -f 2)
	if [ "$password_hash" != '*' ]; then
		problem "$DONGLE_USER has a password, but the image must not contain one"
	fi
}

check_system_config() {
	if [ "$(cat "$rootfs_dir/etc/hostname")" != "$DONGLE_HOSTNAME" ]; then
		problem "wrong host name"
	fi

	if [ "$(cat "$rootfs_dir/etc/machine-id")" != uninitialized ]; then
		problem "/etc/machine-id is not 'uninitialized', so no SSH host keys would be made"
	fi

	if [ -s "$rootfs_dir/etc/resolv.conf" ]; then
		problem "/etc/resolv.conf of the build machine is in the image"
	fi

	if [ ! -s "$rootfs_dir/usr/lib/udev/hwdb.bin" ]; then
		problem "the hardware database is missing"
	fi

	# The list and its signature are two files, and both must be the upstream ones.
	if [[ $(in_rootfs readlink -f /usr/lib/firmware/regulatory.db) != *-upstream ]] ||
		[[ $(in_rootfs readlink -f /usr/lib/firmware/regulatory.db.p7s) != *-upstream ]]; then
		problem "our kernel would not accept the list of Wi-Fi countries"
	fi
}

# System files must not be writable for anyone but root.
check_permissions() {
	local connection=$rootfs_dir/etc/NetworkManager/system-connections/usb-ssh.nmconnection
	local writable_files

	writable_files=$(
		find "$rootfs_dir/etc" "$rootfs_dir/usr" \
			-path "$rootfs_dir/usr/share" -prune -o \
			\( -type f -o -type d \) -perm /022 -print
	)
	if [ -n "$writable_files" ]; then
		problem "writable for other users than root:"
		echo "$writable_files"
	fi

	if [ "$(stat --format=%a "$connection")" != 600 ]; then
		problem "usb-ssh.nmconnection must have mode 600"
	fi
}

# The tarball is public, so it must not contain any private key.
check_secrets() {
	local host_keys
	local private_keys

	host_keys=$(find "$rootfs_dir/etc/ssh" -name 'ssh_host_*')
	if [ -n "$host_keys" ]; then
		problem "SSH host keys in the image:"
		echo "$host_keys"
	fi

	# grep fails if it finds nothing, which is what we want here.
	private_keys=$(
		grep --recursive --files-with-matches --extended-regexp \
			'BEGIN ([A-Z]+ )?PRIVATE KEY' \
			"$rootfs_dir/etc" "$rootfs_dir/root" "$rootfs_dir/home"
	) || true
	if [ -n "$private_keys" ]; then
		problem "private keys in the image:"
		echo "$private_keys"
	fi
}

# "sh -n" reads a script and reports syntax errors, without running it.
check_dongle_scripts() {
	local script

	for script in "${dongle_scripts[@]}"; do
		if ! sh -n "$rootfs_dir/$script"; then
			problem "syntax error in /$script"
		fi
	done
}

check_programs_start() {
	local program

	for program in "${programs_to_start[@]}"; do
		if ! in_rootfs "$program" --version > /dev/null; then
			problem "does not start: $program"
		fi
	done
}


# ------------------------------------------------------------------------------
# Step: package
# ------------------------------------------------------------------------------

package() {
	# The contents of /proc, /sys and /dev must not end up in the tarball.
	unmount_kernel_filesystems

	mkdir -p "$results_dir"
	write_content_lists
	create_tarball "$results_dir/$result_name.tar.gz"
	write_checksums
}

# Write lists of what is in the image, to compare builds with each other.
write_content_lists() {
	# Every package with its version and its size in KB
	in_rootfs dpkg-query --show --showformat='${Package} ${Version} ${Installed-Size}\n' |
		LC_ALL=C sort > "$results_dir/$result_name.packages"

	# Every enabled unit
	in_rootfs systemctl list-unit-files --state=enabled --no-legend --no-pager |
		awk '{ print $1 }' > "$results_dir/$result_name.units"

	# The versions of our PipeWire, which is not a package
	cp "$rootfs_dir/usr/local/share/pipewire-build/SOURCE" "$results_dir/$result_name.pipewire"

	# The size of the big directories in MB
	(
		cd "$rootfs_dir"
		du --summarize --one-file-system --block-size=1M usr var etc
	) > "$results_dir/$result_name.sizes"
}

# Usage: create_tarball FILE
create_tarball() {
	local tarball=$1

	# Keep the owners as numbers, and the extended attributes: those hold special
	# rights of programs. pigz is gzip on all processor cores.
	tar \
		--directory="$rootfs_dir" \
		--numeric-owner \
		--xattrs --xattrs-include='*' \
		--acls \
		--use-compress-program='pigz -1' \
		--create --file="$tarball" \
		.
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

check_setting DEBIAN_RELEASE '[a-z]+'
check_setting DONGLE_USER '[a-z][a-z0-9-]{0,31}'
check_setting DONGLE_HOSTNAME '[a-z0-9-]{1,63}'

if [ "$(uname -m)" != aarch64 ] || [ "$(id -u)" != 0 ]; then
	die "run this as root on an arm64 machine, as the debian-rootfs workflow does"
fi

case ${1:-} in
	build)   build ;;
	verify)  verify ;;
	package) package ;;
	*)       die "usage: $0 build|verify|package" ;;
esac
