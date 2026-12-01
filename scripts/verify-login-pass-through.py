"""Execute the measured ARM64 wrapper with a synthetic continuation in Unicorn.

This checks callback removal, register preservation and original prologue replay.
It does not execute Snapchat, model the removed callback, or contact a server.
"""
import argparse
import hashlib
import importlib.util
import json
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT.parent / 'analysis/python-deps'))
import unicorn as uc
import unicorn.arm64_const as arm

spec = importlib.util.spec_from_file_location('login_patch', ROOT / 'scripts/patch-login-pass-through.py')
patcher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(patcher)


def run_fixture(config, patched, seed):
    hook = config['hook']
    entry = int(hook['entry_rva'], 16)
    callback = int(hook['callback_rva'], 16)
    slot = int(hook['continuation_slot_rva'], 16)
    original = bytes.fromhex(hook['original_hex'])
    assert hashlib.sha256(original).hexdigest() == hook['original_sha256']
    code = bytearray(original)
    offset = int(config['patch']['rva'], 16) - entry
    assert code[offset:offset + 4].hex() == config['patch']['original_hex']
    if patched:
        code[offset:offset + 4] = bytes.fromhex(config['patch']['replacement_hex'])
    machine = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
    machine.mem_map(0, 0x601000)
    machine.mem_map(0x10000000, 0x20000)
    machine.mem_write(entry, bytes(code))
    # Synthetic stop sites, never a guessed real continuation address.
    continuation = 0x600400
    machine.mem_write(continuation, bytes.fromhex('c0035fd6'))
    machine.mem_write(callback, bytes.fromhex('1f2003d5'))
    machine.mem_write(slot, struct.pack('<Q', continuation))
    initial_sp = 0x10010000
    mask64, mask128 = (1 << 64) - 1, (1 << 128) - 1
    registers = {i: ((seed + 1) * 0x123456789abcdef + i * 0x1020304050607) & mask64 for i in range(31)}
    vectors = {i: ((seed + 1) * 0x123456789abcdef0011223344556677 + i * 0x10203040506070809) & mask128
               for i in range(32)}
    for i, value in registers.items():
        machine.reg_write(getattr(arm, f'UC_ARM64_REG_X{i}'), value)
    for i, value in vectors.items():
        machine.reg_write(getattr(arm, f'UC_ARM64_REG_Q{i}'), value)
    flags = seed << 28
    machine.reg_write(arm.UC_ARM64_REG_NZCV, flags)
    machine.reg_write(arm.UC_ARM64_REG_SP, initial_sp)
    observed = {'instructions': 0, 'stop': None}

    def on_code(emulator, pc, size, context):
        observed['instructions'] += 1
        if pc in (callback, continuation):
            observed['stop'] = 'callback entry' if pc == callback else 'synthetic original continuation'
            emulator.emu_stop()

    machine.hook_add(uc.UC_HOOK_CODE, on_code)
    machine.emu_start(entry, 0, count=500)
    if not patched:
        assert observed['stop'] == 'callback entry', observed
    else:
        assert observed['stop'] == 'synthetic original continuation', observed
        for i, value in registers.items():
            expected = continuation if i == 17 else value
            assert machine.reg_read(getattr(arm, f'UC_ARM64_REG_X{i}')) == expected, f'x{i} changed'
        for i, value in vectors.items():
            assert machine.reg_read(getattr(arm, f'UC_ARM64_REG_Q{i}')) == value, f'q{i} changed'
        assert machine.reg_read(arm.UC_ARM64_REG_NZCV) == flags
        expected_sp = initial_sp - hook['original_stack_frame_size']
        assert machine.reg_read(arm.UC_ARM64_REG_SP) == expected_sp
        replay = struct.unpack('<QQQQ', machine.mem_read(expected_sp + 0xf0, 32))
        assert replay == (registers[28], registers[27], registers[26], registers[25])
    return {'patched': patched, 'nzcv': hex(flags), **observed}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--input', type=Path, help='Optional exact original dylib; also check file patch/rollback')
    parser.add_argument('--config', type=Path, default=ROOT / 'config/login-pass-through.json')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    config = json.loads(args.config.read_text())
    checks = [run_fixture(config, False, 0)]
    checks.extend(run_fixture(config, True, seed) for seed in range(16))
    file_checks = None
    if args.input:
        raw = args.input.read_bytes()
        start, end = int(config['hook']['entry_rva'], 16), int(config['hook']['end_rva'], 16)
        _, segments, _ = patcher.macho(raw)
        assert patcher.bytes_at(raw, segments, start, end - start) == config['hook']['original_hex']
        patched = patcher.transform(raw, config)
        assert patcher.transform(patched, config, undo=True) == raw
        corrupt = bytearray(raw)
        corrupt[0] ^= 1
        try:
            patcher.transform(bytes(corrupt), config)
        except ValueError:
            rejected = True
        else:
            rejected = False
        assert rejected, 'Unknown build was not rejected'
        companion_config = json.loads((ROOT / 'config/target.json').read_text())
        protected = [(x['rva'], x['bytes']) for x in companion_config['checks']]
        protected.extend((x['replacement'], x['fingerprint']) for x in companion_config['hooks'])
        for rva, expected in protected:
            assert patcher.bytes_at(patched, segments, rva) == expected, f'Companion fingerprint changed: {rva:#x}'
        file_checks = {'patch_and_byte_exact_rollback': True, 'unknown_build_rejected': True,
                       'companion_fingerprints_preserved': len(protected)}
    result = {'patch': config['name'], 'source_sha256': config['input_sha256'],
              'patched_sha256': config['output_sha256'],
              'unicorn_version': uc.__version__, 'authority': 'controlled ARM64 wrapper emulation',
              'fixture_cases_passed': len(checks), 'cases': checks, 'file_checks': file_checks,
              'limitations': ['Continuation pointer is synthetic, not measured from the device.',
                              'x17 intentionally holds the original continuation target at the branch.',
                              'Removed callback behavior is not modeled.',
                              'Successful Snapchat login and device execution remain unverified.'],
              'target_execution_verified': False}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps({k: result[k] for k in ('fixture_cases_passed', 'file_checks', 'target_execution_verified')}))


if __name__ == '__main__':
    main()
