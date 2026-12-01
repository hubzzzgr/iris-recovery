"""Apply/undo the exact-build Iris native login-wrapper patch. No target execution."""
import argparse
import hashlib
import json
from pathlib import Path
from generate import macho, bytes_at

ROOT = Path(__file__).resolve().parents[1]


def transform(raw, config, undo=False):
    expected = config['output_sha256' if undo else 'input_sha256']
    if hashlib.sha256(raw).hexdigest() != expected:
        raise ValueError('Input digest mismatch; refusing an unknown or already-modified build')
    uuid, segments, _ = macho(raw)
    if uuid != config['uuid']:
        raise ValueError('Mach-O UUID mismatch')
    patch = config['patch']
    rva, offset = int(patch['rva'], 16), int(patch['file_offset'], 16)
    old = bytes.fromhex(patch['replacement_hex' if undo else 'original_hex'])
    new = bytes.fromhex(patch['original_hex' if undo else 'replacement_hex'])
    if len(old) != 4 or len(new) != 4 or rva % 4 or offset % 4:
        raise ValueError('Expected one aligned ARM64 instruction')
    if bytes_at(raw, segments, rva, 4) != old.hex() or raw[offset:offset + 4] != old:
        raise ValueError('Instruction bytes or RVA/file mapping mismatch')
    result = raw[:offset] + new + raw[offset + 4:]
    wanted = config['input_sha256' if undo else 'output_sha256']
    if hashlib.sha256(result).hexdigest() != wanted:
        raise ValueError('Output digest mismatch')
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--input', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--config', type=Path, default=ROOT / 'config/login-pass-through.json')
    parser.add_argument('--undo', action='store_true')
    args = parser.parse_args()
    if args.input.resolve() == args.output.resolve():
        raise SystemExit('In-place patching is disabled; keep the original artifact')
    config = json.loads(args.config.read_text())
    raw = args.input.read_bytes()
    try:
        result = transform(raw, config, args.undo)
    except ValueError as error:
        raise SystemExit(str(error)) from error
    if args.output.exists() and args.output.read_bytes() != result:
        raise SystemExit('Output exists with different content; choose another output path')
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(result)
    record = {'patch': config['name'], 'undo': args.undo,
              'input_sha256': hashlib.sha256(raw).hexdigest(),
              'output_sha256': hashlib.sha256(result).hexdigest(),
              'uuid': config['uuid'], 'instruction': config['patch'],
              'changed_file_offsets': [hex(i) for i, (a, b) in enumerate(zip(raw, result)) if a != b],
              'requires_resigning': True, 'target_execution_verified': False}
    args.output.with_suffix(args.output.suffix + '.patch.json').write_text(json.dumps(record, indent=2) + '\n')
    print(json.dumps(record, indent=2))


if __name__ == '__main__':
    main()
