// Live process environment (JOG-002.43). jogrt_envp_base was a startup
// snapshot, but libc setenv/putenv may realloc the array, so os.environ()
// and posix_spawnp must read libc's live `environ`. This object is linked
// only for libc builds; the -no-pie link gives `environ` a copy relocation,
// so this value tracks libc's internal environ after setenv/unsetenv.
extern char **environ;
char **jogrt_environ(void) { return environ; }