#!/usr/bin/env python3
"""Time the offline demo build and pixel checks. No network calls or game changes.

    python tools/benchmark_assets.py
    python tools/benchmark_assets.py --copies 64

Use the same script, Pillow version and arguments on both revisions. Extra
copies model repeated sprites, so their timings depend on deduplication.
"""

import argparse
from pathlib import Path
import shutil
from statistics import median
import tempfile
from time import perf_counter

import pack_assets
import verify_pak


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--copies", type=int, default=0, help="additional identical copies of eyes.png")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    if args.rounds < 1 or args.jobs < 1 or args.copies < 0:
        parser.error("rounds and jobs must be positive and copies must be nonnegative")
    if not pack_assets.HAVE_PIL:
        parser.error("install Pillow to include pixel comparisons")

    fixture = Path(__file__).resolve().parents[1] / "fixtures/demo-game/resources/app"
    with tempfile.TemporaryDirectory() as tmp:
        app = Path(tmp) / "app"
        shutil.copytree(fixture, app)
        sprites = app / "data/fgimage/demo"
        for index in range(args.copies):
            shutil.copy(sprites / "eyes.png", sprites / f"eyes_{index:02d}.png")
        output = str(Path(tmp) / "test.pak")
        opts = pack_assets.BuildOptions(str(app), output, jobs=args.jobs, transcode=False, quiet=True)
        print(f"Demo + {args.copies} repeated sprites, {args.jobs} workers, {args.rounds} rounds")
        timings = []
        for _ in range(args.rounds):
            start = perf_counter()
            pack_assets.build(opts)
            packed = perf_counter()
            errors = verify_pak.verify(output, str(app), verbose=False)
            end = perf_counter()
            if errors:
                raise SystemExit("\n".join(errors))
            timings.append((packed - start, end - packed, end - start))
        for name, samples in zip(("Pack", "Verify", "Total"), zip(*timings)):
            print(f"{name} median {median(samples):.4f} s")


if __name__ == "__main__":
    main()
