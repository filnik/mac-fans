// Included after sim.c's fixtures. Sample at the same idle point of each round.
#include "resources.h"
static void sample_resources(const char *component, int round) {
  struct resource_sample s = resource_sample_pid(getpid());
  printf("sample %s %d %lld %lld %d %d %d\n", component, round, s.rss, s.footprint, s.fds, s.threads, s.children);
}

static void soak_daemon(pthread_t th, int rounds) {
  wait_s(12);
  CHECK(logged("now holds 17280 records") == 1);
  for (int i = 0; i < rounds; i++) {
    int fd = open_client("man", 3);
    CHECK(fd >= 0);
    if (fd >= 0) close(fd);
    CHECK(!strcmp(ask_answering("auto\n", "response wrong\n", NULL), "error permission denied\n"));
    CHECK(!strcmp(ask("profile ac aggressive"), "ok\n"));
    CHECK(!strcmp(ask("profile battery apple"), "ok\n"));
    CHECK(!strcmp(ask("manual 60 60"), "ok\n"));
    wait_s(10);
    CHECK(ftst() == 1 && MD(0) == 1);
    CHECK(!strcmp(ask("auto"), "ok\n"));
    CHECK(!strcmp(ask("quiet 150"), "ok\n"));
    CHECK(!strcmp(ask("keep-awake on"), "ok\n"));
    sim_battery = 1; wait_s(7);
    CHECK(!strcmp(ask("quiet off"), "ok\n"));
    CHECK(!strcmp(ask("keep-awake off"), "ok\n"));
    CHECK(!strcmp(ask("energy-mode all 1"), "ok pending\n"));
    wait_s(8);
    CHECK(pm_is('1', '1'));
    fclose(fopen(RUN_DIR "/pm_refuse", "w"));
    CHECK(!strcmp(ask("energy-mode ac 2"), "ok pending\n")); wait_s(7);
    CHECK(has("failed") || has("not in effect"));
    unlink(RUN_DIR "/pm_refuse");
    fclose(fopen(RUN_DIR "/pm_hang", "w"));
    CHECK(!strcmp(ask("energy-mode ac 0"), "ok pending\n"));
    wait_s(0.25);
    struct resource_sample active = resource_sample_pid(getpid());
    CHECK(pm.pid > 0 && active.children == 1);
    if (!i) printf("active pmset: fds=%d threads=%d children=%d\n", active.fds, active.threads, active.children);
    wait_s(72);
    CHECK(has("pmset timed out"));
    unlink(RUN_DIR "/pm_hang");
    sim_battery = 0; sim_temp = 106; wait_s(20);
    CHECK(has("\"reason\":\"emergency\""));
    sim_temp = 48; sim_fail = 1; wait_s(20);
    CHECK(has("\"reason\":\"sensors\""));
    sim_fail = 0; wait_s(12);
    on_power(NULL, 0, kIOMessageSystemWillSleep, NULL);
    sim_slept += 60; wait_s(6);
    CHECK(has("\"dark\":true"));
    on_power(NULL, 0, kIOMessageSystemHasPoweredOn, NULL);
    sim_proc(0, "compiler", 4); wait_s(12);
    CHECK(strstr(ask("procs"), "compiler") != NULL);
    sim_proc(0, "compiler", -1); wait_s(12);
    sim_peer = 0;
    CHECK(!strcmp(ask("lid-awake ac 90 0"), "ok\n"));
    wait_s(12);
    CHECK(lid_assertion);
    phase4_lid(1);
    CHECK(lid_state.regime);
    CHECK(!strcmp(ask("lid-awake off"), "ok\n"));
    wait_s(7);
    CHECK(!lid_assertion && lid_state.level == LID_L2);
    phase4_lid(0);
    wait_s(7);
    CHECK(!lid_state.latched && !sleep_asking(&lid_sleep));
    key_named("TB1T")->value = 40;
    phase4_lid(1);
    until_guard(GUARD_ASK);
    until_guard(GUARD_LOW_POWER);
    wait_s(8);
    CHECK(lid_guard.last.low_power);
    CHECK(!strcmp(ask("lid-guard-answer sleep"), "ok\n"));
    until_guard(GUARD_SLEEP);
    cpu_off_for(60); wait_s(5);
    CHECK(!lid_guard.state.acted && lid_guard.last.woke_at > 0);
    key_named("TB1T")->value = 31.5;
    phase4_lid(0); wait_s(15);
    CHECK(settings.lid_guard_saved[0] == -1 && pm_is('0', '1'));
    sim_peer = getuid();
    wait_s(7);
    CHECK(pm.pid == 0);
    siginfo_t exited;
    CHECK(waitid(P_ALL, 0, &exited, WEXITED | WNOHANG | WNOWAIT) == -1 && errno == ECHILD);
    sample_resources("daemon", i);
  }
  term(th);
  CHECK(sim_assertions == 0 && pm.pid == 0);
}

// Inspect the command itself, including the simulator's two saved stdout/stderr descriptors.
static struct resource_sample cli_first;
static double cli_sample_at;
static int cli_samples, cli_growth;
static void sample_cli_wait(void) {
  if (vnow() < cli_sample_at) return;
  cli_sample_at = vnow() + 8;
  struct resource_sample s = resource_sample_pid(getpid());
  if (!cli_samples++) cli_first = s;
  if (s.fds < 0 || s.fds != cli_first.fds || s.children != 0 || s.threads != cli_first.threads ||
      s.rss - cli_first.rss > (1 << 20)) cli_growth++;
}

static void soak_cli(int rounds) {
  for (int i = 0; i < rounds; i++) {
    cli_reset(); sim_refuse = 1;
    double start = vnow();
    cli_sample_at = start; cli_samples = cli_growth = 0;
    sim_on_usleep = sample_cli_wait;
    CHECK(cli("max") == 1 && vnow() - start >= 30 && cli_said("did not let go"));
    CHECK(cli_samples >= 3 && !cli_growth);
    if (!i) printf("CLI retry: fds=%d threads=%d children=%d\n", cli_first.fds, cli_first.threads, cli_first.children);
    cli_reset();
    CHECK(cli("3000") == 0 && cli("auto") == 0 && ftst() == 0);
    sample_resources("cli", i);
  }
}
