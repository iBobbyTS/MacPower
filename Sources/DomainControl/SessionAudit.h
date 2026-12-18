#pragma once
#include <sys/stat.h>
#include <sys/time.h>
#include <stdarg.h>
#include <stdio.h>
#include <fcntl.h>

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
static bool recordEvent(bool sync, const char *format, ...) __attribute__((format(printf,2,3)));
static bool recordEvent(bool sync, const char *format, ...) {
  char line[512];
  struct timeval tv;
  gettimeofday(&tv,NULL);
  int start=snprintf(line,sizeof line,"%lld.%06d %llu ",(long long)tv.tv_sec,
                     (int)tv.tv_usec,clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
  va_list args;
  va_start(args,format);
  int len=vsnprintf(line+start,sizeof line-start,format,args);
  va_end(args);
  if (len<0 || start+len+1 >= (int)sizeof line) return false;
  len+=start;
  line[len++]='\n';
  if (used+len > 8*1024*1024) {
    page ^= 1;
    if (ftruncate(auditFD[page],0)) return false;
    used=0;
  }
  used+=len;
  int fd=auditFD[page];
  return write(fd,line,len)==len && (!sync || fcntl(fd,F_FULLFSYNC)==0);
}
