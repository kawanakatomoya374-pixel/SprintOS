/* The `hw` module: raw hardware access for Sprint programs running as the operating system.
 * Everything here is unchecked on purpose - the OS written in Sprint is the only thing in the machine. */
#define SP_EMBED_INTERNAL 1
#include "sp.h"
#include "sprint.h"
#include "kernel.h"
#include "cpu.h"
#include "smp.h"
#include <stdlib.h>
#include <string.h>


static SpStatus need_int(SpVM *vm, SpValue v, int64_t *out) {
    if (v.type != SP_T_INT) return sp_throw(vm, "TypeError", "hw: expected an int, got %s", sp_type_name(v));
    *out = v.as.i;
    return SP_OK;
}
#define ARG_INT(i, var)                                  \
    int64_t var = 0;                                     \
    do {                                                 \
        SpStatus s_ = need_int(vm, argv[i], &var);       \
        if (s_ != SP_OK) return s_;                      \
    } while (0)

static SpStatus h_inb(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, p);
    *ret = sp_int(inb((uint16_t)p));
    return SP_OK;
}
static SpStatus h_inw(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, p);
    *ret = sp_int(inw((uint16_t)p));
    return SP_OK;
}
static SpStatus h_inl(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, p);
    *ret = sp_int(inl((uint16_t)p));
    return SP_OK;
}
static SpStatus h_outb(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, p);
    ARG_INT(1, v);
    outb((uint16_t)p, (uint8_t)v);
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_outw(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, p);
    ARG_INT(1, v);
    outw((uint16_t)p, (uint16_t)v);
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_outl(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, p);
    ARG_INT(1, v);
    outl((uint16_t)p, (uint32_t)v);
    *ret = sp_nil();
    return SP_OK;
}

#define PEEK(NAME, T)                                                                          \
    static SpStatus NAME(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {              \
        (void)argc;                                                                            \
        ARG_INT(0, a);                                                                         \
        T v;                                                                                   \
        memcpy(&v, (const void *)(uintptr_t)a, sizeof v);                                      \
        *ret = sp_int((int64_t)v);                                                             \
        return SP_OK;                                                                          \
    }
extern char _end[];
extern char __image_start[];
/* a write by a native function into the kernel's own image (its code, data, stacks) is a bug in the caller: stop where it happens */
static void guard_dest(const char *who, uint64_t a, uint64_t n) {
    uint64_t lo = (uint64_t)(uintptr_t)__image_start, hi = (uint64_t)(uintptr_t)_end;
    if (n != 0 && a < hi && a + n > lo) {
        kernel_note_hex(who, (unsigned long)a);
        kernel_note_hex("  length", (unsigned long)n);
        kpanic("a native function writes into the kernel image");
    }
}
/* a poke into the image (the value is not looked at: a program's register value that happens to look like an address is not a page-table entry) */
static void guard_poke(uint64_t a, uint64_t n, uint64_t v) {
    (void)v;
    if (kernel_table_addr(a)) return;             /* the kernel maps devices by writing its own page tables */
    guard_dest("hw.poke", a, n);
}
#define POKE(NAME, T)                                                                          \
    static SpStatus NAME(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {              \
        (void)argc;                                                                            \
        ARG_INT(0, a);                                                                         \
        ARG_INT(1, x);                                                                         \
        T v = (T)x;                                                                            \
        guard_poke((uint64_t)a, sizeof v, (uint64_t)x);                                        \
        memcpy((void *)(uintptr_t)a, &v, sizeof v);                                            \
        *ret = sp_nil();                                                                       \
        return SP_OK;                                                                          \
    }
PEEK(h_peek8, uint8_t)
PEEK(h_peek16, uint16_t)
PEEK(h_peek32, uint32_t)
PEEK(h_peek64, int64_t)
POKE(h_poke8, uint8_t)
POKE(h_poke16, uint16_t)
POKE(h_poke32, uint32_t)
POKE(h_poke64, int64_t)

static SpStatus h_fb_info(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    (void)argv;
    if (!g_fb.present) {
        *ret = sp_nil();
        return SP_OK;
    }
    SpStatus s = sp_new_array(vm, 5, ret);
    if (s != SP_OK) return s;
    (void)sp_array_push(vm, *ret, sp_int(g_fb.width));
    (void)sp_array_push(vm, *ret, sp_int(g_fb.height));
    (void)sp_array_push(vm, *ret, sp_int(g_fb.pitch));
    (void)sp_array_push(vm, *ret, sp_int(g_fb.bpp));
    (void)sp_array_push(vm, *ret, sp_int((int64_t)g_fb.addr));
    return SP_OK;
}

/* ---- the hardware-style mouse pointer: drawn straight onto the framebuffer, background saved under it ---- */
enum { CUR_MAX = 64, CUR_KEY = 0xFF00FF };
static struct {
    int w, h, hx, hy, x, y, shown, saved_ok;
    uint32_t img[CUR_MAX * CUR_MAX], under[CUR_MAX * CUR_MAX];
} g_cur;

static uint32_t *fb_px(int x, int y) { return (uint32_t *)(uintptr_t)(g_fb.addr + (uint64_t)y * g_fb.pitch) + x; }

static void cur_restore(void) {
    if (!g_cur.saved_ok) return;
    for (int j = 0; j < g_cur.h; j++) {
        int y = g_cur.y - g_cur.hy + j;
        if (y < 0 || y >= (int)g_fb.height) continue;
        for (int i = 0; i < g_cur.w; i++) {
            int x = g_cur.x - g_cur.hx + i;
            if (x >= 0 && x < (int)g_fb.width) *fb_px(x, y) = g_cur.under[j * CUR_MAX + i];
        }
    }
    g_cur.saved_ok = 0;
}
static void cur_draw(void) {
    if (!g_cur.shown || g_cur.w == 0 || !g_fb.present) return;
    for (int j = 0; j < g_cur.h; j++) {
        int y = g_cur.y - g_cur.hy + j;
        if (y < 0 || y >= (int)g_fb.height) continue;
        for (int i = 0; i < g_cur.w; i++) {
            int x = g_cur.x - g_cur.hx + i;
            if (x < 0 || x >= (int)g_fb.width) continue;
            uint32_t *p = fb_px(x, y);
            g_cur.under[j * CUR_MAX + i] = *p;
            uint32_t c = g_cur.img[j * CUR_MAX + i];
            if (c != CUR_KEY) *p = c;
        }
    }
    g_cur.saved_ok = 1;
}

/* cursor_image(canvas, hot_x, hot_y): pixels equal to 0xFF00FF are transparent; the pointer is shown */
static SpStatus h_cursor_image(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    int w, h;
    const uint32_t *px = gfx_canvas_pixels(argv[0], &w, &h);
    if (!px) return sp_throw(vm, "TypeError", "hw.cursor_image: expected a canvas");
    ARG_INT(1, hx);
    ARG_INT(2, hy);
    if (w > CUR_MAX || h > CUR_MAX) return sp_throw(vm, "ValueError", "hw.cursor_image: at most %dx%d", CUR_MAX, CUR_MAX);
    cur_restore();
    g_cur.w = w;
    g_cur.h = h;
    g_cur.hx = (int)hx;
    g_cur.hy = (int)hy;
    for (int j = 0; j < h; j++)
        for (int i = 0; i < w; i++) g_cur.img[j * CUR_MAX + i] = px[j * w + i];
    g_cur.shown = 1;
    cur_draw();
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_cursor_move(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, x);
    ARG_INT(1, y);
    cur_restore();
    g_cur.x = (int)x;
    g_cur.y = (int)y;
    cur_draw();
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_cursor_show(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    cur_restore();
    g_cur.shown = sp_truthy(argv[0]);
    cur_draw();
    *ret = sp_nil();
    return SP_OK;
}

/* present(canvas, x = 0, y = 0, rx = 0, ry = 0, rw = canvas width, rh = canvas height): copy the canvas
 * rectangle (rx, ry, rw, rh) to the screen at (x + rx, y + ry); the pointer is redrawn on top */
static SpStatus h_present(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    int w, h;
    const uint32_t *px = gfx_canvas_pixels(argv[0], &w, &h);
    if (!px) return sp_throw(vm, "TypeError", "hw.present: expected a canvas, got %s", sp_type_name(argv[0]));
    int64_t v[6] = {0, 0, 0, 0, w, h};
    for (int i = 1; i < argc && i < 7; i++)
        if (need_int(vm, argv[i], &v[i - 1]) != SP_OK) return SP_E_RUNTIME;
    int64_t ox = v[0], oy = v[1], rx = v[2], ry = v[3], rw = v[4], rh = v[5];
    if (!g_fb.present) return sp_throw(vm, "OSError", "hw.present: there is no framebuffer");
    if (rx < 0) { rw += rx; rx = 0; }
    if (ry < 0) { rh += ry; ry = 0; }
    if (rx + rw > w) rw = w - rx;
    if (ry + rh > h) rh = h - ry;
    int64_t n = 0;
    g_cur.saved_ok = 0; /* the pixels under the pointer are about to be overwritten */
    for (int64_t y = ry; y < ry + rh; y++) {
        int64_t sy = oy + y;
        if (sy < 0 || sy >= (int64_t)g_fb.height) continue;
        int64_t x0 = rx, x1 = rx + rw;
        if (ox + x0 < 0) x0 = -ox;
        if (ox + x1 > (int64_t)g_fb.width) x1 = (int64_t)g_fb.width - ox;
        if (x1 <= x0) continue;
        memcpy(fb_px((int)(ox + x0), (int)sy), px + y * w + x0, (size_t)(x1 - x0) * 4);
        n += x1 - x0;
    }
    cur_draw();
    *ret = sp_int(n);
    return SP_OK;
}

static SpStatus h_ticks_ms(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    (void)argv;
    *ret = sp_int((int64_t)uptime_ms());
    return SP_OK;
}
static SpStatus h_ticks_us(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    (void)argv;
    *ret = sp_int((int64_t)uptime_us());
    return SP_OK;
}
static SpStatus h_pause(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    (void)argv;
    __asm__ volatile("pause");
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_mem_info(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    (void)argv;
    SpStatus s = sp_new_array(vm, 2, ret);
    if (s != SP_OK) return s;
    (void)sp_array_push(vm, *ret, sp_int((int64_t)g_mem_total));
    (void)sp_array_push(vm, *ret, sp_int((int64_t)(g_mem_free_pages * 4096)));
    return SP_OK;
}
static SpStatus h_lock_stat(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    if (argv[0].type != SP_T_INT || argv[1].type != SP_T_INT) return sp_throw(vm, "TypeError", "hw.lock_stat: expected two ints");
    *ret = sp_int((int64_t)shared_lock_stat(argv[0].as.i, argv[1].as.i));
    return SP_OK;
}
static SpStatus h_serial(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    if (argv[0].type != SP_T_STRING) return sp_throw(vm, "TypeError", "hw.serial: expected a string");
    size_t n;
    const char *s = sp_string_data(argv[0], &n);
    serial_write(s, n);
    *ret = sp_nil();
    return SP_OK;
}
/* log_read(cursor) -> [text, new_cursor]: console output since `cursor` */
static SpStatus h_log_read(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, cur);
    char buf[4096];
    size_t c = (size_t)cur;
    size_t n = log_read(buf, sizeof buf, &c);
    SpValue s;
    SpStatus st = sp_new_string(vm, buf, n, &s);
    if (st != SP_OK) return st;
    st = sp_new_array(vm, 2, ret);
    if (st != SP_OK) return st;
    (void)sp_array_push(vm, *ret, s);
    (void)sp_array_push(vm, *ret, sp_int((int64_t)c));
    return SP_OK;
}
static SpStatus h_cmdline(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    (void)argv;
    return sp_new_string(vm, g_cmdline, strlen(g_cmdline), ret);
}
static SpStatus h_poweroff(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    (void)argv;
    (void)ret;
    power_off();
}
static SpStatus h_reboot(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    (void)argv;
    (void)ret;
    reboot();
}


/* ---- ring 3 support ---------------------------------------------------------------------------- */
extern char pml4[]; /* boot.S: the kernel's page tables (identity map of the first 4 GiB) */

/* ctx_new() -> address of a zeroed thread context (CTX_SIZE bytes, 64-byte aligned) */
static SpStatus h_ctx_new(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    (void)argv;
    (void)vm;
    /* 64-byte alignment by hand (XSAVE needs it); the raw malloc pointer is kept just below the context */
    char *raw = malloc(CTX_SIZE + 64 + 8);
    if (!raw) return sp_throw(vm, "MemoryError", "hw.ctx_new: out of memory");
    char *p = (char *)(((uintptr_t)raw + 8 + 63) & ~(uintptr_t)63);
    ((char **)p)[-1] = raw;
    memset(p, 0, CTX_SIZE);
    *ret = sp_int((int64_t)(uintptr_t)p);
    return SP_OK;
}
static SpStatus h_ctx_free(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, a);
    if (a) free(((char **)(uintptr_t)a)[-1]);
    *ret = sp_nil();
    return SP_OK;
}
/* enter(ctx) -> vector: run the thread in ring 3 until its next trap (256 = SYSCALL) */
static SpStatus h_enter(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, a);
    *ret = sp_int(enter_user((void *)(uintptr_t)a));
    return SP_OK;
}
static SpStatus h_kernel_cr3(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    (void)argv;
    *ret = sp_int((int64_t)(uintptr_t)pml4);
    return SP_OK;
}
/* iopb_set(cpu, first, count, allow): open (allow) or close the I/O ports first .. first+count-1 for ring 3 on that CPU */
static SpStatus h_iopb_set(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, cpu);
    ARG_INT(1, first);
    ARG_INT(2, count);
    ARG_INT(3, allow);
    if (cpu < 0 || cpu >= MAX_CPUS || first < 0 || count < 0 || first + count > 65536)
        return sp_throw(vm, "ValueError", "hw.iopb_set: bad range");
    uint8_t *map = cpu_iopb((int)cpu);
    for (int64_t port = first; port < first + count; port++) {
        if (allow) map[port >> 3] = (uint8_t)(map[port >> 3] & ~(1u << (port & 7)));
        else map[port >> 3] = (uint8_t)(map[port >> 3] | (1u << (port & 7)));
    }
    *ret = sp_nil();
    return SP_OK;
}
/* set_ioapic(address): the I/O APIC's registers (already mapped uncached); ioapic_rd(reg) / ioapic_wr(reg, value): its indirect registers */
static SpStatus h_set_ioapic(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, a);
    g_ioapic = (volatile uint32_t *)(uintptr_t)a;
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_ioapic_rd(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, reg);
    *ret = sp_int(g_ioapic ? ioapic_rd((uint32_t)reg) : 0);
    return SP_OK;
}
static SpStatus h_ioapic_wr(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, reg);
    ARG_INT(1, v);
    if (g_ioapic) ioapic_wr((uint32_t)reg, (uint32_t)v);
    *ret = sp_nil();
    return SP_OK;
}
/* irq_mask(gsi, masked): mask or unmask one I/O APIC input; irq_take(): the bit mask of inputs that interrupted since the last call */
static SpStatus h_irq_mask(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, gsi);
    ARG_INT(1, m);
    if (gsi >= 0 && gsi < 24) ioapic_set_mask((uint32_t)gsi, m != 0);
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_irq_take(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    (void)argv;
    *ret = sp_int((int64_t)__atomic_exchange_n(&g_irq_pending, 0, __ATOMIC_ACQ_REL));
    return SP_OK;
}
static SpStatus h_cpu_id(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    (void)argv;
    uint64_t id;
    __asm__ volatile("movq %%gs:%c1, %0" : "=r"(id) : "i"(PC_ID));
    *ret = sp_int((int64_t)id);
    return SP_OK;
}
static SpStatus h_invlpg(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, a);
    __asm__ volatile("invlpg (%0)" : : "r"((void *)(uintptr_t)a) : "memory");
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_idle(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    (void)argv;
    __asm__ volatile("sti; hlt; cli");
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_irq_count(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, v);
    *ret = sp_int((int64_t)g_irq_count[v & 255]);
    return SP_OK;
}
static SpStatus h_set_lapic(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    lapic_present = sp_truthy(argv[0]);
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_memset(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, a);
    ARG_INT(1, v);
    ARG_INT(2, n);
    guard_dest("hw.memset", (uint64_t)a, (uint64_t)n);
    memset((void *)(uintptr_t)a, (int)v, (size_t)n);
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_memcpy(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, d);
    ARG_INT(1, src);
    ARG_INT(2, n);
    guard_dest("hw.memcpy", (uint64_t)d, (uint64_t)n);
    memmove((void *)(uintptr_t)d, (const void *)(uintptr_t)src, (size_t)n);
    *ret = sp_nil();
    return SP_OK;
}
/* the physical address behind virtual address v in the page tables rooted at pml4 (identity-mapped RAM), or 0 when a level is missing */
static uint64_t walk_user(uint64_t root, uint64_t v, int need_write) {
    uint64_t t = root;
    for (int level = 3; level >= 0; level--) {
        uint64_t e = ((const uint64_t *)(uintptr_t)t)[(v >> (12 + 9 * level)) & 511u];
        if ((e & 1u) == 0) return 0;
        if (level == 0 && need_write && (e & 2u) == 0) return 0;   /* a read-only (or copy-on-write) page: the caller deals with it */
        t = e & 0x000FFFFFFFFFF000ull;
    }
    return t + (v & 4095u);
}
/* copy_user(src_pml4, src_va, dst_pml4, dst_va, n) -> bytes copied: copies between two address spaces page by page and stops at the first page
   that is not mapped in either (the caller maps it and calls again) */
int64_t hw_copy_user(uint64_t sp4, uint64_t sva, uint64_t dp4, uint64_t dva, int64_t n) {
    int64_t done = 0;
    while (done < n) {
        uint64_t a = walk_user(sp4, sva + (uint64_t)done, 0);
        uint64_t b = walk_user(dp4, dva + (uint64_t)done, 1);
        if (a == 0 || b == 0) break;
        uint64_t chunk = 4096u - (a & 4095u);
        uint64_t c2 = 4096u - (b & 4095u);
        if (c2 < chunk) chunk = c2;
        if (chunk > (uint64_t)(n - done)) chunk = (uint64_t)(n - done);
        guard_dest("copy_user", b, chunk);
        memmove((void *)(uintptr_t)b, (const void *)(uintptr_t)a, (size_t)chunk);
        done += (int64_t)chunk;
    }
    return done;
}
static SpStatus h_copy_user(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, sp4);
    ARG_INT(1, sva);
    ARG_INT(2, dp4);
    ARG_INT(3, dva);
    ARG_INT(4, n);
    *ret = sp_int(hw_copy_user((uint64_t)sp4, (uint64_t)sva, (uint64_t)dp4, (uint64_t)dva, n));
    return SP_OK;
}
/* map_user(pml4, va, n, flags) -> array: backs every page of [va, va + n) that has no page yet with a zeroed one (and makes the missing page tables), in one call;
   `flags` are the leaf flags without P. The array lists what was taken, so Sprint can free it with the address space: a page table as phys | 1, a page as phys, and -1 at the
   end when physical pages ran out. (Page faults of Linux programs were the slowest thing a loaded system did: the walk and the allocation were Sprint code, page by page.) */
static SpStatus h_map_user(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, root);
    ARG_INT(1, va);
    ARG_INT(2, n);
    ARG_INT(3, flags);
    SpStatus st = sp_new_array(vm, 8, ret);
    if (st != SP_OK) return st;
    int failed = 0;
    for (uint64_t a = (uint64_t)va & ~4095ull; a < (uint64_t)va + (uint64_t)n && !failed; a += 4096) {
        uint64_t t = (uint64_t)root;
        for (int level = 3; level >= 1; level--) {
            uint64_t *ep = &((uint64_t *)(uintptr_t)t)[(a >> (12 + 9 * level)) & 511u];
            if ((*ep & 1u) == 0) {
                uint64_t nt = upage_alloc();
                if (!nt) { failed = 1; break; }
                (void)sp_array_push(vm, *ret, sp_int((int64_t)(nt | 1u)));
                *ep = nt | 7u;
            }
            t = *ep & 0x000FFFFFFFFFF000ull;
        }
        if (failed) break;
        uint64_t *leaf = &((uint64_t *)(uintptr_t)t)[(a >> 12) & 511u];
        if (*leaf & 1u) continue;
        uint64_t pg = upage_alloc();
        if (!pg) { failed = 1; break; }
        (void)sp_array_push(vm, *ret, sp_int((int64_t)pg));
        *leaf = pg | (uint64_t)flags | 1u;
    }
    if (failed) (void)sp_array_push(vm, *ret, sp_int(-1));
    return SP_OK;
}
/* count_user(pml4) -> [frames, tables]: frames mapped (or PROT_NONE) in the user half that belong to the process (device pages not counted), and page-table pages */
static void count_walk(uint64_t t, int level, uint64_t *frames, uint64_t *tables) {
    for (int i = (level == 3 ? 1 : 0); i < 512; i++) {
        uint64_t e = ((const uint64_t *)(uintptr_t)t)[i];
        if (level == 0) {
            if ((e & 1u) || (e & (1ull << 11))) { if (!(e & (1ull << 9))) (*frames)++; }
        } else if (e & 1u) {
            (*tables)++;
            count_walk(e & 0x000FFFFFFFFFF000ull, level - 1, frames, tables);
        }
    }
}
static SpStatus h_count_user(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, root);
    uint64_t fr = 0, tb = 1;
    count_walk((uint64_t)root, 3, &fr, &tb);
    SpStatus st = sp_new_array(vm, 2, ret);
    if (st != SP_OK) return st;
    (void)sp_array_push(vm, *ret, sp_int((int64_t)fr));
    (void)sp_array_push(vm, *ret, sp_int((int64_t)tb));
    return SP_OK;
}
/* ---- entropy: the timing jitter of interrupts and system calls. Every event mixes the time stamp counter into a pool; an event counts as one bit only when the low byte
   of the gap since the last event is not the same as last time (a very rough, deliberately low estimate). entropy_read() hashes the pool into 32 bytes. ---- */
#include "../../sprintssl/c/sslcore.h"
static uint8_t ent_pool[64];
static uint64_t ent_last, ent_events, ent_bits;
static uint8_t ent_last_gap;
static volatile int ent_lock;
static void ent_add(uint64_t v) {
    uint32_t lo, hi;
    __asm__ volatile("rdtsc" : "=a"(lo), "=d"(hi));
    uint64_t t = ((uint64_t)hi << 32) | lo;
    while (__atomic_exchange_n(&ent_lock, 1, __ATOMIC_ACQUIRE)) __builtin_ia32_pause();
    uint8_t gap = (uint8_t)(t - ent_last);
    if (ent_events > 0 && gap != ent_last_gap && ent_bits < 4096) ent_bits++;
    ent_last_gap = gap;
    ent_last = t;
    uint64_t x = t ^ (v * 0x9E3779B97F4A7C15ull);
    unsigned at = (unsigned)(ent_events * 5) & 63u;
    for (int i = 0; i < 8; i++) ent_pool[(at + (unsigned)i) & 63u] ^= (uint8_t)(x >> (8 * i)) + (uint8_t)ent_events;
    ent_events++;
    __atomic_store_n(&ent_lock, 0, __ATOMIC_RELEASE);
}
static SpStatus h_entropy_add(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, v);
    (void)vm;
    ent_add((uint64_t)v);
    *ret = sp_nil();
    return SP_OK;
}
/* entropy_read() -> [bits credited so far, w0, w1, w2, w3]: 32 bytes of hash of the pool (the pool keeps its state) */
static SpStatus h_entropy_read(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    (void)argv;
    ent_add(0x5EED);
    uint8_t out[32];
    while (__atomic_exchange_n(&ent_lock, 1, __ATOMIC_ACQUIRE)) __builtin_ia32_pause();
    ssl_sha256_ctx c;
    ssl_sha256_init(&c);
    ssl_sha256_update(&c, ent_pool, sizeof ent_pool);
    ssl_sha256_update(&c, (const uint8_t *)&ent_events, sizeof ent_events);
    ssl_sha256_final(&c, out);
    uint64_t bits = ent_bits;
    ent_pool[(unsigned)ent_events & 63u] ^= out[0];               /* what was handed out is not left in the pool as it was */
    __atomic_store_n(&ent_lock, 0, __ATOMIC_RELEASE);
    SpStatus st = sp_new_array(vm, 5, ret);
    if (st != SP_OK) return st;
    (void)sp_array_push(vm, *ret, sp_int((int64_t)bits));
    for (int i = 0; i < 4; i++) {
        uint64_t w;
        memcpy(&w, out + 8 * i, 8);
        (void)sp_array_push(vm, *ret, sp_int((int64_t)w));
    }
    return SP_OK;
}
/* any_cow(pml4, va, n) -> true when a page of the range is a mapped copy-on-write page (software bit 10, not writable) */
static SpStatus h_any_cow(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, root);
    ARG_INT(1, va);
    ARG_INT(2, n);
    int any = 0;
    for (uint64_t a = (uint64_t)va & ~4095ull; a < (uint64_t)va + (uint64_t)n && !any; a += 4096) {
        uint64_t t = (uint64_t)root;
        int ok = 1;
        for (int level = 3; level >= 1 && ok; level--) {
            uint64_t e = ((const uint64_t *)(uintptr_t)t)[(a >> (12 + 9 * level)) & 511u];
            if ((e & 1u) == 0) ok = 0;
            else t = e & 0x000FFFFFFFFFF000ull;
        }
        if (!ok) continue;
        uint64_t e = ((const uint64_t *)(uintptr_t)t)[(a >> 12) & 511u];
        if ((e & 1u) && (e & (1ull << 10)) && !(e & 2u)) any = 1;
    }
    *ret = sp_bool(any);
    return SP_OK;
}
/* sysmsg(ctx) -> "nr<TAB>a0<TAB>...<TAB>a5": the system call of the Linux program saved in that context, as the text its server reads (one native call instead of seven number
   conversions and concatenations in the interpreter) */
static SpStatus h_sysmsg(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, ctx);
    const uint64_t *c = (const uint64_t *)(uintptr_t)ctx;
    static const int offs[7] = {0, 40, 32, 24, 72, 56, 64};   /* rax rdi rsi rdx r10 r8 r9 */
    char b[160];
    size_t n = 0;
    for (int i = 0; i < 7; i++) {
        uint64_t v = c[offs[i] / 8];
        char t[24];
        int k = 0;
        if (v == 0) t[k++] = '0';
        while (v) { t[k++] = (char)('0' + v % 10); v /= 10; }
        while (k) b[n++] = t[--k];
        if (i < 6) b[n++] = '\t';
    }
    return sp_new_string(vm, b, n, ret);
}
/* str_at(addr, len) -> string with the bytes at addr (raw; not validated as UTF-8 by the caller's text) */
static SpStatus h_str_at(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, a);
    ARG_INT(1, n);
    return sp_new_string(vm, (const char *)(uintptr_t)a, (size_t)n, ret);
}
/* poke_str(addr, s): copy the bytes of s to addr */
static SpStatus h_poke_str(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, a);
    if (argv[1].type != SP_T_STRING) return sp_throw(vm, "TypeError", "hw.poke_str: expected a string");
    size_t n;
    const char *s = sp_string_data(argv[1], &n);
    memcpy((void *)(uintptr_t)a, s, n);
    *ret = sp_int((int64_t)n);
    return SP_OK;
}
static SpStatus h_user_mem(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    (void)argv;
    SpStatus st = sp_new_array(vm, (size_t)g_nuser_mem, ret);
    if (st != SP_OK) return st;
    for (int i = 0; i < g_nuser_mem; i++) {
        SpValue r;
        st = sp_new_array(vm, 2, &r);
        if (st != SP_OK) return st;
        (void)sp_array_push(vm, r, sp_int((int64_t)g_user_mem[i].start));
        (void)sp_array_push(vm, r, sp_int((int64_t)g_user_mem[i].len));
        (void)sp_array_push(vm, *ret, r);
    }
    return SP_OK;
}

extern const unsigned char initrd_userland_start[];
extern const unsigned char initrd_userland_end[];
/* initrd() -> [address, length] of the embedded user program image */
static SpStatus h_initrd(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    (void)argv;
    SpStatus st = sp_new_array(vm, 2, ret);
    if (st != SP_OK) return st;
    (void)sp_array_push(vm, *ret, sp_int((int64_t)(uintptr_t)initrd_userland_start));
    (void)sp_array_push(vm, *ret, sp_int((int64_t)(initrd_userland_end - initrd_userland_start)));
    return SP_OK;
}

static SpStatus h_rdmsr(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, m);
    uint32_t lo, hi;
    __asm__ volatile("rdmsr" : "=a"(lo), "=d"(hi) : "c"((uint32_t)m));
    *ret = sp_int((int64_t)(((uint64_t)hi << 32) | lo));
    return SP_OK;
}
static SpStatus h_wrmsr(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, m);
    ARG_INT(1, v);
    __asm__ volatile("wrmsr" : : "c"((uint32_t)m), "a"((uint32_t)(uint64_t)v), "d"((uint32_t)((uint64_t)v >> 32)));
    *ret = sp_nil();
    return SP_OK;
}

extern uint64_t g_rsdp;
static SpStatus h_rsdp(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    (void)argv;
    *ret = sp_int((int64_t)g_rsdp);
    return SP_OK;
}
/* set_hooks(pick, trap): the Sprint functions every CPU's scheduler loop calls (see smp.c) */
static SpStatus h_set_hooks(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    SpRef *a, *b;
    SpStatus st = sp_ref(vm, argv[0], &a);
    if (st != SP_OK) return st;
    st = sp_ref(vm, argv[1], &b);
    if (st != SP_OK) return st;
    smp_set_hooks(vm, a, b);
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_ap_go(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    (void)argv;
    smp_go();
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_set_timer(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, n);
    smp_set_timer((uint32_t)n);
    *ret = sp_nil();
    return SP_OK;
}
static SpStatus h_ap_start(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    ARG_INT(0, apic);
    ARG_INT(1, idx);
    *ret = sp_bool(smp_start_ap((uint32_t)apic, (int)idx));
    return SP_OK;
}
static SpStatus h_kick(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm;
    (void)argc;
    (void)argv;
    smp_kick();
    *ret = sp_nil();
    return SP_OK;
}

static const SpNativeDesc hw_fns[] = {
    {"rsdp", 0, 0, 0, 0, h_rsdp}, {"set_hooks", 2, 2, 0, 0, h_set_hooks}, {"set_timer", 1, 1, 0, 0, h_set_timer},
    {"ap_start", 2, 2, 0, 0, h_ap_start}, {"ap_go", 0, 0, 0, 0, h_ap_go}, {"kick", 0, 0, 0, 0, h_kick},
    {"rdmsr", 1, 1, 0, 0, h_rdmsr}, {"wrmsr", 2, 2, 0, 0, h_wrmsr},
    {"initrd", 0, 0, 0, SP_NATIVE_ALLOCATES, h_initrd},
    {"inb", 1, 1, 0, 0, h_inb}, {"inw", 1, 1, 0, 0, h_inw}, {"inl", 1, 1, 0, 0, h_inl},
    {"outb", 2, 2, 0, 0, h_outb}, {"outw", 2, 2, 0, 0, h_outw}, {"outl", 2, 2, 0, 0, h_outl},
    {"peek8", 1, 1, 0, 0, h_peek8}, {"peek16", 1, 1, 0, 0, h_peek16}, {"peek32", 1, 1, 0, 0, h_peek32},
    {"peek64", 1, 1, 0, 0, h_peek64}, {"poke8", 2, 2, 0, 0, h_poke8}, {"poke16", 2, 2, 0, 0, h_poke16},
    {"poke32", 2, 2, 0, 0, h_poke32}, {"poke64", 2, 2, 0, 0, h_poke64},
    {"fb_info", 0, 0, 0, SP_NATIVE_ALLOCATES, h_fb_info}, {"present", 1, 7, 0, 0, h_present}, {"cursor_image", 3, 3, 0, 0, h_cursor_image},
    {"cursor_move", 2, 2, 0, 0, h_cursor_move}, {"cursor_show", 1, 1, 0, 0, h_cursor_show},
    {"ticks_ms", 0, 0, 0, 0, h_ticks_ms}, {"ticks_us", 0, 0, 0, 0, h_ticks_us}, {"pause", 0, 0, 0, 0, h_pause},
    {"mem_info", 0, 0, 0, SP_NATIVE_ALLOCATES, h_mem_info}, {"lock_stat", 2, 2, 0, 0, h_lock_stat}, {"serial", 1, 1, 0, 0, h_serial},
    {"log_read", 1, 1, 0, SP_NATIVE_ALLOCATES, h_log_read}, {"cmdline", 0, 0, 0, SP_NATIVE_ALLOCATES, h_cmdline},
    {"ctx_new", 0, 0, 0, 0, h_ctx_new}, {"ctx_free", 1, 1, 0, 0, h_ctx_free}, {"enter", 1, 1, 0, 0, h_enter},
    {"kernel_cr3", 0, 0, 0, 0, h_kernel_cr3}, {"iopb_set", 4, 4, 0, 0, h_iopb_set}, {"set_ioapic", 1, 1, 0, 0, h_set_ioapic}, {"ioapic_rd", 1, 1, 0, 0, h_ioapic_rd}, {"ioapic_wr", 2, 2, 0, 0, h_ioapic_wr}, {"irq_mask", 2, 2, 0, 0, h_irq_mask}, {"irq_take", 0, 0, 0, 0, h_irq_take}, {"cpu_id", 0, 0, 0, 0, h_cpu_id}, {"invlpg", 1, 1, 0, 0, h_invlpg},
    {"idle", 0, 0, 0, 0, h_idle}, {"irq_count", 1, 1, 0, 0, h_irq_count}, {"set_lapic", 1, 1, 0, 0, h_set_lapic},
    {"copy_user", 5, 5, 0, 0, h_copy_user}, {"map_user", 4, 4, 0, SP_NATIVE_ALLOCATES, h_map_user}, {"any_cow", 3, 3, 0, 0, h_any_cow}, {"count_user", 1, 1, 0, SP_NATIVE_ALLOCATES, h_count_user}, {"entropy_add", 1, 1, 0, 0, h_entropy_add}, {"entropy_read", 0, 0, 0, SP_NATIVE_ALLOCATES, h_entropy_read}, {"sysmsg", 1, 1, 0, SP_NATIVE_ALLOCATES, h_sysmsg}, {"memset", 3, 3, 0, 0, h_memset}, {"memcpy", 3, 3, 0, 0, h_memcpy}, {"str_at", 2, 2, 0, SP_NATIVE_ALLOCATES, h_str_at},
    {"poke_str", 2, 2, 0, 0, h_poke_str}, {"user_mem", 0, 0, 0, SP_NATIVE_ALLOCATES, h_user_mem},
    {"poweroff", 0, 0, 0, 0, h_poweroff}, {"reboot", 0, 0, 0, 0, h_reboot},
};

int hw_register(SpVM *vm) {
    SpStatus st = sp_register_module(vm, "hw", hw_fns, sizeof hw_fns / sizeof hw_fns[0]);
    return (int)st;
}
