"""Synthetic terminal input and query fixture. Prints only stage outcomes."""
import os
import re
import select
import sys
import termios
import time
import tty

fd = sys.stdin.fileno()
saved = termios.tcgetattr(fd)


def write(value):
    os.write(sys.stdout.fileno(), value)


def read_input(timeout=3):
    ready, _, _ = select.select([fd], [], [], timeout)
    if not ready:
        return b""
    data = os.read(fd, 4096)
    deadline = time.monotonic() + 0.15
    while time.monotonic() < deadline:
        ready, _, _ = select.select([fd], [], [], max(0, deadline - time.monotonic()))
        if not ready:
            break
        data += os.read(fd, 4096)
    return data


def require(result, stage):
    write(("\r\n" + stage + ("_OK" if result else "_FAILED") + "\r\n").encode())
    if not result:
        raise SystemExit(1)


try:
    tty.setraw(fd)
    write(b"\x1b[2J\x1b[5;7H\x1b[6n")
    require(read_input() == b"\x1b[5;7R", "M7_QUERY")
    write(b"WAIT_KEY\r\n")
    require(read_input() == b"\x1b[A", "M7_ARROW")
    write(b"WAIT_CTRL\r\n")
    require(read_input() == b"\x03", "M7_CTRL")
    write(b"\x1b[?2004hWAIT_PASTE\r\n")
    require(read_input() == "\x1b[200~貼り付け\x1b[201~".encode(), "M7_PASTE")
    write(b"\x1b[?1000h\x1b[?1006hWAIT_MOUSE\r\n")
    require(re.fullmatch(rb"\x1b\[<0;\d+;\d+M\x1b\[<0;\d+;\d+m", read_input()), "M7_MOUSE")
finally:
    write(b"\x1b[?1000l\x1b[?1006l\x1b[?2004l")
    termios.tcsetattr(fd, termios.TCSANOW, saved)
