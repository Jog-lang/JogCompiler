# JogCompiler (Zig V2 / `develop`)

Zig-hosted Jog compiler: **native linux x64 ELF** (IR→asm) and **`--target wasm32-emscripten`** (IR→C→emcc).

After the branch cut, **`develop`** is this Zig tip. Archived Jog self-host: **`develop-jogc`**. Branch **`v2`** may remain as an alias. C stage 0: **`seed`**. Spec layers: JogDocs `design/v2/README.md` and `design/language/Types.md`.

Ships **`core/`** (prelude) and **`std/`** (importable). Discovery: `$JOG_ROOT/{core,std}` or next to the binary (`jog roots`). Checker still injects thin scalar builtins while prelude `@intrinsic` binding lands (Friction).

## Build

```
zig build
./zig-out/bin/jog version
./zig-out/bin/jog roots
```

## CI

`.github/workflows/ci.yml` (GitHub Actions, ubuntu-latest): `zig build -Dbindgen=false` → `zig build test`
→ `jog check std/math std/c` → `jog test testdata/jog_test_smoke` → `scripts/test_ide.sh` → the
27-example build+run sweep (`scripts/examples_smoke.sh`). Run the sweep locally with
`bash scripts/examples_smoke.sh` — it uses the tree's `zig-out/bin/jog` (override via `JOG_SMOKE`;
ambient `$JOG` is ignored so a stale installed binary can't false-fail the gate). Wasm smoke is
deferred until an emsdk-runner harness is verified (comment in ci.yml).

## Commands

```
jog version
jog roots
jog parse <path>
jog check <path>
jog test [path] [--fuzz NAME] [--fuzz-iters N]
jog build <path> -o <out> [--keep-asm] [--keep-c] [--race]
              [--target wasm32-emscripten] [--libdir DIR | -L DIR]...
              [--object PATH]...
jog emit-object <path> -o <out.a|.o>   # JOG-246: @export fns → .a + .symbols
jog bindgen <header> [-o OUT] [--prefix P] [--link LIB] [-I DIR]... [-D MACRO]...
jog deps [path]
```

`jog test` runs `@test` and replays `@fuzz` corpus under `testdata/fuzz/<name>/`. `jog test --fuzz <name>` mutates with coverage guidance (JOG-232).

`path` may be a `.jog` file, a directory with `jog.mod`, or a `jog.mod` file. Module sources listed in `jog.mod` (`root` + optional `source` lines) are parsed and typechecked together. `import std.*` resolves via library roots. `@link("lib")` and `jog.mod` `link.*` / `libdir.*` feed the linker (`-l` / `-L`; rpath on native). `link.emscripten` / `libdir.emscripten` apply only with `--target wasm32-emscripten`.

`jog bindgen` (JOG-230) generates ordinary Jog `extern` binding files from C headers via libclang. It runs the sibling `jog-bindgen` binary (built by `zig build`; requires libclang). Existing `extern` / `@link` / `jog.mod` link lines are unchanged. `import c("…")` is not implemented. Smoke: `bash scripts/bindgen_smoke.sh`.

## Pipeline

```
native:              .jog → lex → parse → check → IR → GAS asm → zig cc + runtime/*.s → ELF
wasm32-emscripten:   .jog → … → IR → C → emcc + runtime/emscripten/* → .html/.js/.wasm
```

Native freestanding programs use `runtime/linux_x64_start.s`; `extern` pulls in libc. Emscripten uses emcc's libc + `runtime/emscripten/jogrt.c` (4 MiB bump `alloc`) and `jogrt_mainloop.c` (`jog_host_run_loop` → `emscripten_set_main_loop`). ABI notes: `docs/abi.md`. Requires [emsdk](https://emscripten.org/) (`emcc` on `PATH` or `EMCC`).

## Examples

```
zig build
./zig-out/bin/jog build examples/hello.jog -o out/hello
./out/hello
./zig-out/bin/jog build examples/arith.jog -o out/arith && ./out/arith
./zig-out/bin/jog build examples/extern_puts.jog -o out/puts && ./out/puts
./zig-out/bin/jog build examples/structs.jog -o out/structs && ./out/structs
./zig-out/bin/jog build examples/null_flow.jog -o out/null_flow && ./out/null_flow
./zig-out/bin/jog build examples/cast_narrow.jog -o out/cast && ./out/cast
./zig-out/bin/jog build examples/context_iface.jog -o out/ctx && ./out/ctx
./zig-out/bin/jog build examples/subset.jog -o out/subset && ./out/subset
./zig-out/bin/jog build examples/mod_demo -o /tmp/mod_demo && /tmp/mod_demo
./zig-out/bin/jog deps examples/mod_demo
./zig-out/bin/jog build examples/coro_yield.jog -o out/coro_yield && ./out/coro_yield
./zig-out/bin/jog build examples/coro_pool.jog -o out/coro_pool && ./out/coro_pool
./zig-out/bin/jog build examples/coro_with_dispatcher.jog -o out/coro_with && ./out/coro_with
./zig-out/bin/jog build examples/coro_io_dispatcher.jog -o out/coro_io && ./out/coro_io
./zig-out/bin/jog build examples/spawn.jog -o out/spawn && ./out/spawn
./zig-out/bin/jog build examples/while_ops.jog -o out/while_ops && ./out/while_ops
./zig-out/bin/jog build examples/link_attr.jog -o out/link_attr && ./out/link_attr
./zig-out/bin/jog build examples/for_continue.jog -o out/for_continue && ./out/for_continue
./zig-out/bin/jog build examples/bitwise_ops.jog -o out/bitwise_ops && ./out/bitwise_ops
./zig-out/bin/jog build examples/arrays.jog -o out/arrays && ./out/arrays
./zig-out/bin/jog build examples/globals.jog -o out/globals && ./out/globals
./zig-out/bin/jog build examples/float_extern.jog -o out/float_extern && ./out/float_extern
./zig-out/bin/jog build examples/host_run_loop.jog -o out/host_run_loop && ./out/host_run_loop
./zig-out/bin/jog check std/math
./zig-out/bin/jog check std/c
./zig-out/bin/jog build examples/std_math_smoke.jog -o out/std_math_smoke && ./out/std_math_smoke
./zig-out/bin/jog build examples/object_flags.jog -o out/object_flags && ./out/object_flags
./zig-out/bin/jog build examples/struct_global.jog -o out/struct_global && ./out/struct_global
./zig-out/bin/jog build examples/ptr_method_mutate.jog -o out/ptr_method_mutate && ./out/ptr_method_mutate
./zig-out/bin/jog build examples/if_expr.jog -o out/if_expr && ./out/if_expr

./zig-out/bin/jog build examples/defer_break_cont.jog -o out/defer_break_cont && ./out/defer_break_cont
./zig-out/bin/jog build examples/defer_enum.jog -o out/defer_enum && ./out/defer_enum
bash examples/emit_object/smoke.sh

# Emscripten (JOG-90) — source emsdk first
source ~/emsdk/emsdk_env.sh
./zig-out/bin/jog build examples/emscripten_hello.jog --target wasm32-emscripten -o out/hello.html
./zig-out/bin/jog build examples/emscripten_tick.jog --target wasm32-emscripten -o out/tick.html
# Serve and open in a browser, e.g.:
#   python3 -m http.server -d out 8000
```

Language subset (milestone): structs/fields, pointers, `T?` + `?.`, widen/`as` narrow, `with` contexts, `interface struct` fat ptrs. Minimal `jog.mod` module graph (`root` + `source` + `link.*` / `libdir.*`). `while`/`for`/`break`/`continue`, `&&`/`||`, arith/`%`, `<=`/`>=`, bitwise, `[N]T` index, `@link` / `--libdir`. Stackful `go`/`yield`, multi-worker steal, `with (Dispatcher)` hop, and elastic IO pool: `docs/coroutines.md`. Browser+SDL: `--target wasm32-emscripten` + returning `jog_host_run_loop(tick)` (JOG-90).
