///|
// SSA analysis and construction - corresponds to ssa.c in QBE

///|
// Class enumeration values (match C: Kx=-1, Kw=0, Kl=1, Ks=2, Kd=3)
fn kx() -> Int32 {
  -1
}

///|
// Merge a class into a running class. Returns true if incompatible.
fn clsmerge(pk : Ref[Int32], k : Int32) -> Bool {
  let k1 = pk.val
  if k1 == kx() {
    pk.val = k
    return false
  }
  if (k1 == 0 && k == 1) || (k1 == 1 && k == 0) {
    pk.val = 0
    return false
  }
  k1 != k
}

///|
// Phi class resolution with path compression (C phicls)
fn phicls(t : Int32, tmps : Array[@types.Tmp]) -> Int32 {
  let mut t1 = tmps[t].is_phi
  if t1 == 0 {
    return t
  }
  t1 = phicls(t1, tmps)
  tmps[t].is_phi = t1
  t1
}

///|
// Load size in bytes (shared with every backend, C loadsz).
fn loadsz(i : @types.Ins) -> Int32 {
  i.load_size()
}

///|
// Store size in bytes (shared with every backend, C storesz).
fn storesz(i : @types.Ins) -> Int32 {
  i.store_size()
}

///|
// Fill usage, width, phi, and class information (C filluse)
pub fn filluse(fn_ : @types.Fn) -> Unit raise {
  for t in @types.Tmp0..<fn_.ntmp() {
    let tmp = fn_.tmps[t]
    tmp.ndef = 0
    tmp.nuse = 0
    tmp.bid = -1
    tmp.cls = @types.Kx
    tmp.is_phi = 0
    tmp.width = @types.WFull
    tmp.uses.clear()
  }
  for id in fn_.def_order {
    let b = fn_.blks[id]
    // Phis
    for pi in 0..<b.phi.length() {
      let p = b.phi[pi]
      if !p.to.is_tmp() {
        raise @util.QbeError::Ice("phi to not a tmp")
      }
      let tp = p.to.tmp_val()
      fn_.tmps[tp].bid = id
      fn_.tmps[tp].ndef = fn_.tmps[tp].ndef + 1
      fn_.tmps[tp].cls = p.cls
      let tp1 = phicls(tp, fn_.tmps)
      for a in p.args {
        if a.value.is_tmp() {
          let t = a.value.tmp_val()
          adduse(fn_, t, @types.UPhi, id, pi, 0)
          let t1 = phicls(t, fn_.tmps)
          if t1 != tp1 {
            fn_.tmps[t1].is_phi = tp1
          }
        }
      }
    }
    // Instructions
    for ii in 0..<b.ins.length() {
      let ins = b.ins[ii]
      if !ins.to.is_none() {
        if !ins.to.is_tmp() {
          raise @util.QbeError::Ice("ins to not a tmp")
        }
        let mut w = @types.WFull
        if ins.op.is_par_bh() {
          w = @types.TmpWidth::from_code(
            1 + (ins.op.index() - @types.Parsb.index()),
          )
        }
        if ins.op.is_load() && ins.op != @types.Load {
          w = @types.TmpWidth::from_code(ins.op.load_width_idx())
        }
        if ins.op.is_ext() {
          w = @types.TmpWidth::from_code(ins.op.ext_width_idx())
        }
        // C ssa.c: every integer/float comparison defines a 0/1 value.
        if ins.op.index() >= @types.Ceqw.index() &&
          ins.op.index() <= @types.Cuod.index() {
          w = @types.Wub
        }
        if (w == @types.Wsw || w == @types.Wuw) && ins.cls == @types.Kw {
          w = @types.WFull
        }
        let t = ins.to.tmp_val()
        fn_.tmps[t].width = w
        fn_.tmps[t].bid = id
        fn_.tmps[t].ndef = fn_.tmps[t].ndef + 1
        fn_.tmps[t].cls = ins.cls
      }
      // Extra inline-asm output operands are definitions too (port extension)
      for m in 0..<ins.asm_outputs.length() {
        let out = ins.asm_outputs[m]
        if out.is_tmp() {
          let t = out.tmp_val()
          fn_.tmps[t].bid = id
          fn_.tmps[t].ndef = fn_.tmps[t].ndef + 1
          fn_.tmps[t].cls = ins.asm_classes[m]
          fn_.tmps[t].width = @types.WFull
        }
      }
      for m in 0..<2 {
        let arg = if m == 0 { ins.arg1 } else { ins.arg2 }
        if arg.is_tmp() {
          adduse(fn_, arg.tmp_val(), @types.UIns, id, ii, m)
        }
      }
      // Extra inline-asm operands are uses too; without them a pass is free to
      // delete the instruction that defines one.
      for m in 0..<ins.asm_args.length() {
        let arg = ins.asm_args[m]
        if arg.is_tmp() {
          adduse(fn_, arg.tmp_val(), @types.UIns, id, ii, 2 + m)
        }
      }
    }
    // Jump argument
    if b.jmp.arg.is_tmp() {
      adduse(fn_, b.jmp.arg.tmp_val(), @types.UJmp, id, 0, 0)
    }
  }
}

///|
// Add a use to a temporary's use list
fn adduse(
  fn_ : @types.Fn,
  t : Int32,
  kind : @types.UseKind,
  blk_id : Int32,
  ins_idx : Int32,
  arg_num : Int32,
) -> Unit {
  let tmp = fn_.tmps[t]
  tmp.nuse = tmp.nuse + 1
  tmp.uses.push(@types.Use::{ kind, blk_id, ins_idx, arg_num, })
}
