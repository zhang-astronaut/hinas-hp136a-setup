/*
 * rastertourf - CUPS raster filter producing Apple URF (UNIRAST) for HP Laser MFP 136a
 * via ipp-usb. Input: CUPS raster v2/v3, 8-bit grayscale (SGRAY). Output: image/urf.
 *
 * URF format: file header "UNIRAST\0" + u32be page_count (12 bytes)
 * page header (32 bytes): bpp=8, colorspace=0(W), duplex=0, quality=0,
 *   2x u32 reserved, u32be width, u32be height, u32be dpi, 8 reserved bytes
 * page data per line: u8 repeat (extra copies), then runs until width pixels:
 *   code < 128: next pixel repeated code+1 times
 *   code == 128: end of row (rest blank)   [not emitted by this encoder]
 *   code > 128: 257-code literal pixels
 */

#include <cups/cups.h>
#include <cups/raster.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct {
  uint32_t w, h, dpi;
  unsigned char *data;
  size_t len, cap;
} Page;

static void buf_append(Page *p, const void *d, size_t n) {
  if (p->len + n > p->cap) {
    size_t nc = p->cap ? p->cap * 2 : 65536;
    while (nc < p->len + n) nc *= 2;
    unsigned char *np = realloc(p->data, nc);
    if (!np) {
      fprintf(stderr, "rastertourf: out of memory\n");
      exit(1);
    }
    p->data = np;
    p->cap = nc;
  }
  memcpy(p->data + p->len, d, n);
  p->len += n;
}

static void flush_literals(Page *pg, const unsigned char *lit, uint32_t lc) {
  if (lc == 0) return;
  if (lc == 1) {
    unsigned char c = 0; /* repeat single pixel 1 time */
    buf_append(pg, &c, 1);
    buf_append(pg, lit, 1);
  } else {
    unsigned char code = (unsigned char)(257 - lc); /* 129..255 => 128..2 literals */
    buf_append(pg, &code, 1);
    buf_append(pg, lit, lc);
  }
}

static void encode_row(Page *pg, const unsigned char *row, uint32_t w) {
  uint32_t i = 0;
  unsigned char lit[128];
  uint32_t lc = 0;
  unsigned char repeat = 0; /* this line appears once */
  buf_append(pg, &repeat, 1);

  while (i < w) {
    unsigned char v = row[i];
    uint32_t run = 1;
    while (i + run < w && row[i + run] == v && run < 128) run++;
    if (run >= 2) {
      flush_literals(pg, lit, lc);
      lc = 0;
      unsigned char code = (unsigned char)(run - 1); /* 1..128 copies of next pixel */
      buf_append(pg, &code, 1);
      buf_append(pg, &v, 1);
      i += run;
    } else {
      lit[lc++] = v;
      i++;
      if (lc == 128) {
        flush_literals(pg, lit, lc);
        lc = 0;
      }
    }
  }
  flush_literals(pg, lit, lc);
}

static void put_u32be(unsigned char *p, uint32_t v) {
  p[0] = (unsigned char)(v >> 24);
  p[1] = (unsigned char)(v >> 16);
  p[2] = (unsigned char)(v >> 8);
  p[3] = (unsigned char)v;
}

int main(int argc, char *argv[]) {
  if (argc < 6) {
    fprintf(stderr, "Usage: %s job-id user title copies options [file]\n", argv[0]);
    return 1;
  }

  FILE *in = (argc > 6) ? fopen(argv[6], "rb") : stdin;
  if (!in) {
    perror("rastertourf: fopen");
    return 1;
  }

  cups_raster_t *ras = cupsRasterOpen(fileno(in), CUPS_RASTER_READ);
  if (!ras) {
    fprintf(stderr, "rastertourf: unable to open CUPS raster stream\n");
    return 1;
  }

  cups_page_header2_t hdr;
  Page *pages = NULL;
  int npages = 0, pcap = 0;
  unsigned char *row = NULL;
  size_t rowcap = 0;
  int failed = 0;

  while (cupsRasterReadHeader2(ras, &hdr)) {
    if (hdr.cupsBitsPerPixel != 8 ||
        (hdr.cupsColorSpace != CUPS_CSPACE_SW)) {
      fprintf(stderr, "rastertourf: unsupported raster (bpp=%u colorspace=%u); need 8-bit CUPS_CSPACE_SW(18)\n",
              (unsigned)hdr.cupsBitsPerPixel, (unsigned)hdr.cupsColorSpace);
      failed = 1;
      break;
    }
    uint32_t w = hdr.cupsWidth, h = hdr.cupsHeight;
    uint32_t dpi = hdr.HWResolution[0] ? hdr.HWResolution[0] : hdr.HWResolution[1];
    if (w < 1 || h < 1 || w > 20000 || h > 20000) {
      fprintf(stderr, "rastertourf: bad page size %ux%u\n", w, h);
      failed = 1;
      break;
    }
    size_t bpl = hdr.cupsBytesPerLine;
    if (bpl < w) bpl = w;
    if (bpl > rowcap) {
      unsigned char *nr = realloc(row, bpl);
      if (!nr) {
        fprintf(stderr, "rastertourf: out of memory\n");
        failed = 1;
        break;
      }
      row = nr;
      rowcap = bpl;
    }
    if (npages == pcap) {
      int nc = pcap ? pcap * 2 : 4;
      Page *np = realloc(pages, (size_t)nc * sizeof(Page));
      if (!np) {
        fprintf(stderr, "rastertourf: out of memory\n");
        failed = 1;
        break;
      }
      pages = np;
      pcap = nc;
    }
    Page *pg = &pages[npages];
    memset(pg, 0, sizeof(*pg));
    pg->w = w;
    pg->h = h;
    pg->dpi = dpi;

    for (uint32_t y = 0; y < h; y++) {
      memset(row, 255, bpl);
      if (!cupsRasterReadPixels(ras, row, hdr.cupsBytesPerLine)) {
        fprintf(stderr, "rastertourf: short pixel data (page %d row %u)\n", npages + 1, y);
        failed = 1;
        break;
      }
      encode_row(pg, row, w);
    }
    if (failed) break;
    npages++;
  }
  cupsRasterClose(ras);
  if (in != stdin) fclose(in);

  if (failed || npages == 0) {
    if (npages == 0 && !failed) fprintf(stderr, "rastertourf: no pages in raster stream\n");
    return 1;
  }

  unsigned char fh[12];
  memcpy(fh, "UNIRAST\0", 8);
  put_u32be(fh + 8, (uint32_t)npages);
  fwrite(fh, 1, 12, stdout);

  for (int i = 0; i < npages; i++) {
    Page *pg = &pages[i];
    unsigned char ph[32];
    memset(ph, 0, sizeof(ph));
    ph[0] = 8; /* bpp */
    ph[1] = 0; /* colorspace W (8-bit grayscale) */
    ph[2] = 0; /* duplex */
    ph[3] = 0; /* quality */
    put_u32be(ph + 12, pg->w);
    put_u32be(ph + 16, pg->h);
    put_u32be(ph + 20, pg->dpi);
    fwrite(ph, 1, sizeof(ph), stdout);
    fwrite(pg->data, 1, pg->len, stdout);
    free(pg->data);
  }
  free(pages);
  free(row);
  fflush(stdout);
  return 0;
}
