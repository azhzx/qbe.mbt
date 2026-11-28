///|
// CLI failure state: upstream qbe exits 1 on the first error (parse.c err()
// and main.c exit(1)); the port used to print the message and still exit 0,
// which breaks any build system that checks the status.
let cli_failed : Array[Bool] = [false]

///|
async fn cli_fail(msg : String) -> Unit {
  @util.eprint(msg)
  cli_failed[0] = true
}

///|
// QBE compiler backend - MoonBit implementation
// Entry point for the CLI. A thin wrapper over the `@qbe` library API: it
// handles argument parsing and file I/O, and delegates the pipeline to the
// selected target backend (amd64_sysv, amd64_win, wasm, rv64, la64, or arm64).

///|
// CLI command specification. @argparse auto-generates -h/--help from this.
let cmd : @argparse.Command = @argparse.Command(
  "qbe",
  about="QBE compiler backend (MoonBit port) — targets: amd64_sysv (default), amd64_win, wasm, rv64, la64, arm64; --run FUNC[,ARG]... or --run FILE.ssa interprets the SSA directly",
  options=[
    // main.c's getopt accepts -o/-t/-d repeatedly; the last -o and -t win and
    // every -d flag byte accumulates. Append keeps the occurrences in order.
    @argparse.OptionArg(
      "output",
      short='o',
      action=@argparse.OptionAction::Append,
    ),
    @argparse.OptionArg(
      "target",
      short='t',
      action=@argparse.OptionAction::Append,
    ),
    @argparse.OptionArg("gas", short='G', action=@argparse.OptionAction::Append),
    @argparse.OptionArg(
      "debug",
      short='d',
      action=@argparse.OptionAction::Append,
    ),
    @argparse.OptionArg(
      "run",
      about="interpret the SSA: FUNC[,ARG]... or FILE.ssa (entry main)",
    ),
    @argparse.OptionArg("emit"),
    @argparse.OptionArg(
      "jit",
      about="compile to in-process arm64 machine code and call FUNC[,ARG]... (route B, no toolchain)",
    ),
    @argparse.OptionArg(
      "run-asm",
      about="emit arm64 assembly, assemble/link it with clang and call FUNC[,ARG] (route A)",
    ),
    @argparse.OptionArg("run-wasm"),
    @argparse.OptionArg("out-dir"),
  ],
  flags=[
    @argparse.FlagArg(
      "clang",
      long="clang",
      about="use the clang-backed arm64 backend for --emit obj (default: self-contained)",
    ),
    @argparse.FlagArg(
      "debug-info",
      short='g',
      long="debug-info",
      about="emit DWARF debug info (CFI) in the assembly",
    ),
  ],
  positionals=[
    @argparse.PositionArg("file", num_args=@argparse.ValueRange(lower=0)),
  ],
  // No argument on a terminal shows help (see wants_interactive_help); piped
  // input with no argument still reads stdin, as upstream QBE does.
  arg_required_else_help=false,
)

///|
// ASCII banner shown by `qbe --help` and by a bare `qbe` on a terminal.
let help_art : String =
  #|  ██████╗ ██████╗ ███████╗    ███╗   ███╗██████╗ ████████╗
  #| ██╔═══██╗██╔══██╗██╔════╝    ████╗ ████║██╔══██╗╚══██╔══╝
  #| ██║   ██║██████╔╝█████╗      ██╔████╔██║██████╔╝   ██║
  #| ██║▄▄ ██║██╔══██╗██╔══╝      ██║╚██╔╝██║██╔══██╗   ██║
  #| ╚██████╔╝██████╔╝███████╗    ██║ ╚═╝ ██║██████╔╝   ██║
  #|  ╚══▀▀═╝ ╚═════╝ ╚══════╝    ╚═╝     ╚═╝╚═════╝    ╚═╝
  #|                      Qbe.mbt

///|
fn help_text() -> String {
  help_art + "\n\n" + cmd.render_help()
}

///|
// A bare `qbe` on an interactive terminal prints help instead of blocking on
// stdin; piped input still compiles, as upstream QBE does.
fn wants_interactive_help(argv : Array[String]) -> Bool {
  if argv.length() <= 1 && @native.mbt_native_stdin_is_tty() != 0 {
    return true
  }
  for i in 1..<argv.length() {
    if argv[i] == "-h" || argv[i] == "--help" {
      return true
    }
  }
  false
}

///|
// `--run FILE.ssa` is shorthand for `--run main FILE.ssa` when no positional
// file was given. A comma means it is still the FUNC,ARG... spelling.
fn run_file_shorthand(file_args : Array[String], spec : String) -> Bool {
  file_args.length() == 0 && !spec.contains(",") && spec.has_suffix(".ssa")
}

///|
// Parse one `--run` value: "func" or "func,arg1,arg2..." where each arg is
// an integer (a1, -2) or a float literal (1.5, d_2.5, s_0.5).
fn parse_run_spec(
  spec : String,
) -> Result[(String, Array[@interp.InterpValue]), String] {
  let parts : Array[String] = []
  for piece in spec.split(",") {
    parts.push(piece.to_owned())
  }
  if parts.length() == 0 || parts[0] == "" {
    return Err("--run requires a function name")
  }
  let name = parts[0]
  let args : Array[@interp.InterpValue] = []
  for i in 1..<parts.length() {
    let raw = parts[i]
    if raw == "" {
      return Err("--run contains an empty argument")
    }
    if raw.has_prefix("s_") {
      // QBE single literal
      let d = @string.parse_double(raw[2:]) catch {
        _ => return Err("invalid single argument '\{raw}'")
      }
      args.push(@interp.VFloat(Float::from_double(d)))
    } else if raw.has_prefix("d_") {
      // QBE double literal
      let d = @string.parse_double(raw[2:]) catch {
        _ => return Err("invalid double argument '\{raw}'")
      }
      args.push(@interp.VDouble(d))
    } else if raw.contains(".") || raw.contains("e") || raw.contains("E") {
      let d = @string.parse_double(raw) catch {
        _ => return Err("invalid floating-point argument '\{raw}'")
      }
      args.push(@interp.VDouble(d))
    } else {
      let v = @string.parse_int64(raw) catch {
        _ => return Err("invalid integer argument '\{raw}'")
      }
      args.push(@interp.VInt(v))
    }
  }
  Ok((name, args))
}

///|
// Format a compile error the way the reference CLI does.
fn format_qbe_error(e : @util.QbeError, src_file~ : String = "") -> String {
  match e {
    @util.QbeError::ParseError(f, line, msg) => {
      // vendor/qbe parse.c: fprintf(stderr, "qbe:%s:%d: ", inpath, lnum)
      let src = if src_file == "" { f } else { src_file }
      "qbe:\{src}:\{line}: \{msg}"
    }
    @util.QbeError::CompileError(msg) => "qbe: error: \{msg}"
    @util.QbeError::Ice(msg) =>
      "qbe: internal error: \{msg}\n" +
      "  hint: this is a bug in qbe.mbt, not in your input. Please report " +
      "the .ssa file (or the C file, for Qiang) that triggered it."
  }
}

///|
// The .o file name for \`file\`: directory stripped, ".ssa" dropped, ".o" added.
fn obj_basename(file : String) -> String {
  let mut base = file
  let mut i = file.length() - 1
  while i >= 0 {
    if file[i] == '/' {
      base = file[i + 1:].to_owned()
      break
    }
    i = i - 1
  }
  if base.has_suffix(".ssa") {
    base = base[:base.length() - 4].to_owned()
  }
  base + ".o"
}

///|
// Create the output directory (and any missing parents) if needed.
fn ensure_dir(dir : String) -> Unit raise {
  if dir == "" || @fs.path_exists(dir) {
    return
  }
  let mut i = 1
  while i < dir.length() {
    if dir[i] == '/' {
      let prefix = dir[:i].to_owned()
      if !@fs.path_exists(prefix) {
        @fs.create_dir(prefix)
      }
    }
    i = i + 1
  }
  @fs.create_dir(dir)
}

///|
// Match upstream qbe: with no positional argument, compile stdin once.
fn input_files(files : Array[String]) -> Array[String] {
  if files.length() == 0 {
    ["-"]
  } else {
    files
  }
}

///|
// Read one input file ("-" means stdin).
async fn read_source(file : String) -> String {
  if file == "-" {
    @stdio.stdin.read_all().text()
  } else {
    @fs.read_file_to_string(file)
  }
}

///|
// main.c enables debug only for alphabetic flag bytes.
fn debug_enabled(flags : String) -> Bool {
  for c in flags {
    if c.is_ascii_alphabetic() {
      return true
    }
  }
  false
}

///|
// Process one input file. Returns the generated assembly (empty in debug mode,
// where the debug dump is printed to stderr instead).
async fn process_file(
  file : String,
  flags : String,
  gas : String,
  target : String,
) -> String {
  let source = read_source(file) catch {
    _ => {
      // main.c: fprintf(stderr, "cannot open '%s'\n", f); exit(1)
      cli_fail("cannot open '\{file}'\n")
      return ""
    }
  }
  let backend = match target {
    "amd64_win" => @qbe.Target::Amd64Win
    "wasm" => @qbe.Target::Wasm32
    "rv64" => @qbe.Target::Rv64
    "la64" => @qbe.Target::La64
    "arm64" => @qbe.Target::Arm64
    _ => @qbe.Target::Amd64Sysv
  }
  if debug_enabled(flags) {
    match
      @qbe.compile_target_debug_files(source, backend, flags, apple=gas == "m") {
      Ok((files_out, dump)) => {
        @util.eprint(dump)
        files_out
      }
      Err(e) => {
        cli_fail(format_qbe_error(e, src_file=file) + "\n")
        ""
      }
    }
  } else {
    match @qbe.compile_target(source, backend, gas~) {
      Ok(assembly) => assembly
      Err(e) => {
        cli_fail(format_qbe_error(e, src_file=file) + "\n")
        ""
      }
    }
  }
}

///|
// --jit: compile to in-process arm64 code and call the function (route B).
async fn run_jit(
  source : String,
  entry : String,
  args : Array[@interp.InterpValue],
) -> Unit {
  // External symbols (libc printf/putchar/...) are resolved with dlsym and
  // calls are routed through 64-bit veneers.
  let (binmod, fixups) = @qbe.compile_arm64_bin_module_ex(source) catch {
    e => {
      cli_fail("jit error: \{Repr(e)}\n")
      return
    }
  }
  let jm = @jit.JitModule::from_bin_module_ex(binmod, fixups) catch {
    e => {
      cli_fail("jit error: \{Repr(e)}\n")
      return
    }
  }
  let (pcodes, rcode) = @qbe.arm64_function_signature(source, entry) catch {
    e => {
      cli_fail("jit error: \{Repr(e)}\n")
      jm.close()
      return
    }
  }
  if pcodes.length() != args.length() {
    cli_fail("jit error: '\{entry}' expects \{pcodes.length()} argument(s)\n")
    jm.close()
    return
  }
  let mut all_int = rcode == 0 || rcode == 1
  let mut all_float = rcode == 2 || rcode == 3
  for c in pcodes {
    if c != 0 && c != 1 {
      all_int = false
    }
    if c != 2 && c != 3 {
      all_float = false
    }
  }
  let ints : Array[Int64] = []
  let floats : Array[Double] = []
  for a in args {
    match a {
      @interp.VInt(v) => ints.push(v)
      @interp.VFloat(f) => floats.push(f.to_double())
      @interp.VDouble(d) => floats.push(d)
      _ => ()
    }
  }
  if all_int && ints.length() == args.length() {
    let r = jm.call_i64(entry, ints) catch {
      e => {
        cli_fail("jit error: \{Repr(e)}\n")
        jm.close()
        return
      }
    }
    @util.iprint("\{r}\n")
  } else if all_float && floats.length() == args.length() {
    let r = jm.call_f64(entry, floats) catch {
      e => {
        cli_fail("jit error: \{Repr(e)}\n")
        jm.close()
        return
      }
    }
    @util.iprint("\{r}\n")
  } else {
    cli_fail(
      "jit error: unsupported signature for '\{entry}' (all-integer or all-float only)\n",
    )
  }
  jm.close()
}

///|
// --run-asm: emit arm64 assembly, assemble/link it with clang and call it.
async fn run_asm(
  source : String,
  file : String,
  entry : String,
  a0 : Int64,
) -> Unit {
  match @qbe.compile_target(source, @qbe.Target::Arm64, gas="m") {
    Ok(asm) => {
      let m = @run_asm.RunAsmModule::load_shared(asm) catch {
        e => {
          cli_fail("run-asm error: \{Repr(e)}\n")
          return
        }
      }
      let r = m.call1(entry, a0) catch {
        e => {
          cli_fail("run-asm error: \{Repr(e)}\n")
          return
        }
      }
      @util.iprint("\{r}\n")
    }
    Err(e) => cli_fail(format_qbe_error(e, src_file=file) + "\n")
  }
}

///|
async fn run_cli() -> Unit {
  // A bare `qbe` on a terminal, or -h/--help, prints the banner plus the
  // generated help. Piped input with no arguments still reads stdin.
  if wants_interactive_help(@env.args()) {
    @util.iprint(help_text())
    return
  }
  let parsed = cmd.parse() catch {
    e => {
      cli_fail("\{e}\n")
      return
    }
  }
  // -g/--debug-info enables the DWARF extensions (CFI/.debug_info).
  @util.set_debug_info(
    match parsed.flags.get("debug-info") {
      Some(true) => true
      _ => false
    },
  )
  let mut flags = ""
  match parsed.values.get("debug") {
    Some(debugs) =>
      for d in debugs {
        flags = flags + d
      }
    None => ()
  }
  // main.c: the last -o wins (it fopen()s each one in getopt order).
  let out_file = match parsed.values.get("output") {
    Some(arr) if arr.length() > 0 => arr[arr.length() - 1]
    _ => ""
  }
  let out_dir = match parsed.values.get("out-dir") {
    Some(arr) if arr.length() > 0 => arr[0]
    _ => ""
  }
  // main.c opens the output at option-parse time and exits 1 on failure, so a
  // bad -o path is reported before the input is read.
  if out_file != "" && out_file != "-" {
    @fs.write_string_to_file(out_file, "") catch {
      _ => {
        cli_fail("cannot open '\{out_file}'\n")
        return
      }
    }
  }
  let mut gas = "e"
  match parsed.values.get("gas") {
    Some(arr) if arr.length() > 0 => gas = arr[0]
    _ => ()
  }
  let mut target = "amd64_sysv"
  let mut target_name = "amd64_sysv"
  let mut target_apple = false
  // main.c: -t is processed in getopt order, the last one wins, and "-t ?"
  // prints the target currently selected (the default before any -t).
  match parsed.values.get("target") {
    Some(arr) =>
      for t in arr {
        if t == "?" {
          @util.iprint(target_name + "\n")
          return
        }
        match t {
          "amd64_sysv" | "amd64_win" | "wasm" | "rv64" | "la64" | "arm64" => {
            target = t
            target_name = t
            target_apple = false
          }
          "amd64_apple" => {
            target = "amd64_sysv"
            target_name = t
            target_apple = true
          }
          "arm64_apple" => {
            target = "arm64"
            target_name = t
            target_apple = true
          }
          _ => {
            cli_fail("unknown target '\{t}'\n")
            return
          }
        }
      }
    _ => ()
  }
  if target_apple {
    gas = "m"
  }
  // --emit obj and --run-asm are self-contained by default; --clang selects
  // the clang-backed backend instead.
  let self_contained = match parsed.flags.get("clang") {
    Some(true) => false
    _ => true
  }
  let file_args = match parsed.values.get("file") {
    Some(arr) => arr
    None => []
  }
  let files = input_files(file_args)
  // --run mode: interpret the SSA directly instead of emitting assembly
  match parsed.values.get("run") {
    Some(runs) if runs.length() > 0 => {
      // \`--run FILE.ssa\` is shorthand for \`--run main FILE.ssa\`; the
      // positional-file spelling (\`--run FUNC FILE.ssa\`) still works.
      let spec = runs[0]
      let file_mode = run_file_shorthand(file_args, spec)
      let (entry, run_args, run_files) = if file_mode {
        ("main", ([] : Array[@interp.InterpValue]), [spec])
      } else {
        let (entry, run_args) = match parse_run_spec(spec) {
          Ok(spec) => spec
          Err(msg) => {
            cli_fail("error: \{msg}\n")
            return
          }
        }
        (entry, run_args, files)
      }
      for file in run_files {
        let source = read_source(file) catch {
          _ => {
            cli_fail("cannot open '\{file}'\n")
            continue
          }
        }
        match @qbe.interpret(source, entry~, args=run_args) {
          Ok((value, output)) => {
            if output != "" {
              @util.iprint(output)
            }
            match value {
              @interp.VVoid => ()
              @interp.VInt(v) => @util.iprint("\{v}\n")
              @interp.VFloat(f) => @util.iprint("\{f}\n")
              @interp.VDouble(d) => @util.iprint("\{d}\n")
            }
          }
          Err(e) => cli_fail(format_qbe_error(e) + "\n")
        }
      }
      return
    }
    _ => ()
  }
  // --run-wasm mode: compile to wasm and run it (node + moon-wasm-opt).
  match parsed.values.get("run-wasm") {
    Some(specs) if specs.length() > 0 => {
      let (entry, wasm_args) = match parse_run_spec(specs[0]) {
        Ok(spec) => spec
        Err(msg) => {
          cli_fail("error: \{msg}\n")
          return
        }
      }
      let args : Array[String] = []
      for v in wasm_args {
        match v {
          @interp.VInt(x) => args.push(x.to_string())
          @interp.VDouble(d) => args.push(d.to_string())
          @interp.VFloat(f) => args.push(f.to_double().to_string())
          _ => {
            cli_fail("error: --run-wasm takes numeric arguments\n")
            return
          }
        }
      }
      for file in files {
        let source = read_source(file) catch {
          _ => {
            cli_fail("cannot open '\{file}'\n")
            continue
          }
        }
        match @qbe.compile_target(source, @qbe.Target::Wasm32) {
          Ok(wat) => {
            let out = @run_asm.run_wasm(wat, entry, args) catch {
              e => {
                cli_fail("run-wasm error: \{Repr(e)}\n")
                continue
              }
            }
            @util.iprint(out + "\n")
          }
          Err(e) => cli_fail(format_qbe_error(e, src_file=file) + "\n")
        }
      }
      return
    }
    _ => ()
  }
  // --jit mode: compile to in-process machine code and call `func` (route B).
  match parsed.values.get("jit") {
    Some(specs) if specs.length() > 0 => {
      let (entry, jit_args) = match parse_run_spec(specs[0]) {
        Ok(spec) => spec
        Err(msg) => {
          cli_fail("error: \{msg}\n")
          return
        }
      }
      for file in files {
        let source = read_source(file) catch {
          _ => {
            cli_fail("cannot open '\{file}'\n")
            continue
          }
        }
        run_jit(source, entry, jit_args)
      }
      return
    }
    _ => ()
  }
  // --run-asm mode: emit arm64 assembly, assemble/link it with clang and call
  // `func` (route A; needs the toolchain).
  match parsed.values.get("run-asm") {
    Some(specs) if specs.length() > 0 => {
      let (entry, asm_args) = match parse_run_spec(specs[0]) {
        Ok(spec) => spec
        Err(msg) => {
          cli_fail("error: \{msg}\n")
          return
        }
      }
      let a0 = if asm_args.length() == 0 {
        0L
      } else if asm_args.length() == 1 {
        match asm_args[0] {
          @interp.VInt(v) => v
          _ => {
            cli_fail("error: --run-asm takes a single integer argument\n")
            return
          }
        }
      } else {
        cli_fail("error: --run-asm takes at most one argument\n")
        return
      }
      for file in files {
        let source = read_source(file) catch {
          _ => {
            cli_fail("cannot open '\{file}'\n")
            continue
          }
        }
        run_asm(source, file, entry, a0)
      }
      return
    }
    _ => ()
  }
  // --emit obj: assemble the Mach-O output text into a .o file.
  match parsed.values.get("emit") {
    Some(arr) if arr.length() > 0 && arr[0] == "obj" => {
      for file in files {
        let obj = if self_contained {
          let source = read_source(file) catch {
            e => {
              cli_fail("error: \{e}\n")
              continue
            }
          }
          @qbe.compile_arm64_object(source) catch {
            e => {
              cli_fail("run-asm error: \{Repr(e)}\n")
              continue
            }
          }
        } else {
          let asm = process_file(file, flags, "m", "arm64")
          if asm == "" {
            continue
          }
          @run_asm.assemble_object(asm) catch {
            e => {
              cli_fail("run-asm error: \{Repr(e)}\n")
              continue
            }
          }
        }
        let path = if out_file != "" && out_file != "-" {
          out_file
        } else {
          // Default to a build directory so the source tree stays clean;
          // --out-dir overrides it. -o still names an exact file.
          let dir = if out_dir != "" { out_dir } else { ".qbe_build" }
          ensure_dir(dir) catch {
            e => {
              cli_fail("run-asm error: \{e}\n")
              continue
            }
          }
          dir + "/" + obj_basename(file)
        }
        @native.write_file(path, obj) catch {
          e => {
            cli_fail("run-asm error: \{Repr(e)}\n")
            continue
          }
        }
        @util.eprint("qbe: wrote \{path}\n")
      }
      return
    }
    _ => ()
  }
  // Native files share one output session, but retain independent parsers.
  if debug_enabled(flags) {
    let out = StringBuilder::new()
    for file in files {
      out.write_string(process_file(file, flags, gas, target))
      if cli_failed[0] {
        return
      }
    }
    if out_file != "" && out_file != "-" {
      @fs.write_string_to_file(out_file, out.to_string()) catch {
        e => cli_fail("error: \{Repr(e)}\n")
      }
    } else {
      @util.iprint(out.to_string())
    }
    return
  }
  let sources : Array[(String, String)] = []
  for file in files {
    let source = read_source(file) catch {
      _ => {
        cli_fail("cannot open '\{file}'\n")
        return
      }
    }
    sources.push((file, source))
  }
  let backend = match target {
    "amd64_win" => @qbe.Target::Amd64Win
    "wasm" => @qbe.Target::Wasm32
    "rv64" => @qbe.Target::Rv64
    "la64" => @qbe.Target::La64
    "arm64" => @qbe.Target::Arm64
    _ => @qbe.Target::Amd64Sysv
  }
  let output = match @qbe.compile_sources(sources, backend, gas~) {
    Ok(text) => text
    Err(e) => {
      cli_fail(format_qbe_error(e) + "\n")
      return
    }
  }
  if out_file != "" && out_file != "-" {
    @fs.write_string_to_file(out_file, output) catch {
      e => cli_fail("error: \{Repr(e)}\n")
    }
  } else {
    @util.iprint(output)
  }
}

///|
async fn main {
  run_cli()
  if cli_failed[0] {
    @native.mbt_native_exit(1)
  }
}
