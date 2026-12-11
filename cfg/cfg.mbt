///|
// CFG analysis package - corresponds to cfg.c in QBE
// Provides: fillpreds, fillrpo, filldom, fillfron, fillloop, simpljmp

///|
// Landing-pad blocks of the unwindable calls in one block (port extension),
// without duplicates and without the blocks the jump already targets.
fn unwind_targets(b : @types.Blk, s1 : Int32, s2 : Int32) -> Array[Int32] {
  let out : Array[Int32] = []
  for ins in b.ins {
    if ins.op == @types.Call && ins.unwind >= 0 {
      let lp = ins.unwind
      if lp != s1 && lp != s2 && !out.contains(lp) {
        out.push(lp)
      }
    }
  }
  out
}

///|
// Blocks that some call unwinds to (port extension: unwind landing pads).
pub fn lp_blocks(f : @types.Fn) -> Array[Bool] {
  let lp : Array[Bool] = Array::make(f.blks.length(), false)
  for id in f.def_order {
    for ins in f.blks[id].ins {
      if ins.op == @types.Call && ins.unwind >= 0 && ins.unwind < lp.length() {
        lp[ins.unwind] = true
      }
    }
  }
  lp
}

///|
// Whether block b has a call that unwinds to landing pad target.
fn block_unwinds_to(b : @types.Blk, target : Int32) -> Bool {
  for ins in b.ins {
    if ins.op == @types.Call && ins.unwind == target {
      return true
    }
  }
  false
}

///|
// Fill predecessor information for all blocks in a function (C fillpreds).
pub fn fillpreds(f : @types.Fn) -> Unit {
  // The iteration order is the link chain (def_order); when it has not been
  // built yet (unit tests), fall back to all blocks.
  let chain : Array[Int32] = if f.def_order.length() == 0 {
    let a : Array[Int32] = []
    for i in 0..<f.blks.length() {
      a.push(i)
    }
    a
  } else {
    f.def_order
  }
  // Reset predecessors for all blocks
  for i in 0..<f.blks.length() {
    f.blks[i].pred.clear()
    f.blks[i].npred = 0
  }
  // Count predecessors for each successor
  for i in 0..<chain.length() {
    let b = f.blks[chain[i]]
    let s1 = b.jmp.s1
    let s2 = b.jmp.s2
    if s1 >= 0 && s1 < f.blks.length() {
      f.blks[s1].npred = f.blks[s1].npred + 1
    }
    if s2 >= 0 && s2 < f.blks.length() && s2 != s1 {
      f.blks[s2].npred = f.blks[s2].npred + 1
    }
    // Port extension: an unwind landing pad is a second successor of the block
    // that calls, exactly like an invoke in LLVM. It must appear here or the
    // block would have no dominator and ssa construction would never rename its
    // definitions (ssacheck then rejects the landingpad temp as undefined).
    for lp in unwind_targets(b, s1, s2) {
      f.blks[lp].npred = f.blks[lp].npred + 1
    }
  }
  // Add predecessor entries
  for i in 0..<chain.length() {
    let b = f.blks[chain[i]]
    let s1 = b.jmp.s1
    let s2 = b.jmp.s2
    if s1 >= 0 && s1 < f.blks.length() {
      f.blks[s1].pred.push(chain[i])
    }
    if s2 >= 0 && s2 < f.blks.length() && s2 != s1 {
      f.blks[s2].pred.push(chain[i])
    }
    for lp in unwind_targets(b, s1, s2) {
      f.blks[lp].pred.push(chain[i])
    }
  }
}

///|
// DFS post-order traversal for RPO computation (C rporec: visits s1 before
// s2, swapping them when s1 is more deeply nested in loops).
fn rpo_dfs(f : @types.Fn, blk_id : Int32, post_order : Array[Int32]) -> Unit {
  if blk_id < 0 || blk_id >= f.blks.length() {
    return
  }
  let b = f.blks[blk_id]
  // -1 = unvisited, -2 = visiting, >=0 = visited
  if b.rpo_id != -1 {
    return
  }
  f.blks[blk_id].rpo_id = -2 // mark as visiting
  let mut s1 = b.jmp.s1
  let mut s2 = b.jmp.s2
  if s1 >= 0 && s2 >= 0 && s1 != s2 {
    if f.blks[s1].loop_depth > f.blks[s2].loop_depth {
      let t = s1
      s1 = s2
      s2 = t
    }
  }
  if s1 >= 0 {
    rpo_dfs(f, s1, post_order)
  }
  if s2 >= 0 && s2 != s1 {
    rpo_dfs(f, s2, post_order)
  }
  // Port extension: a landing-pad block is entered by the unwinder, not by a
  // jump, so nothing in the jump graph reaches it. Walk the unwind targets too,
  // otherwise fillrpo deletes the landing pad (and its cleanup code) as
  // unreachable. They are deliberately not added to the predecessor lists: no
  // value flows from the call block into a landing pad.
  for ins in b.ins {
    if ins.op == @types.Call && ins.unwind >= 0 {
      rpo_dfs(f, ins.unwind, post_order)
    }
  }
  post_order.push(blk_id)
}

///|
// Remove one phi argument supplied by a deleted predecessor (C edgedel).
fn remove_phi_arg(f : @types.Fn, succ : Int32, dead : Int32) -> Unit {
  for pi in 0..<f.blks[succ].phi.length() {
    let p = f.blks[succ].phi[pi]
    let mut i = 0
    while i < p.args.length() {
      if p.args[i].blk_id == dead {
        let _ = p.args.remove(i)
      } else {
        i = i + 1
      }
    }
  }
}

///|
// Delete the edge from block bs to successor succ (C edgedel in cfg.c).
// Clears the successor pointer, then removes bs from succ's phi args and
// predecessor list (unless the edge is doubled: bs jumps to succ twice).
pub fn edgedel(f : @types.Fn, bs : Int32, succ : Int32) -> Unit {
  let b = f.blks[bs]
  let mult = 1 + (if b.jmp.s1 == b.jmp.s2 && b.jmp.s1 >= 0 { 1 } else { 0 })
  if b.jmp.s1 == succ {
    b.jmp.s1 = -1
  } else if b.jmp.s2 == succ {
    b.jmp.s2 = -1
  }
  if succ < 0 || mult > 1 {
    return
  }
  remove_phi_arg(f, succ, bs)
  let preds = f.blks[succ].pred
  let mut i = 0
  while i < preds.length() {
    if preds[i] == bs {
      let _ = preds.remove(i)
      f.blks[succ].npred = f.blks[succ].npred - 1
    } else {
      i = i + 1
    }
  }
}

///|
// Fill reverse post-order information.
// Computes f.rpo (array of block ids in RPO), sets b.rpo_id for each reachable
// block, and drops unreachable blocks (as fillrpo() in cfg.c does: it removes
// blocks that the DFS from start cannot reach).
pub fn fillrpo(f : @types.Fn) -> Unit {
  // Reset rpo_id for all blocks
  for i in 0..<f.blks.length() {
    f.blks[i].rpo_id = -1
  }
  // DFS post-order from start block
  let post_order : Array[Int32] = []
  rpo_dfs(f, f.start_id, post_order)
  // Build RPO array (reverse of post-order)
  f.rpo.clear()
  for i in (post_order.length() - 1)>=..0 {
    let blk_id = post_order[i]
    f.blks[blk_id].rpo_id = f.rpo.length()
    f.rpo.push(blk_id)
  }
  // Drop unreachable blocks: they keep rpo_id == -1.  This mirrors cfg.c,
  // which deletes b->id == -1u blocks from the start link list.
  let new_def : Array[Int32] = []
  for id in f.def_order {
    if f.blks[id].rpo_id >= 0 {
      new_def.push(id)
    } else {
      let b = f.blks[id]
      let s1 = b.jmp.s1
      let s2 = b.jmp.s2
      if s1 >= 0 {
        remove_phi_arg(f, s1, id)
      }
      if s2 >= 0 && s2 != s1 {
        remove_phi_arg(f, s2, id)
      }
    }
  }
  f.def_order.clear()
  for id in new_def {
    f.def_order.push(id)
  }
}

///|
// Drop phi arguments that refer to blocks which are no longer predecessors
// (C cfg.c fixphis). Passes such as GVN rewrite terminators without touching
// phi lists, so without this step a phi keeps an argument for an edge that no
// longer exists; that stale argument then misleads GVN/GCM and the -d dumps.
pub fn fixphis(f : @types.Fn) -> Unit raise {
  let chain : Array[Int32] = if f.def_order.length() == 0 {
    let a : Array[Int32] = []
    for i in 0..<f.blks.length() {
      a.push(i)
    }
    a
  } else {
    f.def_order
  }
  for id in chain {
    let b = f.blks[id]
    for pi in 0..<b.phi.length() {
      let p = b.phi[pi]
      let kept : Array[@types.PhiArg] = []
      for a in p.args {
        if a.blk_id >= 0 && a.blk_id < f.blks.length() {
          let bp = f.blks[a.blk_id]
          // Only reachable blocks can still be predecessors, and the edge
          // must still exist (C: bp->id != -1u && (bp->s1 == b || bp->s2 == b)).
          // Port extension: an unwinding call is a real predecessor too.
          if bp.rpo_id >= 0 &&
            (
              bp.jmp.s1 == b.id ||
              bp.jmp.s2 == b.id ||
              block_unwinds_to(bp, b.id)
            ) {
            kept.push(a)
          }
        }
      }
      if kept.length() == 0 {
        raise @util.QbeError::Ice(
          "fixphis: phi in bloc @" + b.name + " has no predecessor",
        )
      }
      p.args.clear()
      for a in kept {
        p.args.push(a)
      }
    }
  }
}

///|
// Rebuild the CFG information after terminators changed (C cfg.c fillcfg):
// reverse post-order, predecessors, then repair the phi argument lists.
pub fn fillcfg(f : @types.Fn) -> Unit raise {
  fillrpo(f)
  fillpreds(f)
  fixphis(f)
}

///|
// Intersect two blocks in the dominator tree (Cooper-Harvey-Kennedy)
fn dom_inter(f : @types.Fn, b1 : Int32, b2 : Int32) -> Int32 {
  if b1 < 0 {
    return b2
  }
  let mut b1 = b1
  let mut b2 = b2
  // C cfg.c inter(): the intersection walks by RPO index, which is Blk.id in
  // the reference but rpo_id here (block ids are the definition order).
  while b1 != b2 {
    if f.blks[b1].rpo_id < f.blks[b2].rpo_id {
      let t = b1
      b1 = b2
      b2 = t
    }
    while f.blks[b1].rpo_id > f.blks[b2].rpo_id {
      b1 = f.blks[b1].idom
    }
  }
  b1
}

///|
// Fill dominator tree information.
// Requires: fillrpo and fillpreds already called.
// Corresponds to filldom() in cfg.c
pub fn filldom(f : @types.Fn) -> Unit {
  // Reset dominator info
  for i in 0..<f.blks.length() {
    f.blks[i].idom = -1
    f.blks[i].dom_link = -1
    f.blks[i].dom_next = -1
  }
  // Iterative algorithm
  let mut changed = true
  while changed {
    changed = false
    // Skip start block (rpo index 0)
    for n in 1..<f.rpo.length() {
      let b_id = f.rpo[n]
      let mut d = -1
      // Find first processed predecessor
      for p in 0..<f.blks[b_id].npred {
        let pred_id = f.blks[b_id].pred[p]
        // Start block or block with idom already set
        if pred_id == f.start_id || f.blks[pred_id].idom >= 0 {
          if d < 0 {
            d = pred_id
          } else {
            d = dom_inter(f, d, pred_id)
          }
        }
      }
      if d != f.blks[b_id].idom {
        f.blks[b_id].idom = d
        changed = true
      }
    }
  }
  // Build dom tree children list using dom_link (first child) and dom_next
  // (next sibling).  Iterate in definition order (fn->start link order) like
  // cfg.c, prepending each block to its idom's child list so the sibling order
  // matches the reference.
  for id in f.def_order {
    let d = f.blks[id].idom
    if d >= 0 && d != id {
      // Add id as first child of d, link to previous first child
      f.blks[id].dom_next = f.blks[d].dom_link
      f.blks[d].dom_link = id
    }
  }
}

///|
// Check if b1 strictly dominates b2
fn sdom(f : @types.Fn, b1 : Int32, b2 : Int32) -> Bool {
  if b1 == b2 {
    return false
  }
  // `f.blks[i]` copies the whole block record (every reference field is
  // incremented), so the bound and the current idom are read once instead of
  // once per step: this walk is the inner loop of dominance-frontier
  // construction and it shows up on any large function.
  let lim = f.blks[b1].rpo_id
  let mut b2 = b2
  while b2 >= 0 {
    let blk = f.blks[b2]
    if blk.rpo_id <= lim {
      break
    }
    b2 = f.blks[b2].idom
  }
  b1 == b2
}

///|
// Add block b to dominance frontier of block a
fn add_frontier(a : Int32, b : Int32, f : @types.Fn) -> Unit {
  // One block copy for the whole call: the frontier array is a reference, so
  // pushing through the local still updates the block.
  let fr = f.blks[a].fron
  for i in 0..<fr.length() {
    if fr[i] == b {
      return
    }
  }
  fr.push(b)
}

///|
// Fill dominance frontier information.
// Requires: fillrpo, fillpreds, filldom already called.
// Corresponds to fillfron() in cfg.c
pub fn fillfron(f : @types.Fn) -> Unit {
  // Reset frontiers
  for i in 0..<f.blks.length() {
    f.blks[i].fron.clear()
  }
  // C fillfron walks the link chain (live blocks only); def_order is the
  // port's chain. Unreachable blocks keep rpo_id == -1 and must not take part.
  let chain : Array[Int32] = if f.def_order.length() == 0 {
    let a : Array[Int32] = []
    for i in 0..<f.blks.length() {
      a.push(i)
    }
    a
  } else {
    f.def_order
  }
  // For each block, walk up the dom tree from block to its idom,
  // adding the successor to the frontier of each block that doesn't dominate it
  for i in chain {
    let b = f.blks[i]
    let s1 = b.jmp.s1
    let s2 = b.jmp.s2
    if s1 >= 0 {
      let mut a = i
      while a >= 0 && !sdom(f, a, s1) {
        add_frontier(a, s1, f)
        a = f.blks[a].idom
      }
    }
    if s2 >= 0 {
      let mut a = i
      while a >= 0 && !sdom(f, a, s2) {
        add_frontier(a, s2, f)
        a = f.blks[a].idom
      }
    }
  }
}

///|
// Recursive loop marking (C loopmark in cfg.c).
fn loop_mark(
  f : @types.Fn,
  hd : Int32,
  b : Int32,
  fv : (Int32, Int32) -> Unit,
) -> Unit {
  if b < 0 || b >= f.blks.length() {
    return
  }
  let hd_id = f.blks[hd].rpo_id
  if f.blks[b].rpo_id < hd_id || f.blks[b].visit == hd_id {
    return
  }
  f.blks[b].visit = hd_id
  fv(hd, b)
  for p in 0..<f.blks[b].npred {
    loop_mark(f, hd, f.blks[b].pred[p], fv)
  }
}

///|
// Iterate over loops, calling f(hd, b) for every block b in a loop headed by
// hd (C loopiter in cfg.c). Requires: fillrpo and fillpreds.
pub fn loopiter(f : @types.Fn, fv : (Int32, Int32) -> Unit) -> Unit {
  for i in 0..<f.blks.length() {
    f.blks[i].visit = -1
  }
  for n in 0..<f.rpo.length() {
    let b = f.rpo[n]
    for p in 0..<f.blks[b].npred {
      if f.blks[f.blks[b].pred[p]].rpo_id >= n {
        loop_mark(f, b, f.blks[b].pred[p], fv)
      }
    }
  }
}

///|
// Fill loop depth information (C fillloop in cfg.c): loop is a multiplicative
// nesting factor (1, 10, 100, ...). Requires: fillrpo, fillpreds.
pub fn fillloop(f : @types.Fn) -> Unit {
  for i in 0..<f.blks.length() {
    f.blks[i].loop_depth = 1
  }
  loopiter(f, fn(hd, b) {
    ignore(hd)
    f.blks[b].loop_depth = f.blks[b].loop_depth * 10
  })
}

///|
// Union-find find with path compression (C uffind in cfg.c).
fn uf_find(f : @types.Fn, pb : Int32, uf : Array[Int32]) -> Int32 {
  if pb < 0 {
    return pb
  }
  let pb1 = uf[f.blks[pb].rpo_id]
  if pb1 >= 0 {
    let root = uf_find(f, pb1, uf)
    uf[f.blks[pb].rpo_id] = root
    root
  } else {
    pb
  }
}

///|
// Simplify jumps by merging empty blocks that just jump (C simpljmp in cfg.c).
// Requires: rpo and no phis (rega clears them). Breaks the CFG.
pub fn simpljmp(f : @types.Fn) -> Unit {
  // C cfg.c: create one shared return block; every Jret0 becomes a jump to it.
  let ret_id = f.add_blk("ret")
  let ret = f.blks[ret_id]
  ret.jmp.kind = @types.Jret0
  ret.rpo_id = ret_id
  // union-find indexed by block rpo id
  let uf : Array[Int32] = Array::make(f.blks.length(), -1)
  for id in f.def_order {
    let b = f.blks[id]
    if b.jmp.kind == @types.Jret0 {
      b.jmp.kind = @types.Jjmp
      b.jmp.s1 = ret_id
      b.jmp.s2 = -1
    }
    if b.ins.length() == 0 {
      if b.jmp.kind == @types.Jjmp {
        let s1 = uf_find(f, b.jmp.s1, uf)
        if s1 != id {
          uf[b.rpo_id] = s1
        }
      }
    }
  }
  for id in f.def_order {
    let b = f.blks[id]
    if b.jmp.s1 >= 0 {
      b.jmp.s1 = uf_find(f, b.jmp.s1, uf)
    }
    if b.jmp.s2 >= 0 {
      b.jmp.s2 = uf_find(f, b.jmp.s2, uf)
    }
    // C cfg.c simpljmp: any two-successor jump whose successors collapsed to
    // the same block becomes a plain jump (this includes jnz and the float
    // conditional jumps, not just the integer comparisons).
    if b.jmp.s1 >= 0 && b.jmp.s2 >= 0 && b.jmp.s1 == b.jmp.s2 {
      b.jmp.kind = @types.Jjmp
      b.jmp.s2 = -1
    }
  }
  // C: *p = ret -- append the shared return block at the end.
  f.def_order.push(ret_id)
}
