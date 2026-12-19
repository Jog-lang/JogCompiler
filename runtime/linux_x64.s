# Jog v2 linux x86_64 runtime helpers (SysV).
# Linked into every program. Entry (_start) is in linux_x64_start.s for freestanding builds.

.intel_syntax noprefix

.bss
.align 16
# Bump heap (JOG-89): 16 MiB (.bss, untouched pages cost nothing) so software framebuffers + engine mesh SoA fit without libc malloc.
.set JOGRT_HEAP_SIZE, 16777216
jogrt_heap:
  .zero JOGRT_HEAP_SIZE
jogrt_heap_ptr:
  .zero 8
# Circular arena for by-value struct/tuple temps + returns (avoids bump OOM on hot paths).
# Pointers are only valid until the ring wraps; fine for immediate field use / sret-style temps.
.set JOGRT_RET_ARENA_SIZE, 1048576
jogrt_ret_arena:
  .zero JOGRT_RET_ARENA_SIZE
jogrt_ret_ptr:
  .zero 8
# Error-text bump arena (std.c.copyCStr / std.mem.ErrorArena).
.set JOGRT_ERROR_ARENA_SIZE, 262144
jogrt_error_arena:
  .zero JOGRT_ERROR_ARENA_SIZE
jogrt_error_ptr:
  .zero 8
# Process args (captured at main entry from CRT or freestanding _start).
.globl jogrt_argc_val
jogrt_argc_val:
  .zero 8
.globl jogrt_argv_base
jogrt_argv_base:
  .zero 8
.globl jogrt_envp_base
jogrt_envp_base:
  .zero 8
# Linked list of panic-recovery frames (jogrt_panic_call / jogrt_panic).
jogrt_panic_stack:
  .zero 8

.text

.globl jogrt_argc
.type jogrt_argc, @function
jogrt_argc:
  mov rax, qword ptr [rip + jogrt_argc_val]
  ret

.globl jogrt_arg_ptr
.type jogrt_arg_ptr, @function
jogrt_arg_ptr:
  # rdi = index; return argv[i] or null
  mov rax, qword ptr [rip + jogrt_argc_val]
  cmp rdi, rax
  jae 1f
  test rdi, rdi
  js 1f
  mov rax, qword ptr [rip + jogrt_argv_base]
  mov rax, qword ptr [rax + rdi * 8]
  ret
1:
  xor eax, eax
  ret

.globl jogrt_environ
.type jogrt_environ, @function
jogrt_environ:
  mov rax, qword ptr [rip + jogrt_envp_base]
  ret

.globl jogrt_print
.type jogrt_print, @function
jogrt_print:
  mov rdx, rsi
  mov rsi, rdi
  mov edi, 1
  mov eax, 1
  syscall
  ret

/* void jogrt_print_i64(int64_t value, int64_t unsigned_flag)
   Decimal print of an integer (JOG-002.03). Digits logic mirrors
   jogrt_u64_to_dec (linux_x64_coro.s): LSD-first writes then in-place
   reverse. rsi != 0 → treat rdi as unsigned (no sign emitted). */
.globl jogrt_print_i64
.type jogrt_print_i64, @function
jogrt_print_i64:
  push rbx
  push r12
  sub rsp, 24            /* 21-byte digit buffer (+pad): sign + 20 digits max */
  mov r12, rsp           /* buf start */
  mov rax, rdi
  xor ecx, ecx           /* sign count: 0 or 1 */
  test rsi, rsi
  jnz 1f                 /* unsigned → no sign, digits of raw value */
  test rax, rax
  jns 1f                 /* signed but non-negative */
  mov byte ptr [r12], '-'
  mov ecx, 1
  neg rax
1:
  lea rbx, [r12 + rcx]   /* digit write cursor */
  test rax, rax
  jnz 2f
  mov byte ptr [rbx], '0'
  inc rbx
  jmp 3f
2:
  xor rdx, rdx
  mov r9, 10
  div r9
  add dl, '0'
  mov byte ptr [rbx], dl
  inc rbx
  test rax, rax
  jnz 2b
3:
  /* reverse [r12+rcx, rbx) */
  lea rsi, [r12 + rcx]
  lea rdx, [rbx - 1]
4:
  cmp rsi, rdx
  jae 5f
  mov al, byte ptr [rsi]
  mov r8b, byte ptr [rdx]
  mov byte ptr [rsi], r8b
  mov byte ptr [rdx], al
  inc rsi
  dec rdx
  jmp 4b
5:
  mov rdx, rbx
  sub rdx, r12           /* total len = cursor - buf start */
  mov rsi, r12
  mov edi, 1
  mov eax, 1
  syscall
  add rsp, 24
  pop r12
  pop rbx
  ret

/* bool jogrt_write(int fd, const void *ptr, size_t len) — SysV: edi/rsi/rdx. */
.globl jogrt_write
.type jogrt_write, @function
jogrt_write:
  mov eax, edi
  /* reject stdin / bad fds; null ptr with nonzero len */
  cmp eax, 1
  jl 1f
  cmp eax, 2
  jg 1f
  test rsi, rsi
  jnz 2f
  test rdx, rdx
  jnz 1f
2:
  mov edi, eax
  mov eax, 1
  syscall
  cmp rax, 0
  jl 1f
  mov eax, 1
  ret
1:
  xor eax, eax
  ret

.globl jogrt_exit
.type jogrt_exit, @function
jogrt_exit:
  mov eax, 231
  syscall

# Panic recovery (`jogrt_panic_call`, JOG-002.23): a linked list of frames on
# the current OS thread stack. jogrt_panic writes the message, then if a frame
# is armed it longjmps into jogrt_panic_call (returns 1) instead of exiting.
# single-threaded by design — expectPanic tests run on the home thread.
.globl jogrt_panic
.type jogrt_panic, @function
jogrt_panic:
  mov rdx, rsi
  mov rsi, rdi
  mov edi, 2
  mov eax, 1
  syscall
  # panic recovery: jump into the armed frame, return 1 from jogrt_panic_call.
  mov rax, qword ptr [rip + jogrt_panic_stack]
  test rax, rax
  jz 1f
  mov rsp, qword ptr [rax + 0x38]
  mov rax, qword ptr [rax + 0x40]
  jmp rax
1:
  mov edi, 1
  mov eax, 231
  syscall

# int jogrt_panic_call(body: *void) — body is a closure pair {code, env} where
# env is the slot 8 bytes before the pair pointer (lowerFnPtrCall convention):
# code = [body], env = [body - 8]. Calls code(env) when env != 0 (closure),
# code() when bare. Returns 0 if the body returned, 1 if it panicked.
# Frame (0x48 bytes): prev, rbx, rbp, r12, r13, r14, r15, saved rsp, saved rip.
.globl jogrt_panic_call
.type jogrt_panic_call, @function
jogrt_panic_call:
  sub rsp, 0x48
  mov qword ptr [rsp + 0x08], rbx
  mov qword ptr [rsp + 0x10], rbp
  mov qword ptr [rsp + 0x18], r12
  mov qword ptr [rsp + 0x20], r13
  mov qword ptr [rsp + 0x28], r14
  mov qword ptr [rsp + 0x30], r15
  mov qword ptr [rsp + 0x38], rsp
  lea rax, [rip + .Lpcall_resume]
  mov qword ptr [rsp + 0x40], rax
  mov rax, qword ptr [rip + jogrt_panic_stack]
  mov qword ptr [rsp + 0x00], rax
  mov qword ptr [rip + jogrt_panic_stack], rsp
  mov rcx, rdi
  mov rbx, qword ptr [rcx]
  mov rdx, qword ptr [rcx - 0x08]
  test rdx, rdx
  jz 2f
  mov rdi, rdx
  call rbx
  jmp 3f
2:
  call rbx
3:
  # normal return: pop frame, restore callee-saved, return 0
  mov rax, qword ptr [rsp + 0x00]
  mov qword ptr [rip + jogrt_panic_stack], rax
  mov rbx, qword ptr [rsp + 0x08]
  mov rbp, qword ptr [rsp + 0x10]
  mov r12, qword ptr [rsp + 0x18]
  mov r13, qword ptr [rsp + 0x20]
  mov r14, qword ptr [rsp + 0x28]
  mov r15, qword ptr [rsp + 0x30]
  add rsp, 0x48
  xor eax, eax
  ret
.Lpcall_resume:
  # longjmp target: rsp already = saved rsp (frame base), restore and return 1.
  mov rax, qword ptr [rsp + 0x00]
  mov qword ptr [rip + jogrt_panic_stack], rax
  mov rbx, qword ptr [rsp + 0x08]
  mov rbp, qword ptr [rsp + 0x10]
  mov r12, qword ptr [rsp + 0x18]
  mov r13, qword ptr [rsp + 0x20]
  mov r14, qword ptr [rsp + 0x28]
  mov r15, qword ptr [rsp + 0x30]
  add rsp, 0x48
  mov eax, 1
  ret

.globl jogrt_alloc
.type jogrt_alloc, @function
jogrt_alloc:
  lea rcx, [rip + jogrt_heap_ptr]
  mov rax, qword ptr [rcx]
  test rax, rax
  jnz 1f
  lea rax, [rip + jogrt_heap]
1:
  add rdi, 7
  and rdi, -8
  mov rdx, rax
  add rax, rdi
  lea rsi, [rip + jogrt_heap]
  add rsi, JOGRT_HEAP_SIZE
  cmp rax, rsi
  ja 2f
  mov qword ptr [rcx], rax
  mov rax, rdx
  ret
2:
  lea rdi, [rip + jogrt_oom_msg]
  mov esi, jogrt_oom_msg_len
  call jogrt_panic

# Freeable bump: return current watermark (pass to jogrt_alloc_reset).
.globl jogrt_alloc_checkpoint
.type jogrt_alloc_checkpoint, @function
jogrt_alloc_checkpoint:
  lea rcx, [rip + jogrt_heap_ptr]
  mov rax, qword ptr [rcx]
  test rax, rax
  jnz 1f
  lea rax, [rip + jogrt_heap]
1:
  ret

# Reset bump to checkpoint (0 / null ⇒ base of heap). LIFO only; dangling ptrs after reset.
.globl jogrt_alloc_reset
.type jogrt_alloc_reset, @function
jogrt_alloc_reset:
  lea rcx, [rip + jogrt_heap_ptr]
  test rdi, rdi
  jnz 1f
  lea rdi, [rip + jogrt_heap]
1:
  mov qword ptr [rcx], rdi
  xor eax, eax
  ret

# Error arena bump: jogrt_error_alloc(size, align). size in rdi; align in rsi (ignored; 8-byte).
.globl jogrt_error_alloc
.type jogrt_error_alloc, @function
jogrt_error_alloc:
  lea rcx, [rip + jogrt_error_ptr]
  mov rax, qword ptr [rcx]
  test rax, rax
  jnz 1f
  lea rax, [rip + jogrt_error_arena]
1:
  add rdi, 7
  and rdi, -8
  mov rdx, rax
  add rax, rdi
  lea rsi, [rip + jogrt_error_arena]
  add rsi, JOGRT_ERROR_ARENA_SIZE
  cmp rax, rsi
  ja 2f
  mov qword ptr [rcx], rax
  mov rax, rdx
  ret
2:
  xor eax, eax
  ret

# Bump realloc: jogrt_realloc(ptr, old_size, new_size, align).
# rdi=ptr rsi=old rdx=new rcx=align. Allocates fresh; copies min(old,new).
.globl jogrt_realloc
.type jogrt_realloc, @function
jogrt_realloc:
  push rbx
  push r12
  push r13
  push r14
  mov rbx, rdi
  mov r12, rsi
  mov r14, rdx
  mov rdi, rdx
  call jogrt_alloc
  test rax, rax
  jz 3f
  test rbx, rbx
  jz 3f
  mov rcx, r12
  cmp rcx, r14
  jbe 1f
  mov rcx, r14
1:
  test rcx, rcx
  jz 3f
  mov rsi, rbx
  mov rdi, rax
  mov r13, rax
2:
  mov al, byte ptr [rsi]
  mov byte ptr [rdi], al
  inc rsi
  inc rdi
  dec rcx
  jnz 2b
  mov rax, r13
3:
  pop r14
  pop r13
  pop r12
  pop rbx
  ret

# Bump free: no-op (heap is bump-only).
.globl jogrt_free
.type jogrt_free, @function
jogrt_free:
  xor eax, eax
  ret

# f64 → IEEE-754 binary32 bits. C/SysV extern: arg in xmm0.
.globl jog_f32_bits
.type jog_f32_bits, @function
jog_f32_bits:
  cvtsd2ss xmm0, xmm0
  movd eax, xmm0
  ret

# Same convert when the f64 bit pattern arrives in a Jog GPR slot (rdi).
.globl jogrt_f32_bits
.type jogrt_f32_bits, @function
jogrt_f32_bits:
  movq xmm0, rdi
  cvtsd2ss xmm0, xmm0
  movd eax, xmm0
  ret

# IEEE-754 binary32 bits in edi → f64 bits in rax (Jog float slot).
.globl jogrt_f32_from_bits
.type jogrt_f32_from_bits, @function
jogrt_f32_from_bits:
  movd xmm0, edi
  cvtss2sd xmm0, xmm0
  movq rax, xmm0
  ret

# Allocate from the circular struct-return arena (wraps; no OOM panic).
.globl jogrt_ret_alloc
.type jogrt_ret_alloc, @function
jogrt_ret_alloc:
  lea rcx, [rip + jogrt_ret_ptr]
  mov rax, qword ptr [rcx]
  test rax, rax
  jnz 1f
  lea rax, [rip + jogrt_ret_arena]
1:
  add rdi, 7
  and rdi, -8
  mov rdx, rax
  add rax, rdi
  lea rsi, [rip + jogrt_ret_arena]
  add rsi, JOGRT_RET_ARENA_SIZE
  cmp rax, rsi
  jbe 2f
  # wrap
  lea rax, [rip + jogrt_ret_arena]
  mov rdx, rax
  add rax, rdi
2:
  mov qword ptr [rcx], rax
  mov rax, rdx
  ret

.globl jogrt_dispatcher_stub
.type jogrt_dispatcher_stub, @function
jogrt_dispatcher_stub:
  ret

# Synchronous "spawn": call fn(arg) on this thread (Dispatcher stub).
# For cooperative stackful launch use jogrt_go (linux_x64_coro.s).
# rdi = function pointer, rsi = arg
.globl jogrt_spawn
.type jogrt_spawn, @function
jogrt_spawn:
  mov rax, rdi
  mov rdi, rsi
  call rax
  ret

# Returning mainloop (desktop): rdi = tick fn () -> i64/i32; stop when tick returns 0.
# Emscripten/wasm is a separate target (JOG-90); this is the native while-loop actual.
.globl jog_host_run_loop
.type jog_host_run_loop, @function
.globl jogrt_host_run_loop
.type jogrt_host_run_loop, @function
jog_host_run_loop:
jogrt_host_run_loop:
  push rbp
  mov rbp, rsp
  push rbx
  mov rbx, rdi
  test rbx, rbx
  jz 2f
1:
  xor eax, eax
  call rbx
  test rax, rax
  jnz 1b
2:
  pop rbx
  pop rbp
  ret

.section .rodata
jogrt_oom_msg:
  .ascii "jogrt: out of memory\n"
jogrt_oom_msg_len = . - jogrt_oom_msg
