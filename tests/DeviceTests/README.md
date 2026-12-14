# UART, PLIC and MMU testing

Run all commands from the Protea repository root.

## Portable UART model test

Configure the build and run the standalone C++ model check.

```bash
cmake --preset Default-Release
cmake --build --preset Default-Release --target protea_uart_model_check
```

## UART integration test in gem5

Install SCons, the build dependencies for the gem5 revision pinned in
[cmake/Gem5.cmake](../../cmake/Gem5.cmake), and a bare-metal RISC-V GCC
toolchain. If `gem5.opt` is missing or needs rebuilding, configure and build it.

```bash
cmake --preset Default-Release
cmake --build --preset Default-Release --target protea_gem5_riscv
```

Build the bare-metal test guest and run it with local TCP listeners enabled.

```bash
build_dir=build/Default-Release

riscv-none-elf-gcc -nostdlib -static -march=rv64im_zicsr -mabi=lp64 \
  -Wl,-Ttext=0x80001000,--build-id=none tests/DeviceTests/gem5_uart.S \
  -o "$build_dir/uart-test.elf"

"$build_dir/_deps/gem5-src/build/RISCV/gem5.opt" \
  --listener-mode=on --debug-flags=Plic --debug-file=uart-trace.txt \
  -d "$build_dir/uart-test-out" tests/DeviceTests/gem5_uart.py \
  "$build_dir/uart-test.elf"
```

The guest sends `>` and waits for TX completion through the UART timer.
The test harness sees `>` over the local TCP connection and sends `Z`.
The guest claims PLIC interrupt 10, reads `Z` from the UART receive register,
completes the interrupt, and echoes `Z`.

A successful run prints the following message.

```text
ProteaUart8250 and Plic: UART transmit, receive and PLIC interrupt verified
```

The terminal log contains `>Z` (bytes `3e 5a`). The PLIC trace records
`Claim success` and `Complete` for interrupt 10.

```bash
od -An -tx1 build/Default-Release/uart-test-out/system.terminal
grep -E '(Claim success|Complete).*interrupt ID: 10$' \
  build/Default-Release/uart-test-out/uart-trace.txt
```

To test another generated UART, pass `--device <SimObjectName>` after
`tests/DeviceTests/gem5_uart.py`. The guest expects a scratch register reset
value of zero. If the selected model uses another value, add
`-DPROTEA_SCRATCH_RESET=<value>` to the guest compilation command.

## Send the UART byte manually

Add `--manual` after `tests/DeviceTests/gem5_uart.py` in the gem5 command above.
It prints a local TCP port and waits for input. In a second terminal, replace the
example port with the printed one and run this client.

```bash
python3 - 12345 <<'PY'
import socket
import sys

with socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=10) as terminal:
    output = bytearray()
    while b">" not in output:
        chunk = terminal.recv(4096)
        if not chunk:
            raise SystemExit("The terminal closed before the guest marker")
        output.extend(chunk)
    print(output.decode(), end="", flush=True)
    with open("/dev/tty") as tty:
        print("\nType Z and press Enter to send one UART byte", flush=True)
        if tty.readline().rstrip("\r\n") != "Z":
            raise SystemExit("The guest expects Z")
    terminal.sendall(b"Z")
    print(terminal.recv(4096).decode(), end="", flush=True)
PY
```

## Portable PLIC model and integration

The PLIC model lives in [plic_portable.rb](../../lib/Devices/plic_portable.rb).
The standard gem5 build stages the generated `ProteaPlic` SimObject and its C++
adapter through `EXTRAS`. The legacy generator also provides `Plic.hh` through the
`protea_devgen_Plic` target.

```bash
cmake --preset Default-Release
ruby tests/SemaTests/portable_devices.rb
cmake --build --preset Default-Release --target protea_plic_model_check protea_devgen_Plic
```

Build the TX/RX guest and explicitly select `ProteaPlic`. The guest claims
and completes source 10 for TX and RX, then echoes the host's `Z`.

```bash
build_dir=build/Default-Release
gem5="$build_dir/_deps/gem5-src/build/RISCV/gem5.opt"

riscv-none-elf-gcc -nostdlib -static -march=rv64im_zicsr -mabi=lp64 \
  -Wl,-Ttext=0x80001000,--build-id=none tests/DeviceTests/gem5_plic.S \
  -o "$build_dir/plic-test.elf"

"$gem5" --listener-mode=on -d "$build_dir/plic-test-out" \
  tests/DeviceTests/gem5_uart.py "$build_dir/plic-test.elf" --plic ProteaPlic \
  --dtb "$build_dir/plic-m.dtb"
```

For socket-free tests, configure with `-DPROTEA_GEM5_TEST_SERIAL=ON`, rebuild
`protea_gem5_riscv` and use `--listener-mode=off` with `--in-process`. The test
terminal replies with `Z` as soon as the guest writes `>`. The original UART
guest also supports `--in-process` with the default `Plic` SimObject.

Compile the PLIC guest with `-DPROTEA_MULTIHART` and add
`--hart-config MS,MS --dtb "$build_dir/plic-ms-ms.dtb"` to check both external
interrupt lines on each hart and the corresponding `interrupts-extended` order.
Use `--output-latency 0` to exercise synchronous IRQ delivery. The default is
three cycles of the PLIC clock. Add `--mmu ProteaMmu` to the UART or PLIC
guest command to exercise the generated MMU on each hart in machine mode.

### Checkpoint and restore

The checkpoint guest saves after claiming TX source 10, with the input
held high and a delayed falling IRQ pending. After restore it checks the
delivered IRQ, waits for its fall, completes the claim, and claims the request
that the still-high source generates again. This scenario uses gem5's
`Uart8250`, which also checkpoints the UART's own TX state.

```bash
riscv-none-elf-gcc -nostdlib -static -march=rv64im_zicsr -mabi=lp64 \
  -DPROTEA_CHECKPOINT -Wl,-Ttext=0x80001000,--build-id=none \
  tests/DeviceTests/gem5_plic.S -o "$build_dir/plic-checkpoint.elf"

"$gem5" --listener-mode=off -d "$build_dir/plic-save-out" \
  tests/DeviceTests/gem5_uart.py "$build_dir/plic-checkpoint.elf" \
  --device Uart8250 --plic ProteaPlic --output-latency 1000 \
  --checkpoint "$build_dir/plic-checkpoint"

"$gem5" --listener-mode=off -d "$build_dir/plic-restore-out" \
  tests/DeviceTests/gem5_uart.py "$build_dir/plic-checkpoint.elf" \
  --device Uart8250 --plic ProteaPlic --output-latency 1000 \
  --restore "$build_dir/plic-checkpoint"
```

## Portable RV64 MMU and Sv39 integration

The [Ruby model](../../lib/Devices/mmu.rb) can be tested without building gem5.
The standalone test uses a mock physical memory and exercises Bare, MPRV,
SUM/MXR, permissions, canonical addresses, all three page sizes, ASIDs, global
mappings, LRU, invalidation, functional probes and A/D update races.

```bash
cmake --preset Default-Release
ruby tests/SemaTests/portable_devices.rb
cmake --build --preset Default-Release --target protea_mmu_model_check
```

For the full-system test use an RV64 bare-metal compiler and the gem5 build.
The test requires no terminal or TCP listener. Set `RISCV_GCC` to override
`riscv-none-elf-gcc`. The optional first script argument is the build directory.

```bash
cmake --build --preset Default-Release --target protea_gem5_riscv
tests/DeviceTests/check_mmu.sh
```

The script checks the DSL handler signatures, runs the standalone model
test and builds four variants of the [guest](gem5_mmu.S). The [test
runner](check_mmu.py) launches each configuration in a separate gem5 process.
It fails on a guest error, a timeout, a missing counter or an unexpected
cycle count. A successful run writes `mmu-results.csv` in the build directory.
Each `mmu-<case>` directory contains `run.log`, `functional.bin`, `config.ini`
and `stats.txt`. The checkpoint is temporary.

The base guest enters S-mode and reads a virtual address through
`m5_write_file`. The functional read must leave A/D clear. A load sets A,
a store sets D and a selective `SFENCE.VMA` makes a remapped page visible.
The trap handler checks `mcause` and `mtval` for instruction, load and store
page faults and for PMP-denied data and page table accesses. Two PMP warnings
are expected in the fault guest. The working-set guest skips those faults.

| Cases | What the runner verifies |
|---|---|
| `ad`, `timing` | Atomic and Timing run the same ELF. Only Timing issues walker packets. |
| `protea*`, `reference*` | Both MMUs run the same ELF with A/D preset because the pinned reference does not persist A/D updates. |
| `itb-*`, `dtb-*` | Add 1, 3 or 10 cycles independently per hit or walk step. |
| `pte-*`, `ram-*`, `combined` | Check isolated walker response latency, global memory latency and the sum of independent delays. |
| `retry`, `cache` | Limit bandwidth to 64 MiB/s to force retries on both ports, then test a shared 16 KiB cache in a separate run. |
| `split*` | Issue two translations for one load, within a page and across non-contiguous pages. Verify both data and PTE reads. |
| `working-*` | Access 4 KiB, 2 MiB and 1 GiB aliases 32 times each. Compare two and three DTB entries against gem5. |
| `flush`, `checkpoint`, `restore` | Invalidate or drain while the first instruction walk is active. Resume the guest from the saved checkpoint. |

### Interpreting timing results

At 1 GHz, one cycle is 1 ns or 1,000 simulator ticks. The runner compares
cycle differences between otherwise identical configurations.

- A hit costs `hit_latency` extra cycles. With zero ITB delay the CPU can
  issue one further fetch before the exit event. The delayed run counts
  only the completed hits that contributed to execution time.
- Each attempted PTE read or conditional update costs `walk_latency`
  cycles. The fault guest has one extra DTB step rejected by PMP before
  issuing a packet. The pinned reference checks PMP after the read, adding
  one memory transaction (40 cycles in the default configuration).
- The isolated walker delay is charged only on actual responses. Compare
  against `pte-0ns` because the delay links themselves affect timing.
  The RAM sweep instead counts all completed bus responses, including
  ordinary instruction fetches and data accesses.

To repeat only the timing run after building the guest, use the same ELF.

```bash
build_dir=build/Default-Release
"$build_dir/_deps/gem5-src/build/RISCV/gem5.opt" --listener-mode=off \
  -d "$build_dir/mmu-timing" tests/DeviceTests/gem5_mmu.py \
  "$build_dir/mmu.elf" --mode timing --mmu ProteaMmu
```

Check `mmu-timing/stats.txt` for `system.cpu.mmu.dtb.walker.pteReads` and
`pteUpdates`. These count timing requests issued by Protea.
