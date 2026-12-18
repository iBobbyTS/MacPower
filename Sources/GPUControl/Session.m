// 只在菜单栏用户明确启动会话后运行。匿名管道关闭、心跳过期、父进程退出、
// 撤销信号或系统控制条件改变均会结束。不安装常驻服务。
#import "AGXAccess.h"
#include <poll.h>
#include <sys/stat.h>

typedef struct {
  int expected;
  int initial;
  uint64_t lastBeat;
  uint64_t timeout;
} Session;

static uint64_t continuousNS(void) {
  return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

static int observeOwned(Session *s) {
  View v = view();
  if (s->expected != s->initial && (v.ac || (allowBattery && v.battery)) &&
      (!v.normal || (v.ppm >= 0 && v.ppm < s->initial) ||
       (v.pt >= 0 && v.pt < MPGPUUnrestricted) ||
       (v.ct >= 0 && v.ct < MPGPUUnrestricted)))
    show("system_yield", v);
  if (v.target >= 0 && v.target != s->expected) {
    show("foreign", v);
    return 18;
  }
  if (!clearState(v, s->expected)) {
    show("policy", v);
    return 16;
  }
  return 0;
}

static int receive(Session *s, uint64_t now, uint64_t stamp, uint64_t goal) {
  if (now < stamp || stamp <= s->lastBeat ||
      now - stamp >= s->timeout ||
      (s->lastBeat && now - s->lastBeat >= s->timeout))
    return 23;
  if (!MPGPUAllowed(goal))
    return 24;
  s->lastBeat = stamp;
  int observed = observeOwned(s);
  if (observed || s->expected == (int)goal)
    return observed;
  int rc = changeTarget(s->expected, (int)goal);
  if (rc == 6)
    return 18; // 在二次检查时已经发生变化，不能冒认目标。
  View next = view();
  if (next.target != (int)goal &&
      (next.target < 0 || next.target == s->expected)) {
    usleep(75000);
    next = view();
  }
  show("readback", next);
  if (next.target != (int)goal)
    return next.target == s->expected ? 13 : 18;
  // 即便驱动返回错误，若值确已变化也要走结束核查，不能继续换档。
  s->expected = (int)goal;
  return !rc && clearState(next, (int)goal) ? 0 : 15;
}

static int finish(Session *s, int reason) {
  if (reason == 18)
    return 18;
  // 等待目标可读，原厂独立约束不妨碍撤回。无论正常还是异常，最多提交一次归还。
  for (int attempt = 0; attempt < 30; ++attempt) {
    @autoreleasepool {
      View v = view();
      if (v.target == s->initial) {
        show("unchanged", v);
        return reason;
      }
      if (v.target >= 0 && v.target != s->expected) {
        show("foreign", v);
        return 18;
      }
      if (s->expected != s->initial && v.target == s->expected && v.chip == baseline) {
        int rc = changeTarget(s->expected, s->initial);
        View end = view();
        show("restored", end);
        if (rc || end.target != s->initial)
          return 19;
        usleep(150000);
        end = view();
        show("verified", end);
        if (end.target != s->initial)
          return 20;
        return reason;
      }
      usleep(100000);
    }
  }
  show("pending", view());
  return 22;
}

static int runSession(int timeout) {
  View first = view();
  show("start", first);
  if (!clearState(first, baseline))
    return 11;
  pid_t parent = getppid();
  if (parent <= 1)
    return 12;
  uint64_t start = continuousNS();
  Session s = {.expected = first.target,
               .initial = first.target,
               .timeout = timeout * 1000000000ULL};
  struct pollfd fd = {.fd = STDIN_FILENO, .events = POLLIN};
  int reason = 0;
  while (!quit && getppid() == parent) {
    @autoreleasepool {
      int n = poll(&fd, 1, 200);
      uint64_t now = continuousNS();
      if (n < 0 && errno == EINTR)
        continue;
      if (n < 0 || (fd.revents & (POLLHUP | POLLERR | POLLNVAL)) || quit)
        break;
      if (now - (s.lastBeat ? s.lastBeat : start) >= s.timeout) {
        reason = 23;
        break;
      }
      if (n && (fd.revents & POLLIN)) {
        uint64_t packet[2];
        ssize_t size = read(STDIN_FILENO, packet, sizeof packet);
        if (size == 0)
          break;
        if (size != sizeof packet) {
          reason = 24;
          break;
        }
        reason = receive(&s, continuousNS(), packet[0], packet[1]);
      } else {
        reason = observeOwned(&s);
      }
      if (reason)
        break;
    }
  }
  return finish(&s, reason);
}

int main(int argc, char **argv) {
  @autoreleasepool {
    struct stat st;
    if (argc != 3 || (strcmp(argv[2],"0") && strcmp(argv[2],"1")) || geteuid() == 0 || fstat(STDIN_FILENO, &st) ||
        !S_ISFIFO(st.st_mode))
      return 64;
    allowBattery = !strcmp(argv[2], "1");
    char *end = NULL;
    long timeout = strtol(argv[1], &end, 10);
    if (*end || timeout < 3 || timeout > 10)
      return 64;
    signal(SIGINT, stop);
    signal(SIGTERM, stop);
    signal(SIGHUP, stop);
    signal(SIGPIPE, SIG_IGN);
    int rc = connectGPU();
    if (!rc)
      rc = runSession((int)timeout);
    if (agx)
      IOObjectRelease(agx);
    return rc;
  }
}
