// The real check of who is on the other side of the socket (peer_signed in fancurve.c, with the Security framework)
// against real processes. sim/run.sh builds the client below and signs copies of it in different ways: ad-hoc, so no
// certificate is needed. No SMC, no daemon: only a socket in the work folder.
//   peer-test SOCKET  CLIENT REQUIREMENT WANTED  [CLIENT REQUIREMENT WANTED ...]
//     REQUIREMENT: what install.sh --trust-app would have written for the build to trust, or "-" for none
//     WANTED: 1 if that client must be accepted, 0 if refused
// What it cannot try is the built-in requirement being satisfied: that takes Fan Monitor signed with its Developer ID.
#ifdef PEER_CLIENT
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
// Connects, says it is there, and stays until the test has looked at it.
int main(int argc, char **argv) {
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  char b = 0;
  if (argc < 2 || strlen(argv[1]) >= sizeof a.sun_path) return 2;
  strcpy(a.sun_path, argv[1]);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (connect(fd, (struct sockaddr *)&a, sizeof a) || write(fd, &b, 1) != 1) return 1;
  return read(fd, &b, 1) == 1 ? 0 : 1;
}
#else
#define main fancurve_main
#include "fancurve.c"
#undef main
extern char **environ;

int main(int argc, char **argv) {
  struct sockaddr_un a = {.sun_family = AF_UNIX};
  int checks = 0, failures = 0;
  // Feed an already expired slot a completed worker result, as after a long control cycle.
  if (argc == 2 && !strcmp(argv[1], "--expired-check")) {
    int pair[2]; char reply[64] = "";
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) return 1;
    for (int i = 0; i < NCLIENTS; i++) clients[i].fd = -1;
    clients[0] = (Client){.fd = pair[0], .stage = CL_CHECKING, .cmd.kind = CMD_AUTO, .deadline = mono() - 1};
    jobs[0].state = JOB_YES;
    int changed = serve(0);
    ssize_t n = recv(pair[1], reply, sizeof reply - 1, MSG_DONTWAIT);
    close(pair[1]);
    return changed || n <= 0 || strcmp(reply, "error timeout\n");
  }
  if (argc == 2 && !strcmp(argv[1], "--policy")) {
    peer_load();
    puts(peer_req[0] ? "release" : "source");
    return 0;
  }
  if (argc < 5 || (argc - 2) % 3 || strlen(argv[1]) >= sizeof a.sun_path) { printf("usage: see sim/peer.c\n"); return 2; }
  strcpy(a.sun_path, argv[1]);
  unlink(argv[1]);
  int ls = socket(AF_UNIX, SOCK_STREAM, 0);
  if (bind(ls, (struct sockaddr *)&a, sizeof a) || listen(ls, 4)) { perror(argv[1]); return 2; }
  alarm(60);  // a client that never connects must not hang the tests
  checks++;
  if (!(peer_req[0] = peer_requirement(PEER_APP))) { failures++; printf("FAIL peer: the built-in requirement does not compile\n"); }
  for (int i = 2; i + 2 < argc; i += 3) {
    const char *client = argv[i], *req = argv[i + 1]; int want = atoi(argv[i + 2]), got = -1;
    char *av[] = {(char *)client, argv[1], NULL}, b = 0; pid_t pid; audit_token_t tok;
    checks++;
    if (peer_req[1]) CFRelease(peer_req[1]);
    peer_req[1] = strcmp(req, "-") ? peer_requirement(req) : NULL;
    if (strcmp(req, "-") && !peer_req[1]) { failures++; printf("FAIL peer: not a requirement: %s\n", req); continue; }
    if (posix_spawn(&pid, client, NULL, NULL, av, environ)) { failures++; printf("FAIL peer: cannot start %s\n", client); continue; }
    int fd = accept(ls, NULL, NULL);
    if (fd >= 0 && read(fd, &b, 1) == 1 && peer_token(fd, &tok) == 0) got = peer_signed(&tok);
    if (fd >= 0) { if (write(fd, &b, 1) != 1) got = -1; close(fd); }
    waitpid(pid, NULL, 0);
    if (got != want) { failures++; printf("FAIL peer: %s with requirement '%s': got %d, expected %d\n", client, req, got, want); }
  }
  unlink(argv[1]);
  printf("peer signatures: %d checks, %d failed\n", checks, failures);
  return failures != 0;
}
#endif
