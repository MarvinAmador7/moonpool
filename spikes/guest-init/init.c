// Spike guest init: PID 1, serves a trivial line protocol on vsock port 5000.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <linux/random.h>
#include <linux/vm_sockets.h>

static char big[1 << 20];

static void wr(int fd, const char *s) { (void)!write(fd, s, strlen(s)); }

static double ts(clockid_t c) { struct timespec t; clock_gettime(c, &t); return t.tv_sec + t.tv_nsec / 1e9; }

static void handle(int fd) {
  char line[4096]; size_t n = 0;
  while (n < sizeof line - 1) { ssize_t r = read(fd, line + n, 1); if (r <= 0) return; if (line[n] == '\n') break; n++; }
  line[n] = 0;
  char *arg = n > 2 ? line + 2 : line + n;
  switch (line[0]) {
  case 'X': dup2(fd, 0); dup2(fd, 1); dup2(fd, 2); execl("/bin/busybox", "sh", "-c", arg, (char *)0); _exit(127);
  case 'P': wr(fd, "pong\n"); break;
  case 'H': { ssize_t r; char b[64]; while ((r = read(fd, b, sizeof b)) > 0) {} int e = errno; FILE *o = fopen("/tmp/h.log", "w"); if (o) { fprintf(o, "read returned %zd errno=%d (%s)\n", r, r < 0 ? e : 0, r < 0 ? strerror(e) : "EOF"); fclose(o); } break; }
  case 'S': { long long left = atoll(arg); while (left > 0) { ssize_t w = write(fd, big, left > (long long)sizeof big ? sizeof big : (size_t)left); if (w <= 0) break; left -= w; } break; }
  case 'R': { long long got = 0; ssize_t r; while ((r = read(fd, big, sizeof big)) > 0) got += r; char b[64]; snprintf(b, sizeof b, "%lld\n", got); wr(fd, b); break; }
  case 'G': { unsigned char r[16]; getrandom(r, sizeof r, 0); char b[256]; int o = 0; for (int i = 0; i < 16; i++) o += snprintf(b + o, sizeof b - o, "%02x", r[i]);
      snprintf(b + o, sizeof b - o, " real=%.3f mono=%.3f boot=%.3f\n", ts(CLOCK_REALTIME), ts(CLOCK_MONOTONIC), ts(CLOCK_BOOTTIME)); wr(fd, b); break; }
  case 'E': { // reseed: arg = hex entropy. RNDADDENTROPY (credits) then RNDRESEEDCRNG.
      size_t len = strlen(arg) / 2; struct { int ec; int sz; unsigned char buf[256]; } e; if (len > 256) len = 256;
      for (size_t i = 0; i < len; i++) { unsigned v; sscanf(arg + 2 * i, "%2x", &v); e.buf[i] = v; }
      e.ec = len * 8; e.sz = len; int rf = open("/dev/urandom", O_RDWR); int a = ioctl(rf, RNDADDENTROPY, &e); int ea = errno; int b = ioctl(rf, RNDRESEEDCRNG); int eb = errno; close(rf);
      char o[128]; snprintf(o, sizeof o, "add=%d(%d) reseed=%d(%d)\n", a, a ? ea : 0, b, b ? eb : 0); wr(fd, o); break; }
  case 'T': { struct timespec t; double v = atof(arg); t.tv_sec = (time_t)v; t.tv_nsec = (long)((v - t.tv_sec) * 1e9); int r = clock_settime(CLOCK_REALTIME, &t); wr(fd, r ? "settime failed\n" : "ok\n"); break; }
  default: wr(fd, "?\n");
  }
}

int main(void) {
  mkdir("/proc", 0755); mkdir("/sys", 0755); mkdir("/dev", 0755); mkdir("/tmp", 01777); mkdir("/mnt", 0755);
  mount("proc", "/proc", "proc", 0, 0); mount("sysfs", "/sys", "sysfs", 0, 0); mount("devtmpfs", "/dev", "devtmpfs", 0, 0); mount("tmpfs", "/tmp", "tmpfs", 0, 0);
  int c = open("/dev/console", O_RDWR); if (c >= 0) { dup2(c, 0); dup2(c, 1); dup2(c, 2); }
  setenv("PATH", "/bin:/sbin", 1);
  if (fork() == 0) { execl("/bin/busybox", "/bin/busybox", "--install", "-s", "/bin", (char *)0); _exit(1); } wait(0);
  signal(SIGCHLD, SIG_IGN);
  int s = socket(AF_VSOCK, SOCK_STREAM, 0);
  struct sockaddr_vm a = { .svm_family = AF_VSOCK, .svm_port = 5000, .svm_cid = VMADDR_CID_ANY };
  if (s < 0 || bind(s, (struct sockaddr *)&a, sizeof a) || listen(s, 64)) { perror("vsock"); sleep(3600); }
  printf("spike-init: listening\n"); fflush(stdout);
  for (;;) { int fd = accept(s, 0, 0); if (fd < 0) continue; if (fork() == 0) { close(s); signal(SIGCHLD, SIG_DFL); handle(fd); _exit(0); } close(fd); }
}
