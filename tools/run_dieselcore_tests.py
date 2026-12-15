#!/usr/bin/env python3
"""Builds and runs the DieselCore C++ test suite (Squirrel 2.2.4 + DieselCore + tests).

Works with g++ (MinGW-w64 on Windows, GCC on Linux) and clang++ (macOS / Codemagic).
Squirrel is compiled WITHOUT _SQ64 everywhere so 32-bit bytecode loads on 64-bit hosts.

Usage::

    python tools/run_dieselcore_tests.py                 # build + run every test
    python tools/run_dieselcore_tests.py --filter serial # only tests whose name contains "serial"
    python tools/run_dieselcore_tests.py --sqcompile in.nut out.nut --source-name main.nut
        # compiles a .nut file into a SCRP-wrapped 32-bit bytecode file (fixtures)

Environment: CXX / CC pick the compilers; DIESEL_TEST_PAK points at a SQPAK01 built by
tools/pack_diesel_assets.py to also run the end-to-end fixture test.
"""

from __future__ import annotations

import argparse
import concurrent.futures as futures
import os
import shutil
import subprocess
import sys
from typing import List, Optional, Sequence

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
CORE = os.path.join(REPO, "Sources", "DieselCore")
SQUIRREL = os.path.join(CORE, "ThirdParty", "squirrel")
TESTS = os.path.join(REPO, "Tests", "DieselCoreTests")

INCLUDES = [CORE, os.path.join(SQUIRREL, "include"), os.path.join(SQUIRREL, "squirrel")]
CXXFLAGS = ["-std=c++17", "-O1", "-g", "-Wall", "-Wno-unused-parameter", "-Wno-deprecated-copy",
            "-Wno-class-memaccess", "-Wno-unknown-warning-option", "-Wno-misleading-indentation",
            "-Wno-dangling-else", "-Wno-parentheses", "-Wno-unused-variable", "-Wno-maybe-uninitialized",
            "-Wno-write-strings", "-Wno-unused-but-set-variable", "-Wno-unused-value", "-Wno-format"]
CFLAGS = ["-std=c99", "-O1", "-g", "-w"]


def pick_compilers(cxx_override: Optional[str]) -> tuple:
    cxx = cxx_override or os.environ.get("CXX")
    if not cxx:
        for name in ("g++", "clang++", "c++"):
            if shutil.which(name):
                cxx = name
                break
    if not cxx or not shutil.which(cxx):
        raise SystemExit("No C++ compiler found (set CXX)")
    cc = os.environ.get("CC")
    if not cc:
        base = os.path.basename(cxx)
        guess = base.replace("clang++", "clang").replace("g++", "gcc").replace("c++", "cc")
        cc = os.path.join(os.path.dirname(cxx), guess) if os.path.dirname(cxx) else guess
    return cxx, cc


def sources() -> List[str]:
    out: List[str] = []
    for folder in (CORE, os.path.join(SQUIRREL, "squirrel"), os.path.join(SQUIRREL, "sqstdlib")):
        for name in sorted(os.listdir(folder)):
            if name.endswith(".cpp"):
                out.append(os.path.join(folder, name))
    out.append(os.path.join(CORE, "DieselVorbis.c"))
    return out


def newest_header() -> float:
    newest = 0.0
    for root, _dirs, files in os.walk(CORE):
        for name in files:
            if name.endswith(".h"):
                newest = max(newest, os.path.getmtime(os.path.join(root, name)))
    return newest


def compile_one(cxx: str, cc: str, src: str, obj: str, header_time: float) -> Optional[str]:
    if os.path.exists(obj) and os.path.getmtime(obj) >= max(os.path.getmtime(src), header_time):
        return None
    is_c = src.endswith(".c")
    cmd = [cc if is_c else cxx] + (CFLAGS if is_c else CXXFLAGS)
    cmd += ["-I" + p for p in INCLUDES] + ["-c", src, "-o", obj]
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if proc.returncode != 0:
        return f"{os.path.relpath(src, REPO)}\n{proc.stdout.decode('utf-8', 'replace')}"
    return None


def build(cxx: str, cc: str, build_dir: str, extra: Sequence[str], output: str) -> str:
    os.makedirs(build_dir, exist_ok=True)
    header_time = newest_header()
    srcs = list(sources()) + list(extra)
    objs = []
    jobs = []
    with futures.ThreadPoolExecutor(max_workers=max(2, os.cpu_count() or 2)) as pool:
        for src in srcs:
            rel = os.path.relpath(src, REPO).replace(os.sep, "_").replace("/", "_")
            obj = os.path.join(build_dir, rel + ".o")
            objs.append(obj)
            jobs.append(pool.submit(compile_one, cxx, cc, src, obj, header_time))
        errors = [j.result() for j in jobs]
    errors = [e for e in errors if e]
    if errors:
        sys.stderr.write("\n".join(errors) + "\n")
        raise SystemExit("compilation failed")
    exe = os.path.join(build_dir, output + (".exe" if os.name == "nt" else ""))
    link = [cxx] + objs + ["-o", exe]
    if os.name == "nt":
        link += ["-static-libgcc", "-static-libstdc++"]
    proc = subprocess.run(link, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout.decode("utf-8", "replace"))
        raise SystemExit("link failed")
    return exe


def main(argv: Optional[Sequence[str]] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cxx", help="C++ compiler (default: $CXX, g++, clang++)")
    ap.add_argument("--build-dir", default=os.path.join(REPO, ".build", "dieselcore"))
    ap.add_argument("--filter", default="", help="run only tests whose name contains this text")
    ap.add_argument("--sqcompile", nargs=2, metavar=("SRC", "DST"), help="compile a .nut into SCRP bytecode")
    ap.add_argument("--source-name", default=None, help="source name stored in the bytecode (with --sqcompile)")
    args = ap.parse_args(argv)

    cxx, cc = pick_compilers(args.cxx)
    if args.sqcompile:
        exe = build(cxx, cc, args.build_dir, [os.path.join(TESTS, "tools", "sqcompile.cpp")], "sqcompile")
        src, dst = args.sqcompile
        cmd = [exe, src, dst]
        if args.source_name:
            cmd.append(args.source_name)
        return subprocess.call(cmd)

    test_sources = [os.path.join(TESTS, n) for n in sorted(os.listdir(TESTS)) if n.endswith(".cpp")]
    exe = build(cxx, cc, args.build_dir, test_sources, "dieselcore_tests")
    env = dict(os.environ)
    env.setdefault("DIESEL_REPO", REPO)
    cmd = [exe]
    if args.filter:
        cmd.append(args.filter)
    print(f"[dieselcore] compiler: {cxx} | binary: {os.path.relpath(exe, REPO)}", flush=True)
    return subprocess.call(cmd, env=env, cwd=REPO)


if __name__ == "__main__":
    sys.exit(main())
