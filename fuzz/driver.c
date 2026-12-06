// A small coverage-guided mutational fuzzer for fuzz/harness.c: Apple's clang ships no libFuzzer runtime, and this needs
// nothing installed. Coverage comes from -fsanitize-coverage=inline-8bit-counters on the harness; crashes from ASan,
// UBSan and the harness's own checks (fz_fail). Use it through fuzz/run.sh.
//   fuzz replay TARGET WORK PATH...            every file once (folders are read one level deep); exit 1 on a failure
//   fuzz run TARGET WORK OUT SECONDS SEEDS...  fuzz for that long; new inputs in OUT/corpus, failures in OUT/crash-*
//   fuzz min TARGET WORK FILE                  shrink a failing input to FILE.min
//   fuzz distill TARGET WORK OUT PATH...       copy to OUT only the inputs that add coverage, smallest first
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern const char *const fz_targets[], *const fz_dict[];
void fz_init(const char *dir);
void fz_run(int target, const uint8_t *d, size_t n);
void __sanitizer_set_death_callback(void (*cb)(void));
void __sanitizer_print_stack_trace(void);

enum { MAX_LEN = 4096, POOL_MAX = 8192 };
static uint8_t *cov, *cov_end, *seen;  // the harness's counters, and which buckets of each were ever hit
void __sanitizer_cov_8bit_counters_init(uint8_t *start, uint8_t *stop) { if (!cov) { cov = start; cov_end = stop; } }

static uint8_t cur[MAX_LEN]; static size_t cur_n;  // the input being run: what gets saved if it fails
static char out_dir[900]; static const char *save_as = "crash";
static int quiet_fail;

static uint32_t hash(const uint8_t *d, size_t n) { uint32_t h = 2166136261u; for (size_t i = 0; i < n; i++) h = (h ^ d[i]) * 16777619u; return h; }
// Only calls that are safe from a signal handler or a dying sanitizer.
static void save_cur(void) {
  static int once;
  char path[1024], hex[] = "0123456789abcdef"; size_t k = 0;
  if (once++ || !out_dir[0]) return;
  for (const char *p = out_dir; *p; p++) path[k++] = *p;
  path[k++] = '/';
  for (const char *p = save_as; *p; p++) path[k++] = *p;
  path[k++] = '-';
  uint32_t h = hash(cur, cur_n);
  for (int i = 28; i >= 0; i -= 4) path[k++] = hex[(h >> i) & 15];
  path[k] = 0;
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd >= 0) { (void)!write(fd, cur, cur_n); close(fd); }
  (void)!write(2, "saved ", 6); (void)!write(2, path, k); (void)!write(2, "\n", 1);
}
static void on_alarm(int sig) {
  static const char msg[] = "HANG: one input ran for over 10 s\n";
  (void)sig; save_as = "hang"; (void)!write(2, msg, sizeof msg - 1); save_cur(); _exit(70);
}
void fz_fail(const char *fmt, ...) {
  if (!quiet_fail) {
    va_list ap; va_start(ap, fmt);
    fprintf(stderr, "CHECK FAILED: "); vfprintf(stderr, fmt, ap); fputc('\n', stderr);
    va_end(ap);
    __sanitizer_print_stack_trace();
  }
  save_cur();
  _exit(66);
}

static int target_index(const char *name) {
  for (int i = 0; fz_targets[i]; i++) if (!strcmp(fz_targets[i], name)) return i;
  fprintf(stderr, "unknown target %s\n", name); exit(2);
}
static void run_one(int t, const uint8_t *d, size_t n) {
  // A copy of exactly n bytes on the heap: a read past the input is a read past the allocation.
  uint8_t *copy = malloc(n ? n : 1);
  memcpy(cur, d, n); cur_n = n; memcpy(copy, d, n);
  fz_run(t, copy, n);
  free(copy);
}

typedef struct { uint8_t *d; size_t n; char *name; } Input;  // name: the file it came from, if any
static Input pool[POOL_MAX]; static int npool;
static int pool_add(const uint8_t *d, size_t n) {
  if (npool == POOL_MAX || n > MAX_LEN) return -1;
  pool[npool].d = malloc(n ? n : 1); memcpy(pool[npool].d, d, n); pool[npool].n = n; pool[npool].name = NULL;
  return npool++;
}
static int load_file(const char *path) {
  uint8_t buf[MAX_LEN];
  int fd = open(path, O_RDONLY);
  if (fd < 0) return -1;
  ssize_t n = read(fd, buf, sizeof buf);
  close(fd);
  int i = n < 0 ? -1 : pool_add(buf, (size_t)n);
  if (i >= 0) pool[i].name = strdup(path);
  return i;
}
static void load_path(const char *path) {
  struct stat sb;
  if (stat(path, &sb)) return;
  if (!S_ISDIR(sb.st_mode)) { load_file(path); return; }
  struct dirent **list; int n = scandir(path, &list, NULL, alphasort);  // sorted: the same order on every run
  for (int i = 0; i < n; i++) {
    char p[1200];
    if (list[i]->d_name[0] != '.') { snprintf(p, sizeof p, "%s/%s", path, list[i]->d_name); if (!stat(p, &sb) && S_ISREG(sb.st_mode)) load_file(p); }
    free(list[i]);
  }
  if (n >= 0) free(list);
}

// 1 if this run hit a counter, or a count bucket of one, never hit before. edges_only: the counter alone counts
// (for the committed corpus, which stays small).
static int edges_only;
static int new_coverage(void) {
  int found = 0;
  for (size_t i = 0, n = (size_t)(cov_end - cov); i < n; i++) {
    uint8_t c = cov[i];
    if (!c) continue;
    uint8_t bit = c == 1 ? 1 : c == 2 ? 2 : c == 3 ? 4 : c < 8 ? 8 : c < 16 ? 16 : c < 32 ? 32 : c < 128 ? 64 : 128;
    if (!(edges_only ? seen[i] : seen[i] & bit)) found = 1;
    seen[i] |= bit;
    cov[i] = 0;
  }
  return found;
}
static size_t edges(void) { size_t k = 0; for (size_t i = 0, n = (size_t)(cov_end - cov); i < n; i++) k += seen[i] != 0; return k; }

static uint64_t rng_s = 88172645463325252ull;
static uint32_t rnd(uint32_t n) { rng_s ^= rng_s << 13; rng_s ^= rng_s >> 7; rng_s ^= rng_s << 17; return n ? (uint32_t)((rng_s >> 11) % n) : 0; }
static int ndict;
static size_t mutate(uint8_t *b, size_t n) {
  static const uint8_t nice[] = {0, 1, '\n', ' ', '0', '1', '9', 0x7f, 0x80, 0xff, '\t', '=', '|', '"', '\\'};
  for (int k = 1 + (int)rnd(4); k > 0; k--) {
    size_t at = rnd((uint32_t)n + 1);
    switch (rnd(11)) {
    case 0: if (n) b[rnd((uint32_t)n)] ^= (uint8_t)(1u << rnd(8)); break;
    case 1: if (n) b[rnd((uint32_t)n)] = nice[rnd(sizeof nice)]; break;
    case 2: if (n) b[rnd((uint32_t)n)] = (uint8_t)rnd(256); break;
    case 3: if (n < MAX_LEN) { memmove(b + at + 1, b + at, n - at); b[at] = rnd(3) ? nice[rnd(sizeof nice)] : (uint8_t)rnd(256); n++; } break;
    case 4: if (n) { size_t from = rnd((uint32_t)n), len = 1 + rnd((uint32_t)(n - from)); if (rnd(4)) len = 1 + len % 4; if (len > n - from) len = n - from; memmove(b + from, b + from + len, n - from - len); n -= len; } break;
    case 5: case 6: {  // a word from the dictionary: inserted, or written over what is there
      const char *w = fz_dict[rnd((uint32_t)ndict)]; size_t len = strlen(w);
      if (rnd(2)) { if (n + len <= MAX_LEN) { memmove(b + at + len, b + at, n - at); memcpy(b + at, w, len); n += len; } }
      else if (at + len <= n) memcpy(b + at, w, len);
      break; }
    case 7: if (n) { size_t from = rnd((uint32_t)n), len = 1 + rnd((uint32_t)(n - from));  // a piece of itself again
              if (n + len <= MAX_LEN) { uint8_t tmp[MAX_LEN]; memcpy(tmp, b + from, len); memmove(b + at + len, b + at, n - at); memcpy(b + at, tmp, len); n += len; } }
            break;
    case 8: { Input *o = &pool[rnd((uint32_t)npool)];  // the tail of another input
              if (o->n) { size_t from = rnd((uint32_t)o->n), len = o->n - from; if (at + len <= MAX_LEN) { memcpy(b + at, o->d + from, len); n = at + len; } }
              break; }
    case 9: if (n) { size_t i = rnd((uint32_t)n); if (b[i] >= '0' && b[i] <= '9') b[i] = (uint8_t)('0' + (b[i] - '0' + 1 + rnd(9)) % 10); else b[i] += (uint8_t)(rnd(2) ? 1 : 255); } break;
    case 10: if (n > 1 && !rnd(4)) n = 1 + rnd((uint32_t)n - 1); break;
    }
  }
  return n;
}

typedef struct { uint64_t execs, added; uint32_t edges, total, pool; } Stats;

// The fuzzing itself, in a child: a failure ends it, and the parent starts another with what was found so far.
static void fuzz_child(int t, double until, Stats *st, char **seeds, int nseeds, unsigned seed) {
  char corpus[1000]; struct timespec ts;
  snprintf(corpus, sizeof corpus, "%s/corpus", out_dir);
  for (int i = 0; i < nseeds; i++) load_path(seeds[i]);
  load_path(corpus);
  if (!npool) pool_add((const uint8_t *)"", 0);
  seen = calloc((size_t)(cov_end - cov), 1);
  rng_s ^= (uint64_t)seed * 0x9e3779b97f4a7c15ull; rnd(1);
  signal(SIGALRM, on_alarm);
  for (int i = 0; i < npool; i++) { alarm(10); run_one(t, pool[i].d, pool[i].n); new_coverage(); st->execs++; }
  st->edges = (uint32_t)edges(); st->pool = (uint32_t)npool; st->total = (uint32_t)(cov_end - cov);
  for (uint64_t k = 0;; k++) {
    if (!(k & 255)) {
      clock_gettime(CLOCK_MONOTONIC, &ts);
      if (ts.tv_sec + ts.tv_nsec / 1e9 >= until) break;
      alarm(10);
    }
    uint8_t b[MAX_LEN];
    Input *from = &pool[rnd(2) ? rnd((uint32_t)npool) : (uint32_t)npool - 1 - rnd((uint32_t)(npool + 3) / 4)];  // half the time, a recent find
    memcpy(b, from->d, from->n);
    size_t n = mutate(b, from->n);
    run_one(t, b, n);
    st->execs++;
    if (new_coverage() && pool_add(b, n) >= 0) {
      char path[1100];
      snprintf(path, sizeof path, "%s/%08x", corpus, hash(b, n));
      int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
      if (fd >= 0) { (void)!write(fd, b, n); close(fd); }
      st->added++; st->edges = (uint32_t)edges(); st->pool = (uint32_t)npool;
    }
  }
  st->edges = (uint32_t)edges(); st->total = (uint32_t)(cov_end - cov); st->pool = (uint32_t)npool;
  _exit(0);
}

// 1 if the input fails (in a child, silently).
static int fails(int t, const uint8_t *d, size_t n) {
  pid_t pid = fork();
  if (!pid) {
    int nul = open("/dev/null", O_WRONLY);
    dup2(nul, 2); quiet_fail = 1; out_dir[0] = 0;
    signal(SIGALRM, on_alarm); alarm(10);
    run_one(t, d, n);
    _exit(0);
  }
  int status = 0;
  waitpid(pid, &status, 0);
  return !(WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

int main(int argc, char **argv) {
  if (argc < 5) { fprintf(stderr, "usage: fuzz replay|run|min TARGET WORK ... (see fuzz/run.sh)\n"); return 2; }
  int t = target_index(argv[2]);
  for (ndict = 0; fz_dict[ndict]; ndict++) {}
  int out = dup(1);  // fz_init sends stdout, where the daemon logs, to /dev/null
  fz_init(argv[3]);
  __sanitizer_set_death_callback(save_cur);

  if (!strcmp(argv[1], "replay")) {
    for (int i = 4; i < argc; i++) load_path(argv[i]);
    // Each input in its own child would be slow; one child for all, and the parent reports which one failed.
    pid_t pid = fork();
    if (!pid) {
      signal(SIGALRM, on_alarm);
      for (int i = 0; i < npool; i++) { alarm(10); run_one(t, pool[i].d, pool[i].n); }
      exit(0);  // not _exit: the coverage build writes its profile on the way out
    }
    int status = 0;
    waitpid(pid, &status, 0);
    if (WIFEXITED(status) && WEXITSTATUS(status) == 0) { fprintf(stderr, "%s: %d inputs, all fine\n", argv[2], npool); return 0; }
    for (int i = 0; i < npool; i++)
      if (fails(t, pool[i].d, pool[i].n)) fprintf(stderr, "%s: FAILS on %s (%zu bytes)\n", argv[2], pool[i].name, pool[i].n);
    return 1;
  }

  if (!strcmp(argv[1], "min")) {
    if (load_file(argv[4]) < 0) { perror(argv[4]); return 2; }
    uint8_t b[MAX_LEN], c[MAX_LEN]; size_t n = pool[0].n;
    memcpy(b, pool[0].d, n);
    if (!fails(t, b, n)) { fprintf(stderr, "%s does not fail\n", argv[4]); return 1; }
    for (int again = 1; again;) {
      again = 0;
      for (size_t block = n > 1 ? n / 2 : 1; block >= 1; block /= 2) {  // cut pieces out, large ones first
        for (size_t at = 0; at + block <= n;) {
          memcpy(c, b, at); memcpy(c + at, b + at + block, n - at - block);
          if (fails(t, c, n - block)) { n -= block; memcpy(b, c, n); again = 1; } else at += block;
        }
        if (block == 1) break;
      }
      for (size_t i = 0; i < n; i++) {  // then plainer bytes
        static const char plain[] = "0a \n";
        for (const char *p = plain; *p && b[i] != (uint8_t)*p; p++) {
          uint8_t old = b[i]; b[i] = (uint8_t)*p;
          if (fails(t, b, n)) break;
          b[i] = old;
        }
      }
    }
    char path[1100]; snprintf(path, sizeof path, "%s.min", argv[4]);
    FILE *f = fopen(path, "w");
    if (!f || fwrite(b, 1, n, f) != n || fclose(f)) { perror(path); return 2; }
    fprintf(stderr, "%s: %zu bytes -> %zu bytes in %s\n", argv[4], pool[0].n, n, path);
    return 0;
  }

  if (!strcmp(argv[1], "distill") && argc >= 6) {
    static int order[POOL_MAX];
    for (int i = 5; i < argc; i++) load_path(argv[i]);
    for (int i = 0; i < npool; i++) {  // smallest first, so the small one is kept when two cover the same
      int j = i;
      for (; j > 0 && pool[order[j - 1]].n > pool[i].n; j--) order[j] = order[j - 1];
      order[j] = i;
    }
    seen = calloc((size_t)(cov_end - cov), 1);
    edges_only = 1;
    mkdir(argv[4], 0755);
    int kept = 0;
    for (int k = 0; k < npool; k++) {
      Input *in = &pool[order[k]];
      run_one(t, in->d, in->n);
      if (!new_coverage()) continue;
      char path[1100]; snprintf(path, sizeof path, "%s/%08x", argv[4], hash(in->d, in->n));
      FILE *f = fopen(path, "w");
      if (!f || fwrite(in->d, 1, in->n, f) != in->n || fclose(f)) { perror(path); return 2; }
      kept++;
    }
    dprintf(out, "%-5s kept %d of %d inputs, counters hit %zu of %zu\n", argv[2], kept, npool, edges(), (size_t)(cov_end - cov));
    return 0;
  }

  if (strcmp(argv[1], "run") || argc < 6) { fprintf(stderr, "usage: fuzz run TARGET WORK OUT SECONDS SEEDS...\n"); return 2; }
  char corpus[1000], logp[1000]; struct timespec ts;
  // WORK is the current folder now (fz_init): OUT must be absolute.
  snprintf(out_dir, sizeof out_dir, "%s", argv[4]);
  snprintf(corpus, sizeof corpus, "%s/corpus", out_dir); snprintf(logp, sizeof logp, "%s/log", out_dir);
  mkdir(out_dir, 0755); mkdir(corpus, 0755);
  Stats *st = mmap(NULL, sizeof *st, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0), total = {0};
  clock_gettime(CLOCK_MONOTONIC, &ts);
  double start = ts.tv_sec + ts.tv_nsec / 1e9, until = start + atof(argv[5]);
  int failures = 0;
  for (unsigned round = 0;; round++) {
    memset(st, 0, sizeof *st);
    pid_t pid = fork();
    if (!pid) {
      int fd = open(logp, O_WRONLY | O_CREAT | O_APPEND, 0644);  // the sanitizer's report, next to the saved input
      if (fd >= 0) dup2(fd, 2);
      fuzz_child(t, until, st, argv + 6, argc - 6, (unsigned)time(NULL) + round * 7919u);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    total.execs += st->execs; total.added += st->added;
    if (st->edges > total.edges) total.edges = st->edges;
    if (st->total) total.total = st->total;
    total.pool = st->pool;
    if (WIFEXITED(status) && WEXITSTATUS(status) == 0) break;
    failures++;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    if (ts.tv_sec + ts.tv_nsec / 1e9 >= until || failures >= 200) break;
  }
  clock_gettime(CLOCK_MONOTONIC, &ts);
  double took = ts.tv_sec + ts.tv_nsec / 1e9 - start;
  dprintf(out, "%-5s %9llu execs in %4.0f s (%6.0f/s)  corpus %u (+%llu new)  counters hit %u of %u  failures %d\n", argv[2],
          (unsigned long long)total.execs, took, total.execs / (took > 0 ? took : 1), total.pool, (unsigned long long)total.added,
          total.edges, total.total, failures);
  if (failures) dprintf(out, "      inputs: %s/crash-* and hang-*; reports: %s; shrink one with: fuzz/run.sh min %s FILE\n", out_dir, logp, argv[2]);
  return failures ? 1 : 0;
}
