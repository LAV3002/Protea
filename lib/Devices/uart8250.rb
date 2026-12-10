# frozen_string_literal: true

Device(:Uart8250) {
  Mmio(Size: 8)
  Serial(:serial, OnReceive: :on_receive)
  IrqLine(:irq)
  Time(:clock)
  Timer(:rx_timer, Handler: :on_rx_timer)
  Timer(:tx_timer, Handler: :on_tx_timer)

  Enum(:interruptIds) {
    Modem(0)
    Tx(1)
    Rx(2)
    Line(3)
  }

  Const(:rx_int, B8(), 1)
  Const(:tx_int, B8(), 2)
  Const(:uart_mcr_loop, B8(), 16)

  Const(:intr_delay, B64(), 225)

  Method(:on_receive) {
    If(ier.rda) {
      status[] = status | rx_int
      irq.set_level(1)
    }
  }

  Method(:on_rx_timer) {
    processIntrEvent(rx_int)
  }

  Method(:on_tx_timer) {
    processIntrEvent(tx_int)
  }

  Method(:processIntrEvent, interBit: B8()) {
    If(interBit & ier) {
      status[] = status | interBit
      irq.set_level(1)
      lastTxInt[] = clock.now
    }
  }

  Method(:clearIntr, intrBit: B8()) {
    If((status & intrBit) == 0) {
      Return()
    }

    status[] = status & ~intrBit

    If(status == 0) {
      irq.set_level(0)
    }
  }

  Register(:rbr, Size: 0x1, Offset: 0x0, Type: :ro) {
    EnableIf { lcr.dlab == 0 }

    Method(:read, Ret: B8()) {
      Let :data, B8(), 0
      If(serial.rx_ready) {
        data[] = serial.read_byte
      }

      clearIntr(rx_int)

      If(serial.rx_ready & ier.rda) {
        clock.arm(rx_timer, intr_delay)
      }
      Else {
        clock.cancel(rx_timer)
      }

      Return data
    }
  }

  Register(:thr, Size: 0x1, Offset: 0x0, Type: :wo) {
    EnableIf { lcr.dlab == 0 }

    Method(:write, data: B8()) {
      serial.write_byte(data)
      clearIntr(tx_int)
      If(ier.thre) {
        clock.arm(tx_timer, intr_delay)
      }
      Else {
        clock.cancel(tx_timer)
      }
    }
  }

  Register(:ier, Size: 0x1, Offset: 0x1) {
    EnableIf { lcr.dlab == 0 }

    Field :rda, 0x0
    Field :thre, 0x1
    Field :rls, 0x2
    Field :ms, 0x3
    Field :zero, [0x4, 0x7]

    Method(:write, data: B8()) {
      this[] = data

      If(ier.thre) {
        If(clock.now - lastTxInt > intr_delay) {
          on_tx_timer
        }
        Else {
          clock.arm(tx_timer, intr_delay)
        }
      }
      Else {
        clock.cancel(tx_timer)
        clearIntr(tx_int)
      }

      If(ier.rda & serial.rx_ready) {
        clock.arm(rx_timer, intr_delay)
      }
      Else {
        clock.cancel(rx_timer)
        clearIntr(rx_int)
      }
    }
  }

  Register(:iir, Size: 0x1, Offset: 0x2, Type: :ro) {
    Field :ip, 0x0
    Field :iid, [0x1, 0x2]
    Field :zero, [0x3, 0x7]

    Method(:read, Ret: B8()) {
      this[] = 0

      If(status & rx_int) {
        iid[] = interruptIds.Rx
      }
      Else {
        If(status & tx_int) {
          iid[] = interruptIds.Tx
          clock.cancel(tx_timer)
          clearIntr(tx_int)
        }
        Else {
          ip[] = 1
        }
      }

      Return this
    }
  }

  Register(:fcr, Size: 0x1, Offset: 0x2, Type: :wo) {}

  Register(:lcr, Size: 0x1, Offset: 0x3) {
    Field :wls, [0x0, 0x1]
    Field :stb, 0x2
    Field :pen, 0x3
    Field :eps, 0x4
    Field :sp, 0x5
    Field :sb, 0x6
    Field :dlab, 0x7
  }

  Register(:mcr, Size: 0x1, Offset: 0x4) {
    Field :dtr, 0x0
    Field :rts, 0x1
    Field :out, [0x2, 0x3]
    Field :loop, 0x4
    Field :zero, [0x5, 0x7]

    Method(:write, data: B8()) {
      If(data == (uart_mcr_loop | 0x0A)) {
        this[] = 0x9A
      }
    }
  }

  Register(:lsr, Size: 0x1, Offset: 0x5, Type: :ro) {
    Field :dr, 0x0
    Field :oe, 0x1
    Field :pe, 0x2
    Field :fe, 0x3
    Field :bi, 0x4
    Field :thre, 0x5
    Field :temt, 0x6
    Field :zero, 0x7

    Method(:read, Ret: B8()) {
      this[] = 0
      If(serial.rx_ready) {
        dr[] = 1
      }
      thre[] = 1
      temt[] = 1

      Return this
    }
  }

  Register(:msr, Size: 0x1, Offset: 0x6, Type: :ro) {
    Field :dcts, 0x0
    Field :ddsr, 0x1
    Field :teri, 0x2
    Field :ddcd, 0x3
    Field :cts, 0x4
    Field :dsr, 0x5
    Field :ri, 0x6
    Field :dcd, 0x7
  }

  Register(:scr, Size: 0x1, Offset: 0x7) {}

  Register(:dll, Size: 0x1, Offset: 0x0) {
    EnableIf { lcr.dlab == 1 }
  }

  Register(:dlm, Size: 0x1, Offset: 0x1) {
    EnableIf { lcr.dlab == 1 }
  }

  Field(:status, B8(), 0)
  Field(:lastTxInt, B64(), 0)
}
