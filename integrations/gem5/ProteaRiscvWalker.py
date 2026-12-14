from m5.objects.RiscvTLB import RiscvPagetableWalker


class ProteaRiscvWalker(RiscvPagetableWalker):
    type = "ProteaRiscvWalker"
    cxx_class = "gem5::ProteaRiscvWalker"
    cxx_header = "protea/gem5/riscv_walker.hh"
