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
  d[@"source"] = (scenario >= 5 && scenario != 8) ? @"battery" : @"AC";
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
    NSDictionary *probes=@{@"cpuVisiblePeakC": @79, @"lidClosed": @0};
    assert(requiredSensors(probes,1,0));  // no PSTR or optional fan dependency
    assert(!requiredSensors(probes,1,42));
    assert(!requiredSensors(@{@"lidClosed": @0},1,0));
    assert(!requiredSensors(@{@"cpuVisiblePeakC":@79},1,0));
    assert(!requiredSensors(@{@"cpuVisiblePeakC":@79,@"batteryMaxC":@42},0,42));
    assert(requiredSensors(@{@"cpuVisiblePeakC":@79,@"batteryMaxC":@39},0,42));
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
    scenario=8; // IOPS reports battery, second snapshot already reports AC.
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
    shared->hold=false; armed=false; online=topologyUnknown; mockHold=0;
    origin=ticks()-109000000; mockMask=8191;
    assert(!prepareCPU(have,true) && !mockHold && !changes);
    mockMask=16383;
    assert(!prepareCPU(have,true) && mockHold && !armed && !changes);
    heldAt=ticks()-72000000;
    uint64_t begin=stamp()-2900000000;
    for(int i=0;i<22;i++) observeOnlineWindow(begin+i*100000000ULL,true);
    assert(confirmedOnline());
    observeOnlineWindow(begin+2200000000ULL,false);
    assert(!confirmedOnline());
    for(int i=23;i<=44;i++) observeOnlineWindow(begin+i*100000000ULL,true);
    assert(confirmedOnline());
    observeOnlineWindow(begin+4800000000ULL,true);
    assert(!confirmedOnline());
    for(int i=49;i<=70;i++) observeOnlineWindow(begin+i*100000000ULL,true);
    for(int i=0;i<5;i++) observeTemperature(true,true,63+i);
    lastHealth=stamp(); selected[0]=selected[1]=((ticks()-100)<<5)|19;
    selected[2]=((ticks()-100)<<5)|6;
    assert(!prepareCPU(have,true) && armed && !gate(true) && !changes);
    mockHold=0;assert(gate(true)==41);mockHold=1;
    mockMask=8191;assert(gate(true)==41);mockMask=16383;
    uint64_t offline[]={ticks(),1,0,0,0};
    topology(offline);
    assert(!confirmedOnline() && invalid && gate(true)==41 && !changes);
    assert(releaseOwned() && !heldSnapshot);
    puts("PASS  无拓扑事件的满载预检、断样失效、缺核、保持丢失及明确离线");
    have=reset(0);
    origin=0;
    shared->hold=false; armed=false;
    assert(prepareCPU(have,true)==0 && !armed);
    origin=ticks()-109000000;
    online=0; mockHold=0;
    assert(!prepareCPU(have,true) && !mockHold && !armed && !shared->hold && !changes);
    uint64_t transition[]={ticks(),0,3,0,0};
    topology(transition);
    assert(!prepareCPU(have,true) && !mockHold && !changes);
    transition[0]=ticks();
    transition[2]=7;
    topology(transition);
    mockHold=1;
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
    prepareTrace=true;
    observePreflightGPU(@{@"gpuSensorCount":@43,@"gpuVisiblePeakC":@81});
    assert(!prepareCPU(have,true) && !armed && !changes && shared->hold);
    observePreflightGPU(@{@"gpuSensorCount":@44,@"gpuMeanC":@74});
    assert(!prepareCPU(have,true) && !armed && !changes);
    observePreflightGPU(@{@"gpuSensorCount":@44,@"gpuMeanC":@74,@"gpuPeakC":@78});
    assert(!prepareCPU(have,true) && armed && !gate(true) && releaseOwned());
    prepareTrace=false;
    puts("PASS  GPU 尚缺温度时不允许 CPU 首次写入，完整预检后才能继续");
    puts("PASS  全档双簇独立跟随、选档失效、原厂保护、在线预检、超时监护和中途恢复");
    int pair[2];
    assert(!socketpair(AF_UNIX,SOCK_STREAM,0,pair));
    have=reset(0);
    assert(!apply(&have,next));
    DomainCycle cycle={.goal=next};
    uint64_t pauseFrame[]={stamp(),MPDomainPause,0,0};
    uint64_t resumeFrame[]={stamp(),MPDomainResume,0,0};
    uint64_t command[]={stamp(),3096,1788,25000};
    assert(receiveGoal(pair[1],&cycle,&have,pauseFrame)==24); // opt in only
    observeReturns=prepareTrace=true;
    assert(receiveGoal(pair[1],&cycle,&have,resumeFrame)==24);
    assert(!receiveGoal(pair[1],&cycle,&have,pauseFrame));
    uint64_t receipt[2]={0};
    assert(read(pair[0],receipt,sizeof receipt)==sizeof receipt);
    assert(receipt[0] && receipt[0]==cycle.returnedAt && !receipt[1] && !armed && !mockHold);
    assert(equal(current(),stock) && equal(cycle.goal,stock) && equal(have,stock));
    int atRest=changes;
    assert(!receiveGoal(pair[1],&cycle,&have,command));
    assert(!receiveGoal(pair[1],&cycle,&have,pauseFrame));
    struct pollfd untouched={.fd=pair[0],.events=POLLIN};
    assert(!poll(&untouched,1,0) && changes==atRest && equal(cycle.goal,stock));
    resumeFrame[2]=receipt[0];
    assert(receiveGoal(pair[1],&cycle,&have,resumeFrame)==24); // stale timestamp
    resumeFrame[0]=stamp();
    resumeFrame[2]++;
    assert(receiveGoal(pair[1],&cycle,&have,resumeFrame)==24); // wrong receipt
    resumeFrame[2]=receipt[0];
    restriction=true;
    assert(receiveGoal(pair[1],&cycle,&have,resumeFrame)==16);
    restriction=false;invalid=true;
    assert(receiveGoal(pair[1],&cycle,&have,resumeFrame)==41);
    invalid=false;gpu=18000;
    assert(receiveGoal(pair[1],&cycle,&have,resumeFrame)==18);
    gpu=baseline;
    assert(!receiveGoal(pair[1],&cycle,&have,resumeFrame));
    assert(equal(cycle.goal,stock) && !cycle.returnedAt && changes==atRest && !armed);
    assert(receiveGoal(pair[1],&cycle,&have,resumeFrame)==24);
    assert(!receiveGoal(pair[1],&cycle,&have,command) && equal(cycle.goal,next));
    online=0;origin=ticks()-109000000;
    assert(!prepareCPU(have,true) && !shared->hold && !armed && changes==atRest);
    transition[0]=ticks();topology(transition);
    assert(!prepareCPU(have,true) && shared->hold && !armed && changes==atRest);
    assert(!prepareCPU(have,true) && !armed && changes==atRest);
    assert(releaseOwned());
    for(int cause=46;cause<=47;cause++) {
      have=reset(0);
      assert(!apply(&have,next));
      cycle=(DomainCycle){.goal=next};
      assert(!enterObservation(pair[1],&cycle,&have,cause));
      assert(read(pair[0],receipt,sizeof receipt)==sizeof receipt && receipt[1]==(uint64_t)cause);
      assert(equal(current(),stock) && !armed && !mockHold && !clean && !refreshed && !gpuReadyForCPU);
    }
    have=reset(0);
    cycle=(DomainCycle){.goal=next};
    assert(!apply(&have,next));
    gpu=14000;
    assert(enterObservation(pair[1],&cycle,&have,46)==22 && !cycle.returnedAt && gpu==14000);
    assert(!poll(&untouched,1,0));
    close(pair[0]);close(pair[1]);
    // Close the stock-only peer during the verified return. No write can be
    // queued after cancellation and there is no expired heartbeat.
    int cancelled[2], ignorePipe=1;
    assert(!socketpair(AF_UNIX,SOCK_STREAM,0,cancelled));
    assert(setsockopt(cancelled[1],SOL_SOCKET,SO_NOSIGPIPE,&ignorePipe,sizeof ignorePipe)==0);
    have=reset(0);
    assert(!apply(&have,next));
    cycle=(DomainCycle){.goal=next};
    close(cancelled[0]);
    pauseFrame[0]=stamp();
    int lost=receiveGoal(cancelled[1],&cycle,&have,pauseFrame);
    assert(lost==clientClosed);
    assert(stamp()<deadline && !cycle.returnedAt && !armed && !shared->hold && !mockHold);
    assert(equal(current(),stock) && equal(cycle.goal,stock) && equal(have,stock));
    printf("receipt after client close, code=%d, no heartbeat expiry, stock verified\n",lost);
    close(cancelled[1]);
    // EBADF is a protocol failure, never a confirmed peer close or timeout.
    have=reset(0);
    assert(!apply(&have,next));
    cycle=(DomainCycle){.goal=next};
    assert(enterObservation(-1,&cycle,&have,46)==24 && !cycle.returnedAt);
    assert(equal(current(),stock) && !armed && !mockHold);
    puts("PASS  归还已确认后主动断连、其他回执错误与真实心跳超时分别处理");
    observeReturns=prepareTrace=false;
    puts("PASS  保护归还后被动跟踪、双向确认、旧帧隔离、冲突退出与二次预检");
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
