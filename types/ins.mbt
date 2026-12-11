///|
// Instruction - corresponds to struct Ins in QBE
// In C: struct Ins { uint op:30; Ref to; Ref arg[2]; uint cls:2; }
#derive(Debug, Eq)
pub(all) struct Ins {
  mut op : Op
  mut cls : Class
  mut to : Ref // Destination, Ref::none() if none
  mut arg1 : Ref
  mut arg2 : Ref
  // Inline assembly payload (port extension, op == InlineAsm). The text keeps its
  // %0..%N placeholders. When asm_outputs is empty, %0 is `to` and inputs start
  // at %1. When asm_outputs is non-empty, outputs are %0..%M (where M = asm_outputs.length())
  // and inputs start at %M+1. Keeping the first two inputs in arg1/arg2 means
  // liveness, spilling and register allocation already see them as uses.
  mut asm_text : String
  // Extra inline-asm output operands (port extension). When non-empty, the first
  // output is asm_outputs[0], second is asm_outputs[1], etc., and `to` is unused.
  // Every pass that treats `to` as a definition must also scan this array.
  mut asm_outputs : Array[Ref]
  // Class for each asm_outputs entry (port extension). Same length as asm_outputs.
  mut asm_classes : Array[Class]
  // Extra inline-asm input operands after arg1/arg2 (port extension). Operand
  // numbers are all outputs first, then arg1, arg2, then this array in order.
  // Every pass that scans arg1/arg2 for uses must scan this too.
  mut asm_args : Array[Ref]
  // Unwind landing-pad block id for a call that may unwind (port extension,
  // op == Call). -1 means the call cannot unwind. The emitter records the
  // call-site -> landing-pad mapping in the function's LSDA.
  mut unwind : Int32
}

///|
pub fn Ins::new(op : Op, cls : Class, to : Ref, arg1 : Ref, arg2 : Ref) -> Ins {
  Ins::{
    op,
    cls,
    to,
    arg1,
    arg2,
    asm_text: "",
    asm_outputs: [],
    asm_classes: [],
    asm_args: [],
    unwind: -1,
  }
}

///|
// Load size in bytes (C loadsz).
pub fn Ins::load_size(self : Ins) -> Int32 {
  match self.op {
    Loadsb | Loadub => 1
    Loadsh | Loaduh => 2
    Loadsw | Loaduw => 4
    Load => if self.cls.wide() == 1 { 8 } else { 4 }
    _ => 0
  }
}

///|
// Store size in bytes (C storesz).
pub fn Ins::store_size(self : Ins) -> Int32 {
  match self.op {
    Storeb => 1
    Storeh => 2
    Storew | Stores => 4
    _ => 8
  }
}

///|
// Create an instruction with no destination
pub fn Ins::new_void(op : Op, cls : Class, arg1 : Ref, arg2 : Ref) -> Ins {
  Ins::{
    op,
    cls,
    to: Ref::none(),
    arg1,
    arg2,
    asm_text: "",
    asm_outputs: [],
    asm_classes: [],
    asm_args: [],
    unwind: -1,
  }
}

///|
// Create an inline-assembly instruction. `to` is the output operand (or
// Ref::none()), `ins` are the input temporaries, `text` is the raw assembly
// with %0..%9 placeholders numbered outputs first, then inputs.
pub fn Ins::new_asm(
  cls : Class,
  to : Ref,
  arg1 : Ref,
  arg2 : Ref,
  text : String,
) -> Ins {
  Ins::{
    op: InlineAsm,
    cls,
    to,
    arg1,
    arg2,
    asm_text: text,
    asm_outputs: [],
    asm_classes: [],
    asm_args: [],
    unwind: -1,
  }
}

///|
// Create an inline-assembly instruction with any number of input operands.
// The first two go in the regular argument slots so the existing passes see
// them; the rest live in asm_args.
pub fn Ins::new_asm_n(
  cls : Class,
  to : Ref,
  args : Array[Ref],
  text : String,
) -> Ins {
  let arg1 = if args.length() > 0 { args[0] } else { Ref::none() }
  let arg2 = if args.length() > 1 { args[1] } else { Ref::none() }
  let extra : Array[Ref] = []
  for i in 2..<args.length() {
    extra.push(args[i])
  }
  Ins::{
    op: InlineAsm,
    cls,
    to,
    arg1,
    arg2,
    asm_text: text,
    asm_outputs: [],
    asm_classes: [],
    asm_args: extra,
    unwind: -1,
  }
}

///|
// Create an inline-assembly instruction with multiple outputs and multiple inputs.
// Outputs are numbered %0..%(nout-1), inputs start at %nout.
// Port extension for Rust asm! with multiple out(reg) operands.
pub fn Ins::new_asm_multi(
  outputs : Array[Ref],
  out_classes : Array[Class],
  inputs : Array[Ref],
  text : String,
) -> Ins {
  if outputs.length() == 0 {
    // No outputs: use new_asm_n with empty to
    return Ins::new_asm_n(Kw, Ref::none(), inputs, text)
  }
  if outputs.length() == 1 {
    // Single output: use new_asm_n with to
    return Ins::new_asm_n(out_classes[0], outputs[0], inputs, text)
  }
  // Multiple outputs: use asm_outputs array
  let arg1 = if inputs.length() > 0 { inputs[0] } else { Ref::none() }
  let arg2 = if inputs.length() > 1 { inputs[1] } else { Ref::none() }
  let extra_inputs : Array[Ref] = []
  for i in 2..<inputs.length() {
    extra_inputs.push(inputs[i])
  }
  Ins::{
    op: InlineAsm,
    cls: out_classes[0],
    to: Ref::none(),
    arg1,
    arg2,
    asm_text: text,
    asm_outputs: outputs,
    asm_classes: out_classes,
    asm_args: extra_inputs,
    unwind: -1,
  }
}

///|
// Phi node argument: value + source block id
#derive(Debug, Eq)
pub(all) struct PhiArg {
  mut value : Ref
  mut blk_id : Int32
}

///|
// Phi instruction - corresponds to struct Phi in QBE
#derive(Debug, Eq)
pub(all) struct Phi {
  mut cls : Class
  mut to : Ref
  args : Array[PhiArg]
}

///|
pub fn Phi::new(to : Ref, cls : Class) -> Phi {
  Phi::{ to, cls, args: [], }
}
