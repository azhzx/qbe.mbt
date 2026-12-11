// Exception-handling emission for the ARM64 Mach-O flavour (port extension).
//
// Upstream QBE has no exception handling, so there is nothing to compare these
// against: they lock in the LSDA layout that rustc_codegen_qbe_mbt's unwinding
// needs (see `call ... unwind @L` in parser/func.mbt and the landingpad/resume
// ops). The byte layout mirrors the clang-generated table in that project's
// src/eh_shim_asm.s.

///|
test "arm64 eh: unwindable call gets a personality and an LSDA" {
  let src =
    #|function $g(l %p) {
    #|@b0
    #|	ret
    #|}
    #|
    #|function $f(l %p) {
    #|@b0
    #|	call $g(l %p) unwind @b1
    #|	ret
    #|@b1
    #|	%t0 =l landingpad
    #|	resume %t0
    #|	hlt
    #|}
  match @qbe.compile_arm64(src, gas="m") {
    Ok(assembly) => {
      assert_true(
        assembly.contains("\t.cfi_personality 155, _rust_eh_personality"),
      )
      assert_true(assembly.contains("\t.cfi_lsda 16, qbeeh_lsda"))
      assert_true(assembly.contains("__TEXT,__gcc_except_tab"))
      // landingpad / resume lowering
      assert_true(assembly.contains("mov x0, x0"))
      assert_true(assembly.contains("bl __Unwind_Resume"))
      // the call site is bracketed so the table can refer to its range
      assert_true(assembly.contains("qbeeh_cs0_0:"))
      assert_true(assembly.contains("qbeeh_ce0_0:"))
      // LPStart and TType are both omitted
      assert_true(assembly.contains("\t.byte\t255\n\t.byte\t255"))
      // ... and the landing-pad block gets a label even though nothing jumps
      // to it (the LSDA refers to it).
      assert_true(assembly.contains("\t.uleb128 0"))
    }
    Err(_) => fail("compile_arm64 failed")
  }
}

///|
test "arm64 eh: call-site table covers the whole function" {
  // Rust's personality treats a PC that is in no call-site entry as "terminate",
  // and _Unwind_Resume re-examines the frame it was called from (the landing
  // pad), so the gaps between calls have to be listed with landing pad 0.
  let src =
    #|function $g(l %p) {
    #|@b0
    #|	ret
    #|}
    #|
    #|function $f(l %p) {
    #|@b0
    #|	call $g(l %p) unwind @b1
    #|	call $g(l %p) unwind @b1
    #|	ret
    #|@b1
    #|	%t0 =l landingpad
    #|	resume %t0
    #|	hlt
    #|}
  match @qbe.compile_arm64(src, gas="m") {
    Ok(assembly) => {
      // Two call sites => (gap, call) x2 + trailing gap = 5 entries x 4 ulebs.
      let mut entries = 0
      for line in assembly.split("\n") {
        if line.has_prefix("\t.uleb128 ") {
          entries = entries + 1
        }
      }
      // 1 table length + 5 entries x 4 fields
      assert_eq(entries, 21)
      // the trailing gap is closed by the function-end label
      assert_true(assembly.contains("qbeeh_fe0:"))
    }
    Err(_) => fail("compile_arm64 failed")
  }
}

///|
test "arm64 eh: no LSDA without a landing pad" {
  let src =
    #|function $f(l %p) {
    #|@b0
    #|	call $g(l %p)
    #|	ret
    #|}
  match @qbe.compile_arm64(src, gas="m") {
    Ok(assembly) => {
      assert_false(assembly.contains("__gcc_except_tab"))
      assert_false(assembly.contains("cfi_lsda"))
    }
    Err(_) => fail("compile_arm64 failed")
  }
}

///|
test "arm64 eh: ELF flavour stays free of Darwin EH tables" {
  // gas="e" must keep producing the reference output for the ELF flavour.
  let src =
    #|function $g(l %p) {
    #|@b0
    #|	ret
    #|}
    #|
    #|function $f(l %p) {
    #|@b0
    #|	call $g(l %p) unwind @b1
    #|	ret
    #|@b1
    #|	%t0 =l landingpad
    #|	resume %t0
    #|	hlt
    #|}
  match @qbe.compile_arm64(src) {
    Ok(assembly) => {
      assert_false(assembly.contains("__gcc_except_tab"))
      assert_false(assembly.contains("cfi_personality"))
      // the resume symbol follows the ELF spelling
      assert_true(assembly.contains("bl _Unwind_Resume"))
    }
    Err(_) => fail("compile_arm64 failed")
  }
}
