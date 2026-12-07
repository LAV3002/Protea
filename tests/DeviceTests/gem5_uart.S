#ifndef PROTEA_SCRATCH_RESET
#define PROTEA_SCRATCH_RESET 0
#endif

    .section .text
    .globl _start
_start:
    li t0, 0x10000000          # UART base
    lbu t1, 7(t0)             # SCR reset value identifies the selected model
    li t2, PROTEA_SCRATCH_RESET
    bne t1, t2, fail

    li t1, 2
    sb t1, 1(t0)              # Enable UART TX interrupt
    li t1, 62                 # '>' marker sent via THR
    sb t1, 0(t0)              # Start a fresh TX timer
wait_tx:
    lbu t1, 2(t0)             # IIR reports and acknowledges TX completion
    li t2, 2
    bne t1, t2, wait_tx

    li t3, 0x0c000000          # PLIC base
    li t1, 1
    sw t1, 40(t3)             # UART source (10) priority
    li t4, 0x0c002000
    li t2, (1 << 10)
    sw t2, 0(t4)              # Enable UART source in the machine context
    sb t1, 1(t0)              # Enable UART RX interrupt
wait_irq:
    csrr t1, mip
    srli t1, t1, 11
    andi t1, t1, 1           # MEIP
    beqz t1, wait_irq

    li t4, 0x0c200004
    lw t1, 0(t4)              # Claim the interrupt
    li t2, 10
    bne t1, t2, fail
    lbu t1, 2(t0)             # The interrupt must be RX, not a leftover TX IRQ
    li t5, 4
    bne t1, t5, fail
    lbu t1, 0(t0)             # Receive the byte via RBR
    li t5, 90                 # 'Z' sent by the host
    bne t1, t5, fail
    sw t2, 0(t4)              # Complete the interrupt
    sb t1, 0(t0)              # Echo the received byte via THR
    li a0, 0
    .word 0x4200007b          # gem5 m5_exit(0)

fail:
    li a0, 0
    li a1, 1
    .word 0x4400007b          # gem5 m5_fail(0, 1)
