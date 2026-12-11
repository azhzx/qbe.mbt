///|
// azhzx/qbe — a lightweight QBE-style compiler backend in MoonBit.
//
// This package exposes a unified compilation entry point on top of the
// per-stage packages (`lexer`, `parser`, `cfg`, `ssa`, `fold`,
// `target_amd64/abi`, `target_amd64/isel`, `live`, `spill`, `rega`,
// `target_amd64/emit`).
//
// # Example
// ```mbt check
// test {
//   let src =
//     #|export function w $add(w %a, w %b) {
//     #|@start
//     #|  %s =w add %a, %b
//     #|  ret %s
//     #|}
//     #|
//   match compile(src) {
//     Ok(assembly) =>
//       assert_true(
//         assembly.contains("addl") &&
//         assembly.contains("add:") &&
//         assembly.contains("ret"),
//       )
//     Err(_) => fail("compile failed")
//   }
// }
// ```

///|
// Compile IL source text to GAS assembly (target: amd64_sysv).
//
// `gas` selects the GAS flavor: "e" for ELF (Linux, `.L` labels) and "m" for
// Mach-O (macOS, `L` labels and `_` symbol prefix).
//
// Returns the generated assembly, or a `@util.QbeError` describing a lexing,
// parsing, or internal compiler error.
//
// # Example
// ```mbt check
// test {
//   let src = "export function w $one() { @start ret 1 }\n"
//   let assembly = match compile(src) {
//     Ok(assembly) => assembly
//     Err(_) => fail("compile failed")
//   }
//   assert_true(assembly.contains("one:"))
// }
// ```
pub fn compile(
  text : String,
  gas~ : String = "e",
) -> Result[String, @util.QbeError] {
  try compile_raise(text, gas) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    r => Ok(r)
  }
}

///|
// Compile IL source text and return the staged debug dumps selected by `flags`.
//
// `flags` is a string of QBE debug flag characters (combinable): `P` parse,
// `M` memory optimization, `N` SSA construction, `C` copy elimination, `F`
// constant folding, `A` ABI lowering, `I` instruction selection, `L` liveness,
// `S` spill, `R` register allocation. Assembly output is suppressed in debug
// mode, matching the reference CLI.
//
// # Example
// ```mbt check
// test {
//   let src = "export function w $one() { @start ret 1 }\n"
//   let dump = match compile_debug(src, "PN") {
//     Ok(dump) => dump
//     Err(_) => fail("compile failed")
//   }
//   assert_true(dump.contains("> After parsing:"))
// }
// ```
pub fn compile_debug(
  text : String,
  flags : String,
  apple~ : Bool = false,
) -> Result[String, @util.QbeError] {
  try compile_debug_raise(text, flags, apple~) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    r => Ok(r)
  }
}

///|
// Assembly-producing compile, raising `@util.QbeError` on failure.
fn compile_raise(text : String, gas : String) -> String raise {
  @types.init_amd64_target()
  let (gasloc, gassym, apple) = gas_setting(gas)
  let (funcs, datas, order, typs, interner) = parse_module(text, "<input>")
  let sb = StringBuilder::StringBuilder()
  emit_module(funcs, datas, order, typs, interner, gasloc, gassym, apple, sb)
  sb.to_string()
}

///|
// Debug-dump compile, raising `@util.QbeError` on failure.
fn compile_debug_raise(
  text : String,
  flags : String,
  apple~ : Bool = false,
) -> String raise {
  @types.init_amd64_target()
  let (funcs, _, _, typs, interner) = parse_module(text, "<input>")
  let dbg = dbg_from_flags(flags)
  let out = StringBuilder::StringBuilder()
  for fn_ in funcs {
    out.write_string("**** Function \{fn_.name} ****")
    run_passes(fn_, interner, typs, dbg, out, apple~)
    out.write_string("\n")
  }
  out.to_string()
}

///|
// Compile IL source text to WAT (WebAssembly Text format).
//
// Returns the generated WAT module, or a `@util.QbeError` describing
// a lexing, parsing, or internal compiler error.
//
// # Example
// ```mbt check
// test {
//   let src = "export function w $one() { @start ret 1 }\n"
//   let wat = match compile_wasm(src) {
//     Ok(wat) => wat
//     Err(_) => fail("wasm compile failed")
//   }
//   assert_true(wat.contains("(func $one"))
//   assert_true(wat.contains("i32.const 1"))
// }
// ```
pub fn compile_wasm(text : String) -> Result[String, @util.QbeError] {
  try compile_wasm_raise(text) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    r => Ok(r)
  }
}

///|
// Compile IL source text to WAT and return staged debug dumps.
//
// # Example
// ```mbt check
// test {
//   let src = "export function w $one() { @start ret 1 }\n"
//   let dump = match compile_wasm_debug(src, "PN") {
//     Ok(dump) => dump
//     Err(_) => fail("wasm compile failed")
//   }
//   assert_true(dump.contains("> After parsing:"))
// }
// ```
pub fn compile_wasm_debug(
  text : String,
  flags : String,
) -> Result[String, @util.QbeError] {
  try compile_wasm_debug_raise(text, flags) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    r => Ok(r)
  }
}

///|
// Wasm compile, raising `@util.QbeError` on failure.
fn compile_wasm_raise(text : String) -> String raise {
  let (funcs, datas, order, typs, interner) = parse_module(text, "<input>")
  let sb = StringBuilder::StringBuilder()
  emit_wasm_module(funcs, datas, order, typs, interner, sb)
  sb.to_string()
}

///|
// Wasm debug-dump compile, raising `@util.QbeError` on failure.
fn compile_wasm_debug_raise(text : String, flags : String) -> String raise {
  let (funcs, _, _, typs, interner) = parse_module(text, "<input>")
  let dbg = dbg_from_flags(flags)
  let out = StringBuilder::StringBuilder()
  for fn_ in funcs {
    out.write_string("**** Function \{fn_.name} ****")
    run_passes_wasm(fn_, interner, typs, dbg, out)
    out.write_string("\n")
  }
  out.to_string()
}

///|
// Compile IL source text to RISC-V GAS assembly (target: rv64).
//
// Returns the generated assembly, or a `@util.QbeError` describing a lexing,
// parsing, or internal compiler error.
//
// # Example
// ```mbt check
// test {
//   let src = "export function w $one() { @start ret 1 }\n"
//   let assembly = match compile_rv64(src) {
//     Ok(assembly) => assembly
//     Err(_) => fail("rv64 compile failed")
//   }
//   assert_true(assembly.contains("one:"))
//   assert_true(assembly.contains("li"))
// }
// ```
pub fn compile_rv64(
  text : String,
  gas~ : String = "e",
) -> Result[String, @util.QbeError] {
  try compile_rv64_raise(text, gas) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    r => Ok(r)
  }
}

///|
// Compile IL source text to RISC-V assembly and return staged debug dumps.
//
// # Example
// ```mbt check
// test {
//   let src = "export function w $one() { @start ret 1 }\n"
//   let dump = match compile_rv64_debug(src, "PN") {
//     Ok(dump) => dump
//     Err(_) => fail("rv64 compile failed")
//   }
//   assert_true(dump.contains("> After parsing:"))
// }
// ```
pub fn compile_rv64_debug(
  text : String,
  flags : String,
) -> Result[String, @util.QbeError] {
  try compile_rv64_debug_raise(text, flags) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    r => Ok(r)
  }
}

///|
// RISC-V compile, raising `@util.QbeError` on failure.
fn compile_rv64_raise(text : String, gas : String) -> String raise {
  @types.init_rv64_target()
  let (funcs, datas, order, typs, interner) = parse_module(text, "<input>")
  let (gasloc, gassym, _apple) = gas_setting(gas)
  let sb = StringBuilder::StringBuilder()
  emit_rv64_module(funcs, datas, order, typs, interner, gasloc, gassym, sb)
  sb.to_string()
}

///|
// RISC-V debug-dump compile, raising `@util.QbeError` on failure.
fn compile_rv64_debug_raise(text : String, flags : String) -> String raise {
  @types.init_rv64_target()
  let (funcs, _, _, typs, interner) = parse_module(text, "<input>")
  let dbg = dbg_from_flags(flags)
  let out = StringBuilder::StringBuilder()
  for fn_ in funcs {
    out.write_string("**** Function \{fn_.name} ****")
    run_passes_rv64(fn_, interner, typs, dbg, out)
    out.write_string("\n")
  }
  out.to_string()
}

///|
// Compile IL source text to LoongArch64 GAS assembly (target: la64, LP64D
// ABI).
//
// `gas` selects the GAS flavor: "e" for ELF (Linux, `.L` labels) and "m" for
// Mach-O (macOS, `L` labels and `_` symbol prefix).
//
// Returns the generated assembly, or a `@util.QbeError` describing a lexing,
// parsing, or internal compiler error.
//
// # Example
// ```mbt check
// test {
//   let src = "export function w $one() { @start ret 1 }\n"
//   let assembly = match compile_la64(src) {
//     Ok(assembly) => assembly
//     Err(_) => fail("la64 compile failed")
//   }
//   assert_true(assembly.contains("one:"))
//   assert_true(assembly.contains("li.d $a0, 1"))
// }
// ```
pub fn compile_la64(
  text : String,
  gas~ : String = "e",
) -> Result[String, @util.QbeError] {
  try compile_la64_raise(text, gas) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    r => Ok(r)
  }
}

///|
// Compile IL source text to LoongArch assembly and return staged debug dumps.
//
// # Example
// ```mbt check
// test {
//   let src = "export function w $one() { @start ret 1 }\n"
//   let dump = match compile_la64_debug(src, "PN") {
//     Ok(dump) => dump
//     Err(_) => fail("la64 compile failed")
//   }
//   assert_true(dump.contains("> After parsing:"))
// }
// ```
pub fn compile_la64_debug(
  text : String,
  flags : String,
) -> Result[String, @util.QbeError] {
  try compile_la64_debug_raise(text, flags) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    r => Ok(r)
  }
}

///|
// LoongArch compile, raising `@util.QbeError` on failure.
fn compile_la64_raise(text : String, gas : String) -> String raise {
  @types.init_la64_target()
  let (funcs, datas, order, typs, interner) = parse_module(text, "<input>")
  let (gasloc, gassym, _apple) = gas_setting(gas)
  let sb = StringBuilder::StringBuilder()
  emit_la64_module(funcs, datas, order, typs, interner, gasloc, gassym, sb)
  sb.to_string()
}

///|
// LoongArch debug-dump compile, raising `@util.QbeError` on failure.
fn compile_la64_debug_raise(text : String, flags : String) -> String raise {
  @types.init_la64_target()
  let (funcs, _, _, typs, interner) = parse_module(text, "<input>")
  let dbg = dbg_from_flags(flags)
  let out = StringBuilder::StringBuilder()
  for fn_ in funcs {
    out.write_string("**** Function \{fn_.name} ****")
    run_passes_la64(fn_, interner, typs, dbg, out)
    out.write_string("\n")
  }
  out.to_string()
}

///|
// Compile IL source text to ARM64 (AArch64, AAPCS64 ELF) GAS assembly.
//
// `gas` selects the GAS flavor: "e" for ELF (Linux, `.L` labels) and "m" for
// Mach-O (macOS, `L` labels and `_` symbol prefix).
//
// Returns the generated assembly, or a `@util.QbeError` describing a lexing,
// parsing, or internal compiler error.
//
// # Example
// ```mbt check
// test {
//   let src = "export function w $one() { @start ret 1 }\n"
//   let assembly = match compile_arm64(src) {
//     Ok(assembly) => assembly
//     Err(_) => fail("arm64 compile failed")
//   }
//   assert_true(assembly.contains("one:"))
//   assert_true(assembly.contains("mov\tw0, #1"))
// }
// ```
pub fn compile_arm64(
  text : String,
  gas~ : String = "e",
) -> Result[String, @util.QbeError] {
  try compile_arm64_raise(text, gas) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    r => Ok(r)
  }
}

///|
// Supported machine targets. Keeping target selection in the library prevents
// callers such as the CLI from duplicating the backend dispatch policy.
pub(all) enum Target {
  Amd64Sysv
  Amd64Win
  Wasm32
  Rv64
  La64
  Arm64
}

///|
// Compile using a selected backend. `gas` is ignored by wasm and is accepted
// for all targets so callers can share one output path.
pub fn compile_target(
  text : String,
  target : Target,
  gas~ : String = "e",
) -> Result[String, @util.QbeError] {
  match target {
    Target::Amd64Sysv => compile(text, gas~)
    Target::Amd64Win => compile_win(text)
    Target::Wasm32 => compile_wasm(text)
    Target::Rv64 => compile_rv64(text, gas~)
    Target::La64 => compile_la64(text, gas~)
    Target::Arm64 => compile_arm64(text, gas~)
  }
}

///|
// Compile independently scoped source files to one output stream.
// Each pair is (file name, source text).
pub fn compile_sources(
  sources : Array[(String, String)],
  target : Target,
  gas~ : String = "e",
) -> Result[String, @util.QbeError] {
  try compile_sources_raise(sources, target, gas) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    s => Ok(s)
  }
}

///|
fn compile_sources_raise(
  sources : Array[(String, String)],
  target : Target,
  gas : String,
) -> String raise {
  reset_output_state()
  let sb = StringBuilder::StringBuilder()
  let (gasloc, gassym, apple) = match target {
    Wasm32 => (".L", "", false)
    // PE has no symbol prefix and uses "L" for assembler-local labels.
    Amd64Win => ("L", "", false)
    _ => gas_setting(gas)
  }
  let mut cu_name = "<input>"
  let mut cu_dir = "."
  let mut have_cu = false
  try {
    for (file, text) in sources {
      match target {
        Amd64Sysv | Wasm32 => @types.init_amd64_target()
        Amd64Win => @types.init_amd64_win_target()
        Arm64 => @types.init_arm64_target()
        Rv64 => @types.init_rv64_target()
        La64 => @types.init_la64_target()
      }
      let (funcs, datas, order, typs, interner) = parse_module(text, file)
      if !have_cu && funcs.length() > 0 {
        let (name, dir) = dbg_cu_info(order)
        cu_name = if funcs[0].dbg_name != "" { funcs[0].dbg_name } else { name }
        cu_dir = if funcs[0].dbg_dir != "" { funcs[0].dbg_dir } else { dir }
        have_cu = true
      }
      match target {
        Amd64Sysv =>
          emit_module(
            funcs,
            datas,
            order,
            typs,
            interner,
            gasloc,
            gassym,
            apple,
            sb,
            reset=false,
            finish=false,
          )
        Amd64Win =>
          emit_module(
            funcs,
            datas,
            order,
            typs,
            interner,
            gasloc,
            gassym,
            apple,
            sb,
            reset=false,
            finish=false,
            windows=true,
          )
        Arm64 =>
          emit_arm64_module(
            funcs,
            datas,
            order,
            typs,
            interner,
            gasloc,
            gassym,
            apple,
            sb,
            reset=false,
            finish=false,
          )
        Rv64 =>
          emit_rv64_module(
            funcs,
            datas,
            order,
            typs,
            interner,
            gasloc,
            gassym,
            sb,
            reset=false,
            finish=false,
          )
        La64 =>
          emit_la64_module(
            funcs,
            datas,
            order,
            typs,
            interner,
            gasloc,
            gassym,
            sb,
            reset=false,
            finish=false,
          )
        Wasm32 => emit_wasm_module(funcs, datas, order, typs, interner, sb)
      }
    }
    if @util.debug_info() && @dwarf.has_info() {
      @dwarf.emit_debug_info(gasloc, cu_name, cu_dir, apple, sb)
    }
    match target {
      Amd64Sysv | Arm64 => @emit_amd64.gasemitfin(gasloc, apple, sb)
      Amd64Win => @emit_amd64.gasemitfin(gasloc, apple, sb, windows=true)
      Rv64 => @emit_rv64.gasemitfin_rv64(gasloc, sb)
      La64 => @emit_la64.gasemitfin_la64(gasloc, sb)
      Wasm32 => ()
    }
  } catch {
    e => {
      reset_output_state()
      raise e
    }
  }
  reset_output_state()
  sb.to_string()
}

///|
// Compile debug dumps using a selected backend.
pub fn compile_target_debug(
  text : String,
  target : Target,
  flags : String,
  apple~ : Bool = false,
) -> Result[String, @util.QbeError] {
  match target {
    Target::Amd64Sysv => compile_debug(text, flags, apple~)
    Target::Amd64Win => compile_win_debug(text, flags)
    Target::Wasm32 => compile_wasm_debug(text, flags)
    Target::Rv64 => compile_rv64_debug(text, flags)
    Target::La64 => compile_la64_debug(text, flags)
    Target::Arm64 => compile_arm64_debug(text, flags, apple~)
  }
}

///|
// Debug mode still writes the \`.file N "path"\` directives to the output
// stream (reference main.c dbgfile), while pass dumps go to stderr.
pub fn compile_target_debug_files(
  text : String,
  target : Target,
  flags : String,
  apple~ : Bool = false,
) -> Result[(String, String), @util.QbeError] {
  let files = try {
    let (_, _, order, _, _) = parse_module(text, "<input>")
    let sb = StringBuilder::new()
    for item in order {
      if item.has_prefix("dbgfile:") {
        @util.emit_dbgfile(item[8:].to_owned(), sb)
      }
    }
    sb.to_string()
  } catch {
    @util.QbeError::ParseError(f, l, m) =>
      return Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) =>
      return Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => return Err(@util.QbeError::Ice(m))
    e => return Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    s => s
  }
  match compile_target_debug(text, target, flags, apple~) {
    Ok(dump) => Ok((files, dump))
    Err(e) => Err(e)
  }
}

///|
// Compile IL source text to ARM64 assembly and return staged debug dumps.
//
// # Example
// ```mbt check
// test {
//   let src = "export function w $one() { @start ret 1 }\n"
//   let dump = match compile_arm64_debug(src, "PN") {
//     Ok(dump) => dump
//     Err(_) => fail("arm64 compile failed")
//   }
//   assert_true(dump.contains("> After parsing:"))
// }
// ```
pub fn compile_arm64_debug(
  text : String,
  flags : String,
  apple~ : Bool = false,
) -> Result[String, @util.QbeError] {
  try compile_arm64_debug_raise(text, flags, apple~) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    r => Ok(r)
  }
}

///|
// ARM64 compile, raising `@util.QbeError` on failure.
fn compile_arm64_raise(text : String, gas : String) -> String raise {
  @types.init_arm64_target()
  let (funcs, datas, order, typs, interner) = parse_module(text, "<input>")
  let (gasloc, gassym, apple) = gas_setting(gas)
  let sb = StringBuilder::StringBuilder()
  emit_arm64_module(
    funcs, datas, order, typs, interner, gasloc, gassym, apple, sb,
  )
  sb.to_string()
}

///|
// ARM64 debug-dump compile, raising `@util.QbeError` on failure.
fn compile_arm64_debug_raise(
  text : String,
  flags : String,
  apple~ : Bool = false,
) -> String raise {
  @types.init_arm64_target()
  let (funcs, _, _, typs, interner) = parse_module(text, "<input>")
  let dbg = dbg_from_flags(flags)
  let out = StringBuilder::StringBuilder()
  for fn_ in funcs {
    out.write_string("**** Function \{fn_.name} ****")
    run_passes_arm64(fn_, interner, typs, dbg, apple, out)
    out.write_string("\n")
  }
  out.to_string()
}

///|
// Route B (self-contained): compile the module and return the binary arm64
// instruction words of every function, in definition order. No assembler or
// linker is involved; the words feed object/macho.mbt or the in-memory JIT.
pub fn compile_arm64_bin(text : String) -> Array[Array[Int32]] raise {
  @types.init_arm64_target()
  let (funcs, _datas, _order, typs, interner) = parse_module(text, "<input>")
  let out = StringBuilder::StringBuilder()
  @types.fp_stash_reset()
  @emit_arm64.arm64_emit_reset()
  let res : Array[Array[Int32]] = []
  for fn_ in funcs {
    run_passes_arm64(
      fn_,
      interner,
      typs,
      DbFlags::new(),
      true,
      out,
      from_c=true,
    )
    res.push(@emit_arm64.emit_arm64_bin_fn(fn_, interner, true))
  }
  res
}

///|
// Route B (self-contained), linked: all functions in one contiguous text blob
// with intra-module direct calls patched. This is what the in-memory JIT and
// the future Mach-O writer consume.
pub fn compile_arm64_bin_module(
  text : String,
) -> @emit_arm64.Arm64BinModule raise {
  @types.init_arm64_target()
  let (funcs, datas, _order, typs, interner) = parse_module(text, "<input>")
  let out = StringBuilder::StringBuilder()
  @types.fp_stash_reset()
  for fn_ in funcs {
    run_passes_arm64(
      fn_,
      interner,
      typs,
      DbFlags::new(),
      true,
      out,
      from_c=true,
    )
  }
  @emit_arm64.emit_arm64_bin_module(funcs, datas, interner, true)
}

///|
// Parameter class codes (0=w, 1=l, 2=s, 3=d) and the return class code (-1 for
// void) of a function in IL text, for CLI JIT call dispatch. Called before the
// backend passes, which consume the Par instructions.
pub fn arm64_function_signature(
  text : String,
  name : String,
) -> (Array[Int32], Int32) raise {
  @types.init_arm64_target()
  let (funcs, _, _, _, _) = parse_module(text, "<input>")
  for fn_ in funcs {
    if fn_.name == name {
      let params : Array[Int32] = []
      let start = fn_.blks[fn_.start_id]
      for ins in start.ins {
        if ins.op == @types.Par {
          params.push(ins.cls.code())
        } else {
          break
        }
      }
      let mut ret = -1
      for id in fn_.def_order {
        match fn_.blks[id].jmp.kind {
          @types.Jretw
          | @types.Jretsb
          | @types.Jretub
          | @types.Jretsh
          | @types.Jretuh => {
            ret = 0
            break
          }
          @types.Jretl => {
            ret = 1
            break
          }
          @types.Jrets => {
            ret = 2
            break
          }
          @types.Jretd => {
            ret = 3
            break
          }
          @types.Jretc => {
            ret = -2
            break
          }
          _ => ()
        }
      }
      return (params, ret)
    }
  }
  raise @util.QbeError::CompileError("no function named " + name)
}

///|
// Like compile_arm64_bin_module but keeps external (undefined) symbols as
// fixups, for the in-memory JIT loader.
pub fn compile_arm64_bin_module_ex(
  text : String,
) -> (@emit_arm64.Arm64BinModule, @emit_arm64.Arm64BinFixups) raise {
  @types.init_arm64_target()
  let (funcs, datas, _order, typs, interner) = parse_module(text, "<input>")
  let out = StringBuilder::StringBuilder()
  @types.fp_stash_reset()
  for fn_ in funcs {
    run_passes_arm64(
      fn_,
      interner,
      typs,
      DbFlags::new(),
      true,
      out,
      from_c=true,
    )
  }
  @emit_arm64.emit_arm64_bin_module_ex(funcs, datas, interner, true)
}

///|
// Route B (self-contained) object emission: a Mach-O arm64 object built from
// the binary emitter, with BRANCH26 / PAGE21 / PAGEOFF12 relocations. No clang.
pub fn compile_arm64_object(text : String) -> Bytes raise {
  @types.init_arm64_target()
  let (funcs, datas, _order, typs, interner) = parse_module(text, "<input>")
  let out = StringBuilder::StringBuilder()
  @types.fp_stash_reset()
  for fn_ in funcs {
    run_passes_arm64(
      fn_,
      interner,
      typs,
      DbFlags::new(),
      true,
      out,
      from_c=true,
    )
  }
  @emit_arm64.emit_arm64_object(funcs, datas, interner, true)
}

///|
// Compile an already-constructed module (e.g. from `ir_builder`) to a
// self-contained Mach-O arm64 object. The caller owns the IR; the arm64 target
// is selected here so the ABI/isel passes see the right configuration.
pub fn compile_ir_object(
  funcs : Array[@types.Fn],
  datas : Array[@types.Dat],
  typs : Array[@types.Typ],
  interner : @util.Interner,
) -> Bytes raise {
  @types.init_arm64_target()
  @types.fp_stash_reset()
  let out = StringBuilder::StringBuilder()
  for fn_ in funcs {
    run_passes_arm64(
      fn_,
      interner,
      typs,
      DbFlags::new(),
      true,
      out,
      from_c=true,
    )
  }
  @emit_arm64.emit_arm64_object(funcs, datas, interner, true)
}

///|
// Compile an already-constructed module to a linked, self-contained arm64 code
// image (Route B). Suitable for the in-memory JIT via `run_asm.ExecBlock`.
pub fn compile_ir_bin_module(
  funcs : Array[@types.Fn],
  datas : Array[@types.Dat],
  typs : Array[@types.Typ],
  interner : @util.Interner,
) -> @emit_arm64.Arm64BinModule raise {
  @types.init_arm64_target()
  @types.fp_stash_reset()
  let out = StringBuilder::StringBuilder()
  for fn_ in funcs {
    run_passes_arm64(
      fn_,
      interner,
      typs,
      DbFlags::new(),
      true,
      out,
      from_c=true,
    )
  }
  @emit_arm64.emit_arm64_bin_module(funcs, datas, interner, true)
}

///|
// Like compile_ir_bin_module but keeps external (undefined) calls and data
// addresses as fixups, for the in-memory JIT loader.
pub fn compile_ir_bin_module_ex(
  funcs : Array[@types.Fn],
  datas : Array[@types.Dat],
  typs : Array[@types.Typ],
  interner : @util.Interner,
) -> (@emit_arm64.Arm64BinModule, @emit_arm64.Arm64BinFixups) raise {
  @types.init_arm64_target()
  @types.fp_stash_reset()
  let out = StringBuilder::StringBuilder()
  for fn_ in funcs {
    run_passes_arm64(
      fn_,
      interner,
      typs,
      DbFlags::new(),
      true,
      out,
      from_c=true,
    )
  }
  @emit_arm64.emit_arm64_bin_module_ex(funcs, datas, interner, true)
}

///|
// Compile an already-constructed module to arm64 assembly text. `order`
// interleaves "f" (function) and "d" (data section) in definition order.
pub fn compile_ir_asm(
  funcs : Array[@types.Fn],
  datas : Array[@types.Dat],
  order : Array[String],
  typs : Array[@types.Typ],
  interner : @util.Interner,
  gas~ : String = "e",
) -> String raise {
  @types.init_arm64_target()
  let (gasloc, gassym, apple) = gas_setting(gas)
  let sb = StringBuilder::StringBuilder()
  emit_arm64_module(
    funcs, datas, order, typs, interner, gasloc, gassym, apple, sb,
  )
  sb.to_string()
}

///|
pub type Arm64BinModule = @emit_arm64.Arm64BinModule

///|
pub type Arm64BinFixups = @emit_arm64.Arm64BinFixups

///|
// Convenience re-exports of the core IR types from `types`.
// Use `@qbe.Fn`, `@qbe.Ref`, ... instead of reaching into `@types` when the
// intent is "the module's public IR".

pub type Fn = @types.Fn

///|
pub type Blk = @types.Blk

///|
pub type Ins = @types.Ins

///|
pub type Tmp = @types.Tmp

///|
pub type Ref = @types.Ref

///|
pub type Con = @types.Con

///|
pub type Op = @types.Op

///|
pub type Jump = @types.Jump

///|
pub type Dat = @types.Dat

///|
pub type Typ = @types.Typ

///|
pub type BSet = @types.BSet

///|
pub type Class = @types.Class

///|
// Re-export the interpreter value type: `@qbe.VInt`, `@qbe.VFloat`,
// `@qbe.VDouble`, `@qbe.VVoid`.
pub using @interp {type InterpValue}

///|
// Interpret the IL source text directly: parse the module, lay out the data
// segment, and execute the function named `entry` (like `lli` for LLVM IR).
//
// Arguments are passed positionally; `w`/`l` parameters take `VInt`, `s`
// takes `VFloat` and `d` takes `VDouble`. External calls are resolved
// against the built-in runtime (`putchar`, `puts`, `printf`, `malloc`,
// `free`, `exit`) and, when provided, the `hook` callback first. `exit(n)`
// inside the program ends interpretation with `VInt(n)`.
//
// # Example
// ```mbt check
// async test "interpret factorial" {
//   let src =
//     #|export function l $fact(l %n) {
//     #|@start
//     #|  %c =w cslel %n, 1
//     #|  jnz %c, @base, @rec
//     #|
//     #|@base
//     #|  ret %n
//     #|
//     #|@rec
//     #|  %m =l sub %n, 1
//     #|  %r =l call $fact(l %m)
//     #|  %p =l mul %n, %r
//     #|  ret %p
//     #|}
//     #|
//   match interpret(src, args=[@interp.VInt(10)]) {
//     Ok(@interp.VInt(v)) => assert_eq(v, 3628800L)
//     Ok(_) => fail("unexpected result kind")
//     Err(_) => fail("interpret failed")
//   }
// }
// ```
pub fn interpret(
  src : String,
  entry~ : String = "main",
  args~ : Array[@interp.InterpValue] = [],
  max_steps~ : Int32 = 10000000,
  max_depth~ : Int32 = 10000,
  hook~ : ((String, Array[@interp.InterpValue]) -> @interp.InterpValue?)? = None,
) -> Result[(@interp.InterpValue, String), @util.QbeError] {
  try {
    let (funcs, datas, _order, _typs, interner) = parse_module(src, "<input>")
    @interp.run_module(
      funcs,
      datas,
      interner,
      entry,
      args,
      max_steps~,
      max_depth~,
      hook~,
    )
  } catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  }
}

///|
// Windows x64 compile, raising `@util.QbeError` on failure.
fn compile_win_raise(text : String) -> String raise {
  @types.init_amd64_win_target()
  let (funcs, datas, order, typs, interner) = parse_module(text, "<input>")
  let sb = StringBuilder::StringBuilder()
  emit_module(
    funcs,
    datas,
    order,
    typs,
    interner,
    "L",
    "",
    false,
    sb,
    windows=true,
  )
  sb.to_string()
}

///|
// Windows x64 debug-dump compile, raising `@util.QbeError` on failure.
fn compile_win_debug_raise(text : String, flags : String) -> String raise {
  @types.init_amd64_win_target()
  let (funcs, _, _, typs, interner) = parse_module(text, "<input>")
  let dbg = dbg_from_flags(flags)
  let out = StringBuilder::StringBuilder()
  for fn_ in funcs {
    out.write_string("**** Function \{fn_.name} ****")
    run_passes_win(fn_, interner, typs, dbg, out)
    out.write_string("\n")
  }
  out.to_string()
}

///|
// Compile IL to Windows x64 (PE) assembly text.
pub fn compile_win(text : String) -> Result[String, @util.QbeError] {
  try compile_win_raise(text) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    r => Ok(r)
  }
}

///|
// Compile IL to Windows x64 staged debug dumps.
pub fn compile_win_debug(
  text : String,
  flags : String,
) -> Result[String, @util.QbeError] {
  try compile_win_debug_raise(text, flags) catch {
    @util.QbeError::ParseError(f, l, m) =>
      Err(@util.QbeError::ParseError(f, l, m))
    @util.QbeError::CompileError(m) => Err(@util.QbeError::CompileError(m))
    @util.QbeError::Ice(m) => Err(@util.QbeError::Ice(m))
    e => Err(@util.QbeError::Ice("\{e}"))
  } noraise {
    r => Ok(r)
  }
}
///|
// Diagnostic: parse the IL and describe the control-flow graph of every
// function (block names, jump successors, RPO). Used to debug SSA failures
// whose message alone does not reveal which block the parser actually built.
pub fn dump_cfg(text : String) -> String raise {
  let (funcs, _datas, _order, _typs, _interner) = parse_module(text, "<input>")
  let out = StringBuilder::new()
  for fn_ in funcs {
    out.write_string("function \{fn_.name} start=\{fn_.start_id} nblk=\{fn_.blks.length()}\n")
    for b in fn_.blks {
      out.write_string("  @\{b.name} s1=\{b.jmp.s1} s2=\{b.jmp.s2} idom=\{b.idom}\n")
    }
    @cfg.fillrpo(fn_)
    out.write_string("  rpo:")
    for r in fn_.rpo {
      out.write_string(" @\{fn_.blks[r].name}")
    }
    out.write_string("\n")
  }
  out.to_string()
}
