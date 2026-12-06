// Kernel counters, without taking a task port. A negative value means macOS denied the read.
#include <libproc.h>
#include <sys/resource.h>
#include <unistd.h>
#include <stdlib.h>

struct resource_sample { long long rss, footprint; int fds, threads, children; };
static inline struct resource_sample resource_sample_pid(int pid) {
  struct resource_sample s = {-1, -1, -1, -1, -1};
  struct proc_taskinfo task;
  if (proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, sizeof task) == sizeof task) {
    s.rss = task.pti_resident_size;
    s.threads = task.pti_threadnum;
  }
  struct rusage_info_v4 usage;
  if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage) == 0) s.footprint = usage.ri_phys_footprint;
  int room = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
  if (room > 0) {
    // The sizing call includes spare slots. Only the data call counts real descriptors.
    struct proc_fdinfo *list = malloc(room);
    if (list) {
      int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, list, room);
      if (bytes > 0 && bytes < room) s.fds = bytes / sizeof *list;
      free(list);
    }
  }
  // Soak fixtures own at most one pmset. Saturation is itself a failure.
  pid_t children[32];
  int bytes = proc_listpids(PROC_PPID_ONLY, pid, children, sizeof children);
  if (bytes >= 0) s.children = bytes / sizeof *children;
  return s;
}
