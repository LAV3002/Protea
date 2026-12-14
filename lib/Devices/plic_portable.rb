# frozen_string_literal: true

Device(:Plic) {
  Mmio(Size: 0x4000000, AccessWidth: 4, Reserved: :raz_wi)
  IrqInput(:sources, OnChange: :on_source_level)
  IrqOutput(:context_irqs)
  CycleTime(:clock)
  Timer(:output_timer, Handler: :on_output_timer)

  Config(:slots, B32())
  Config(:contexts, B32())
  Config(:source_words, B32())
  Config(:latency, B64())

  # A gateway stays busy from acceptance until completion, including after claim.
  Field(:input_level, Vector(B8()))
  Field(:gateway_busy, Vector(B8()))
  Field(:requested, Vector(B8()))
  Field(:delivered, Vector(B8()))
  Field(:notifications, Map(B64(), Vector(B8())))

  Constructor(source_slots: B32(), context_count: B32(), output_latency: B64()) {
    Init(:slots, source_slots)
    Init(:contexts, context_count)
    Init(:source_words, Cast(B32(), (Cast(B64(), source_slots) + 31) / 32))
    Init(:latency, output_latency)
    Validate {
      Require((slots >= 2) & (slots <= 1024), 'source_slots must be in [2, 1024]')
      Require((contexts >= 1) & (contexts <= 15872), 'context_count must be in [1, 15872]')
    }
    Body {
      input_level.resize(slots)
      gateway_busy.resize(slots)
      requested.resize(contexts)
      delivered.resize(contexts)
    }
  }

  Register(:priority, Size: 4, Offset: 0, Window: 0x1000) {
    Layout { Repeat(slots, 4) }
    Method(:write, data: B32()) {
      If((cid != 0) & (Self != data)) {
        Self[] = data
        update_outputs
      }
    }
  }

  Register(:pending, Size: 4, Offset: 0x1000, Window: 0x1000, Type: :ro) {
    Layout { Repeat(source_words, 4) }
  }

  Register(:enable, Size: 4, Offset: 0x2000, Window: 0x1fe000) {
    Layout {
      Repeat(contexts, 0x80)
      Repeat(source_words, 4)
    }
    Method(:write, data: B32()) {
      Let :word, B32(), cid % source_words
      Let :remaining, B32(), slots - word * 32
      Let :value, B32(), data
      If(remaining < 32) {
        value[] = value & Cast(B32(), (Cast(B64(), 1) << remaining) - 1)
      }
      If(word == 0) {
        value[] = value & ~Cast(B32(), 1)
      }
      If(Self != value) {
        Self[] = value
        update_outputs
      }
    }
  }

  Register(:threshold, Size: 4, Offset: 0x200000) {
    Layout { Repeat(contexts, 0x1000) }
    Method(:write, data: B32()) {
      If(Self != data) {
        Self[] = data
        update_outputs
      }
    }
  }

  Register(:claim, Size: 4, Offset: 0x200004) {
    Layout { Repeat(contexts, 0x1000) }
    Method(:read, Ret: B32()) {
      Let :irq_id, B32(), best_source(cid)
      If(irq_id != 0) {
        Let :word, B32(), irq_id / 32
        pending.set(word, pending.at(word) & ~source_bit(irq_id))
        update_outputs
      }
      Return irq_id
    }
    Method(:write, data: B32()) {
      complete_source(cid, data)
    }
  }

  Method(:source_bit, irq_id: B32(), Ret: B32()) {
    Return Cast(B32(), 1) << (irq_id % 32)
  }

  # A deassertion cannot retract a request already accepted into pending.
  Method(:on_source_level, source_id: B32(), asserted: Bool()) {
    If((source_id == 0) | (source_id >= slots)) { Return() }
    If(input_level.at(source_id) == Cast(B8(), asserted)) { Return() }
    input_level.set(source_id, Cast(B8(), asserted))
    If(asserted & (gateway_busy.at(source_id) == 0)) {
      accept_source(source_id)
      update_outputs
    }
  }

  Method(:accept_source, irq_id: B32()) {
    Let :word, B32(), irq_id / 32
    pending.set(word, pending.at(word) | source_bit(irq_id))
    gateway_busy.set(irq_id, 1)
  }

  Method(:complete_source, context: B32(), irq_id: B32()) {
    If((irq_id == 0) | (irq_id >= slots)) { Return() }
    Let :word, B32(), irq_id / 32
    Let :bit, B32(), source_bit(irq_id)
    If((enable.at(context * source_words + word) & bit) == 0) { Return() }
    If((gateway_busy.at(irq_id) == 0) | ((pending.at(word) & bit) != 0)) { Return() }

    gateway_busy.set(irq_id, 0)
    If(input_level.at(irq_id) != 0) {
      accept_source(irq_id)
      update_outputs
    }
  }

  # Shared by notification and claim. The threshold only filters notification.
  Method(:best_source, context: B32(), Ret: B32()) {
    Let :best, B32(), 0
    Let :best_priority, B32(), 0
    For(Iter: :word, Init: 0, To: source_words) {
      Let :eligible, B32(), pending.at(word) & enable.at(context * source_words + word)
      If(eligible != 0) {
        For(Iter: :bit, Init: 0, To: 32) {
          If((eligible & (Cast(B32(), 1) << bit)) != 0) {
            Let :irq_id, B32(), word * 32 + bit
            Let :value, B32(), priority.at(irq_id)
            If(value > best_priority) {
              best[] = irq_id
              best_priority[] = value
            }
          }
        }
      }
    }
    Return best
  }

  Method(:update_outputs) {
    Let :changed, B8(), 0
    For(Iter: :context, Init: 0, To: contexts) {
      Let :best, B32(), best_source(context)
      Let :level, B8(), Cast(B8(), priority.at(best) > threshold.at(context))
      If(requested.at(context) != level) {
        requested.set(context, level)
        changed[] = 1
      }
    }
    If(changed == 0) { Return() }

    If(latency == 0) {
      publish(requested)
    }
    Else {
      notifications.put(clock.deadline_after(latency), requested)
      clock.arm_at(output_timer, notifications.firstKey)
    }
  }

  Method(:publish, levels: Ref(Vector(B8()), Const: true)) {
    Require(levels.size == contexts, 'invalid checkpoint interrupt snapshot size')
    For(Iter: :context, Init: 0, To: contexts) {
      Let :level, B8(), levels.at(context)
      If(delivered.at(context) != level) {
        delivered.set(context, level)
        context_irqs.set_level(context, Cast(Bool(), level))
      }
    }
  }

  Method(:on_output_timer) {
    If(notifications.empty) { Return() }
    publish(notifications.firstValue)
    notifications.eraseFirst
    If(notifications.empty == 0) {
      clock.arm_at(output_timer, notifications.firstKey)
    }
  }

  Method(:restore_outputs) {
    For(Iter: :context, Init: 0, To: contexts) {
      context_irqs.set_level(context, Cast(Bool(), delivered.at(context)))
    }
    If(notifications.empty == 0) {
      clock.arm_at(output_timer, notifications.firstKey)
    }
  }

  Checkpoint {
    Array('priority', priority)
    Array('pending', pending)
    Array('enable', enable)
    Array('threshold', threshold)
    Array('input_level', input_level)
    Array('gateway_busy', gateway_busy)
    Array('requested', requested)
    Array('delivered', delivered)
    OrderedMap(notifications, Count: 'notification_count', CountType: B64(),
               Iter: :entry_index, Key: :deadline, Value: :levels) {
      Scalar(Literal('deadline_') + Cast(String(), entry_index), deadline)
      Array(Literal('levels_') + Cast(String(), entry_index), levels)
    }
    AfterRestore(:restore_outputs)
  }
}
