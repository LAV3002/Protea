"""Run an RV64 Sv39 guest on Protea or the gem5 reference MMU."""

import argparse
from pathlib import Path

import m5
from m5 import objects


def interrupt_walk(system, args):
    # Stop within 5 ns of issuing the first instruction PTE read. The test
    # uses 30 ns RAM, so this response cannot have arrived yet.
    reads = system.cpu.mmu.itb.walker.getCCObject().resolveStat("pteReads")
    for _ in range(10000):
        event = m5.simulate(5000)
        if event.getCause() != "simulate() limit reached":
            raise RuntimeError(f"CPU stopped before the first walk: {event.getCause()}")
        if reads.value:
            break
    if reads.value != 1:
        raise RuntimeError("Missed the first in-flight instruction walk")
    if args.checkpoint:
        m5.checkpoint(args.checkpoint)
    else:
        system.cpu.flushTLBs()


def run(args):
    ram = objects.AddrRange(0x80000000, size="32MiB")
    system = objects.System(mem_mode=args.mode, mem_ranges=[ram])
    system.clk_domain = objects.SrcClockDomain(
        clock="1GHz", voltage_domain=objects.VoltageDomain()
    )
    system.bus = objects.L2XBar() if args.cache else objects.SystemXBar()
    system.system_port = system.bus.cpu_side_ports
    system.memory = objects.SimpleMemory(
        range=ram, latency=args.memory_latency, bandwidth=args.bandwidth
    )
    if args.cache:
        # Keep CPU stores and walker reads coherent through one shared cache.
        system.cache = objects.Cache(
            size="16KiB", assoc=4, tag_latency=2, data_latency=2,
            response_latency=1, mshrs=8, tgts_per_mshr=8
        )
        system.cache.cpu_side = system.bus.mem_side_ports
        system.membus = objects.SystemXBar()
        system.cache.mem_side = system.membus.cpu_side_ports
        system.memory.port = system.membus.mem_side_ports
    else:
        system.memory.port = system.bus.mem_side_ports

    system.workload = objects.RiscvBareMetal(bootloader=args.guest)
    cpu = (objects.RiscvTimingSimpleCPU if args.mode == "timing"
           else objects.RiscvAtomicSimpleCPU)
    system.cpu = cpu()
    system.cpu.mmu = getattr(objects, args.mmu)()
    mmu = system.cpu.mmu
    mmu.itb.size = 8
    mmu.dtb.size = args.dtb_size
    if args.split:
        mmu.pma_checker.misaligned = [ram]
    if args.mmu == "ProteaMmu":
        mmu.itb.hit_latency = args.itb_hit
        mmu.dtb.hit_latency = args.dtb_hit
        mmu.itb.walk_latency = args.itb_walk
        mmu.dtb.walk_latency = args.dtb_walk
    system.cpu.createThreads()
    system.cpu.createInterruptController()
    if args.pte_delay:
        # Delay only the walker paths. CPU instruction/data traffic bypasses
        # these links, so the extra time is predictable from the packet count.
        system.cpu.icache_port = system.bus.cpu_side_ports
        system.cpu.dcache_port = system.bus.cpu_side_ports
        system.links = [
            objects.SimpleMemDelay(read_resp=args.pte_delay, write_resp=args.pte_delay)
            for _ in range(2)
        ]
        for tlb, link in zip((mmu.itb, mmu.dtb), system.links):
            tlb.walker.port = link.cpu_side_port
            link.mem_side_port = system.bus.cpu_side_ports
    else:
        system.cpu.connectBus(system.bus)
    root = objects.Root(full_system=True, system=system)
    m5.instantiate(args.restore)
    probe = Path(m5.options.outdir) / "functional.bin"
    probe.unlink(missing_ok=True)
    if args.flush_during_walk or args.checkpoint:
        interrupt_walk(system, args)
    event = m5.simulate(100_000_000)
    if event.getCause() != "m5_exit instruction encountered" or event.getCode() != 0:
        raise RuntimeError(f"{args.mmu}: {event.getCause()} ({event.getCode()})")
    if probe.read_bytes() != (45).to_bytes(8, "little"):
        raise RuntimeError("Functional translation returned unexpected data")
    print(f"{args.mmu}: Sv39 guest passed")


if __name__ == "__m5_main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("guest", help="bare-metal MMU test ELF")
    parser.add_argument("--mode", choices=("atomic", "timing"), default="atomic")
    parser.add_argument("--mmu", default="ProteaMmu")
    parser.add_argument("--memory-latency", default="30ns")
    parser.add_argument("--bandwidth", default="12.8GiB/s")
    parser.add_argument("--pte-delay", help="extra latency on each walker response")
    parser.add_argument("--dtb-size", type=int, default=16)
    for port in ("itb", "dtb"):
        for stage in ("hit", "walk"):
            parser.add_argument(f"--{port}-{stage}", type=int, default=0)
    parser.add_argument("--cache", action="store_true")
    parser.add_argument("--split", action="store_true")
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--flush-during-walk", action="store_true")
    action.add_argument("--checkpoint")
    action.add_argument("--restore")
    run(parser.parse_args())
