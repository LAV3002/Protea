# frozen_string_literal: true

require_relative '../../lib/Plod'

def check(source, expected = nil, generate: false)
  frontend = Plod::Frontend.load_source(source)
  frontend.diag.merge!(Plod::Checker.check(frontend.program))
  error = frontend.diag.to_s if frontend.diag.error?
  if generate && !error
    begin
      Plod::Backend::CppModel.generate(frontend.program, frontend.program.devices.first)
    rescue Plod::Error => exception
      error = exception.message
    end
  end
  return if expected ? error&.include?(expected) : error.nil?

  raise "Expected #{expected.inspect}, got #{error.inspect}"
end

check(<<~RUBY, generate: true)
  Device(:Indexed) {
    IrqInput(:in_irqs, OnChange: :on_source_level)
    IrqOutput(:out_irqs)
    Method(:on_source_level, id: B32(), asserted: Bool()) {
      out_irqs.set_level(id, asserted)
    }
  }
RUBY

check(<<~RUBY, 'must be a defined method taking B32 and Bool arguments')
  Device(:MissingHandler) {
    IrqInput(:sources, OnChange: :missing)
  }
RUBY

check(<<~RUBY, 'must be a defined method taking B32 and Bool arguments')
  Device(:WrongHandler) {
    IrqInput(:sources, OnChange: :change_source)
    Method(:change_source, id: B64(), asserted: B8()) {}
  }
RUBY

check(<<~RUBY, 'duplicate irq_input interface')
  Device(:DuplicateInput) {
    IrqInput(:first, OnChange: :change_source)
    IrqInput(:second, OnChange: :change_source)
    Method(:change_source, id: B32(), asserted: Bool()) {}
  }
RUBY

check(<<~RUBY, 'duplicate irq_output interface')
  Device(:DuplicateOutput) {
    IrqOutput(:first)
    IrqOutput(:second)
  }
RUBY

check(<<~RUBY, 'requires constant or Config arithmetic', generate: true)
  Device(:MutableLayout) {
    Mmio(Size: 64)
    Field(:count, B32(), 4)
    Register(:bank, Size: 4, Offset: 0) {
      Layout { Repeat(count, 4) }
    }
  }
RUBY

check(<<~RUBY, generate: true)
  Device(:ConditionalLayout) {
    Mmio(Size: 64)
    Config(:count, B32())
    Constructor(slots: B32()) {
      Init(:count, slots)
    }
    Register(:bank, Size: 4, Offset: 0) {
      Layout { Repeat(count, 8) }
      EnableIf { cid != 0 }
    }
  }
RUBY

check(<<~RUBY, 'cannot assign to config')
  Device(:MutableConfig) {
    Mmio(Size: 64)
    Config(:count, B32())
    Constructor(slots: B32()) {
      Init(:count, slots)
    }
    Method(:change_layout) {
      count[] = 1
    }
  }
RUBY

check(<<~RUBY, 'named timers require one Time or CycleTime interface')
  Device(:TwoClocks) {
    Time(:ns_clock)
    CycleTime(:cycle_clock)
    Timer(:timer, Handler: :on_timer)
    Method(:on_timer) {}
  }
RUBY

check(<<~RUBY, generate: true)
  Device(:Identity) {
    Translation(:requests, OnRequest: :resolve)
    Invalidation(:flush, OnInvalidate: :fence)
    Method(:resolve, req: Ref(TranslationRequest()), memory: Ref(PhysicalMemory())) {
      req.success(req.address)
    }
    Method(:fence, addr: B64(), asid: B16(), all_va: Bool(), all_asid: Bool()) {}
  }
RUBY

check(<<~RUBY, 'Ref(TranslationRequest) and Ref(PhysicalMemory)')
  Device(:InvalidTranslation) {
    Translation(:requests, OnRequest: :resolve)
    Method(:resolve, address: B64(), Ret: B64()) { Return address }
  }
RUBY

check(<<~RUBY, 'B64, B16, Bool and Bool')
  Device(:InvalidFence) {
    Invalidation(:flush, OnInvalidate: :fence)
    Method(:fence, address: B64(), asid: B16()) {}
  }
RUBY

check(<<~RUBY, 'requires a writable B64 variable')
  Device(:InvalidRead) {
    Translation(:requests, OnRequest: :resolve)
    Method(:resolve, req: Ref(TranslationRequest()), memory: Ref(PhysicalMemory())) {
      memory.read64(req.address, 0)
    }
  }
RUBY

check(<<~RUBY, 'Ref(TranslationRequest), Ref(WalkState), B64')
  Struct(:WalkState) { Field(:level, B8()) }
  Device(:BadContinuation) {
    Translation(:requests, State: WalkState(), OnRequest: :start,
                OnRead: :read_done, OnCompareExchange: :update_done)
    Method(:start, req: Ref(TranslationRequest()), state: Ref(WalkState())) {
      req.read64(req.address)
    }
    Method(:read_done, req: Ref(TranslationRequest()), state: Ref(WalkState()), value: B32()) {}
    Method(:update_done, req: Ref(TranslationRequest()), state: Ref(WalkState()), value: B64()) {}
  }
RUBY

check(<<~RUBY, "handler 'missing_update'")
  Struct(:WalkState) { Field(:level, B8()) }
  Device(:MissingContinuation) {
    Translation(:requests, State: WalkState(), OnRequest: :start,
                OnRead: :read_done, OnCompareExchange: :missing_update)
    Method(:start, req: Ref(TranslationRequest()), state: Ref(WalkState())) {}
    Method(:read_done, req: Ref(TranslationRequest()), state: Ref(WalkState()), value: B64()) {}
  }
RUBY
