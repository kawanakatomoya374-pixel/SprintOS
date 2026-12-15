/* CPU layer: GDT with ring-3 segments and one TSS per CPU, the IDT, per-CPU blocks and the SYSCALL MSRs.
 * Policy lives in Sprint; this file only provides the mechanisms (see cpu.S for the trap entry). */
#include "cpu.h"
#include "kernel.h"
#include <string.h>

typedef struct __attribute__((packed)) Tss {
    uint32_t rsvd0;
    uint64_t rsp[3];
    uint64_t rsvd1;
    uint64_t ist[7];
    uint64_t rsvd2;
    uint16_t rsvd3;
    uint16_t iopb_off;
    uint8_t iopb[8192 + 1];
} Tss;

typedef struct IdtEntry {
    uint16_t lo, sel;
    uint8_t ist, attr;
    uint16_t mid;
    uint32_t hi, zero;
} IdtEntry;
_Static_assert(sizeof(IdtEntry) == 16, "an x86-64 IDT gate is 16 bytes");

enum { TRAP_STACK = 16384 };

PerCpu g_pc[MAX_CPUS] __attribute__((aligned(64)));
static Tss g_tss[MAX_CPUS] __attribute__((aligned(16)));
static uint64_t g_gdt[5 + 2 * MAX_CPUS] __attribute__((aligned(16)));
static IdtEntry g_idt[256] __attribute__((aligned(16)));
static uint8_t g_trap_stack[MAX_CPUS][TRAP_STACK] __attribute__((aligned(16)));
static uint64_t g_kernel_fs;
/* each CPU's own thread-local storage: the Sprint runtime keeps per-VM scratch state in _Thread_local variables (trace recorder, JIT), and libc has errno and
 * its thread block. The BSP uses the block libc set up at start; an application processor gets a zeroed .tbss (os/link.ld: __tls_size) with a copy of
 * the BSP's thread control block. */
enum { TLS_AREA = 128 * 1024, TLS_TCB = 1024 };
static uint8_t g_tls_area[MAX_CPUS][TLS_AREA] __attribute__((aligned(64)));
extern char __tls_size[];
static uint64_t cpu_tls(int id) {
    if (id == 0) return g_kernel_fs;
    if ((uint64_t)(uintptr_t)__tls_size + 64 > TLS_AREA - TLS_TCB) kpanic("static TLS is larger than the per-CPU area");
    uint64_t tp = (uint64_t)(uintptr_t)&g_tls_area[id][TLS_AREA - TLS_TCB];
    memset(g_tls_area[id], 0, TLS_AREA);
    memcpy((void *)(uintptr_t)tp, (const void *)(uintptr_t)g_kernel_fs, TLS_TCB);
    *(uint64_t *)(uintptr_t)tp = tp; /* the thread block's self pointer */
    return tp;
}
volatile uint64_t g_irq_count[256];
int lapic_present;
extern const uint64_t isr_table[256];
extern char pml4[];
extern void syscall_entry(void);

static void wrmsr_(uint32_t msr, uint64_t v) {
    __asm__ volatile("wrmsr" : : "c"(msr), "a"((uint32_t)v), "d"((uint32_t)(v >> 32)));
}
static uint64_t rdmsr_(uint32_t msr) {
    uint32_t lo, hi;
    __asm__ volatile("rdmsr" : "=a"(lo), "=d"(hi) : "c"(msr));
    return ((uint64_t)hi << 32) | lo;
}

static void idt_build(void) {
    for (int i = 0; i < 256; i++) {
        uint64_t a = isr_table[i];
        g_idt[i].lo = (uint16_t)a;
        g_idt[i].sel = SEL_KCODE;
        g_idt[i].attr = 0x8E; /* present, ring 0, interrupt gate (IF cleared on entry) */
        g_idt[i].mid = (uint16_t)(a >> 16);
        g_idt[i].hi = (uint32_t)(a >> 32);
    }
}

static void gdt_build(void) {
    g_gdt[0] = 0;
    g_gdt[1] = 0x00AF9A000000FFFFull; /* 0x08 kernel code */
    g_gdt[2] = 0x00CF92000000FFFFull; /* 0x10 kernel data */
    g_gdt[3] = 0x00CFF2000000FFFFull; /* 0x18 user data */
    g_gdt[4] = 0x00AFFA000000FFFFull; /* 0x20 user code (64-bit) */
    for (int c = 0; c < MAX_CPUS; c++) {
        uint64_t base = (uint64_t)(uintptr_t)&g_tss[c];
        uint64_t lim = sizeof(Tss) - 1;
        g_gdt[5 + 2 * c] = (lim & 0xFFFF) | ((base & 0xFFFFFF) << 16) | (0x89ull << 40) | (((lim >> 16) & 0xF) << 48) |
                           (((base >> 24) & 0xFF) << 56);
        g_gdt[6 + 2 * c] = base >> 32;
    }
}

/* the legacy 8259 PICs: move them out of the exception vectors and mask everything (the LAPIC/IOAPIC take over) */
static void pic_disable(void) {
    outb(0x20, 0x11);
    outb(0xA0, 0x11);
    outb(0x21, 0x20); /* IRQ0-7 -> vectors 0x20.. (never delivered: all masked) */
    outb(0xA1, 0x28);
    outb(0x21, 4);
    outb(0xA1, 2);
    outb(0x21, 1);
    outb(0xA1, 1);
    outb(0x21, 0xFF);
    outb(0xA1, 0xFF);
}

/* The kernel's own code and read-only data are mapped read-only (4 KiB pages instead of the 2 MiB ones of boot.S), and CR0.WP makes ring 0 obey: a stray write
   into the image (a wild pointer, a DMA is not stopped by this) stops at the instruction that did it, with its address in the exception report. */
extern char pd0[];
extern char __image_start[], __data_start[];
static uint64_t g_ro_pt[8][512] __attribute__((aligned(4096)));
void protect_image(void) {
    uint64_t lo = (uint64_t)(uintptr_t)__image_start, hi = (uint64_t)(uintptr_t)__data_start;
    if (lo != 0x100000u || hi > 8u * 2u * 1024u * 1024u) return; /* relocated by a loader, or an image that does not fit: leave it writable */
    uint64_t *pd = (uint64_t *)(uintptr_t)pd0;
    for (uint64_t i = 0; i * 2u * 1024u * 1024u < hi; i++) {
        for (uint64_t j = 0; j < 512; j++) {
            uint64_t a = i * 2u * 1024u * 1024u + j * 4096u;
            g_ro_pt[i][j] = a | 1u | ((a >= lo && a < hi) ? 0u : 2u); /* present; writable except the image's code and read-only data */
        }
        pd[i] = (uint64_t)(uintptr_t)g_ro_pt[i] | 3u;
    }
    uint64_t cr3;
    __asm__ volatile("mov %%cr3, %0; mov %0, %%cr3" : "=r"(cr3) : : "memory"); /* flush */
    uint64_t cr0;
    __asm__ volatile("mov %%cr0, %0" : "=r"(cr0));
    __asm__ volatile("mov %0, %%cr0" : : "r"(cr0 | (1ull << 16)) : "memory");
}
/* the kernel's own page tables are written by Sprint code (it maps devices): those writes are legitimate */
int kernel_table_addr(uint64_t a) {
    uint64_t pd = (uint64_t)(uintptr_t)pd0, pt = (uint64_t)(uintptr_t)g_ro_pt;
    return (a >= pd && a < pd + 4u * 4096u) || (a >= pt && a < pt + sizeof g_ro_pt);
}
void cpu_enable_wp(void) {
    uint64_t cr0;
    __asm__ volatile("mov %%cr0, %0" : "=r"(cr0));
    __asm__ volatile("mov %0, %%cr0" : : "r"(cr0 | (1ull << 16)) : "memory");
}

/* AVX: when the CPU has XSAVE and AVX (and the OS may enable them: x87, SSE and AVX state in XCR0), turn on CR4.OSXSAVE and XCR0 on this CPU; g_xsave then makes the
 * trap and return code keep the whole state (the YMM upper halves) of each thread with XSAVE/XRSTOR instead of FXSAVE/FXRSTOR. Every CPU does this for itself. */
extern volatile uint32_t g_xsave;
static void cpu_init_avx(void) {
    uint32_t a, b, c, d;
    __asm__ volatile("cpuid" : "=a"(a), "=b"(b), "=c"(c), "=d"(d) : "a"(1), "c"(0));
    if (!((c >> 26) & 1) || !((c >> 28) & 1)) return;                 /* XSAVE and AVX */
    __asm__ volatile("cpuid" : "=a"(a), "=b"(b), "=c"(c), "=d"(d) : "a"(0xD), "c"(0));
    if ((a & 7) != 7) return;                                         /* the CPU supports x87, SSE and AVX state */
    uint64_t cr4;
    __asm__ volatile("mov %%cr4, %0" : "=r"(cr4));
    __asm__ volatile("mov %0, %%cr4" : : "r"(cr4 | (1ull << 18)) : "memory");   /* OSXSAVE */
    __asm__ volatile("xsetbv" : : "a"(7u), "d"(0u), "c"(0u));
    __atomic_store_n(&g_xsave, 1, __ATOMIC_SEQ_CST);
}

/* make this CPU ready: its GDT/TSS/IDT, GS base (per-CPU block) and the SYSCALL MSRs */
void cpu_init(int id) {
    static int built;
    if (!built) {
        pic_disable();
        idt_build();
        gdt_build();
        built = 1;
    }
    if (id != 0) cpu_enable_wp();
    PerCpu *pc = &g_pc[id];
    pc->self = (uint64_t)(uintptr_t)pc;
    pc->id = (uint64_t)id;
    pc->rsp0 = (uint64_t)(uintptr_t)&g_trap_stack[id][TRAP_STACK];
    pc->kcr3 = (uint64_t)(uintptr_t)pml4; /* the kernel's own page tables: every trap from ring 3 returns to them (see cpu.S) */
    if (id == 0) {
        uint64_t fs = rdmsr_(0xC0000100);
        g_kernel_fs = fs;
    }
    pc->kfs = cpu_tls(id);
    if (id != 0) wrmsr_(0xC0000100, pc->kfs); /* libc's thread pointer: this CPU's own */
    Tss *t = &g_tss[id];
    t->rsp[0] = pc->rsp0;
    t->iopb_off = (uint16_t)offsetof(Tss, iopb);
    memset(t->iopb, 0xFF, sizeof t->iopb); /* no port access from ring 3 */
    struct __attribute__((packed)) { uint16_t lim; uint64_t base; } g = {(uint16_t)(sizeof g_gdt - 1), (uint64_t)(uintptr_t)g_gdt};
    __asm__ volatile("lgdt %0" : : "m"(g));
    /* reload CS and the data segments from the new GDT (an AP arrives with the trampoline's selectors) */
    __asm__ volatile("pushq $0x08\n\tleaq 1f(%%rip), %%rax\n\tpushq %%rax\n\tlretq\n1:\n\tmovw $0x10, %%ax\n\tmovw %%ax, %%ds\n\tmovw %%ax, %%es\n\tmovw %%ax, %%ss"
                     : : : "rax", "memory");
    struct __attribute__((packed)) { uint16_t lim; uint64_t base; } i = {(uint16_t)(sizeof g_idt - 1), (uint64_t)(uintptr_t)g_idt};
    __asm__ volatile("lidt %0" : : "m"(i));
    uint16_t sel = (uint16_t)(0x28 + 16 * id);
    __asm__ volatile("ltr %0" : : "r"(sel));
    wrmsr_(0xC0000101, (uint64_t)(uintptr_t)pc); /* GS base: the per-CPU block */
    wrmsr_(0xC0000102, 0);                       /* KERNEL_GS_BASE: user value */
    wrmsr_(0xC0000080, rdmsr_(0xC0000080) | 1);  /* EFER.SCE */
    wrmsr_(0xC0000081, ((uint64_t)SEL_KCODE << 32) | ((uint64_t)0x10 << 48));
    wrmsr_(0xC0000082, (uint64_t)(uintptr_t)syscall_entry);
    wrmsr_(0xC0000084, 0x200 | 0x100 | 0x400);   /* SFMASK: clear IF, TF, DF on entry */
    cpu_init_avx();
}

/* record the kernel's FS base (libc's thread pointer) once libc has set it up; every CPU restores it on a trap */
void cpu_capture_fs(void) {
    g_kernel_fs = rdmsr_(0xC0000100);
    for (int i = 0; i < MAX_CPUS; i++) g_pc[i].kfs = g_kernel_fs;
}

/* the I/O permission bitmap of this CPU's TSS: bit set = port denied */
uint8_t *cpu_iopb(int id) { return g_tss[id].iopb; }

/* an interrupt arrived while the kernel was idle (hlt): count it; the Sprint scheduler looks at the counters */
/* device interrupts (vectors IRQ_BASE .. IRQ_BASE + 23 = I/O APIC inputs 0..23): the pin is masked here (a level-triggered device keeps asserting
 * until its driver has served it; the driver unmasks it again with irq_unmask once it has) and noted in g_irq_pending for the scheduler. */
volatile uint64_t g_irq_pending;
volatile uint32_t *g_ioapic;
static volatile int g_ioapic_lock;
static void ioapic_lock(void) {
    while (__atomic_exchange_n(&g_ioapic_lock, 1, __ATOMIC_ACQUIRE)) __builtin_ia32_pause();
}
static void ioapic_unlock(void) { __atomic_store_n(&g_ioapic_lock, 0, __ATOMIC_RELEASE); }
uint32_t ioapic_rd(uint32_t reg) {
    ioapic_lock();
    g_ioapic[0] = reg;
    uint32_t v = g_ioapic[4];
    ioapic_unlock();
    return v;
}
void ioapic_wr(uint32_t reg, uint32_t v) {
    ioapic_lock();
    g_ioapic[0] = reg;
    g_ioapic[4] = v;
    ioapic_unlock();
}
void ioapic_set_mask(uint32_t gsi, int masked) {
    if (!g_ioapic) return;
    ioapic_lock();
    g_ioapic[0] = 0x10 + 2 * gsi;
    uint32_t lo = g_ioapic[4];
    g_ioapic[0] = 0x10 + 2 * gsi;
    g_ioapic[4] = masked ? (lo | 0x10000u) : (lo & ~0x10000u);
    ioapic_unlock();
}
void kernel_irq(uint64_t vec);
void kernel_irq(uint64_t vec) {
    if (vec >= IRQ_BASE && vec < IRQ_BASE + 24) {
        ioapic_set_mask((uint32_t)(vec - IRQ_BASE), 1);
        __atomic_fetch_or(&g_irq_pending, 1ull << (vec - IRQ_BASE), __ATOMIC_RELEASE);
    }
    g_irq_count[vec & 255]++;
    volatile uint32_t *lapic = (volatile uint32_t *)(uintptr_t)0xFEE00000u;
    if (lapic_present) lapic[0xB0 / 4] = 0; /* EOI */
}
