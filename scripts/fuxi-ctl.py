#!/usr/bin/env python3
"""fuxi USB control (SXNU1 over the CDC-ACM debug port), for unattended tests.

  fuxi-ctl.py [--log work/roundN-live.log] hello | ping | status
  fuxi-ctl.py tap X Y                      screen pixels (1080x2400, origin top-left)
  fuxi-ctl.py swipe X0 Y0 X1 Y1 [MS]       drag; equal points = long press
  fuxi-ctl.py reboot | reboot-fastboot

Frames are written to the port; replies (SXNU1R lines) are read from the serial capture log, which a capture
process keeps appending to, so this tool never competes with it for the port's input.
"""
import argparse, glob, os, sys, time, zlib


def port():
    p = sorted(glob.glob('/dev/cu.usbmodem*'))
    if not p:
        sys.exit('no USB debug port')
    return p[0]


def frame(session, seq, verb):
    body = 'SXNU1 %016x %08x %s' % (session, seq, verb)
    return ('%s %08x\n' % (body, zlib.crc32(body.encode()) & 0xffffffff)).encode()


_fd = None


def send(data):
    """Writes one frame; the port stays open for the life of the process (opening it costs ~0.7 s on macOS)."""
    global _fd
    import termios
    if _fd is None:
        _fd = os.open(port(), os.O_WRONLY | os.O_NOCTTY | os.O_NONBLOCK)
        a = termios.tcgetattr(_fd)
        a[0] = a[1] = a[3] = 0
        a[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
        a[4] = a[5] = termios.B115200
        termios.tcsetattr(_fd, termios.TCSANOW, a)
    os.write(_fd, data)


def wait_reply(log, start, seq, timeout=6.0):
    tag = ' %08x ' % seq
    end = time.time() + timeout
    while time.time() < end:
        try:
            with open(log, 'rb') as f:
                f.seek(start)
                text = f.read().decode('latin1')
                text = text[:text.rfind('\n') + 1]   # complete lines only
                for line in text.splitlines():
                    if 'SXNU1R' in line and tag in line:
                        r = line[line.index('SXNU1R'):].rstrip('\r')
                        body, _, crc = r.rpartition(' ')
                        if '%08x' % (zlib.crc32(body.encode('latin1')) & 0xffffffff) != crc:
                            return 'CORRUPT ' + r[:60]
                        return r
        except FileNotFoundError:
            pass
        time.sleep(0.02)
    return None


def latest_log():
    logs = sorted(glob.glob(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'round*-live.log')), key=os.path.getmtime)
    return logs[-1] if logs else None


def call(log, session, seq, verb):
    start = os.path.getsize(log) if os.path.exists(log) else 0
    send(frame(session, seq, verb))
    return wait_reply(log, start, seq)


def hello(log):
    r = call(log, 0, 0, 'HELLO')
    if not r or 'session=' not in r:
        sys.exit('no HELLO reply (control off, or no capture writing %s)' % log)
    session = int(r.split('session=')[1].split()[0], 16)
    last = int(r.split('last_seq=')[1].split()[0], 16)
    return session, last, r


def shot(log, session, seq, out):
    for attempt in range(5):
        seq, ok = shot_once(log, session, seq, out)
        if ok:
            return
        print('chunk corrupted by console output, retrying (%d)' % (attempt + 1))
    sys.exit('screenshot failed')


def shot_once(log, session, seq, out):
    import struct
    seq += 1
    r = call(log, session, seq, 'SCREENSHOT')
    if not r or ' OK ' not in r:
        sys.exit('SCREENSHOT failed: %s' % r)
    kv = dict(x.split('=', 1) for x in r.split() if '=' in x)
    w, h, enc = int(kv['width']), int(kv['height']), int(kv['encoded'])
    data = bytearray(); t0 = time.time()
    while len(data) < enc:
        seq += 1
        r = call(log, session, seq, 'SHOTNEXT')
        if r and r.startswith('CORRUPT'):
            return seq, False
        if not r or 'data=' not in r:
            sys.exit('SHOTNEXT failed at %d/%d: %s' % (len(data), enc, r))
        data += bytes.fromhex(r.split('data=')[1].split()[0])
    if kv.get('encoding') == 'rle':
        rgb = bytearray()
        for i in range(0, len(data), 4):
            rgb += data[i + 1:i + 4] * data[i]
    else:
        rgb = data
    rows = b''.join(b'\0' + bytes(rgb[y * w * 3:(y + 1) * w * 3]) for y in range(h))
    def chunk(tag, body):
        return struct.pack('>I', len(body)) + tag + body + struct.pack('>I', zlib.crc32(tag + body) & 0xffffffff)
    png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + \
          chunk(b'IDAT', zlib.compress(rows, 6)) + chunk(b'IEND', b'')
    open(out, 'wb').write(png)
    print('%s %dx%d %d bytes in %.1fs' % (out, w, h, enc, time.time() - t0))
    return seq, True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--log', default=None)
    ap.add_argument('cmd')
    ap.add_argument('args', nargs='*', type=int)
    ap.add_argument('--out', default='work/shot.png')
    o = ap.parse_args()
    log = o.log or latest_log()
    if not log:
        sys.exit('no capture log')
    session, last, r = hello(log)
    if o.cmd == 'hello':
        print(r)
        return
    verbs = {'ping': 'PING', 'status': 'STATUS', 'reboot': 'REBOOT', 'reboot-fastboot': 'REBOOT-FASTBOOT'}
    if o.cmd == 'shot':
        return shot(log, session, last, o.out)
    if o.cmd in verbs:
        verb = verbs[o.cmd]
    elif o.cmd == 'orient' and len(o.args) == 1:
        verb = 'SWP-7fff-%04x-0000-0000-0000' % o.args[0]
    elif o.cmd == 'lead' and len(o.args) == 1:
        verb = 'SWP-7ffe-%04x-0000-0000-0000' % o.args[0]
    elif o.cmd == 'cpu' and len(o.args) == 1:
        verb = 'SWP-7ffd-%04x-0000-0000-0000' % o.args[0]
    elif o.cmd == 'tap' and len(o.args) == 2:
        verb = 'TAP-%04x-%04x' % tuple(o.args)
    elif o.cmd == 'swipe' and len(o.args) in (4, 5):
        a = o.args + [300] * (5 - len(o.args))
        verb = 'SWP-%04x-%04x-%04x-%04x-%04x' % tuple(a)
    else:
        sys.exit(__doc__)
    print(call(log, session, last + 1, verb) or 'no reply (a reboot does not always answer before the reset)')


if __name__ == '__main__':
    main()
