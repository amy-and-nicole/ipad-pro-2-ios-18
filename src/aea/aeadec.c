// aeadec: decrypt a symmetric-key (profile 1) AEA1 file, e.g. the iPadOS 18 IPSW root/SystemOS .dmg.aea.
// Usage: aeadec <in.aea> <out> <64 hex chars: 32-byte key>
// Replaces `ipsw fw aea` (the pinned ipsw needs macOS 26+) and /usr/bin/aea (macOS 13+). Uses only CommonCrypto
// and libcompression, so it runs on macOS 12 and newer, Intel and Apple Silicon. Every MAC (root header, each
// cluster header, each segment, the padding) and every segment checksum is verified; any mismatch is fatal.
// Format as implemented in blacktop/ipsw pkg/aea (HKDF-SHA256, AES-256-CTR, HMAC-SHA256). See PORT_LOG.md.
#include <CommonCrypto/CommonCrypto.h>
#include <compression.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

static void die(const char *m) { fprintf(stderr, "aeadec: %s\n", m); exit(1); }

static uint32_t le32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static uint64_t le64(const uint8_t *p) { return le32(p) | (uint64_t)le32(p + 4) << 32; }
static void put64(uint8_t *p, uint64_t v) { for (int i = 0; i < 8; i++) p[i] = v >> (8 * i); }
static void put32(uint8_t *p, uint32_t v) { for (int i = 0; i < 4; i++) p[i] = v >> (8 * i); }

static FILE *in;
static void rd(void *b, size_t n) { if (n && fread(b, 1, n, in) != n) die("short read"); }

// HKDF-SHA256 (RFC 5869); an empty salt is 32 zero bytes
static void hkdf_extract(const uint8_t *salt, size_t sl, const uint8_t *ikm, size_t il, uint8_t prk[32]) {
	uint8_t z[32] = {0};
	if (!sl) { salt = z; sl = 32; }
	CCHmac(kCCHmacAlgSHA256, salt, sl, ikm, il, prk);
}
static void hkdf_expand(const uint8_t prk[32], const uint8_t *info, size_t inl, uint8_t *out, size_t L) {
	uint8_t t[32]; size_t tl = 0, done = 0;
	for (uint8_t c = 1; done < L; c++) {
		CCHmacContext h;
		CCHmacInit(&h, kCCHmacAlgSHA256, prk, 32);
		CCHmacUpdate(&h, t, tl);
		CCHmacUpdate(&h, info, inl);
		CCHmacUpdate(&h, &c, 1);
		CCHmacFinal(&h, t); tl = 32;
		size_t n = L - done < 32 ? L - done : 32;
		memcpy(out + done, t, n); done += n;
	}
}
static void hkdf(const uint8_t *ikm, size_t il, const uint8_t *salt, size_t sl, const uint8_t *info, size_t inl, uint8_t *out, size_t L) {
	uint8_t prk[32];
	hkdf_extract(salt, sl, ikm, il, prk);
	hkdf_expand(prk, info, inl, out, L);
}
static size_t info_idx(uint8_t *buf, const char *s, uint32_t i) {   // s || LE32(i)
	size_t n = strlen(s); memcpy(buf, s, n); put32(buf + n, i); return n + 4;
}

typedef struct { uint8_t mac[32], key[32], iv[16]; } hkey;   // 80 bytes, AEA "headerKey"

static void ctr(const hkey *k, uint8_t *d, size_t n) {
	CCCryptorRef c; size_t moved;
	if (CCCryptorCreateWithMode(kCCEncrypt, kCCModeCTR, kCCAlgorithmAES, ccNoPadding, k->iv, k->key, 32,
	                            NULL, 0, 0, kCCModeOptionCTR_BE, &c) != kCCSuccess) die("AES init");
	if (CCCryptorUpdate(c, d, n, d, n, &moved) != kCCSuccess || moved != n) die("AES");
	CCCryptorRelease(c);
}

// HMAC-SHA256(key, a || b || LE64(len(a)))   (the AEA "salted" MAC: a = salt, b = data)
static int mac_ok(const uint8_t key[32], const uint8_t *a, size_t al, const uint8_t *b, size_t bl,
                  const uint8_t *c, size_t cl, uint64_t lenfield, const uint8_t want[32]) {
	uint8_t got[32], L[8]; CCHmacContext h;
	put64(L, lenfield);
	CCHmacInit(&h, kCCHmacAlgSHA256, key, 32);
	CCHmacUpdate(&h, a, al); CCHmacUpdate(&h, b, bl); CCHmacUpdate(&h, c, cl); CCHmacUpdate(&h, L, 8);
	CCHmacFinal(&h, got);
	uint8_t d = 0; for (int i = 0; i < 32; i++) d |= got[i] ^ want[i];
	return d == 0;
}

static uint64_t murmur64(const uint8_t *p, size_t n) {
	const uint64_t m = 0xc6a4a7935bd1e995ULL; const int r = 47;
	uint64_t h = 0xE2236FDC26A5F6D2ULL ^ (n * m);
	size_t i = 0;
	for (; i + 8 <= n; i += 8) { uint64_t k = le64(p + i); k *= m; k ^= k >> r; k *= m; h ^= k; h *= m; }
	size_t t = n - i;
	if (t) { for (size_t j = 0; j < t; j++) h ^= (uint64_t)p[i + j] << (8 * j); h *= m; }
	h ^= h >> r; h *= m; h ^= h >> r;
	return h;
}

int main(int argc, char **argv) {
	if (argc != 4 || strlen(argv[3]) != 64) die("usage: aeadec <in.aea> <out> <key as 64 hex chars>");
	uint8_t sym[32];
	for (int i = 0; i < 32; i++) { unsigned v; if (sscanf(argv[3] + 2 * i, "%2x", &v) != 1) die("bad key"); sym[i] = v; }
	if (!(in = fopen(argv[1], "rb"))) die("cannot open input");
	struct stat st; fstat(fileno(in), &st);
	uint64_t insize = st.st_size;

	uint8_t hdr[12]; rd(hdr, 12);
	if (memcmp(hdr, "AEA1", 4)) die("not AEA1");
	uint32_t pss = le32(hdr + 4), adl = le32(hdr + 8);
	if ((pss & 0xffffff) != 1) die("not a symmetric-key (profile 1) AEA file");
	uint8_t *auth = malloc(adl ? adl : 1); rd(auth, adl);
	uint8_t salt[32]; rd(salt, 32);
	uint8_t erh[112]; rd(erh, 112);   // hmac[32] data[48] cluster_hmac[32]

	uint8_t info[32], mainkey[32];
	size_t il = info_idx(info, "AEA_AMK", pss);
	hkdf(sym, 32, salt, 32, info, il, mainkey, 32);
	hkey rk; hkdf(mainkey, 32, NULL, 0, (const uint8_t *)"AEA_RHEK", 8, (uint8_t *)&rk, 80);
	if (!mac_ok(rk.mac, erh + 80, 32, auth, adl, erh + 32, 48, 32 + (uint64_t)adl, erh))
		die("root header MAC mismatch (wrong key or damaged file)");
	uint8_t root[48]; memcpy(root, erh + 32, 48); ctr(&rk, root, 48);
	uint64_t fsize = le64(root), esize = le64(root + 8);
	uint32_t segsz = le32(root + 16), spc = le32(root + 20);
	uint8_t comp = root[24], cks = root[25];
	if (esize != insize) die("encrypted size in header != file size (truncated download?)");
	if (!segsz || segsz > (256u << 20) || !spc || spc > 262144) die("bad root header");
	size_t ckl = cks == 0 ? 0 : cks == 1 ? 8 : cks == 2 ? 32 : (die("bad checksum type"), 0);
	size_t entsz = ckl + 8, hsz = entsz * spc, macsz = 32 + 32 * (size_t)spc;
	compression_algorithm alg = 0; int zskip = 0;
	switch (comp) {
	case '-': break;
	case 'e': alg = COMPRESSION_LZFSE; break;
	case 'b': alg = COMPRESSION_LZBITMAP; break;
	case 'x': alg = COMPRESSION_LZMA; break;
	case 'z': alg = COMPRESSION_ZLIB; zskip = 2; break;   // libcompression wants raw deflate: skip the 2-byte zlib header
	case '4': alg = COMPRESSION_LZ4; break;
	default: die("unknown compression");
	}
	fprintf(stderr, "aeadec: %llu -> %llu bytes, segment %u, %u per cluster, compression '%c', checksum %u\n",
	        (unsigned long long)insize, (unsigned long long)fsize, segsz, spc, comp, cks);

	FILE *out = fopen(argv[2], "wb");
	if (!out) die("cannot open output");
	uint8_t *ch = malloc(hsz + macsz), *seg = malloc(segsz), *plain = malloc(segsz);
	uint8_t *scratch = alg ? malloc(compression_decode_scratch_buffer_size(alg)) : NULL;
	uint8_t want[32]; memcpy(want, erh + 80, 32);
	uint64_t outoff = 0;
	for (uint32_t ci = 0; outoff < fsize; ci++) {
		rd(ch, hsz + macsz);
		uint8_t ck[32]; il = info_idx(info, "AEA_CK", ci);
		hkdf(mainkey, 32, NULL, 0, info, il, ck, 32);
		hkey cm; hkdf(ck, 32, NULL, 0, (const uint8_t *)"AEA_CHEK", 8, (uint8_t *)&cm, 80);
		if (!mac_ok(cm.mac, ch + hsz, macsz, ch, hsz, NULL, 0, macsz, want)) die("cluster header MAC mismatch");
		memcpy(want, ch + hsz, 32);                         // next cluster's expected MAC
		ctr(&cm, ch, hsz);
		uint8_t prk[32]; hkdf_extract(NULL, 0, ck, 32, prk);
		for (uint32_t j = 0; j < spc; j++) {
			const uint8_t *e = ch + entsz * j;
			uint32_t dsz = le32(e), csz = le32(e + 4);
			uint64_t exp = fsize - outoff < segsz ? fsize - outoff : segsz;
			if (dsz != exp) die("segment size mismatch");
			if (!exp) { if (csz) die("nonempty segment past end"); continue; }
			if (!csz || csz > segsz) die("bad segment size");
			rd(seg, csz);
			hkey sk; il = info_idx(info, "AEA_SK", j);
			hkdf_expand(prk, info, il, (uint8_t *)&sk, 80);
			if (!mac_ok(sk.mac, NULL, 0, seg, csz, NULL, 0, 0, ch + hsz + 32 + 32 * (size_t)j)) die("segment MAC mismatch");
			ctr(&sk, seg, csz);
			const uint8_t *p = seg;
			if (csz != dsz) {
				if (!alg || csz <= (uint32_t)zskip) die("compressed segment without a usable compression type");
				size_t n = compression_decode_buffer(plain, dsz, seg + zskip, csz - zskip, scratch, alg);
				if (n != dsz) die("segment decompression failed");
				p = plain;
			}
			if (cks == 2) { uint8_t h[32]; CC_SHA256(p, dsz, h); if (memcmp(h, e + 8, 32)) die("segment SHA-256 mismatch"); }
			else if (cks == 1) { if (murmur64(p, dsz) != le64(e + 8)) die("segment checksum mismatch"); }
			if (fwrite(p, 1, dsz, out) != dsz) die("write failed (disk full?)");
			outoff += dsz;
		}
	}
	// the rest of the file is padding, MACed with the AEA_PAK key against the last cluster's next-MAC
	off_t pos = ftello(in);
	uint64_t padn = insize - pos;
	hkey pk; hkdf(mainkey, 32, NULL, 0, (const uint8_t *)"AEA_PAK", 7, (uint8_t *)&pk, 80);
	uint8_t got[32]; CCHmacContext h; CCHmacInit(&h, kCCHmacAlgSHA256, pk.mac, 32);
	for (uint64_t left = padn; left; ) { size_t n = left < segsz ? left : segsz; rd(seg, n); CCHmacUpdate(&h, seg, n); left -= n; }
	CCHmacFinal(&h, got);
	if (memcmp(got, want, 32)) die("padding MAC mismatch");
	if (fclose(out)) die("write failed (disk full?)");
	fprintf(stderr, "aeadec: ok\n");
	return 0;
}
