#!/usr/bin/env python3
"""Append the phone's USB debug serial to a log file until Ctrl-C (macOS / Linux). usage: fuxi-serial.py LOG"""
import glob, os, sys, time, termios

if len(sys.argv) != 2:
    sys.exit(__doc__)
out = open(sys.argv[1], 'ab', buffering=0)
try:
    while True:
        ports = sorted(glob.glob('/dev/cu.usbmodem*') + glob.glob('/dev/ttyACM*'))
        if not ports:
            time.sleep(0.5)
            continue
        fd = -1
        try:
            fd = os.open(ports[0], os.O_RDONLY | os.O_NOCTTY)
            a = termios.tcgetattr(fd)
            a[0] = a[1] = a[3] = 0
            a[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
            a[4] = a[5] = termios.B115200
            termios.tcsetattr(fd, termios.TCSANOW, a)
            while True:
                data = os.read(fd, 4096)
                if not data:
                    raise OSError('closed')
                out.write(data)
        except (OSError, termios.error):
            out.write(b'\n==== serial lost ====\n')
            time.sleep(0.5)
        finally:
            if fd >= 0:
                os.close(fd)
except KeyboardInterrupt:
    pass
