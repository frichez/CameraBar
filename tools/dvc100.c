/*
 * dvc100 - user-space capture driver for the Pinnacle Dazzle DVC100
 * (USB 2304:021a, Empia EM2820 bridge + Philips SAA7113 video decoder)
 * for macOS, using libusb. Register sequences follow the Linux em28xx and
 * saa7115 drivers.
 *
 * Output: raw interlaced frames, YUYV 4:2:2, 720x576 (PAL) or 720x480 (NTSC),
 * written to stdout. Example:
 *   ./dvc100 | ffplay -f rawvideo -pixel_format yuyv422 -video_size 720x576 -framerate 25 -
 */
#include <errno.h>
#include <getopt.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <libusb.h>

#define VID 0x2304
#define PID 0x021a
#define EP_VIDEO 0x82
#define IFACE_VIDEO 0
#define SAA7113_ADDR 0x4a /* 8-bit I2C address */

/* em28xx registers */
#define R05_I2C_STATUS 0x05
#define R06_I2C_CLK 0x06
#define R0A_CHIPID 0x0a
#define R0C_USBSUSP 0x0c
#define R0F_XCLK 0x0f
#define R10_VINMODE 0x10
#define R11_VINCTRL 0x11
#define R12_VINENABLE 0x12
#define R14_GAMMA 0x14
#define R1B_OFLOW 0x1b
#define R1C_HSTART 0x1c
#define R1D_VSTART 0x1d
#define R1E_CWIDTH 0x1e
#define R1F_CHEIGHT 0x1f
#define R20_YGAIN 0x20
#define R26_COMPR 0x26
#define R27_OUTFMT 0x27
#define R28_XMIN 0x28
#define R30_HSCALELOW 0x30
#define R32_VSCALELOW 0x32

#define NUM_XFERS 16
#define PKTS_PER_XFER 64

static libusb_context *ctx;
static libusb_device_handle *h;
static volatile sig_atomic_t stop_req;
static int verbose;

static int width = 720, height = 576; /* frame size; field = height/2 lines */
static int pkt_size;

/* ---------- em28xx register and I2C access ---------- */

static int reg_read(uint8_t reg)
{
    uint8_t v;
    int r = libusb_control_transfer(h, 0xC0, 0x00, 0, reg, &v, 1, 1000);
    return r == 1 ? v : -1;
}

static int reg_write(uint8_t reg, uint8_t val)
{
    int r = libusb_control_transfer(h, 0x40, 0x00, 0, reg, &val, 1, 1000);
    return r == 1 ? 0 : -1;
}

static int reg_write_n(uint8_t reg, const uint8_t *buf, int len)
{
    int r = libusb_control_transfer(h, 0x40, 0x00, 0, reg, (uint8_t *)buf, len, 1000);
    return r == len ? 0 : -1;
}

static int reg_write_bits(uint8_t reg, uint8_t val, uint8_t mask)
{
    int old = reg_read(reg);
    if (old < 0)
        return -1;
    return reg_write(reg, (uint8_t)((old & ~mask) | (val & mask)));
}

static int i2c_wait(void)
{
    for (int i = 0; i < 40; i++) {
        int s = reg_read(R05_I2C_STATUS);
        if (s == 0)
            return 0;
        if (s == 0x10)
            return -ENXIO; /* no ACK */
        if (s < 0)
            return -EIO;
        usleep(1000);
    }
    return -ETIMEDOUT;
}

static int i2c_send(uint8_t addr, const uint8_t *buf, int len, int stop)
{
    int r = libusb_control_transfer(h, 0x40, stop ? 2 : 3, 0, addr, (uint8_t *)buf, len, 1000);
    if (r != len)
        return -EIO;
    return i2c_wait();
}

static int i2c_recv(uint8_t addr, uint8_t *buf, int len)
{
    int r = libusb_control_transfer(h, 0xC0, 2, 0, addr, buf, len, 1000);
    if (r != len)
        return -EIO;
    int s = reg_read(R05_I2C_STATUS);
    return s == 0x10 ? -ENXIO : 0;
}

static int saa_write(uint8_t reg, uint8_t val)
{
    uint8_t b[2] = { reg, val };
    return i2c_send(SAA7113_ADDR, b, 2, 1);
}

static int saa_read(uint8_t reg)
{
    uint8_t v;
    if (i2c_send(SAA7113_ADDR, &reg, 1, 0) < 0)
        return -1;
    if (i2c_recv(SAA7113_ADDR, &v, 1) < 0)
        return -1;
    return v;
}

/* ---------- SAA7113 setup (saa7115.c: saa7113_init + 50 Hz std) ---------- */

static const uint8_t saa7113_init[] = {
    0x01, 0x08, /* increment delay */
    0x02, 0xc0, /* input control 1: amp+AA filter, mode set later */
    0x03, 0x30, /* input control 2 */
    0x04, 0x00, 0x05, 0x00,
    0x06, 0x89, /* H sync start */
    0x07, 0x0d, /* H sync stop */
    0x08, 0x88, /* sync control: auto field detection (50/60 Hz) */
    0x09, 0x01, /* luma control */
    0x0a, 0x80, /* brightness */
    0x0b, 0x47, /* contrast */
    0x0c, 0x40, /* saturation */
    0x0d, 0x00, /* hue */
    0x0e, 0x01, /* chroma control: PAL BGHI / NTSC M */
    0x0f, 0x2a, /* chroma gain */
    0x10, 0x08, /* format/delay: ITU-R 656 output */
    0x11, 0x0c, /* output control: enable YUV + H/V outputs */
    0x12, 0x07, 0x13, 0x00, 0x14, 0x00,
    0x15, 0x00, 0x16, 0x00, 0x17, 0x00,
};

static int saa_setup(int svideo)
{
    int ver = saa_read(0x00);
    if (ver < 0) {
        fprintf(stderr, "SAA7113 not answering on I2C 0x%02x\n", SAA7113_ADDR);
        return -1;
    }
    if (verbose)
        fprintf(stderr, "SAA711x version register: 0x%02x\n", ver);
    for (size_t i = 0; i < sizeof(saa7113_init); i += 2)
        if (saa_write(saa7113_init[i], saa7113_init[i + 1]) < 0) {
            fprintf(stderr, "SAA7113 write 0x%02x failed\n", saa7113_init[i]);
            return -1;
        }
    /* DVC100 inputs (em28xx-cards.c): composite = SAA7115_COMPOSITE0 (mode 0),
     * S-Video = SAA7115_SVIDEO3 (mode 9, plus luma comb bypass) */
    uint8_t mode = svideo ? 9 : 0;
    saa_write(0x02, 0xc0 | mode);
    saa_write(0x09, svideo ? 0x81 : 0x01);
    return 0;
}

/* returns status byte 0x1f: bit6 HLVLN = 1 means NOT locked, bit5 FIDT = 1 means 60 Hz */
static int saa_status(void) { return saa_read(0x1f); }

/* ---------- em28xx video setup (em28xx-core.c) ---------- */

static int em28xx_setup(void)
{
    int chip = reg_read(R0A_CHIPID);
    if (verbose)
        fprintf(stderr, "em28xx chip id 0x%02x%s\n", chip, chip == 0x12 ? " (EM2820)" : "");
    reg_write(R0F_XCLK, 0x07);     /* 12 MHz */
    reg_write(R06_I2C_CLK, 0x40);  /* wait enable, 100 kHz */
    return chip < 0 ? -1 : 0;
}

static int em28xx_video_config(void)
{
    int fh = height / 2; /* interlaced: per-field height */
    /* output format YUYV (Y0 U Y1 V) */
    reg_write_bits(R27_OUTFMT, 0x14 | 0x20, 0x3f);
    reg_write(R10_VINMODE, 0x10);
    reg_write(R11_VINCTRL, 0x11); /* interlaced | CCIR656 */
    /* accumulator window */
    uint8_t acc[4] = { 1, (uint8_t)((width - 4) >> 2), 1, (uint8_t)((fh - 4) >> 2) };
    reg_write_n(R28_XMIN, acc, 4);
    /* capture area */
    reg_write(R1C_HSTART, 0);
    reg_write(R1D_VSTART, 0);
    reg_write(R1E_CWIDTH, (uint8_t)(width >> 2));
    reg_write(R1F_CHEIGHT, (uint8_t)(fh >> 2));
    reg_write(R1B_OFLOW, (uint8_t)(((fh >> 9) & 0x02) | ((width >> 10) & 0x01)));
    /* no scaling */
    uint8_t z[2] = { 0, 0 };
    reg_write_n(R30_HSCALELOW, z, 2);
    reg_write_n(R32_VSCALELOW, z, 2);
    reg_write_bits(R26_COMPR, 0x00, 0x30);
    /* colour levels: contrast, brightness, saturation, U/V offset, sharpness */
    uint8_t lv[6] = { 0x10, 0x00, 0x10, 0x00, 0x00, 0x00 };
    reg_write_n(R20_YGAIN, lv, 6);
    /* gamma, RGB gains and offsets */
    uint8_t g[7] = { 0x20, 0x20, 0x20, 0x20, 0x00, 0x00, 0x00 };
    reg_write_n(R14_GAMMA, g, 7);
    return 0;
}

static void capture_start(int on)
{
    reg_write_bits(R0C_USBSUSP, on ? 0x10 : 0x00, 0x10);
    if (!on) {
        reg_write(R12_VINENABLE, 0x27);
        return;
    }
    reg_write(0x48, 0x00);
    reg_write(R12_VINENABLE, 0x67);
    usleep(6000);
}

/* ---------- frame assembly ---------- */

static uint8_t *frame;      /* frame being filled */
static size_t field_pos;    /* bytes written into current field */
static int cur_top = -1;    /* -1 = waiting for first field header */
static int have_top, have_bottom;

/* writer thread: hands complete frames to stdout without blocking USB */
static pthread_mutex_t wmtx = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t wcond = PTHREAD_COND_INITIALIZER;
static uint8_t *wbuf;
static int wbuf_full;
static long frames_out, frames_dropped, frames_target;
static long bytes_in, pkts_err;

static void *writer(void *arg)
{
    (void)arg;
    size_t fsize = (size_t)width * height * 2;
    uint8_t *local = malloc(fsize);
    for (;;) {
        pthread_mutex_lock(&wmtx);
        while (!wbuf_full && !stop_req)
            pthread_cond_wait(&wcond, &wmtx);
        if (!wbuf_full && stop_req) {
            pthread_mutex_unlock(&wmtx);
            break;
        }
        memcpy(local, wbuf, fsize);
        wbuf_full = 0;
        pthread_mutex_unlock(&wmtx);
        size_t off = 0;
        while (off < fsize) {
            ssize_t n = write(STDOUT_FILENO, local + off, fsize - off);
            if (n < 0) {
                if (errno == EINTR)
                    continue;
                stop_req = 1; /* reader went away */
                break;
            }
            off += (size_t)n;
        }
        if (stop_req && off < fsize)
            break;
        frames_out++;
        if (frames_target && frames_out >= frames_target) {
            stop_req = 1;
            break;
        }
    }
    free(local);
    return NULL;
}

static void emit_frame(void)
{
    size_t fsize = (size_t)width * height * 2;
    pthread_mutex_lock(&wmtx);
    if (wbuf_full) {
        frames_dropped++;
    } else {
        memcpy(wbuf, frame, fsize);
        wbuf_full = 1;
        pthread_cond_signal(&wcond);
    }
    pthread_mutex_unlock(&wmtx);
}

static void copy_video(const uint8_t *p, int len)
{
    int bpl = width * 2;
    size_t field_bytes = (size_t)bpl * (height / 2);
    while (len > 0 && field_pos < field_bytes) {
        size_t line = field_pos / bpl, col = field_pos % bpl;
        size_t n = bpl - col;
        if (n > (size_t)len)
            n = len;
        size_t off = (line * 2 + (cur_top ? 0 : 1)) * bpl + col;
        memcpy(frame + off, p, n);
        field_pos += n;
        p += n;
        len -= (int)n;
    }
}

static void process_packet(const uint8_t *p, int len)
{
    if (len >= 4) {
        if (p[0] == 0x88 && p[1] == 0x88 && p[2] == 0x88 && p[3] == 0x88) {
            p += 4;
            len -= 4;
        } else if ((p[0] == 0x22 && p[1] == 0x5a) || (p[0] == 0x33 && p[1] == 0x95)) {
            int top = !(p[2] & 1);
            if (top) {
                if (have_top && have_bottom)
                    emit_frame();
                have_top = have_bottom = 0;
            }
            cur_top = top;
            if (top)
                have_top = 1;
            else if (have_top)
                have_bottom = 1;
            field_pos = 0;
            p += 4;
            len -= 4;
        }
    }
    if (cur_top < 0 || len <= 0)
        return;
    copy_video(p, len);
}

static void LIBUSB_CALL iso_cb(struct libusb_transfer *x)
{
    if (x->status == LIBUSB_TRANSFER_COMPLETED) {
        for (int i = 0; i < x->num_iso_packets; i++) {
            struct libusb_iso_packet_descriptor *d = &x->iso_packet_desc[i];
            if (d->status != LIBUSB_TRANSFER_COMPLETED) {
                pkts_err++;
                continue;
            }
            if (d->actual_length == 0)
                continue;
            bytes_in += d->actual_length;
            process_packet(libusb_get_iso_packet_buffer_simple(x, i), (int)d->actual_length);
        }
    } else if (x->status != LIBUSB_TRANSFER_CANCELLED && verbose) {
        fprintf(stderr, "iso transfer status %d\n", x->status);
    }
    if (!stop_req && x->status != LIBUSB_TRANSFER_CANCELLED && x->status != LIBUSB_TRANSFER_NO_DEVICE) {
        if (libusb_submit_transfer(x) < 0)
            stop_req = 1;
    } else {
        x->user_data = NULL; /* mark idle */
    }
}

static void on_sig(int s)
{
    (void)s;
    stop_req = 1;
}

static void usage(void)
{
    fprintf(stderr,
            "usage: dvc100 [-i composite|svideo] [-n frames] [-N] [-s] [-v]\n"
            "  -i  input (default composite)\n"
            "  -n  stop after N frames (default: run until Ctrl-C)\n"
            "  -N  NTSC 720x480 instead of PAL 720x576\n"
            "  -s  print decoder lock status and exit\n"
            "  -v  verbose stats on stderr\n"
            "Raw YUYV 4:2:2 frames go to stdout.\n");
}

int main(int argc, char **argv)
{
    int svideo = 0, status_only = 0, c;
    while ((c = getopt(argc, argv, "i:n:Nsvh")) != -1) {
        switch (c) {
        case 'i': svideo = !strcmp(optarg, "svideo"); break;
        case 'n': frames_target = atol(optarg); break;
        case 'N': height = 480; break;
        case 's': status_only = 1; break;
        case 'v': verbose = 1; break;
        default: usage(); return 2;
        }
    }
    if (!status_only && isatty(STDOUT_FILENO)) {
        fprintf(stderr, "stdout is a terminal; pipe it to ffplay/ffmpeg or a file\n");
        usage();
        return 2;
    }
    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);
    signal(SIGPIPE, SIG_IGN);

    if (libusb_init(&ctx) < 0)
        return 1;
    h = libusb_open_device_with_vid_pid(ctx, VID, PID);
    if (!h) {
        fprintf(stderr, "Dazzle DVC100 (2304:021a) not found\n");
        return 1;
    }
    int r = libusb_claim_interface(h, IFACE_VIDEO);
    if (r < 0) {
        fprintf(stderr, "claim interface: %s\n", libusb_error_name(r));
        return 1;
    }
    if (em28xx_setup() < 0 || saa_setup(svideo) < 0)
        goto out;
    usleep(300000); /* let the decoder lock */
    int st = saa_status();
    int locked = st >= 0 && !(st & 0x40);
    int is60 = st >= 0 && (st & 0x20);
    fprintf(stderr, "input %s: %s, %s (status 0x%02x)\n", svideo ? "S-Video" : "composite",
            locked ? "signal LOCKED" : "NO SIGNAL / not locked", is60 ? "60 Hz" : "50 Hz", st & 0xff);
    if (status_only)
        goto out;

    em28xx_video_config();

    /* highest-bandwidth alternate setting */
    struct libusb_config_descriptor *cfg;
    libusb_get_active_config_descriptor(libusb_get_device(h), &cfg);
    const struct libusb_interface *itf = &cfg->interface[IFACE_VIDEO];
    int best_alt = 0, best = 0;
    for (int a = 0; a < itf->num_altsetting; a++)
        for (int e = 0; e < itf->altsetting[a].bNumEndpoints; e++) {
            const struct libusb_endpoint_descriptor *ep = &itf->altsetting[a].endpoint[e];
            if (ep->bEndpointAddress != EP_VIDEO)
                continue;
            int m = (ep->wMaxPacketSize & 0x7ff) * (((ep->wMaxPacketSize >> 11) & 3) + 1);
            if (m > best) {
                best = m;
                best_alt = a;
            }
        }
    libusb_free_config_descriptor(cfg);
    pkt_size = best;
    r = libusb_set_interface_alt_setting(h, IFACE_VIDEO, best_alt);
    if (r < 0) {
        fprintf(stderr, "set alt %d: %s\n", best_alt, libusb_error_name(r));
        goto out;
    }
    if (verbose)
        fprintf(stderr, "alt setting %d, %d bytes/microframe\n", best_alt, pkt_size);

    size_t fsize = (size_t)width * height * 2;
    frame = calloc(1, fsize);
    wbuf = malloc(fsize);
    /* start with black (Y=16, U=V=128) so missing lines are not green */
    for (size_t i = 0; i < fsize; i += 2) {
        frame[i] = 16;
        frame[i + 1] = 128;
    }
    pthread_t wt;
    pthread_create(&wt, NULL, writer, NULL);

    capture_start(1);

    struct libusb_transfer *xf[NUM_XFERS];
    for (int i = 0; i < NUM_XFERS; i++) {
        xf[i] = libusb_alloc_transfer(PKTS_PER_XFER);
        uint8_t *buf = malloc((size_t)pkt_size * PKTS_PER_XFER);
        libusb_fill_iso_transfer(xf[i], h, EP_VIDEO, buf, pkt_size * PKTS_PER_XFER, PKTS_PER_XFER, iso_cb,
                                 (void *)1, 1000);
        libusb_set_iso_packet_lengths(xf[i], pkt_size);
        r = libusb_submit_transfer(xf[i]);
        if (r < 0) {
            fprintf(stderr, "submit iso: %s\n", libusb_error_name(r));
            xf[i]->user_data = NULL;
            stop_req = 1;
            break;
        }
    }

    time_t last = time(NULL);
    long last_frames = 0, last_bytes = 0;
    while (!stop_req) {
        struct timeval tv = { 0, 100000 };
        libusb_handle_events_timeout(ctx, &tv);
        time_t now = time(NULL);
        if (verbose && now != last) {
            fprintf(stderr, "fps %ld  %.1f MB/s  dropped %ld  pkt errors %ld\n", frames_out - last_frames,
                    (bytes_in - last_bytes) / 1e6 / (double)(now - last), frames_dropped, pkts_err);
            last = now;
            last_frames = frames_out;
            last_bytes = bytes_in;
        }
    }

    for (int i = 0; i < NUM_XFERS; i++)
        if (xf[i] && xf[i]->user_data)
            libusb_cancel_transfer(xf[i]);
    for (int spin = 0; spin < 50; spin++) {
        int busy = 0;
        for (int i = 0; i < NUM_XFERS; i++)
            if (xf[i] && xf[i]->user_data)
                busy = 1;
        if (!busy)
            break;
        struct timeval tv = { 0, 20000 };
        libusb_handle_events_timeout(ctx, &tv);
    }
    capture_start(0);
    pthread_mutex_lock(&wmtx);
    pthread_cond_signal(&wcond);
    pthread_mutex_unlock(&wmtx);
    pthread_join(wt, NULL);
    if (verbose)
        fprintf(stderr, "frames written %ld, dropped %ld\n", frames_out, frames_dropped);
    libusb_set_interface_alt_setting(h, IFACE_VIDEO, 0);
out:
    libusb_release_interface(h, IFACE_VIDEO);
    libusb_close(h);
    libusb_exit(ctx);
    return 0;
}
