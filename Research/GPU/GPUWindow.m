// Single short experiment for a measured Mac16,5, 26A434. No repeated target
// writes. This does not implement a concurrent-safe independent vote.
#import "../../Sources/GPUControl/AGXAccess.h"

static int apply(int from, int to) {
  if (from != baseline && to != baseline)
    return 5;
  return changeTarget(from, to);
}
static int run(int goal) {
  View a = view();
  show("before", a);
  if (goal == 0)
    return 0;
  if (!clearState(a, baseline))
    return 11;
  for (int j = 0; j < 10; j++) {
    @autoreleasepool {
      usleep(50000);
      if (quit || !clearState(view(), baseline))
        return 12;
    }
  }
  int rc = apply(a.target, goal);
  View b = view();
  show("readback", b);
  if (b.target != goal) {
    usleep(75000);
    b = view();
    show("recheck", b);
  }
  if (b.target != goal) {
    return b.target == a.target ? 13 : 14;
  }
  uint64_t start = ns();
  pid_t parent = getppid();
  if (!rc && clearState(b, goal))
    show("applied", b);
  else
    rc = 15;
  while (!rc && !quit && ns() - start < 8450000000ULL && getppid() == parent) {
    @autoreleasepool {
      usleep(50000);
      View x = view();
      if (!clearState(x, goal)) {
        show("yield", x);
        rc = 16;
        break;
      }
    }
  }
  // Only relinquish our own unchanged test value. Never undo a third-party
  // change.
  for (int j = 0; j < 60; j++) {
    @autoreleasepool {
      View x = view();
      if (x.target == a.target) {
        show("returned", x);
        return rc ? rc : 17;
      }
      if (x.target >= 0 && x.target != goal) {
        show("unowned", x);
        return 18;
      }
      if (clearState(x, goal)) {
        int reset = apply(goal, a.target);
        View end = view();
        show("restored_read", end);
        if (reset || end.target != a.target)
          return 19;
        usleep(150000);
        end = view();
        show("verified", end);
        if (end.target != a.target)
          return 20;
        return rc ? rc : (quit ? 21 : 0);
      }
      usleep(50000);
    }
  }
  show("restore_pending", view());
  return 22;
}
int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc != 2)
      return 64;
    int goal = !strcmp(argv[1], "view")  ? 0
               : !strcmp(argv[1], "20W") ? MPGPULow
               : !strcmp(argv[1], "32W") ? MPGPUMid
                                         : -1;
    if (goal < 0)
      return 64;
    signal(SIGINT, stop);
    signal(SIGTERM, stop);
    signal(SIGHUP, stop);
    signal(SIGPIPE, SIG_IGN);
    int status = connectGPU();
    if (status)
      return status;
    printf("uid %d\n", geteuid());
    int rc = run(goal);
    IOObjectRelease(agx);
    return rc;
  }
}
