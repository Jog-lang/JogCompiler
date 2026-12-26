# Coroutines (v2 / JOG-78)

Stackful coroutines with `rsp` swap. Gate 1: single-thread yield. Gate 2: multi-worker pool + steal. Gate 3: `with (Dispatcher)` cross-pool migration. Gate 4: elastic blocking/IO Dispatcher pool. JOG-78: Chase-Lev lock-free work-stealing deques. JOG-227: `@threadLocal` package vars (per OS worker).

## Builtins

| Call | Runtime | Notes |
|---|---|---|
| `go(fn, arg)` | `jogrt_go` | Enqueue `fn(arg)` on a new 64 KiB stack (+ guard page) onto the **current** Dispatcher. Does **not** switch. |
| `yield()` | `jogrt_yield` | Park current to the home scheduler; home requeues onto the coro’s Dispatcher pool. Safe across workers. |
| `coro_drain()` | `jogrt_coro_drain` | Run the pool until only main remains. |
| `coro_alive()` / `coro_id()` | counters | Live slot count; current slot id (main/home = 0). |
| `coro_park()` / `coro_unpark(i)` | stubs | Park current; clear parked and enqueue slot `i` on its Dispatcher. |
| `dispatcher_single()` | `Dispatcher` | Single OS-thread primary Dispatcher (tests). Call before any `go`. Returns handle `0`. |
| `dispatcher_pool(n)` | `Dispatcher` | Primary multi-worker pool (`n==0` → default 4, max 16). Returns handle `0`. Default if unset. |
| `dispatcher_new(n)` | `Dispatcher` | Create an additional fixed Dispatcher pool (workers from the remaining budget, max 16 total / 4 pools). |
| `dispatcher_io()` | `Dispatcher` | Singleton **elastic** blocking/IO pool (Kotlin `Dispatchers.IO` analogue). Starts at 1 worker; grows toward min(4, remaining budget) when queued work ≥ live workers. Create last so grow can extend the high end of the wid space. Shrink-beyond-min deferred. |
| `dispatcher_get(id)` | `Dispatcher` | Validate and return handle `id` (for `with` without captures). |
| `with (disp) { ... }` | enter/leave | If `disp` is a `Dispatcher`, park and resume on that pool; leave hops back. Same Dispatcher ⇒ no hop. Nested. |
| `sleep_ms(n)` | `nanosleep` | Block the **current OS worker** for `n` milliseconds (no coro yield). Use on the IO pool so default workers stay free. |
| `print_tid()` | `gettid` | Print `tid=… wid=… cid=…` (locked). Same `cid` + different `tid`/`wid` ⇒ hop. |
| `worker_id()` / `gettid()` | i64 | Current worker index / Linux tid. |
| `@threadLocal var x: T = …` | per-worker storage | One replica per OS worker (max 16). Access via `jogrt_tls_addr` + GS `wid`. **Not** per-coroutine: after `yield` a coro may resume on another worker and see that worker’s replica. Wasm/emscripten: ordinary global (single thread). |

`spawn(fn, arg)` remains **synchronous** (call on this thread).

Main’s OS stack (cid 0) is **not** migratable: `with` on main only updates ambient Dispatcher for subsequent `go`.

## Runtime shape

- N OS workers via `clone` (`CLONE_THREAD|…`); worker 0 is main. Cap 16 workers / 4 Dispatcher pools.
- Multiple **Dispatcher pools** partition workers; steal stays in-pool.
- Per-worker **Chase-Lev** deques (owner push/pop bottom; thieves CAS-steal top). In-pool `go`/yield push locally; cross-pool submits use a locked per-pool inbox. Idle workers take: local pop → inbox → steal.
- Runtime TLS via `arch_prctl(ARCH_SET_GS)` (wid, current coro, home CCB, yield-requeue); FS left for libc.
- Yield / Dispatcher enter-leave hop through the worker home so a coro is never runnable on two threads.
- **IO elastic pool:** `dispatcher_io()` marks a pool elastic; enqueue may `clone` an extra worker when backlog ≥ live count (up to `pool_max`). Once grown, workers stay for the process (shrink deferred).
- Process exit uses `exit_group` so worker threads do not outlive main.

## Examples

```
zig build
./zig-out/bin/jog build examples/coro_yield.jog -o out/coro_yield && ./out/coro_yield
# a1 b1 a2 b2 a3 b3 done  (dispatcher_single)

./zig-out/bin/jog build examples/coro_pool.jog -o out/coro_pool && ./out/coro_pool
# multiple tid= lines; unique tids often > 1; often same cid on different tids

./zig-out/bin/jog build examples/coro_pool_stress.jog -o out/coro_pool_stress && ./out/coro_pool_stress
# N>>workers + yields; multi-tid expected under load (scripts/coro_stress.sh)

./zig-out/bin/jog build examples/coro_steal_stress.jog -o out/coro_steal_stress && ./out/coro_steal_stress
# 8 workers × many yields; exercises Chase-Lev steal under contention

./zig-out/bin/jog build examples/coro_with_dispatcher.jog -o out/coro_with && ./out/coro_with
# before wid∈{0,1}; inside wid∈{2,3}; after wid∈{0,1}; same cid

./zig-out/bin/jog build examples/coro_io_dispatcher.jog -o out/coro_io && ./out/coro_io
# cpu wid∈{0,1} interleaves with block-enter/leave; blocker wid≥2; ≥2 IO wids under load

./zig-out/bin/jog build examples/coro_threadlocal.jog -o out/coro_tls && ./out/coro_tls
# threadLocal ok  (workers write their replicas; main’s stays 0 until main sets it)
```

Rare single-`tid` under light load on gate-2 pool demos is valid. Treat hangs / lost wakeups as failures.

## wasm32-emscripten (JOG-239)

No x86_64 stack switch / `clone` workers. `runtime/emscripten/jogrt.c`:

- `go` / `spawn` — **run-to-completion** on the current stack (`fn(arg)` then return). Serial; correct for non-yielding band workers.
- `yield` / stackful park — **abort**. Target for stackful suspend: **Wasm stack-switching and/or browser JSPI**. **Asyncify is ruled out** (do not add Binaryen Asyncify to the emcc line).
- `dispatcher_*` — opaque non-null handles; no OS threads / steal. Emscripten pthreads / `-sUSE_PTHREADS` / SharedArrayBuffer are a **separate deferred** track (need COOP/COEP headers); they must not fake Jog M:N.
- Example: `examples/emscripten_go_rtc.jog`.
- Design: JogDocs `design/language/WasmConcurrency.md`.

## Structured concurrency (JOG-222 + JOG-242)

| Form | Notes |
|---|---|
| `scope { … }` / `scope() { … }` | Enter a child Scope, run the body, join children (yield-loop), leave. Trailing-lambda form (JOG-244) sugars to the same AST as the keyword block. |
| `go { … }` / `go with (…) { … }` | Block launch; captures parent locals by address. Registers with the current Scope via `jogrt_scope_go`. Returns a `Task` (coro id). |
| `go <expr>` | Expression form → synthetic `go { return <expr> }` (e.g. `go answer()`). |
| `go(fn, arg)` | Direct enqueue API (Dispatcher demos). Prefer `go { }` / `go expr` for Task/join. |
| `t.join()` | Wait for a Task started with `go { }` / `go expr`; returns the child's return value. |
| `cancel()` | Mark the current Scope cancelled; blocked `recv`/`send`/`select`/`sleep` observe `ErrCancelled`. |
| `Chan<T>.init(cap)` | Buffered (`cap>0`) or rendezvous (`0`). Methods: `send`, `recv`, `close`, `free`. |
| `for v in ch { … }` | Recv until closed (or cancelled). |
| `select { … }` | Cases: `recv(ch) { v -> }`, `send(ch, v) { }`, `timeout(ms) { }`, `default { }`. |
| `sleep(ms)` | Coro-parking sleep (returns `error?` / null). Distinct from worker-blocking `sleep_ms`. |

Runtime: `runtime/jogrt_scope.c` + `runtime/jogrt_chan.c` (BSS pools, freestanding, park/unpark; cid 0 yield-spins). Examples: `coro_scope_go`, `coro_scope_capture`, `coro_scope_trailing`, `coro_chan`, `coro_chan_for`, `coro_select`, `coro_task_join`, `coro_cancel`.

## Multithreading status (JOG-227 / OpenQuestions After V1)

- **M:N work-stealing** — landed (gates 2–4 + Chase-Lev). Default ambient Dispatcher is `dispatcher_pool`; use `dispatcher_single` for tests.
- **`@threadLocal` globals** — landed for package `var` (scalar). Backed by a per-worker replica table, not ELF `%fs` TLS (runtime already owns GS; freestanding `clone` workers have no libc TLS init).
- **Still out:** ELF/`__thread` interop for C libraries that expect true TLS on Jog-created workers; `@blocking` / `@systemStack`; defaulting the primary pool without an explicit `dispatcher_pool` call. Wasm stackful yield: design decided (JOG-239) — JSPI/stack-switching, not Asyncify; RTC until wired.

## Debug race detector (JOG-233, first slice)

`jog build --race` enables a freestanding vector-clock detector (`runtime/jogrt_race.c`):

- Instruments **global** loads/stores (`gload` / `gstore`); calls `jogrt_race_enable` from `main`.
- Actors are coroutine ids (covers cooperative interleaving and multi-worker).
- Chan `send` → release, `recv` → acquire (select send/recv cases too).
- On conflict: panics with `DATA RACE: unsynchronized shared access`.
- Host selftest: `zig build test` runs `src/race_selftest.zig`.
- Examples: `race_detect.jog` (expects abort under `--race`), `race_chan_ok.jog` (quiet under `--race`).

### Leftovers

- Heap / pointer `load`/`store` instrumentation (stack captures false-positive without go-launch HB).
- Happens-before on `go` launch / Task.join / Mutex / atomics (Mutex not in std yet).
- Source locations in the race report; `--starve-ms` / starvation warning still unwired.
- Shadow/sync table overflow drops tracking; multi-reader sets are simplified to one slot.

## Limits (not in this step)

- Trailing-lambda `scope() { }` fixed (JOG-244 / #72): empty `scope()` + same-line trailing block sugars to `scope_block`.
- `go(fn, arg)` + `coro_drain` SEGV fixed (JOG-245): unwrap fat iface_fn `{code,env}` to the raw code pointer before `jogrt_go` (`examples/coro_yield.jog`).
- Chan/select/join waits yield-spin under one runtime spinlock (JOG-002.58); cross-worker Chan stress is covered by `scripts/chan_stress.sh` (CI). True park needs an asm park-protocol follow-up, so spinning waiters cost CPU under contention.
- Fixed max 32 coro slots, 16 workers, 4 Dispatcher pools; stacks via `mmap` (not charged to `alloc`).
- Chase-Lev arrays are fixed-capacity (no grow); full queue panics.
- IO pool shrink-beyond-min is deferred (grow only for now).
- Freestanding linux x64 only (emscripten: RTC `go` + Chan/select stubs; stackful park still aborts — JOG-239 leftovers).
- `@threadLocal` on `val` / multi-quad `object` / C `__thread` bridging not wired.
