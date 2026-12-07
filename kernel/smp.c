/* Symmetric multiprocessing: starting application processors and running a scheduler loop on every CPU.
 * Every CPU runs its own Sprint VM (os/sprint/osmain.sp in "AP mode" on the others): its own scheduler, its own process table and run queue. There is no big
 * kernel lock. What the CPUs share (physical pages, process ids, names, shared-memory segments, the mailboxes they send each other messages through) is in
 * shared.c. User code runs outside the VM, in parallel on all CPUs, as before - and now so does the kernel's own work. */
#define SP_EMBED_INTERNAL 1
#include "sp.h"
#include "sprint.h"
#include "kernel.h"
#include "cpu.h"
#include "smp.h"
#include <string.h>

extern const uint8_t ap_tramp_start[], ap_tramp_end[], ap_data[];
extern char pml4[];

static SpVM *g_vm[MAX_CPUS];
static SpRef *g_pick[MAX_CPUS], *g_trap[MAX_CPUS];
static volatile int g_go;
static volatile int g_ap_up[MAX_CPUS];
static uint32_t g_timer_count;
static uint8_t g_ap_stack[MAX_CPUS][AP_STACK] __attribute__((aligned(16)));

#define LAPIC ((volatile uint32_t *)(uintptr_t)0xFEE00000u)

static int this_cpu(void) {
    uint64_t id;
    __asm__ volatile("movq %%gs:%c1, %0" : "=r"(id) : "i"(PC_ID));
    return (int)id;
}

/* the Sprint VM of the calling CPU installs its scheduler entry points */
void smp_set_hooks(SpVM *vm, SpRef *pick, SpRef *trap) {
    int id = this_cpu();
    g_vm[id] = vm;
    g_pick[id] = pick;
    g_trap[id] = trap;
}
void smp_set_timer(uint32_t count) { g_timer_count = count; }
void smp_go(void) { __atomic_store_n(&g_go, 1, __ATOMIC_RELEASE); }

static int64_t call_hook(int cpu, SpRef *r, int64_t v, int argc) {
    SpValue args[2] = {sp_int(cpu), sp_int(v)};
    SpValue ret = sp_nil();
    SpVM *vm = g_vm[cpu];
    SpStatus st = sp_call(vm, sp_ref_get(r), argc, args, &ret);
    if (st != SP_OK) {
        serial_puts("\n[kernel] scheduler hook failed\n");
        {
            VM *v_ = (VM *)vm;
            serial_puts("result ");
            { char c_ = (char)('0' + (int)v_->result / 100 % 10); serial_write(&c_, 1); c_ = (char)('0' + (int)v_->result / 10 % 10); serial_write(&c_, 1); c_ = (char)('0' + (int)v_->result % 10); serial_write(&c_, 1); }
            serial_puts(" uncaught-type ");
            { char c_ = (char)('0' + (int)v_->uncaught.type % 10); serial_write(&c_, 1); }
            serial_puts(v_->in_iter ? " in_iter" : " no-iter");
            serial_puts(v_->in_host ? " in_host" : " no-host");
            serial_puts(v_->hrun ? " hrun" : " no-hrun");
            serial_puts(" pend: ");
            ((VM *)vm)->pend_msg[sizeof(((VM *)vm)->pend_msg) - 1] = 0;
            serial_puts(v_->pend_msg);
            serial_puts(" msg: ");
            v_->fatal_msg[255] = 0;
            serial_puts(v_->fatal_msg);
            serial_puts("\n");
        }
        SpValue e = sp_last_error(vm);
        SpValue m;
        serial_puts("cpu ");
        { char c_ = (char)('0' + cpu % 10); serial_write(&c_, 1); }
        serial_puts(" status ");
        { char c_ = (char)('0' + (int)st / 100 % 10); serial_write(&c_, 1); c_ = (char)('0' + (int)st / 10 % 10); serial_write(&c_, 1); c_ = (char)('0' + (int)st % 10); serial_write(&c_, 1); }
        serial_puts(" error type ");
        { char c_ = (char)('0' + (int)e.type % 10); serial_write(&c_, 1); }
        serial_puts(": ");
        if (e.type == SP_T_STRING) {
            size_t n2;
            const char *s2 = sp_string_data(e, &n2);
            serial_write(s2, n2);
        }
        if (e.type == SP_T_ERROR && sp_get_member(vm, e, "message", &m) == SP_OK && m.type == SP_T_STRING) {
            size_t n;
            const char *s = sp_string_data(m, &n);
            serial_write(s, n);
            serial_puts("\n");
        }
        power_off();
    }
    return ret.type == SP_T_INT ? ret.as.i : 0;
}

/* futex waiters, counted per slot of the word's address (the Linux server counts a thread in before it reads the futex word and out when it leaves the wait): a
   FUTEX_WAKE that finds its slot empty has nobody to wake and is answered here, without a trip to the server */
static int g_fx[1024];

/* lx_write / lx_read (1044 / 1045) of the Linux server, done here when every page is mapped: no round trip through the scheduler (in Sprint code) */
static int fast_lx(void *ctx) {
    uint64_t *c = (uint64_t *)ctx;
    uint64_t flag = c[CTX_LXF / 8];
    uint64_t nr = c[CTX_RAX / 8];
    if (flag == 2) {                                       /* a Linux program */
        if (nr != 202) return 0;
        uint64_t op = c[CTX_RSI / 8] & 127;
        if (op != 1 && op != 10) return 0;                 /* FUTEX_WAKE, FUTEX_WAKE_BITSET */
        __atomic_thread_fence(__ATOMIC_SEQ_CST);           /* the word's store comes before the count is read */
        if (__atomic_load_n(&g_fx[(c[CTX_RDI / 8] >> 2) & 1023], __ATOMIC_SEQ_CST) != 0) return 0;
        c[CTX_RAX / 8] = 0;
        return 1;
    }
    if (flag != 1) return 0;
    if (nr == 1063) {                                      /* lx_futex_adj(address, delta) */
        int64_t d = (int64_t)c[CTX_RSI / 8];
        int *slot = &g_fx[(c[CTX_RDI / 8] >> 2) & 1023];
        int v = __atomic_add_fetch(slot, (int)d, __ATOMIC_SEQ_CST);
        if (v < 0) __atomic_store_n(slot, 0, __ATOMIC_SEQ_CST);
        c[CTX_RAX / 8] = 0;
        return 1;
    }
    if (nr != 1044 && nr != 1045) return 0;
    int64_t n = (int64_t)c[CTX_R10 / 8];
    uint64_t cr3 = shared_pid_cr3((int64_t)c[CTX_RDI / 8]);
    if (!cr3 || n <= 0) return 0;
    uint64_t own = c[CTX_CR3 / 8];
    int64_t done = nr == 1044 ? hw_copy_user(own, c[CTX_RDX / 8], cr3, c[CTX_RSI / 8], n) : hw_copy_user(cr3, c[CTX_RSI / 8], own, c[CTX_RDX / 8], n);
    if (done != n) return 0;
    c[CTX_RAX / 8] = 0;
    return 1;
}

/* the scheduler loop of one CPU: ask Sprint what to run, run it in ring 3, report the trap back */
static void smp_loop(int id) __attribute__((noreturn));
static void smp_loop(int id) {
    for (;;) {
        int64_t ctx = call_hook(id, g_pick[id], 0, 1);
        if (!ctx) {
            __asm__ volatile("sti; hlt; cli"); /* an interrupt (timer, kick, mailbox) ends the wait */
            continue;
        }
        int64_t v = enter_user((void *)(uintptr_t)ctx);
        while (v == TRAP_SYSCALL && fast_lx((void *)(uintptr_t)ctx)) v = enter_user((void *)(uintptr_t)ctx);
        (void)call_hook(id, g_trap[id], v, 2);
    }
}

void smp_run_bsp(void) {
    smp_loop(0);
}

void smp_kick(void) { LAPIC[0x300 / 4] = 0xC0000u | 0x21u; } /* all excluding self */

__attribute__((noreturn)) void ap_main(uint64_t idx);
__attribute__((noreturn)) void ap_main(uint64_t idx) {
    cpu_init((int)idx);
    LAPIC[0xF0 / 4] = 0x1FF;
    LAPIC[0x3E0 / 4] = 3;
    LAPIC[0x320 / 4] = 0x20000u | 0x20u;
    LAPIC[0x380 / 4] = g_timer_count;
    __atomic_store_n(&g_ap_up[idx], 1, __ATOMIC_RELEASE);
    while (!__atomic_load_n(&g_go, __ATOMIC_ACQUIRE)) __builtin_ia32_pause();
    ap_vm_run((int)idx); /* this CPU's own kernel VM: runs osmain (AP mode), which installs the hooks */
    smp_loop((int)idx);
}

static void icr(uint32_t apic, uint32_t lo) {
    LAPIC[0x310 / 4] = apic << 24;
    LAPIC[0x300 / 4] = lo;
    for (int i = 0; i < 1000000 && (LAPIC[0x300 / 4] & 0x1000); i++) __builtin_ia32_pause();
}
static void udelay(uint64_t us) {
    uint64_t t = uptime_us();
    while (uptime_us() - t < us) __builtin_ia32_pause();
}

int smp_start_ap(uint32_t apic_id, int idx) {
    if (idx <= 0 || idx >= MAX_CPUS) return 0;
    smp_note_apic(idx, apic_id);
    uint8_t *dst = (uint8_t *)(uintptr_t)0x8000;
    memcpy(dst, ap_tramp_start, (size_t)(ap_tramp_end - ap_tramp_start));
    volatile uint64_t *d = (volatile uint64_t *)(void *)(dst + (ap_data - ap_tramp_start));
    d[0] = (uint64_t)(uintptr_t)pml4;
    d[1] = (uint64_t)(uintptr_t)&g_ap_stack[idx][AP_STACK];
    d[2] = (uint64_t)(uintptr_t)ap_main;
    d[3] = (uint64_t)idx;
    g_ap_up[idx] = 0;
    icr(apic_id, 0x4500); /* INIT, level, assert */
    udelay(10000);
    icr(apic_id, 0x4600 | 0x08); /* SIPI: start at 0x8000 */
    udelay(200);
    icr(apic_id, 0x4600 | 0x08);
    for (int i = 0; i < 1000 && !__atomic_load_n(&g_ap_up[idx], __ATOMIC_ACQUIRE); i++) udelay(100);
    return __atomic_load_n(&g_ap_up[idx], __ATOMIC_ACQUIRE);
}
