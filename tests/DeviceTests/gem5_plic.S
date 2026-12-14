    .section .text
    .globl _start
_start:
    csrr t1, mhartid
#ifdef PROTEA_MULTIHART
    bnez t1, hart1
#else
    bnez t1, fail
#endif

    li t0, 0x10000000          # UART
    li t3, 0x0c000000          # PLIC
    li t4, 0x0c200004          # Machine claim/complete
    li t2, 10                  # UART source
    li t1, 1
    sw t1, 40(t3)              # Source priority
    li t5, 0x0c002000
    li t1, (1 << 10)
    sw t1, 0(t5)               # Enable hart 0/M
    sw zero, -4(t4)            # Hart 0/M threshold
#ifdef PROTEA_MULTIHART
    sw t1, 0x80(t5)            # Hart 0/S
    sw t1, 0x100(t5)           # Hart 1/M
    sw t1, 0x180(t5)           # Hart 1/S
#endif

    sb zero, 1(t0)             # TX with interrupts disabled
    li t1, 62                  # '>' prompts host input
    sb t1, 0(t0)
    li t1, 2
    sb t1, 1(t0)               # Enable TX IRQ

#ifdef PROTEA_MULTIHART
    li t5, 0xa00               # MEIP and SEIP on hart 0
wait_hart0:
    csrr t1, mip
    and t1, t1, t5
    bne t1, t5, wait_hart0
    li t5, 0x80010000
wait_hart1:
    lw t1, 0(t5)
    beqz t1, wait_hart1
#endif

wait_tx:
    csrr t1, mip
    srli t1, t1, 11
    andi t1, t1, 1
    beqz t1, wait_tx
    lw t1, 0(t4)
    bne t1, t2, fail

#ifdef PROTEA_CHECKPOINT
    li a0, 0
    li a1, 0
    .word 0x8600007b           # Save with a high input and the falling IRQ queued
    csrr t1, mip
    srli t1, t1, 11
    andi t1, t1, 1
    beqz t1, fail             # The delivered IRQ stays high until the saved deadline
wait_restored_drop:
    csrr t1, mip
    srli t1, t1, 11
    andi t1, t1, 1
    bnez t1, wait_restored_drop
    lw t1, 0(t4)
    bnez t1, fail             # The first claim must survive the checkpoint
    sw t2, 0(t4)              # Complete with the TX line still high
    lw t1, 0(t4)
    bne t1, t2, fail          # Immediate claim of the re-pended request
#endif

    lbu t1, 2(t0)              # IIR identifies TX and clears the UART IRQ
    li t5, 2
    bne t1, t5, fail
    sb zero, 1(t0)
    sw t2, 0(t4)               # Complete after the line drops

wait_tx_clear:
    csrr t1, mip
    srli t1, t1, 11
    andi t1, t1, 1
    bnez t1, wait_tx_clear
    lw t1, 0(t4)
    bnez t1, fail

#ifndef PROTEA_CHECKPOINT
    li t1, 1
    sb t1, 1(t0)                # RX only after TX completion
wait_rx:
    csrr t1, mip
    srli t1, t1, 11
    andi t1, t1, 1
    beqz t1, wait_rx
    lw t1, 0(t4)
    bne t1, t2, fail
    lbu t1, 2(t0)
    li t5, 4
    bne t1, t5, fail
    lbu t1, 0(t0)
    li t5, 90                   # 'Z'
    bne t1, t5, fail
    sw t2, 0(t4)
    sb t1, 0(t0)
#endif

    li a0, 0
    .word 0x4200007b           # m5_exit(0)

#ifdef PROTEA_MULTIHART
hart1:
    li t5, 0xa00
    csrr t1, mip
    and t1, t1, t5
    bne t1, t5, hart1
    li t5, 0x80010000
    sw t1, 0(t5)
park:
    j park
#endif

fail:
    li a0, 0
    li a1, 1
    .word 0x4400007b           # m5_fail(0, 1)
