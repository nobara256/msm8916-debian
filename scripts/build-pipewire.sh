#!/bin/bash
#
# Build PipeWire and WirePlumber from source, for the Xiaomi Mi A1 and the MSM8916
# dongle. Debian's PipeWire can only send LDAC, ours can also receive it.
#
# Usage: scripts/build-pipewire.sh STEP
#
# The steps, in the order to run them:
#
#   fetch       Download the source of PipeWire, WirePlumber and the LDAC library.
#   patch       Apply our own changes to PipeWire.
#   compile     Build all three.
#   verify      Check the result, also with a test tone through LDAC.
#   package     Put everything into one tarball, ready to unpack on the board.
#
# The results are in ~/msm8953-debian-tissot/build/pipewire/dist/. The pipewire
# workflow on GitHub runs these same steps, in a Debian arm64 container. It has to
# be the Debian release of the board, because the programs use its libraries.
#
# Everything goes to /usr/local, which comes before /usr. The root filesystem has
# only this build. It also works next to Debian's packages.
#
# How to install and remove it, and what it needs: pipewire/README.md. That file is
# in the tarball too, with a list of the libraries, which "package" fills in.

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

# The tag, branch or commit to build. Our defaults are commits, because a tag could
# be moved to something else.
PIPEWIRE_REF=${PIPEWIRE_REF:-d3069f761fe7d6e54980d55d59de22ce8cdf6bb4}         # 1.6.12
WIREPLUMBER_REF=${WIREPLUMBER_REF:-e1517228aba0b604bfdc410e4ae58a5faee1deba}   # 0.5.21

pipewire_repo=https://gitlab.freedesktop.org/pipewire/pipewire.git
wireplumber_repo=https://gitlab.freedesktop.org/pipewire/wireplumber.git

# Sony's LDAC library. This copy has the decoder, the one in Android and in Debian
# only has the encoder. License: Apache 2.0. Sony's NOTICE asks for a certification
# of products that use LDAC.
ldac_repo=https://github.com/open-vela/external_libldac.git
ldac_ref=6e0474c954103ff7aefb7908b97e65522c9208fa


# ------------------------------------------------------------------------------
# Directories
# ------------------------------------------------------------------------------

repo_dir=$(cd "$(dirname "$0")/.." && pwd)

# Our own files for PipeWire
our_patches_dir=$repo_dir/pipewire/patches
codec_checker_source=$repo_dir/pipewire/check-codec.c
readme_template=$repo_dir/pipewire/README.md
package_list=$repo_dir/debian/packages-list # what is installed on the board

# Everything we create goes here, outside of the repository. The workflow sets
# OUTPUT_DIR to another place.
device_dir=${XIAOMI_MIA1_DIR:-$HOME/msm8953-debian-tissot}
output_dir=$(realpath --canonicalize-missing "${OUTPUT_DIR:-$device_dir/build/pipewire}")
pipewire_dir=$output_dir/pipewire           # the downloaded sources
wireplumber_dir=$output_dir/wireplumber
ldac_dir=$output_dir/ldac
build_dir=$output_dir/build                 # compiled files
package_dir=$output_dir/root                # the contents of the tarball
results_dir=$output_dir/dist                # the finished files
library_table=$build_dir/libraries.md       # "verify" writes it, for the README

# Where the files go on the board
prefix=/usr/local
library_dir=lib/aarch64-linux-gnu
build_info_dir=$prefix/share/pipewire-build

staged_dir=$package_dir$prefix              # the same, before packaging
staged_library_dir=$staged_dir/$library_dir
codec_dir=$staged_library_dir/spa-0.2/bluez5


# ------------------------------------------------------------------------------
# What we build
# ------------------------------------------------------------------------------

meson_options=(
	--prefix="$prefix"
	--libdir="$library_dir"
	--sysconfdir=/etc
	--buildtype=debugoptimized              # -O2, as Debian does. "install" strips it
	--wrap-mode=nodownload                  # only build what we fetched ourselves
	--auto-features=disabled                # nothing that is not named below
	-Dsystemd-user-unit-dir="$prefix/lib/systemd/user"
)

pipewire_options=(
	# Bluetooth, and the codecs. SBC is always in it, that cannot be turned off.
	-Dbluez5=enabled
	-Dbluez5-codec-ldac=enabled
	-Dbluez5-codec-ldac-dec=enabled
	-Dbluez5-codec-aptx=enabled             # aptX and aptX HD
	-Dbluez5-codec-lc3=enabled
	-Dbluez5-backend-ofono=disabled         # for phone calls
	-Dbluez5-backend-hsphfpd=disabled

	# Sound card, services, tools
	-Dalsa=enabled
	-Dudev=enabled
	-Dudevrulesdir="$prefix/lib/udev/rules.d"
	-Dlibsystemd=enabled
	-Dsystemd-user-service=enabled
	-Dpw-cat=enabled                        # pw-play and pw-record
	-Dsndfile=enabled
	-Dreadline=enabled
	-Dsession-managers=[]                   # we build WirePlumber ourselves

	-Dpipewire-alsa=enabled                 # programs that use ALSA play through PipeWire

	# On by default, but of no use here
	-Dpipewire-jack=disabled
	-Dpipewire-v4l2=disabled
	-Dvideoconvert=disabled
	-Dvideotestsrc=disabled
	-Daudiotestsrc=disabled
	-Dflatpak=disabled
	-Dexamples=disabled
	-Dtests=disabled
	-Drlimits-install=false                 # in debian/rootfs/, because it goes to /etc
)

wireplumber_options=(
	-Dsystem-lua=true
	-Dsystemd=enabled
	-Dsystemd-user-service=true
	-Dtests=false
)

# "verify" checks that we can receive these.
codecs_to_check=(
	"ldac ldac"                             # name of the file, names of the codecs
	"aptx aptx_hd aptx"
	"lc3 lc3"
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

# Print the version in a source's meson.build, such as 1.6.12
# Usage: source_version DIRECTORY
source_version() {
	sed -n "s/^ *version *: *'\([0-9.]*\)'.*/\1/p" "$1/meson.build" | head -n 1
}

# Print all programs and libraries that we built.
list_binaries() {
	find "$staged_dir" -type f \( -name '*.so' -o -name '*.so.*' -o -path '*/bin/*' \) -print0 |
		xargs -0 file --no-pad --separator '|' |
		sed -n 's/|.* ELF .*//p'
}


# ------------------------------------------------------------------------------
# Step: fetch
# ------------------------------------------------------------------------------

fetch() {
	fetch_source "$pipewire_repo" "$PIPEWIRE_REF" "$pipewire_dir"
	fetch_source "$wireplumber_repo" "$WIREPLUMBER_REF" "$wireplumber_dir"
	fetch_source "$ldac_repo" "$ldac_ref" "$ldac_dir"
}

# Usage: fetch_source REPOSITORY REF DIRECTORY
fetch_source() {
	local repo=$1
	local ref=$2
	local dir=$3

	git init --quiet "$dir"
	git -C "$dir" fetch --quiet --depth 1 "$repo" "$ref"
	git -C "$dir" checkout --quiet --detach FETCH_HEAD

	git -C "$dir" log -1 --format="Source: $repo %H %s"
}


# ------------------------------------------------------------------------------
# Step: patch
# ------------------------------------------------------------------------------

patch() {
	local change

	for change in "$our_patches_dir"/*.patch; do
		echo "Our change: ${change#"$repo_dir"/}"
		git -C "$pipewire_dir" apply --whitespace=nowarn "$change"
	done
}


# ------------------------------------------------------------------------------
# Step: compile
# ------------------------------------------------------------------------------

compile() {
	rm -rf "$build_dir" "$package_dir"
	mkdir -p "$build_dir"

	compile_ldac
	compile_with_meson pipewire "$pipewire_dir" "$build_dir/ldac" "${pipewire_options[@]}"
	make_pipewire_usable
	compile_with_meson wireplumber "$wireplumber_dir" "$build_dir/pkgconfig" "${wireplumber_options[@]}"
}

# Build Sony's library with the encoder, the decoder and the automatic choice of
# the bitrate (abr) in one file. As separate libraries, the encoder and the decoder
# have functions with the same names, which get mixed up. It is a static library,
# so it becomes part of PipeWire's LDAC file, and Debian's library cannot get in
# the way.
compile_ldac() {
	local dir=$build_dir/ldac
	local source
	local part

	mkdir -p "$dir"
	cp "$ldac_dir/inc/ldacBT.h" "$ldac_dir/abr/inc/ldacBT_abr.h" "$dir"

	# The first two include all the other .c files.
	for source in src/ldacBT.c src/ldaclib.c abr/src/ldacBT_abr.c; do
		gcc -O3 -fPIC -fno-merge-constants -Wall -I "$dir" \
			-c "$ldac_dir/$source" -o "$dir/$(basename "$source" .c).o"
	done
	ar rcs "$dir/libldacBT.a" "$dir"/*.o

	# PipeWire looks for three libraries. All of them are this one.
	for part in enc dec abr; do
		{
			echo "Name: ldacBT-$part"
			echo "Description: Sony's LDAC library"
			echo "Version: 2.0.72"
			echo "Cflags: -I$dir"
			echo "Libs: -L$dir -lldacBT -lm"
		} > "$dir/ldacBT-$part.pc"
	done
}

# Usage: compile_with_meson NAME SOURCE_DIRECTORY PKG_CONFIG_DIRECTORY OPTION...
compile_with_meson() {
	local name=$1
	local source_dir=$2
	local pkg_config_dir=$3
	shift 3

	PKG_CONFIG_PATH=$pkg_config_dir \
		meson setup "${meson_options[@]}" "$@" "$build_dir/$name" "$source_dir"
	meson compile -C "$build_dir/$name"
	DESTDIR=$package_dir meson install -C "$build_dir/$name" --no-rebuild --strip --quiet
}

# WirePlumber must use the PipeWire we just built. That one is not in /usr/local
# yet, so tell pkg-config where it is now.
make_pipewire_usable() {
	local file

	mkdir -p "$build_dir/pkgconfig"
	for file in "$staged_library_dir"/pkgconfig/*.pc; do
		sed "s|^prefix=.*|prefix=$staged_dir|" "$file" > "$build_dir/pkgconfig/$(basename "$file")"
	done
}


# ------------------------------------------------------------------------------
# Step: verify
# ------------------------------------------------------------------------------

verify() {
	check_programs_start
	check_codecs
	check_libraries
	echo "The build is fine."
}

check_programs_start() {
	local program

	for program in pipewire wireplumber; do
		LD_LIBRARY_PATH=$staged_library_dir "$staged_dir/bin/$program" --version
	done
}

# Load the codec files like PipeWire does, see pipewire/check-codec.c
check_codecs() {
	local checker=$build_dir/check-codec
	local file
	local codecs
	local line

	gcc -O2 -Wall -D_GNU_SOURCE \
		-I "$pipewire_dir/spa/include" \
		-I "$pipewire_dir/spa/plugins/bluez5" \
		"$codec_checker_source" -o "$checker" -lm -ldl

	for line in "${codecs_to_check[@]}"; do
		read -r file codecs <<< "$line"
		# No quotes: these are several names.
		# shellcheck disable=SC2086
		"$checker" "$codec_dir/libspa-codec-bluez5-$file.so" $codecs
	done
}

# Every library that our files need must be one of ours, or come from a package in
# debian/packages-list. The build machine has many more. This also writes the table
# of libraries for the README.
check_libraries() {
	local needed_by=$build_dir/needed-by
	local file
	local library
	local package
	local users
	local missing=0

	# One line for each file and each library it needs: "libasound.so.2 libspa-alsa.so"
	while IFS= read -r file; do
		readelf --dynamic "$file" |
			sed -n "s|.*(NEEDED).*\[\(.*\)\]|\1 $(basename "$file")|p"
	done < <(list_binaries) | LC_ALL=C sort --unique > "$needed_by"
	[ -s "$needed_by" ] || die "found no programs in $staged_dir"

	: > "$library_table"
	while IFS= read -r library; do
		if [ -e "$staged_library_dir/$library" ]; then
			continue
		fi

		package=$(package_of_library "$library")
		if ! is_on_board "$package"; then
			echo "PROBLEM: $library is needed, but ${package:-its package} is not in debian/packages-list"
			missing=$((missing + 1))
		fi
		users=$(awk -v library="$library" '$1 == library { print $2 }' "$needed_by" | describe_users)
		echo "| \`$package\` | \`$library\` | $users |" >> "$library_table"
	done < <(cut -d ' ' -f 1 "$needed_by" | uniq)

	cat "$library_table"
	[ "$missing" -eq 0 ] || die "$missing libraries would be missing on the board"
}

# Print the Debian package that a library is in. Prints nothing if there is none.
package_of_library() {
	# "libasound2t64:arm64: /usr/lib/aarch64-linux-gnu/libasound.so.2"
	# Some also have lines that start with "diversion by", which say nothing here.
	dpkg --search "*/$1" 2> /dev/null |
		sed -e '/^diversion by /d' -e 's/:.*//' | head -n 1 || true
}

# Usage: is_on_board PACKAGE
is_on_board() {
	# Every Debian system has the C library.
	[ "$1" = libc6 ] ||
		sed -e 's/#.*//' -e 's/[[:space:]]//g' "$package_list" |
			grep --line-regexp --fixed-strings -- "${1:-no package}" > /dev/null
}

# Read names of files, one per line, and print up to four of them in one line.
describe_users() {
	awk '
		NR <= 4 { text = text (NR > 1 ? ", " : "") "`" $0 "`" }
		END     { print text (NR > 4 ? " and " NR - 4 " more" : "") }
	'
}


# ------------------------------------------------------------------------------
# Step: package
# ------------------------------------------------------------------------------

package() {
	local name
	name=pipewire-$(source_version "$pipewire_dir")-wireplumber-$(source_version "$wireplumber_dir")

	mkdir -p "$results_dir"
	remove_development_files
	add_build_information

	# Directories can be entered and files read by everyone, changed by root only.
	chmod -R u=rwX,go=rX "$package_dir"

	create_tarball "$results_dir/$name-arm64.tar.gz"
	write_checksums
}

# Remove what is only needed to compile other programs, and translations.
remove_development_files() {
	rm -rf \
		"$staged_dir/include" \
		"$staged_library_dir/pkgconfig" \
		"$staged_dir/share/locale"

	# Everything must be in /usr/local, so it cannot replace a file of a Debian package.
	if [ "$(cd "$package_dir" && find . -type f -not -path ".$prefix/*" | wc -l)" -gt 0 ]; then
		find "$package_dir" -type f -not -path "$staged_dir/*"
		die "these files are not in $prefix"
	fi
}

add_build_information() {
	local info_dir=$package_dir$build_info_dir

	rm -rf "$info_dir"
	mkdir -p "$info_dir/licenses"
	cp "$pipewire_dir/COPYING" "$info_dir/licenses/pipewire"
	cp "$wireplumber_dir/LICENSE" "$info_dir/licenses/wireplumber"
	cat "$ldac_dir/NOTICE" "$ldac_dir/LICENSE" > "$info_dir/licenses/ldac"

	{
		echo "PipeWire:    $(source_version "$pipewire_dir") $(git -C "$pipewire_dir" rev-parse HEAD), with our patches"
		echo "WirePlumber: $(source_version "$wireplumber_dir") $(git -C "$wireplumber_dir" rev-parse HEAD)"
		echo "LDAC:        $ldac_repo $ldac_ref"
	} > "$info_dir/SOURCE"
	cp "$info_dir/SOURCE" "$results_dir/SOURCE"

	write_readme > "$info_dir/README.md"
	cp "$info_dir/README.md" "$results_dir/README.md"

	# For removing it again: every file and link, relative to /
	: > "$info_dir/FILES"
	(cd "$package_dir" && find usr -not -type d | LC_ALL=C sort) > "$build_dir/FILES"
	mv "$build_dir/FILES" "$info_dir/FILES"
	cp "$info_dir/FILES" "$results_dir/FILES"
}

# Print pipewire/README.md, with the versions and the libraries of this build.
write_readme() {
	local line

	while IFS= read -r line; do
		case $line in
			@VERSIONS@)
				echo '```'
				cat "$package_dir$build_info_dir/SOURCE"
				echo '```'
				;;
			@LIBRARIES@)
				echo "| Package | Library | Used by |"
				echo "|---|---|---|"
				cat "$library_table"
				;;
			*)
				echo "$line"
				;;
		esac
	done < "$readme_template"
}

# Usage: create_tarball FILE
create_tarball() {
	local tarball=$1

	rm -f "$results_dir"/*.tar.gz        # from earlier runs

	# Everything belongs to root.
	tar \
		--directory="$package_dir" \
		--sort=name \
		--owner=0 --group=0 --numeric-owner \
		--use-compress-program='gzip -9 --no-name' \
		--create --file="$tarball" \
		usr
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

check_setting PIPEWIRE_REF '[A-Za-z0-9][A-Za-z0-9._/-]*'
check_setting WIREPLUMBER_REF '[A-Za-z0-9][A-Za-z0-9._/-]*'

if [ "$(uname -m)" != aarch64 ]; then
	die "run this on an arm64 machine, as the pipewire workflow does"
fi

case ${1:-} in
	fetch)   fetch ;;
	patch)   patch ;;
	compile) compile ;;
	verify)  verify ;;
	package) package ;;
	*)       die "usage: $0 fetch|patch|compile|verify|package" ;;
esac
