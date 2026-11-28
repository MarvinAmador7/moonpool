// hvfbench: bare Hypervisor.framework memory micro-benchmark (Moonpool VMM spike, phase 0).
//
// One VM, one vCPU, a 9-instruction arm64 guest that touches one byte per 16 KiB page over a
// range and then does HVC #0. Guest RAM is backed in one of several ways and every step is
// timed. One JSON object per run on stdout.
//
// Build + sign: see build.sh. Needs the com.apple.security.hypervisor entitlement.
//
// usage: hvfbench --mode anon|priv|shared --gib N --touch-mb M --rw r|w [--file PATH]
//                 [--wp] [--msync] [--writeall PATH] [--dirtyout PATH]
//                 [--reclaim free|reusable|dontneed|remap|none] [--prefault-host]
//                 [--hold SECONDS] [--label STR]

#include <Hypervisor/Hypervisor.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

#define PAGE 16384ULL
#define CODE_IPA 0x10000ULL
#define RAM_IPA 0x40000000ULL

static mach_timebase_info_data_t tb;
static double now_ms(void) {
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

static void die(const char *what, long rc) {
    fprintf(stderr, "hvfbench: %s failed: rc=0x%lx errno=%d (%s)\n", what, rc, errno, strerror(errno));
    exit(1);
}

struct fp {
    double footprint_mb, resident_mb, internal_mb, external_mb, compressed_mb, reusable_mb;
};
static struct fp footprint(void) {
    task_vm_info_data_t i;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    struct fp f = {0};
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&i, &n) == KERN_SUCCESS) {
        f.footprint_mb = i.phys_footprint / 1048576.0;
        f.resident_mb = i.resident_size / 1048576.0;
        f.internal_mb = i.internal / 1048576.0;
        f.external_mb = i.external / 1048576.0;
        f.compressed_mb = i.compressed / 1048576.0;
        f.reusable_mb = i.reusable / 1048576.0;
    }
    return f;
}
static void print_fp(const char *key, struct fp f) {
    printf(",\"%s\":{\"footprint_mb\":%.1f,\"resident_mb\":%.1f,\"internal_mb\":%.1f,\"external_mb\":%.1f,\"compressed_mb\":%.1f,\"reusable_mb\":%.1f}",
           key, f.footprint_mb, f.resident_mb, f.internal_mb, f.external_mb, f.compressed_mb, f.reusable_mb);
}

// Guest program. x0 = cursor, x1 = end, x2 = step, x3 = 0 read / 1 write, x5 = sum of bytes read,
// x6 = byte to write.
static const uint32_t guest_code[] = {
    0xB5000083, // 0: cbnz x3, 4
    0x39400004, // 1: ldrb w4, [x0]
    0x8B0400A5, // 2: add  x5, x5, x4
    0x14000002, // 3: b    5
    0x39000006, // 4: strb w6, [x0]
    0x8B020000, // 5: add  x0, x0, x2
    0xEB01001F, // 6: cmp  x0, x1
    0x54FFFF23, // 7: b.lo 0
    0xD4000002, // 8: hvc  #0
};

static hv_vcpu_t vcpu;
static hv_vcpu_exit_t *vexit;
static uint8_t *ram;
static uint64_t ram_size;

// Dirty tracking state for --wp.
static uint8_t *dirty; // one byte per page
static uint64_t wp_faults;
static int wp_on;

struct run {
    double ms;
    uint64_t exits, sum, wp_faults;
};

// Run the guest loop over [off, off+len) of RAM.
static struct run guest_touch(uint64_t off, uint64_t len, int write, uint8_t val) {
    struct run r = {0};
    hv_return_t rc;
    if ((rc = hv_vcpu_set_reg(vcpu, HV_REG_PC, CODE_IPA))) die("set pc", rc);
    if ((rc = hv_vcpu_set_reg(vcpu, HV_REG_CPSR, 0x3c5))) die("set cpsr", rc); // EL1h, DAIF masked
    hv_vcpu_set_reg(vcpu, HV_REG_X0, RAM_IPA + off);
    hv_vcpu_set_reg(vcpu, HV_REG_X1, RAM_IPA + off + len);
    hv_vcpu_set_reg(vcpu, HV_REG_X2, PAGE);
    hv_vcpu_set_reg(vcpu, HV_REG_X3, write);
    hv_vcpu_set_reg(vcpu, HV_REG_X5, 0);
    hv_vcpu_set_reg(vcpu, HV_REG_X6, val);
    uint64_t f0 = wp_faults;
    double t0 = now_ms();
    for (;;) {
        if ((rc = hv_vcpu_run(vcpu))) die("hv_vcpu_run", rc);
        r.exits++;
        if (vexit->reason != HV_EXIT_REASON_EXCEPTION) continue;
        uint64_t syn = vexit->exception.syndrome;
        uint32_t ec = (syn >> 26) & 0x3f;
        if (ec == 0x16) break; // HVC
        if (ec == 0x24 && wp_on) { // data abort from a lower EL: our write-protect fault
            uint64_t ipa = vexit->exception.physical_address & ~(PAGE - 1);
            if (ipa < RAM_IPA || ipa >= RAM_IPA + ram_size) die("fault outside ram", (long)ipa);
            if ((rc = hv_vm_protect(ipa, PAGE, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC)))
                die("hv_vm_protect(page)", rc);
            dirty[(ipa - RAM_IPA) / PAGE] = 1;
            wp_faults++;
            continue; // retry the faulting instruction
        }
        fprintf(stderr, "unexpected exit: syndrome=0x%llx va=0x%llx ipa=0x%llx\n", syn,
                vexit->exception.virtual_address, vexit->exception.physical_address);
        exit(2);
    }
    r.ms = now_ms() - t0;
    hv_vcpu_get_reg(vcpu, HV_REG_X5, &r.sum);
    r.wp_faults = wp_faults - f0;
    return r;
}
static void print_run(const char *key, struct run r, uint64_t pages) {
    printf(",\"%s\":{\"ms\":%.3f,\"pages\":%llu,\"us_per_page\":%.3f,\"exits\":%llu,\"sum\":%llu,\"wp_faults\":%llu}",
           key, r.ms, pages, pages ? r.ms * 1000.0 / pages : 0, r.exits, r.sum, r.wp_faults);
}

static int write_full(int fd, const uint8_t *p, uint64_t n) {
    while (n) {
        size_t c = n > (1u << 30) ? (1u << 30) : (size_t)n;
        ssize_t w = write(fd, p, c);
        if (w <= 0) return -1;
        p += w;
        n -= (uint64_t)w;
    }
    return 0;
}

int main(int argc, char **argv) {
    const char *mode = "anon", *file = NULL, *writeall = NULL, *dirtyout = NULL, *reclaim = "none", *label = "";
    uint64_t gib = 1, touch_mb = 64;
    int write = 0, wp = 0, do_msync = 0, prefault_host = 0, hold = 0;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
#define NEXT (i + 1 < argc ? argv[++i] : (die("missing argument", 0), ""))
        if (!strcmp(a, "--mode")) mode = NEXT;
        else if (!strcmp(a, "--gib")) gib = strtoull(NEXT, 0, 10);
        else if (!strcmp(a, "--touch-mb")) touch_mb = strtoull(NEXT, 0, 10);
        else if (!strcmp(a, "--rw")) write = NEXT[0] == 'w';
        else if (!strcmp(a, "--file")) file = NEXT;
        else if (!strcmp(a, "--wp")) wp = 1;
        else if (!strcmp(a, "--msync")) do_msync = 1;
        else if (!strcmp(a, "--writeall")) writeall = NEXT;
        else if (!strcmp(a, "--dirtyout")) dirtyout = NEXT;
        else if (!strcmp(a, "--reclaim")) reclaim = NEXT;
        else if (!strcmp(a, "--prefault-host")) prefault_host = 1;
        else if (!strcmp(a, "--hold")) hold = atoi(NEXT);
        else if (!strcmp(a, "--label")) label = NEXT;
        else die(a, 0);
    }
    mach_timebase_info(&tb);
    ram_size = gib << 30;
    uint64_t touch = touch_mb << 20;
    if (touch == 0 || touch > ram_size) touch = ram_size;
    uint64_t pages = touch / PAGE;
    int anon = !strcmp(mode, "anon");
    int shared = !strcmp(mode, "shared");
    hv_return_t rc;

    printf("{\"label\":\"%s\",\"mode\":\"%s\",\"gib\":%llu,\"touch_mb\":%llu,\"rw\":\"%s\",\"wp\":%d,\"host_page\":%d",
           label, mode, gib, touch >> 20, write ? "w" : "r", wp, getpagesize());

    double t0 = now_ms();
    if ((rc = hv_vm_create(NULL))) die("hv_vm_create", rc);
    printf(",\"vm_create_ms\":%.3f", now_ms() - t0);

    // Code page.
    void *code = mmap(NULL, PAGE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    memcpy(code, guest_code, sizeof guest_code);
    if ((rc = hv_vm_map(code, CODE_IPA, PAGE, HV_MEMORY_READ | HV_MEMORY_EXEC))) die("hv_vm_map(code)", rc);

    // RAM.
    int fd = -1;
    t0 = now_ms();
    if (anon) {
        ram = mmap(NULL, ram_size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    } else {
        fd = open(file, O_RDWR);
        if (fd < 0) die("open file", 0);
        ram = mmap(NULL, ram_size, PROT_READ | PROT_WRITE, shared ? MAP_SHARED : MAP_PRIVATE, fd, 0);
    }
    if (ram == MAP_FAILED) die("mmap ram", 0);
    double t_mmap = now_ms() - t0;
    t0 = now_ms();
    if ((rc = hv_vm_map(ram, RAM_IPA, ram_size, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC)))
        die("hv_vm_map(ram)", rc);
    double t_hvmap = now_ms() - t0;
    printf(",\"mmap_ms\":%.3f,\"hv_vm_map_ms\":%.3f", t_mmap, t_hvmap);

    t0 = now_ms();
    if ((rc = hv_vcpu_create(&vcpu, &vexit, NULL))) die("hv_vcpu_create", rc);
    printf(",\"vcpu_create_ms\":%.3f", now_ms() - t0);
    print_fp("fp_mapped", footprint());
    if (!anon) { // how much of the range is already in the host page cache?
        char *vec = malloc(pages);
        uint64_t in = 0;
        if (mincore(ram, touch, vec) == 0) for (uint64_t p = 0; p < pages; p++) in += vec[p] & 1;
        printf(",\"incore_before_pct\":%.1f", 100.0 * in / pages);
        free(vec);
    }

    if (prefault_host) { // touch from the host first: the guest then pays only the stage-2 fault
        t0 = now_ms();
        volatile uint8_t s = 0;
        for (uint64_t o = 0; o < touch; o += PAGE) {
            if (write) ram[o] = 0x5a; else s += ram[o];
        }
        printf(",\"host_prefault_ms\":%.3f,\"host_prefault_us_per_page\":%.3f", now_ms() - t0,
               (now_ms() - t0) * 1000.0 / pages);
    }

    if (wp) {
        dirty = calloc(ram_size / PAGE, 1);
        t0 = now_ms();
        if ((rc = hv_vm_protect(RAM_IPA, ram_size, HV_MEMORY_READ | HV_MEMORY_EXEC))) die("hv_vm_protect(all)", rc);
        printf(",\"wp_protect_all_ms\":%.3f", now_ms() - t0);
        wp_on = 1;
    }

    // First touch: pays the faults.
    struct run r1 = guest_touch(0, touch, write, 0xA5);
    print_run("touch1", r1, pages);
    print_fp("fp_touch1", footprint());
    // Second touch of the same range: everything is mapped, this is the loop's own cost.
    struct run r2 = guest_touch(0, touch, write, 0xA6);
    print_run("touch2", r2, pages);
    // Third pass, reading: shows whether a second fault per page is still pending after one pass.
    struct run r2b = guest_touch(0, touch, write, 0xA6);
    print_run("touch2b", r2b, pages);

    if (wp) {
        // Re-arm (what a second park would do) and time it, then one more write pass.
        t0 = now_ms();
        if ((rc = hv_vm_protect(RAM_IPA, ram_size, HV_MEMORY_READ | HV_MEMORY_EXEC))) die("hv_vm_protect(rearm)", rc);
        printf(",\"wp_rearm_ms\":%.3f", now_ms() - t0);
        struct run r3 = guest_touch(0, touch, 1, 0xA7);
        print_run("touch3_rearmed_write", r3, pages);
        if (dirtyout) { // persist only the pages the tracker saw
            int o = open(dirtyout, O_RDWR | O_CREAT | O_TRUNC, 0600);
            if (o < 0) die("open dirtyout", 0);
            ftruncate(o, (off_t)ram_size);
            uint64_t n = 0;
            t0 = now_ms();
            for (uint64_t p = 0; p < ram_size / PAGE; p++) {
                if (!dirty[p]) continue;
                uint64_t q = p;
                while (q + 1 < ram_size / PAGE && dirty[q + 1]) q++;
                if (pwrite(o, ram + p * PAGE, (q - p + 1) * PAGE, (off_t)(p * PAGE)) < 0) die("pwrite dirty", 0);
                n += q - p + 1;
                p = q;
            }
            double tw = now_ms() - t0;
            t0 = now_ms();
            fsync(o);
            printf(",\"dirty_write\":{\"pages\":%llu,\"mb\":%.1f,\"write_ms\":%.3f,\"fsync_ms\":%.3f}", n,
                   n * PAGE / 1048576.0, tw, now_ms() - t0);
            close(o);
        }
    }

    if (do_msync) {
        t0 = now_ms();
        int e = msync(ram, ram_size, MS_SYNC);
        double tm = now_ms() - t0;
        t0 = now_ms();
        int e2 = fd >= 0 ? fsync(fd) : 0;
        printf(",\"msync\":{\"rc\":%d,\"errno\":%d,\"ms\":%.3f,\"fsync_rc\":%d,\"fsync_ms\":%.3f}", e, e ? errno : 0,
               tm, e2, now_ms() - t0);
    }

    if (writeall) { // the eager way: write every byte of RAM
        int o = open(writeall, O_RDWR | O_CREAT | O_TRUNC, 0600);
        if (o < 0) die("open writeall", 0);
        t0 = now_ms();
        if (write_full(o, ram, ram_size)) die("write all", 0);
        double tw = now_ms() - t0;
        t0 = now_ms();
        fsync(o);
        printf(",\"writeall\":{\"mb\":%llu,\"write_ms\":%.3f,\"fsync_ms\":%.3f}", ram_size >> 20, tw, now_ms() - t0);
        close(o);
        print_fp("fp_after_writeall", footprint());
    }

    if (strcmp(reclaim, "none")) {
        int e = 0;
        errno = 0;
        t0 = now_ms();
        if (!strcmp(reclaim, "free")) e = madvise(ram, touch, MADV_FREE);
        else if (!strcmp(reclaim, "reusable")) e = madvise(ram, touch, MADV_FREE_REUSABLE);
        else if (!strcmp(reclaim, "dontneed")) e = madvise(ram, touch, MADV_DONTNEED);
        else if (!strcmp(reclaim, "remap")) {
            // unmap from the guest, replace the host mapping with a fresh one, map again
            if ((rc = hv_vm_unmap(RAM_IPA, ram_size))) die("hv_vm_unmap", rc);
            void *p = anon ? mmap(ram, ram_size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0)
                           : mmap(ram, ram_size, PROT_READ | PROT_WRITE, (shared ? MAP_SHARED : MAP_PRIVATE) | MAP_FIXED, fd, 0);
            if (p != ram) die("mmap fixed", 0);
            if ((rc = hv_vm_map(ram, RAM_IPA, ram_size, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC)))
                die("hv_vm_map(again)", rc);
        } else if (!strcmp(reclaim, "remap-range")) {
            // the balloon case: give back only the touched range, leave the rest of RAM mapped
            if ((rc = hv_vm_unmap(RAM_IPA, touch))) { printf(",\"reclaim_error\":\"hv_vm_unmap(range) rc=0x%x\"", rc); goto reclaim_done; }
            void *p = mmap(ram, touch, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
            if (p != ram) die("mmap fixed range", 0);
            if ((rc = hv_vm_map(ram, RAM_IPA, touch, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC))) {
                printf(",\"reclaim_error\":\"hv_vm_map(range) rc=0x%x\"", rc);
                goto reclaim_done;
            }
        } else die("unknown --reclaim", 0);
        printf(",\"reclaim\":{\"how\":\"%s\",\"rc\":%d,\"errno\":%d,\"ms\":%.3f}", reclaim, e, e ? errno : 0, now_ms() - t0);
    reclaim_done:
        print_fp("fp_after_reclaim", footprint());
        wp_on = 0;
        if (wp) hv_vm_protect(RAM_IPA, ram_size, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC);
        // What does the guest see now, and what does touching it again cost?
        struct run r4 = guest_touch(0, touch, 0, 0);
        print_run("touch_after_reclaim_read", r4, pages);
        print_fp("fp_after_reread", footprint());
        struct run r5 = guest_touch(0, touch, 1, 0xA8);
        print_run("touch_after_reclaim_write", r5, pages);
        print_fp("fp_after_rewrite", footprint());
    }

    if (hold) {
        fflush(stdout);
        sleep(hold);
        print_fp("fp_after_hold", footprint());
    }

    t0 = now_ms();
    hv_vcpu_destroy(vcpu);
    hv_vm_unmap(RAM_IPA, ram_size);
    munmap(ram, ram_size);
    hv_vm_destroy();
    printf(",\"teardown_ms\":%.3f}\n", now_ms() - t0);
    return 0;
}
