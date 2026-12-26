// Plays a file into the UART pin and saves what the VGA pins show.
//   Vtop input.bin output.ppm [switches [switches after the text]]
// switches: 0-15, bit 0 = switch 1, 1 = ON
#include "Vtop.h"
#include "verilated.h"
#include <cstdio>
#include <vector>
#include <cstdlib>
int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    if (argc < 3) return 2;
    FILE *f = fopen(argv[1], "rb"); if (!f) { puts("cannot open input"); return 2; }
    std::vector<int> tx; for (int c; (c = fgetc(f)) != EOF;) tx.push_back(c);
    fclose(f);
    auto *d = new Vtop; static unsigned char img[480][640][3];
    const int sw = argc > 3 && argv[3][0] != '+' ? atoi(argv[3]) : 0, sw2 = argc > 4 && argv[4][0] != '+' ? atoi(argv[4]) : sw;
    const double bit = 12000000.0 / (const int[]){115200, 9600, 460800, 921600}[sw & 3]; double t = 0; size_t n = 0; int b = -1, phs = 1, pvs = 1, frames = 0;
    long hx = 0, ly = 0, hbad = 0, last = 0;
    d->uart_rx = 1; d->sw_n = 15 & ~sw;
    for (long k = 0; frames < 6; k++) {
        if (k > 100000) {                                   // after the power-up reset
            if (b < 0 && n < tx.size()) b = 0;
            if (b >= 0) {
                d->uart_rx = b == 0 ? 0 : b == 9 ? 1 : tx[n] >> (b - 1) & 1;
                if ((t += 1) >= bit) { t -= bit; if (++b == 10) { b = -1; n++; } }
            }
        }
        for (int half = 0; half < 2; half++) {              // a pixel on each clock edge
            d->clk12 = !half; d->eval(); hx++;
            if (phs && !d->vga_hs) { if (k > 100000 && k - last != 400) hbad++; last = k; hx = 0; ly++; }
            if (pvs && !d->vga_vs) { ly = -1; if (n == tx.size()) { frames++; d->sw_n = 15 & ~sw2; } }
            phs = d->vga_hs; pvs = d->vga_vs;
            long x = hx - 144, y = ly - 34;
            if (x >= 0 && x < 640 && y >= 0 && y < 480) { img[y][x][0] = d->vga_r * 17; img[y][x][1] = d->vga_g * 17; img[y][x][2] = d->vga_b * 17; }
            else if (k > 100000 && (d->vga_r | d->vga_g | d->vga_b)) hbad++;
        }
    }
    if (hbad) printf("%ld timing errors\n", hbad);
    f = fopen(argv[2], "wb"); fprintf(f, "P6\n640 480\n255\n"); fwrite(img, 1, sizeof img, f); fclose(f);
}
