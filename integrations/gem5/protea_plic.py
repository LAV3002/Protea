"""Device-tree binding for the portable PLIC on gem5 RISC-V platforms."""

from m5.util.fdthelper import FdtProperty, FdtPropertyWords, FdtState


def generate_plic_device_tree(plic, state):
    node = plic.generateBasicPioDeviceNode(
        state, "plic", plic.pio_addr, plic.pio_size
    )
    int_state = FdtState(addr_cells=0, interrupt_cells=1)
    node.append(int_state.addrCellsProperty())
    node.append(int_state.interruptCellsProperty())
    node.append(FdtPropertyWords("phandle", [int_state.phandle(plic)]))
    node.append(FdtPropertyWords("riscv,ndev", [int(plic.n_src) - 1]))
    node.append(FdtProperty("interrupt-controller"))
    node.appendCompatible(["riscv,plic0"])

    cpu_int = {"M": 11, "S": 9}
    cpus = plic.system.unproxy(plic).cpu
    hart_modes = str(plic.hart_config).split(",")
    if len(hart_modes) > len(cpus) or any(int(cpu.numThreads) != 1 for cpu in cpus):
        raise ValueError(f"{plic.path()} requires one CPU per configured hart")
    extended = []
    for hart, modes in enumerate(hart_modes):
        if not modes or len(set(modes)) != len(modes) or set(modes) - cpu_int.keys():
            raise ValueError(f"{plic.path()} has invalid hart modes {modes!r}")
        phandle = int_state.phandle(cpus[hart])
        for mode in modes:
            extended.extend((phandle, cpu_int[mode]))
    node.append(FdtPropertyWords("interrupts-extended", extended))
    yield node
