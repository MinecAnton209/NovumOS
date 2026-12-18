#!/usr/bin/env python3
"""Line coverage for Zig test binaries using ptrace and DWARF line tables.

This toolchain does not ship llvm-cov/kcov/gdb, so the script does the work
itself:

  1. finds a Zig test binary in .zig-cache (or takes one as an argument),
  2. parses executable lines and their addresses from the DWARF line table
     (readelf --debug-dump=decodedline),
  3. installs one-shot breakpoints on those addresses with ptrace and runs
     the binary; the first time a line executes, its breakpoint is removed,
  4. reports hit/total lines per source file.

Usage:
  scripts/coverage.py                          # newest test binary, whole repo
  scripts/coverage.py --file fat/dir.zig        # only matching files
  scripts/coverage.py --show-uncovered          # list missed line ranges
  scripts/coverage.py bin1 bin2 --json          # union of several suites

Build a suite first (for example `zig build test-fat` and
`zig build test-fat-internal`) so fresh test binaries exist in .zig-cache.
"""

import argparse
import ctypes
import glob
import json
import os
import re
import signal
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

PTRACE_TRACEME = 0
PTRACE_PEEKDATA = 2
PTRACE_POKEDATA = 5
PTRACE_CONT = 7
PTRACE_GETREGSET = 0x4204
PTRACE_SETREGSET = 0x4205
NT_PRSTATUS = 1
BRK = 0xD4200000  # aarch64 BRK #0

libc = ctypes.CDLL(None, use_errno=True)
libc.ptrace.restype = ctypes.c_long


def ptrace(req, pid, addr=0, data=0):
    res = libc.ptrace(ctypes.c_uint(req), ctypes.c_int(pid), ctypes.c_ulong(addr), ctypes.c_ulong(data))
    if res == -1:
        err = ctypes.get_errno()
        if err:
            raise OSError(err, os.strerror(err))
    return res


class UserPtRegs(ctypes.Structure):
    _fields_ = [
        ("regs", ctypes.c_uint64 * 31),
        ("sp", ctypes.c_uint64),
        ("pc", ctypes.c_uint64),
        ("pstate", ctypes.c_uint64),
    ]


class Iovec(ctypes.Structure):
    _fields_ = [("base", ctypes.c_void_p), ("len", ctypes.c_size_t)]


def get_regs(pid):
    regs = UserPtRegs()
    iov = Iovec(ctypes.cast(ctypes.pointer(regs), ctypes.c_void_p), ctypes.sizeof(regs))
    ptrace(PTRACE_GETREGSET, pid, NT_PRSTATUS, ctypes.addressof(iov))
    return regs


def set_pc(pid, pc):
    regs = get_regs(pid)
    regs.pc = pc
    iov = Iovec(ctypes.cast(ctypes.pointer(regs), ctypes.c_void_p), ctypes.sizeof(regs))
    ptrace(PTRACE_SETREGSET, pid, NT_PRSTATUS, ctypes.addressof(iov))


def read_word(pid, addr):
    ctypes.set_errno(0)
    word = ptrace(PTRACE_PEEKDATA, pid, addr)
    err = ctypes.get_errno()
    if word == -1 and err:
        raise OSError(err, os.strerror(err))
    return word & 0xFFFFFFFFFFFFFFFF


def write_word(pid, addr, word):
    ptrace(PTRACE_POKEDATA, pid, addr, word & 0xFFFFFFFFFFFFFFFF)


def find_test_binary():
    candidates = [p for p in glob.glob(os.path.join(ROOT, ".zig-cache", "o", "*", "test")) if os.access(p, os.X_OK)]
    if not candidates:
        return None
    return max(candidates, key=os.path.getmtime)


def elf_type(binary):
    out = subprocess.check_output(["readelf", "-h", binary], text=True, errors="replace")
    for line in out.splitlines():
        if line.strip().startswith("Type:"):
            return line.split("Type:")[1].strip()
    return ""


def load_base(pid, binary):
    """Runtime base of a PIE executable, 0 when it is a fixed ET_EXEC."""
    try:
        with open(f"/proc/{pid}/maps", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                parts = line.split()
                if len(parts) < 6 or parts[5] != binary:
                    continue
                if parts[2] == "00000000":
                    return int(parts[0].split("-")[0], 16)
    except OSError:
        pass
    return 0


LINE_ROW = re.compile(r"^\s*(\S+)\s+(\d+)\s+(0x[0-9a-fA-F]+)")


def parse_line_table(binary):
    """Return {absolute path: {line: set(addresses)}} for files in this repo."""
    out = subprocess.check_output(["readelf", "--debug-dump=decodedline", binary], text=True, errors="replace")
    files = {}
    current = None
    for raw in out.splitlines():
        if raw.startswith("Contents of") or raw.startswith("File name"):
            continue
        if raw.endswith(":") and not raw.startswith(" "):
            path = raw[:-1]
            if not os.path.isabs(path):
                path = os.path.join(ROOT, path)
            path = os.path.normpath(path)
            current = path if path.startswith(ROOT + os.sep) and os.path.exists(path) else None
            continue
        if current is None:
            continue
        m = LINE_ROW.match(raw)
        if not m:
            continue
        line = int(m.group(2))
        if line == 0:  # end-of-sequence marker
            continue
        addr = int(m.group(3), 16)
        files.setdefault(current, {}).setdefault(line, set()).add(addr)
    return files


def trace(binary, addresses):
    """Run `binary` once, removing each breakpoint after its first hit."""
    base = 0
    pie = elf_type(binary) == "DYN"
    pid = os.fork()
    if pid == 0:
        try:
            os.chdir(ROOT)
            devnull = os.open(os.devnull, os.O_RDWR)
            os.dup2(devnull, 0)
            ptrace(PTRACE_TRACEME, 0)
            os.execv(binary, [binary])
        finally:
            os._exit(127)

    _, status = os.waitpid(pid, 0)
    if not os.WIFSTOPPED(status):
        raise RuntimeError("child did not stop after exec")

    if pie:
        base = load_base(pid, binary)
    targets = {addr + base for addr in addresses}

    # Group breakpoints by the 8-byte word ptrace reads/writes.
    words = {}  # base address -> [original, patched]
    for addr in targets:
        word_addr = addr & ~7
        if word_addr not in words:
            orig = read_word(pid, word_addr)
            words[word_addr] = [orig, orig]
        shift = (addr - word_addr) * 8
        words[word_addr][1] = (words[word_addr][1] & ~(0xFFFFFFFF << shift)) | (BRK << shift)
    for word_addr, pair in words.items():
        write_word(pid, word_addr, pair[1])

    hits = set()
    pending_signal = 0
    while True:
        ptrace(PTRACE_CONT, pid, 0, pending_signal)
        pending_signal = 0
        _, status = os.waitpid(pid, 0)
        if os.WIFEXITED(status) or os.WIFSIGNALED(status):
            break
        sig = os.WSTOPSIG(status)
        if sig == signal.SIGTRAP:
            pc = get_regs(pid).pc
            addr = pc if pc in targets else (pc - 4 if pc - 4 in targets else None)
            if addr is not None:
                hits.add(addr - base)
                word_addr = addr & ~7
                orig, patched = words[word_addr]
                shift = (addr - word_addr) * 8
                patched = (patched & ~(0xFFFFFFFF << shift)) | (((orig >> shift) & 0xFFFFFFFF) << shift)
                words[word_addr] = [orig, patched]
                write_word(pid, word_addr, patched)
                set_pc(pid, addr)
                continue
        elif sig in (signal.SIGCHLD, signal.SIGCONT, signal.SIGWINCH):
            continue
        pending_signal = sig

    return hits


def compress_lines(lines):
    ranges = []
    for line in lines:
        if ranges and line == ranges[-1][1] + 1:
            ranges[-1] = (ranges[-1][0], line)
        else:
            ranges.append((line, line))
    return ", ".join(str(a) if a == b else f"{a}-{b}" for a, b in ranges)


def run_binary(binary, quiet):
    """Trace one binary; return {path: {line: hit}} or None without sources."""
    files = parse_line_table(binary)
    if not files:
        return None

    addresses = set()
    for lines in files.values():
        for addrs in lines.values():
            addresses |= addrs

    if quiet:
        devnull = os.open(os.devnull, os.O_WRONLY)
        saved = os.dup(1), os.dup(2)
        os.dup2(devnull, 1)
        os.dup2(devnull, 2)
    try:
        hits = trace(binary, addresses)
    finally:
        if quiet:
            os.dup2(saved[0], 1)
            os.dup2(saved[1], 2)

    return {path: {line: bool(addrs & hits) for line, addrs in lines.items()} for path, lines in files.items()}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("binaries", nargs="*", help="test binaries to union (default: newest in .zig-cache)")
    parser.add_argument("--file", action="append", default=[], metavar="SUBSTR", help="only report files whose path contains SUBSTR (repeatable)")
    parser.add_argument("--show-uncovered", action="store_true", help="list missed line ranges per file")
    parser.add_argument("--json", action="store_true", help="emit JSON instead of a table")
    parser.add_argument("--quiet", action="store_true", help="discard the test runners' output")
    args = parser.parse_args()

    if args.binaries:
        binaries = [os.path.abspath(p) for p in args.binaries]
    else:
        found = find_test_binary()
        binaries = [found] if found else []
    if not binaries or not all(os.path.exists(b) for b in binaries):
        sys.exit("coverage: no test binary found; run a test step first (e.g. zig build test-fat)")

    combined = {}
    for binary in binaries:
        result = run_binary(binary, args.quiet)
        if result is None:
            sys.stderr.write(f"coverage: no repo sources in {binary}\n")
            continue
        for path, lines in result.items():
            dest = combined.setdefault(path, {})
            for line, hit in lines.items():
                dest[line] = dest.get(line, False) or hit

    rows = []
    for path, lines in combined.items():
        rel = os.path.relpath(path, ROOT)
        if args.file and not any(f in rel for f in args.file):
            continue
        total = len(lines)
        hit = sum(1 for h in lines.values() if h)
        missed = sorted(line for line, h in lines.items() if not h)
        rows.append((rel, hit, total, missed))
    rows.sort(key=lambda row: (row[1] / row[2] if row[2] else 1.0, row[0]))

    if args.json:
        print(json.dumps({
            "binaries": binaries,
            "files": {rel: {"hit": hit, "total": total, "uncovered": missed} for rel, hit, total, missed in rows},
        }, indent=2))
        return

    if not rows:
        sys.exit("coverage: no files matched the filters")

    if len(binaries) == 1:
        print(f"coverage of {os.path.relpath(binaries[0], ROOT)}")
    else:
        print(f"coverage of {len(binaries)} test binaries (union)")
    print(f"{'file':<52} {'cover':>7}  {'lines':>11}")
    print("-" * 74)
    total_hit = total_all = 0
    for rel, hit, total, missed in rows:
        total_hit += hit
        total_all += total
        pct = (100.0 * hit / total) if total else 100.0
        print(f"{rel:<52} {pct:6.1f}%  {hit:>5}/{total:<5}")
        if args.show_uncovered and missed:
            print(f"    uncovered: {compress_lines(missed)}")
    print("-" * 74)
    pct = (100.0 * total_hit / total_all) if total_all else 100.0
    print(f"{'TOTAL':<52} {pct:6.1f}%  {total_hit:>5}/{total_all:<5}")


if __name__ == "__main__":
    main()
