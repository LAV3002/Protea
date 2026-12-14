Protea: An Architecture Description Language based on Ruby for Learning and Research
====================================================================================

Protea (named after Proteus, the Greek sea god known for his ability to change shape) is an architecture description language (ADL) designed for teaching at ITMO and MIPT. It is built on top of the Ruby programming language, leveraging its flexibility and expressiveness to allow users to easily define and manipulate architectural components.

ProteaIR (Protea Intermediate Representation) doesn't have canonical textual or binary representation. Instead, it is possible to serialize and deserialize it using JSON, YAML, or any other format.

Usage
-----
It is a monorepo managed by [Bundler](https://bundler.io/). To install dependencies, run:

```bash
bundle install
```

So every ruby tool or script can be run using `bundle exec`, for example:

```bash
bundle exec ruby tools/some_tool.rb
```

### Ruby UART, PLIC and MMU in gem5

The build publishes `m5.objects.ProteaUart8250`. Add a Ruby file under `lib/Devices/`
with the same MMIO, serial, IRQ and time interfaces to publish another device of
this kind. The build discovers it automatically. The configuration of the board
selects the device type and supplies the PIO address, terminal and platform.

The build also publishes `m5.objects.ProteaPlic` from
[`plic_portable.rb`](lib/Devices/plic_portable.rb). A HiFive platform can use it
by setting its `plic` parameter to `ProteaPlic(pio_addr=0x0C000000, n_src=11,
hart_config="M")`. The source-slot count includes reserved ID 0. The order of
the M/S modes in `hart_config` defines the MMIO context indices.

For RV64 full-system simulations with `RiscvAtomicSimpleCPU` or `RiscvTimingSimpleCPU`, set
`cpu.mmu = m5.objects.ProteaMmu()` before creating threads and connecting the
bus. The [Ruby MMU](lib/Devices/mmu.rb) implements Bare and Sv39 with separate
instruction and data TLBs. See the [MMU integration notes](docs/gem5-mmu.md)
for the portable API, configuration and limitations.

See the [device test guide](tests/DeviceTests/README.md) for portable model checks,
bare-metal UART interrupts, device trees, checkpoint restore and Sv39 translation.

See [the integration plan](docs/gem5-integration-plan.md) for the interface contracts
and artifact layout.
