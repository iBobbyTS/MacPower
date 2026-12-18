// Observe the workload transition from the panic report without a PMGR writer.
// A residency delta describes the past. It never authorizes a frequency write.
#import "LocalTelemetry.h"
#import "SystemSnapshot.h"
#include <sys/sysctl.h>
#include <stdatomic.h>
#include <unistd.h>
#include <time.h>
#include <pthread.h>

static atomic_int workers;
static double uptime(void) {
  return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}
static void *work(void *ctx) {
  int index = *(int *)ctx;
  uint64_t state = 123 + index;
  for (;;) {
    int count = workers;
    if (count < 0) return NULL;
    if (count <= index) { usleep(20000); continue; }
    for (int k = 0; k < 65536; k++)
      state = (state ^ (state >> 17)) * 6364136223846793005ULL + 1;
    __asm__ volatile("" : "+r"(state));
  }
}
static BOOL valid(NSDictionary *s) {
  for (NSString *key in @[@"P0Fixed", @"P1Fixed", @"EFixed"])
    if (s[key] && ![s[key] isEqual:@0]) return NO;
  return [s[@"source"] isEqual:@"AC"] && [s[@"lidClosed"] isEqual:@0] &&
    [s[@"thermal"] isEqual:@0] && ![s[@"thermalWarning"] intValue] &&
    ![s[@"batteryFailure"] boolValue] && s[@"batteryMaxC"] &&
    [s[@"batteryMaxC"] doubleValue] < 42 && s[@"cpuVisiblePeakC"] &&
    [s[@"cpuVisiblePeakC"] doubleValue] < 105 && [s[@"cpuMeanC"] doubleValue] < 90 &&
    s[@"fan0RPM"] && s[@"fan1RPM"] && s[@"P0"] && s[@"P1"] && s[@"cpuW"] && s[@"systemW"];
}
int main(int argc, const char **argv) {
  @autoreleasepool {
    if (argc != 2 || strcmp(argv[1], "--observe") || !geteuid()) return 64;
    char model[64]={}, build[64]={};
    size_t a=sizeof model,b=sizeof build;
    if (sysctlbyname("hw.model",model,&a,NULL,0) ||
        sysctlbyname("kern.osversion",build,&b,NULL,0) ||
        ![MPLocalTelemetry supportsModel:@(model) build:@(build)]) return 65;
    MPLocalTelemetry *meter = [MPLocalTelemetry new];
    [meter snapshot];
    pthread_t pool[8];
    int ids[8];
    alarm(36);
    for (int i=0;i<8;i++) {
      ids[i]=i;
      if (pthread_create(&pool[i], NULL, work, &ids[i])) return 66;
    }
    const int load[]={0,1,4,8,0,0,1,4,8,0,0};
    const int seconds[]={2,2,2,2,2,4,3,3,3,3,3};
    int rc=0;
    for (int j=0;j<11 && !rc;j++) {
      double start=uptime();
      workers=load[j];
      do { @autoreleasepool {
        usleep(26000);
        double before=uptime();
        NSMutableDictionary *s=[[meter snapshot] mutableCopy];
        MPReadSystemSnapshot(s);
        NSMutableDictionary *row=[NSMutableDictionary dictionary];
        for (NSString *k in @[@"P0",@"P1",@"cpuW",@"systemW",@"cpuVisiblePeakC",
          @"cpuMeanC",@"validSensors",@"fan0RPM",@"fan1RPM",@"thermal",@"batteryMaxC",
          @"P0Fixed",@"P1Fixed",@"EFixed",@"residencyWindowS",@"energyWindowS"])
          row[k]=s[k];
        row[@"phase"]=@(j); row[@"workers"]=@(load[j]);
        row[@"start"]=@(start); row[@"before"]=@(before); row[@"end"]=@(uptime());
        row[@"ok"]=@(valid(s));
        NSData *data=[NSJSONSerialization dataWithJSONObject:row options:0 error:nil];
        if (!data || fwrite(data.bytes,1,data.length,stdout)!=data.length ||
            putchar('\n')==EOF || fflush(stdout)) rc=74;
        if (!valid(s)) rc=67;
      }} while (!rc && uptime()-start < seconds[j]);
    }
    workers=-1;
    for (int i=0;i<8;i++) pthread_join(pool[i],NULL);
    return rc;
  }
}
