#pragma once
#include <sys/stat.h>
#include <sys/time.h>
#include <stdarg.h>
#include <stdio.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <pthread.h>

// Never follow or reopen a user-supplied file as root. Only the two fresh,
// exclusive descriptors created here may be recycled during this session.
static int auditFD[2] = {-1,-1};
static int page;
static off_t used;
static bool openAudit(const char *path, uid_t uid) {
  int dir = open(path, O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC|O_RDONLY);
  struct stat st;
  if (dir < 0 || fstat(dir,&st) || st.st_uid != uid || (st.st_mode & 077)) return false;
  for (int i=0;i<2;i++) {
    char name[96];
    snprintf(name,sizeof name,"follow-%lld-%d-%d.log",(long long)time(NULL),getpid(),i);
    int fd = openat(dir,name,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_APPEND|O_CLOEXEC,0600);
    if (fd<0 || fchown(fd,uid,(gid_t)-1) || fchmod(fd,0600)) return false;
    auditFD[i]=fd;
  }
  close(dir);
  return true;
}
// One producer (worker, then supervisor after waitpid), one writer in the
// supervisor. Neither the heartbeat nor rollback waits on filesystem I/O.
enum { auditCapacity=2048 };
typedef struct { char line[512]; int len; bool sync; } AuditEntry;
typedef struct {
  atomic_uint head, tail;
  atomic_bool failed, closing;
  _Atomic uint64_t writeMax, syncMax;
  AuditEntry entries[auditCapacity];
} AuditQueue;
static AuditQueue *auditQueue;
static bool appendAudit(const AuditEntry *entry) {
  if (used+entry->len > 8*1024*1024) {
    page ^= 1;
    if (ftruncate(auditFD[page],0)) return false;
    used=0;
  }
  used+=entry->len;
  return write(auditFD[page],entry->line,entry->len)==entry->len;
}
static uint64_t auditTime(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static void *writeAudit(void *context) {
  AuditQueue *q=context;
  uint64_t lastSync=0;
  unsigned dirty=0;
  for (;;) {
    bool closing=q->closing;
    unsigned end=q->head;
    while (q->tail!=end) {
      AuditEntry *entry=&q->entries[q->tail%auditCapacity];
      uint64_t start=auditTime();
      if (!appendAudit(entry)) { q->failed=true; return NULL; }
      uint64_t took=auditTime()-start;
      if (took>q->writeMax) q->writeMax=took;
      if (entry->sync) dirty|=1u<<page;
      q->tail++;
    }
    if (dirty && (closing || auditTime()-lastSync>=250000000)) {
      for (int i=0;i<2;i++) if (dirty&(1u<<i)) {
        uint64_t start=auditTime();
        if (fcntl(auditFD[i],F_FULLFSYNC)) { q->failed=true; return NULL; }
        uint64_t took=auditTime()-start;
        if (took>q->syncMax) q->syncMax=took;
      }
      dirty=0;
      lastSync=auditTime();
    }
    if (closing) return NULL;
    nanosleep(&(struct timespec){.tv_nsec=20000000},NULL);
  }
}
static bool recordEvent(bool sync, const char *format, ...) __attribute__((format(printf,2,3)));
static bool recordEvent(bool sync, const char *format, ...) {
  AuditEntry entry;
  char *line=entry.line;
  struct timeval tv;
  gettimeofday(&tv,NULL);
  int start=snprintf(line,sizeof entry.line,"%lld.%06d %llu ",(long long)tv.tv_sec,
                     (int)tv.tv_usec,clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
  va_list args;
  va_start(args,format);
  int len=vsnprintf(line+start,sizeof entry.line-start,format,args);
  va_end(args);
  if (len<0 || start+len+1 >= (int)sizeof entry.line) return false;
  len+=start;
  line[len++]='\n';
  entry.len=len;
  entry.sync=sync;
  if (!auditQueue) return appendAudit(&entry) && (!sync || fcntl(auditFD[page],F_FULLFSYNC)==0);
  unsigned head=auditQueue->head;
  if (auditQueue->failed || head-auditQueue->tail>=auditCapacity) {
    auditQueue->failed=true;
    return false;
  }
  AuditEntry *slot=&auditQueue->entries[head%auditCapacity];
  memcpy(slot->line,entry.line,len);
  slot->len=len;
  slot->sync=sync;
  auditQueue->head=head+1;
  return true;
}
