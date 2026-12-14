# frozen_string_literal: true

# One fully associative TLB per instruction/data port. A zero PTE is invalid.
Struct(:Sv39Entry) {
  Field(:base, B64())
  Field(:offset_mask, B64())
  Field(:pte, B64())
  Field(:asid, B16())
  Field(:last_use, B64())
}

Struct(:Sv39Walk) {
  Field(:priv, B8())
  Field(:asid, B16())
  Field(:shift, B32())
  Field(:inherited, B64())
  Field(:addr, B64())
  Field(:pte, B64())
  Field(:updated, B64())
}

Device(:Mmu) {
  Translation(:requests, State: Sv39Walk(), OnRequest: :on_request,
              OnRead: :on_pte_read, OnCompareExchange: :on_pte_updated)
  Invalidation(:fences, OnInvalidate: :on_fence)

  Const(:valid, B64(), 1)
  Const(:readable, B64(), 2)
  Const(:writable, B64(), 4)
  Const(:executable, B64(), 8)
  Const(:user_page, B64(), 16)
  Const(:global_page, B64(), 32)
  Const(:accessed, B64(), 64)
  Const(:dirty, B64(), 128)
  Const(:ppn_mask, B64(), 0xfff_ffff_ffff)
  Const(:mprv, B64(), 1 << 17)
  Const(:sum, B64(), 1 << 18)
  Const(:mxr, B64(), 1 << 19)

  Config(:capacity, B32())
  Field(:tlb, Vector(Sv39Entry()))
  Field(:sequence, B64())

  Constructor(entries: B32()) {
    Init(:capacity, entries)
    Validate { Require((capacity > 0) & (capacity <= 0x7fff_ffff), 'invalid TLB size') }
    Body { tlb.resize(capacity) }
  }

  Method(:on_fence, address: B64(), asid: B16(), all_addresses: Bool(), all_asids: Bool()) {
    For(Iter: :i, Init: 0, To: Cast(Int(), capacity)) {
      Let :matches, Bool(), (address & ~tlb[i].offset_mask) == tlb[i].base
      Let :local, Bool(), (tlb[i].asid == asid) & ((tlb[i].pte & global_page) == 0)
      If((all_addresses | matches) & (all_asids | local)) { tlb[i].pte[] = 0 }
    }
  }

  Method(:victim, Ret: B32()) {
    Let :oldest, B32(), 0
    For(Iter: :i, Init: 0, To: Cast(Int(), capacity)) {
      If(tlb[i].pte == 0) { Return Cast(B32(), i) }
      If(tlb[i].last_use < tlb[oldest].last_use) { oldest[] = Cast(B32(), i) }
    }
    Return oldest
  }

  Method(:touch, slot: B32()) {
    sequence[] = sequence + 1
    tlb[slot].last_use[] = sequence
  }

  Method(:allowed, req: Ref(TranslationRequest()), priv: B8(), pte: B64(), Ret: Bool()) {
    If((priv == 0) & ((pte & user_page) == 0)) { Return 0 }
    If((priv == 1) & ((pte & user_page) != 0)) {
      If(req.fetch | ((req.status & sum) == 0)) { Return 0 }
    }
    If(req.fetch) { Return (pte & executable) != 0 }
    If(req.store) { Return (pte & writable) != 0 }
    Return ((pte & readable) != 0) | (((req.status & mxr) != 0) & ((pte & executable) != 0))
  }

  Method(:resolve, req: Ref(TranslationRequest()), pte: B64(), offset_mask: B64()) {
    req.success(((pte >> 10) << 12) | (req.address & offset_mask))
  }

  Method(:lookup, req: Ref(TranslationRequest()), priv: B8(), asid: B16(), Ret: Bool()) {
    For(Iter: :i, Init: 0, To: Cast(Int(), capacity)) {
      Let :pte, B64(), tlb[i].pte
      If((pte != 0) & ((req.address & ~tlb[i].offset_mask) == tlb[i].base) &
         ((tlb[i].asid == asid) | ((pte & global_page) != 0))) {
        If(allowed(req, priv, pte) == 0) {
          req.hit
          req.page_fault
          Return 1
        }
        # Rewalk before the first store so a replaced PTE cannot be dirtied.
        If(req.store & ((pte & dirty) == 0)) {
          tlb[i].pte[] = 0
          Return 0
        }
        touch(i)
        req.hit
        resolve(req, pte, tlb[i].offset_mask)
        Return 1
      }
    }
    Return 0
  }

  Method(:on_request, req: Ref(TranslationRequest()), state: Ref(Sv39Walk())) {
    Let :priv, B8(), req.privilege
    If((req.fetch == 0) & ((req.status & mprv) != 0)) {
      priv[] = Cast(B8(), (req.status >> 11) & 3)
    }
    Let :mode, B64(), req.satp >> 60
    If((priv == 3) | (mode == 0)) {
      req.success(req.address)
      Return()
    }
    Let :upper, B64(), req.address >> 38
    If((mode != 8) | ((upper != 0) & (upper != 0x3ff_ffff))) {
      req.page_fault
      Return()
    }
    Let :asid, B16(), Cast(B16(), req.satp >> 44)
    If(req.functional == 0) {
      If(lookup(req, priv, asid)) { Return() }
      req.miss
    }
    state.priv[] = priv
    state.asid[] = asid
    state.shift[] = 30
    walk_step(req, state, (req.satp & ppn_mask) << 12)
  }

  Method(:walk_step, req: Ref(TranslationRequest()), state: Ref(Sv39Walk()), table: B64()) {
    state.addr[] = table + (((req.address >> state.shift) & 511) << 3)
    req.read64(state.addr)
  }

  Method(:on_pte_read, req: Ref(TranslationRequest()), state: Ref(Sv39Walk()), pte: B64()) {
    # Base Sv39 reserves bits 63:54 and the W=1, R=0 encoding.
    If(((pte & valid) == 0) | ((pte >> 54) != 0) | ((pte & (readable | writable)) == writable)) {
      req.page_fault
      Return()
    }
    Let :table, B64(), (pte >> 10) << 12
    If((pte & (readable | executable)) == 0) {
      If((state.shift == 12) | ((pte & (user_page | accessed | dirty)) != 0)) {
        req.page_fault
        Return()
      }
      state.inherited[] = state.inherited | (pte & global_page)
      state.shift[] = state.shift - 9
      walk_step(req, state, table)
      Return()
    }

    Let :offset_mask, B64(), (Cast(B64(), 1) << state.shift) - 1
    If(((table & offset_mask) != 0) | (allowed(req, state.priv, pte) == 0)) {
      req.page_fault
      Return()
    }
    If(req.functional) {
      resolve(req, pte, offset_mask)
      Return()
    }
    state.pte[] = pte
    state.updated[] = pte | accessed
    If(req.store) { state.updated[] = state.updated | dirty }
    If(state.updated != pte) {
      req.compare_exchange64(state.addr, pte, state.updated)
      Return()
    }
    fill_tlb(req, state)
  }

  Method(:on_pte_updated, req: Ref(TranslationRequest()), state: Ref(Sv39Walk()), observed: B64()) {
    If(observed != state.pte) {
      req.retry
      Return()
    }
    fill_tlb(req, state)
  }

  Method(:fill_tlb, req: Ref(TranslationRequest()), state: Ref(Sv39Walk())) {
    Let :offset_mask, B64(), (Cast(B64(), 1) << state.shift) - 1
    Let :slot, B32(), victim()
    tlb[slot].base[] = req.address & ~offset_mask
    tlb[slot].offset_mask[] = offset_mask
    tlb[slot].pte[] = state.updated | state.inherited
    tlb[slot].asid[] = state.asid
    touch(slot)
    resolve(req, state.pte, offset_mask)
  }
}
