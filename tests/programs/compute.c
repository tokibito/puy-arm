/* Without the C library: control flow, recursion, sorting, 128-bit products, atomics, threads'
   building blocks, and the start of the stack (argv, envp, auxv). */
typedef unsigned long u64;
typedef unsigned int u32;

static long call(long n, long a, long b, long c) {
    register long x8 asm("x8") = n;
    register long x0 asm("x0") = a;
    register long x1 asm("x1") = b;
    register long x2 asm("x2") = c;
    asm volatile("svc 0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2) : "memory");
    return x0;
}

static u64 length(const char *s) {
    u64 n = 0;
    while (s[n]) n++;
    return n;
}
static void text(const char *s) { call(64, 1, (long)s, length(s)); }
static void number(const char *name, u64 v) {
    char b[24];
    int i = 23;
    b[i--] = 0;
    do { b[i--] = "0123456789abcdef"[v & 15]; v >>= 4; } while (v);
    text(name);
    text(" ");
    text(b + i + 1);
    text("\n");
}

static u64 state = 88172645463325252ul;
static u64 next(void) {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

static u32 fib(u32 n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }

static void sort(u64 *a, int low, int high) {
    if (low >= high) return;
    u64 pivot = a[(low + high) / 2];
    int i = low, j = high;
    while (i <= j) {
        while (a[i] < pivot) i++;
        while (a[j] > pivot) j--;
        if (i <= j) { u64 t = a[i]; a[i++] = a[j]; a[j--] = t; }
    }
    sort(a, low, j);
    sort(a, i, high);
}

static u64 classify(u32 v) {
    switch (v % 9) {
    case 0: return 11; case 1: return 7; case 2: return 23; case 3: return 5;
    case 4: return 91; case 5: return 2; case 6: return 40; case 7: return 1;
    default: return 0;
    }
}

static u64 numbers[1000];
static unsigned char bytes[4099];

__attribute__((used)) void start(long *stack) {
    long argc = stack[0];
    char **argv = (char **)(stack + 1);
    for (long i = 1; i < argc; i++) { text(argv[i]); text("\n"); }
    long *p = stack + 1 + argc + 1;
    while (*p++) {}
    for (; *p; p += 2)
        if (*p == 6) number("page", p[1]);
    number("aligned", (u64)stack & 15);

    number("fib", fib(18));
    u64 sum = 0;
    for (int i = 0; i < 1000; i++) numbers[i] = next();
    sort(numbers, 0, 999);
    for (int i = 1; i < 1000; i++) sum += (numbers[i - 1] <= numbers[i]) * i;
    number("sorted", sum);
    for (int i = 0; i < 1000; i++) {
        unsigned __int128 product = (unsigned __int128)next() * next();
        sum += (u64)(product >> 64) ^ (u64)product;
        sum = sum * 31 + next() / (next() >> 20 | 1) + classify((u32)next());
    }
    number("arithmetic", sum);
    /* unaligned, across pages */
    for (int i = 0; i < 4099; i++) bytes[i] = (unsigned char)next();
    for (int i = 0; i + 8 <= 4099; i += 7) {
        u64 v;
        __builtin_memcpy(&v, bytes + i, 8);
        v = v * 3 + i;
        __builtin_memcpy(bytes + (i * 5) % 4091, &v, 8);
    }
    sum = 0;
    for (int i = 0; i < 4099; i++) sum = sum * 131 + bytes[i];
    number("bytes", sum);
    static u64 counter;
    for (int i = 0; i < 100; i++) __atomic_fetch_add(&counter, i, __ATOMIC_SEQ_CST);
    u64 expected = 4950;
    int swapped = __atomic_compare_exchange_n(&counter, &expected, 5, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
    number("atomics", counter * 2 + swapped);
    call(94, 42, 0, 0);
}

asm(".globl _start\n_start:\n  mov x0, sp\n  bl start\n");
