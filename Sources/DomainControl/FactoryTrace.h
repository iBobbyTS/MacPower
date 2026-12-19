#pragma once
#include "../ClusterFrequencies.h"
#include <stdatomic.h>
#include <mach/mach_time.h>
#include <dlfcn.h>

// Private event layout verified on Mac16,5 / 26A434 only.
// Store event time and index together so the control loop cannot mix two events.
static _Atomic uint64_t selected[3];
// Keep an unobserved trace distinct from every hardware mask, including zero.
enum { topologyUnknown = 8 };
static atomic_uint online = topologyUnknown;
static atomic_bool armed, invalid, restriction, finished;
static uint64_t origin;
static atomic_uint observedMHz[3];
static void observed(const uint64_t *t,unsigned cluster) {
  if (t[0]<origin || t[4]!=3567 || t[1]!=t[2] || t[2]!=t[3]) return;
  if (t[1]>=(cluster==2 ? MPEfficiencyCount : MPPerformanceCount)) { invalid=true; return; }
  observedMHz[cluster]=(cluster==2 ? mpEfficiencyMHz : mpPerformanceMHz)[t[1]];
}
static uint64_t ticks(void) { return mach_absolute_time(); }
static void choice(const uint64_t *t, bool selection) {
  if (t[0]<origin) return;
  if (t[0]>ticks()+240 || t[1]>2 || t[2]>=MPPerformanceCount ||
      t[3]>=MPPerformanceCount || t[4]>=MPPerformanceCount) {
    invalid=true;
    return;
  }
  unsigned i=t[1] ? (unsigned)t[1]-1 : 2;
  unsigned count=i==2 ? MPEfficiencyCount : MPPerformanceCount;
  if (t[2]>=count || t[3]>=count || t[4]>=count) {
    invalid=true;
    return;
  }
  if (t[3]<count-1) restriction=true;
  if (selection && t[0]>(selected[i]>>5)) selected[i]=(t[0]<<5)|t[4];
}
static void topology(const uint64_t *t) {
  if (t[0]<origin) return;
  if (armed || t[1]>2 || t[2]>7) invalid=true;
  online=(unsigned)t[2];
}
static int followMHz(uint64_t event, int cap) {
  if (!cap) return 0;
  if (!mpIsClusterFrequency(cap,1) || !event || (event&31)>=MPPerformanceCount) return -1;
  int request=mpPerformanceMHz[event&31];
  return request<cap ? request : cap;
}
static int cappedMHz(unsigned cluster, uint64_t event, int cap) {
  if (cluster<2) return followMHz(event,cap);
  if (!cap) return 0;
  if (cluster!=2 || !mpIsClusterFrequency(cap,0) || !event || (event&31)>=MPEfficiencyCount) return -1;
  int request=mpEfficiencyMHz[event&31];
  return request<cap ? request : cap;
}
static bool fresh(uint64_t event, uint64_t since, uint64_t now) {
  uint64_t time=event>>5;
  return time>since && time<=now && now-time<=17280000ULL; // 720 ms at 24 MHz
}

#ifndef MP_DOMAIN_MOCK
#include "OnlineMask.h"
static void *session;
static void (*endTrace)(void*,int);
static int beginTrace(void) {
  void *h=dlopen("/System/Library/PrivateFrameworks/ktrace.framework/ktrace",RTLD_LAZY);
  if (!h) return 1;
  void* (*create)(void)=dlsym(h,"ktrace_session_create");
  void (*single)(void*,uint32_t,void (^)(const uint64_t*))=dlsym(h,"ktrace_events_single");
  int (*start)(void*,dispatch_queue_t)=dlsym(h,"ktrace_start");
  endTrace=dlsym(h,"ktrace_end");
  void (*interval)(void*,uint64_t)=dlsym(h,"ktrace_set_collection_interval");
  void (*finish)(void*,void (^)(void))=dlsym(h,"ktrace_set_completion_handler");
  void (*continuous)(void*,int)=dlsym(h,"ktrace_set_continuous_timestamps");
  if (!create||!single||!start||!endTrace||!interval||!finish||!continuous) return 2;
  session=create();
  if (!session) return 3;
  single(session,0x32ff8c00,^(const uint64_t*t){choice(t,true);});
  single(session,0x328d0100,^(const uint64_t*t){choice(t,false);});
  single(session,0x328d00a0,^(const uint64_t*t){topology(t);});
  single(session,0x328d00a4,^(const uint64_t*t){topology(t);});
  single(session,0x27003010,^(const uint64_t*t){observed(t,2);});
  single(session,0x27003030,^(const uint64_t*t){observed(t,0);});
  single(session,0x27003080,^(const uint64_t*t){observed(t,1);});
  single(session,0x07020008,^(const uint64_t*t){(void)t;invalid=true;});
  interval(session,5);
  continuous(session,0);
  finish(session,^{finished=true;});
  dispatch_queue_t q=dispatch_queue_create("local.macpower.clpc",DISPATCH_QUEUE_SERIAL);
  origin=ticks();
  return start(session,q);
}
static int holdStatus(void) {
  int v=-1;
  size_t n=sizeof v;
  if (sysctlbyname("kern.suspend_cluster_powerdown",&v,&n,NULL,0) || n!=sizeof v) return -1;
  return v;
}
static int setHold(int v) {
  return sysctlbyname("kern.suspend_cluster_powerdown",NULL,NULL,&v,sizeof v) ? errno : 0;
}
#else
static unsigned mockMask=16383;
static int mockHold;
static unsigned liveMask(void){return mockMask;}
static int holdStatus(void){return mockHold;}
static int setHold(int v){mockHold=v;return 0;}
#endif
