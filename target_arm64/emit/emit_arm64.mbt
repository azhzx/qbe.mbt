///|
// ARM64 (AArch64) GAS assembly emission - ported 1:1 from
// vendor/qbe/arm64/emit.c. Emits the reference snapshot's syntax: bare
// `xN`/`vN`/`sp` register names, `[base, offset]` memory operands, indirect
// `blr` calls and `.L<id>` local labels.

///|
const ARM64_KI : Int32 = -1

///|
const ARM64_KA : Int32 = -2

///|
priv struct Arm64EmitState {
  fn_ : @types.Fn
  interner : @util.Interner
  sb : StringBuilder
  gasloc : String
  gassym : String
  apple : Bool
  // C E.frame / E.padding are uint64/uint: frame sizes above 2^31 bytes are
  // valid (the reference materializes them with two movk pieces), so the text
  // emitter keeps them 64-bit like the C.
  mut frame : Int64
  mut padding : Int64
}

///|
// Module-wide label counter (C static int id0 in arm64/emit.c).
let arm64_emit_id0 : Array[Int32] = Array::make(1, 0)

///|
// Reset the module-wide label counter (the C binary resets it per process).
pub fn arm64_emit_reset() -> Unit {
  arm64_emit_id0[0] = 0
}

///|
// Condition-code suffixes indexed by the QBE comparison code (C ctoa/omap).
let arm64_cond : Array[String] = [
  "eq", "ne", "ge", "gt", "le", "lt", "cs", "hi", "ls", "cc", "eq", "ge", "gt", "ls",
  "mi", "ne", "vc", "vs",
]

///|
// Negated branch-condition suffixes (C ctoa[c][1] in arm64/emit.c). These are
// not the suffixes of the negated comparison code for float conditions, so
// they are encoded separately.
let arm64_cond_neg : Array[String] = [
  "ne", "eq", "lt", "le", "gt", "ge", "cc", "ls", "hi", "cs", "ne", "lt", "le", "hi",
  "pl", "eq", "vs", "vc",
]

///|
// Negation of a comparison code (C cmpneg / cmptab[..][0]).
fn arm64_cmpneg(c : Int32) -> Int32 {
  match c {
    0 => 1
    1 => 0
    2 => 5
    3 => 4
    4 => 3
    5 => 2
    6 => 9
    7 => 8
    8 => 7
    9 => 6
    10 => 15
    11 => 14
    12 => 13
    13 => 12
    14 => 11
    15 => 10
    16 => 17
    17 => 16
    _ => c
  }
}

///|
// Format a 32-bit unsigned immediate as decimal.
fn arm64_u32(n : Int64) -> Int64 {
  n & 0xFFFFFFFFL
}

///|
// Sign-extend the low 32 bits (C `(int32_t)n`).
fn arm64_s32(n : Int64) -> Int64 {
  ((n & 0xFFFFFFFFL) ^ 0x80000000L) - 0x80000000L
}

///|
// Register name for class k (C rname in arm64/emit.c).
fn arm64_rname(r : Int32, k : @types.Class) -> String raise {
  if r == @types.ARM64_SP {
    "sp"
  } else if r >= @types.ARM64_R0 && r <= @types.ARM64_LR {
    let n = r - @types.ARM64_R0
    match k {
      @types.Kw => "w" + n.to_string()
      @types.Kx | @types.Kl => "x" + n.to_string()
      _ => raise @util.QbeError::Ice("invalid class r=\{r} k=\{k.code()}")
    }
  } else if r >= @types.ARM64_V0 && r <= @types.ARM64_V30 {
    let n = r - @types.ARM64_V0
    match k {
      @types.Ks => "s" + n.to_string()
      @types.Kx | @types.Kd => "d" + n.to_string()
      _ => raise @util.QbeError::Ice("invalid class r=\{r} k=\{k.code()}")
    }
  } else {
    raise @util.QbeError::Ice("invalid register r=\{r} k=\{k.code()}")
  }
}

///|
// Whether x is an encodable arm64 logical immediate (C arm64_logimm).
fn arm64_logimm(x : Int64, k : @types.Class) -> Bool {
  let mut x = x
  if k == @types.Kw {
    x = (x & 0xFFFFFFFFL) | (x << 32)
  }
  if (x & 1L) != 0L {
    x = x.lnot()
  }
  if x == 0L {
    return false
  }
  if x == 0xAAAAAAAAAAAAAAAAL {
    return true
  }
  let check = fn(n : Int64) -> Bool { (n & (n + (n & (0L - n)))) == 0L }
  let n0 = x & 0xFL
  if 0x1111111111111111L * n0 == x {
    return check(n0)
  }
  let n1 = x & 0xFFL
  if 0x0101010101010101L * n1 == x {
    return check(n1)
  }
  let n2 = x & 0xFFFFL
  if 0x0001000100010001L * n2 == x {
    return check(n2)
  }
  let n3 = x & 0xFFFFFFFFL
  if 0x0000000100000001L * n3 == x {
    return check(n3)
  }
  check(x)
}

///|
// Slot offset relative to the frame pointer (C slot in arm64/emit.c). C returns
// uint64, so this is the single 64-bit implementation; the binary emitter calls
// the Int32 wrapper below to keep its port-only frame arithmetic unchanged.
fn arm64_slot_off64(
  frame : Int64,
  padding : Int64,
  is_vararg : Bool,
  apple : Bool,
  s : Int32,
) -> Int64 {
  // C rsval: sign-extend the 29-bit reference value.
  let s = if (s & (1 << 28)) != 0 { s - (1 << 29) } else { s }
  let s = s.to_int64()
  if s == -1L {
    16L + frame
  } else if s < 0L {
    // C arm64/emit.c slot(): negative slots already carry a byte offset.
    if is_vararg && !apple {
      16L + frame + 192L - (s + 2L)
    } else {
      16L + frame - (s + 2L)
    }
  } else {
    16L + padding + 4L * s
  }
}

///|
fn arm64_slot_off(
  frame : Int32,
  padding : Int32,
  is_vararg : Bool,
  apple : Bool,
  s : Int32,
) -> Int32 {
  arm64_slot_off64(frame.to_int64(), padding.to_int64(), is_vararg, apple, s).to_int()
}

///|
fn arm64_slot(st : Arm64EmitState, s : Int32) -> Int64 {
  arm64_slot_off64(st.frame, st.padding, st.fn_.is_vararg, st.apple, s)
}

///|
// ARM64 instruction format table (C omap).
let arm64_omap : Array[(Int32, Int32, String)] = [
  (@types.Add.index(), ARM64_KI, "add %=, %0, %1"),
  (@types.Add.index(), ARM64_KA, "fadd %=, %0, %1"),
  (@types.Sub.index(), ARM64_KI, "sub %=, %0, %1"),
  (@types.Sub.index(), ARM64_KA, "fsub %=, %0, %1"),
  (@types.Neg.index(), ARM64_KI, "neg %=, %0"),
  (@types.Neg.index(), ARM64_KA, "fneg %=, %0"),
  (@types.And.index(), ARM64_KI, "and %=, %0, %1"),
  (@types.Or.index(), ARM64_KI, "orr %=, %0, %1"),
  (@types.Xor.index(), ARM64_KI, "eor %=, %0, %1"),
  (@types.Sar.index(), ARM64_KI, "asr %=, %0, %1"),
  (@types.Shr.index(), ARM64_KI, "lsr %=, %0, %1"),
  (@types.Shl.index(), ARM64_KI, "lsl %=, %0, %1"),
  (@types.Mul.index(), ARM64_KI, "mul %=, %0, %1"),
  (@types.Mul.index(), ARM64_KA, "fmul %=, %0, %1"),
  (@types.Div.index(), ARM64_KI, "sdiv %=, %0, %1"),
  (@types.Div.index(), ARM64_KA, "fdiv %=, %0, %1"),
  (@types.Udiv.index(), ARM64_KI, "udiv %=, %0, %1"),
  (@types.Rem.index(), ARM64_KI, "sdiv %?, %0, %1\n\tmsub\t%=, %?, %1, %0"),
  (@types.Urem.index(), ARM64_KI, "udiv %?, %0, %1\n\tmsub\t%=, %?, %1, %0"),
  (@types.Copy.index(), ARM64_KI, "mov %=, %0"),
  (@types.Copy.index(), ARM64_KA, "fmov %=, %0"),
  (@types.Swap.index(), ARM64_KI, "mov %?, %0\n\tmov\t%0, %1\n\tmov\t%1, %?"),
  (@types.Swap.index(), ARM64_KA, "fmov %?, %0\n\tfmov\t%0, %1\n\tfmov\t%1, %?"),
  (@types.Storeb.index(), @types.Kw.code(), "strb %W0, %M1"),
  (@types.Storeh.index(), @types.Kw.code(), "strh %W0, %M1"),
  (@types.Storew.index(), @types.Kw.code(), "str %W0, %M1"),
  (@types.Storel.index(), @types.Kw.code(), "str %L0, %M1"),
  (@types.Stores.index(), @types.Kw.code(), "str %S0, %M1"),
  (@types.Stored.index(), @types.Kw.code(), "str %D0, %M1"),
  (@types.Loadsb.index(), ARM64_KI, "ldrsb %=, %M0"),
  (@types.Loadub.index(), ARM64_KI, "ldrb %W=, %M0"),
  (@types.Loadsh.index(), ARM64_KI, "ldrsh %=, %M0"),
  (@types.Loaduh.index(), ARM64_KI, "ldrh %W=, %M0"),
  (@types.Loadsw.index(), @types.Kw.code(), "ldr %=, %M0"),
  (@types.Loadsw.index(), @types.Kl.code(), "ldrsw %=, %M0"),
  (@types.Loaduw.index(), ARM64_KI, "ldr %W=, %M0"),
  (@types.Load.index(), ARM64_KA, "ldr %=, %M0"),
  (@types.Extsb.index(), ARM64_KI, "sxtb %=, %W0"),
  (@types.Extub.index(), ARM64_KI, "uxtb %W=, %W0"),
  (@types.Extsh.index(), ARM64_KI, "sxth %=, %W0"),
  (@types.Extuh.index(), ARM64_KI, "uxth %W=, %W0"),
  (@types.Extsw.index(), ARM64_KI, "sxtw %L=, %W0"),
  (@types.Extuw.index(), ARM64_KI, "mov %W=, %W0"),
  (@types.Exts.index(), @types.Kd.code(), "fcvt %=, %S0"),
  (@types.Truncd.index(), @types.Ks.code(), "fcvt %=, %D0"),
  (@types.Cast.index(), @types.Kw.code(), "fmov %=, %S0"),
  (@types.Cast.index(), @types.Kl.code(), "fmov %=, %D0"),
  (@types.Cast.index(), @types.Ks.code(), "fmov %=, %W0"),
  (@types.Cast.index(), @types.Kd.code(), "fmov %=, %L0"),
  (@types.Stosi.index(), ARM64_KA, "fcvtzs %=, %S0"),
  (@types.Dtosi.index(), ARM64_KA, "fcvtzs %=, %D0"),
  (@types.Swtof.index(), ARM64_KA, "scvtf %=, %W0"),
  (@types.Sltof.index(), ARM64_KA, "scvtf %=, %L0"),
  (@types.Stoui.index(), ARM64_KA, "fcvtzu %=, %S0"),
  (@types.Dtoui.index(), ARM64_KA, "fcvtzu %=, %D0"),
  (@types.Uwtof.index(), ARM64_KA, "ucvtf %=, %W0"),
  (@types.Ultowf.index(), ARM64_KA, "ucvtf %=, %L0"),
  (@types.Call.index(), @types.Kw.code(), "blr %L0"),
  (@types.Acmp.index(), ARM64_KI, "cmp %0, %1"),
  (@types.Acmn.index(), ARM64_KI, "cmn %0, %1"),
  (@types.Afcmp.index(), ARM64_KA, "fcmpe %0, %1"),
  (@types.AtomicLoad.index(), @types.Kw.code(), "ldar %W=, %M0"),
  (@types.AtomicLoad.index(), @types.Kl.code(), "ldar %=, %M0"),
  (@types.AtomicLoad.index(), @types.Ks.code(), "ldar %S=, %M0"),
  (@types.AtomicLoad.index(), @types.Kd.code(), "ldar %D=, %M0"),
  (@types.AtomicStore.index(), @types.Kw.code(), "stlr %W0, %M1"),
  (@types.AtomicStore.index(), @types.Kl.code(), "stlr %L0, %M1"),
  (@types.AtomicStore.index(), @types.Ks.code(), "stlr %S0, %M1"),
  (@types.AtomicStore.index(), @types.Kd.code(), "stlr %D0, %M1"),
  (@types.Fence.index(), @types.Kw.code(), "dmb ish"),
]

///|
// C arm64/emit.c loadaddr: expand the address template for the symbol type.
fn arm64_loadaddr(
  st : Arm64EmitState,
  con : @types.Con,
  rn : String,
) -> Unit raise {
  let sb = st.sb
  let l = st.interner.get(con.label)
  let p = if con.is_local { st.gasloc } else { @util.sym_prefix(st.gassym, l) }
  let q = if con.is_local { "\"" } else { "" }
  let sym = q + p + l + q
  let off = if con.bits.i != 0L { "+" + con.bits.i.to_string() } else { "" }
  let tpl = match con.sym_type {
    0 =>
      if st.apple {
        "\tadrp\tR, S@pageO\n\tadd\tR, R, S@pageoffO\n"
      } else {
        "\tadrp\tR, SO\n\tadd\tR, R, #:lo12:SO\n"
      }
    1 =>
      if st.apple {
        "\tadrp\tR, S@tlvppage\n\tldr\tR, [R, S@tlvppageoff]\n"
      } else {
        "\tmrs\tR, tpidr_el0\n\tadd\tR, R, #:tprel_hi12:SO, lsl #12\n\tadd\tR, R, #:tprel_lo12_nc:SO\n"
      }
    2 =>
      if st.apple {
        "\tadrp\tR, S@gotpage\n\tldr\tR, [R, S@gotpageoff]\n"
      } else {
        "\tadrp\tR, :got:S\n\tldr\tR, [R, #:got_lo12:S]\n"
      }
    _ =>
      if st.apple {
        "\tadrp\tR, S@tlvppage\n\tldr\tR, [R, S@tlvppageoff]\n"
      } else {
        raise @util.QbeError::Ice("extern thread unavailable on arm64")
      }
  }
  for c in tpl.to_array() {
    match c {
      'R' => sb.write_string(rn)
      'S' => sb.write_string(sym)
      'O' => sb.write_string(off)
      _ => sb.write_char(c)
    }
  }
}

///|
// Emit a constant into a register (C loadcon in arm64/emit.c).
fn arm64_loadcon(
  st : Arm64EmitState,
  con : @types.Con,
  r : Int32,
  k : @types.Class,
) -> Unit raise {
  let sb = st.sb
  if con.kind == @types.CAddr {
    let rn = arm64_rname(r, @types.Kl)
    arm64_loadaddr(st, con, rn)
    return
  }
  let rn = arm64_rname(r, k)
  let w = k.wide()
  let mut n = con.raw_bits()
  if w == 0 {
    n = arm64_s32(n)
  }
  if (n | 0xFFFFL) == -1L || arm64_logimm(n, k) {
    sb.write_string("\tmov\t")
    sb.write_string(rn)
    sb.write_string(", #")
    sb.write_string(n.to_string())
    sb.write_char('\n')
  } else {
    sb.write_string("\tmov\t")
    sb.write_string(rn)
    sb.write_string(", #")
    sb.write_string((n & 0xFFFFL).to_string())
    sb.write_char('\n')
    let mut sh = 16
    n = n >> 16
    while n != 0L {
      if (w == 0 && sh == 32) || sh == 64 {
        break
      }
      sb.write_string("\tmovk\t")
      sb.write_string(rn)
      sb.write_string(", #0x")
      sb.write_string((n & 0xFFFFL).to_int().to_string(radix=16))
      sb.write_string(", lsl #")
      sb.write_string(sh.to_string())
      sb.write_char('\n')
      n = n >> 16
      sh = sh + 16
    }
  }
}

///|
// Format and emit an instruction (C emitf in arm64/emit.c).
fn arm64_emitf(st : Arm64EmitState, fmt : String, i : @types.Ins) -> Unit raise {
  let sb = st.sb
  sb.write_char('\t')
  let mut pos = 0
  let mut sp = false
  while pos < fmt.length() {
    let c = fmt[pos]
    pos = pos + 1
    if c != '%' {
      if c == ' ' && !sp {
        sb.write_char('\t')
        sp = true
      } else {
        sb.write_char(c.unsafe_to_char())
      }
      continue
    }
    let mut k = i.cls
    let mut go = true
    while go {
      let e = fmt[pos]
      pos = pos + 1
      match e {
        'W' => k = @types.Kw
        'L' => k = @types.Kl
        'S' => k = @types.Ks
        'D' => k = @types.Kd
        '?' =>
          if k.base() == 0 {
            sb.write_string(arm64_rname(@types.ARM64_IP1, k))
          } else if k == @types.Ks {
            sb.write_string("s31")
          } else {
            sb.write_string("d31")
          }
        '=' => {
          if !i.to.is_tmp() {
            if i.to.is_slot() {
              raise @util.QbeError::Ice(
                "arm64: destination is a slot, not a register, in " +
                i.op.name(),
              )
            } else if i.to.is_none() {
              raise @util.QbeError::Ice(
                "arm64: missing destination in " + i.op.name(),
              )
            } else {
              raise @util.QbeError::Ice(
                "arm64: destination is not an operand in " + i.op.name(),
              )
            }
          }
          sb.write_string(arm64_rname(i.to.tmp_val(), k))
        }
        '0' => {
          if !i.arg1.is_tmp() {
            if i.arg1.is_slot() {
              raise @util.QbeError::Ice(
                "arm64: first operand is a slot, not a register, in " +
                i.op.name(),
              )
            } else if i.arg1.is_none() {
              raise @util.QbeError::Ice(
                "arm64: missing first operand in " + i.op.name(),
              )
            } else {
              raise @util.QbeError::Ice(
                "arm64: first operand is not an operand in " + i.op.name(),
              )
            }
          }
          sb.write_string(arm64_rname(i.arg1.tmp_val(), k))
        }
        '1' => {
          let r = i.arg2
          if r.is_tmp() {
            sb.write_string(arm64_rname(r.tmp_val(), k))
          } else if r.is_con() {
            // C arm64/emit.c: use the full 64-bit value for bitmask immediates.
            let pc = st.fn_.cons[r.con_val()]
            let n = pc.bits.i.reinterpret_as_uint64()
            if n >> 24 != 0UL {
              sb.write_string("#")
              sb.write_string(n.to_string())
            } else if (n & 0xFFF000UL) != 0UL {
              sb.write_string("#")
              sb.write_string((n >> 12).to_string())
              sb.write_string(", lsl #12")
            } else {
              sb.write_string("#")
              sb.write_string(n.to_string())
            }
          } else {
            raise @util.QbeError::Ice("invalid second argument")
          }
        }
        'M' => {
          let m = fmt[pos]
          pos = pos + 1
          let r = if m == '=' {
            i.to
          } else if m == '0' {
            i.arg1
          } else {
            i.arg2
          }
          if r.is_tmp() {
            sb.write_string("[")
            sb.write_string(arm64_rname(r.tmp_val(), @types.Kl))
            sb.write_string("]")
          } else if r.is_slot() {
            // C arm64/emit.c %M RSlot: [x29, slot]
            sb.write_string("[x29, ")
            sb.write_string(arm64_slot(st, r.slot_val()).to_string())
            sb.write_string("]")
          } else {
            raise @util.QbeError::Ice("todo (arm emit): unhandled ref")
          }
        }
        _ => raise @util.QbeError::Ice("invalid escape")
      }
      // width letters re-enter the switch; all other escapes are terminal
      if e == 'W' || e == 'L' || e == 'S' || e == 'D' {
        continue
      }
      go = false
    }
  }
  sb.write_char('\n')
}

///|
// Linear omap search (C `Table:` in emitins).
fn arm64_emit_table(st : Arm64EmitState, i : @types.Ins) -> Unit raise {
  for entry in arm64_omap {
    if entry.0 == i.op.index() {
      let mc = entry.1
      if mc == ARM64_KA ||
        mc == i.cls.code() ||
        (mc == ARM64_KI && i.cls.base() == 0) {
        arm64_emitf(st, entry.2, i)
        return
      }
    }
  }
  raise @util.QbeError::Ice("no match for " + i.op.name())
}

///|
// Substitute the registers of an inline-assembly instruction into its text and
// print it. %0 is the output (`to`), %1 and %2 are the inputs; %% is a literal
// percent sign. This is the one place where the port emits text it did not
// generate, so the operands must be in registers by now: the register
// allocator has run, and a spilled operand is an error rather than silently
// wrong code.
fn arm64_emit_asm(st : Arm64EmitState, i : @types.Ins) -> Unit raise {
  // An empty template is how codegen keeps an early-clobber operand live
  // across the real asm; it has no text to print.
  if i.asm_text == "" {
    return
  }
  // GCC operand numbering: %0 is the output, %1/%2 the inputs. Keep the
  // temporary ids as well as the classes: the AArch64 modifiers `%wN` and
  // `%xN` ask for the 32- or 64-bit view of the same operand, and the bare
  // `%N` keeps the temporary's own class.
  let otmps : Array[Int32] = []
  let ocls : Array[@types.Class] = []
  // Port extension: handle multiple outputs in asm_outputs array
  if i.asm_outputs.length() > 0 {
    for j in 0..<i.asm_outputs.length() {
      let out = i.asm_outputs[j]
      if out.is_none() {
        continue
      }
      if !out.is_tmp() {
        raise @util.QbeError::Ice(
          "asm: multi-output operand is not in a register",
        )
      }
      otmps.push(out.tmp_val())
      ocls.push(i.asm_classes[j])
    }
  } else if !i.to.is_none() {
    if !i.to.is_tmp() {
      raise @util.QbeError::Ice("asm: output operand is not in a register")
    }
    otmps.push(i.to.tmp_val())
    ocls.push(i.cls)
  }
  for r in [i.arg1, i.arg2] {
    if r.is_none() {
      continue
    }
    if !r.is_tmp() {
      raise @util.QbeError::Ice("asm: input operand is not in a register")
    }
    otmps.push(r.tmp_val())
    ocls.push(st.fn_.tmps[r.tmp_val()].cls)
  }
  for r in i.asm_args {
    if r.is_none() {
      continue
    }
    if !r.is_tmp() {
      raise @util.QbeError::Ice("asm: input operand is not in a register")
    }
    otmps.push(r.tmp_val())
    ocls.push(st.fn_.tmps[r.tmp_val()].cls)
  }
  let text = i.asm_text
  let chars = text.to_array()
  let sb = st.sb
  // Indent like every other instruction; lines the author already indented are
  // left alone so a multi-line asm block keeps its own layout.
  sb.write_char('\t')
  let mut j = 0
  while j < chars.length() {
    let c = chars[j]
    if c == '%' && j + 1 < chars.length() {
      let n = chars[j + 1]
      if n == '%' {
        sb.write_char('%')
        j = j + 2
        continue
      }
      if n >= '0' && n <= '9' {
        let mut idx = 0
        let mut k = j + 1
        while k < chars.length() && chars[k] >= '0' && chars[k] <= '9' {
          idx = idx * 10 + (chars[k].to_int() - '0'.to_int())
          k = k + 1
        }
        if idx >= otmps.length() {
          raise @util.QbeError::Ice(
            "asm: operand " + idx.to_string() + " is not bound",
          )
        }
        sb.write_string(arm64_rname(otmps[idx], ocls[idx]))
        j = k
        continue
      }
      // `%w1` / `%x1`: the AArch64 GCC modifiers. zlib's crc32.c writes
      // `crc32b %w0, %w0, %w1`, and without them the raw `%` text reached
      // the assembler.
      if n == 'w' || n == 'x' {
        if j + 2 < chars.length() && chars[j + 2] >= '0' && chars[j + 2] <= '9' {
          let mut idx = 0
          let mut k = j + 2
          while k < chars.length() && chars[k] >= '0' && chars[k] <= '9' {
            idx = idx * 10 + (chars[k].to_int() - '0'.to_int())
            k = k + 1
          }
          if idx >= otmps.length() {
            raise @util.QbeError::Ice(
              "asm: operand " + idx.to_string() + " is not bound",
            )
          }
          let kc = if n == 'w' { @types.Kw } else { @types.Kl }
          sb.write_string(arm64_rname(otmps[idx], kc))
          j = k
          continue
        }
      }
    }
    if c == '\n' {
      sb.write_char('\n')
      // A following line that is not already indented gets the same tab.
      if j + 1 < chars.length() && chars[j + 1] != '\t' {
        sb.write_char('\t')
      }
    } else {
      sb.write_char(c)
    }
    j = j + 1
  }
  sb.write_char('\n')
}

///|
// Materialize an oversized slot offset into a scratch register (C arm64
// emit.c fixarg). Returns (true, r) when the slot is too large for the
// instruction's scaled immediate and t < 0 leaves it to the caller.
fn arm64_fixarg(
  st : Arm64EmitState,
  r : @types.Ref,
  sz : Int32,
  t : Int32,
) -> (Bool, @types.Ref) raise {
  if r.is_slot() {
    // C fixarg compares uint64 s against sz * 4095u.
    let s = arm64_slot(st, r.slot_val())
    if s > sz.to_int64() * 4095L {
      if t < 0 {
        return (true, r)
      }
      let addr = @types.Ref::tmp(t)
      arm64_emitins(
        st,
        @types.Ins::new(@types.Addr, @types.Kl, addr, r, @types.Ref::none()),
      )
      return (false, addr)
    }
  }
  (false, r)
}

///|
// Emit a single instruction (C emitins in arm64/emit.c).
fn arm64_emitins(st : Arm64EmitState, i : @types.Ins) -> Unit raise {
  let sb = st.sb
  let oi = i.op.index()
  let fi = @types.Flagieq.index()
  if oi >= fi && oi <= @types.Flagfuo.index() {
    arm64_emitf(st, "cset %=, " + arm64_cond[oi - fi], i)
    return
  }
  match i.op {
    @types.InlineAsm => arm64_emit_asm(st, i)
    @types.Nop => ()
    @types.Dbgloc =>
      @util.emit_dbgloc(i.arg1.rint_val(), i.arg2.rint_val(), st.sb)
    @types.Copy =>
      if i.to.eq(i.arg1) {
        ()
      } else if i.to.is_slot() {
        // C arm64/emit.c: a copy into a slot becomes a store of the source.
        let slot = i.to
        let mut src = i.arg1
        if !(src.is_tmp() && src.tmp_val() < @types.Tmp0) {
          let ip1 = @types.Ref::tmp(@types.ARM64_IP1)
          arm64_emitins(
            st,
            @types.Ins::new(@types.Copy, i.cls, ip1, i.arg1, @types.Ref::none()),
          )
          src = ip1
        }
        let op = @types.Op::from_index(@types.Storew.index() + i.cls.code())
        arm64_emitins(
          st,
          @types.Ins::new(op, @types.Kw, @types.Ref::none(), src, slot),
        )
      } else if i.arg1.is_slot() {
        // C arm64/emit.c: a copy from a slot becomes a load.
        arm64_emitins(
          st,
          @types.Ins::new(@types.Load, i.cls, i.to, i.arg1, @types.Ref::none()),
        )
      } else if i.arg1.is_con() {
        let c = st.fn_.cons[i.arg1.con_val()]
        arm64_loadcon(st, c, i.to.tmp_val(), i.cls)
      } else {
        arm64_emit_table(st, i)
      }
    @types.Addr =>
      if i.arg1.is_slot() {
        let rn = arm64_rname(i.to.tmp_val(), @types.Kl)
        let s = arm64_slot(st, i.arg1.slot_val())
        if s <= 4095L {
          sb.write_string("\tadd\t")
          sb.write_string(rn)
          sb.write_string(", x29, #")
          sb.write_string(s.to_string())
          sb.write_char('\n')
        } else if s <= 65535L {
          sb.write_string("\tmov\t")
          sb.write_string(rn)
          sb.write_string(", #")
          sb.write_string(s.to_string())
          sb.write_char('\n')
          sb.write_string("\tadd\t")
          sb.write_string(rn)
          sb.write_string(", x29, ")
          sb.write_string(rn)
          sb.write_char('\n')
        } else {
          sb.write_string("\tmov\t")
          sb.write_string(rn)
          sb.write_string(", #")
          sb.write_string((s & 0xFFFFL).to_string())
          sb.write_char('\n')
          sb.write_string("\tmovk\t")
          sb.write_string(rn)
          sb.write_string(", #")
          sb.write_string((s >> 16).to_string())
          sb.write_string(", lsl #16\n")
          sb.write_string("\tadd\t")
          sb.write_string(rn)
          sb.write_string(", x29, ")
          sb.write_string(rn)
          sb.write_char('\n')
        }
      } else {
        raise @util.QbeError::Ice("invalid address")
      }
    @types.Call =>
      // Direct call to a global symbol (C arm64/emit.c case Ocall): a constant
      // target must be an offset-zero, non-thread address constant, otherwise
      // the reference dies ("invalid call argument"); the symbol prefix is
      // skipped for quoted names.
      if i.arg1.is_con() {
        let c = st.fn_.cons[i.arg1.con_val()]
        if c.kind != @types.CAddr || c.is_thr() || c.bits.i != 0L {
          raise @util.QbeError::Ice("invalid call argument")
        }
        let nm = st.interner.get(c.label)
        // A local (float-stash) label is interned quoted in C; the port keeps
        // it unquoted and tags it is_local, so rebuild the quoted form here.
        let p = if c.is_local { "" } else { @util.sym_prefix(st.gassym, nm) }
        let l = if c.is_local { "\"" + st.gasloc + nm + "\"" } else { nm }
        sb.write_string("\tbl\t")
        sb.write_string(p)
        sb.write_string(l)
        sb.write_char('\n')
      } else {
        arm64_emit_table(st, i)
      }
    @types.Salloc => {
      // C arm64/emit.c: sub sp, sp, %0; mov %=, sp (when to != R).
      sb.write_string("\tsub\tsp, sp, ")
      if i.arg1.is_tmp() {
        sb.write_string(arm64_rname(i.arg1.tmp_val(), @types.Kl))
      } else {
        raise @util.QbeError::Ice("unexpected salloc operand")
      }
      sb.write_char('\n')
      if !i.to.is_none() {
        sb.write_string("\tmov\t")
        sb.write_string(arm64_rname(i.to.tmp_val(), @types.Kl))
        sb.write_string(", sp\n")
      }
    }
    _ => {
      // C arm64/emit.c: oversized slot offsets are materialized before the
      // instruction because scaled immediates only cover sz*4095 bytes.
      let mut handled = false
      if i.op.is_load() {
        let (_, r1) = arm64_fixarg(st, i.arg1, i.load_size(), @types.ARM64_IP1)
        i.arg1 = r1
      }
      if i.op.is_store() {
        let t = if st.apple { -1 } else { @types.ARM64_R18 }
        let (need, r2) = arm64_fixarg(st, i.arg2, i.store_size(), t)
        if need {
          if i.arg1.is_tmp() && i.arg1.tmp_val() == @types.ARM64_IP1 {
            // The value lives in x17, which fixarg needs for the address.
            // C moves it to V31 and stores through the float/double alias:
            //   "ds"[i->cls == Kw] / "xw"[i->cls == Kw]
            // then i->op = Ostores + (i->cls - Kw) and Table picks
            //   "str %S0" (s31) for Kw, "str %D0" (d31) for Kl.
            let kw = i.cls == @types.Kw
            sb.write_string(
              if kw {
                "\tfmov\td31, x17\n"
              } else {
                "\tfmov\ts31, w17\n"
              },
            )
            let (_, r3) = arm64_fixarg(
              st,
              i.arg2,
              if kw {
                4
              } else {
                8
              },
              @types.ARM64_IP1,
            )
            i.arg2 = r3
            sb.write_string(
              if kw {
                "\tstr\ts31, [x17]\n"
              } else {
                "\tstr\td31, [x17]\n"
              },
            )
            handled = true
          } else {
            let (_, r3) = arm64_fixarg(
              st,
              i.arg2,
              i.store_size(),
              @types.ARM64_IP1,
            )
            i.arg2 = r3
          }
        } else {
          i.arg2 = r2
        }
      }
      if !handled {
        arm64_emit_table(st, i)
      }
    }
  }
}

///|
// Emit function prologue, body, and epilogues (C arm64_emitfn).
fn arm64_emitfn(st : Arm64EmitState) -> Unit raise {
  let sb = st.sb
  let fn_ = st.fn_

  // framelayout (C framelayout): C's E.frame is uint64 and E.padding uint,
  // so a frame above 2^31 bytes keeps its exact value here.
  let mut o : Int64 = 0
  for r in @types.arm64_rclob {
    if (fn_.reg & (1UL << r)) != 0UL {
      o = o + 1L
    }
  }
  let slot = fn_.slot.to_int64()
  let mut f : Int64 = slot
  f = (f + 3L) & -4L
  o = o + (o & 1L)
  st.padding = 4L * (f - slot)
  st.frame = 4L * f + 8L * o

  // C arm64/emit.c forces the function alignment to 4 for the Mach-O flavor
  // before emitfnlnk reads it.
  if st.apple {
    fn_.align = 4
  }
  @gasdata.emitfnlnk(fn_, st.gassym, sb)
  // DWARF CFI is opt-in (-g): the default output stays byte-identical to the
  // reference, which emits no .cfi directives.
  let dbg = @util.debug_info()
  // Bytes the vararg prologue pushes before the frame (ELF only).
  let voff = if fn_.is_vararg && !st.apple { 192L } else { 0L }
  if dbg {
    sb.write_string("\t.cfi_startproc\n")
  }
  // BTI landing pad (C arm64_emitfn always emits it).
  sb.write_string("\thint\t#34\n")

  if fn_.is_vararg && !st.apple {
    for n in 7>=..0 {
      sb.write_string("\tstr\tq")
      sb.write_string(n.to_string())
      sb.write_string(", [sp, -16]!\n")
    }
    let mut gp = 7
    while gp >= 0 {
      // C: stp x(n-1), xn, [sp, -16]! for n = 7,5,3,1
      sb.write_string("\tstp\tx")
      sb.write_string((gp - 1).to_string())
      sb.write_string(", x")
      sb.write_string(gp.to_string())
      sb.write_string(", [sp, -16]!\n")
      gp = gp - 2
    }
  }

  if st.frame + 16L <= 512L {
    sb.write_string("\tstp\tx29, x30, [sp, -")
    sb.write_string((st.frame + 16L).to_string())
    sb.write_string("]!\n")
  } else {
    if st.frame <= 4095L {
      sb.write_string("\tsub\tsp, sp, #")
      sb.write_string(st.frame.to_string())
      sb.write_char('\n')
    } else if st.frame <= 65535L {
      sb.write_string("\tmov\tx16, #")
      sb.write_string(st.frame.to_string())
      sb.write_char('\n')
      sb.write_string("\tsub\tsp, sp, x16\n")
    } else {
      sb.write_string("\tmov\tx16, #")
      sb.write_string((st.frame & 0xFFFFL).to_string())
      sb.write_char('\n')
      sb.write_string("\tmovk\tx16, #")
      sb.write_string((st.frame >> 16).to_string())
      sb.write_string(", lsl #16\n")
      sb.write_string("\tsub\tsp, sp, x16\n")
    }
    if dbg {
      sb.write_string("\t.cfi_def_cfa_offset ")
      sb.write_string((voff + st.frame).to_string())
      sb.write_char('\n')
    }
    sb.write_string("\tstp\tx29, x30, [sp, -16]!\n")
  }
  if dbg {
    sb.write_string("\t.cfi_def_cfa_offset ")
    sb.write_string((voff + st.frame + 16).to_string())
    sb.write_char('\n')
  }
  sb.write_string("\tmov\tx29, sp\n")
  if dbg {
    sb.write_string("\t.cfi_def_cfa_register w29\n")
    sb.write_string("\t.cfi_offset w29, -")
    sb.write_string((voff + st.frame + 16).to_string())
    sb.write_char('\n')
    sb.write_string("\t.cfi_offset w30, -")
    sb.write_string((voff + st.frame + 8).to_string())
    sb.write_char('\n')
  }
  // C prologue saves go through emitins: with a frame beyond the scaled
  // immediate range fixarg materializes the address in x18 (ELF) or x17
  // (Apple) instead of printing an unencodable offset.
  let mut s = ((st.frame - st.padding) / 4L).to_int()
  let mut ci = 0
  for r in @types.arm64_rclob {
    if (fn_.reg & (1UL << r)) != 0UL {
      s = s - 2
      ci = ci + 1
      arm64_emitins(
        st,
        @types.Ins::new(
          if r >= @types.ARM64_V0 {
            @types.Stored
          } else {
            @types.Storel
          },
          @types.Kw,
          @types.Ref::none(),
          @types.Ref::tmp(r),
          @types.Ref::slot(s),
        ),
      )
      if dbg {
        // DWARF register numbers: x19.. -> 19.., d8.. -> 72.. (arm64_rname
        // maps the internal tmp id to the ABI register name).
        sb.write_string("\t.cfi_offset ")
        sb.write_string(arm64_rname(r, @types.Kx))
        sb.write_string(", -")
        sb.write_string((voff + 8L * ci.to_int64()).to_string())
        sb.write_char('\n')
      }
    }
  }

  let mut lbl = false
  for idx in 0..<fn_.rpo.length() {
    let bid = fn_.rpo[idx]
    let b = fn_.blks[bid]
    let next = if idx + 1 < fn_.rpo.length() { fn_.rpo[idx + 1] } else { -1 }
    if lbl || b.npred > 1 {
      sb.write_string(st.gasloc)
      sb.write_string((arm64_emit_id0[0] + b.rpo_id).to_string())
      sb.write_string(":\n")
    }
    for ins in b.ins {
      arm64_emitins(st, ins)
    }
    lbl = true
    match b.jmp.kind {
      @types.Jhlt => sb.write_string("\tbrk\t#1000\n")
      @types.Jret0 => {
        // C epilogue restores go through emitins for the same reason.
        let mut s = ((st.frame - st.padding) / 4L).to_int()
        for r in @types.arm64_rclob {
          if (fn_.reg & (1UL << r)) != 0UL {
            s = s - 2
            arm64_emitins(
              st,
              @types.Ins::new(
                @types.Load,
                if r >= @types.ARM64_V0 {
                  @types.Kd
                } else {
                  @types.Kl
                },
                @types.Ref::tmp(r),
                @types.Ref::slot(s),
                @types.Ref::none(),
              ),
            )
            if dbg {
              sb.write_string("\t.cfi_restore ")
              sb.write_string(arm64_rname(r, @types.Kx))
              sb.write_char('\n')
            }
          }
        }
        if fn_.has_dynalloc {
          sb.write_string("\tmov sp, x29\n")
        }
        let mut oo = st.frame + 16L
        if fn_.is_vararg && !st.apple {
          oo = oo + 192L
        }
        if oo <= 504L {
          sb.write_string("\tldp\tx29, x30, [sp], ")
          sb.write_string(oo.to_string())
          sb.write_char('\n')
        } else {
          sb.write_string("\tldp\tx29, x30, [sp], 16\n")
          if oo - 16L <= 4095L {
            sb.write_string("\tadd\tsp, sp, #")
            sb.write_string((oo - 16L).to_string())
            sb.write_char('\n')
          } else if oo - 16L <= 65535L {
            sb.write_string("\tmov\tx16, #")
            sb.write_string((oo - 16L).to_string())
            sb.write_char('\n')
            sb.write_string("\tadd\tsp, sp, x16\n")
          } else {
            sb.write_string("\tmov\tx16, #")
            sb.write_string(((oo - 16L) & 0xFFFFL).to_string())
            sb.write_char('\n')
            sb.write_string("\tmovk\tx16, #")
            sb.write_string(((oo - 16) >> 16).to_string())
            sb.write_string(", lsl #16\n")
            sb.write_string("\tadd\tsp, sp, x16\n")
          }
        }
        if dbg {
          sb.write_string("\t.cfi_def_cfa sp, 0\n")
          sb.write_string("\t.cfi_restore w29\n")
          sb.write_string("\t.cfi_restore w30\n")
        }
        sb.write_string("\tret\n")
      }
      @types.Jjmp =>
        if b.jmp.s1 >= 0 && b.jmp.s1 != next {
          sb.write_string("\tb\t" + st.gasloc)
          sb.write_string(
            (arm64_emit_id0[0] + fn_.blks[b.jmp.s1].rpo_id).to_string(),
          )
          sb.write_char('\n')
        } else {
          lbl = false
        }
      _ => {
        let c = b.jmp.kind.index() - @types.Jjfieq.index()
        if c < 0 || c > 17 {
          raise @util.QbeError::Ice(
            "unhandled jump kind " + b.jmp.kind.index().to_string(),
          )
        }
        let mut s1 = b.jmp.s1
        let mut s2 = b.jmp.s2
        let mut neg = false
        if next == b.jmp.s2 {
          let t = s1
          s1 = s2
          s2 = t
        } else {
          neg = true
        }
        sb.write_string("\tb")
        sb.write_string(if neg { arm64_cond_neg[c] } else { arm64_cond[c] })
        sb.write_string("\t" + st.gasloc)
        sb.write_string((arm64_emit_id0[0] + fn_.blks[s2].rpo_id).to_string())
        sb.write_char('\n')
        if s1 >= 0 && s1 != next {
          sb.write_string("\tb\t" + st.gasloc)
          sb.write_string((arm64_emit_id0[0] + fn_.blks[s1].rpo_id).to_string())
          sb.write_char('\n')
        } else {
          lbl = false
        }
      }
    }
  }
  arm64_emit_id0[0] = arm64_emit_id0[0] + fn_.rpo.length()
  // C elf_emitfnfin emits the function type/size after each function; the
  // Mach-O flavor emits nothing.
  if !st.apple {
    sb.write_string(".type ")
    sb.write_string(fn_.name)
    sb.write_string(", @function\n.size ")
    sb.write_string(fn_.name)
    sb.write_string(", .-")
    sb.write_string(fn_.name)
    sb.write_char('\n')
  }
  if dbg {
    sb.write_string("\t.cfi_endproc\n")
  }
}

///|
// Main ARM64 emission entry point for one function.
pub fn emit_arm64(
  fn_ : @types.Fn,
  interner : @util.Interner,
  all_typs : Array[@types.Typ],
  gasloc : String,
  gassym : String,
  apple : Bool,
) -> String raise {
  let _ = all_typs
  let sb = StringBuilder()
  let st = Arm64EmitState::{
    fn_,
    interner,
    sb,
    gasloc,
    gassym,
    apple,
    frame: 0L,
    padding: 0L,
  }
  arm64_emitfn(st)
  sb.to_string()
}

///|
// Resolve the debug variables declared by the builder to DWARF locations.
// Called after register allocation: a value in a register maps to DW_OP_regx,
// one in a stack slot to DW_OP_fbreg (relative to the CFA, which the
// subprogram's DW_AT_frame_base names via DW_OP_call_frame_cfa).
pub fn debug_locs(fn_ : @types.Fn, apple : Bool) -> Array[@dwarf.DbgLoc] {
  let out : Array[@dwarf.DbgLoc] = []
  if fn_.dbg_vars.length() == 0 {
    return out
  }
  let mut o : Int64 = 0
  for r in @types.arm64_rclob {
    if (fn_.reg & (1UL << r)) != 0UL {
      o = o + 1L
    }
  }
  let slot = fn_.slot.to_int64()
  let mut f = slot
  f = (f + 3L) & -4L
  o = o + (o & 1L)
  let padding = 4L * (f - slot)
  let frame = 4L * f + 8L * o
  let voff = if fn_.is_vararg && !apple { 192L } else { 0L }
  for v in fn_.dbg_vars {
    let reg = if v.tmp < @types.Tmp0 { v.tmp } else { fn_.tmps[v.tmp].reg }
    if reg != -1 {
      let dr = if reg >= @types.ARM64_R0 && reg <= @types.ARM64_LR {
        reg - @types.ARM64_R0
      } else if reg >= @types.ARM64_V0 && reg <= @types.ARM64_V30 {
        64 + (reg - @types.ARM64_V0)
      } else {
        -1
      }
      if dr >= 0 {
        out.push(@dwarf.DbgLoc::{ name: v.name, ty: v.ty, kind: 0, value: dr, })
      }
    } else {
      let slot = fn_.tmps[v.tmp].slot
      if slot != -1 {
        let off = arm64_slot_off64(frame, padding, fn_.is_vararg, apple, slot) -
          (frame + 16L + voff)
        out.push(@dwarf.DbgLoc::{
          name: v.name,
          ty: v.ty,
          kind: 1,
          value: off.to_int(),
        })
      }
    }
  }
  out
}
