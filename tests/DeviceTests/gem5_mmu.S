    .section .text
    .globl _start
_start:
    la t0, trap
    csrw mtvec, t0
    li s0, -1
    li t0, 0x2000c1ff          # Deny 4 KiB at 0x80030000, allow other RAM.
    csrw pmpaddr0, t0
    li t0, -1
    csrw pmpaddr1, t0
    li t0, 0x1f18
    csrw pmpcfg0, t0

    # Page tables at 0x80010000, 0x80011000 and 0x80012000.
    li t0, 0x80010000
    li t1, 0x200000cf          # 1 GiB identity mapping for code and tables
    sd t1, 16(t0)
    li t1, 0x2000c001          # 0xc0000000 walks a PMP-denied table.
    sd t1, 24(t0)
    li t1, 0x20004401
    sd t1, 8(t0)
    li t0, 0x80011000
    li t1, 0x20004801
    sd t1, 0(t0)
#ifdef WORKING_SET
    li t1, 0x200000c7          # 2 MiB page at 0x40200000 -> 0x80000000
    sd t1, 8(t0)
#endif
    li s2, 0x80012000
    # 0x40000000 -> 0x80020000. The reference guest starts with A/D set.
#ifdef PRESET_AD
    li t1, 0x200080c7
#else
    li t1, 0x20008007
#endif
    sd t1, 0(s2)
#ifdef SPLIT
    # Map the next VPN to a non-contiguous physical page.
    li t1, 0x20008843
    li t2, 0x80022000
    li t3, 83
    sd t3, 0(t2)
#else
    li t1, 0x20008443          # read-only, non-executable
#endif
    sd t1, 8(s2)
    sd zero, 16(s2)
    li t1, 0x2000c043          # 0x40003000 maps the PMP-denied page.
    sd t1, 24(s2)
    li t0, 0x80020000
    li t1, 45
    sd t1, 0(t0)
    li t0, 0x80021000
    li t1, 81
    sd t1, 0(t0)
    li t0, 0x8000100000080010  # Sv39, ASID 1
    csrw satp, t0
    sfence.vma
    li t0, 0x800               # MPP = S
    csrw mstatus, t0
    la t0, supervisor
    csrw mepc, t0
    mret

supervisor:
    li s3, 0x40000000
    # m5_write_file reads guest virtual memory via translateFunctional.
    mv a0, s3
    li a1, 8
    li a2, 0
    la a3, filename
    .word 0x9e00007b
#ifdef WORKING_SET
    # Cycle through 4 KiB, 2 MiB and 1 GiB aliases of the same word.
    # Three DTB entries give three misses. Two entries miss on every load.
    li s4, 0x40220000
    li s5, 0x80020000
    li t1, 32
    li t2, 45
1:
    ld t0, 0(s3)
    bne t0, t2, fail
    ld t0, 0(s4)
    bne t0, t2, fail
    ld t0, 0(s5)
    bne t0, t2, fail
    addi t1, t1, -1
    bnez t1, 1b
    j pass
#endif
#ifndef PRESET_AD
    ld t1, 0(s2)
    andi t1, t1, 0xc0
    bnez t1, fail              # Functional probe cannot set A or D.
#endif

    ld t1, 0(s3)
    li t2, 45
    bne t1, t2, fail
#ifndef PRESET_AD
    ld t1, 0(s2)
    andi t1, t1, 0xc0
    li t2, 0x40
    bne t1, t2, fail
#endif
    li t1, 23
    sd t1, 0(s3)
    ld t1, 0(s2)
    andi t1, t1, 0xc0
    li t2, 0xc0
    bne t1, t2, fail
    ld t1, 0(s3)
    li t2, 23
    bne t1, t2, fail

#ifdef SPLIT
    # A cold split load within a page queues two translations of the same
    # VPN. The second half must reuse the fill from the first half.
    li t0, 0x80020000
    li t1, 0x1234
    sw t1, 60(t0)
    li t1, 0x5678
    sw t1, 64(t0)
    sfence.vma s3, zero
    ld t2, 60(s3)
    li t3, 0x567800001234
    bne t2, t3, fail

    # A cold split across two pages needs two walks. Page 1 holds 83.
    li t0, 0x80021000
    li t1, 0x2345
    sw t1, -4(t0)
    li t0, 0x40001000
    sfence.vma
    ld t2, -4(t0)
    li t3, 0x5300002345
    bne t2, t3, fail
#endif

    li t4, 0x200084c7          # Remap the same VA to 0x80021000.
    sd t4, 0(s2)
    li t5, 1
    sfence.vma s3, t5
    ld t1, 0(s3)
    li t2, 81
    bne t1, t2, fail

    # Check the exception type and faulting virtual address in M-mode.
    li s0, 13
    li s1, 0x40002000
    la s4, store_fault
    ld t0, 0(s1)
    j fail
store_fault:
    li s0, 15
    li s1, 0x40001000
    la s4, fetch_fault
    sd zero, 0(s1)
    j fail
fetch_fault:
    li s0, 12
    la s4, data_access_fault
    jr s1
    j fail
data_access_fault:
    li s0, 5
    li s1, 0x40003000
    la s4, walk_access_fault
    ld t0, 0(s1)
    j fail
walk_access_fault:
    li s0, 5
    li s1, 0xc0000000
    la s4, pass
    ld t0, 0(s1)
    j fail

.balign 4
trap:
    csrr t0, mcause
    bne t0, s0, fail
    csrr t0, mtval
    bne t0, s1, fail
    li s0, -1
    csrw mepc, s4
    mret
pass:
    li a0, 0
    .word 0x4200007b           # m5_exit(0)
fail:
    li a0, 0
    li a1, 1
    .word 0x4400007b           # m5_fail(0, 1)

filename:
    .asciz "functional.bin"
