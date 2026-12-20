# Ask for a password at the first login. The image has none: the account is locked, and the first
# login works with an SSH key only.
#
# Login shells read this file through /etc/profile, so it must be shell, and it must not call "exit"
# where that would end the login. It asks only if all of these are true:
#   - a person is at the keyboard. Commands such as "ssh dongle uptime", scp and rsync never get here
#   - the user is not root
#   - the user has no password yet, and may use sudo without one
#
# Ctrl-C skips the question until the next login.

dongle_ask_password() {
	# $- holds the shell's options; "i" means interactive
	case $- in
		*i*) ;;
		*) return 0 ;;
	esac

	[ "$(id -u)" != 0 ] || return 0
	sudo -n true 2>/dev/null || return 0	# -n: fail instead of asking for a password

	# The second field of the user's line in /etc/shadow is the password's hash. A field that starts
	# with "*" or "!", or is empty, is not a password anyone can log in with.
	case $(sudo -n getent shadow "$(id -un)" | cut -d: -f2) in
		'*' | '!'* | '') ;;
		*) return 0 ;;
	esac

	echo "Account $(id -un) has no password yet. Set one now: it is used for SSH and the console;"
	echo "sudo stays passwordless. Press Ctrl-C to skip until the next login."
	sudo passwd "$(id -un)" || echo "No password set."
}

dongle_ask_password
unset -f dongle_ask_password	# do not leave the function behind in the user's shell
