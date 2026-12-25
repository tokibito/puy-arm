// A kernel of a few lines: it prints what each exception looks like, and changes page tables. The
// test compares its output with that of qemu-system-aarch64.
typedef unsigned long u64;
typedef unsigned int u32;

#define SERIAL (*(volatile u32 *)0x9000000)
#define READ(name) ({ u64 v_; asm volatile("mrs %0, " #name : "=r"(v_)); v_; })
#define WRITE(name, value) asm volatile("msr " #name ", %0\n isb" ::"r"((u64)(value)))
#define HIGH 0xffff000000000000ul

#define PAGE 0x403ul     // a page with the access flag
#define BLOCK 0x401ul
#define USER 0x40ul
#define RDONLY 0x80ul
#define PXN (1ul << 53)
#define UXN (1ul << 54)
#define DEVICE (1ul << 2) // MAIR 1

struct frame { u64 x[31], user_sp, pc, state; };

extern char user_start[], user_end[], vectors[];
void enter_user(u64 pc, u64 sp);
void leave_user(void);
void on_user_stack(void);

static u64 low0[512], low1[512], low2[512], low3[512], data3[512] __attribute__((aligned(4096)));
static u64 low0b[512] __attribute__((aligned(4096)));
static u64 high0[512] __attribute__((aligned(4096)));
static u64 high1[512] __attribute__((aligned(4096)));
static u64 high2[512] __attribute__((aligned(4096)));
static u64 high3[512] __attribute__((aligned(4096)));
static u64 pages[16][512] __attribute__((aligned(4096)));

static void put(const char *s) { while (*s) SERIAL = *s++; }
static void hex(u64 v) {
    int i = 60;
    while (i > 0 && !(v >> i)) i -= 4;
    for (; i >= 0; i -= 4) SERIAL = "0123456789abcdef"[(v >> i) & 15];
}
static void show(const char *name, u64 v) { put(name); put(" "); hex(v); put("\n"); }

static void flush_page(u64 a) {
    asm volatile("dsb ishst\n tlbi vaae1is, %0\n dsb ish\n isb" ::"r"((a >> 12) & 0xfffffffffff));
}

static u64 skip; // where to go on after a fault of the kernel

void handle(struct frame *f, u64 vector) {
    u64 esr = READ(esr_el1), far = READ(far_el1), class = esr >> 26;
    if (class == 0x15 && vector == 8) {
        u64 n = esr & 0xffff;
        if (n == 99) { put("user done\n"); asm volatile("b leave_user"); }
        show("  user says", f->x[0]);
        return;
    }
    put("exception "); hex(vector); put(" esr ");
    // The trap of MSR DAIFSet: qemu 8.2 swaps Op1 and Op2 in it, so only the class is compared
    if (class == 0x18 && (esr >> 20 & 3) == 0) { hex(class); put(" (class)"); } else hex(esr);
    if (class >= 0x20 && class <= 0x25) { put(" far "); hex(far); }
    put(" state "); hex(f->state);
    if (vector == 8) { put(" pc "); hex(f->pc); }
    put(" daif "); hex(READ(daif)); put("\n");
    if (vector == 8 && class == 0x24) {
        if (far >> 12 == 0x600) { data3[0] &= ~RDONLY; flush_page(far); return; }
        if (far >> 12 == 0x602) { data3[2] = (u64)pages[2] | PAGE | USER | UXN | PXN; asm("dsb ish"); return; }
    }
    if (vector == 8 && class == 7) { WRITE(cpacr_el1, 3 << 20); return; }
    if (vector == 8 && (class == 0x20 || class == 0x22)) { f->pc = f->x[30]; return; }
    if (skip) { f->pc = skip; skip = 0; return; }
    f->pc += 4;
}

// Loads or stores that may fault; -1 then
static u64 load(u64 a) {
    u64 v;
    asm volatile("adr %0, 1f\n str %0, [%2]\n mov %0, #-1\n ldr %0, [%1]\n 1: str xzr, [%2]"
                 : "=&r"(v) : "r"(a), "r"(&skip) : "memory");
    return v;
}
static void store(u64 a, u64 v) {
    u64 t;
    asm volatile("adr %0, 1f\n str %0, [%2]\n str %3, [%1]\n 1: str xzr, [%2]"
                 : "=&r"(t) : "r"(a), "r"(&skip), "r"(v) : "memory");
}
static u64 load_as_user(u64 a) {
    u64 v;
    asm volatile("adr %0, 1f\n str %0, [%2]\n mov %0, #-1\n ldtr %0, [%1]\n 1: str xzr, [%2]"
                 : "=&r"(v) : "r"(a), "r"(&skip) : "memory");
    return v;
}
static void store_as_user(u64 a, u64 v) {
    u64 t;
    asm volatile("adr %0, 1f\n str %0, [%2]\n sttr %3, [%1]\n 1: str xzr, [%2]"
                 : "=&r"(t) : "r"(a), "r"(&skip), "r"(v) : "memory");
}
static u64 translate(u64 a, int write) {
    if (write) asm volatile("at s1e0w, %0\n isb" ::"r"(a));
    else asm volatile("at s1e1r, %0\n isb" ::"r"(a));
    u64 p = READ(par_el1);
    return p & 1 ? p & 0x7f : p & 0xfffffffff000ul;
}

// A function that code writes: returns the number in it
static u64 run_code(u64 at) { return ((u64(*)(void))at)(); }

void main(void) {
    put("start\n");
    show("level", READ(currentel));
    show("daif", READ(daif));
    show("spsel", READ(spsel));
    asm volatile("svc #42");
    asm volatile("brk #5");
    on_user_stack();
    asm volatile(".word 0");

    // Low: the devices and the RAM as they are, the code and the stack of the user from 0x500000
    // on, its data from 0x600000 on
    low0[0] = (u64)low1 | 3;
    low1[0] = (u64)low2 | 3;
    low1[1] = 0x40000000ul | BLOCK | UXN; // 1 GiB
    low2[0x9000000 >> 21] = 0x9000000 | BLOCK | DEVICE | PXN | UXN;
    low2[2] = (u64)low3 | 3;
    low2[3] = (u64)data3 | 3;
    for (int i = 0; i < (user_end - user_start + 7) / 8; i++) pages[4][i] = ((u64 *)user_start)[i];
    low3[0x100] = (u64)pages[4] | PAGE | USER | RDONLY | PXN;
    low3[0x101] = (u64)pages[5] | PAGE | USER | UXN | PXN; // the stack
    data3[0] = (u64)pages[0] | PAGE | USER | RDONLY | UXN | PXN;
    data3[1] = (u64)pages[1] | PAGE | USER | UXN | PXN;
    data3[3] = (u64)pages[3] | PAGE | USER | UXN | PXN;
    data3[0x100] = (u64)pages[6] | PAGE | UXN | PXN; // 0x700000: only for EL1
    pages[0][0] = 0x1234;

    // High: 2 MiB of RAM as a block, and pages
    high0[0] = (u64)high1 | 3;
    high1[0] = (u64)high2 | 3;
    high2[0] = (u64)high3 | 3;
    high2[1] = 0x40000000ul | BLOCK | UXN | PXN;
    high3[1] = (u64)pages[7] | PAGE | UXN;
    high3[2] = (u64)pages[8] | PAGE | RDONLY | UXN;
    high3[3] = (u64)pages[9] | 3 | UXN; // without the access flag
    high3[4] = (u64)pages[10] | PAGE | UXN | PXN;
    pages[7][0] = 0x7777; pages[8][0] = 0x8888; pages[9][0] = 0x9999; pages[10][0] = 0xaaaa;

    WRITE(mair_el1, 0x00ff);
    WRITE(tcr_el1, 16 | (16 << 16) | (2ul << 30) | (3 << 8) | (3 << 10) | (3 << 12) |
                       (3 << 24) | (3 << 26) | (3 << 28) | (2ul << 32) | (1ul << 37));
    WRITE(ttbr0_el1, low0);
    WRITE(ttbr1_el1, high0);
    asm volatile("dsb ish\n tlbi vmalle1\n dsb ish\n isb");
    WRITE(sctlr_el1, READ(sctlr_el1) | 1);
    put("translation on\n");

    show("high page", load(HIGH + 0x1000));
    store(HIGH + 0x1008, 0x55);
    show("the same page", pages[7][1]);
    show("block", load(HIGH + 0x200000 + ((u64)&pages[8][0] - 0x40000000)));
    show("read only", load(HIGH + 0x2000));
    store(HIGH + 0x2000, 1);
    show("access flag", load(HIGH + 0x3000));
    show("not mapped", load(HIGH + 0x5000));
    show("level 2", load(HIGH + 0x600000));
    show("level 1", load(HIGH + 0x40000000));
    show("level 0", load(HIGH + 0x8000000000));
    show("no region", load(0x1000000000000));
    show("no region", load(0xfffe000000000000));
    show("tag", load(0x5a00000000000000ul | (u64)&pages[8][0]));
    show("at", translate(HIGH + 0x2abc, 0));
    show("at", translate(0x600000, 1) );
    show("at", translate(HIGH + 0x5000, 0));
    show("at", translate(HIGH + 0x201000, 0));

    // Unprivileged loads and stores
    show("ldtr", load_as_user(0x600000));
    show("ldtr", load_as_user(0x700000));
    store_as_user(0x601000, 0x66);
    show("sttr", pages[1][0]);
    store_as_user(0x600000, 0x66);

    // Another page at the same address
    high3[1] = (u64)pages[8] | PAGE | UXN;
    flush_page(HIGH + 0x1000);
    show("changed", load(HIGH + 0x1000));
    high3[1] = 0;
    flush_page(HIGH + 0x1000);
    show("gone", load(HIGH + 0x1000));

    // Code that changes
    u32 *code = (u32 *)pages[11];
    for (int i = 1; i <= 3; i++) {
        code[0] = 0xd2800000 | (i * 0x111 << 5); // mov x0, #
        code[1] = 0xd65f03c0;                    // ret
        asm volatile("dc cvau, %0\n dsb ish\n ic ivau, %0\n dsb ish\n isb" ::"r"(code));
        show("code", run_code((u64)code));
    }
    code[0] = 0xd2800000 | (0x444 << 5);
    asm volatile("dc cvau, %0\n dsb ish\n ic ialluis\n dsb ish\n isb" ::"r"(code));
    show("code", run_code((u64)code));

    // An instruction of a page that must not run
    u64 back;
    asm volatile("adr %0, 1f\n str %0, [%2]\n blr %1\n 1:" : "=&r"(back) : "r"(HIGH + 0x4000), "r"(&skip) : "x30", "memory");

    WRITE(tpidr_el0, 0xabcdef);
    enter_user(0x500000, 0x502000);

    // Other tables for the low addresses: the user pages are gone
    low0b[0] = low0[0];
    static u64 low1b[512] __attribute__((aligned(4096)));
    static u64 low2b[512] __attribute__((aligned(4096)));
    low1b[0] = (u64)low2b | 3; low1b[1] = low1[1]; low2b[0x9000000 >> 21] = low2[0x9000000 >> 21];
    low0b[0] = (u64)low1b | 3;
    show("before", load(0x600000));
    WRITE(ttbr0_el1, (u64)low0b | (5ul << 48));
    show("other tables", load(0x600000));
    WRITE(ttbr0_el1, (u64)low0 | (6ul << 48));
    show("back", load(0x600000));

    // A loop with many translations and calls
    u64 sum = 0;
    for (u64 i = 0; i < 256; i++) *(u64 *)(HIGH + 0x300000 + i * 4096) = i * i;
    for (u64 i = 0; i < REPEAT; i++) sum += *(volatile u64 *)(HIGH + 0x300000 + ((i * 4096 * 7) & 0xff000)) + READ(tpidr_el0);
    show("sum", sum);
    put("end\n");
}
