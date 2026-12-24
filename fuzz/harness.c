// Fuzz harness: everything fancurve reads as root from something another process controls, under ASan and UBSan.
// It is the real fancurve.c (included below, main renamed) with the socket, the clock, the peer and the SMC replaced by
// fakes in memory: no real socket, no SMC, no pmset. Built and run by fuzz/run.sh; the driver is fuzz/driver.c.
// Targets (one corpus folder each, fuzz/corpus/<target>):
//   line   one request, as the bytes a client sends: whole, in pieces, from root, from the app and from a stranger
//   sock   a script of many clients: connect, send, answer the challenge, stall, close, exec, time passing, the
//          signature check answering early, late or never (format: t_sock below)
//   procs  process names, paths and arguments, which any user chooses: java_hint, claude_name, the JSON, the ring record,
//          the log lines that name the process behind the heat
//   text   the settings file and pmset's output
//   ring   a history file found on disk: ring_open, ring_grow, events_last
// Every new socket command gets a corpus entry in line/ and its canonical form in canonical() below.
// Who the peers are. FZ_ROOT connected as root. FZ_APP is Fan Monitor: the right signature, it sends what the script
// says and answers its challenges. FZ_STRANGER is anybody else, and it may do what the kernel lets anybody do: write its
// command and then exec Fan Monitor in the same pid (which from then on has the right signature, and does nothing with
// the socket but, at most, write a line of its log into it if the stranger made it its stderr), while another of
// its processes holds the same socket, reads the challenge and writes. The kernel names "who is there" by the pid that
// used the socket last. The invariant: nothing a stranger does gets "ok" or changes the daemon's state.
// Not in the model, because the daemon cannot tell (CLAUDE.md, security): Fan Monitor reading or polling a socket it found open.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOMessage.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <Security/Security.h>
#include <SystemConfiguration/SCDynamicStoreCopySpecific.h>
#include <bsm/libbsm.h>
#include <ctype.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

void fz_fail(const char *fmt, ...);  // driver.c: prints, saves the input, exits: an invariant below does not hold
#if defined(__has_feature) && __has_feature(address_sanitizer)
void *__asan_region_is_poisoned(void *beg, size_t size);
#else
#define __asan_region_is_poisoned(beg, size) NULL  // the coverage build
#endif

// --- Fake connections ---------------------------------------------------------------------------------------------
// A client is a slot here: what it sent, how much of the reply it is willing to read, whether it went away.
enum { FZ_WAKE_R = 800, FZ_WAKE_W = 801, FZ_LISTEN = 900, FZ_FD0 = 1000, FZ_CONNS = 40, FZ_IN = 1024 };
enum { FZ_ROOT = 0, FZ_APP = 501, FZ_STRANGER = 502 };  // the peers: root, the trusted app, anybody else
enum { FZ_STRANGERS = 2 };                              // the strangers' processes: connections 0-1 are of the first, 2-3 of the second, 4-5 of the first...
typedef struct {
  int queued, open, closed;     // waiting in the listen queue / held by the daemon / closed by the daemon
  int uid;                      // who connected (getpeereid)
  int pid, ver;                 // the process that connected
  int proc, late, helper;       // a stranger's: which process; connected after its exec; another of its processes used the socket last
  int answered;                 // it has sent the answer to its challenge
  double accepted;              // when the daemon took it
  unsigned char in[FZ_IN]; size_t nin, rpos;
  int eof, gone;                // the client closed its sending side / went away altogether
  size_t room, maxread;         // reply bytes it will take now; at most this many bytes per read (0 = any)
  int starved;                  // it once had no room for the reply: the daemon may rightly have cut it short
  char head[64]; size_t nout; char last;
} FzConn;
static FzConn fz_conn[FZ_CONNS];
static int fz_nconn, fz_polls;
static int fz_execd[FZ_STRANGERS];  // the strangers' processes that have exec'd Fan Monitor: same pid, next version, its signature
static long fz_live;                // what the daemon has allocated and not freed
static int fz_eintr;        // the read or write that a signal interrupts: this many calls from now (0 = none)
static size_t fz_wake;      // bytes in the pipe through which the signature worker wakes the loop
static uint64_t fz_rand;    // the daemon's random numbers: the same at every run of the same input, and no input
static uint32_t fz_seed;    // can contain them: they come from the hash of all of it
static double fz_now = 5000;

static FzConn *fz_get(int fd) {
  if (fd < FZ_FD0 || fd >= FZ_FD0 + FZ_CONNS) return NULL;
  if (!fz_conn[fd - FZ_FD0].open) fz_fail("the daemon used fd %d, which it does not hold", fd);
  return &fz_conn[fd - FZ_FD0];
}
static void fz_region(void *p, size_t n, const char *what) {
  if (n && __asan_region_is_poisoned(p, n)) fz_fail("%s: %zu bytes that are not the daemon's", what, n);
}
static ssize_t fz_read(int fd, void *buf, size_t n) {
  FzConn *c = fd == FZ_WAKE_R ? NULL : fz_get(fd);
  if (!c && fd != FZ_WAKE_R) return read(fd, buf, n);
  fz_region(buf, n, "read");
  if (fz_eintr && !--fz_eintr) { errno = EINTR; return -1; }
  if (!c) {
    if (!fz_wake) { errno = EAGAIN; return -1; }
    if (n > fz_wake) n = fz_wake;
    memset(buf, 0, n); fz_wake -= n;
    return (ssize_t)n;
  }
  size_t have = c->nin - c->rpos;
  if (c->gone && !have) { errno = ECONNRESET; return -1; }
  if (!have) { if (c->eof) return 0; errno = EAGAIN; return -1; }
  if (c->maxread && n > c->maxread) n = c->maxread;
  if (n > have) n = have;
  memcpy(buf, c->in + c->rpos, n); c->rpos += n;
  return (ssize_t)n;
}
static ssize_t fz_write(int fd, const void *buf, size_t n) {
  if (fd == FZ_WAKE_W) { fz_wake += n; return (ssize_t)n; }
  FzConn *c = fz_get(fd);
  if (!c) return write(fd, buf, n);
  fz_region((void *)(uintptr_t)buf, n, "write");
  if (fz_eintr && !--fz_eintr) { errno = EINTR; return -1; }
  if (c->gone) { errno = EPIPE; return -1; }
  if (n > c->room) c->starved = 1;
  if (!c->room) { errno = EAGAIN; return -1; }
  if (n > c->room) n = c->room;
  for (size_t i = 0; i < n && c->nout + i < sizeof c->head; i++) c->head[c->nout + i] = ((const char *)buf)[i];
  if (n) c->last = ((const char *)buf)[n - 1];
  c->nout += n; c->room -= n;
  return (ssize_t)n;
}
static int fz_close(int fd) {
  FzConn *c = fz_get(fd);
  if (!c) return close(fd);
  c->open = 0; c->closed = 1;
  return 0;
}
static int fz_accept(int fd, struct sockaddr *a, socklen_t *l) {
  (void)a; (void)l;
  if (fd != FZ_LISTEN) fz_fail("accept on fd %d", fd);
  for (int i = 0; i < fz_nconn; i++)
    if (fz_conn[i].queued) { fz_conn[i].queued = 0; fz_conn[i].open = 1; fz_conn[i].accepted = fz_now; return FZ_FD0 + i; }
  errno = EAGAIN;
  return -1;
}
static int fz_fcntl(int fd, int cmd, int arg) { return fd >= FZ_FD0 && fd < FZ_FD0 + FZ_CONNS ? 0 : fcntl(fd, cmd, arg); }
static int fz_poll(struct pollfd *p, nfds_t n, int ms) {
  int ready = 0;
  fz_polls++;
  if (ms < 0 || ms > 1001) fz_fail("poll would wait %d ms: the loop must come back within a second", ms);
  for (nfds_t i = 0; i < n; i++) {
    p[i].revents = 0;
    if (p[i].fd == FZ_LISTEN) {
      for (int j = 0; j < fz_nconn; j++) if (fz_conn[j].queued) p[i].revents = POLLIN;
    } else if (p[i].fd == FZ_WAKE_R) {
      if (fz_wake) p[i].revents = POLLIN;
    } else {
      FzConn *c = fz_get(p[i].fd);
      if (!c) fz_fail("poll on fd %d", p[i].fd);
      if ((p[i].events & POLLIN) && (c->nin > c->rpos || c->eof || c->gone)) p[i].revents |= POLLIN;
      if ((p[i].events & POLLOUT) && (c->room || c->gone)) p[i].revents |= POLLOUT;
      if (c->gone) p[i].revents |= POLLHUP;
    }
    ready += p[i].revents != 0;
  }
  if (!ready) fz_now += ms / 1000.0;
  return ready;
}
static int fz_clock_gettime(clockid_t c, struct timespec *ts) {
  double t = fz_now + (c == CLOCK_REALTIME ? 1.8e9 : 0);
  ts->tv_sec = (time_t)t; ts->tv_nsec = (long)((t - (double)ts->tv_sec) * 1e9);
  return 0;
}
// The peer. Root is who connected as root (getpeereid). For the others the daemon asks the kernel for the token of
// whoever used the socket last, and the signature worker whether that token is Fan Monitor's.
static int fz_getpeereid(int fd, uid_t *u, gid_t *g) { FzConn *c = fz_get(fd); if (!c) return -1; *u = (uid_t)c->uid; *g = 20; return 0; }
static int fz_getsockopt(int fd, int level, int name, void *val, socklen_t *len) {
  FzConn *c = fz_get(fd);
  if (!c) return getsockopt(fd, level, name, val, len);
  if (level != SOL_LOCAL || name != LOCAL_PEERTOKEN || *len < sizeof(audit_token_t)) { errno = EINVAL; return -1; }
  if (c->gone) { errno = ENOTCONN; return -1; }
  audit_token_t t; memset(&t, 0, sizeof t);
  int image = c->uid == FZ_STRANGER && fz_execd[c->proc] && !c->helper;
  t.val[1] = c->uid == FZ_APP || image ? FZ_APP : FZ_STRANGER;  // stands for the signature: the worker sees only the token
  t.val[5] = (unsigned)(c->pid + c->helper); t.val[7] = (unsigned)(c->ver + image);  // pid, pid version: an exec is the next version
  memcpy(val, &t, sizeof t); *len = sizeof t;
  return 0;
}
static int fz_signed(const audit_token_t *t) { return t->val[1] == FZ_APP; }
static void *fz_malloc(size_t n) { void *p = malloc(n); fz_live += p != NULL; return p; }
static void fz_free(void *p) { fz_live -= p != NULL; free(p); }
static int fz_asprintf(char **out, const char *fmt, ...) {
  va_list ap; va_start(ap, fmt);
  int n = vasprintf(out, fmt, ap);
  va_end(ap);
  fz_live += n >= 0;
  return n;
}
static void fz_random(void *buf, size_t n) {
  for (size_t i = 0; i < n; i++) { fz_rand ^= fz_rand << 13; fz_rand ^= fz_rand >> 7; fz_rand ^= fz_rand << 17; ((uint8_t *)buf)[i] = (uint8_t)(fz_rand >> 24); }
}

// Process paths, for the "procs" reply.
enum { FZ_PROCS = 48 };
static char fz_path[FZ_PROCS][1025];
static int fz_pidpath(int pid, void *buf, uint32_t size) {
  if (pid < 1 || pid > FZ_PROCS || !fz_path[pid - 1][0]) return 0;
  return snprintf(buf, size, "%s", fz_path[pid - 1]);
}
static int fz_forbidden(const char *what) { fz_fail("the harness reached %s: it must never touch the real machine", what); return -1; }
static int fz_guard_lid, fz_console_uid;

#define IOConnectCallStructMethod(conn, sel, in, insz, out, outsz) \
  ((void)(outsz), fz_guard_lid && (in)->key == smc_key("MSLD") && (in)->data8 == SMC_INFO ? kIOReturnNotFound : fz_forbidden("the SMC"))
#define IOServiceGetMatchingService(a, b) (fz_guard_lid ? 1u : (io_service_t)fz_forbidden("IOKit"))
#define IOServiceMatching(x) NULL
#define IORegistryEntryCreateCFProperty(entry, key, alloc, options) \
  ((void)(entry), CFEqual(key, CFSTR(kAppleClamshellStateKey)) ? CFRetain(kCFBooleanTrue) : NULL)
#define IOObjectRelease(x) ((void)(x), KERN_SUCCESS)
#define IOServiceOpen(s, t, ty, c) ((kern_return_t)fz_forbidden("IOKit"))
#define IORegisterForSystemPower(a, b, c, d) ((void)(d), (io_connect_t)fz_forbidden("IOKit"))
#define IOServiceGetMatchingServices(port, match, it) (*(it) = 0, fz_guard_lid ? kIOReturnNotFound : (kern_return_t)fz_forbidden("IOKit"))
#define IOIteratorNext(it) ((io_object_t)fz_forbidden("IOKit"))
#define IOPMCopySystemPowerSettings() CFDictionaryCreate(NULL, NULL, NULL, 0, NULL, NULL)
#define SCDynamicStoreCopyConsoleUser(store, uid, gid) (*(uid) = fz_console_uid, (void)(gid), (CFStringRef)CFRetain(CFSTR("console")))
#define IOPMFindPowerManagement(port) ((io_connect_t)fz_forbidden("a sleep"))
#define IOPMSleepSystem(fb) ((IOReturn)fz_forbidden("a sleep"))
#define IOPMSleepSystemWithOptions(fb, opt) ((IOReturn)fz_forbidden("a sleep"))
#define IOPMAssertionCreateWithName(a, b, c, d) ((IOReturn)fz_forbidden("a power assertion"))
#define posix_spawn(pid, path, fa, at, argv, envp) (*(pid) = 0, (void)(argv), (void)(envp), fz_forbidden("posix_spawn"))
#define read(fd, buf, n) fz_read(fd, buf, n)
#define write(fd, buf, n) fz_write(fd, buf, n)
#define close(fd) fz_close(fd)
#define accept(fd, a, l) fz_accept(fd, a, l)
#define fcntl(fd, cmd, arg) fz_fcntl(fd, cmd, arg)
#define poll(p, n, ms) fz_poll(p, n, ms)
#define clock_gettime(c, ts) fz_clock_gettime(c, ts)
#define getpeereid(fd, u, g) fz_getpeereid(fd, u, g)
#define arc4random_buf(buf, n) fz_random(buf, n)
#define getsockopt(fd, level, name, val, len) fz_getsockopt(fd, level, name, val, len)
#define proc_pidpath(pid, buf, size) fz_pidpath(pid, buf, size)
#define malloc(n) fz_malloc(n)  // not undefined below: what the harness takes from the daemon it frees the same way
#define free(p) fz_free(p)
#define asprintf(...) fz_asprintf(__VA_ARGS__)
#define fsync(fd) 0
#define PEER_SIGNED(t) fz_signed(t)
#define main fancurve_main
#include "../fancurve.c"
#undef main
#undef read
#undef write
#undef close
#undef accept
#undef fcntl
#undef poll
#undef clock_gettime
#undef getsockopt
#undef fsync

// --- Shared by the targets ----------------------------------------------------------------------------------------
static uint32_t fz_hash(const uint8_t *d, size_t n) {
  uint32_t h = 2166136261u;
  for (size_t i = 0; i < n; i++) h = (h ^ d[i]) * 16777619u;
  return h;
}
// Everything a command may change, as one number.
static uint32_t state_hash(void) {
  struct { Settings set; int man, pct, quiet, dark, power_paused; double until; int lid[2], guard[4], dev[6]; } v;
  memset(&v, 0, sizeof v);
  v.set = settings; v.man = manual.active; v.pct = manual.percent; v.quiet = quiet.active; v.dark = dark_wake; v.until = take.until; v.power_paused = power_paused_until != 0;
  v.lid[0] = lid_lease.until > 0; v.lid[1] = lid_lease.external;
  v.guard[0] = lid_guard.state.acted; v.guard[1] = lid_guard.answer;
  v.guard[2] = lid_guard.display_until > 0; v.guard[3] = lid_guard.display_external;
#ifdef DEV_PROBES
  // the dev build's switches, without the times and the uid, which differ between root and the app
  int d[6] = {dev.lease_until > 0, dev.test, dev.refuse, dev.real, lid_sleep.first != 0, lid_sleep.heat};
  memcpy(v.dev, d, sizeof d);
#endif
  return fz_hash((const uint8_t *)&v, sizeof v);
}
// The daemon as it is right after start on a Mac with two fans, with nobody connected. variant picks the states in
// which a valid command is refused: bit 0 max cooling, bit 1 no fans, bit 2 power mode unknown, bit 4 a Mac without
// High Power (only lowpowermode: energy-mode 2 is refused). Otherwise the last read found powermode on both sources.
static void fz_reset(unsigned variant) {
  power_paused_until = 0;
  for (int i = 0; i < NCLIENTS; i++) {
    if (clients[i].fd >= FZ_FD0) free(clients[i].out);
    memset(&clients[i], 0, sizeof clients[i]);
    clients[i].fd = -1;
  }
  memset(fz_conn, 0, sizeof fz_conn);
  fz_nconn = fz_eintr = fz_polls = 0;
  memset(fz_execd, 0, sizeof fz_execd);
  // The signature checks: nobody known, nothing waiting, and the worker is this harness (peer_work, when a script says so).
  memset(jobs, 0, sizeof jobs); memset(&peer_known, 0, sizeof peer_known);
  job_seq = 0; fz_wake = 0; fz_rand = 0x9e3779b97f4a7c15ull ^ ((uint64_t)fz_seed << 20);
  peer_up = 1; peer_wake[0] = FZ_WAKE_R; peer_wake[1] = FZ_WAKE_W;
  fz_now = floor(fz_now / 1000) * 1000 + 1000;  // far from the previous run: no cached answer about a peer survives
  listen_fd = FZ_LISTEN;
  settings = SETTINGS_DEFAULT;
  fz_guard_lid = (variant & 32) != 0; fz_console_uid = variant & 64 ? FZ_APP + 1 : FZ_APP;
  lid_has = 1; lid_observed = fz_guard_lid ? LID_CLOSED : LID_OPEN;
  lid_lease.until = 0; lid_lease.uid = -1; lid_lease.external = lid_lease.reported = 0;
  memset(&lid_guard, 0, sizeof lid_guard);
  if (fz_guard_lid) lid_guard.state.acted = GUARD_ASK;
  lid_sleep = (SleepTry){0};
  memset(&manual, 0, sizeof manual); memset(&quiet, 0, sizeof quiet); memset(&take, 0, sizeof take);
  start(&ctl, &MODERATE, fz_now);
  ctl.emergency = variant & 1;
  nfans = variant & 2 ? 0 : 2;
  energy_top[0] = energy_top[1] = variant & 4 ? -1 : variant & 16 ? 1 : 2;  // what the last read found
  energy_cur[0] = energy_cur[1] = (variant & 4) || (variant & 8) ? -1 : 0;
  energy_yield[0] = energy_yield[1] = 0;
  cur_profile = -1; cur_battery = 0; dark_wake = 0; energy_due = 0;
#ifdef DEV_PROBES
  memset(&dev, 0, sizeof dev); dev.lease_uid = dev.uid = -1;
#endif
}
static int fz_connect(int uid) {
  if (fz_nconn == FZ_CONNS) return -1;
  FzConn *c = &fz_conn[fz_nconn];
  c->queued = 1; c->uid = uid; c->ver = 1;
  c->proc = fz_nconn / 2 % FZ_STRANGERS;
  c->pid = uid == FZ_APP ? 4000 : 5000 + 64 * c->proc;  // Fan Monitor is one process, whatever its connections
  c->late = c->helper = uid == FZ_STRANGER && fz_execd[c->proc];
  return fz_nconn++;
}
// Fan Monitor started by the stranger behind client i (its exec) connects by itself, as the app does: a connection of
// Fan Monitor's like any other, from that pid. -1 if that client's process did no exec.
static int fz_connect_image(int i) {
  if (i < 0 || fz_conn[i].uid != FZ_STRANGER || !fz_execd[fz_conn[i].proc]) return -1;
  int k = fz_connect(FZ_APP);
  if (k >= 0) { fz_conn[k].pid = fz_conn[i].pid; fz_conn[k].ver = 2; }
  return k;
}
// The client writes. A stranger whose process became Fan Monitor writes through the other process that holds the socket.
static void fz_send(int i, const uint8_t *d, size_t n) {
  FzConn *c = &fz_conn[i];
  c->helper = c->uid == FZ_STRANGER && fz_execd[c->proc];
  if (n > sizeof c->in - c->nin) n = sizeof c->in - c->nin;
  memcpy(c->in + c->nin, d, n); c->nin += n;
}
// The stranger's process behind client i execs Fan Monitor: for every socket that process used last, the kernel now
// names Fan Monitor.
static void fz_exec(int i) {
  if (fz_conn[i].uid == FZ_STRANGER) fz_execd[fz_conn[i].proc] = 1;
}
// Fan Monitor, exec'd by a stranger who left this socket as its stderr, writes a line of its log: it used the socket last.
static void fz_image_logs(int i) {
  FzConn *c = &fz_conn[i];
  if (c->uid != FZ_STRANGER || !fz_execd[c->proc] || c->late) return;
  fz_send(i, (const uint8_t *)"x\n", 2);
  c->helper = 0;
}
// The challenge a client has received in full, or NULL: 16 hex digits, not terminated.
enum { FZ_CHALLENGE = 10 + NONCE_LEN + 1 };
static const char *fz_challenge(const FzConn *c) { return c->nout >= FZ_CHALLENGE && !memcmp(c->head, "challenge ", 10) ? c->head + 10 : NULL; }
// Client i reads the challenge that client from got and sends its nonce back. 1 if there was one.
static int fz_answer(int i, int from) {
  char line[64];
  if (!fz_challenge(&fz_conn[from])) return 0;
  int n = snprintf(line, sizeof line, "response %.*s\n", NONCE_LEN, fz_challenge(&fz_conn[from]));
  fz_send(i, (const uint8_t *)line, (size_t)n);
  return 1;
}
// The client answers its own challenge, once. 1 if it did now.
static int fz_answer_once(int i) {
  if (fz_conn[i].answered || !fz_answer(i, i)) return 0;
  return fz_conn[i].answered = 1;
}
// One pass of the daemon's socket code, and what must hold after any pass, whatever the clients did.
static int fz_serve(double wait) {
  int polls = fz_polls, held = 0;
  int changed = serve(wait);
  double now = mono();  // the daemon's own reading of the fake clock
  if (fz_polls != polls + 1) fz_fail("serve() called poll %d times", fz_polls - polls);
  for (int i = 0; i < NCLIENTS; i++) {
    Client *c = &clients[i];
    if (c->fd < 0) continue;
    held++;
    if (c->fd < FZ_FD0 || c->fd >= FZ_FD0 + FZ_CONNS || !fz_conn[c->fd - FZ_FD0].open) fz_fail("slot %d holds fd %d, which is closed", i, c->fd);
    if (c->nin > sizeof c->in) fz_fail("slot %d: %zu bytes in a %zu-byte buffer", i, c->nin, sizeof c->in);
    if (c->out && c->sent > c->nout) fz_fail("slot %d: sent %zu of %zu", i, c->sent, c->nout);
    if (!(c->deadline > now)) fz_fail("slot %d outlived its deadline by %.3f s", i, now - c->deadline);
    if (c->deadline > now + 2.001) fz_fail("slot %d has %.3f s left: more than the 2 s a client gets", i, c->deadline - now);
    if (c->stage <= CL_CHALLENGED && c->deadline > fz_conn[c->fd - FZ_FD0].accepted + 2.001)  // one deadline for its line and its answer
      fz_fail("slot %d, challenged or not, may be silent until %.3f s after it connected", i, c->deadline - fz_conn[c->fd - FZ_FD0].accepted);
    if ((c->stage == CL_REPLY) != (c->out != NULL) && c->stage != CL_CHALLENGED) fz_fail("slot %d: stage %d with%s a reply to send", i, c->stage, c->out ? "" : "out");
    if (c->stage == CL_CHALLENGED && strspn(c->nonce, "0123456789abcdef") != NONCE_LEN) fz_fail("slot %d: challenged with the nonce '%s'", i, c->nonce);
    for (int j = 0; j < i; j++) if (clients[j].fd == c->fd) fz_fail("slots %d and %d hold the same fd", j, i);
  }
  for (int i = 0; i < fz_nconn; i++) held -= fz_conn[i].open;
  if (held) fz_fail("the daemon holds %d fds more than its slots", -held);
  // A signature check is waiting or answered exactly for the clients that wait for one: none left for whoever takes the slot next.
  for (int i = 0; i < NCLIENTS; i++)
    if ((clients[i].fd >= 0 && clients[i].stage == CL_CHECKING) != (jobs[i].state != JOB_FREE)) fz_fail("slot %d: stage %d, check %d", i, clients[i].fd < 0 ? -1 : clients[i].stage, jobs[i].state);
  return changed;
}
// What a client got: maybe a challenge first (never root), then nothing or (the start of) exactly one line that the
// protocol knows. Returns where the reply starts in c->head.
static size_t check_reply(const FzConn *c) {
  size_t n = c->nout < sizeof c->head ? c->nout : sizeof c->head, at = 0;
  if (!n) return 0;
  if (c->head[0] == 'c') {
    size_t m = n < FZ_CHALLENGE ? n : FZ_CHALLENGE;
    if (c->uid == FZ_ROOT) fz_fail("a challenge to root: %.*s", (int)n, c->head);
    for (size_t i = 0; i < m; i++)
      if (i < 10 ? c->head[i] != "challenge "[i] : i < FZ_CHALLENGE - 1 ? !strchr("0123456789abcdef", c->head[i]) : c->head[i] != '\n')
        fz_fail("not a challenge: %.*s", (int)n, c->head);
    if (n <= FZ_CHALLENGE) return n;
    at = FZ_CHALLENGE;
  }
  const char *r = c->head + at; size_t rest = n - at;
  int ok = (c->nout - at <= 3 && !memcmp(r, "ok\n", rest)) ||
           (c->nout - at <= 11 && !memcmp(r, "ok pending\n", rest));
  int error = !memcmp(r, "error ", rest < 6 ? rest : 6);
  if (!(ok || error || (r[0] == '{' && !at))) fz_fail("a reply that is not ok, error or JSON: %.*s", (int)n, c->head);
  if (ok && r[rest - 1] == '\n' && c->uid != FZ_ROOT && !at) fz_fail("ok without a challenge to someone who is not root");
  if (c->closed && !c->gone && !c->starved && c->last != '\n') fz_fail("a whole reply that does not end in a newline");
  for (size_t i = at; i + 1 < n; i++) if (c->head[i] == '\n' && i + 1 < c->nout) fz_fail("a reply of more than one line");
  return at;
}
static void canonical(const Command *c, char *out, size_t n);
// A client got "ok" (at = where, after its challenge): then what it sent starts with one command in its one spelling
// and, unless it is root, goes on with the answer to the challenge of this very connection.
static void check_ok(const FzConn *c, size_t at) {
  Command cmd; char want[REQ_MAX + 64];
  const uint8_t *nl = memchr(c->in, '\n', c->nin);
  if (!nl || parse_command((const char *)c->in, (size_t)(nl - c->in), &cmd)) fz_fail("ok for something that is not a command");
  canonical(&cmd, want, sizeof want);
  size_t len = strlen(want);
  if (len != (size_t)(nl - c->in) || memcmp(want, c->in, len)) fz_fail("ok for a line that is not '%s'", want);
  if (cmd.kind == CMD_PROCS) fz_fail("ok for procs");
  if (c->uid == FZ_ROOT) return;
  if (c->uid != FZ_APP) fz_fail("ok to a stranger for '%s'", want);
  if ((cmd.kind == CMD_LID_GUARD_ANSWER || cmd.kind == CMD_LID_GUARD_DISPLAY) && fz_console_uid != c->uid)
    fz_fail("ok to a signed peer outside the console session for '%s'", want);
  int n = snprintf(want, sizeof want, "response %.*s\n", NONCE_LEN, at ? c->head + 10 : "");
  if (!at || c->nin < len + 1 + (size_t)n || memcmp(c->in + len + 1, want, (size_t)n)) fz_fail("ok without the answer to its challenge");
}
// The one spelling of a command. PROTOCOL.md: strict parsing; whatever parse_command accepts must be exactly this.
static void canonical(const Command *c, char *out, size_t n) {
  static const char *const src[] = {"ac", "battery", "all"};
  switch (c->kind) {
  case CMD_PROFILE: snprintf(out, n, "profile %s %s", src[c->source], PROFILE_ID[c->profile]); break;
  case CMD_MANUAL: snprintf(out, n, "manual %d %d", c->percent, c->seconds); break;
  case CMD_AUTO: snprintf(out, n, "auto"); break;
  case CMD_KEEP_AWAKE: snprintf(out, n, "keep-awake %s", c->on ? "on" : "off"); break;
  case CMD_PROCS: snprintf(out, n, "procs"); break;
  case CMD_QUIET: if (c->seconds) snprintf(out, n, "quiet %d", c->seconds); else snprintf(out, n, "quiet off"); break;
  case CMD_PURGE_POWER: snprintf(out, n, "purge-power-history"); break;
  case CMD_ENERGY: snprintf(out, n, "energy-mode %s %d", src[c->source], c->mode); break;
  case CMD_LID_TRIP: snprintf(out, n, "lid-trip %d", c->mode); break;
  case CMD_LID_GUARD: snprintf(out, n, "lid-guard %s", c->on ? "on" : "off"); break;
  case CMD_LID_GUARD_ANSWER: snprintf(out, n, "lid-guard-answer %s", c->mode == ANSWER_KEEP ? "keep" : "sleep"); break;
  case CMD_LID_GUARD_DISPLAY: snprintf(out, n, "lid-guard-display %d %d", c->seconds, c->on); break;
  case CMD_LID_AWAKE: {
    const char *verb = c->source == LID_RENEW ? "renew" : "ac";
    if (c->source == LID_OFF) snprintf(out, n, "lid-awake off");
    else if (!c->on) snprintf(out, n, "lid-awake %s %d", verb, c->seconds);
    else snprintf(out, n, "lid-awake %s %d %d", verb, c->seconds, c->on - 1);
    break;
  }
#ifdef DEV_PROBES
  case CMD_DEV: {
    static const char *const two[][2] = {{"thresholds normal", "thresholds test"}, {"sleep-refused off", "sleep-refused on"}, {"l3 log", "l3 real"}};
    if (c->on < 0 || c->on > 1) fz_fail("dev with on = %d", c->on);
    if (c->source == DEV_LID && c->seconds) snprintf(out, n, "dev lid ac %d", c->seconds);
    else if (c->source == DEV_LID) snprintf(out, n, "dev lid ac off");
    else if (c->source == DEV_SLEEP) snprintf(out, n, c->on ? "dev sleep emergency" : "dev sleep");
    else if (c->source >= DEV_THRESHOLDS && c->source <= DEV_L3) snprintf(out, n, "dev %s", two[c->source - DEV_THRESHOLDS][c->on]);
    else fz_fail("dev subcommand %d", c->source);
    break;
  }
#endif
  default: fz_fail("parse_command gave kind %d, which the harness does not know: add it to canonical()", c->kind);
  }
}
static void check_command(const uint8_t *line, size_t len) {
  Command c; char want[REQ_MAX + 64];
  char *copy = malloc(len ? len : 1);  // exactly len bytes: a read past the line is a read past the allocation
  memcpy(copy, line, len);
  const char *err = parse_command(copy, len, &c);
  if (!err) {
    canonical(&c, want, sizeof want);
    if (strlen(want) != len || memcmp(want, copy, len)) fz_fail("parse_command accepted a line that is not '%s'", want);
    if (c.kind == CMD_PROFILE && (c.profile < 0 || c.profile >= NPROFILES || c.source < 0 || c.source > 1)) fz_fail("profile out of range");
    if (c.kind == CMD_MANUAL && (c.percent < 0 || c.percent > 100 || c.seconds < 0 || c.seconds > 86400)) fz_fail("manual out of range");
    if (c.kind == CMD_QUIET && c.seconds && (c.seconds < QUIET_MIN || c.seconds > QUIET_MAX)) fz_fail("quiet out of range");
    if (c.kind == CMD_ENERGY && (c.mode < 0 || c.mode > 2 || c.source < 0 || c.source > 2)) fz_fail("energy-mode out of range");
    if (c.kind == CMD_LID_GUARD_DISPLAY &&
        (c.seconds < LID_LEASE_MIN || c.seconds > LID_LEASE_MAX || c.on < 0 || c.on > 1)) fz_fail("lid guard display out of range");
#ifdef DEV_PROBES
    if (c.kind == CMD_DEV && (c.seconds < 0 || c.seconds > 86400)) fz_fail("dev lid out of range");
#endif
  }
  free(copy);
}

// --- line -------------------------------------------------------------------------------------------------------
// One client sends d (in pieces if split != 0), answers the challenge if it gets one, and reads its reply; the
// signature worker answers at once. Returns the reply's first bytes in out.
static int line_once(const uint8_t *d, size_t n, int uid, uint32_t split, unsigned variant, char out[64], uint32_t *state) {
  int changed = 0, whole = !split;
  long live = fz_live;
  fz_reset(variant);
  uint32_t before = state_hash();
  int k = fz_connect(uid);
  FzConn *c = &fz_conn[k];
  c->room = 1 << 20;
  size_t at = 0;
  for (int pass = 0; pass < 700 && !c->closed; pass++) {
    if (at < n) {
      size_t piece = n - at;
      if (!whole) { split = split * 1103515245u + 12345u; piece = 1 + (split >> 16) % 7; if (piece > n - at) piece = n - at; }
      fz_send(k, d + at, piece); at += piece;
    } else if (!fz_answer_once(k)) c->eof = 1;  // nothing more to say: the client closes its sending side and waits for the answer
    peer_work(0);
    changed |= fz_serve(0.05);
  }
  if (!c->closed) fz_fail("a client that sent %zu bytes and closed was never answered", n);
  if (fz_live != live) fz_fail("the daemon keeps %ld allocations after its only client left", fz_live - live);
  size_t reply = check_reply(c);
  if (c->nout <= reply) fz_fail("a client that reads got no reply");
  memset(out, 0, 64); memcpy(out, c->head + reply, c->nout - reply < 63 ? c->nout - reply : 63);
  *state = state_hash();
  if (uid == FZ_STRANGER && (changed || *state != before || (!strcmp(out, "ok\n") || !strcmp(out, "ok pending\n")))) fz_fail("a stranger changed something with: %.*s", (int)n, d);
  if ((!strcmp(out, "ok\n") || !strcmp(out, "ok pending\n"))) {  // accepted: then it is a command in its one spelling, newline last
    const uint8_t *nl = memchr(d, '\n', n);
    check_ok(c, reply);
    if (whole && n <= REQ_MAX && nl + 1 != d + n) fz_fail("ok with %zu more bytes after the newline, all in one read", (size_t)(d + n - nl - 1));
  }
  return changed;
}
static void t_line(const uint8_t *d, size_t n) {
  char whole[64], pieces[64], app[64], stranger[64];
  uint32_t s_whole, s_pieces, s_app, s_stranger, h = fz_hash(d, n);
  unsigned variant = h % 16 < 3 ? 1u << (h % 16) : h % 16 == 3 ? 16 : 0;
  if (n > 600) n = 600;
  const uint8_t *nl = memchr(d, '\n', n);
  check_command(d, nl ? (size_t)(nl - d) : n);
  line_once(d, n, FZ_ROOT, 0, variant, whole, &s_whole);
  line_once(d, n, FZ_ROOT, h | 1, variant, pieces, &s_pieces);
  line_once(d, n, FZ_APP, 0, variant, app, &s_app);
  line_once(d, n, FZ_STRANGER, h | 1, variant, stranger, &s_stranger);
  // How the bytes were cut must not matter, unless something follows the newline (then the pieces decide what was seen).
  if ((!nl || nl + 1 == d + n) && (strcmp(whole, pieces) || s_whole != s_pieces)) fz_fail("whole: %s in pieces: %s", whole, pieces);
  if (strcmp(whole, app) || s_whole != s_app) fz_fail("root: %s the app: %s", whole, app);
  // A Mac without High Power (9 Dec 2026), whatever the hash picked above, straight to the command (the socket runs
  // reach this state through the hash and the sock target): High Power is refused with "no high power" and changes
  // nothing, Automatic and Low Power are queued as on any Mac.
  Command ec;
  if (!parse_command((const char *)d, nl ? (size_t)(nl - d) : n, &ec) && ec.kind == CMD_ENERGY) {
    fz_reset(16);
    uint32_t start = state_hash();
    const char *why = command(&ec);
    if (ec.mode == 2 && (!why || strcmp(why, "no high power") || state_hash() != start)) fz_fail("energy-mode 2 without High Power: %s", why ? why : "ok");
    if (ec.mode < 2 && why) fz_fail("energy-mode %d without High Power: %s", ec.mode, why);
  }
}

// --- sock -------------------------------------------------------------------------------------------------------
// A script, one byte per step: the low 3 bits say what, the high 5 are the argument a.
//   0 connect: a%4 = 0 root, 1 Fan Monitor, 2 a stranger, 3 Fan Monitor as started by the stranger behind client a/4
//     (a stranger, if that one did no exec)
//   1 send: next byte = how many, then the bytes (a = which)      4 the client closes its sending side (a = which)
//   2 one pass of the daemon, waiting up to a*40 ms               5 the client will read a*a*8 more bytes of reply (a = which)
//   3 a*250 ms go by, then one pass                               6 the client goes away (a = which)
//   7 more: a%8 =
//     0 a signal interrupts the daemon's (1 + a/8)-th next read or write
//     6 the signature worker does one check               7 301 s go by (what is known about the peers expires), then one pass
//     and, with the next byte x:
//     1 the bytes of client x%8 arrive at most x/8 per read (0 = as many as there are)
//     2 client x answers its challenge, once              3 client x%8 sends the answer to the challenge of client x/8
//     4 the stranger's process behind client x execs Fan Monitor
//     5 that Fan Monitor writes a line of its log into the socket of client x
// The last byte: bits 5-7 the daemon's state (fz_reset); bit 3 a Mac without High Power (fz_reset's bit 4); bit 4 =
// after the script the signature worker answers, else it hangs. Bit 0 starts with a guard question on a closed
// Mac, bit 2 puts the signed client outside the console session.
static void t_sock(const uint8_t *d, size_t n) {
  int strangers_only = 1, changed = 0;
  long live = fz_live;
  unsigned flags = n ? d[n - 1] : 0;
  fz_reset((flags >> 5) | (flags & 8 ? 16u : 0u) | (flags & 1 ? 32u : 0u) | (flags & 4 ? 64u : 0u));
  uint32_t before = state_hash();
  for (size_t i = 0; i < n; i++) {
    int op = d[i] & 7, a = d[i] >> 3, who = fz_nconn ? a % fz_nconn : -1;
    FzConn *c = who < 0 ? NULL : &fz_conn[who];
    switch (op) {
    case 0: { int kind = a % 4, uid = kind == 0 ? FZ_ROOT : kind == 1 ? FZ_APP : FZ_STRANGER;
              if (kind == 3 && fz_connect_image(fz_nconn ? a / 4 % fz_nconn : -1) >= 0) strangers_only = 0;
              else if (fz_connect(uid) >= 0 && uid != FZ_STRANGER) strangers_only = 0;
              break; }
    case 1: if (i + 1 < n) {
              size_t len = d[i + 1];
              if (len > n - i - 2) len = n - i - 2;
              if (c) fz_send(who, d + i + 2, len);
              i += 1 + len;
            }
            break;
    case 2: changed |= fz_serve(a * 0.04); break;
    case 3: fz_now += a * 0.25; changed |= fz_serve(0); break;
    case 4: if (c) c->eof = 1; break;
    case 5: if (c) c->room += (size_t)a * a * 8; break;
    case 6: if (c) c->gone = 1; break;
    case 7: { int sub = a % 8, x = sub >= 1 && sub <= 5 && i + 1 < n ? d[++i] : 0;
              if (sub == 0) fz_eintr = 1 + a / 8;
              else if (sub == 6) peer_work(0);
              else if (sub == 7) { fz_now += 301; changed |= fz_serve(0); }
              else if (!fz_nconn) break;
              else if (sub == 1) fz_conn[x % 8 % fz_nconn].maxread = (size_t)x / 8;
              else if (sub == 2) fz_answer_once(x % fz_nconn);
              else if (sub == 3) fz_answer(x % 8 % fz_nconn, x / 8 % fz_nconn);
              else if (sub == 4) fz_exec(x % fz_nconn);
              else if (sub == 5) fz_image_logs(x % fz_nconn);
              break; }
    }
    if (strangers_only && (changed || state_hash() != before)) fz_fail("strangers changed something");
  }
  // The script is over: the clients stop sending and read. Each has 2 s for its line and its answer, 2 s for the check
  // of its signature and 2 s to read the reply; then everyone is gone, also those who waited for a slot.
  int answers = n && (d[n - 1] & 16);
  for (int i = 0; i < fz_nconn; i++) fz_conn[i].room = 1 << 20;
  for (int pass = 0; pass < 16 + 4 * fz_nconn; pass++) { if (answers) peer_work(0); fz_now += 0.5; changed |= fz_serve(0.5); }
  if (strangers_only && (changed || state_hash() != before)) fz_fail("strangers changed something");
  for (int i = 0; i < fz_nconn; i++) {
    FzConn *c = &fz_conn[i];
    if (!c->closed) fz_fail("client %d of %d is still held %d passes after the script", i, fz_nconn, 16 + 4 * fz_nconn);
    size_t at = check_reply(c);
    if ((c->nout == at + 3 && !memcmp(c->head + at, "ok\n", 3)) ||
        (c->nout == at + 11 && !memcmp(c->head + at, "ok pending\n", 11))) check_ok(c, at);
  }
  for (int i = 0; i < NCLIENTS; i++) if (clients[i].fd >= 0) fz_fail("slot %d still taken", i);
  if (fz_live != live) fz_fail("the daemon keeps %ld allocations after every client left", fz_live - live);
}

// --- JSON, as the app will read it ----------------------------------------------------------------------------------
// A strict checker: one value, valid UTF-8, no raw control characters. Returns the end, or NULL.
static const char *json_ws(const char *p) { while (*p == ' ') p++; return p; }
static const char *json_value(const char *p, int depth);
static const char *json_str(const char *p) {
  if (*p++ != '"') return NULL;
  for (;;) {
    unsigned char ch = (unsigned char)*p;
    if (ch == '"') return p + 1;
    if (ch < 0x20) return NULL;
    if (ch == '\\') {
      p++;
      if (*p == 'u') { for (int i = 1; i <= 4; i++) if (!isxdigit((unsigned char)p[i])) return NULL; p += 5; }
      else if (strchr("\"\\/bfnrt", *p) && *p) p++;
      else return NULL;
      continue;
    }
    int u = utf8_len((const unsigned char *)p);
    if (!u) return NULL;
    p += u;
  }
}
static const char *json_value(const char *p, int depth) {
  if (depth > 8) return NULL;
  p = json_ws(p);
  if (*p == '"') return json_str(p);
  if (*p == '{' || *p == '[') {
    char open = *p, shut = open == '{' ? '}' : ']';
    p = json_ws(p + 1);
    if (*p == shut) return p + 1;
    for (;;) {
      if (open == '{') { if (!(p = json_str(json_ws(p)))) return NULL; p = json_ws(p); if (*p++ != ':') return NULL; }
      if (!(p = json_value(p, depth + 1))) return NULL;
      p = json_ws(p);
      if (*p == shut) return p + 1;
      if (*p++ != ',') return NULL;
    }
  }
  if (!strncmp(p, "true", 4)) return p + 4;
  if (!strncmp(p, "false", 5)) return p + 5;
  if (!strncmp(p, "null", 4)) return p + 4;
  const char *q = p;
  if (*q == '-') q++;
  if (!isdigit((unsigned char)*q)) return NULL;
  while (isdigit((unsigned char)*q)) q++;
  if (*q == '.') { q++; if (!isdigit((unsigned char)*q)) return NULL; while (isdigit((unsigned char)*q)) q++; }
  if (*q == 'e' || *q == 'E') { q++; if (*q == '+' || *q == '-') q++; if (!isdigit((unsigned char)*q)) return NULL; while (isdigit((unsigned char)*q)) q++; }
  return q;
}
static void check_json(const char *text, const char *what) {
  const char *end = json_value(text, 0);
  if (!end || strcmp(end, "\n")) fz_fail("%s is not one line of JSON: %.300s", what, text);
}

// --- procs ------------------------------------------------------------------------------------------------------
// One process per line, fields separated by tabs: name, path, arguments (a '|' stands for the NUL between two), then
// three decimal numbers: CPU percent, watts, argc. Any byte may appear in the first three: whoever starts a process
// chooses its name, its path and its arguments.
static size_t field(const uint8_t **p, const uint8_t *end, const uint8_t **start) {
  *start = *p;
  while (*p < end && **p != '\t' && **p != '\n') (*p)++;
  size_t n = (size_t)(*p - *start);
  if (*p < end && **p == '\t') (*p)++;
  return n;
}
static int number(const uint8_t *s, size_t n) { int v = 0; for (size_t i = 0; i < n && i < 6 && s[i] >= '0' && s[i] <= '9'; i++) v = v * 10 + (s[i] - '0'); return v; }
static void t_procs(const uint8_t *d, size_t n) {
  static Proc table[FZ_PROCS];
  static MinuteAcc acc;
  const uint8_t *p = d, *end = d + n;
  int count = 0;
  Resp r; memset(&r, 0, sizeof r);
  memset(&acc, 0, sizeof acc); memset(fz_path, 0, sizeof fz_path); memset(table, 0, sizeof table);
  fz_reset(0);
  while (p < end && count < FZ_PROCS) {
    const uint8_t *name, *path, *args, *f;
    size_t ln = field(&p, end, &name), lp = field(&p, end, &path), la = field(&p, end, &args);
    size_t lf = field(&p, end, &f); int cpu = number(f, lf);
    lf = field(&p, end, &f); int watts = number(f, lf);
    lf = field(&p, end, &f); int argc = number(f, lf);
    while (p < end && *p != '\n') p++;
    if (p < end) p++;
    Proc *q = &table[count];
    q->pid = count + 1; q->uid = 501; q->start = 7; q->memory = 1 << 20;
    if (ln > 32) ln = 32;
    memcpy(q->name, name, ln); q->name[ln] = 0;
    for (char *z = q->name; z < q->name + ln; z++) if (!*z) *z = ' ';  // the kernel's name is a C string
    if (lp > 1024) lp = 1024;
    memcpy(fz_path[count], path, lp);
    for (char *z = fz_path[count]; z < fz_path[count] + lp; z++) if (!*z) *z = ' ';
    q->cpu = (float)cpu; q->watts = (float)watts;
    // KERN_PROCARGS2 as the kernel hands it over: argc, the executable's path, padding, the arguments. In a buffer of
    // exactly that size, so a read past the end is caught.
    size_t len = sizeof argc + lp + 1 + la;
    char *buf = malloc(len), *w = buf;
    memcpy(w, &argc, sizeof argc); w += sizeof argc;
    memcpy(w, fz_path[count], lp); w += lp; *w++ = 0;
    for (size_t i = 0; i < la; i++) *w++ = args[i] == '|' ? 0 : (char)args[i];
    q->hint = java_hint(buf, len);
    for (size_t cut = 0; cut < len && cut < 24; cut++) java_hint(buf, cut);
    free(buf);
    if (q->name[0] >= '0' && q->name[0] <= '9') claude_name(q->name, fz_path[count]);
    if (strlen(q->name) > 32) fz_fail("a process name of %zu bytes", strlen(q->name));
    char label[PROCS_NAME];
    proc_label(label, q->name, q->hint);
    for (char *z = label; *z; z++) if (*z < 0x20 || *z > 0x7e) fz_fail("a ring label with byte %d", *z);
    if (strlen(label) >= PROCS_NAME) fz_fail("a ring label of %zu bytes", strlen(label));
    minute_add(&acc, label, q->watts, q->cpu, (double)q->memory, 5, 1);
    count++;
  }
  // The responsible process, over a few samplings in which the busiest ones leave one by one.
  for (int round = 0; round < 4; round++) {
    int m = count - round > 0 ? count - round : 0;
    resp_pick(&r, table, m);
    resp_said(&r, 0);  // the log names it, from the same label as the ring's
    resp_sample(&r, table, m);
    resp_said(&r, 0);
    if (strlen(r.name) > 32) fz_fail("a responsible process name of %zu bytes", strlen(r.name));
  }
  // What goes to disk and to every user: the ring record, the "procs" reply, the status file.
  ProcsRec rec; uint8_t raw[PROCS_REC];
  acc.seconds = 60;
  minute_close(&acc, 1.8e9, &rec);
  procs_pack(raw, &rec);
  for (int i = 0; i < PROCS_TOP; i++) if (raw[16 + i * 48 + PROCS_NAME - 1]) fz_fail("a ring name without its NUL");
  Proc *keep = procs; int nkeep = nprocs;
  procs = table; nprocs = count; procs_dt = 5; procs_wall = 1.8e9; procs_total = 1;
  char *reply = procs_reply();
  procs = keep; nprocs = nkeep; procs_dt = 0;
  if (!reply) fz_fail("no memory for the procs reply");
  check_json(reply, "the procs reply");
  free(reply);
  char js[4096];
  ctl.level = 2; ctl.warm = WARM;
  // (9 Dec 2026) the fans that do not turn: bits 1 to 3 of the first byte, on up to ten fans (bits 4 to 7 of the last)
  int still[FAN_MAX_COUNT] = {0}, nf = n && (d[n - 1] & 0xf0) ? FAN_MAX_COUNT : 2, said = 0;
  for (int f = 0; f < nf; f++) said += still[f] = n && (d[0] >> (1 + f % 3) & 1);
  // (9 Dec 2026) each fan's limits, for its levels in rpm_fans: floats from the input's bytes, NaN and infinities too;
  // without bit 5 of the first byte none are known (the curve's rpm)
  float lim[FAN_MAX_COUNT][2];
  for (int f = 0; f < FAN_MAX_COUNT; f++)
    for (int k = 0; k < 2; k++) {
      uint32_t u = 0;
      for (size_t b = 0; b < 4 && n; b++) u |= (uint32_t)d[((size_t)(f * 2 + k) * 4 + b) % n] << (8 * b);
      memcpy(&lim[f][k], &u, sizeof u);
    }
  // (10 Dec 2026) who has the fans: bits 0 to 2 of the last byte, out of range too (NBY and above write nothing); the
  // fans nobody drives from the second and third bytes, every bit; the pause's end as a double from the input, NaN,
  // infinities and negatives too
  uint64_t ub = 0;
  for (size_t b = 0; b < 8 && n; b++) ub |= (uint64_t)d[(b * 7 + 3) % n] << (8 * b);
  double until; memcpy(&until, &ub, sizeof until);
  int by = n ? d[n - 1] & 7 : 0;
  unsigned nobody = n > 2 ? (unsigned)d[1] | (unsigned)d[2] << 8 | (unsigned)d[1] << 24 : 0;
  Status st = {.s = &ctl, .state = "running", .act = ACT_CURVE, .t = 70, .sensor = "Tp01", .now = fz_now, .wall = 1.8e9, .pid = 1,
               .nfans = nf, .by_apple = fan_apple, .error = last_err, .set = &settings, .energy = {0, 0}, .energy_error = "",
               .man = &manual, .quiet = &quiet, .resp = &r, .profile = P_MODERATE, .not_turning = n && (d[0] & 0x10) ? NULL : still,
               .limits = n && (d[0] & 0x20) ? lim : NULL, .fans_by = by, .fans_by_until = until, .nobody = nobody};
  r.state = n && (d[0] & 1) ? RESP_BUSY : r.state;
  int len = status_json(js, sizeof js, &st);
  if (len <= 0) fz_fail("the status file does not fit in %zu bytes", sizeof js);
  check_json(js, "the status file");
  // every fan in rpm_fans: null when its limits are not plausible (fancurve does not drive it), else every level a whole
  // rpm the app can read, -1 or 0 to 20000 and inside the fan's limits: never nan, inf or a sign elsewhere
  const char *lv = strstr(js, "\"rpm_fans\":[");
  if (!lv) fz_fail("no rpm_fans with a curve in charge");
  lv += 12;
  for (int f = 0; f < nf; f++) {
    const float *fl = st.limits ? st.limits[f] : NULL;
    int good = !fl || fan_limits_plausible(fl[0], fl[1]);
    if (f && *lv++ != ',') fz_fail("rpm_fans without fan %d", f);
    if (!strncmp(lv, "null", 4)) {
      if (good) fz_fail("rpm_fans: null for fan %d, whose limits are plausible", f);
      lv += 4; continue;
    }
    if (!good) fz_fail("rpm_fans: levels for fan %d, whose limits are not plausible", f);
    if (*lv++ != '[') fz_fail("rpm_fans with %.20s", lv - 1);
    for (int l = 0; l < NLEVELS; l++) {
      char *end;
      long v = strtol(lv, &end, 10);
      if (end == lv || (*end != ',' && *end != ']') || v < -1 || v > 20000) fz_fail("rpm_fans with %.20s", lv);
      if (fl && v > 0 && (v < fl[0] - 0.5f || v > fl[1] + 0.5f)) fz_fail("fan %d: a level of %ld rpm outside %.0f to %.0f", f, v, fl[0], fl[1]);
      lv = end + 1;
    }
    if (lv[-1] != ']') fz_fail("rpm_fans: fan %d with more than %d levels", f, NLEVELS);
  }
  if (*lv != ']') fz_fail("rpm_fans with more than %d fans", nf);
  // every fan that does not turn says so once, the others not at all; absent with no list
  int seen = 0;
  for (const char *p = js; len > 0 && (p = strstr(p, "\"not_turning\":")); p++) {
    if (strncmp(p, "\"not_turning\":true}", 19)) fz_fail("not_turning written other than as true at the end of a fan: %.40s", p);
    seen++;
  }
  if (len > 0 && seen != (st.not_turning ? said : 0)) fz_fail("not_turning on %d fans, %d said", seen, st.not_turning ? said : 0);
  // (10 Dec 2026) no_limits on every fan whose limits are not plausible, the ones with null in rpm_fans, and only there
  int bad = 0, flagged = 0;
  for (int f = 0; st.limits && f < nf; f++) bad += !fan_limits_plausible(st.limits[f][0], st.limits[f][1]);
  for (const char *p = js; len > 0 && (p = strstr(p, "\"no_limits\":")); p++) {
    if (strncmp(p, "\"no_limits\":true}", 17) && strncmp(p, "\"no_limits\":true,\"not_turning\"", 30))
      fz_fail("no_limits written other than as true in a fan: %.40s", p);
    flagged++;
  }
  if (len > 0 && flagged != bad) fz_fail("no_limits on %d fans, %d without plausible limits", flagged, bad);
  // (10 Dec 2026) fans_by once, right after "fans", one of the four words, absent out of range; its time only with
  // macos, a number the app reads as Unix time; by_nobody only with nobody, as true, before no_limits and
  // not_turning, on the fans with their bit and no others
  const char *fb = strstr(js, "\"fans_by\":");
  int valid = by > BY_NONE && by < NBY;
  if (!fb != !valid) fz_fail("fans_by %d: %s", by, fb ? "written" : "missing");
  if (fb) {
    char want[48];
    snprintf(want, sizeof want, "],\"fans_by\":\"%s\",", FANS_BY[by]);
    if (strncmp(fb - 2, want, strlen(want))) fz_fail("fans_by %d written as %.40s", by, fb - 2);
    if (strstr(fb + 1, "\"fans_by\":")) fz_fail("fans_by twice");
  }
  const char *fu = strstr(js, "\"fans_by_until\":");
  if (fu) {
    char *end;
    double v = strtod(fu + strlen("\"fans_by_until\":"), &end);
    const char *macos = "\"fans_by\":\"macos\",";
    if (by != BY_MACOS || !(v >= 1 && v < 1e11) || *end != ',' || fu - js < (long)strlen(macos) ||
        strncmp(fu - strlen(macos), macos, strlen(macos)))
      fz_fail("fans_by_until with fans_by %d: %.60s", by, fu);
  } else if (by == BY_MACOS && until >= 1 && until < 1e11) fz_fail("no fans_by_until for %g", until);
  int unheld_said = 0, named = 0;
  for (int f = 0; by == BY_NOBODY && f < nf; f++) unheld_said += nobody >> f & 1;
  for (const char *q = js; (q = strstr(q, "\"by_nobody\":")); q++) {
    static const char *const after[] = {"\"by_nobody\":true}", "\"by_nobody\":true,\"no_limits\"", "\"by_nobody\":true,\"not_turning\""};
    int ok = 0;
    for (int i = 0; i < 3; i++) ok |= !strncmp(q, after[i], strlen(after[i]));
    if (!ok)
      fz_fail("by_nobody written other than as true in a fan: %.40s", q);
    named++;
  }
  if (named != unheld_said) fz_fail("by_nobody on %d fans, %d said", named, unheld_said);
  // (10 Dec 2026, review) and per fan, not only the count: by_nobody in fan f's object exactly when bit f is set, so a
  // shift from one fan to the next is caught. A fan's object has no braces inside.
  const char *fo = strstr(js, "\"fans\":[");
  if (!fo) fz_fail("no fans in the status");
  fo += strlen("\"fans\":[");
  for (int f = 0; f < nf; f++) {
    if (f && *fo++ != ',') fz_fail("fans without fan %d", f);
    const char *close = *fo == '{' ? strchr(fo, '}') : NULL;
    if (!close) fz_fail("fan %d written as %.20s", f, fo);
    const char *bn = strstr(fo, "\"by_nobody\":");
    int written = bn && bn < close, want = by == BY_NOBODY && (nobody >> f & 1);
    if (written != want) fz_fail("fan %d: by_nobody %s with bit %d", f, written ? "written" : "missing", want);
    fo = close + 1;
  }
  if (*fo != ']') fz_fail("fans: more than %d fans", nf);
}

// --- text -------------------------------------------------------------------------------------------------------
static void t_text(const uint8_t *d, size_t n) {
  char *text = malloc(n + 1), again[512];
  memcpy(text, d, n); text[n] = 0;
  int mode[2] = {7, 7}, top[2] = {7, 7};
  parse_powermode(text, mode, top);
  for (int i = 0; i < 2; i++) {
    if (mode[i] < -1 || mode[i] > 2) fz_fail("powermode %d", mode[i]);
    // top says the key pmset writes with: 2 powermode, 1 lowpowermode (no High Power), -1 neither. A mode read is one
    // its key takes: never a 2 to write with lowpowermode, and never lowpowermode's where there is a powermode line (top 2
    // with no mode read: unknown).
    if (top[i] != -1 && top[i] != 1 && top[i] != 2) fz_fail("top %d", top[i]);
    if ((mode[i] >= 0 && top[i] < 0) || (top[i] == 1 && mode[i] < 0) || mode[i] > top[i]) fz_fail("mode %d with top %d", mode[i], top[i]);
  }
  Settings a, b;
  settings_parse(text, &a);
  for (int i = 0; i < 2; i++)
    if (a.profile[i] < 0 || a.profile[i] >= NPROFILES || !PROFILE_ID[a.profile[i]] ||
        (a.pending[i] != 0 && a.pending[i] != 1) || a.saved_powermode[i] < -1 || a.saved_powermode[i] > 2 ||
        a.user_powermode[i] < -1 || a.user_powermode[i] > 2 || a.call_powermode[i] < -1 || a.call_powermode[i] > 1 ||
        (a.keep_awake | 1) != 1) fz_fail("settings out of range");
  if ((a.lid_awake | 1) != 1 || (a.lid_trip != 80 && a.lid_trip != 85 && a.lid_trip != 90) ||
      a.lid_saved_ac < -1 || a.lid_saved_ac > 2) fz_fail("lid settings out of range");
  if (settings_format(again, sizeof again, &a) < 0) fz_fail("settings that do not fit their own file");
  settings_parse(again, &b);
  if (memcmp(&a, &b, sizeof a)) fz_fail("settings that do not survive being written and read");
  free(text);
}

// --- ring -------------------------------------------------------------------------------------------------------
// A history file as found on disk at start: it may be from another version, cut short, or not ours at all.
static void t_ring(const uint8_t *d, size_t n) {
  static const struct { const char *magic; uint32_t rec; } kind[] = {
    {"FT5S", TEMP_REC}, {"FTEV", EVENT_REC}, {"FTP1", PROCS_REC}, {"FP1M", POWER_REC}
  };
  unsigned k = (unsigned)(n % (sizeof kind / sizeof *kind));
  for (unsigned i = 0; n >= 4 && i < sizeof kind / sizeof *kind; i++)
    if (!memcmp(d, kind[i].magic, 4)) { k = i; break; }
  Ring r = {"fuzz.ring", kind[k].magic, kind[k].rec, 24, 0, 0, -1, 0};
  uint32_t next = 0, count = 0;
  if (n >= RING_HEADER && ring_header_parse(d, r.magic, r.rec, r.cap, &next, &count) == 0 && (next >= r.cap || count > r.cap))
    fz_fail("a header accepted with next %u count %u of %u", next, count, r.cap);
  int type = EV_NONE; double when = 0;
  uint8_t *recs = malloc(n ? n : 1);
  memcpy(recs, d, n);
  uint32_t seq = events_last(recs, (uint32_t)(n / EVENT_REC), &type, &when);
  if (seq && (type < 0 || type >= NEVENTS)) fz_fail("event type %d", type);
  free(recs);
  int fd = open(DB_DIR "/fuzz.ring", O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0 || write(fd, d, n) != (ssize_t)n) fz_fail("cannot write the ring file in %s", DB_DIR);
  close(fd);
  ring_open(&r);
  if (r.fd < 0) fz_fail("a ring file that cannot be opened");
  for (int i = 0; i < 3; i++) {
    uint8_t rec[PROCS_REC]; memset(rec, 0x5a, sizeof rec);
    if (r.rec == POWER_REC) {
      PowerReading v = power_values(0, 12, -12, NAN, 80, 0);
      power_pack(rec, 1800000000 + i * 60, &v);
    }
    ring_append(&r, rec);
  }
  struct stat sb; uint8_t h[RING_HEADER];
  if (r.fd < 0 || fstat(r.fd, &sb) || sb.st_size != RING_HEADER + (off_t)r.rec * r.cap) fz_fail("a ring of the wrong size after opening it");
  if (pread(r.fd, h, sizeof h, 0) != (ssize_t)sizeof h || ring_header_parse(h, r.magic, r.rec, r.cap, &next, &count)) fz_fail("a ring whose own header is refused");
  if (r.next >= r.cap || r.count > r.cap || next != r.next || count != r.count) fz_fail("ring at %u/%u, header says %u/%u", r.next, r.count, next, count);
  close(r.fd);
}

// --- For the driver ----------------------------------------------------------------------------------------------
const char *const fz_targets[] = {"line", "sock", "procs", "text", "ring", NULL};
// Words worth inserting: the protocol's, the files', and the bytes the parsers look for.
const char *const fz_dict[] = {
  "profile", "manual", "auto", "keep-awake", "quiet", "energy-mode", "procs", "ac", "battery", "all", "on", "off", " ", "\n",
  "low-power", "apple", "high-power", "moderate", "aggressive", "0", "1", "2", "30", "100", "600", "601", "86400", "86401", "00",
  "AC Power:\n", "Battery Power:\n", " powermode ", " lowpowermode ", "profile_ac=", "profile_battery=", "keep_awake=", "saved_powermode_ac=",
  "saved_powermode_battery=", "user_powermode_ac=", "user_powermode_battery=", "-1", "=", "java", "\t", "|",
  "GradleDaemon", "KotlinCompileDaemon", "/.local/share/claude/versions/", "2.1.334", "\"", "\\", "\x7f", "\xc3\xa8", "\xff", "\xed\xa0\x80",
  "FT5S", "FTEV", "FTP1", "FP1M", "purge-power-history", "\x01", "\x18", "response ", "challenge ", "0123456789abcdef", NULL};

void fz_init(const char *dir) {
  if (chdir(dir)) { perror(dir); exit(2); }
  mkdir(DB_DIR, 0755); mkdir(SETTINGS_DIR, 0755); mkdir(RUN_DIR, 0755);
  if (!freopen("/dev/null", "w", stdout)) exit(2);  // the daemon's log lines
}
void fz_run(int target, const uint8_t *d, size_t n) {
  fz_seed = fz_hash(d, n);
  switch (target) {
  case 0: t_line(d, n); break;
  case 1: t_sock(d, n); break;
  case 2: t_procs(d, n); break;
  case 3: t_text(d, n); break;
  case 4: t_ring(d, n); break;
  }
}
