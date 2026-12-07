"""Run the bare-metal UART guest on gem5 with a real serial terminal and PLIC."""

import argparse
from pathlib import Path
import socket
import time

import m5
from m5 import objects

SIMULATION_LIMIT = "simulate() limit reached"
LOOPBACK = "127.0.0.1"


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

    system.platform = objects.HiFiveBase(
        clint=objects.Clint(pio_addr=0x02000000, num_threads=1),
        plic=objects.Plic(pio_addr=0x0C000000, n_src=11, hart_config="M"),
        uart_int_id=10,
    )
    with socket.socket() as port_probe:
        port_probe.bind((LOOPBACK, 0))
        port = port_probe.getsockname()[1]
    system.terminal = objects.Terminal(port=port, outfile="file")
    system.uart = getattr(objects, args.device)(
        pio_addr=0x10000000, platform=system.platform, device=system.terminal
    )
    for device in (system.uart, system.platform.plic, system.platform.clint):
        device.pio = system.bus.mem_side_ports

    system.cpu = objects.RiscvAtomicSimpleCPU()
    system.cpu.createThreads()
    system.cpu.createInterruptController()
    system.cpu.connectBus(system.bus)
    root = objects.Root(full_system=True, system=system)
    m5.instantiate()

    if args.manual:
        event = simulate_with_manual_input(port)
    else:
        event = simulate_with_test_byte(port)
    if event.getCause() != "m5_exit instruction encountered" or event.getCode() != 0:
        raise RuntimeError(
            f"UART guest stopped with {event.getCause()} ({event.getCode()})"
        )

    output = Path(m5.options.outdir) / system.terminal.path()
    if output.read_bytes() != b">Z":
        raise RuntimeError(f"Unexpected UART transcript in {output}")
    print(f"{args.device}: UART transmit, receive and PLIC interrupt verified")


if __name__ == "__m5_main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("guest", help="bare-metal UART test ELF")
    parser.add_argument(
        "--device", default="ProteaUart8250", help="generated SimObject name"
    )
    parser.add_argument(
        "--manual", action="store_true", help="wait for Z from a terminal client"
    )
    run(parser.parse_args())
