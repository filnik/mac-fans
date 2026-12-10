// Appended by scripts/integration.sh to the head of the daemon agent's sim.c (the real fancurve.c with a fake SMC,
// clocks, pmset and getpeereid; time runs 20 times faster). Runs the daemon's real loop until RUN_DIR/sim_stop
// appears, at most 3 minutes; the chip temperature is whatever RUN_DIR/sim_temp says.
static void *live_daemon(void *arg) {
  char *argv[] = {"fancurve", "--log", (char *)arg, NULL};
  return (void *)(intptr_t)fancurve_main(3, argv);
}

int main(void) {
  pthread_t th;
  sim_peer = getuid();
  // (9 Dec 2026) the curves' reference maximum on both fans: the levels are the curves' own rpm. preview.swift --live
  // draws the fans with these limits (the status has none): change both together
  setf("F0Mn", 1200); setf("F0Mx", 5777); setf("F1Mn", 1300); setf("F1Mx", 5777);
  pthread_create(&th, NULL, live_daemon, RUN_DIR "/fancurve.log");
  float base = 55;
  for (int i = 0; i < 20 * 180 && access(RUN_DIR "/sim_stop", F_OK) != 0; i++) {
    FILE *f = fopen(RUN_DIR "/sim_temp", "r");
    if (f) { float v; if (fscanf(f, "%f", &v) == 1) base = v; fclose(f); }
    sim_temp = base + 0.8f * sinf((float)i / 9);
    usleep(50000);
  }
  stop = 1;
  pthread_join(th, NULL);
  return 0;
}
