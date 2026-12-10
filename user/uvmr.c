/* Module `vmr`: the memory map of a Linux program as linuxd records it (for /proc/self/maps, mremap, fork, mmap placement).
 * Each program has one set of regions: sorted by address, never overlapping. A handle (an int) names the set.
 * Written in C because linuxd rebuilt 6 lists per mmap in Sprint (90-130 us); here an insert or a cut is a binary search and a memmove. */
#define SP_EMBED_INTERNAL 1
#include "sp.h"
#include "sprint.h"
#include "udev.h"
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct { int64_t a, b; int32_t prot, name; } Reg;
typedef struct { Reg *r; size_t n, cap; int used; } Set;

static Set *sets;
static size_t nsets;

/* names (paths, "[stack]", ...) are kept once, whatever number of regions carry them */
static char **names;
static size_t nnames, capnames;
static int32_t *nhash;   /* open addressing over `names`: index + 1, 0 = empty */
static size_t nhcap;

static uint64_t hstr(const char *s, size_t n) {
    uint64_t h = 1469598103934665603ull;
    for (size_t i = 0; i < n; i++) h = (h ^ (unsigned char)s[i]) * 1099511628211ull;
    return h;
}

static int name_rehash(void) {
    size_t cap = nhcap ? nhcap * 2 : 256;
    int32_t *t = calloc(cap, sizeof *t);
    if (!t) return -1;
    for (size_t i = 0; i < nnames; i++) {
        size_t j = hstr(names[i], strlen(names[i])) & (cap - 1);
        while (t[j]) j = (j + 1) & (cap - 1);
        t[j] = (int32_t)(i + 1);
    }
    free(nhash);
    nhash = t;
    nhcap = cap;
    return 0;
}

static int32_t name_id(const char *s, size_t n) {
    if (!nhash && name_rehash() != 0) return -1;
    size_t j = hstr(s, n) & (nhcap - 1);
    while (nhash[j]) {
        const char *e = names[nhash[j] - 1];
        if (strlen(e) == n && memcmp(e, s, n) == 0) return nhash[j] - 1;
        j = (j + 1) & (nhcap - 1);
    }
    if (nnames * 2 >= nhcap) {
        if (name_rehash() != 0) return -1;
        return name_id(s, n);
    }
    if (nnames == capnames) {
        size_t nc = capnames ? capnames * 2 : 64;
        char **nn = realloc(names, nc * sizeof *nn);
        if (!nn) return -1;
        names = nn;
        capnames = nc;
    }
    char *c = malloc(n + 1);
    if (!c) return -1;
    memcpy(c, s, n);
    c[n] = 0;
    names[nnames] = c;
    nhash[j] = (int32_t)(nnames + 1);
    return (int32_t)nnames++;
}

static SpStatus need_i(SpVM *vm, SpValue v, int64_t *out) {
    if (v.type != SP_T_INT) return sp_throw(vm, "TypeError", "vmr: expected an int, got %s", sp_type_name(v));
    *out = v.as.i;
    return SP_OK;
}

static Set *get_set(SpVM *vm, SpValue v) {
    int64_t h = 0;
    if (need_i(vm, v, &h) != SP_OK) return NULL;
    if (h < 1 || (size_t)h > nsets || !sets[h - 1].used) { (void)sp_throw(vm, "ValueError", "vmr: no such set"); return NULL; }
    return &sets[h - 1];
}

static int reserve(Set *s, size_t extra) {
    if (s->n + extra <= s->cap) return 0;
    size_t nc = s->cap ? s->cap * 2 : 32;
    while (nc < s->n + extra) nc *= 2;
    Reg *nr = realloc(s->r, nc * sizeof *nr);
    if (!nr) return -1;
    s->r = nr;
    s->cap = nc;
    return 0;
}

/* first index whose end is above `a` (the first region that can overlap [a, ...)) */
static size_t first_above(const Set *s, int64_t a) {
    size_t lo = 0, hi = s->n;
    while (lo < hi) {
        size_t m = (lo + hi) / 2;
        if (s->r[m].b <= a) lo = m + 1; else hi = m;
    }
    return lo;
}

/* cut [a, b) out of the set; when `prot` >= 0 the part inside is kept with that protection instead of dropped */
static int cut(Set *s, int64_t a, int64_t b, int prot) {
    size_t i = first_above(s, a);
    size_t j = i;
    while (j < s->n && s->r[j].a < b) j++;
    if (i == j) return 0;
    size_t cnt = j - i;
    Reg *piece = malloc((cnt + 2) * sizeof *piece);
    if (!piece) return -1;
    size_t np = 0;
    Reg first = s->r[i], last = s->r[j - 1];
    if (first.a < a) { piece[np] = first; piece[np].b = a; np++; }
    if (prot >= 0) {
        for (size_t k = i; k < j; k++) {
            Reg m = s->r[k];
            if (m.a < a) m.a = a;
            if (m.b > b) m.b = b;
            m.prot = prot;
            piece[np++] = m;
        }
    }
    if (last.b > b) { piece[np] = last; piece[np].a = b; np++; }
    if (np > cnt && reserve(s, np - cnt) != 0) { free(piece); return -1; }
    memmove(&s->r[i + np], &s->r[j], (s->n - j) * sizeof(Reg));
    memcpy(&s->r[i], piece, np * sizeof(Reg));
    s->n = s->n - cnt + np;
    free(piece);
    return 0;
}

static SpStatus v_new(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)vm; (void)argc; (void)argv;
    size_t i;
    for (i = 0; i < nsets; i++) if (!sets[i].used) break;
    if (i == nsets) {
        Set *ns = realloc(sets, (nsets + 16) * sizeof *ns);
        if (!ns) return sp_throw(vm, "MemoryError", "vmr: out of memory");
        sets = ns;
        memset(&sets[nsets], 0, 16 * sizeof *ns);
        nsets += 16;
    }
    sets[i].used = 1;
    sets[i].n = 0;
    *ret = sp_int((int64_t)i + 1);
    return SP_OK;
}

static SpStatus v_drop(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    Set *s = get_set(vm, argv[0]);
    if (!s) return SP_E_RUNTIME;
    free(s->r);
    memset(s, 0, sizeof *s);
    *ret = sp_nil();
    return SP_OK;
}

static SpStatus v_clear(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    Set *s = get_set(vm, argv[0]);
    if (!s) return SP_E_RUNTIME;
    s->n = 0;
    *ret = sp_nil();
    return SP_OK;
}

static SpStatus v_clone(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    Set *s = get_set(vm, argv[0]);
    if (!s) return SP_E_RUNTIME;
    int64_t src = argv[0].as.i;
    SpValue h;
    if (v_new(vm, argc, argv, &h) != SP_OK) return SP_E_RUNTIME;
    Set *d = &sets[h.as.i - 1];
    s = &sets[src - 1];                 /* v_new may have moved the table */
    if (s->n && reserve(d, s->n) != 0) return sp_throw(vm, "MemoryError", "vmr: out of memory");
    if (s->n) memcpy(d->r, s->r, s->n * sizeof(Reg));
    d->n = s->n;
    *ret = h;
    return SP_OK;
}

/* add(h, a, b, prot, name): [a, b) now belongs to one region (what was there is cut away) */
static SpStatus v_add(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    Set *s = get_set(vm, argv[0]);
    int64_t a = 0, b = 0, prot = 0;
    if (!s || need_i(vm, argv[1], &a) != SP_OK || need_i(vm, argv[2], &b) != SP_OK || need_i(vm, argv[3], &prot) != SP_OK) return SP_E_RUNTIME;
    if (argv[4].type != SP_T_STRING) return sp_throw(vm, "TypeError", "vmr.add: the name must be a string");
    size_t nl;
    const char *nm = sp_string_data(argv[4], &nl);
    int32_t id = name_id(nm, nl);
    if (id < 0) return sp_throw(vm, "MemoryError", "vmr: out of memory");
    if (cut(s, a, b, -1) != 0 || reserve(s, 1) != 0) return sp_throw(vm, "MemoryError", "vmr: out of memory");
    size_t i = first_above(s, a);
    memmove(&s->r[i + 1], &s->r[i], (s->n - i) * sizeof(Reg));
    s->r[i] = (Reg){a, b, (int32_t)prot, id};
    s->n++;
    *ret = sp_nil();
    return SP_OK;
}

static SpStatus v_remove(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    Set *s = get_set(vm, argv[0]);
    int64_t a = 0, b = 0;
    if (!s || need_i(vm, argv[1], &a) != SP_OK || need_i(vm, argv[2], &b) != SP_OK) return SP_E_RUNTIME;
    if (cut(s, a, b, -1) != 0) return sp_throw(vm, "MemoryError", "vmr: out of memory");
    *ret = sp_nil();
    return SP_OK;
}

static SpStatus v_protect(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    Set *s = get_set(vm, argv[0]);
    int64_t a = 0, b = 0, prot = 0;
    if (!s || need_i(vm, argv[1], &a) != SP_OK || need_i(vm, argv[2], &b) != SP_OK || need_i(vm, argv[3], &prot) != SP_OK) return SP_E_RUNTIME;
    if (cut(s, a, b, (int)prot) != 0) return sp_throw(vm, "MemoryError", "vmr: out of memory");
    *ret = sp_nil();
    return SP_OK;
}

static SpStatus reg_value(SpVM *vm, const Reg *r, SpValue *out) {
    SpValue arr, nm;
    if (sp_new_array(vm, 4, &arr) != SP_OK) return SP_E_RUNTIME;
    if (sp_new_string(vm, names[r->name], strlen(names[r->name]), &nm) != SP_OK) return SP_E_RUNTIME;
    if (sp_array_push(vm, arr, sp_int(r->a)) != SP_OK || sp_array_push(vm, arr, sp_int(r->b)) != SP_OK ||
        sp_array_push(vm, arr, sp_int(r->prot)) != SP_OK || sp_array_push(vm, arr, nm) != SP_OK) return SP_E_RUNTIME;
    *out = arr;
    return SP_OK;
}

/* find(h, addr) -> [a, b, prot, name] or nil */
static SpStatus v_find(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    Set *s = get_set(vm, argv[0]);
    int64_t addr = 0;
    if (!s || need_i(vm, argv[1], &addr) != SP_OK) return SP_E_RUNTIME;
    size_t i = first_above(s, addr);
    if (i < s->n && s->r[i].a <= addr) return reg_value(vm, &s->r[i], ret);
    *ret = sp_nil();
    return SP_OK;
}

/* free(h, a, b): is [a, b) unmapped? */
static SpStatus v_free(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    Set *s = get_set(vm, argv[0]);
    int64_t a = 0, b = 0;
    if (!s || need_i(vm, argv[1], &a) != SP_OK || need_i(vm, argv[2], &b) != SP_OK) return SP_E_RUNTIME;
    size_t i = first_above(s, a);
    *ret = sp_bool(!(i < s->n && s->r[i].a < b));
    return SP_OK;
}

/* top(h, base, limit): the highest end of a region that starts below `limit`, but not below `base` */
static SpStatus v_top(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    Set *s = get_set(vm, argv[0]);
    int64_t base = 0, limit = 0;
    if (!s || need_i(vm, argv[1], &base) != SP_OK || need_i(vm, argv[2], &limit) != SP_OK) return SP_E_RUNTIME;
    int64_t top = base;
    for (size_t i = 0; i < s->n && s->r[i].a < limit; i++)
        if (s->r[i].b > top) top = s->r[i].b;
    *ret = sp_int(top);
    return SP_OK;
}

/* check(h) -> [regions with an unknown name, longest name, regions out of order or empty] (a diagnostic) */
static SpStatus v_check(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    Set *s = get_set(vm, argv[0]);
    if (!s) return SP_E_RUNTIME;
    int64_t bad = 0, longest = 0, order = 0;
    for (size_t i = 0; i < s->n; i++) {
        const Reg *r = &s->r[i];
        if (r->name < 0 || (size_t)r->name >= nnames) { bad++; continue; }
        size_t l = strlen(names[r->name]);
        if ((int64_t)l > longest) longest = (int64_t)l;
        if (r->b <= r->a || (i && s->r[i - 1].b > r->a)) order++;
    }
    SpValue arr;
    if (sp_new_array(vm, 3, &arr) != SP_OK) return SP_E_RUNTIME;
    if (sp_array_push(vm, arr, sp_int(bad)) != SP_OK || sp_array_push(vm, arr, sp_int(longest)) != SP_OK || sp_array_push(vm, arr, sp_int(order)) != SP_OK) return SP_E_RUNTIME;
    *ret = arr;
    return SP_OK;
}

/* count(h) -> how many regions the set holds */
static SpStatus v_count(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    Set *s = get_set(vm, argv[0]);
    if (!s) return SP_E_RUNTIME;
    *ret = sp_int((int64_t)s->n);
    return SP_OK;
}

/* list(h) -> [[a, b, prot, name], ...] in address order */
static SpStatus v_list(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    Set *s = get_set(vm, argv[0]);
    if (!s) return SP_E_RUNTIME;
    SpValue out;
    if (sp_new_array(vm, s->n, &out) != SP_OK) return SP_E_RUNTIME;
    for (size_t i = 0; i < s->n; i++) {
        SpValue e;
        if (reg_value(vm, &s->r[i], &e) != SP_OK || sp_array_push(vm, out, e) != SP_OK) return SP_E_RUNTIME;
    }
    *ret = out;
    return SP_OK;
}

static const SpNativeDesc vmr_fns[] = {
    {"new", 0, 0, 0, 0, v_new}, {"drop", 1, 1, 0, 0, v_drop}, {"clear", 1, 1, 0, 0, v_clear},
    {"clone", 1, 1, 0, SP_NATIVE_ALLOCATES, v_clone}, {"add", 5, 5, 0, 0, v_add}, {"remove", 3, 3, 0, 0, v_remove},
    {"protect", 4, 4, 0, 0, v_protect}, {"find", 2, 2, 0, SP_NATIVE_ALLOCATES, v_find}, {"free", 3, 3, 0, 0, v_free},
    {"top", 3, 3, 0, 0, v_top}, {"list", 1, 1, 0, SP_NATIVE_ALLOCATES, v_list}, {"count", 1, 1, 0, 0, v_count}, {"check", 1, 1, 0, SP_NATIVE_ALLOCATES, v_check},
};

int uvmr_register(SpVM *vm) {
    return (int)sp_register_module(vm, "vmr", vmr_fns, sizeof vmr_fns / sizeof vmr_fns[0]);
}
