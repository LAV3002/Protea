# UART testing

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
ProteaUart8250: UART transmit, receive and PLIC interrupt verified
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
