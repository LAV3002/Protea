"""Regression matrix for the 1 GHz, single-hart RV64 gem5 MMU fixture."""

import csv
from pathlib import Path
import subprocess
import sys
import tempfile


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def stats(path):
    result = {}
    for line in path.read_text().splitlines():
        fields = line.partition("#")[0].split()
        if len(fields) == 2 and fields[1].isdigit():
            result[fields[0]] = int(fields[1])
    return result


class Suite:
    def __init__(self, build):
        self.build = build
        self.gem5 = build / "_deps/gem5-src/build/RISCV/gem5.opt"
        self.rows = []

    def run(self, name, *options, guest="mmu", mode="timing", mmu="ProteaMmu"):
        out = self.build / f"mmu-{name}"
        out.mkdir(exist_ok=True)
        log = out / "run.log"
        cmd = [
            self.gem5, "--listener-mode=off", "-d", out,
            Path(__file__).with_name("gem5_mmu.py"), self.build / f"{guest}.elf",
            "--mode", mode, "--mmu", mmu, *options,
        ]
        with log.open("w") as stream:
            proc = subprocess.run(cmd, stdout=stream, stderr=subprocess.STDOUT, timeout=60)
        check(proc.returncode == 0 and "Sv39 guest passed" in log.read_text(),
              f"{name} failed, see {log}")
        config = (out / "config.ini").read_text().splitlines()
        check(f"mem_mode={mode}" in config, f"{name} wrong memory mode")
        if mmu == "ProteaMmu":
            for obj in ("ProteaMmuTLB", "ProteaRiscvWalker"):
                check(config.count(f"type={obj}") == 2, f"{name} missing {obj}")
        data = stats(out / "stats.txt")
        ticks = data["simTicks"]
        check(ticks % 1000 == 0, f"{name} expected whole cycles at 1 GHz")
        row = dict(case=name, guest=guest, mode=mode, mmu=mmu,
                   cycles=ticks // 1000, instructions=data["simInsts"])
        for port in ("itb", "dtb"):
            prefix = f"system.cpu.mmu.{port}."
            for field in ("hits", "misses"):
                row[f"{port}_{field}"] = data[prefix + field]
            for field in ("pteReads", "pteUpdates", "portRetries"):
                row[f"{port}_{field}"] = (
                    data[prefix + "walker." + field] if mmu == "ProteaMmu" else None
                )
        # Include actual memory traffic for both implementations. The
        # reference walker has no Protea-specific packet counters.
        for port in ("itb", "dtb"):
            row[f"{port}_ram_reads"] = data.get(f"system.memory.numReads::cpu.mmu.{port}.walker", 0)
        row["options"] = " ".join("<checkpoint>" if isinstance(opt, Path) else opt for opt in options)
        self.rows.append(row)
        print(f"{name:23} {row['cycles']:7} cycles   "
              f"DTB {row['dtb_hits']:3} hits {row['dtb_misses']:3} misses", flush=True)
        return row

    def save(self):
        path = self.build / "mmu-results.csv"
        with path.open("w", newline="") as stream:
            writer = csv.DictWriter(stream, fieldnames=self.rows[0])
            writer.writeheader()
            writer.writerows(self.rows)
        print(f"PASS: {len(self.rows)} gem5 runs. Results in {path}")


def same(a, b, *fields):
    for field in ("instructions", *fields):
        check(a[field] == b[field],
              f"{a['case']} vs {b['case']}: {field} {a[field]} != {b[field]}")


def delta(base, measured, expected):
    same(base, measured)
    actual = measured["cycles"] - base["cycles"]
    check(actual == expected,
          f"{measured['case']} vs {base['case']}: {actual} extra cycles, expected {expected}")


def walk_steps(row, port):
    # The fault guest attempts one PMP-denied DTB read. That step pays the
    # internal delay before permission checks, without sending a packet.
    denied = int(port == "dtb" and row["guest"] != "mmu-working")
    return row[f"{port}_pteReads"] + row[f"{port}_pteUpdates"] + denied


def main(build):
    suite = Suite(build)
    run = suite.run
    counters = ("itb_hits", "itb_misses", "dtb_hits", "dtb_misses")
    traffic = ("itb_pteReads", "dtb_pteReads", "dtb_pteUpdates")
    atomic = run("ad", mode="atomic")
    base = run("timing")
    check(all(atomic[k] == 0 for k in traffic), "Atomic issued timing traffic")
    check(tuple(base[k] for k in traffic) == (4, 20, 2), "unexpected Sv39 walk traffic")
    same(atomic, base, "dtb_hits", "dtb_misses", "itb_misses")

    for mode, suffix in (("atomic", ""), ("timing", "-timing")):
        ours = run("protea" + suffix, mode=mode, guest="mmu-common")
        ref = run("reference" + suffix, mode=mode, guest="mmu-common", mmu="RiscvMMU")
        same(ours, ref, *counters)
        check(ours["dtb_pteUpdates"] == 0, "unexpected update of preset A/D bits")
        if mode == "timing":
            # The pinned reference checks PMP after fetching the denied PTE.
            check(ref["dtb_ram_reads"] == ours["dtb_ram_reads"] + 1,
                  "unexpected traffic on PMP-denied walk")
            delta(ours, ref, 40)  # 30 ns SimpleMemory + 10 ns interconnect

    # The zero-latency ITB can issue one extra fetch after m5_exit. Count
    # completed hits from the delayed run to exclude this next fetch.
    for cycles in (1, 3, 10):
        for port in ("itb", "dtb"):
            hit = run(f"{port}-hit-{cycles}", f"--{port}-hit", str(cycles))
            same(base, hit, *traffic)
            check(hit[f"{port}_hits"] > 0, "hit test did not hit")
            delta(base, hit, cycles * hit[f"{port}_hits"])
            walk = run(f"{port}-walk-{cycles}", f"--{port}-walk", str(cycles))
            same(base, walk, *counters, *traffic)
            delta(base, walk, cycles * walk_steps(base, port))

    # Keep SimpleMemDelay in the baseline so its own transport overhead cancels.
    links = run("pte-0ns", "--pte-delay", "0ns")
    packets = sum(base[f"{port}_{op}"] for port in ("itb", "dtb")
                  for op in ("pteReads", "pteUpdates"))
    for ns in (10, 50, 100):
        delayed = run(f"pte-{ns}ns", "--pte-delay", f"{ns}ns")
        same(base, delayed, *traffic)
        delta(links, delayed, packets * ns)
    mixed = run("combined", "--pte-delay", "10ns", "--itb-hit", "2", "--dtb-hit", "5",
                "--itb-walk", "3", "--dtb-walk", "6")
    delta(links, mixed, 10 * packets + 2 * mixed["itb_hits"] + 5 * mixed["dtb_hits"]
          + 3 * walk_steps(base, "itb") + 6 * walk_steps(base, "dtb"))

    memory = stats(build / "mmu-timing/stats.txt")
    # TimingSimpleCPU executes serially. The last fetch is still outstanding
    # at m5_exit, so count responses rather than all issued memory requests.
    completed = sum(memory[f"system.bus.transDist::{cmd}Resp"] for cmd in ("Read", "Write", "Swap"))
    for ns in (10, 50, 100):
        ram = run(f"ram-{ns}ns", "--memory-latency", f"{ns}ns")
        same(base, ram, *traffic)
        delta(base, ram, completed * (ns - 30))

    busy = run("retry", "--bandwidth", "64MiB/s")
    same(base, busy, *counters, *traffic)
    check(busy["cycles"] > base["cycles"], "no backpressure delay")
    for port in ("itb", "dtb"):
        check(busy[f"{port}_portRetries"] > 0, f"no retry on {port}")
    cached = run("cache", "--cache")
    same(base, cached, *traffic)
    cache_stats = stats(build / "mmu-cache/stats.txt")
    for port in ("itb", "dtb"):
        check(cache_stats[f"system.cache.demandHits::cpu.mmu.{port}.walker"] > 0,
              f"{port} never hit in shared cache")
    check(cached["cycles"] < base["cycles"], "cache did not reduce runtime")

    split = run("split", "--split", guest="mmu-split")
    split_delay = run("split-delayed", "--split", "--dtb-hit", "3", "--dtb-walk", "2",
                      guest="mmu-split")
    same(split, split_delay, *counters, *traffic)
    check(split["dtb_pteReads"] == base["dtb_pteReads"] + 7, "unexpected split walks")
    delta(split, split_delay, 3 * split["dtb_hits"] + 2 * walk_steps(split, "dtb"))

    # Three aliases, traversing three, two and one PTE respectively.
    for size, hits, misses, reads in ((2, 0, 96, 192), (3, 93, 3, 6)):
        args = ("--dtb-size", str(size))
        row = run(f"working-{size}", *args, guest="mmu-working")
        check((row["dtb_hits"], row["dtb_misses"], row["dtb_pteReads"]) ==
              (hits, misses, reads), f"unexpected replacement behavior for size {size}")
        delay = run(f"working-{size}-delayed", *args, "--dtb-hit", "4", "--dtb-walk", "7",
                    guest="mmu-working")
        same(row, delay, *counters, *traffic)
        delta(row, delay, 4 * hits + 7 * reads)
        ref = run(f"working-{size}-ref", *args, guest="mmu-working", mmu="RiscvMMU")
        same(row, ref, *counters, "cycles")

    flushed = run("flush", "--flush-during-walk")
    same(base, flushed, *counters)
    check(flushed["itb_pteReads"] == base["itb_pteReads"] + 1,
          "invalidation failed to restart the walk")
    with tempfile.TemporaryDirectory(dir=build) as checkpoint:
        saved = run("checkpoint", "--checkpoint", Path(checkpoint))
        restored = run("restore", "--restore", Path(checkpoint))
        same(base, saved, *traffic)
        check(0 < restored["instructions"] < base["instructions"], "restore did not resume")
        check(restored["itb_pteReads"] > 0, "restored ITB should start cold")
    suite.save()


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
