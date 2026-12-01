#!/usr/bin/env python3
"""Check the scripting-addition Dock signatures against a Dock binary, without loading anything.

Compiles a tiny harness against src/osax/arm64_payload.m to get the exact offsets and patterns the
payload would use for a macOS version, then replays the payload's hex_find_seq() on every arm64e
slice of the Dock binary (27.0.1+ ships two: arm64e and arm64e.x1).

    python3 scripts/check-sa-signatures.py                    # this Mac's macOS + Dock
    python3 scripts/check-sa-signatures.py --os 27.2 --dock /path/to/Dock

For each target it prints the hit the payload would take, every match in __text (more than one
means the scan start decides which one wins), and for functions whether the hit is a prologue.
Exit status is 1 when any target has no hit.
"""
import argparse
import os
import platform
import struct
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DOCK = "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"
WINDOW = 0x1286A0  # hex_find_seq() gives up this many bytes past the scan start

TARGETS = [
    # (name, offset getter, pattern getter, is_function)
    ("dock_spaces", "get_dock_spaces_offset", "get_dock_spaces_pattern", False),
    ("dppm", "get_dppm_offset", "get_dppm_pattern", False),
    ("add_space", "get_add_space_offset", "get_add_space_pattern", True),
    ("remove_space", "get_remove_space_offset", "get_remove_space_pattern", True),
    ("move_space", "get_move_space_offset", "get_move_space_pattern", True),
    ("set_front_window", "get_set_front_window_offset", "get_set_front_window_pattern", True),
    ("animation_time", "get_fix_animation_offset", "get_fix_animation_pattern", False),
]
PROLOGUES = {bytes.fromhex("7F2303D5"): "pacibsp", bytes.fromhex("FEA7C1DA"): "pacibsppc"}
SUBTYPES = {2: "arm64e", 12: "arm64e.x1"}


def signatures(major, minor):
    """Offsets and patterns exactly as arm64_payload.m returns them for this macOS version."""
    prints = "\n".join(
        f'    printf("%llu|%s\\n", {off}(v), {pat}(v) ?: "");' for _, off, pat, _ in TARGETS
    )
    source = (
        "#include <Foundation/Foundation.h>\n"
        f'#include "{REPO}/src/osax/arm64_payload.m"\n'
        "int main(void) {\n"
        f"    NSOperatingSystemVersion v = {{ {major}, {minor}, 0 }};\n"
        f"{prints}\n"
        "}\n"
    )
    with tempfile.TemporaryDirectory() as tmp:
        src, exe = os.path.join(tmp, "sigs.m"), os.path.join(tmp, "sigs")
        with open(src, "w") as f:
            f.write(source)
        subprocess.run(["xcrun", "clang", "-arch", "arm64", src, "-framework", "Foundation", "-o", exe],
                       check=True, capture_output=True)
        lines = subprocess.run([exe], check=True, capture_output=True, text=True).stdout.splitlines()
    result = {}
    for (name, _, _, is_func), line in zip(TARGETS, lines):
        offset, pattern = line.split("|", 1)
        result[name] = (int(offset), pattern, is_func)
    return result


def parse_pattern(pattern):
    # payload.m treats a byte as a wildcard when its first character is '?' (so "?8" is a wildcard)
    return [None if tok[0] == "?" else int(tok, 16) for tok in pattern.split()]


def find_all(buf, pat, lo, hi):
    anchor = next(i for i, b in enumerate(pat) if b is not None)
    hits, i = [], lo
    while i < hi:
        j = buf.find(bytes([pat[anchor]]), i + anchor, hi + anchor)
        if j < 0:
            break
        start = j - anchor
        if start >= lo and start + len(pat) <= len(buf) and all(
            b is None or buf[start + k] == b for k, b in enumerate(pat)
        ):
            hits.append(start)
        i = start + 1
    return hits


def decode_adrp_add(buf, addr):
    """Same arithmetic as decode_adrp_add() in payload.m: the global an adrp+add pair points at."""
    adrp, add = struct.unpack_from("<II", buf, addr)
    page = struct.unpack("<i", struct.pack("<I", ((((adrp & 0xFFFFE0) >> 3) | ((adrp & 0x60000000) >> 29)) << 12) & 0xFFFFFFFF))[0]
    imm12 = (add & 0x3FFC00) >> 10
    if add & 0xC00000:
        imm12 <<= 12
    return (addr & ~0xFFF) + page + imm12


def slices(path):
    data = open(path, "rb").read()
    if struct.unpack_from(">I", data, 0)[0] != 0xCAFEBABE:
        sys.exit("expected a fat (universal) Dock binary")
    for i in range(struct.unpack_from(">I", data, 4)[0]):
        cputype, subtype, offset, size, _ = struct.unpack_from(">iIIII", data, 8 + i * 20)
        if cputype == 0x0100000C:  # CPU_TYPE_ARM64
            yield SUBTYPES.get(subtype & 0xFFFFFF, f"arm64 subtype {subtype & 0xFFFFFF}"), data[offset:offset + size]


def text_section(buf):
    p = 32
    for _ in range(struct.unpack_from("<I", buf, 16)[0]):
        cmd, size = struct.unpack_from("<II", buf, p)
        if cmd == 0x19 and buf[p + 8:p + 24].rstrip(b"\0") == b"__TEXT":
            for s in range(struct.unpack_from("<I", buf, p + 64)[0]):
                q = p + 72 + s * 80
                if buf[q:q + 16].rstrip(b"\0") == b"__text":
                    _, sect_size, sect_off = struct.unpack_from("<QQI", buf, q + 32)
                    return sect_off, sect_off + sect_size
        p += size
    sys.exit("no __TEXT,__text section")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--os", default=platform.mac_ver()[0], help="macOS version, e.g. 27.2 (default: this Mac)")
    parser.add_argument("--dock", default=DOCK, help=f"Dock binary (default: {DOCK})")
    args = parser.parse_args()

    major, minor = (int(x) for x in (args.os.split(".") + ["0"])[:2])
    sigs = signatures(major, minor)
    missing = []

    print(f"macOS {major}.{minor} signatures from src/osax/arm64_payload.m against {args.dock}")
    for slice_name, buf in slices(args.dock):
        text_lo, text_hi = text_section(buf)
        print(f"\n{slice_name}")
        for name, (offset, pattern, is_func) in sigs.items():
            if not pattern:
                print(f"  {name:17} no pattern for this macOS version")
                missing.append((slice_name, name))
                continue
            pat = parse_pattern(pattern)
            window = find_all(buf, pat, offset, min(offset + WINDOW + 1, len(buf)))
            in_text = [h for h in find_all(buf, pat, text_lo, text_hi)]
            hit = window[0] if window else None
            note = ""
            if hit is None:
                missing.append((slice_name, name))
                note = "  <-- NO HIT" + (" (matches exist outside the scan window: move the offset)" if in_text else "")
            elif is_func:
                prologue = buf[hit + 4:hit + 8] if name == "set_front_window" else buf[hit:hit + 4]
                note = f"  {PROLOGUES.get(prologue, 'NOT A PROLOGUE: ' + prologue.hex())}"
            elif name in ("dock_spaces", "dppm"):
                note = f"  -> global 0x{decode_adrp_add(buf, hit):x}"
            hit_text = f"0x{hit:x}" if hit is not None else "-"
            print(f"  {name:17} start 0x{offset:06x}  hit {hit_text:>9}  in __text: {', '.join(hex(h) for h in in_text) or 'none'}{note}")

    if missing:
        print(f"\n{len(missing)} target(s) without a hit: {', '.join(f'{n} ({s})' for s, n in missing)}")
        sys.exit(1)
    print("\nevery target resolves on every slice")


if __name__ == "__main__":
    main()
