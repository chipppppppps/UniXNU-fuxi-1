"""Read the primary streams in fuxi CamX 3.5 sensor modules. No camera I/O."""
import json
from pathlib import Path
import struct
import sys


def modes(path, *, include_registers=False):
    blob = path.read_bytes()
    if not blob.startswith(b'QTI Chromatix Header') or struct.unpack_from('<HH', blob, 32) != (3, 5):
        raise ValueError(f'Unsupported module {path}')
    start, size, kind, base = struct.unpack_from('<4I', blob, 172)
    if kind != 1 or size % 60 or start + size != base:
        raise ValueError('Invalid symbol table')
    symbols = {}
    for offset in range(start, base, 60):
        index, name, pos, length = struct.unpack_from('<I32s12xII', blob, offset)
        symbols[index] = (name.rstrip(b'\0'), blob[base+pos:base+pos+length])

    def data(index, name, length):
        tag, body = symbols[index]
        if tag != name or len(body) != length:
            raise ValueError(f'Invalid {name} reference {index}')
        return body

    def registers(ref, count):
        body = data(ref, b'regSetting', count*40)
        for slave_count, slave_ref, addr, n, val_ref, aw, dw, op, delay_count, delay_ref in struct.iter_unpack('<10I', body):
            if (n, aw, op) != (1, 2, 0) or dw not in (1, 2) or addr > 65535:
                raise ValueError(f'Unsupported write format in {ref}')
            value, = struct.unpack('<I', data(val_ref, b'registerData', 4))
            delay, = struct.unpack('<I', data(delay_ref, b'delayUs', 4))
            if value >= 1 << (8*dw) or delay_count != 1 or slave_count > 1:
                raise ValueError(f'Invalid write in {ref}')
            slave = None
            if slave_count:
                slave, = struct.unpack('<H', data(slave_ref, b'slaveAddr', 2))
            yield dict(address=addr, value=value, bytes=dw, delay_us=delay, slave=slave)

    init, = [body for tag, body in symbols.values() if tag == b'initSettings' and body]
    _, count, ref = struct.unpack_from('<3I', init)
    initial = list(registers(ref, count))
    table, = [body for tag, body in symbols.values() if tag == b'resolutionData' and body]
    for offset in range(0, len(table), 280):
        row = struct.unpack_from('<70I', table, offset)
        fps, = struct.unpack_from('<d', table, offset+76)
        streams = data(row[9], b'streamConfiguration', row[8]*60)
        dt, x, y, w, h, depth = struct.unpack_from('<6I', streams, 8)
        writes = list(registers(row[31], row[30]))
        detail = {}
        if include_registers:
            detail['settings'] = writes
            if offset == 0:
                detail['initialization'] = initial
        yield dict(mode=offset//280, width=w, height=h, fps=fps, bits=depth,
                   csi_dt=dt, x=x, y=y, writes=row[30], **detail)


if __name__ == '__main__':
    print(json.dumps({p.stem: list(modes(p, include_registers="--registers" in sys.argv[2:])) for p in sorted(Path(sys.argv[1]).glob('com.qti.sensormodule.fuxi_*.bin'))}, indent=2))
