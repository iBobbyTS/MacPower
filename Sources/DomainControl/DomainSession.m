#import "AGXAccess.h"
#import "LocalTelemetry.h"
#import "SystemSnapshot.h"
#import "ControlSocket.h"
#include <poll.h>
#include <limits.h>
#include <sys/wait.h>
#include <sys/mman.h>
#include "SessionAudit.h"
#include "FactoryTrace.h"

typedef struct { int p0, p1, e, gpu; } Targets;
static const Targets stock = {0, 0, 0, baseline};
static io_service_t pm;
static NSString *const keys[] = {
  @"ApplePMGRPCPUFixedFreq", @"ApplePMGRPCPU1FixedFreq", @"ApplePMGRECPUFixedFreq"
};
static bool unpublished[3], published[3];
static int readCPU(int i) {
  id n = CFBridgingRelease(IORegistryEntryCreateCFProperty(
      pm, (__bridge CFStringRef)keys[i], NULL, 0));
  if (!n) {
    if (unpublished[i]) return 0;
    if (published[i]) return -1;
    // Fresh boots may not publish automatic requests. Verify service access
    // and true absence separately. Never turn a failed property read into 0.
    CFMutableDictionaryRef properties=NULL;
    if (IORegistryEntryCreateCFProperties(pm,&properties,NULL,0)!=KERN_SUCCESS || !properties) return -1;
    NSDictionary *all=CFBridgingRelease(properties);
    if (all[keys[i]]) return -1;
    unpublished[i]=true;
    return 0;
  }
  unpublished[i]=false;
  published[i]=true;
  if (![n isKindOfClass:NSNumber.class] || [n longLongValue] < 0 ||
      [n longLongValue] > INT_MAX) return -2;
  return [n intValue];
}
static Targets current(void) {
  return (Targets){readCPU(0), readCPU(1), readCPU(2), number(@"MaxGPUAbsolutePower")};
}
static BOOL equal(Targets a, Targets b) {
  return a.p0 == b.p0 && a.p1 == b.p1 && a.e == b.e && a.gpu == b.gpu;
}
// CPU requests have separate slots. GPU shares its readback with the factory.
static BOOL cpuMatches(Targets value, Targets expected) {
  value.gpu=expected.gpu;
  return equal(value,expected);
}
static BOOL allowed(uint64_t p, uint64_t e, uint64_t gpu) {
  NSArray *efficiency = [MPLocalTelemetry clusterFrequencies:NO];
  return (!p || [[MPLocalTelemetry clusterFrequencies:YES] containsObject:@(p)]) &&
         (!e || ([efficiency containsObject:@(e)] && ![efficiency.lastObject isEqual:@(e)])) &&
         MPGPUAllowed(gpu);
}
static bool cpuTarget(Targets t) {
  return t.p0 || t.p1 || t.e;
}
static int platformStatus(View v, bool cpu) {
  if (!clearState(v, v.target)) return v.pressure ? MPPlatformPressure : 16;
  NSMutableDictionary *s = [NSMutableDictionary dictionary];
  MPReadSystemSnapshot(s);
  // The two snapshots can straddle a cable change. Validate each source
  // independently. clearState already checks the first reading.
  BOOL supply = [s[@"source"] isEqual:@"AC"] ||
      (allowBattery && [s[@"source"] isEqual:@"battery"]);
  if (!supply || ![s[@"batteryPresent"] isEqual:@YES] ||
      [s[@"lowBatteryWarning"] intValue] >= 2 || [s[@"batteryFailure"] boolValue]) return 16;
  if ([s[@"thermalWarning"] intValue] || [s[@"thermal"] intValue]) return MPPlatformPressure;
  if (cpu && ((s[@"speedLimitPct"] && [s[@"speedLimitPct"] intValue] < 100) ||
              (s[@"schedulerLimitPct"] && [s[@"schedulerLimitPct"] intValue] < 100) ||
              (s[@"availableCPUs"] && [s[@"availableCPUs"] intValue] < 14))) return MPPlatformPressure;
  return 0;
}
static int checkTargets(Targets expected, bool cpu) {
  if (!cpuMatches(current(),expected)) return 18;
  View v=view();
  if (v.target<=0) return 18;
  return platformStatus(v,cpu);
}
static int check(Targets expected) {
  return checkTargets(expected,cpuTarget(expected));
}



// The parent owns recovery after worker death. An in-flight write can leave
// either the old or new value. Never claim an unrelated third value.
typedef struct {
  _Atomic uint64_t tick, pair[4];
  atomic_bool hold, touched, running;
  AuditQueue log;
  atomic_int phase;
  atomic_bool ending;
  GPUStream gpuEvents;
  atomic_int gpuBase;
  _Atomic uint64_t gpuStart, gpuEnd;
} Shared;
static Shared *shared;
enum { MPStarting, MPLoop, MPHealth, MPPrepare, MPPlan, MPReadback, MPGate,
       MPWrite, MPAck, MPGPU, MPRelease, MPFinish };
static const char *const phaseNames[]={"start","poll","health","prepare","audit","readback",
                                     "gate","cpu_write","cpu_ack","gpu","return","finish"};
static uint64_t missedAge;
static int missedPhase;
static pid_t supervisor;
static uint64_t heldAt, lastHealth, deadline;
static int64_t sleepBase;
static int channel=-1;
static uint64_t stamp(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }
static int64_t sleepOffset(void) { return (int64_t)stamp()-(int64_t)ns(); }
// A peer closing during preflight or logging must stop before the write,
// just like EOF in poll. Keep actual deadline and supervisor errors distinct.
enum { clientClosed = -2 };
static bool connected(void) {
  if (channel<0) return true;
  struct pollfd p={.fd=channel,.events=POLLIN};
  if (poll(&p,1,0)<0 || (p.revents&(POLLHUP|POLLERR|POLLNVAL))) return false;
  if (p.revents&POLLIN) {
    char byte;
    if (recv(channel,&byte,1,MSG_PEEK|MSG_DONTWAIT)<=0) return false;
  }
  return true;
}
// Only the worker uses this evidence. Never publish a synthetic trace event.
// Discard the first delta spanning setHold. All later windows must be contiguous
// and show running CPUs and active, non-DOWN residency on every cluster.
static uint64_t verifiedSince, previousWindow;
static bool heldSnapshot;
static void resetSnapshot(void) {
  previousWindow=verifiedSince=0;
  heldSnapshot=false;
}
static void observeOnlineWindow(uint64_t now, bool complete) {
  if (armed || online!=topologyUnknown) return;
  if (!previousWindow || now<=previousWindow || now-previousWindow>=240000000 || !complete) {
    verifiedSince=0;
    heldSnapshot=false;
  } else {
    if (!verifiedSince) verifiedSince=now;
    heldSnapshot=now-verifiedSince>=2000000000ULL;
  }
  previousWindow=now;
}
static bool confirmedOnline(void) {
  unsigned mask=online;
  return mask==7 || (mask==topologyUnknown && heldSnapshot);
}
// A missed freshness deadline always tears down this worker. Only an isolated
// timeout can be considered for a new session after verified restoration.
static int healthTimeout(const char *phase, uint64_t age) {
  if (!recordEvent(false,"health_timeout phase=%s ageNS=%llu",phase,age)) return 44;
  if (!armed || !lastHealth || invalid || finished || !shared->hold || holdStatus()!=1 ||
      !confirmedOnline() || liveMask()!=16383 || llabs(sleepOffset()-sleepBase)>50000000) return 41;
  return 48;
}
static int gate(bool includeE) {
  if (quit || getppid()!=supervisor || stamp()>=deadline) return 23;
  if (!connected()) return clientClosed;
  if (invalid || finished || !armed || !shared->hold || holdStatus()!=1 ||
      !confirmedOnline() || liveMask()!=16383 || llabs(sleepOffset()-sleepBase)>50000000) return 41;
  uint64_t age=stamp()-lastHealth;
  if (age>=240000000) return healthTimeout("write",age);
  for (int i=0;i<(includeE?3:2);i++)
    if (!fresh(selected[i],heldAt,ticks())) return 43;
  return 0;
}
static uint64_t transaction(int old,int next) {
  return ((uint64_t)(uint32_t)old<<32)|(uint32_t)next;
}
static bool owns(uint64_t pair,int value) {
  return pair && ((unsigned)value==(uint32_t)pair || (unsigned)value==(pair>>32));
}
static bool writeCPU(int i,int value) {
#ifdef MP_DOMAIN_MOCK
  return IORegistryEntrySetCFProperties(pm,(__bridge CFDictionaryRef)@{keys[i]:@(value)})==KERN_SUCCESS;
#else
  return IORegistryEntrySetCFProperty(pm,(__bridge CFStringRef)keys[i],
                                      (__bridge CFNumberRef)@(value))==KERN_SUCCESS;
#endif
}
#include "GPUFollow.h"
static int apply(Targets *owned, Targets next) {
  if (next.p0!=next.p1 || !allowed(next.p0,next.e,next.gpu)) return 24;
  int *fields[]={&owned->p0,&owned->p1,&owned->e};
  for (int i=0;i<3;i++) {
    int old=*fields[i], cap=i==2 ? next.e : next.p0;
    uint64_t event=selected[i];
    int target=boundedMHz(i,event,cap);
    if (target<0) return 43;
    if (old==target) continue;
    if (!cpuMatches(current(),*owned)) return 18;
    int source=event ? (int)(i==2 ? mpEfficiencyMHz : mpPerformanceMHz)[event&31] : 0;
    shared->phase=MPPlan;
    if (!recordEvent(true,"plan domain=%d old=%d target=%d cap=%d native=%d eventTicks=%llu mask=%u",
               i,old,target,cap,source,event>>5,(unsigned)online)) return 44;
    shared->phase=MPReadback;
    if (!cpuMatches(current(),*owned)) return 18;
    shared->phase=MPGate;
    if (quit || stamp()>=deadline) return 23;
    if (!connected()) return clientClosed;
    if (target) {
      int rc=gate(next.e!=0);
      if (rc) return rc;
      // Planning can span a factory change. Drop stale plans, including
      // upward transitions. The next cycle computes directly from CLPC.
      if (boundedMHz(i,selected[i],cap)!=target) {
        if (!recordEvent(false,"skip stale domain=%d target=%d",i,target)) return 44;
        continue;
      }
      if (holdStatus()!=1 || liveMask()!=16383 || !confirmedOnline() || invalid || finished) return 41;
      if (boundedMHz(i,selected[i],cap)!=target) continue;
    }
    if (target) unpublished[i]=false;
    shared->pair[i]=transaction(old,target);
    shared->touched=true;
    uint64_t before=stamp();
    shared->phase=MPWrite;
    int rc=writeCPU(i,target)?0:13;
    shared->phase=MPAck;
    int ack=readCPU(i);
    uint64_t elapsed=stamp()-before;
    if (ack==target) {
      *fields[i]=target;
      shared->pair[i]=target ? transaction(target,target) : 0;
    }
    if (!recordEvent(false,"ack domain=%d sent=%d actual=%d rc=%d ns=%llu",i,target,ack,rc,elapsed)) return 44;
    if (rc || ack!=target || elapsed>180000000) return 13;
  }
  shared->phase=MPGPU;
  return gpuFollow(owned,next.gpu);
}
static bool returned(Targets t) {
  return cpuMatches(t,stock) && !shared->pair[3] && t.gpu>0;
}
static bool releaseOwned(void) {
  shared->phase=MPRelease;
  armed=false;
  gpuRequested=false;
  resetSnapshot();
  for (int attempt=0;attempt<6;attempt++) {
    for (int i=0;i<3;i++) {
      uint64_t pair=shared->pair[i];
      if (!pair) continue;
      int value=readCPU(i);
      if (value<0) continue;
      if (value && !owns(pair,value)) {
        recordEvent(false,"external domain=%d value=%d",i,value);
        shared->pair[i]=0;
        continue;
      }
      if (value) {
        recordEvent(true,"clear domain=%d value=%d",i,value);
        if (readCPU(i)==value) writeCPU(i,0);
      }
      int ack=readCPU(i);
      recordEvent(false,"clear_ack domain=%d actual=%d",i,ack);
      if (!ack) shared->pair[i]=0;
    }
    releaseGPU();
    usleep(65000);
    if (!shared->pair[0] && !shared->pair[1] && !shared->pair[2] && !shared->pair[3]) break;
  }
  Targets t=current();
  bool cpuClear=!shared->pair[0] && !shared->pair[1] && !shared->pair[2];
  if (shared->hold && cpuClear && t.p0>=0 && t.p1>=0 && t.e>=0) {
    for (int n=0;n<3 && shared->hold;n++) {
      int v=holdStatus();
      recordEvent(true,"release_hold prior=%d cpu=%d,%d,%d",v,t.p0,t.p1,t.e);
      if (v==1) setHold(0);
      if (holdStatus()==0) shared->hold=false;
      else usleep(40000);
    }
  }
  Targets after=current();
  int final=holdStatus();
  recordEvent(true,"restored hold=%d cpu=%d,%d,%d gpu=%d",final,after.p0,after.p1,after.e,after.gpu);
  gpuPhase=MPGPUReleased;
  loggedCap=baseline;
  return !shared->hold && final==0 && returned(t) && returned(after);
}

#ifndef MP_DOMAIN_MOCK
static double meanLimit, peakLimit;
static int batteryLimit, lidGuard;
static bool parseLimit(const char *text, int min, int max, int *result) {
  char *end=NULL;
  long v=strtol(text,&end,10);
  if (end==text || *end || (v && (v<min || v>max))) return false;
  *result=(int)v;
  return true;
}
#endif
static bool prepareTrace, observeReturns;
static bool gpuReadyForCPU;
// Preflight is distinct from a running CPU cap. A known, brief GPU gap may
// preserve an existing GPU cap, but cannot authorize the first CPU write.
static void observePreflightGPU(NSDictionary *gpu) {
  gpuReadyForCPU=[gpu[@"gpuSensorCount"] isEqual:@44] && gpu[@"gpuMeanC"] && gpu[@"gpuPeakC"];
}
// Fail closed for the CPU probes, lid and enabled battery limit used here.
// Power feedback and the optional low-fan rule belong to the application.
static bool requiredSensors(NSDictionary *s, int lid, int battery) {
  return (!lid || [s[@"lidClosed"] isEqual:@0]) && s[@"cpuVisiblePeakC"] &&
     (!battery || (s[@"batteryMaxC"] && [s[@"batteryMaxC"] doubleValue]<battery));
}
static MPLocalTelemetry *meter;
static unsigned clean;
static double firstMean;
static bool refreshed;
// Consecutive reads of a single cached SMC frame are not a recovery.
static void observeTemperature(bool full, bool active, double mean) {
  if (!full) {
    firstMean=0;
    refreshed=false;
  } else if (!firstMean) firstMean=mean;
  else if (mean!=firstMean) refreshed=true;
  clean=full && active ? clean+1 : 0;
}
static uint64_t lastReport;
// A residency delta alone never authorizes a write.
static int health(Targets owned, bool cpu) {
  int rc=checkTargets(owned,cpu);
  if (rc) return rc;
  if (!shared->hold) return 0;
#ifndef MP_DOMAIN_MOCK
  uint64_t start=stamp();
  NSDictionary *s=[meter snapshot];
  if (prepareTrace && !armed) observePreflightGPU([meter gpuTemperatures]);
  bool valid=requiredSensors(s,lidGuard,batteryLimit);
  bool full=[s[@"validSensors"] intValue]==112 && s[@"cpuMeanC"] && s[@"cpuPeakC"];
  bool hot=(peakLimit && [s[@"cpuVisiblePeakC"] doubleValue]>=peakLimit) ||
           (meanLimit && [s[@"cpuMeanC"] doubleValue]>=meanLimit);
  bool active=true, residency=true;
  for (NSString *name in @[@"P0",@"P1",@"E"]) {
    NSDictionary *p=s[name];
    bool efficiency=[name isEqual:@"E"];
    if (![p[@"downTicks"] isEqual:@0] || [p[@"maxMHz"] intValue]>(efficiency?2592:4512)) residency=false;
    if (!efficiency && ![p[@"active"] doubleValue]) active=false;
  }
  full=full && residency;
  if (!armed && online==topologyUnknown) {
    observeOnlineWindow(start,full && active && [s[@"E"][@"active"] doubleValue]>0 &&
                        holdStatus()==1 && liveMask()==16383);
  }
  if (start-lastReport>=1000000000 || !valid || hot || !full) {
    if (!recordEvent(false,"sensors full=%d valid=%d count=%d peak=%.1f mean=%.1f battery=%.1f rpm=%.0f,%.0f down=%lld,%lld,%lld",
      full,valid,[s[@"validSensors"] intValue],[s[@"cpuVisiblePeakC"] doubleValue],
      [s[@"cpuMeanC"] doubleValue],[s[@"batteryMaxC"] doubleValue],
      [s[@"fan0RPM"] doubleValue],[s[@"fan1RPM"] doubleValue],
      [s[@"P0"][@"downTicks"] longLongValue],[s[@"P1"][@"downTicks"] longLongValue],[s[@"E"][@"downTicks"] longLongValue])) return 44;
    lastReport=start;
  }
  if (!valid) return 42;
  uint64_t elapsed=stamp()-start;
  if (elapsed>=240000000) {
    if (!armed || !full || hot) return 42;
    return healthTimeout("snapshot",elapsed);
  }
  // Every path below still ends the worker and verifies restoration. Only a
  // known, isolated sensor gap or temperature limit can allow a later session.
  if (armed && !full) {
    bool gap=residency && [s[@"cpuKnownGap"] boolValue] && s[@"cpuReferenceC"] &&
      [s[@"validSensors"] intValue]+[s[@"cpuUnavailableTp"] intValue]==112;
    return gap && !hot && !invalid ? 47 : 42;
  }
  if (hot) return full && !invalid ? 46 : 42;
  observeTemperature(full,active,[s[@"cpuMeanC"] doubleValue]);
  lastHealth=start;
#else
  (void)meter; (void)lastReport;
  clean++; lastHealth=stamp();
#endif
  return 0;
}
// Passive tracing can start with the user's automatic session. It never enables
// hold or writes requests. All active preflight checks still run after demand.
static int startTrace(void) {
  if (!origin) {
#ifndef MP_DOMAIN_MOCK
    if (beginTrace()) { origin=0; return 40; }
    meter=[MPLocalTelemetry new];
    [meter snapshot];
#else
    origin=ticks();
#endif
    if (!recordEvent(true,"trace started")) return 44;
  }
  return 0;
}
static int prepareCPU(Targets owned, bool includeE) {
  if (invalid || finished) return 41;
  int traceResult=startTrace();
  if (traceResult) return traceResult;
  if (!shared->hold) {
    // Under sustained load there may be no transition since trace start.
    // Only an unknown mask may start the alternative, write-free preflight.
    unsigned mask=online;
    if (ticks()-origin<108000000ULL || (mask!=7 && mask!=topologyUnknown) ||
        liveMask()!=16383) return 0;
    if (holdStatus()!=0 || !cpuMatches(current(),owned)) return 18;
    if (!recordEvent(true,"acquire_hold")) return 44;
    if (quit || getppid()!=supervisor || stamp()>=deadline || holdStatus()!=0) return 41;
    if (!connected()) return clientClosed;
    shared->hold=true;
    int rc=setHold(1);
    if (rc) shared->hold=false;
    heldAt=ticks();
    resetSnapshot();
    gpuReadyForCPU=false;
    observeTemperature(false,false,0);
    lastHealth=0;
    if (!recordEvent(true,"acquired rc=%d hold=%d",rc,holdStatus())) return 44;
    if (rc || holdStatus()!=1) return 41;
    return 0;
  }
  if (holdStatus()!=1) return 41;
  if (!armed) {
    uint64_t age=ticks()-heldAt;
    if (age>117600000ULL) {
      recordEvent(false,"preflight_timeout online=%u running=%u clean=%u refreshed=%d fresh=%d,%d",
        (unsigned)online,liveMask(),clean,refreshed,fresh(selected[0],heldAt,ticks()),fresh(selected[1],heldAt,ticks()));
      return 45;
    }
    if (age<69600000ULL || clean<5 || !refreshed || (prepareTrace && !gpuReadyForCPU) ||
        !confirmedOnline() || liveMask()!=16383 ||
        !fresh(selected[0],heldAt,ticks()) || !fresh(selected[1],heldAt,ticks()) ||
        (includeE && !fresh(selected[2],heldAt,ticks()))) return 0;
    armed=true;
    if (!recordEvent(true,"armed mask=%u gpuComplete=%d proof=%s",(unsigned)online,gpuReadyForCPU,
                     online==topologyUnknown?"held-residency":"event")) return 44;
  }
  return gate(includeE);
}
// Keep only the uninterrupted event subscription across a local thermal
// handback. The last all-online transition may precede the entire workload.
// Never synthesize an online mask from utilization or carry over a CPU cap.
typedef struct {
  Targets goal;
  uint64_t returnedAt;
  unsigned pressureGeneration, lastPressure;
  bool returnedCPU, pressure;
} DomainCycle;

static bool needsCPU(Targets goal) {
  return cpuTarget(goal) || armed || shared->hold;
}
static bool blockedDuringReturn(const DomainCycle *cycle) {
  return cycle->pressure;
}
static int observationHealth(DomainCycle *cycle) {
  if (invalid || finished || !origin || armed || shared->hold || holdStatus()!=0) return 41;
  if (shared->pair[3]) return 18;
  int rc=checkTargets(stock,cycle->returnedCPU);
  // The observer has no live requests. A second, brief thermal event must
  // invalidate cooling evidence even if it clears between two heartbeats.
  if (rc && rc!=MPPlatformPressure) return rc;
  if (rc && !cycle->pressure) cycle->pressureGeneration++;
  cycle->pressure=rc!=0;
  return 0;
}
static int enterObservation(int fd,DomainCycle *cycle,Targets *owned,int cause) {
  if (!observeReturns || !prepareTrace ||
      (cause && cause!=46 && cause!=47 && cause!=MPFactoryRestricted)) return 24;
  if (cycle->returnedAt) return observationHealth(cycle);
  cycle->returnedCPU=cycle->returnedCPU || needsCPU(cycle->goal);
  cycle->goal=stock;
  if (!releaseOwned()) return 22;
  *owned=stock;
  lastHealth=0;
  gpuReadyForCPU=false;
  observeTemperature(false,false,0);
  int rc=observationHealth(cycle);
  if (rc) return rc;
  if (blockedDuringReturn(cycle)) cause=MPFactoryRestricted;
  uint64_t receipt[2]={stamp(),(uint64_t)cause};
  if (!recordEvent(true,"observing returnNS=%llu cause=%d online=%u",receipt[0],cause,(unsigned)online)) return 44;
  // A user may cancel while the hardware is being restored. As with EOF
  // during poll, exit normally only after the stock checks above succeeded.
  ssize_t sent=send(fd,receipt,sizeof receipt,MSG_DONTWAIT);
  if (sent!=sizeof receipt) {
    int error=sent<0 ? errno : 0;
    bool closed=error==EPIPE || error==ECONNRESET || error==ENOTCONN;
    if (!recordEvent(true,"receipt_unsent closed=%d bytes=%zd errno=%d",closed,sent,error)) return 44;
    return closed ? clientClosed : 24;
  }
  cycle->returnedAt=receipt[0];
  return 0;
}
static int receiveGoal(int fd,DomainCycle *cycle,Targets *owned,const uint64_t frame[4]) {
  if (frame[3]) {
    if (!allowed(frame[1],frame[2],frame[3])) return 24;
    // Before the app has processed the receipt a regular frame may already
    // be in flight. It cannot reopen the gate or survive until resumption.
    if (!cycle->returnedAt)
      cycle->goal=(Targets){(int)frame[1],(int)frame[1],(int)frame[2],(int)frame[3]};
    return 0;
  }
  if (!observeReturns || !prepareTrace) return 24;
  if (frame[1]==MPDomainPause && !frame[2]) return enterObservation(fd,cycle,owned,0);
  bool cooling=frame[1]==MPDomainResumeCooling;
  if ((!cooling && frame[1]!=MPDomainResume) || !cycle->returnedAt || frame[2]!=cycle->returnedAt ||
      frame[0]<=cycle->returnedAt || !equal(*owned,stock)) return 24;
  int rc=observationHealth(cycle);
  if (rc) return rc;
  // Only platform pressure invalidates the observation. Per-cluster
  // ceilings are re-read for every CPU plan, including the first one.
  if (blockedDuringReturn(cycle) || cycle->pressureGeneration!=cycle->lastPressure) {
    cycle->returnedAt=0;
    return enterObservation(fd,cycle,owned,MPFactoryRestricted);
  }
  if (!recordEvent(true,"resume returnNS=%llu online=%u cooling=%d",cycle->returnedAt,(unsigned)online,cooling)) return 44;
  cycle->returnedAt=0;
  cycle->returnedCPU=false;
  cycle->pressureGeneration=0;
  cycle->goal=stock;
  return 0;
}
enum { healthIntervalNS=90000000 };
// A slow driver call can consume the whole interval. Still poll for EOF
// and commands, but do not add a blocking wait before overdue safety checks.
static int pollDelay(bool cpu, uint64_t sinceCheck) {
  if (!cpu) return 100;
  return sinceCheck>=healthIntervalNS ? 0 : 20;
}
static int sendFeedback(int fd,uint64_t sample,DomainCycle *cycle) {
  cycle->lastPressure=cycle->pressureGeneration;
  unsigned generation=cycle->returnedAt ? cycle->pressureGeneration : limitGeneration;
  uint64_t words[2]={sample,MPFeedbackWord(cycle->goal.gpu,gpuPhase,cycle->pressure,generation)};
  ssize_t n=send(fd,words,sizeof words,MSG_DONTWAIT);
  if (n==sizeof words) return 0;
  if (n<0 && (errno==EPIPE || errno==ECONNRESET || errno==ENOTCONN)) return clientClosed;
  return 24;
}
static int runControl(DomainCycle cycle,Targets *owned,uint64_t now,uint64_t *checked,
                      bool ready,bool gpuOnlyWake) {
  if (invalid || finished) return 41;
  const bool cpu=needsCPU(cycle.goal);
  refreshRestriction();
  if (ready || (shared->hold && !lastHealth) || now-*checked>=healthIntervalNS) {
    if (armed && now-lastHealth>=240000000) return healthTimeout("loop",now-lastHealth);
    shared->phase=MPHealth;
    int rc=health(*owned,cpu);
    if (rc) return rc;
    *checked=now;
  }
  const Targets goal=cycle.goal;
  if (gpuOnlyWake) { shared->phase=MPGPU; return gpuFollow(owned,goal.gpu); }
  Targets next=goal;
  if (goal.p0 || goal.e) {
    shared->phase=MPPrepare;
    int rc=prepareCPU(*owned,goal.e!=0);
    if (rc) return rc;
    if (!armed) next.p0=next.p1=next.e=0;
  } else if (shared->hold) {
    if (!releaseOwned()) return 22;
    *owned=stock;
  }
  if (!connected()) return clientClosed;
  if (stamp()>=deadline) return 23;
  return apply(owned,next);
}
static int loop(int fd,uint64_t timeout,Targets *owned) {
  uint64_t last=0, checked=0, report=0, cpuVisit=0;
  deadline=stamp()+timeout;
  sleepBase=sleepOffset();
  channel=fd;
  DomainCycle cycle={.goal=stock};
  while (!quit) {
    @autoreleasepool {
      shared->phase=MPLoop;
      shared->tick=stamp();
      if (auditQueue && auditQueue->failed) return 44;
      struct pollfd p[]={{.fd=fd,.events=POLLIN},{.fd=gpuWake[0],.events=POLLIN}};
      bool cpu=cycle.goal.p0||cycle.goal.e;
      uint64_t pollAt=stamp();
      int delay=pollDelay(cpu,pollAt-checked);
      if (cpu && cpuVisit && pollAt-cpuVisit<20000000 && delay)
        delay=(int)((20000000-(pollAt-cpuVisit)+999999)/1000000);
      int n=poll(p,2,delay);
      if (n<0 && errno==EINTR) continue;
      if (n<0 || (p[0].revents&(POLLHUP|POLLERR|POLLNVAL))) break;
      bool ready=p[0].revents&POLLIN, wake=p[1].revents&POLLIN;
      if (wake) {
        char bytes[256];
        (void)read(gpuWake[0],bytes,sizeof bytes);
      }
      uint64_t now=stamp();
      if (now>=deadline || getppid()!=supervisor || llabs(sleepOffset()-sleepBase)>50000000) return 23;
      if (ready) {
        uint64_t frame[4];
        ssize_t count=read(fd,frame,sizeof frame);
        if (!count) break;
        if (count!=sizeof frame) return 24;
        if (frame[0]<=last || frame[0]>now || now-frame[0]>=timeout) return 23;
        last=frame[0];
        deadline=last+timeout;
        int rc=receiveGoal(fd,&cycle,owned,frame);
        if (rc==clientClosed) break;
        if (rc) return rc;
      }
      if (!last) continue;
      int rc;
      if (cycle.returnedAt) {
        rc=observationHealth(&cycle);
        if (!rc) refreshRestriction();
      } else {
        // Process high-rate GPU notifications without speeding up PMGR writes
        // or starving the 20 ms CPU loop and its independent health checks.
        bool gpuOnly=wake && !ready && (!cpu || (cpuVisit && now-cpuVisit<20000000));
        if (!gpuOnly) cpuVisit=now;
        rc=runControl(cycle,owned,now,&checked,ready,gpuOnly);
        if (observeReturns && (rc==46 || rc==47))
          rc=enterObservation(fd,&cycle,owned,rc);
      }
      if (!rc && ready) rc=sendFeedback(fd,last,&cycle);
      if (rc==clientClosed) break;
      if (rc) return rc;
      if (cycle.returnedAt) continue;
      const Targets goal=cycle.goal;
      if (now-report>=1000000000) {
        uint64_t a=selected[0],b=selected[1];
        if (!recordEvent(false,"control cap=%d native=%d,%d fixed=%d,%d,%d gpu=%d hold=%d online=%u lastPMGR=%u,%u eCap=%d eNative=%d ePMGR=%u",
              goal.p0,followMHz(a,4512),followMHz(b,4512),owned->p0,owned->p1,owned->e,
              owned->gpu,(int)shared->hold,(unsigned)online,(unsigned)observedMHz[0],(unsigned)observedMHz[1],goal.e,cappedMHz(2,selected[2],2592),(unsigned)observedMHz[2])) return 44;
        if (!recordEvent(false,"gpu_follow cap=%d phase=%u native=%d live=%d writes=%u lost=%u skipped=%u cpuLimited=%d generation=%u",
             goal.gpu,gpuPhase,(int)gpuStream->nativeMW,number(@"MaxGPUAbsolutePower"),
             gpuWrites,gpuLost,gpuSkipped,(int)restriction,(unsigned)limitGeneration)) return 44;
        report=now;
      }
    }
  }
  return 0;
}

static int supervise(pid_t child) {
  int status=0;
  for (;;) {
    pid_t rc=waitpid(child,&status,WNOHANG);
    if (rc==child) break;
    if (rc<0 && errno==EINTR) continue;
    if (rc<0) return 92;
    uint64_t beat=shared->tick, now=stamp();
    if (quit || now-beat>(shared->hold?600000000ULL:12000000000ULL)) {
      missedAge=now-beat;
      missedPhase=shared->phase;
      bool timeout=!quit && !shared->ending;
      kill(child,SIGTERM);
      usleep(90000);
      do { rc=waitpid(child,&status,WNOHANG); } while (rc<0 && errno==EINTR);
      if (rc==0) {
        kill(child,SIGKILL);
        do { rc=waitpid(child,&status,0); } while (rc<0 && errno==EINTR);
      }
      if (rc!=child) return 92;
      return timeout && !quit ? 80 : 23;
    }
    usleep(15000);
  }
  return WIFEXITED(status)?WEXITSTATUS(status):81;
}

#ifndef MP_DOMAIN_MOCK
static bool hardware(void) {
  mach_timebase_info_data_t tb;
  if (mach_timebase_info(&tb) || tb.numer!=125 || tb.denom!=3 ||
      connectGPU() || ![MPLocalTelemetry supportsModel:@"Mac16,5" build:@"26A434"] ||
      !match("machdep.cpu.brand_string","Apple M4 Max")) return false;
  pm=IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("AppleT6041PMGR"));
  return pm!=0;
}
static int run(int fd,int seconds) {
  if (!hardware()) return 65;
  Targets owned=stock;
  if (check(stock) || holdStatus()!=0) return 11;
  shared->running=true;
  // Subscribe as soon as the authenticated client connects. The first
  // heartbeat may otherwise come after the workload has already started.
  int rc=startTrace();
  if (!rc) rc=loop(fd,seconds*1000000000ULL,&owned);
  shared->ending=true;
  shared->phase=MPFinish;
  recordEvent(false,"stop reason=%d invalid=%d restriction=%d online=%u hold=%d",rc,
        (int)invalid,(int)restriction,(unsigned)online,holdStatus());
  if (shared->touched || shared->hold) releaseOwned();
  if (origin && session && !finished && endTrace) {
    endTrace(session,0);
    for (int n=0;n<50 && !finished;n++) usleep(10000);
    recordEvent(false,"trace_end finished=%d",(int)finished);
  }
  return rc;
}
static bool temperatureLimit(const char *text,int max,double *result) {
  int value;
  if (!parseLimit(text,40,max*1000000,&value)) return false;
  if (value>max && value<40000000) return false;
  *result=value>max ? value/1e6 : value;
  return true;
}
int main(int argc,char **argv) {
  if (argc!=11 || geteuid()!=0 || strlen(argv[5])!=1 || !strchr("01237",*argv[5])) return 64;
  if (!temperatureLimit(argv[7],115,&meanLimit) || !temperatureLimit(argv[8],125,&peakLimit) ||
      !parseLimit(argv[9],20,65,&batteryLimit) || !parseLimit(argv[10],1,1,&lidGuard)) return 64;
  allowBattery=(*argv[5]-'0')&1;
  prepareTrace=((*argv[5]-'0')&2)!=0;
  observeReturns=((*argv[5]-'0')&MPDomainObserveReturns)!=0;
  char *end=NULL;
  long pid=strtol(argv[2],&end,10);
  if (*end || pid<2 || pid>INT_MAX) return 64;
  long uid=strtol(argv[3],&end,10);
  if (*end || uid<=0 || uid>INT_MAX) return 64;
  long seconds=strtol(argv[4],&end,10);
  if (*end || seconds<3 || seconds>10) return 64;
  signal(SIGINT,stop); signal(SIGTERM,stop); signal(SIGHUP,stop); signal(SIGPIPE,SIG_IGN);
  int fd=MPControlSocket(argv[1],0);
  if (fd<0) return 30;
  uid_t client; gid_t group; pid_t peer=0; socklen_t size=sizeof(peer);
  if (getsockopt(fd,SOL_LOCAL,LOCAL_PEERPID,&peer,&size) || pid!=peer ||
      getpeereid(fd,&client,&group) || uid!=client) return 31;
  if (!freopen("/dev/null","w",stdout)) return 67;
  if (!openAudit(argv[6],client) || !recordEvent(true,"start uid=%u mean=%.6f peak=%.6f battery=%d lid=%d",
       client,meanLimit,peakLimit,batteryLimit,lidGuard)) return 44;
  shared=mmap(NULL,sizeof *shared,PROT_READ|PROT_WRITE,MAP_ANON|MAP_SHARED,-1,0);
  if (shared==MAP_FAILED) return 67;
  gpuStream=&shared->gpuEvents;
  shared->tick=stamp();
  supervisor=getpid();
  auditQueue=&shared->log;
  // Fork before starting Foundation, IOKit subscriptions or dispatch queues.
  pid_t child=fork();
  if (child<0) return 67;
  if (!child) {
    @autoreleasepool { int rc=run(fd,(int)seconds); _exit(rc); }
  }
  close(fd);
  pthread_t writer;
  bool started=pthread_create(&writer,NULL,writeAudit,auditQueue)==0;
  if (!started) auditQueue->failed=true;
  int reason=supervise(child);
  if (reason==92) return 92; // Do not recover concurrently with an unconfirmed worker.
  @autoreleasepool {
    bool ok=!shared->running;
    if (shared->running && hardware()) {
      for (int i=0;i<3;i++) {
        uint64_t pair=shared->pair[i];
        if (pair>>32) published[i]=true;
      }
      if (shared->hold || shared->pair[0] || shared->pair[1] || shared->pair[2] || shared->pair[3])
        releaseOwned();
      ok=!shared->hold && holdStatus()==0 && returned(current());
      usleep(100000);
      ok=ok && holdStatus()==0 && returned(current());
    }
    // The worker is gone and hardware recovery is complete. Only now
    // may we wait for the outstanding journal entries.
    auditQueue->closing=true;
    if (started) pthread_join(writer,NULL);
    auditQueue=NULL;
    if (missedAge) recordEvent(false,"watchdog phase=%s ageNS=%llu",phaseNames[missedPhase],missedAge);
    recordEvent(false,"audit maxWriteNS=%llu maxSyncNS=%llu failed=%d",
                (uint64_t)shared->log.writeMax,(uint64_t)shared->log.syncMax,(int)shared->log.failed);
    if (shared->log.failed && ok) reason=44;
    if (!recordEvent(true,"end reason=%d touched=%d restored=%d",reason,(int)shared->touched,ok) && ok) reason=44;
    fprintf(stderr,"domain_end %d %d %d\n",reason,(int)shared->touched,ok);
    return ok?reason:22;
  }
}
#endif
