"""Run the bare-metal UART guest on gem5 with a real serial terminal and PLIC."""

import argparse
from pathlib import Path
import socket
import time

import m5
from m5 import objects
from m5.util.fdthelper import Fdt, FdtNode, FdtState

SIMULATION_LIMIT = "simulate() limit reached"
LOOPBACK = "127.0.0.1"


class PlicTestPlatform(objects.HiFiveBase):
    """Use HiFive's DTB binding with only the devices the guest needs."""

    _cpu_count = 0
    annotateCpuDeviceNode = objects.HiFive.annotateCpuDeviceNode
    generateDeviceTree = objects.HiFive.generateDeviceTree


def simulate_with_test_byte(port):
    with socket.create_connection((LOOPBACK, port), timeout=5) as terminal:
        terminal.setblocking(False)
        output = bytearray()
        for _ in range(100):
            event = m5.simulate(1_000_000)
            if event.getCause() != SIMULATION_LIMIT:
                raise RuntimeError(
                    f"UART guest stopped before receiving input: {event.getCause()}"
                )
            try:
                chunk = terminal.recv(4096)
            except BlockingIOError:
                continue
            if not chunk:
                raise RuntimeError(
                    "The UART terminal closed before the guest's '>' marker"
                )
            output.extend(chunk)
            if b">" in output:
                terminal.setblocking(True)
                terminal.sendall(b"Z")
                return m5.simulate(100_000_000)

    raise RuntimeError("The UART terminal did not receive the guest's '>' marker")


def simulate_with_manual_input(port):
    print(f"UART terminal: {LOOPBACK}:{port}", flush=True)
    print(
        "Connect to the socket and send Z after the > marker (120 seconds)", flush=True
    )
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        event = m5.simulate(1_000_000)
        if event.getCause() != SIMULATION_LIMIT:
            return event
        time.sleep(0.01)

    raise RuntimeError("Timed out waiting for manual UART input")


def check_device_tree(system, filename, hart_config):
    state = FdtState(addr_cells=2, size_cells=2, cpu_cells=1)
    root = FdtNode("/")
    root.append(system.platform.generateDeviceTree(state))
    for cpu in system.cpu:
        root.append(cpu.generateDeviceTree(state))

    def named(node, name):
        return node[node.index(name)]

    soc = named(root, "soc")
    plic = named(soc, "plic@c000000")
    named(plic, "interrupt-controller")
    if (
        named(plic, "#address-cells").words != [0]
        or named(plic, "#interrupt-cells").words != [1]
        or not named(plic, "phandle").words[0]
        or named(plic, "compatible").strings != ["riscv,plic0"]
    ):
        raise RuntimeError("Incorrect PLIC interrupt controller binding")
    cpu_nodes = [
        entry for entry in named(root, "cpus") if entry.name.startswith("cpu@")
    ]
    if len(cpu_nodes) != len(system.cpu):
        raise RuntimeError("Device tree is missing CPU nodes")
    expected = []
    for cpu, modes in zip(cpu_nodes, hart_config.split(",")):
        handle = named(named(cpu, "interrupt-controller"), "phandle").words[0]
        for mode in modes:
            expected.extend((handle, {"M": 11, "S": 9}[mode]))
    extended = named(plic, "interrupts-extended").words
    if extended != expected:
        raise RuntimeError(f"Incorrect PLIC interrupts-extended: {extended}")
    if named(plic, "riscv,ndev").words != [10] or named(plic, "reg").words != [
        0,
        0x0C000000,
        0,
        0x04000000,
    ]:
        raise RuntimeError(
            "Incorrect PLIC source count or address range in device tree"
        )
    tree = Fdt()
    tree.add_rootnode(root)
    tree.writeDtbFile(filename)


def run(args):
    memory_range = objects.AddrRange(0x80000000, size="32MiB")
    system = objects.System(mem_mode="atomic", mem_ranges=[memory_range])
    system.clk_domain = objects.SrcClockDomain(
        clock="1GHz", voltage_domain=objects.VoltageDomain()
    )
    system.bus = objects.SystemXBar()
    system.system_port = system.bus.cpu_side_ports
    system.memory = objects.SimpleMemory(range=memory_range)
    system.memory.port = system.bus.mem_side_ports
    system.workload = objects.RiscvBareMetal(bootloader=args.guest)

    hart_count = len(args.hart_config.split(","))
    plic_args = dict(pio_addr=0x0C000000, n_src=11, hart_config=args.hart_config)
    if args.output_latency is not None:
        plic_args["output_latency"] = args.output_latency
    system.platform = PlicTestPlatform(
        clint=objects.Clint(pio_addr=0x02000000, num_threads=hart_count),
        plic=getattr(objects, args.plic)(**plic_args),
        uart_int_id=10,
    )
    if args.checkpoint or args.restore:
        system.terminal = objects.SerialNullDevice()
    elif args.in_process:
        system.terminal = objects.ProteaTestSerial()
    else:
        with socket.socket() as port_probe:
            port_probe.bind((LOOPBACK, 0))
            port = port_probe.getsockname()[1]
        system.terminal = objects.Terminal(port=port, outfile="file")
    system.uart = getattr(objects, args.device)(
        pio_addr=0x10000000, platform=system.platform, device=system.terminal
    )
    for device in (system.uart, system.platform.plic, system.platform.clint):
        device.pio = system.bus.mem_side_ports

    system.cpu = [
        objects.RiscvAtomicSimpleCPU(cpu_id=hart) for hart in range(hart_count)
    ]
    for cpu in system.cpu:
        if args.mmu:
            cpu.mmu = getattr(objects, args.mmu)()
        cpu.createThreads()
        cpu.createInterruptController()
        cpu.connectBus(system.bus)
    root = objects.Root(full_system=True, system=system)
    if args.dtb:
        check_device_tree(system, args.dtb, args.hart_config)
    m5.instantiate(args.restore)

    if args.checkpoint:
        event = m5.simulate(100_000_000)
        if event.getCause() != "checkpoint":
            raise RuntimeError(f"Expected a PLIC checkpoint, got {event.getCause()}")
        m5.checkpoint(args.checkpoint)
        print(f"Saved PLIC checkpoint to {args.checkpoint}")
        return
    if args.restore or args.in_process:
        event = m5.simulate(100_000_000)
    elif args.manual:
        event = simulate_with_manual_input(port)
    else:
        event = simulate_with_test_byte(port)
    if event.getCause() != "m5_exit instruction encountered" or event.getCode() != 0:
        raise RuntimeError(
            f"UART guest stopped with {event.getCause()} ({event.getCode()})"
        )

    if args.restore:
        print(f"{args.plic}: restored IRQ, gateway and queued notification verified")
        return
    if args.in_process:
        transcript = system.terminal.transcript().encode()
    else:
        output = Path(m5.options.outdir) / system.terminal.path()
        transcript = output.read_bytes()
    if transcript != b">Z":
        raise RuntimeError(f"Unexpected UART transcript: {transcript!r}")
    print(
        f"{args.device} and {args.plic}: UART transmit, receive and PLIC interrupt verified"
    )


if __name__ == "__m5_main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("guest", help="bare-metal UART test ELF")
    parser.add_argument(
        "--device", default="ProteaUart8250", help="generated SimObject name"
    )
    parser.add_argument("--mmu", help="MMU class for each hart (default: CPU's MMU)")
    parser.add_argument("--plic", default="Plic", help="PLIC SimObject name")
    parser.add_argument(
        "--hart-config", default="M", help="ordered PLIC contexts per hart"
    )
    parser.add_argument(
        "--output-latency", type=int, help="override PLIC output latency in cycles"
    )
    parser.add_argument(
        "--dtb", help="verify the PLIC DTB node and save the device tree"
    )
    terminal = parser.add_mutually_exclusive_group()
    terminal.add_argument(
        "--manual", action="store_true", help="wait for Z from a terminal client"
    )
    terminal.add_argument(
        "--in-process", action="store_true", help="use the socket-free test terminal"
    )
    terminal.add_argument(
        "--checkpoint", help="save a checkpoint on the guest's m5_checkpoint"
    )
    terminal.add_argument(
        "--restore", help="restore a checkpoint made by the checkpoint guest"
    )
    run(parser.parse_args())
