#pragma once
#include <sys/socket.h>
#include <sys/un.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

// Domain frames have four UInt64 words. Normal targets must always carry a
// nonzero valid GPU budget. Reserved control frames never contain a target.
// [time, pause, 0, 0] -> verified [return time, cause] from the worker.
// [time, resume, return time, 0] only unlocks observation of new requests.
enum {
  MPDomainObserveReturns = 4,
  MPDomainPause = 1,
  MPDomainResume = 2,
  MPDomainResumeCooling = 3
};

// Server → menu. A high bit in word 2 distinguishes the once-per-heartbeat
// observation from a stock receipt. Only the latter can authorize a resume.
enum {
  MPGPUReleased = 0, MPGPUOwned = 1, MPGPUFactory = 2, MPGPUReadOnly = 3,
  MPGPUFollowing = 4, MPFactoryRestricted = 49,
  MPPlatformPressure = 50
};
static inline uint64_t MPFeedbackWord(unsigned cap, unsigned phase, unsigned limited,
                                     unsigned generation) {
  return (1ULL<<63) | cap | ((uint64_t)phase<<20) | ((uint64_t)!!limited<<24)
         | ((uint64_t)generation<<25);
}

// Each authorization has a private listening endpoint owned by the GUI.
// No command is sent until a privileged peer connects.
static inline int MPControlSocket(const char *path, int server) {
  struct sockaddr_un addr = {.sun_family = AF_UNIX};
  if (strlcpy(addr.sun_path, path, sizeof(addr.sun_path)) >= sizeof(addr.sun_path))
    return -1;
  addr.sun_len = sizeof(addr);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  if (!fcntl(fd, F_SETFD, FD_CLOEXEC) &&
      (server ? (!bind(fd, (struct sockaddr *)&addr, sizeof(addr)) &&
                 !listen(fd, 1) && !fcntl(fd, F_SETFL, O_NONBLOCK))
              : !connect(fd, (struct sockaddr *)&addr, sizeof(addr))))
    return fd;
  close(fd);
  return -1;
}

static inline int MPAcceptHelper(int server) {
  int peer = accept(server, NULL, NULL);
  if (peer < 0) return errno == EAGAIN ? -2 : -1;
  uid_t uid;
  gid_t gid;
  if (getpeereid(peer, &uid, &gid) || uid != 0 ||
      fcntl(peer, F_SETFD, FD_CLOEXEC) || fcntl(peer, F_SETFL, O_NONBLOCK) ||
      fcntl(peer, F_SETNOSIGPIPE, 1)) {
    close(peer);
    return -1;
  }
  return peer;
}
