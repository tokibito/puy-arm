/* Without arguments an instruction, with one a system call that puy-arm does not have. */
__attribute__((used)) void start(long *stack) {
    if (stack[0] > 1)
        asm volatile("mov x8, #1000\n  svc #0" : : : "x8", "x0");
    else
        asm volatile(".inst 0x5e282820" : : : "v0"); /* SHA256SU0 */
    asm volatile("mov x0, #0\n  mov x8, #94\n  svc #0" : : : "x8", "x0");
}
asm(".globl _start\n_start:\n  mov x0, sp\n  bl start\n");
