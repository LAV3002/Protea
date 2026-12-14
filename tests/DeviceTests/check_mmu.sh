#!/usr/bin/env bash
# Run from the repository root after building protea_gem5_riscv.
set -euo pipefail

build_dir=${1:-build/Default-Release}
compiler=${RISCV_GCC:-riscv-none-elf-gcc}
test_dir=tests/DeviceTests

ruby tests/SemaTests/portable_devices.rb
cmake --build "$build_dir" --target protea_mmu_model_check

build_guest() {
    "$compiler" -nostdlib -static -march=rv64im_zicsr -mabi=lp64 \
        -Wl,-Ttext=0x80001000,--build-id=none "$test_dir/gem5_mmu.S" "$@"
}

build_guest -o "$build_dir/mmu.elf"
# The reference walker does not persist A/D updates in the pinned gem5.
build_guest -DPRESET_AD -o "$build_dir/mmu-common.elf"
build_guest -DSPLIT -o "$build_dir/mmu-split.elf"
build_guest -DWORKING_SET -DPRESET_AD -o "$build_dir/mmu-working.elf"
python3 "$test_dir/check_mmu.py" "$build_dir"
