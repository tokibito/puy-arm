/* Tries to write where the arguments say: files <path>... prints the result of each open. */
static long call(long n, long a, long b, long c, long d) {
    register long x8 asm("x8") = n;
    register long x0 asm("x0") = a;
    register long x1 asm("x1") = b;
    register long x2 asm("x2") = c;
    register long x3 asm("x3") = d;
    asm volatile("svc 0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3) : "memory");
    return x0;
}
__attribute__((used)) void start(long *stack) {
    char **argv = (char **)(stack + 1);
    for (long i = 1; i < stack[0]; i++) {
        long fd = call(56, -100, (long)argv[i], 01101, 0644); /* O_WRONLY, O_CREAT, O_TRUNC */
        if (fd >= 0) {
            call(64, fd, (long)"text", 4, 0);
            call(57, fd, 0, 0, 0);
            call(64, 1, (long)"written\n", 8, 0);
        } else {
            call(64, 1, (long)(fd == -13 ? "refused\n" : "failed\n"), 7 + (fd == -13), 0);
        }
    }
    call(94, 0, 0, 0, 0);
}
asm(".globl _start\n_start:\n  mov x0, sp\n  bl start\n");
