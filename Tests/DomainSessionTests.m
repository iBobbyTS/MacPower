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
  d[@"source"] = (scenario >= 5 && scenario < 8) ? @"battery" : @"AC";
  d[@"batteryPresent"] = @YES;
  if (scenario == 4) d[@"speedLimitPct"] = @80;
  if (scenario == 9) d[@"thermalWarning"] = @1;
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
static CFStringRef mockType(CFTypeRef v) {(void)v;return scenario == 7 ? CFSTR(kIOPMUPSPowerKey) : scenario >= 5 && scenario <= 8 ? CFSTR(kIOPMBatteryPowerKey) : CFSTR(kIOPMACPowerKey);}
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
  gpuStream=&shared->gpuEvents;
  origin=ticks()-240000000;
  gpuPhase=MPGPUReleased; loggedCap=baseline; lastGPUEvent=0;
  restoredFrom=restoredUntil=0;
  limitGeneration=0;
  for (int i=0;i<6;i++) ceilings[i]=0;
  for (int i=0;i<6;i++) limitedAt[i]=clearAt[i]=0;
  shared->hold=true;
  mockMask=16383; mockHold=1;
  invalid=restriction=finished=false;
  supervisor=getppid(); channel=-1;
  deadline=stamp()+1000000000;
  sleepBase=sleepOffset(); lastHealth=stamp();
  heldAt=ticks()-1000;
  selected[0]=selected[1]=((ticks()-100)<<5)|19;
  selected[2]=((ticks()-100)<<5)|6;
  for (int i=0;i<3;i++) ceilings[i]=selected[i];
  armed=true; online=7;
  cpu[0]=cpu[1]=cpu[2]=0;
  gpu=baseline; changes=0; scenario=fault;
  return stock;
}
static uint32_t floatBits(float v) {
  uint32_t bits;
  memcpy(&bits,&v,sizeof bits);
  return bits;
}
static void factoryGPU(uint64_t at, int value) {
  gpu=value;
  agxUpdate((uint64_t[]){at,value,value});
  assert(nativeUpdate((uint64_t[]){at+6,floatBits(value/1000.f)}));
}
static void testGPUFollow(void) {
  assert(!gpuMilliwatts(floatBits(NAN)) && !gpuMilliwatts(floatBits(INFINITY)) &&
         !gpuMilliwatts(floatBits(-2.0f)) && !gpuMilliwatts(0));
  assert(gpuMilliwatts(1103871840)==25468);
  Targets have=reset(0);
  Targets limited={3096,3096,1788,21000};
  gpu=22086;
  assert(!check(stock) && !apply(&have,limited));
  assert(gpu==22086 && gpuPhase==MPGPUReadOnly && changes==3 && cpu[0]==3096);
  uint64_t at=ticks()-100;
  agxUpdate((uint64_t[]){at,22086,22086});
  assert(!nativeUpdate((uint64_t[]){at+1,floatBits(22.056f)}));
  assert(!nativeUpdate((uint64_t[]){at+gpuPairTicks+1,floatBits(22.086f)}));
  assert(!apply(&have,limited) && changes==3);
  factoryGPU(ticks()-10,22079);
  assert(!apply(&have,limited) && gpu==21000 && shared->gpuBase==22079 && changes==4);
  assert(!apply(&have,limited) && changes==4 && gpuPhase==MPGPUOwned);
  factoryGPU(ticks(),22069);
  assert(!apply(&have,limited) && gpu==21000 && shared->gpuBase==22069 && changes==5);
  factoryGPU(ticks(),19104);
  assert(!apply(&have,limited) && changes==5 && gpu==19104 && !shared->pair[3]);
  assert(gpuPhase==MPGPUFactory && !check(have));
  gpu=18500;
  assert(!apply(&have,limited) && gpuPhase==MPGPUReadOnly && changes==5);
  assert(releaseOwned() && changes==8 && gpu==18500 && !mockHold);
  have=reset(0);
  factoryGPU(ticks()-gpuFreshTicks-500,22340);
  assert(!gpuFollow(&have,21000) && !changes);
  factoryGPU(ticks(),22340);
  assert(!gpuFollow(&have,21000) && gpu==21000 && changes==1);
  assert(releaseOwned() && gpu==22340 && changes==2);
  for (int same=0;same<2;same++) {
    have=reset(0);
    assert(!gpuFollow(&have,21000) && changes==1);
    if (same) factoryGPU(ticks(),21000);
    else agxUpdate((uint64_t[]){ticks(),21000,21000});
    assert(releaseOwned() && changes==1 && gpu==21000);
  }
  have=reset(0);
  factoryGPU(ticks(),22079);
  assert(!gpuFollow(&have,21000));
  gpu=19104; // A stale notification must never lift the newer cap.
  assert(!gpuFollow(&have,21000) && changes==1 && gpu==19104 && !shared->pair[3]);
  assert(releaseOwned() && changes==1);
  have=reset(0);
  factoryGPU(ticks(),118753);
  assert(!gpuFollow(&have,21000) && !changes && gpu==118753);
  // A CLPC CPU ceiling is local to CPU requests. Repeat with the
  // independent GPU limiter and with CPU control to check both edges.
  have=reset(0);
  assert(releaseOwned());
  uint64_t checked=0;
  DomainCycle onlyGPU={.goal={0,0,0,16000}};
  assert(!runControl(onlyGPU,&have,stamp(),&checked,true,false));
  assert(gpu==16000 && changes==1 && !mockHold);
  choice((uint64_t[]){ticks(),1,0,12,12},true);
  assert(restriction);
  assert(!runControl(onlyGPU,&have,stamp(),&checked,true,false) && gpu==16000);
  factoryGPU(ticks(),20310);
  assert(!runControl(onlyGPU,&have,stamp(),&checked,false,true));
  assert(gpu==16000 && changes==2 && !mockHold && restriction);
  scenario=4;
  assert(!runControl(onlyGPU,&have,stamp(),&checked,true,false) && gpu==16000);
  scenario=9;
  assert(runControl(onlyGPU,&have,stamp(),&checked,true,false)==MPPlatformPressure);
  scenario=0;
  DomainCycle both={.goal=limited};
  assert(!runControl(both,&have,stamp(),&checked,true,false) && mockHold && !armed);
  assert(releaseOwned() && !mockHold);
  have=reset(0);
  choice((uint64_t[]){ticks(),1,19,6,19},false);
  factoryGPU(ticks(),34480);
  assert(!apply(&have,limited) && cpu[0]==2868 && cpu[1]==3096 && gpu==21000);
  choice((uint64_t[]){ticks(),1,19,19,19},false);
  choice((uint64_t[]){ticks(),2,19,4,19},true);
  factoryGPU(ticks(),35000);
  assert(!apply(&have,limited) && cpu[0]==3096 && cpu[1]==2352 && gpu==21000);
  scenario=3;
  assert(runControl(onlyGPU,&have,stamp(),&checked,true,false)==16);
  assert(releaseOwned() && gpu==35000 && !mockHold);
  puts("PASS  CPU CLPC 限制不撤销独立 GPU，联合控制逐簇取低，保留原厂 GPU 保护");
  puts("PASS  CLPC/AGX 配对、过期通知、同值改写、原厂低预算、仅观察与动态归还");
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
    testGPUFollow();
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
      assert(check(have)==(fault==4 ? MPPlatformPressure : 16) && releaseOwned() && equal(current(),stock));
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
    assert(!gate(true) && releaseOwned());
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
    assert(!gate(true) && releaseOwned() && !mockHold);
    assert(pollDelay(true,177815000)==0 && pollDelay(true,90000000)==0);
    assert(pollDelay(true,20000000)==20 && pollDelay(false,177815000)==100);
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
      int rc=apply(&have,next);
      assert(rc!=0 && (rc==48)==(i==3) && changes==0 && releaseOwned());
    }
    have=reset(0);
    shared->pair[1]=transaction(2352,3096);
    cpu[1]=3096;
    assert(releaseOwned() && cpu[1]==0 && mockHold==0);
    have=reset(0);
    shared->pair[1]=transaction(2352,3096);
    cpu[1]=2352;
    shared->phase=MPReadback;
    shared->tick=stamp()-610000000;
    pid_t worker=fork();
    assert(worker>=0);
    if (worker==0) { sleep(3); _exit(0); }
    assert(supervise(worker)==80 && releaseOwned() && cpu[1]==0 && !mockHold);
    assert(missedAge>=600000000 && !strcmp(phaseNames[missedPhase],"readback"));
    have=reset(0);
    shared->ending=true;
    shared->tick=stamp()-610000000;
    worker=fork();
    assert(worker>=0);
    if (!worker) { sleep(3); _exit(0); }
    assert(supervise(worker)==23 && releaseOwned());
    // Stall the consumer completely. The control thread must still be able
    // to apply, read back, then release without doing any disk I/O.
    have=reset(0);
    auditQueue=&shared->log;
    off_t beforeAudit=used;
    assert(!apply(&have,next) && changes && releaseOwned());
    assert(used==beforeAudit && auditQueue->head>0 && !auditQueue->tail);
    auditQueue->closing=true;
    pthread_t writer;
    assert(!pthread_create(&writer,NULL,writeAudit,auditQueue));
    assert(!pthread_join(writer,NULL) && !auditQueue->failed && auditQueue->head==auditQueue->tail && used>beforeAudit);
    have=reset(0);
    auditQueue->head=auditCapacity;
    assert(apply(&have,next)==44 && !changes && auditQueue->failed);
    assert(releaseOwned() && !mockHold);
    auditQueue=NULL;
    puts("PASS  监护超时独立归还，日志阻塞不影响控制，队列满拒绝新写入");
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
    invalid=true;
    assert(receiveGoal(pair[1],&cycle,&have,resumeFrame)==41);
    invalid=false;gpu=-1;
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
    // A CPU ceiling must not invalidate the verified return.
    have=reset(0);
    assert(!apply(&have,next));
    cycle=(DomainCycle){.goal=next};
    assert(!enterObservation(pair[1],&cycle,&have,0));
    assert(read(pair[0],receipt,sizeof receipt)==sizeof receipt);
    uint64_t beforeLimit=ticks()-100;
    choice((uint64_t[]){beforeLimit,1,0,10,10},false);
    assert(restriction && !observationHealth(&cycle));
    choice((uint64_t[]){beforeLimit+10,2,0,19,0},false);
    choice((uint64_t[]){beforeLimit+11,1,0,19,0},true);
    refreshRestriction();
    assert(restriction);
    choice((uint64_t[]){beforeLimit+12,1,0,19,0},false);
    refreshRestriction();
    assert(!restriction);
    choice((uint64_t[]){ticks(),1,19,6,6},true);
    assert(restriction);
    uint64_t progress[2]={0};
    assert(!sendFeedback(pair[1],stamp(),&cycle));
    assert(read(pair[0],progress,sizeof progress)==sizeof progress);
    assert(progress[1]==MPFeedbackWord(baseline,MPGPUReleased,0,0));
    resumeFrame[0]=stamp();resumeFrame[2]=receipt[0];
    assert(!receiveGoal(pair[1],&cycle,&have,resumeFrame) && !cycle.returnedAt);
    assert(!armed && !mockHold && equal(cycle.goal,stock));
    // Deliberately reduce during a frequency ceiling, never during system pressure.
    have=reset(0);
    cycle=(DomainCycle){.goal=next};
    assert(!enterObservation(pair[1],&cycle,&have,46));
    assert(read(pair[0],receipt,sizeof receipt)==sizeof receipt);
    uint64_t tHot=ticks()-100;
    choice((uint64_t[]){tHot,1,19,11,11},true);
    choice((uint64_t[]){tHot,1,19,6,6},false);
    choice((uint64_t[]){tHot,2,19,10,9},true);
    choice((uint64_t[]){tHot,0,6,4,3},true);
    assert(!sendFeedback(pair[1],stamp(),&cycle));
    assert(read(pair[0],progress,sizeof progress)==sizeof progress && progress[1]==MPFeedbackWord(baseline,MPGPUReleased,0,0));
    uint64_t coolFrame[]={stamp(),MPDomainResumeCooling,receipt[0],0};
    assert(!receiveGoal(pair[1],&cycle,&have,coolFrame) && !armed && !shared->hold);
    assert(boundedMHz(0,selected[0],3300)==2868 && boundedMHz(1,selected[1],3096)==3096);
    assert(boundedMHz(2,selected[2],2532)==2112 && gate(true)!=0);
    assert(receiveGoal(pair[1],&cycle,&have,coolFrame)==24);
    assert(!enterObservation(pair[1],&cycle,&have,46));
    assert(read(pair[0],receipt,sizeof receipt)==sizeof receipt);
    scenario=9;coolFrame[0]=stamp();coolFrame[2]=receipt[0];
    assert(!receiveGoal(pair[1],&cycle,&have,coolFrame) && cycle.returnedAt);
    assert(read(pair[0],receipt,sizeof receipt)==sizeof receipt);
    puts("PASS  高温预检取两路原厂上限、选档和用户请求最小值，热压力仍拦截");
    puts("PASS  原厂限制保持观察，按簇和来源复核解除，恢复不携带旧档");
    have=reset(0);
    cycle=(DomainCycle){.goal=next};
    assert(!apply(&have,next));
    assert(!enterObservation(pair[1],&cycle,&have,46));
    assert(read(pair[0],receipt,sizeof receipt)==sizeof receipt);
    // A transient thermal warning *during* cooling must also keep the
    // observer alive, without allowing even a stock resume until cleared.
    scenario=9;
    assert(!observationHealth(&cycle) && blockedDuringReturn(&cycle));
    int restingChanges=changes;
    resumeFrame[0]=stamp();resumeFrame[2]=receipt[0];
    assert(!receiveGoal(pair[1],&cycle,&have,resumeFrame));
    assert(read(pair[0],receipt,sizeof receipt)==sizeof receipt && receipt[1]==MPFactoryRestricted);
    assert(!mockHold && cycle.returnedAt==receipt[0] && changes==restingChanges);
    assert(!sendFeedback(pair[1],stamp(),&cycle));
    assert(read(pair[0],progress,sizeof progress)==sizeof progress);
    assert(progress[1]==MPFeedbackWord(baseline,MPGPUReleased,1,1));
    scenario=0;
    assert(!observationHealth(&cycle) && !blockedDuringReturn(&cycle));
    scenario=9;
    assert(!observationHealth(&cycle));
    scenario=0;
    assert(!observationHealth(&cycle) && !blockedDuringReturn(&cycle));
    resumeFrame[0]=stamp();resumeFrame[2]=receipt[0];
    assert(!receiveGoal(pair[1],&cycle,&have,resumeFrame));
    assert(read(pair[0],receipt,sizeof receipt)==sizeof receipt && receipt[1]==MPFactoryRestricted);
    assert(!sendFeedback(pair[1],stamp(),&cycle));
    assert(read(pair[0],progress,sizeof progress)==sizeof progress);
    assert(progress[1]==MPFeedbackWord(baseline,MPGPUReleased,0,2));
    resumeFrame[0]=stamp();resumeFrame[2]=receipt[0];
    assert(!receiveGoal(pair[1],&cycle,&have,resumeFrame) && !cycle.returnedAt);
    assert(!armed && !mockHold && equal(current(),stock) && changes==restingChanges);
    puts("PASS  冷却中再次出现系统热警告时保持只读，撤销旧的恢复许可");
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
    assert(!enterObservation(pair[1],&cycle,&have,46) && cycle.returnedAt && gpu==14000);
    assert(read(pair[0],receipt,sizeof receipt)==sizeof receipt && receipt[1]==46);
    assert(!shared->pair[3] && !mockHold && cpu[0]==0 && cpu[1]==0 && cpu[2]==0);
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
