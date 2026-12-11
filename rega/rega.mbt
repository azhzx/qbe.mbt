///|
// Register allocation - corresponds to rega.c in QBE.
// Depends on rpo, phi, cost, and (obviously) spill.

///|
// Block-local register mapping (C struct RMap).
priv struct RMap {
  t : Array[Int32] // 64 entries
  r : Array[Int32] // 64 entries
  w : Array[Int32] // 64 entries, wait list for unmatched hints
  b : @types.BSet
  mut n : Int32
}

///|
fn rmap_new(nt : Int32) -> RMap {
  RMap::{
    t: Array::make(64, 0),
    r: Array::make(64, 0),
    w: Array::make(64, 0),
    b: @types.BSet::new(nt),
    n: 0,
  }
}

///|
// Copy of the mapping arrays and bitmap (C rcopy: memcpy + bscopy). The bits
// must be copied, not aliased: step 3 mutates beg's bitmap and the end map of
// the same block would otherwise change with it.
fn rcopy(ma : RMap, mb : RMap) -> Unit {
  for i in 0..<64 {
    ma.t[i] = mb.t[i]
    ma.r[i] = mb.r[i]
    ma.w[i] = mb.w[i]
  }
  ma.n = mb.n
  ma.b.copy_from(mb.b)
}

///|
priv struct RState {
  fn_ : @types.Fn
  buf : Array[@types.Ins]
  mut regu : UInt64
  pm : Array[PmEntry]
  mut npm : Int32
  mut cur_loop : Int32
  mut stmov : Int32
  mut stblk : Int32
}

///|
priv struct PmEntry {
  src : @types.Ref
  dst : @types.Ref
  cls : @types.Class
}

///|
// The register hint of a temporary (C hint(), through phicls).
fn hint(st : RState, t : Int32) -> Int32 {
  st.fn_.tmps[@types.phicls(t, st.fn_.tmps)].hint.r
}

///|
fn sethint(st : RState, t : Int32, r : Int32) -> Unit {
  let pc = @types.phicls(t, st.fn_.tmps)
  if st.fn_.tmps[pc].hint.r == -1 || st.fn_.tmps[pc].hint.w > st.cur_loop {
    st.fn_.tmps[pc].hint.r = r
    st.fn_.tmps[pc].hint.w = st.cur_loop
    st.fn_.tmps[t].visit = -1
  }
}

///|
fn r_emit(
  st : RState,
  op : @types.Op,
  k : @types.Class,
  to : @types.Ref,
  a0 : @types.Ref,
  a1 : @types.Ref,
) -> Unit {
  st.buf.push(@types.Ins::new(op, k, to, a0, a1))
}

///|
fn r_emiti(st : RState, i : @types.Ins) -> Unit {
  st.buf.push(i)
}

///|
fn emit_block(st : RState) -> Array[@types.Ins] {
  let r : Array[@types.Ins] = []
  for k in (st.buf.length() - 1)>=..0 {
    r.push(st.buf[k])
  }
  r
}

///|
fn rfind(m : RMap, t : Int32) -> Int32 {
  for i in 0..<m.n {
    if m.t[i] == t {
      return m.r[i]
    }
  }
  -1
}

///|
fn rref(st : RState, m : RMap, t : Int32) -> @types.Ref {
  let r = rfind(m, t)
  if r == -1 {
    let s = st.fn_.tmps[t].slot
    @types.Ref::slot(s)
  } else {
    @types.Ref::tmp(r)
  }
}

///|
fn radd(st : RState, m : RMap, t : Int32, r : Int32) -> Unit {
  m.b.set(t)
  m.b.set(r)
  m.t[m.n] = t
  m.r[m.n] = r
  m.n = m.n + 1
  st.regu = st.regu | (1UL << r)
}

///|
fn ralloctry(st : RState, m : RMap, t : Int32, try_ : Bool) -> @types.Ref raise {
  if t < @types.Tmp0 {
    return @types.Ref::tmp(t)
  }
  if m.b.has(t) {
    let r = rfind(m, t)
    return @types.Ref::tmp(r)
  }
  let mut r = st.fn_.tmps[t].visit
  if r == -1 || m.b.has(r) {
    r = hint(st, t)
  }
  if r == -1 || m.b.has(r) {
    if try_ {
      return @types.Ref::none()
    }
    let mut regs = st.fn_.tmps[@types.phicls(t, st.fn_.tmps)].hint.m
    regs = regs | m.b.bits[0]
    let r0 = if st.fn_.tmps[t].cls.base() == 0 {
      @types.target_cfg.gpr_base
    } else {
      @types.target_cfg.fpr_base
    }
    let r1 = r0 +
      (if st.fn_.tmps[t].cls.base() == 0 {
        @types.target_cfg.ngpr
      } else {
        @types.target_cfg.nfpr
      })
    let mut found = -1
    for rr in r0..<r1 {
      if (regs & (1UL << rr)) == 0 {
        found = rr
        break
      }
    }
    if found < 0 {
      for rr in r0..<r1 {
        if !m.b.has(rr) {
          found = rr
          break
        }
      }
    }
    if found < 0 {
      raise @util.QbeError::Ice("no more regs")
    }
    r = found
  }
  radd(st, m, t, r)
  sethint(st, t, r)
  st.fn_.tmps[t].visit = r
  // Remember the final home of the value so debug info can describe variables.
  st.fn_.tmps[t].reg = r
  let h = hint(st, t)
  if h != -1 && h != r {
    m.w[h] = t
  }
  @types.Ref::tmp(r)
}

///|
fn ralloc(st : RState, m : RMap, t : Int32) -> @types.Ref raise {
  ralloctry(st, m, t, false)
}

///|
fn rfree(_st : RState, m : RMap, t : Int32) -> Int32 {
  if !m.b.has(t) {
    return -1
  }
  let mut i = 0
  while m.t[i] != t {
    i = i + 1
  }
  let r = m.r[i]
  m.b.clr(t)
  m.b.clr(r)
  m.n = m.n - 1
  while i < m.n {
    m.t[i] = m.t[i + 1]
    m.r[i] = m.r[i + 1]
    i = i + 1
  }
  r
}

///|
fn isreg(r : @types.Ref) -> Bool {
  r.is_tmp() && r.tmp_val() < @types.Tmp0
}

///|
fn is_regcpy(i : @types.Ins) -> Bool {
  i.op == @types.Copy && isreg(i.arg1)
}

///|
fn pmadd(
  st : RState,
  src : @types.Ref,
  dst : @types.Ref,
  k : @types.Class,
) -> Unit {
  st.pm[st.npm] = PmEntry::{ src, dst, cls: k, }
  st.npm = st.npm + 1
}

///|
// Parallel move states (C enum PMStat).
const TOMOVE = 0

///|
const MOVING = 1

///|
const MOVED = 2

///|
fn pmrec(
  st : RState,
  status : Array[Int32],
  i : Int32,
  k : @ref.Ref[Int32],
) -> Int32 {
  if st.pm[i].src.eq(st.pm[i].dst) {
    status[i] = MOVED
    return -1
  }
  k.val = k.val | st.pm[i].cls.code()
  let mut j = 0
  while j < st.npm {
    if st.pm[j].dst.eq(st.pm[i].src) {
      break
    }
    j = j + 1
  }
  let mut c = 0
  if j == st.npm {
    status[i] = MOVED
    r_emit(
      st,
      @types.Copy,
      st.pm[i].cls,
      st.pm[i].dst,
      st.pm[i].src,
      @types.Ref::none(),
    )
    return -1
  } else {
    match status[j] {
      MOVING => {
        c = j
        r_emit(
          st,
          @types.Swap,
          @types.Class::from_code(k.val),
          @types.Ref::none(),
          st.pm[i].src,
          st.pm[i].dst,
        )
      }
      TOMOVE => {
        status[i] = MOVING
        c = pmrec(st, status, j, k)
        if c == i {
          c = -1
        } else if c != -1 {
          r_emit(
            st,
            @types.Swap,
            @types.Class::from_code(k.val),
            @types.Ref::none(),
            st.pm[i].src,
            st.pm[i].dst,
          )
        } else {
          r_emit(
            st,
            @types.Copy,
            st.pm[i].cls,
            st.pm[i].dst,
            st.pm[i].src,
            @types.Ref::none(),
          )
        }
      }
      MOVED => {
        r_emit(
          st,
          @types.Copy,
          st.pm[i].cls,
          st.pm[i].dst,
          st.pm[i].src,
          @types.Ref::none(),
        )
        c = -1
      }
      _ => abort("invalid pm status")
    }
  }
  status[i] = MOVED
  c
}

///|
fn pmgen(st : RState) -> Unit {
  let status : Array[Int32] = Array::make(st.npm, TOMOVE)
  for i in 0..<st.npm {
    if status[i] == TOMOVE {
      ignore(pmrec(st, status, i, @ref.new(st.pm[i].cls.code())))
    }
  }
}

///|
fn r_move(st : RState, r : Int32, to : @types.Ref, m : RMap) -> Unit raise {
  if to.is_tmp() {
    ignore(rfree(st, m, to.tmp_val()))
  }
  if m.b.has(r) {
    let mut n = 0
    while m.r[n] != r {
      n = n + 1
    }
    let t = m.t[n]
    ignore(rfree(st, m, t))
    m.b.set(r)
    ignore(ralloc(st, m, t))
    m.b.clr(r)
  }
  let t = if to.is_none() { r } else { to.tmp_val() }
  radd(st, m, t, r)
}

///|
// Process a run of consecutive copy-from-register instructions in rega
// (C dopm in rega.c). Returns the index of the first copy in the run.
fn rega_dopm(st : RState, b : @types.Blk, i : Int32, m : RMap) -> Int32 raise {
  let m0 = rmap_new(st.fn_.ntmp())
  for z in 0..<64 {
    m0.t[z] = m.t[z]
    m0.r[z] = m.r[z]
  }
  m0.n = m.n
  let i1 = i + 1
  let mut idx = i + 1
  while true {
    idx = idx - 1
    r_move(st, b.ins[idx].arg1.tmp_val(), b.ins[idx].to, m)
    if idx != 0 && is_regcpy(b.ins[idx - 1]) {
      continue
    } else {
      break
    }
  }
  if idx != 0 && b.ins[idx - 1].op == @types.Call {
    let rr = @types.target_retregs(b.ins[idx - 1].arg2)
    let def = rr.0 | @types.target_cfg.rglob_mask
    for z in 0..<@types.target_cfg.rsave.length() {
      if (def & (1UL << @types.target_cfg.rsave[z])) == 0 {
        r_move(st, @types.target_cfg.rsave[z], @types.Ref::none(), m)
      }
    }
  }
  st.npm = 0
  for n in 0..<m.n {
    let t = m.t[n]
    let s = st.fn_.tmps[t].slot
    let r1 = m.r[n]
    let r = rfind(m0, t)
    if r != -1 {
      pmadd(st, @types.Ref::tmp(r1), @types.Ref::tmp(r), st.fn_.tmps[t].cls)
    } else if s != -1 {
      pmadd(st, @types.Ref::tmp(r1), @types.Ref::slot(s), st.fn_.tmps[t].cls)
    }
  }
  for ip in idx..<i1 {
    if !b.ins[ip].to.is_none() {
      ignore(rfree(st, m, b.ins[ip].to.tmp_val()))
    }
    let r = b.ins[ip].arg1.tmp_val()
    if rfind(m, r) == -1 {
      radd(st, m, r, r)
    }
  }
  pmgen(st)
  idx
}

///|
// Priority of a ref for the argument allocation list (C prio1).
fn prio1(st : RState, r1 : @types.Ref, r2 : @types.Ref) -> Bool {
  ignore(r2)
  hint(st, r1.tmp_val()) != -1
}

///|
// Insert a ref-slot into the priority list (C insert).
fn insert(
  st : RState,
  slot : (Int32, Int32, Int32),
  rs : Array[(Int32, Int32, Int32)],
  p : Int32,
) -> Unit {
  rs[p] = slot
  let mut i = p
  while i > 0 {
    i = i - 1
    let rr = read_slot(st, rs[i])
    if prio1(st, read_slot(st, slot), rr) {
      rs[i + 1] = rs[i]
      rs[i] = slot
    } else {
      break
    }
  }
}

///|
// Read the current Ref at a ref-slot: (kind, idx1, idx2) where kind 0 is a
// buffer ins argument (idx1=buf index, idx2=0/1 for arg1/arg2), kind 1 is a
// mem base, kind 2 is a mem index.
fn read_slot(st : RState, s : (Int32, Int32, Int32)) -> @types.Ref {
  if s.0 == 0 {
    if s.2 == 0 {
      st.buf[s.1].arg1
    } else {
      st.buf[s.1].arg2
    }
  } else if s.0 == 1 {
    st.fn_.mems[s.1].base
  } else if s.0 == 3 {
    st.buf[s.1].asm_args[s.2]
  } else {
    st.fn_.mems[s.1].index
  }
}

///|
fn write_slot(st : RState, s : (Int32, Int32, Int32), r : @types.Ref) -> Unit {
  if s.0 == 0 {
    if s.2 == 0 {
      st.buf[s.1].arg1 = r
    } else {
      st.buf[s.1].arg2 = r
    }
  } else if s.0 == 1 {
    st.fn_.mems[s.1].base = r
  } else if s.0 == 3 {
    st.buf[s.1].asm_args[s.2] = r
  } else {
    st.fn_.mems[s.1].index = r
  }
}

///|
// The default case of the doblk switch (C default in doblk): free the
// destination's register and rewrite the buffer ins. Returns the freed
// register, or -1 if the ins has no live-out effect, or -2 if the ins is dead.
fn doblk_def(st : RState, cur : RMap, last : Int32) -> Int32 {
  let ins = st.buf[last]
  if ins.asm_outputs.length() > 0 {
    let mut first = -1
    for j in 0..<ins.asm_outputs.length() {
      let out = ins.asm_outputs[j]
      if out.is_tmp() {
        let r = out.tmp_val()
        if r < @types.Tmp0 && (@types.target_cfg.rglob_mask & (1UL << r)) != 0 {
          continue
        }
        let rf = rfree(st, cur, r)
        if rf == -1 || rf == -2 {
          continue
        }
        ins.asm_outputs[j] = @types.Ref::tmp(rf)
        if first == -1 {
          first = rf
        }
      }
    }
    return first
  }
  if !ins.to.is_none() {
    let r = ins.to.tmp_val()
    if r < @types.Tmp0 && (@types.target_cfg.rglob_mask & (1UL << r)) != 0 {
      return -1
    }
    let rf = rfree(st, cur, r)
    if rf == -1 {
      return -2
    }
    ins.to = @types.Ref::tmp(rf)
    rf
  } else {
    -1
  }
}

///|
// Allocate registers for one block (C doblk).
fn doblk(st : RState, b : @types.Blk, cur : RMap) -> Unit raise {
  if b.jmp.arg.is_tmp() {
    b.jmp.arg = ralloc(st, cur, b.jmp.arg.tmp_val())
  }
  st.buf.clear()
  let mut i1 = b.ins.length()
  while i1 > 0 {
    i1 = i1 - 1
    r_emiti(st, b.ins[i1])
    let last = st.buf.length() - 1
    let ins = st.buf[last]
    let mut rf = -1
    if ins.op == @types.Call {
      let ar = @types.target_argregs(ins.arg2)
      let rs = ar.0 | @types.target_cfg.rglob_mask
      for z in 0..<@types.target_cfg.rsave.length() {
        if (rs & (1UL << @types.target_cfg.rsave[z])) == 0 {
          ignore(rfree(st, cur, @types.target_cfg.rsave[z]))
        }
      }
    } else {
      if ins.op == @types.Copy {
        if is_regcpy(ins) {
          ignore(st.buf.pop())
          i1 = rega_dopm(st, b, i1, cur)
          st.stmov = st.stmov + (st.buf.length() - last)
          continue
        }
        if isreg(ins.to) && ins.arg1.is_tmp() {
          sethint(st, ins.arg1.tmp_val(), ins.to.tmp_val())
        }
      }
      let rr = doblk_def(st, cur, last)
      if rr == -2 {
        ignore(st.buf.pop())
        continue
      }
      rf = rr
    }
    // collect and prioritize arguments
    // 2 regular operands, two mem slots, and every extra asm operand.
    let ra : Array[(Int32, Int32, Int32)] = Array::make(16, (0, 0, 0))
    let mut nr = 0
    for x in 0..<2 {
      let arg = if x == 0 { st.buf[last].arg1 } else { st.buf[last].arg2 }
      match arg {
        @types.RMem(mi) => {
          let m = st.fn_.mems[mi]
          if m.base.is_tmp() {
            insert(st, (1, mi, 0), ra, nr)
            nr = nr + 1
          }
          if m.index.is_tmp() {
            insert(st, (2, mi, 0), ra, nr)
            nr = nr + 1
          }
        }
        @types.RTmp(_) => {
          insert(st, (0, last, x), ra, nr)
          nr = nr + 1
        }
        _ => ()
      }
    }
    for x in 0..<st.buf[last].asm_args.length() {
      if st.buf[last].asm_args[x].is_tmp() {
        insert(st, (3, last, x), ra, nr)
        nr = nr + 1
      }
    }
    for z in 0..<nr {
      let slot = ra[z]
      let v = read_slot(st, slot)
      write_slot(st, slot, ralloc(st, cur, v.tmp_val()))
    }
    // Drop a copy that became a self-move after allocation (C rega.c:
    // if (i->op == Ocopy && req(i->to, i->arg[0])) curi++).
    if st.buf[last].op == @types.Copy && st.buf[last].to.eq(st.buf[last].arg1) {
      ignore(st.buf.pop())
      continue
    }
    // try to change the register of a hinted temporary if rf is available
    //
    // A landing pad is entered with the exception object in x0, before any
    // instruction of the block runs. The hinted-copy rewrite below emits a
    // copy immediately before the current instruction (buffers are reversed
    // on emission), and that copy can write x0 -- clobbering the exception
    // object before the landingpad reads it. Never insert anything before a
    // landingpad.
    if rf != -1 && ins.op != @types.Landingpad {
      let t = cur.w[rf]
      if t != 0 {
        if !cur.b.has(rf) && hint(st, t) == rf {
          let rt = rfree(st, cur, t)
          if rt != -1 {
            st.fn_.tmps[t].visit = -1
            ignore(ralloc(st, cur, t))
            r_emit(
              st,
              @types.Copy,
              st.fn_.tmps[t].cls,
              @types.Ref::tmp(rt),
              @types.Ref::tmp(rf),
              @types.Ref::none(),
            )
            st.stmov = st.stmov + 1
            cur.w[rf] = 0
            for z in 0..<nr {
              let slot = ra[z]
              if read_slot(st, slot).eq(@types.Ref::tmp(rt)) {
                write_slot(st, slot, @types.Ref::tmp(rf))
              }
            }
          }
        }
      }
    }
  }
  let nb = emit_block(st)
  // A landing pad is entered by the platform unwinder with the exception
  // object in x0, before the first instruction of the block executes. The
  // register allocator may schedule a copy in front of it (the copy can even
  // write x0), so force the landingpad to be the first instruction.
  let mut lp = -1
  for k in 0..<nb.length() {
    if nb[k].op == @types.Landingpad {
      lp = k
      break
    }
  }
  if lp > 0 {
    let lpi = nb.remove(lp)
    nb.insert(0, lpi)
  }
  b.ins.clear()
  for x in nb {
    b.ins.push(x)
  }
}

///|
// qsort comparison for carve: peel loop nests from inside out.
// Unlike scmp and tcmp, this one is a total order on distinct blocks: ties on
// loop_depth fall back to rpo_id, which fillrpo makes unique, so it never
// returns 0 and the stability of the sort cannot be observed. That is why the
// sort_by below is safe where the other two sorts are not.
fn carve_cmp(st : RState, a : Int32, b : Int32) -> Int32 {
  let ba = st.fn_.blks[a]
  let bb = st.fn_.blks[b]
  if ba.loop_depth == bb.loop_depth {
    if ba.rpo_id > bb.rpo_id {
      -1
    } else if ba.rpo_id < bb.rpo_id {
      1
    } else {
      0
    }
  } else if ba.loop_depth > bb.loop_depth {
    -1
  } else {
    1
  }
}

///|
// Comparison to order temporaries for allocation at the end of blocks.
fn prio2(st : RState, t1 : Int32, t2 : Int32) -> Int32 {
  if (st.fn_.tmps[t1].visit ^ st.fn_.tmps[t2].visit) < 0 {
    return if st.fn_.tmps[t1].visit != -1 { 1 } else { -1 }
  }
  if (hint(st, t1) ^ hint(st, t2)) < 0 {
    return if hint(st, t1) != -1 { 1 } else { -1 }
  }
  st.fn_.tmps[t1].cost - st.fn_.tmps[t2].cost
}

///|
// Register allocation (C rega). Returns the -dR debug text (empty when
// print_dbg is false).
pub fn rega(
  fn_ : @types.Fn,
  print_dbg : Bool,
  interner : @util.Interner,
  all_typs : Array[@types.Typ],
) -> String raise {
  let st = RState::{
    fn_,
    buf: [],
    regu: 0,
    pm: Array::make(64, PmEntry::{
      src: @types.Ref::none(),
      dst: @types.Ref::none(),
      cls: @types.Kx,
    }),
    npm: 0,
    cur_loop: 0,
    stmov: 0,
    stblk: 0,
  }
  let nblk = fn_.rpo.length()
  let end : Array[RMap] = []
  let beg : Array[RMap] = []
  for _ in 0..<nblk {
    end.push(rmap_new(fn_.ntmp()))
    beg.push(rmap_new(fn_.ntmp()))
  }

  // 1. setup
  st.cur_loop = 2147483647
  for t in 0..<fn_.tmps.length() {
    fn_.tmps[t].hint.r = if t < @types.Tmp0 { t } else { -1 }
    fn_.tmps[t].hint.w = st.cur_loop
    fn_.tmps[t].visit = -1
    fn_.tmps[t].reg = -1
  }
  // sort blocks by loop nesting (C carve)
  let blk : Array[Int32] = []
  for id in fn_.def_order {
    blk.push(id)
  }
  blk.sort_by(fn(a, b) { carve_cmp(st, a, b) })
  // hint the leading copy chain of the start block
  for idx in 0..<fn_.blks[fn_.start_id].ins.length() {
    let i = fn_.blks[fn_.start_id].ins[idx]
    if i.op != @types.Copy || !isreg(i.arg1) {
      break
    } else {
      sethint(st, i.to.tmp_val(), i.arg1.tmp_val())
    }
  }

  // 2. assign registers
  for z in 0..<nblk {
    let b = fn_.blks[blk[z]]
    let n = b.rpo_id
    st.cur_loop = b.loop_depth
    let cur = rmap_new(fn_.ntmp())
    // sort out-set temps by priority (C prio2 insertion sort)
    let rl : Array[Int32] = Array::make(64, 0)
    let mut x = 0
    b.out_set
    .unwrap()
    .each_from(@types.Tmp0, t => {
      rl[x] = t
      let mut j = x
      x = x + 1
      while j > 0 {
        j = j - 1
        if prio2(st, t, rl[j]) > 0 {
          rl[j + 1] = rl[j]
          rl[j] = t
        } else {
          break
        }
      }
    })
    // registers live-out are mapped to themselves (C rega.c section 2,
    // before allocation)
    for r in 0..<@types.Tmp0 {
      if b.out_set.unwrap().has(r) {
        radd(st, cur, r, r)
      }
    }
    for j in 0..<x {
      ignore(ralloctry(st, cur, rl[j], true))
    }
    for j in 0..<x {
      ignore(ralloc(st, cur, rl[j]))
    }
    rcopy(end[n], cur)
    doblk(st, b, cur)
    b.in_set.unwrap().copy_from(cur.b)
    for p in b.phi {
      if p.to.is_tmp() {
        b.in_set.unwrap().clr(p.to.tmp_val())
      }
    }
    rcopy(beg[n], cur)
  }

  // 3. emit copies shared by multiple edges to the same block
  for id in fn_.def_order {
    let s = fn_.blks[id]
    if s.npred <= 1 {
      continue
    }
    let m = beg[s.rpo_id]
    // rl maps a register live at the beginning of s to the one used in all
    // predecessors (if any, -1 otherwise)
    let rl : Array[Int32] = Array::make(64, 0)
    for p in s.phi {
      // C rega.c: only a phi whose destination is still a temporary takes
      // part in this step (a slot destination is already materialised).
      if !p.to.is_tmp() {
        continue
      }
      let r = rfind(m, p.to.tmp_val())
      if r == -1 {
        continue
      }
      for a in p.args {
        let b = a.blk_id
        let src = a.value
        if !src.is_tmp() {
          continue
        }
        let xx = rfind(end[fn_.blks[b].rpo_id], src.tmp_val())
        if xx != -1 {
          if rl[r] == 0 || rl[r] == xx {
            rl[r] = xx
          } else {
            rl[r] = -1
          }
        }
      }
      if rl[r] == 0 {
        rl[r] = -1
      }
    }
    for j in 0..<m.n {
      let t = m.t[j]
      let r = m.r[j]
      if rl[r] != 0 || t < @types.Tmp0 {
        continue
      }
      for bp in 0..<s.npred {
        let xx = rfind(end[fn_.blks[s.pred[bp]].rpo_id], t)
        if xx != -1 {
          if rl[r] == 0 || rl[r] == xx {
            rl[r] = xx
          } else {
            rl[r] = -1
          }
        }
      }
    }
    st.npm = 0
    for j in 0..<m.n {
      let t = m.t[j]
      let r = m.r[j]
      let xx = rl[r]
      if xx > 0 && !m.b.has(xx) {
        pmadd(st, @types.Ref::tmp(xx), @types.Ref::tmp(r), fn_.tmps[t].cls)
        m.r[j] = xx
        m.b.set(xx)
      }
    }
    st.buf.clear()
    pmgen(st)
    let nb = emit_block(st)
    if nb.length() == 0 {
      continue
    }
    st.stmov = st.stmov + nb.length()
    let new_ins : Array[@types.Ins] = []
    for xi in nb {
      new_ins.push(xi)
    }
    for xi in s.ins {
      new_ins.push(xi)
    }
    s.ins.clear()
    for xi in new_ins {
      s.ins.push(xi)
    }
  }

  // 4. emit remaining copies in new blocks
  let blist : Array[Int32] = []
  let nblocks0 = fn_.def_order.length()
  for bi in 0..<nblocks0 {
    let b_id = fn_.def_order[bi]
    let b = fn_.blks[b_id]
    for succ_idx in 0..<2 {
      let sp = if succ_idx == 0 { b.jmp.s1 } else { b.jmp.s2 }
      if sp < 0 {
        continue
      }
      let s = fn_.blks[sp]
      st.npm = 0
      for p in s.phi {
        let mut dst = p.to
        if dst.is_tmp() {
          let r = rfind(beg[s.rpo_id], dst.tmp_val())
          if r == -1 {
            continue
          }
          dst = @types.Ref::tmp(r)
        }
        let mut u = 0
        while p.args[u].blk_id != b_id {
          u = u + 1
        }
        let mut src = p.args[u].value
        if src.is_tmp() {
          src = rref(st, end[fn_.blks[b_id].rpo_id], src.tmp_val())
        }
        pmadd(st, src, dst, p.cls)
      }
      s.in_set
      .unwrap()
      .each_from(@types.Tmp0, t => {
        let src = rref(st, end[fn_.blks[b_id].rpo_id], t)
        let dst = rref(st, beg[s.rpo_id], t)
        pmadd(st, src, dst, fn_.tmps[t].cls)
      })
      st.buf.clear()
      pmgen(st)
      let nb = emit_block(st)
      if nb.length() == 0 {
        continue
      }
      let bn_id = fn_.add_blk(b.name + "_" + s.name)
      let bn = fn_.blks[bn_id]
      bn.loop_depth = (b.loop_depth + s.loop_depth) / 2
      bn.ins.clear()
      for xi in nb {
        bn.ins.push(xi)
      }
      bn.jmp.kind = @types.Jjmp
      bn.jmp.s1 = sp
      blist.push(bn_id)
      st.stmov = st.stmov + nb.length()
      st.stblk = st.stblk + 1
      if succ_idx == 0 {
        b.jmp.s1 = bn_id
      } else {
        b.jmp.s2 = bn_id
      }
    }
  }
  // append the new blocks at the end of the link chain (in reverse
  // creation order, as the C prepends to blist)
  for k in (blist.length() - 1)>=..0 {
    fn_.def_order.push(blist[k])
  }
  for id in fn_.def_order {
    fn_.blks[id].phi.clear()
  }
  fn_.reg = st.regu

  if print_dbg {
    let sb = StringBuilder::StringBuilder()
    sb.write_string("\n> Register mappings:\n")
    for n in 0..<nblk {
      let b = fn_.rpo[n]
      sb.write_string("\t")
      sb.write_string(@util.lpad(fn_.blks[b].name, 10))
      sb.write_string(" beg")
      sb.write_string(mdump(st, beg[n]))
      sb.write_string("\t           end")
      sb.write_string(mdump(st, end[n]))
    }
    sb.write_string("\n")
    sb.write_string("\n> Register allocation statistics:\n")
    sb.write_string("\tnew moves:  ")
    sb.write_string(st.stmov.to_string())
    sb.write_string("\n")
    sb.write_string("\tnew blocks: ")
    sb.write_string(st.stblk.to_string())
    sb.write_string("\n")
    sb.write_string("\n> After register allocation:\n")
    sb.write_string(@parser.printfn(fn_, interner, all_typs))
    sb.write_string("\n")
    sb.to_string()
  } else {
    ""
  }
}

///|
// Dump the register mapping of a block (C mdump).
fn mdump(st : RState, m : RMap) -> String {
  let sb = StringBuilder::StringBuilder()
  for i in 0..<m.n {
    if m.t[i] >= @types.Tmp0 {
      sb.write_string(" (")
      sb.write_string(st.fn_.tmps[m.t[i]].name)
      sb.write_string(", R")
      sb.write_string(m.r[i].to_string())
      sb.write_string(")")
    }
  }
  sb.write_string("\n")
  sb.to_string()
}
