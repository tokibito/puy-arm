/* Threads by hand: clone, futex with and without a timeout, a pipe, and the end of a thread. */
typedef unsigned long u64;

static long call(long n, long a, long b, long c, long d, long e) {
    register long x8 asm("x8") = n;
    register long x0 asm("x0") = a;
    register long x1 asm("x1") = b;
    register long x2 asm("x2") = c;
    register long x3 asm("x3") = d;
    register long x4 asm("x4") = e;
    asm volatile("svc 0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3), "r"(x4) : "memory", "cc");
    return x0;
}
static void text(const char *s) {
    long n = 0;
    while (s[n]) n++;
    call(64, 1, (long)s, n, 0, 0);
}

static int lock, total, tid, never;
static int pipes[2];

__attribute__((used)) static void worker(void) {
    for (int i = 0; i < 20000; i++) {
        while (__atomic_exchange_n(&lock, 1, __ATOMIC_ACQUIRE)) call(98, (long)&lock, 128, 1, 0, 0);
        total = total + 1;
        __atomic_store_n(&lock, 0, __ATOMIC_RELEASE);
        if (i % 50 == 0) call(98, (long)&lock, 129, 1, 0, 0);
    }
    call(98, (long)&lock, 129, 100, 0, 0);
    call(64, pipes[1], (long)"message", 7, 0, 0);
    call(93, 0, 0, 0, 0, 0);
}

long spawn(void *stack, long flags, int *parent, int *child);
asm(".globl spawn\nspawn:\n"
    "  mov x5, x0\n  mov x0, x1\n  mov x1, x5\n  mov x4, x3\n  mov x3, #0\n"
    "  mov x8, #220\n  svc #0\n  cbz x0, 1f\n  ret\n1: b worker\n");

__attribute__((used)) void start(void) {
    int parent = 0;
    call(59, (long)pipes, 0x80000, 0, 0, 0);
    long stack = call(222, 0, 65536, 3, 0x22, -1);
    tid = 1;
    long id = spawn((void *)(stack + 65536), 0x7d0f00, &parent, &tid);
    if (id > 0 && parent == id) text("started\n");
    for (int i = 0; i < 20000; i++) {
        while (__atomic_exchange_n(&lock, 1, __ATOMIC_ACQUIRE)) call(98, (long)&lock, 128, 1, 0, 0);
        total = total + 1;
        __atomic_store_n(&lock, 0, __ATOMIC_RELEASE);
        call(98, (long)&lock, 129, 1, 0, 0);
    }
    char buffer[16] = {0};
    if (call(63, pipes[0], (long)buffer, 15, 0, 0) == 7) text(buffer);
    text("\n");
    int v;
    while ((v = __atomic_load_n(&tid, __ATOMIC_ACQUIRE))) call(98, (long)&tid, 0, v, 0, 0);
    if (total == 40000) text("counted\n");
    long time[2] = {0, 20000000};
    if (call(98, (long)&never, 128, 0, (long)time, 0) == -110) text("timed out\n");
    if (call(98, (long)&never, 128, 1, 0, 0) == -11) text("changed\n");
    call(94, 0, 0, 0, 0, 0);
}
asm(".globl _start\n_start:\n  bl start\n");
