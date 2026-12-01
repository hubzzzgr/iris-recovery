"""Generate the single build-specific C++ configuration; standard library only."""
import argparse
import hashlib
import json
import struct
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SHA = 'af6f1745d4499da643b7726171852541e3ff75c951ad62f594bf880055026a76'
UUID = 'a941e5ef4e183eb4bda9c674e163432a'


def macho(raw):
    if len(raw) < 32 or struct.unpack_from('<I', raw)[0] != 0xfeedfacf:
        raise ValueError('Expected thin little-endian 64-bit Mach-O')
    commands, command_bytes = struct.unpack_from('<II', raw, 16)
    segments, symbols, uuid = [], {}, None
    offset, symtab = 32, None
    for _ in range(commands):
        command, size = struct.unpack_from('<II', raw, offset)
        if size < 8 or offset + size > 32 + command_bytes or offset + size > len(raw):
            raise ValueError('Malformed Mach-O command')
        if command == 0x19:
            va, vsize, fileoff, filesize = struct.unpack_from('<QQQQ', raw, offset + 24)
            protection = struct.unpack_from('<I', raw, offset + 60)[0]
            segments.append((va, vsize, fileoff, filesize, protection))
        if command == 0x1b:
            uuid = raw[offset + 8:offset + 24].hex()
        if command == 2:
            symtab = struct.unpack_from('<IIII', raw, offset + 8)
        offset += size
    if symtab:
        symoff, count, stroff, strsize = symtab
        for index in range(count):
            nameoff, kind, _, _, value = struct.unpack_from('<IBBHQ', raw, symoff + index * 16)
            if kind & 0xe0 or not kind & 0xe or nameoff >= strsize:
                continue
            end = raw.index(b'\0', stroff + nameoff, stroff + strsize)
            symbols[raw[stroff + nameoff:end].decode('utf-8')] = value
    return uuid, segments, symbols


def bytes_at(raw, segments, rva, count=16):
    for va, _, offset, size, _ in segments:
        if va <= rva and rva + count <= va + size:
            return raw[offset + rva - va:offset + rva - va + count].hex()
    raise ValueError(f'Non-file-backed address: {rva:#x}')


def export_evidence(workspace):
    raw = (workspace / 'iris.dylib').read_bytes()
    if hashlib.sha256(raw).hexdigest() != SHA:
        raise ValueError('Iris digest mismatch')
    uuid, segments, _ = macho(raw)
    if uuid != UUID:
        raise ValueError('Iris UUID mismatch')
    table = json.loads((workspace / 'analysis/companion-tables.json').read_text())
    if table['target']['sha256'] != SHA:
        raise ValueError('Table target mismatch')
    hooks = []
    for row in table['hooks']:
        replacement = int(row['replacement_rva'], 16)
        hooks.append({'site': row['site'], 'class': row['class']['name'],
                      'selector': row['selector']['name'],
                      'class_key': row['class'].get('opaque_id'),
                      'selector_key': row['selector'].get('opaque_id'),
                      'replacement': replacement, 'slot': int(row['original_slot_rva'], 16),
                      'fingerprint': bytes_at(raw, segments, replacement)})
    config = {'sha256': SHA, 'uuid': UUID, 'minimum_ios': '15.0',
              'state': {'status': 0x556148, 'expiration': 0x555ea8,
                        'forced_status': 1, 'forced_expiration': 0x7fffffffffffffff},
              'checks': [{'rva': rva, 'bytes': bytes_at(raw, segments, rva)}
                         for rva in (0x80c0, 0xba00)],
              'hooks': hooks, 'unresolved_ids': sorted(table['required_names']),
              'evidence': {'hooks': 'analysis/companion-tables.json',
                           'state': 'analysis/IRIS-AUTH-STATE-FOLLOWUP.md',
                           'scope': 'Static bytes and synthetic fixtures; device execution unverified'}}
    (ROOT / 'config').mkdir(exist_ok=True)
    (ROOT / 'config/target.json').write_text(json.dumps(config, indent=2) + '\n')


def render(config):
    def byte_array(value):
        value = bytes.fromhex(value)
        if len(value) != 16:
            raise ValueError('Fingerprint must contain 16 bytes')
        return '{' + ','.join(f'0x{x:02x}' for x in value) + '}'
    uuid = bytes.fromhex(config['uuid'])
    if len(uuid) != 16:
        raise ValueError('Invalid UUID')
    selected, missing = [], []
    for row in config['hooks']:
        if not row['class'] or not row['selector']:
            missing.append(row)
            continue
        if any('\0' in row[key] for key in ('class', 'selector')):
            raise ValueError('Embedded NUL')
        if row['slot'] % 8 or row['replacement'] % 4:
            raise ValueError('Misaligned address')
        selected.append('    {' + ','.join((json.dumps(row['class']), json.dumps(row['selector']),
                         hex(row['replacement']), hex(row['slot']), byte_array(row['fingerprint']),
                         json.dumps(row['site']))) + '}')
    checks = ['    {' + hex(row['rva']) + ',' + byte_array(row['bytes']) + '}' for row in config['checks']]
    state = config['state']
    return '\n'.join([
        '// Generated from config/target.json. Do not edit addresses here.',
        '#pragma once', '#include <cstddef>', '#include <cstdint>',
        'namespace iris_config {',
        'struct Hook { const char *className, *selector; uintptr_t replacement, slot; uint8_t bytes[16]; const char *site; };',
        'struct Check { uintptr_t rva; uint8_t bytes[16]; };',
        'inline constexpr uint8_t kUUID[16] = ' + byte_array(config['uuid']) + ';',
        'inline constexpr const char *kSHA256 = ' + json.dumps(config['sha256']) + ';',
        'inline constexpr uintptr_t kStatus = ' + hex(state['status']) + ';',
        'inline constexpr uintptr_t kExpiration = ' + hex(state['expiration']) + ';',
        'inline constexpr uint32_t kForcedStatus = ' + str(state['forced_status']) + ';',
        'inline constexpr uint64_t kForcedExpiration = ' + str(state['forced_expiration']) + 'ULL;',
        'inline constexpr Hook kHooks[] = {', ',\n'.join(selected), '};',
        'inline constexpr Check kChecks[] = {', ',\n'.join(checks), '};',
        f'inline constexpr size_t kUnresolvedHooks = {len(missing)};',
        f'inline constexpr size_t kUnresolvedNames = {len(config["unresolved_ids"])};',
        '} // namespace iris_config', ''])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--export-evidence', type=Path)
    parser.add_argument('--config', type=Path, default=ROOT / 'config/target.json')
    parser.add_argument('--output', type=Path, default=ROOT / 'Sources/TargetConfig.h')
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    if args.export_evidence:
        export_evidence(args.export_evidence.resolve())
    config = json.loads(args.config.read_text())
    generated = render(config)
    if args.check:
        if args.output.read_text() != generated:
            raise SystemExit('Generated TargetConfig.h is stale')
    else:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(generated)
    print(json.dumps({'resolved_hooks': sum(bool(h['class'] and h['selector']) for h in config['hooks']),
                      'unresolved_hooks': sum(not(h['class'] and h['selector']) for h in config['hooks']),
                      'device_verified': False}))


if __name__ == '__main__':
    main()
