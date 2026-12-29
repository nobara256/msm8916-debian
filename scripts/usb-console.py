#!/usr/bin/env python3
"""
Talk to a board over its USB serial port (CDC ACM), without SSH or a network.

Our root filesystem gives each board a root console on ttyGS0, the USB gadget's
serial port. On the computer it is /dev/ttyACM<n>, also found under
/dev/serial/by-id/ by the board's USB name. This script runs commands there,
copies files, follows logs, or opens an interactive shell.

Usage: scripts/usb-console.py [--board NAME] COMMAND ...

    list                        show the boards' consoles that are connected
    wait [-t SECONDS]           wait until the board's console answers
    run [-t SECONDS] COMMAND    run a shell command, print its output as it
                                comes, and exit with the board's exit code.
                                COMMAND "-" reads a script from stdin.
    monitor [COMMAND]           follow a command's output until Ctrl-C. The
                                default follows the journal (journalctl -f)
    push LOCAL REMOTE           copy a file to the board, checked by SHA-256
    pull REMOTE LOCAL           copy a file from the board, checked by SHA-256
    shell                       interactive shell; Ctrl-] leaves it

--board: "xiaomi-mia1" (or "mi-a1"), "dongle", a part of the name under
/dev/serial/by-id/, or a device path. Without it, the only console connected is
used. The environment variable USB_CONSOLE_BOARD sets the default.

Exit codes: the command's own for "run"; 124 when it took too long (it is then
stopped with Ctrl-C); 130 when stopped by Ctrl-C here; 2 for errors of this
script, such as no board or a console that does not answer.

How it works:
  - It waits while another program holds the port (ModemManager probes new
    serial ports for a few seconds), then takes it for itself alone (TIOCEXCL),
    so nothing else writes into the shell meanwhile.
  - A command is sent base64-encoded, in lines short enough for the board's
    terminal (at most 4095 bytes a line), saved in /run and run there by bash.
    So quotes, "!" and long scripts need no care. The command's stdin is
    /dev/null.
  - Its output is framed by markers with a random token; only what lies between
    them is printed. The board's terminal is set to -echo -onlcr for this, and
    back to "sane" by "shell".
  - Nothing here runs on this computer except the script itself.

Only Python's standard library is used.
"""

import argparse
import base64
import errno
import fcntl
import glob
import hashlib
import os
import secrets
import select
import shlex
import sys
import termios
import time
import tty

BY_ID_DIR = "/dev/serial/by-id"
# Our gadgets' USB names, as /dev/serial/by-id/ shows them
BOARD_NAMES = {
    "xiaomi-mia1": "Xiaomi_Mi_A1",
    "mi-a1": "Xiaomi_Mi_A1",
    "dongle": "4G_Wifi_Dongle",
}
# The ACM function is interface 2 of our gadget (after the two of NCM)
CONSOLE_GLOB = "usb-*_Debian_*-if02"

CHUNK_CHARACTERS = 2048     # base64 characters a line, well below 4095
EXIT_TIMEOUT = 124
EXIT_INTERRUPTED = 130
EXIT_ERROR = 2
CTRL_C = b"\x03"
CTRL_U = b"\x15"            # clears a half-typed line
CTRL_RIGHT_BRACKET = b"\x1d"


class ConsoleError(Exception):
    pass


def say(message):
    print("usb-console: " + message, file=sys.stderr, flush=True)


# ------------------------------------------------------------------------------
# Finding the board
# ------------------------------------------------------------------------------

def connected_consoles():
    return sorted(glob.glob(os.path.join(BY_ID_DIR, CONSOLE_GLOB)))


def find_console(board):
    if board and board.startswith("/dev/"):
        return board
    consoles = connected_consoles()
    if board:
        part = BOARD_NAMES.get(board.lower(), board)
        consoles = [c for c in consoles if part.lower() in os.path.basename(c).lower()]
        if not consoles:
            raise ConsoleError("no console of board '%s' is connected (see: list)" % board)
    if not consoles:
        raise ConsoleError("no board console is connected")
    if len(consoles) > 1:
        names = ", ".join(os.path.basename(c) for c in consoles)
        raise ConsoleError("more than one board is connected, choose one with --board: " + names)
    return consoles[0]


# ------------------------------------------------------------------------------
# The serial port
# ------------------------------------------------------------------------------

class Console:
    def __init__(self, path, open_timeout):
        self.path = path
        self.fd = self._open(open_timeout)
        self._set_raw()
        self.pending = b""          # read, but not yet used

    def _open(self, open_timeout):
        deadline = time.monotonic() + open_timeout
        told = False
        while True:
            fd = None
            try:
                fd = os.open(self.path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)  # another usb-console
                fcntl.ioctl(fd, termios.TIOCEXCL)               # everyone else
                return fd
            except OSError as error:
                if fd is not None:
                    os.close(fd)
                if error.errno not in (errno.EBUSY, errno.ENOENT, errno.EWOULDBLOCK):
                    raise ConsoleError("cannot open %s: %s" % (self.path, error.strerror))
                if time.monotonic() >= deadline:
                    what = "not there" if error.errno == errno.ENOENT else "busy"
                    raise ConsoleError("%s is still %s after %d s" % (self.path, what, open_timeout))
                if not told:
                    say("%s is %s, waiting (ModemManager probes new ports for a while)"
                        % (self.path, "not there yet" if error.errno == errno.ENOENT else "busy"))
                    told = True
                time.sleep(0.5)

    def _set_raw(self):
        attributes = termios.tcgetattr(self.fd)
        attributes[0] = 0                                   # iflag
        attributes[1] = 0                                   # oflag
        attributes[2] |= termios.CLOCAL | termios.CREAD     # cflag
        attributes[3] = 0                                   # lflag: no echo, no signals
        attributes[6][termios.VMIN] = 0
        attributes[6][termios.VTIME] = 0
        termios.tcsetattr(self.fd, termios.TCSANOW, attributes)

    def close(self):
        os.close(self.fd)

    def write(self, data):
        while data:
            try:
                written = os.write(self.fd, data)
                data = data[written:]
            except BlockingIOError:
                select.select([], [self.fd], [], 1)

    def read(self, timeout):
        """What has arrived within timeout seconds; b"" if nothing."""
        if self.pending:
            data, self.pending = self.pending, b""
            return data
        ready, _, _ = select.select([self.fd], [], [], timeout)
        if not ready:
            return b""
        try:
            data = os.read(self.fd, 65536)
        except BlockingIOError:
            return b""
        except OSError as error:
            raise ConsoleError("reading %s failed: %s (board gone?)" % (self.path, error.strerror))
        if not data:
            raise ConsoleError("%s was closed (board gone?)" % self.path)
        return data

    def wait_for(self, marker, timeout):
        """Read until marker has arrived. Keeps what follows it. True if found."""
        seen = b""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            seen += self.read(min(0.2, max(0.0, deadline - time.monotonic())))
            position = seen.find(marker)
            if position >= 0:
                self.pending = seen[position + len(marker):]
                return True
        return False

    def send_line(self, line):
        """Type one shell line. A leading space keeps it out of bash's history."""
        self.write(b" " + line.encode() + b"\r")

    # --------------------------------------------------------------------------

    def sync(self, timeout=4.0, tries=3):
        """Get a fresh prompt, and set the board's terminal to -echo -onlcr."""
        for attempt in range(tries):
            token = secrets.token_hex(6)
            # The marker is split in the typed line, so its echo cannot match.
            self.write(CTRL_U)
            self.send_line("stty -echo -onlcr 2>/dev/null; printf '%%s%%s\\n' SY 'NC-%s'" % token)
            if self.wait_for(("SYNC-%s\n" % token).encode(), timeout):
                self._drain(0.2)
                return
            if attempt == 0:
                say("the console does not answer yet, retrying")
        raise ConsoleError("the shell on %s does not answer (a command still running? "
                           "try: shell, then Ctrl-C)" % self.path)

    def _drain(self, quiet_seconds):
        """Drop output until the board has been quiet for a moment (the prompt)."""
        self.pending = b""
        while self.read(quiet_seconds):
            pass

    def stop_command(self):
        """Ctrl-C, then a fresh prompt."""
        self.write(CTRL_C)
        time.sleep(0.3)
        try:
            self.sync(timeout=3.0, tries=2)
        except ConsoleError as error:
            say(str(error))

    def upload_base64(self, text, remote_path):
        """Write base64 text, line by line, to remote_path on the board."""
        quoted = shlex.quote(remote_path)
        self.send_line("umask 077; : > %s" % quoted)
        for start in range(0, len(text), CHUNK_CHARACTERS):
            chunk = text[start:start + CHUNK_CHARACTERS]
            token = secrets.token_hex(6)
            # Wait for each line: the terminal holds only 4 KiB of typed input.
            self.send_line("printf %%s %s >> %s; printf '%%s%%s\\n' AC 'K-%s'"
                           % (chunk, quoted, token))
            if not self.wait_for(("ACK-%s\n" % token).encode(), 10.0):
                raise ConsoleError("the board did not take part of the upload")

    def run(self, script, timeout=None, output=None):
        """Run a shell script on the board. Returns (exit code, output or None).

        With output=None, the output goes to stdout as it comes; with output=[]
        it is collected and returned instead."""
        token = secrets.token_hex(8)
        begin = "=begin-%s=" % token
        end = "=end-%s=" % token
        remote = "/run/usb-console-%s" % token
        # The script removes itself first, so that nothing stays in /run when
        # it is stopped with Ctrl-C.
        wrapped = ("rm -f \"$0\"\n"
                   "printf '%%s\\n' '%s'\n"
                   "(\n%s\n) </dev/null\n"
                   "status=$?\n"
                   "printf '\\n%%s %%d\\n' '%s' \"$status\"\n") % (begin, script, end)
        self.upload_base64(base64.b64encode(wrapped.encode()).decode(), remote + ".b64")
        self.send_line("base64 -d %s.b64 > %s; rm -f %s.b64; bash %s"
                       % (remote, remote, remote, remote))

        if not self.wait_for((begin + "\n").encode(), 15.0):
            raise ConsoleError("the command did not start on the board")

        end_marker = ("\n" + end + " ").encode()
        collected = bytearray()
        buffer = b""
        deadline = None if timeout is None else time.monotonic() + timeout

        def emit(data):
            if not data:
                return
            if output is None:
                sys.stdout.buffer.write(data)
                sys.stdout.buffer.flush()
            else:
                collected.extend(data)

        try:
            while True:
                if deadline is not None and time.monotonic() >= deadline:
                    emit(buffer)
                    say("no end after %s s, stopping it with Ctrl-C" % timeout)
                    self.stop_command()
                    return EXIT_TIMEOUT, bytes(collected)
                buffer += self.read(0.2)
                position = buffer.find(end_marker)
                if position >= 0:
                    emit(buffer[:position])
                    rest = buffer[position + len(end_marker):]
                    while b"\n" not in rest:
                        rest += self.read(1.0)
                    status = int(rest.split(b"\n", 1)[0])
                    self._drain(0.2)
                    return status, bytes(collected)
                # Keep what could be the start of the end marker.
                keep = len(end_marker) - 1
                if len(buffer) > keep:
                    emit(buffer[:-keep])
                    buffer = buffer[-keep:]
        except KeyboardInterrupt:
            emit(buffer)
            self.stop_command()
            return EXIT_INTERRUPTED, bytes(collected)


# ------------------------------------------------------------------------------
# Commands
# ------------------------------------------------------------------------------

def command_list(arguments):
    consoles = connected_consoles()
    if not consoles:
        print("no board console is connected")
        return 1
    for path in consoles:
        print("%s -> %s" % (path, os.path.realpath(path)))
    return 0


def command_wait(arguments):
    deadline = time.monotonic() + arguments.timeout
    while True:
        try:
            path = find_console(arguments.board)
            break
        except ConsoleError:
            if time.monotonic() >= deadline:
                raise
            time.sleep(1)
    console = Console(path, max(1, deadline - time.monotonic()))
    try:
        console.sync(timeout=5.0, tries=max(1, int((deadline - time.monotonic()) / 5)))
        status, text = console.run("echo \"$(hostname) up $(cut -d' ' -f1 /proc/uptime) s\"",
                                   timeout=20, output=[])
        print(text.decode(errors="replace").strip())
        return status
    finally:
        console.close()


def open_console(arguments):
    console = Console(find_console(arguments.board), arguments.open_timeout)
    console.sync()
    return console


def command_run(arguments):
    script = sys.stdin.read() if arguments.command == ["-"] else " ".join(arguments.command)
    if not script.strip():
        raise ConsoleError("no command given")
    console = open_console(arguments)
    try:
        status, _ = console.run(script, timeout=arguments.timeout)
        return status
    finally:
        console.close()


def command_monitor(arguments):
    script = " ".join(arguments.command) or "journalctl -f -n 20 -o short-monotonic --no-pager"
    console = open_console(arguments)
    try:
        say("following '%s', Ctrl-C ends it" % script)
        status, _ = console.run(script)
        return 0 if status == EXIT_INTERRUPTED else status
    finally:
        console.close()


def remote_sha256(console, remote):
    status, text = console.run("sha256sum %s" % shlex.quote(remote), timeout=120, output=[])
    if status != 0:
        raise ConsoleError("sha256sum on the board failed: " + text.decode(errors="replace").strip())
    return text.split()[0].decode()


def command_push(arguments):
    with open(arguments.local, "rb") as source:
        data = source.read()
    expected = hashlib.sha256(data).hexdigest()
    console = open_console(arguments)
    try:
        remote = arguments.remote
        temporary = "%s.usb-console-%s" % (remote, secrets.token_hex(4))
        console.upload_base64(base64.b64encode(data).decode(), temporary + ".b64")
        status, text = console.run("base64 -d %s.b64 > %s && rm -f %s.b64 && mv -f %s %s"
                                   % tuple(shlex.quote(p) for p in
                                           (temporary, temporary, temporary, temporary, remote)),
                                   timeout=120, output=[])
        if status != 0:
            raise ConsoleError("writing %s failed: %s" % (remote, text.decode(errors="replace").strip()))
        actual = remote_sha256(console, remote)
        if actual != expected:
            raise ConsoleError("%s differs after the copy: %s, expected %s" % (remote, actual, expected))
        print("%s -> %s: %d bytes, sha256 %s" % (arguments.local, remote, len(data), actual))
        return 0
    finally:
        console.close()


def command_pull(arguments):
    if os.path.lexists(arguments.local):
        raise ConsoleError("%s exists already, not overwriting it" % arguments.local)
    console = open_console(arguments)
    try:
        status, text = console.run("base64 -w 0 %s" % shlex.quote(arguments.remote),
                                   timeout=arguments.timeout, output=[])
        if status != 0:
            raise ConsoleError("reading %s failed: %s" % (arguments.remote,
                                                         text.decode(errors="replace").strip()))
        data = base64.b64decode(text)
        expected = remote_sha256(console, arguments.remote)
    finally:
        console.close()
    actual = hashlib.sha256(data).hexdigest()
    if actual != expected:
        raise ConsoleError("the copy differs: %s, the board has %s" % (actual, expected))
    with open(arguments.local, "xb") as target:     # never overwrite
        target.write(data)
    print("%s -> %s: %d bytes, sha256 %s" % (arguments.remote, arguments.local, len(data), actual))
    return 0


def command_shell(arguments):
    console = open_console(arguments)
    console.send_line("stty sane")
    say("connected to %s, Ctrl-] leaves" % console.path)
    interactive = sys.stdin.isatty()
    saved = termios.tcgetattr(sys.stdin.fileno()) if interactive else None
    try:
        if interactive:
            tty.setraw(sys.stdin.fileno())
        while True:
            ready, _, _ = select.select([sys.stdin.fileno(), console.fd], [], [])
            if console.fd in ready:
                data = console.read(0)
                sys.stdout.buffer.write(data)
                sys.stdout.buffer.flush()
            if sys.stdin.fileno() in ready:
                data = os.read(sys.stdin.fileno(), 1024)
                if not data or CTRL_RIGHT_BRACKET in data:
                    break
                console.write(data)
    finally:
        if saved is not None:
            termios.tcsetattr(sys.stdin.fileno(), termios.TCSADRAIN, saved)
        console.close()
    print()
    return 0


def main():
    parser = argparse.ArgumentParser(
        description="Talk to a board over its USB serial console (CDC ACM), without a network.")
    parser.add_argument("--board", default=os.environ.get("USB_CONSOLE_BOARD"),
                        help="xiaomi-mia1, dongle, part of the by-id name, or a device path")
    parser.add_argument("--open-timeout", type=float, default=60,
                        help="seconds to wait for a busy or missing port (default 60)")
    commands = parser.add_subparsers(dest="name", required=True)

    commands.add_parser("list", help="show connected consoles").set_defaults(function=command_list)

    wait = commands.add_parser("wait", help="wait until the console answers")
    wait.add_argument("-t", "--timeout", type=float, default=120)
    wait.set_defaults(function=command_wait)

    run = commands.add_parser("run", help="run a command, exit with its status")
    run.add_argument("-t", "--timeout", type=float, default=None,
                     help="stop it with Ctrl-C after this many seconds")
    run.add_argument("command", nargs=argparse.REMAINDER)
    run.set_defaults(function=command_run)

    monitor = commands.add_parser("monitor", help="follow output until Ctrl-C")
    monitor.add_argument("command", nargs=argparse.REMAINDER)
    monitor.set_defaults(function=command_monitor)

    push = commands.add_parser("push", help="copy a file to the board")
    push.add_argument("local")
    push.add_argument("remote")
    push.set_defaults(function=command_push)

    pull = commands.add_parser("pull", help="copy a file from the board")
    pull.add_argument("remote")
    pull.add_argument("local")
    pull.add_argument("-t", "--timeout", type=float, default=300)
    pull.set_defaults(function=command_pull)

    commands.add_parser("shell", help="interactive shell, Ctrl-] leaves").set_defaults(
        function=command_shell)

    arguments = parser.parse_args()
    try:
        return arguments.function(arguments)
    except (ConsoleError, OSError) as error:
        say(str(error))
        return EXIT_ERROR
    except KeyboardInterrupt:
        return EXIT_INTERRUPTED


if __name__ == "__main__":
    sys.exit(main())
