// p2tool: the Mac-side patch steps of run.tool, as one small C tool (no Python needed; macOS 12+, Intel and
// Apple Silicon). Built by src/p2tool/build.sh into artifacts/tools/p2tool. See PORT_LOG.md.
//
//   p2tool dt <stock_17_dt.bin> <j172_18_dt.bin> <out.bin>
//       Device tree for the iPadOS 18 port from a board's stock iPadOS 17.7.11 tree (raw payload, not IM4P):
//       adds the 12 iPadOS 18 properties and the missing /osenvironments nodes, copied from the iPad 7 (J172)
//       18.7.12 tree. Port of the former src/devicetree/dt_patch.py (same output, byte for byte).
//   p2tool addweak <in> <out> <dylib path>
//       Copy a thin arm64 Mach-O, adding LC_LOAD_WEAK_DYLIB <dylib path> in the header padding.
//   p2tool patch <file> <offset> <expected hex> <new hex>
//       Overwrite bytes at offset in place, only if they are the expected ones.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void die(const char *fmt, const char *a) { fprintf(stderr, "p2tool: "); fprintf(stderr, fmt, a); fputc('\n', stderr); exit(1); }

static uint8_t *slurp(const char *p, size_t *n) {
	FILE *f = fopen(p, "rb"); if (!f) die("cannot open %s", p);
	fseek(f, 0, SEEK_END); long l = ftell(f); fseek(f, 0, SEEK_SET);
	uint8_t *b = malloc(l + 1);
	if (fread(b, 1, l, f) != (size_t)l) die("cannot read %s", p);
	fclose(f); *n = l; return b;
}
static void spit(const char *p, const uint8_t *b, size_t n) {
	FILE *f = fopen(p, "wb"); if (!f || fwrite(b, 1, n, f) != n || fclose(f)) die("cannot write %s", p);
}
static uint32_t rd32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static void wr32(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = v >> (8 * i); }

// MARK: device tree. node = u32 nprops, u32 nchildren, props, children; prop = char name[32], u32 len
// (bit 31 = placeholder flag), value padded to 4.

#define PLACEHOLDER 0x80000000u
typedef struct { char name[33]; uint8_t *val; uint32_t len, flags; } prop;
typedef struct node { prop *p; int np, capp; struct node **c; int nc, capc; } node;

static void addprop(node *n, int at, prop pr) {
	if (n->np == n->capp) { n->capp = n->capp ? n->capp * 2 : 8; n->p = realloc(n->p, n->capp * sizeof(prop)); }
	memmove(n->p + at + 1, n->p + at, (n->np - at) * sizeof(prop));
	n->p[at] = pr; n->np++;
}
static void addchild(node *n, node *c) {
	if (n->nc == n->capc) { n->capc = n->capc ? n->capc * 2 : 8; n->c = realloc(n->c, n->capc * sizeof(node *)); }
	n->c[n->nc++] = c;
}
static node *parse(const uint8_t *b, size_t sz, size_t *off) {
	if (*off + 8 > sz) die("%s", "device tree truncated");
	node *n = calloc(1, sizeof(node));
	uint32_t np = rd32(b + *off), nc = rd32(b + *off + 4); *off += 8;
	for (uint32_t i = 0; i < np; i++) {
		if (*off + 36 > sz) die("%s", "device tree truncated");
		prop pr = {0};
		memcpy(pr.name, b + *off, 32); pr.name[32] = 0;
		uint32_t l = rd32(b + *off + 32); pr.flags = l & PLACEHOLDER; pr.len = l & ~PLACEHOLDER; *off += 36;
		if (*off + pr.len > sz) die("%s", "device tree truncated");
		pr.val = malloc(pr.len + 1); memcpy(pr.val, b + *off, pr.len);
		*off += (pr.len + 3) & ~3u;
		addprop(n, n->np, pr);
	}
	for (uint32_t i = 0; i < nc; i++) addchild(n, parse(b, sz, off));
	return n;
}
static void ser(node *n, uint8_t **o, size_t *len, size_t *cap) {
	size_t need = 8; for (int i = 0; i < n->np; i++) need += 36 + ((n->p[i].len + 3) & ~3u);
	if (*len + need > *cap) { *cap = (*len + need) * 2; *o = realloc(*o, *cap); }
	uint8_t *q = *o + *len;
	wr32(q, n->np); wr32(q + 4, n->nc); q += 8;
	for (int i = 0; i < n->np; i++) {
		prop *p = &n->p[i];
		if (strlen(p->name) >= 32) die("property name too long: %s", p->name);
		memset(q, 0, 32); memcpy(q, p->name, strlen(p->name)); wr32(q + 32, p->len | p->flags); q += 36;
		uint32_t pl = (p->len + 3) & ~3u;
		memcpy(q, p->val, p->len); memset(q + p->len, 0, pl - p->len); q += pl;
	}
	*len += need;
	for (int i = 0; i < n->nc; i++) ser(n->c[i], o, len, cap);
}
static prop *get(node *n, const char *name) {
	for (int i = 0; i < n->np; i++) if (!strcmp(n->p[i].name, name)) return &n->p[i];
	return NULL;
}
static int pidx(node *n, const char *name) {
	for (int i = 0; i < n->np; i++) if (!strcmp(n->p[i].name, name)) return i;
	return -1;
}
// node name: the "name" property up to the first trailing NULs, "?" if none (as dtree.py)
static void nname(node *n, char *out, size_t cap) {
	prop *p = get(n, "name");
	if (!p) { snprintf(out, cap, "?"); return; }
	size_t l = p->len; while (l && p->val[l - 1] == 0) l--;
	if (l >= cap) l = cap - 1;
	memcpy(out, p->val, l); out[l] = 0;
}
static uint32_t phandle(node *n) { prop *p = get(n, "AAPL,phandle"); return p && p->len == 4 ? rd32(p->val) : 0; }

// preorder walk with paths ("/" root; siblings sharing a name get @1, @2, ...), as dtree.py's walk()
typedef int (*visit)(const char *path, node *n, void *ctx);   // nonzero stops the walk
static int walk(node *n, const char *me, visit v, void *ctx) {
	if (v(*me ? me : "/", n, ctx)) return 1;
	char (*names)[256] = malloc(n->nc ? n->nc * 256 : 1);
	for (int i = 0; i < n->nc; i++) nname(n->c[i], names[i], 256);
	int stop = 0;
	for (int i = 0; i < n->nc && !stop; i++) {
		int total = 0, idx = 0;
		for (int j = 0; j < n->nc; j++) if (!strcmp(names[j], names[i])) { total++; if (j <= i) idx++; }
		char path[4096];
		if (total > 1) snprintf(path, sizeof path, "%s/%s@%d", me, names[i], idx);
		else snprintf(path, sizeof path, "%s/%s", me, names[i]);
		stop = walk(n->c[i], path, v, ctx);
	}
	free(names);
	return stop;
}
struct findctx { const char *want; node *got; uint32_t ph; char path[4096]; };
static int v_find(const char *path, node *n, void *c) {
	struct findctx *f = c; if (!strcmp(path, f->want)) { f->got = n; return 1; } return 0;
}
static node *find(node *root, const char *path) {
	struct findctx f = { .want = path }; walk(root, "", v_find, &f); return f.got;
}
static int v_byph(const char *path, node *n, void *c) {
	struct findctx *f = c;
	if (get(n, "AAPL,phandle") && phandle(n) == f->ph) { snprintf(f->path, sizeof f->path, "%s", path); f->got = n; return 1; }
	return 0;
}
static int v_maxph(const char *path, node *n, void *c) {
	(void)path; uint32_t *m = c; if (get(n, "AAPL,phandle") && phandle(n) > *m) *m = phandle(n); return 0;
}
static uint32_t nextph;
static int v_renum(const char *path, node *n, void *c) {
	(void)path; (void)c;
	prop *p = get(n, "AAPL,phandle");
	if (p) { p->val = malloc(4); p->len = 4; p->flags = 0; wr32(p->val, nextph++); }
	return 0;
}
static node *deepcopy(node *s) {
	node *n = calloc(1, sizeof(node));
	for (int i = 0; i < s->np; i++) {
		prop pr = s->p[i]; pr.val = malloc(pr.len + 1); memcpy(pr.val, s->p[i].val, pr.len);
		addprop(n, n->np, pr);
	}
	for (int i = 0; i < s->nc; i++) addchild(n, deepcopy(s->c[i]));
	return n;
}
static int count(node *n) { int k = 1; for (int i = 0; i < n->nc; i++) k += count(n->c[i]); return k; }
static void merge(node *dst, node *src, const char *path) {
	for (int i = 0; i < src->nc; i++) {
		char cn[256]; nname(src->c[i], cn, sizeof cn);
		node *match = NULL;
		for (int j = 0; j < dst->nc && !match; j++) { char dn[256]; nname(dst->c[j], dn, sizeof dn); if (!strcmp(dn, cn)) match = dst->c[j]; }
		char sub[4096]; snprintf(sub, sizeof sub, "%s/%s", path, cn);
		if (!match) {
			node *cc = deepcopy(src->c[i]);
			walk(cc, "", v_renum, NULL);
			addchild(dst, cc);
			printf("+ node %s (%d nodes)\n", sub, count(cc));
		} else merge(match, src->c[i], sub);
	}
}

static const char *PROPS[][2] = {
	// 18 kernel reads these (absent from the 17 kernelcache) or 18 userland does
	{"/chosen", "repair-environment"},
	{"/chosen", "darwinos-security-environment"},
	{"/chosen", "unrestricted-subsystem-root"},
	{"/chosen", "sidp-rom-manifest-hash"},
	{"/chosen", "repair-history"},
	{"/defaults", "serial-device"},           // a phandle: translated (see below)
	{"/product", "has-virtualization"},
	{"/product", "exclaves-enabled"},
	{"/product", "has-exclaves"},
	{"/product/audio", "supports-spatial-facetime"},
	{"/product/audio", "supports-auto-mic-mode"},
	{"/product/audio", "supports-advanced-vp-chatflavor"},
};

static int cmd_dt(char **a) {
	size_t s1, s2, off;
	uint8_t *b1 = slurp(a[0], &s1), *b2 = slurp(a[1], &s2);
	off = 0; node *t17 = parse(b1, s1, &off);
	off = 0; node *t18 = parse(b2, s2, &off);
	uint32_t maxph = 0; walk(t17, "", v_maxph, &maxph); nextph = maxph + 1;

	for (size_t k = 0; k < sizeof PROPS / sizeof *PROPS; k++) {
		const char *path = PROPS[k][0], *name = PROPS[k][1];
		node *n = find(t17, path), *r = find(t18, path);
		if (!n || !r) die("node missing: %s", path);
		int ri = pidx(r, name);
		if (ri < 0) die("property missing in the 18 tree: %s", name);
		if (get(n, name)) die("property already in the 17 tree: %s", name);
		prop np = r->p[ri]; np.val = malloc(np.len + 1); memcpy(np.val, r->p[ri].val, np.len);
		if (!strcmp(path, "/defaults") && !strcmp(name, "serial-device")) {
			// J172's phandle -> the same node (by path) in the 17 tree -> that node's phandle
			// (copying it raw pointed J121 at uart0/debug-console instead of uart0; XNU 18 stalled)
			struct findctx f = { .ph = rd32(np.val) };
			walk(t18, "", v_byph, &f);
			if (!f.got) die("%s", "serial-device phandle not found in the 18 tree");
			node *t = find(t17, f.path);
			if (!t || !get(t, "AAPL,phandle")) die("serial-device target missing in the 17 tree: %s", f.path);
			memcpy(np.val, get(t, "AAPL,phandle")->val, 4);
			printf("  %s:%s: J172 phandle %u = %s -> phandle %u\n", path, name, f.ph, f.path, rd32(np.val));
		}
		// keep J172's neighbour order where the neighbour exists in the 17 tree too
		int at = n->np;
		for (int j = ri - 1; j >= 0; j--) { int x = pidx(n, r->p[j].name); if (x >= 0) { at = x + 1; break; } }
		addprop(n, at, np);
		printf("+ %s:%s (%u bytes)\n", path, name, np.len);
	}
	node *d = find(t17, "/osenvironments"), *s = find(t18, "/osenvironments");
	if (!d || !s) die("%s", "/osenvironments missing");
	merge(d, s, "/osenvironments");

	uint8_t *o = NULL; size_t len = 0, cap = 0;
	ser(t17, &o, &len, &cap);
	spit(a[2], o, len);
	printf("wrote %s: %zu bytes (17: %zu); phandles now up to %#x\n", a[2], len, s1, nextph - 1);
	return 0;
}

// MARK: addweak

static int cmd_addweak(char **a) {
	size_t n; uint8_t *d = slurp(a[0], &n);
	const char *dylib = a[2];
	if (n < 32 || rd32(d) != 0xfeedfacf) die("%s is not a thin 64-bit Mach-O", a[0]);
	if (memmem(d, n, dylib, strlen(dylib))) die("%s already loads it", a[0]);
	uint32_t ncmds = rd32(d + 16), sizeofcmds = rd32(d + 20);
	size_t end = 32 + sizeofcmds, off = 32, first = n;
	for (uint32_t i = 0; i < ncmds; i++) {
		uint32_t cmd = rd32(d + off), sz = rd32(d + off + 4);
		if (cmd == 0x19) {   // LC_SEGMENT_64: lowest file offset of any non-empty section
			uint32_t nsect = rd32(d + off + 64);
			for (uint32_t k = 0; k < nsect; k++) {
				size_t s = off + 72 + k * 80;
				uint64_t ssize = rd32(d + s + 40) | (uint64_t)rd32(d + s + 44) << 32;
				uint32_t soff = rd32(d + s + 48);
				if (soff && ssize && soff < first) first = soff;
			}
		}
		off += sz;
	}
	size_t nl = strlen(dylib) + 1, lsz = (24 + nl + 7) & ~(size_t)7;
	if (first < end + lsz) die("%s", "no room for the load command");
	for (size_t i = end; i < end + lsz; i++) if (d[i]) die("%s", "header padding is not empty");
	uint8_t *lc = d + end;
	wr32(lc, 0x80000018); wr32(lc + 4, lsz); wr32(lc + 8, 24); wr32(lc + 12, 2); wr32(lc + 16, 0x10000); wr32(lc + 20, 0x10000);
	memcpy(lc + 24, dylib, nl);   // rest of lsz is already zero
	wr32(d + 16, ncmds + 1); wr32(d + 20, sizeofcmds + lsz);
	spit(a[1], d, n);
	return 0;
}

// MARK: patch

static size_t unhex(const char *h, uint8_t *out, size_t cap) {
	size_t l = strlen(h);
	if (l % 2 || l / 2 > cap) die("bad hex: %s", h);
	for (size_t i = 0; i < l / 2; i++) { unsigned v; if (sscanf(h + 2 * i, "%2x", &v) != 1) die("bad hex: %s", h); out[i] = v; }
	return l / 2;
}
static int cmd_patch(char **a) {
	size_t n; uint8_t *d = slurp(a[0], &n);
	char *e; unsigned long long o = strtoull(a[1], &e, 0); if (*e) die("bad offset: %s", a[1]);
	uint8_t want[64], put[64];
	size_t wl = unhex(a[2], want, sizeof want), pl = unhex(a[3], put, sizeof put);
	if (wl != pl || o + wl > n) die("%s", "bad patch");
	if (memcmp(d + o, want, wl)) die("unexpected bytes at %s (different build?)", a[1]);
	memcpy(d + o, put, pl);
	spit(a[0], d, n);
	return 0;
}

int main(int argc, char **argv) {
	if (argc == 5 && !strcmp(argv[1], "dt")) return cmd_dt(argv + 2);
	if (argc == 5 && !strcmp(argv[1], "addweak")) return cmd_addweak(argv + 2);
	if (argc == 6 && !strcmp(argv[1], "patch")) return cmd_patch(argv + 2);
	fprintf(stderr, "usage: p2tool dt <17.bin> <j172_18.bin> <out>\n"
	                "       p2tool addweak <in> <out> <dylib path>\n"
	                "       p2tool patch <file> <offset> <expected hex> <new hex>\n");
	return 1;
}
