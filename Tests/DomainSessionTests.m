#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#import "SystemSnapshot.h"
#include <assert.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <time.h>

static int cpu[3], gpu, scenario, changes;
static CFTypeRef fakeRead(io_service_t service, CFStringRef ref,
                          CFAllocatorRef a, IOOptionBits b) {
  (void)service; (void)a; (void)b;
  NSString *key = (__bridge NSString *)ref;
  if ([key isEqual:@"ApplePMGRPCPUFixedFreq"]) return CFBridgingRetain(@(cpu[0]));
  if ([key isEqual:@"ApplePMGRPCPU1FixedFreq"]) return CFBridgingRetain(@(cpu[1]));
  if ([key isEqual:@"ApplePMGRECPUFixedFreq"]) return CFBridgingRetain(@(cpu[2]));
  if ([key isEqual:@"MaxGPUAbsolutePower"]) return CFBridgingRetain(@(gpu));
  if ([key isEqual:@"GPUMaxPower"]) return CFBridgingRetain(@112899);
  if ([key isEqual:@"PPMGPUPowerMax"]) return CFBridgingRetain(@(scenario == 3 ? 14000 : 112899));
  return CFBridgingRetain(@65536);
}
static kern_return_t fakeWrite(io_service_t service, CFTypeRef val) {
  (void)service;
  NSDictionary *d = (__bridge NSDictionary *)val;
  ++changes;
  if (d[@"AbsoluteTarget"]) {
    if (scenario == 2) return kIOReturnError;
    gpu = [d[@"AbsoluteTarget"] intValue];
    return 0;
  }
  if (d[@"ApplePMGRPCPUFixedFreq"]) cpu[0] = [d[@"ApplePMGRPCPUFixedFreq"] intValue];
  if (scenario == 1 && cpu[0]) return kIOReturnError;
  if (d[@"ApplePMGRPCPU1FixedFreq"]) cpu[1] = [d[@"ApplePMGRPCPU1FixedFreq"] intValue];
  if (d[@"ApplePMGRECPUFixedFreq"]) cpu[2] = [d[@"ApplePMGRECPUFixedFreq"] intValue];
  return 0;
}
static void mockState(NSMutableDictionary *d) {
  d[@"source"] = scenario >= 5 ? @"battery" : @"AC";
  d[@"batteryPresent"] = @YES;
  if (scenario == 4) d[@"speedLimitPct"] = @80;
}
@interface FakeInfo:NSObject
+ (instancetype)processInfo;
- (BOOL)lowPowerModeEnabled;
- (NSProcessInfoThermalState)thermalState;
@end
@implementation FakeInfo
+ (instancetype)processInfo { return [self new]; }
- (BOOL)lowPowerModeEnabled { return NO; }
- (NSProcessInfoThermalState)thermalState { return 0; }
@end
static CFTypeRef mockPower(void) {return CFRetain(kCFBooleanTrue);}
static CFStringRef mockType(CFTypeRef v) {(void)v;return scenario == 7 ? CFSTR(kIOPMUPSPowerKey) : scenario >= 5 ? CFSTR(kIOPMBatteryPowerKey) : CFSTR(kIOPMACPowerKey);}
#define IOPSCopyPowerSourcesInfo mockPower
#define IOPSGetProvidingPowerSourceType mockType
#define IOPSGetBatteryWarningLevel() (scenario == 6 ? kIOPSLowBatteryWarningEarly : kIOPSLowBatteryWarningNone)
#define NSProcessInfo FakeInfo
#define IORegistryEntryCreateCFProperty fakeRead
#define IORegistryEntrySetCFProperties fakeWrite
#define MPReadSystemSnapshot mockState
#define MP_DOMAIN_MOCK 1
#define usleep(n) ((void)(n))
#import "../Sources/DomainControl/DomainSession.m"
#undef usleep
static Shared memory;
static Targets reset(int fault) {
  shared=&memory;
  memset(shared,0,sizeof *shared);
  shared->hold=true;
  mockMask=16383; mockHold=1;
  invalid=restriction=finished=false;
  supervisor=getppid(); channel=-1;
  deadline=stamp()+1000000000;
  sleepBase=sleepOffset(); lastHealth=stamp();
  heldAt=ticks()-1000;
  selected[0]=selected[1]=((ticks()-100)<<5)|19;
  selected[2]=((ticks()-100)<<5)|6;
  armed=true; online=7;
  cpu[0]=cpu[1]=cpu[2]=0;
  gpu=baseline; changes=0; scenario=fault;
  return stock;
}
int main(int argc,char **argv) {
  assert(argc==2 || argc==3);
  if (argc==3) {
    FILE *samples=fopen(argv[2],"r");
    assert(samples);
    char line[512];
    int count=0, cluster, cap, native, expected;
    while (fgets(line,sizeof line,samples)) {
      if (sscanf(line,"%*s sample %d %d %d %d",&cluster,&cap,&native,&expected)!=4) continue;
      unsigned i=0;
      while (i<MPPerformanceCount && (int)mpPerformanceMHz[i]!=native) i++;
      assert(i<MPPerformanceCount && (cluster==0 || cluster==1));
      assert(followMHz((ticks()<<5)|i,cap)==expected);
      count++;
    }
    fclose(samples);
    assert(count==1200);
    printf("PASS  %d 条双簇实测决策回放\n",count);
  }
  assert(openAudit(argv[1],getuid()));
  @autoreleasepool {
    (void)connectGPU; (void)stop;
    Targets next = {3096,3096,1788,25000};
    for(int i=5;i<=50;i++) assert(allowed(3096,1788,i*1000));
    assert(!allowed(3095,0,baseline) && !allowed(0,2592,baseline) &&
           !allowed(0,0,25500) && !allowed(0,0,0) && !allowed(0,0,51000));
    Targets have=reset(0);
    assert(!apply(&have,next) && changes==4 && equal(current(),next));
    assert(!apply(&have,next) && changes==4);
    assert(!apply(&have,(Targets){3756,3756,2112,26000}));
    assert(!apply(&have,stock) && equal(current(),stock));
    for(int fault=1;fault<=2;fault++) {
      have=reset(fault);
      assert(apply(&have,next)==13);
      assert(releaseOwned() && equal(current(),stock));
    }
    for(int fault=3;fault<=4;fault++) {
      have=reset(0);
      assert(!apply(&have,next));
      scenario=fault;
      assert(check(have)==16 && releaseOwned() && equal(current(),stock));
    }
    have=reset(0);
    assert(!apply(&have,next));
    cpu[0]=1800; gpu=19000;
    assert(check(have)==18 && !releaseOwned());
    assert(cpu[0]==1800 && cpu[1]==0 && cpu[2]==0 && gpu==19000);
    have=reset(5);
    assert(check(have)==16 && changes==0);
    allowBattery=YES;
    assert(!apply(&have,next));
    scenario=0;
    assert(!check(have));
    scenario=6;
    assert(check(have)==16 && releaseOwned() && equal(current(),stock));
    scenario=7;
    assert(check(stock)==16);
    allowBattery=NO;
    puts("PASS  三域离电授权、插电、低电池和未知供电退出");
    for (unsigned k=0;k<MPPerformanceCount;k++) {
      for (unsigned j=0;j<MPPerformanceCount;j++) {
        int f=followMHz((ticks()<<5)|k,mpPerformanceMHz[j]);
        assert(f==(int)mpPerformanceMHz[k<j?k:j] && f<=4512);
      }
    }
    have=reset(0);
    for (unsigned cap=0;cap<6;cap++) {
      for (unsigned n=0;n<7;n++)
        assert(cappedMHz(2,(ticks()<<5)|n,mpEfficiencyMHz[cap])==(int)mpEfficiencyMHz[n<cap?n:cap]);
    }
    choice((uint64_t[]){ticks(),0,0,6,0},true);
    assert(!apply(&have,next) && cpu[2]==1020);
    choice((uint64_t[]){ticks(),0,6,6,6},true);
    assert(!apply(&have,next) && cpu[2]==1788);
    selected[2]=((ticks()-18000000)<<5)|6;
    assert(gate(true)==43 && !gate(false));
    assert(releaseOwned());
    have=reset(0);
    choice((uint64_t[]){ticks(),0,5,5,5},false);
    assert(gate(true)==16 && releaseOwned());
    have=reset(0);
    observed((uint64_t[]){ticks(),7,7,7,3567},0);
    assert(observedMHz[0]==3096);
    uint64_t p1[]={ticks(),2,19,19,0};
    choice(p1,true);
    assert(!apply(&have,next) && cpu[0]==3096 && cpu[1]==1260);
    uint64_t p0[]={ticks(),1,19,19,4};
    choice(p0,true);
    p1[0]=ticks(); p1[4]=19;
    choice(p1,true);
    assert(!apply(&have,next) && cpu[0]==2352 && cpu[1]==3096);
    p1[3]=12;
    choice(p1,false);
    assert(gate(true)==16 && releaseOwned() && !mockHold);
    for (int i=0;i<8;i++) {
      have=reset(0);
      switch (i) {
        case 0: mockHold=0; break;
        case 1: mockMask=511; break;
        case 2: selected[0]=((ticks()-18000000)<<5)|19; break;
        case 3: lastHealth-=250000000; break;
        case 4: finished=true; break;
        case 5: invalid=true; break;
        case 6: topology((uint64_t[]){ticks(),2,3}); break;
        case 7: sleepBase-=100000000; break;
      }
      assert(apply(&have,next)!=0 && changes==0 && releaseOwned());
    }
    have=reset(0);
    shared->pair[1]=transaction(2352,3096);
    cpu[1]=3096;
    assert(releaseOwned() && cpu[1]==0 && mockHold==0);
    have=reset(0);
    shared->pair[1]=transaction(2352,3096);
    cpu[1]=2352;
    shared->tick=stamp()-610000000;
    pid_t worker=fork();
    assert(worker>=0);
    if (worker==0) { sleep(3); _exit(0); }
    assert(supervise(worker)==80 && releaseOwned() && cpu[1]==0 && !mockHold);
    have=reset(0);
    shared->hold=false; armed=false;
    assert(prepareCPU(have,true)==0 && !armed);
    origin=ticks()-109000000;
    assert(prepareCPU(have,true)==18 && mockHold==1);
    mockHold=0;
    assert(prepareCPU(have,true)==0 && mockHold==1 && !armed);
    heldAt=ticks()-72000000;
    for (int i=0;i<6;i++) observeTemperature(true,true,64);
    assert(!refreshed && clean==6);
    observeTemperature(true,true,65);
    assert(refreshed);
    observeTemperature(false,true,0);
    assert(!refreshed && !clean);
    for (int i=0;i<5;i++) observeTemperature(true,true,64+i);
    assert(refreshed && clean==5);
    lastHealth=stamp(); selected[0]=selected[1]=((ticks()-100)<<5)|19;
    selected[2]=((ticks()-100)<<5)|6;
    assert(!prepareCPU(have,true) && armed && !gate(true) && releaseOwned());
    puts("PASS  全档双簇独立跟随、选档失效、原厂保护、在线预检、超时监护和中途恢复");
    int fds[2];
    assert(!socketpair(AF_UNIX,SOCK_STREAM,0,fds));
    have=reset(0);
    uint64_t msg[]={stamp(),3096,1788,25000};
    assert(write(fds[0],msg,sizeof msg)==sizeof msg);
    assert(loop(fds[1],100000000ULL,&have)==23);
    assert(equal(have,next) && releaseOwned() && equal(current(),stock));
    have=reset(0);
    assert(write(fds[0],msg,sizeof msg)==sizeof msg);
    assert(loop(fds[1],100000000ULL,&have)==23 && changes==0);
    close(fds[0]);
    assert(!loop(fds[1],100000000ULL,&have));
    have=reset(0);
    channel=fds[1];
    assert(gate(true)==clientClosed && apply(&have,next)==clientClosed && !changes);
    assert(releaseOwned());
    close(fds[1]);
    puts("PASS  三域读回、部分写入回滚、冲突保留、原厂退让、失联和过期帧");
  }
}
