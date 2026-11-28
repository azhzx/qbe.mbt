///|
// Tests for CLI error formatting (matches the reference qbe CLI style).

///|
test "format_qbe_error: parse errors carry file, line and message" {
  let msg = format_qbe_error(
    @util.QbeError::ParseError("input.ssa", 12, "unexpected token"),
  )
  // vendor/qbe parse.c err(): "qbe:%s:%d: " + message
  assert_eq(msg, "qbe:input.ssa:12: unexpected token")
}

///|
test "format_qbe_error: compile errors are bare messages" {
  let msg = format_qbe_error(
    @util.QbeError::CompileError("unknown gas flavor 'x'"),
  )
  assert_eq(msg, "qbe: error: unknown gas flavor 'x'")
}

///|
test "format_qbe_error: internal errors are marked as ICE" {
  let msg = format_qbe_error(@util.QbeError::Ice("phi to not a tmp"))
  assert_true(msg.contains("qbe: internal error: phi to not a tmp"))
  assert_true(msg.contains("bug in qbe.mbt"))
}

///|
test "parse_run_spec: integers, floats and entry name" {
  let (name, args) = match parse_run_spec("fact,10,-2,1.5,s_0.25") {
    Ok(spec) => spec
    Err(msg) => fail(msg)
  }
  assert_eq(name, "fact")
  assert_eq(args.length(), 4)
  match args[0] {
    @interp.VInt(v) => assert_eq(v, 10L)
    _ => fail("expected VInt")
  }
  match args[1] {
    @interp.VInt(v) => assert_eq(v, -2L)
    _ => fail("expected VInt")
  }
  match args[2] {
    @interp.VDouble(d) => assert_true(d == 1.5)
    _ => fail("expected VDouble")
  }
  match args[3] {
    @interp.VFloat(f) => assert_true(f == 0.25)
    _ => fail("expected VFloat")
  }
}

///|
test "parse_run_spec: bare entry name has no args" {
  let (name, args) = match parse_run_spec("main") {
    Ok(spec) => spec
    Err(msg) => fail(msg)
  }
  assert_eq(name, "main")
  assert_eq(args.length(), 0)
}

///|
test "parse_run_spec: invalid numbers are rejected" {
  match parse_run_spec("main,not-a-number") {
    Err(msg) => assert_true(msg.contains("invalid") || msg.contains("argument"))
    Ok(_) => fail("expected invalid number to be rejected")
  }
}

///|
test "parse_run_spec: empty arguments are rejected" {
  match parse_run_spec("main,") {
    Err(msg) => assert_true(msg.contains("empty argument"))
    Ok(_) => fail("expected empty argument to be rejected")
  }
}

///|
test "input_files: no positional arguments select stdin" {
  assert_eq(input_files([]), ["-"])
  assert_eq(input_files(["a.ssa", "-"]), ["a.ssa", "-"])
}

///|
test "wants_interactive_help: -h and --help" {
  assert_true(wants_interactive_help(["qbe", "-h"]))
  assert_true(wants_interactive_help(["qbe", "--help"]))
}

///|
test "wants_interactive_help: normal arguments do not request help" {
  assert_true(!wants_interactive_help(["qbe", "-t", "wasm", "a.ssa"]))
  assert_true(!wants_interactive_help(["qbe", "a.ssa"]))
}

///|
test "run_file_shorthand: file only when no positional file and no funcaregs" {
  assert_true(run_file_shorthand([], "prog.ssa"))
  assert_true(!run_file_shorthand(["prog.ssa"], "prog.ssa"))
  assert_true(!run_file_shorthand([], "fact,10"))
  assert_true(!run_file_shorthand([], "fact"))
}
