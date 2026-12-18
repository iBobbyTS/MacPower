// 用内存模拟服务、权限错误和时间推进。测试程序不链接真实的 AGX 属性写入函数。
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#include <assert.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
static int target, writes, scenario;
static uint64_t fakeTime;
static volatile sig_atomic_t *stopFlag;
@interface TestPowerSettings : NSObject
+ (instancetype)processInfo;
- (BOOL)lowPowerModeEnabled;
- (NSProcessInfoThermalState)thermalState;
@end
@implementation TestPowerSettings
+ (instancetype)processInfo {
  return [self new];
}
- (BOOL)lowPowerModeEnabled {
  return scenario == 4;
}
- (NSProcessInfoThermalState)thermalState {
  return NSProcessInfoThermalStateNominal;
}
@end
static CFTypeRef powerInfo(void) { return CFRetain(kCFBooleanTrue); }
static CFStringRef powerType(CFTypeRef unused) {
  (void)unused;
  return scenario >= 7 ? CFSTR(kIOPMBatteryPowerKey) : CFSTR(kIOPMACPowerKey);
}
static uint64_t tick(clockid_t unused) {
  (void)unused;
  return fakeTime;
}
static int delay(useconds_t us) {
  fakeTime += (uint64_t)us * 1000;
  if (scenario == 2 && writes == 1)
    target = 9300;
  if (scenario == 3 && writes == 1)
    *stopFlag = 1;
  if (scenario == 5 && writes == 1)
    target = 112899;
  return 0;
}
static CFTypeRef fixture(io_service_t service, CFStringRef name,
                         CFAllocatorRef alloc, IOOptionBits opts) {
  (void)service;
  (void)alloc;
  (void)opts;
  NSString *k = (__bridge NSString *)name;
  if ([k isEqual:@"MaxGPUAbsolutePower"])
    return CFBridgingRetain(@(target));
  if ([k isEqual:@"PPMGPUPowerMax"])
    return CFBridgingRetain(@(scenario == 6 ? 9000 : 112899));
  if ([k isEqual:@"GPUMaxPower"])
    return CFBridgingRetain(@112899);
  if ([k isEqual:@"CLTMPerfMax"] || [k isEqual:@"PPMPerfMax"])
    return CFBridgingRetain(@65536);
  return NULL;
}
static kern_return_t record(io_service_t unused, CFTypeRef value) {
  (void)unused;
  NSDictionary *change = (__bridge NSDictionary *)value;
  assert([change[@"SetMaxGPUAbsolutePower"] isEqual:@YES] && change.count == 2);
  ++writes;
  if (scenario == 1)
    return kIOReturnNotPrivileged;
  target = [change[@"AbsoluteTarget"] intValue];
  return KERN_SUCCESS;
}
#define IOPSCopyPowerSourcesInfo powerInfo
#define IOPSGetProvidingPowerSourceType powerType
#define IORegistryEntryCreateCFProperty fixture
#define IORegistryEntrySetCFProperties record
#define IOPSGetBatteryWarningLevel() (scenario == 8 ? kIOPSLowBatteryWarningEarly : kIOPSLowBatteryWarningNone)
#define NSProcessInfo TestPowerSettings
#define clock_gettime_nsec_np tick
#define usleep delay
#define main window_cli
#import "../Research/GPU/GPUWindow.m"
#undef main
// 将时钟、父进程和管道均置于测试内存，覆盖完整主循环，真实目标写入与读取仍是前面的模拟函数。
#include <poll.h>
enum Failure {
  Detached,
  PipeClosed,
  TimedOut,
  Interrupted,
  Malformed,
  External,
  Continuous
};
static enum Failure failure;
static int polls;
static pid_t parentPID(void) {
  return polls >= 1 && failure == Detached ? 1 : 421;
}
static int nextEvent(struct pollfd *fd, nfds_t count, int timeout) {
  assert(count == 1 && timeout > 0);
  ++polls;
  assert(polls < (failure == Continuous ? 19000 : 80));
  fakeTime += (uint64_t)timeout * 1000000ULL;
  fd->revents = 0;
  if (failure == Continuous && fakeTime >= 3700000000000ULL)
    fd->revents = POLLHUP;
  else if (polls == 1 || failure == Continuous || failure == Malformed)
    fd->revents = POLLIN;
  else if (failure == PipeClosed)
    fd->revents = POLLHUP;
  else if (failure == External)
    target = 17600;
  else if (failure == Interrupted)
    quit = 1;
  return !!fd->revents;
}
static ssize_t nextPacket(int fd, void *bytes, size_t size) {
  assert(fd == STDIN_FILENO && size == 16);
  if (failure == Malformed && polls > 1)
    return 8;
  uint64_t packet[2] = {fakeTime, MPGPUMid};
  memcpy(bytes, packet, sizeof packet);
  return sizeof packet;
}
#define getppid parentPID
#define poll nextEvent
#define read nextPacket
#define main session_cli
#import "../Sources/GPUControl/Session.m"
#undef main
#undef read
#undef poll
#undef getppid
static int test(int which, int goal, int initial) {
  fakeTime = 0;
  writes = 0;
  scenario = which;
  target = initial;
  quit = 0;
  stopFlag = &quit;
  return run(goal);
}
static Session fresh(void) {
  test(0, 0, baseline);
  return (Session){.initial = baseline,
                   .expected = baseline,
                   .timeout = 4000000000ULL};
}
static void watchdog(void) {
  for (failure = Detached; failure <= Continuous; failure++) {
    polls = 0;
    fresh();
    int rc = runSession(3);
    if (failure == Continuous)
      assert(fakeTime >= 3700000000000ULL);
    if (failure == External) {
      assert(rc == 18 && target == 17600 && writes == 1);
    } else {
      assert(target == baseline && writes == 2);
      int wanted = failure == TimedOut ? 23 : failure == Malformed ? 24 : 0;
      assert(rc == wanted);
    }
  }
  puts("PASS  "
       "父进程消失、管道关闭、心跳中断、信号退出、半包、外部写入、持续 3700 秒后关闭管道");
}
static void sessions(void) {
  Session a = fresh();
  scenario = 7;
  assert(observeOwned(&a) == 16);
  allowBattery = YES;
  assert(!receive(&a, 10, 9, MPGPULow));
  scenario = 8;
  assert(observeOwned(&a) == 16 && finish(&a, 16) == 16 && target == baseline);
  allowBattery = NO;
  a = fresh();
  assert(!receive(&a, 10, 9, baseline) && writes == 0);
  assert(!receive(&a, 20, 19, MPGPUMid) && writes == 1);
  assert(!receive(&a, 30, 29, MPGPUMid) && writes == 1);
  assert(!receive(&a, 40, 39, MPGPULow) && writes == 2);
  assert(!receive(&a, 50, 49, MPGPUMid) && writes == 3);
  assert(!finish(&a, 0) && target == baseline && writes == 4);
  a = fresh();
  assert(!receive(&a, 10, 9, MPGPUMid));
  target = 17500;
  assert(receive(&a, 20, 19, MPGPULow) == 18 && finish(&a, 18) == 18 &&
         target == 17500 && writes == 1);
  a = fresh();
  assert(receive(&a, 10, 11, MPGPUMid) == 23);
  assert(receive(&a, 10, 9, 30500) == 24 && writes == 0);
  assert(!receive(&a, 10, 9, MPGPUMid));
  assert(receive(&a, 20, 9, MPGPULow) == 23 && writes == 1);
  assert(receive(&a, 5000000000ULL, 4999999999ULL, MPGPULow) == 23 &&
         writes == 1);
  assert(finish(&a, 23) == 23 && writes == 2 && target == baseline);
  a = fresh();
  assert(!receive(&a, 10, 9, MPGPULow));
  scenario = 6;
  assert(observeOwned(&a) == 16 && finish(&a, 16) == 16 && writes == 2 &&
         target == baseline);
  a = fresh();
  scenario = 1;
  assert(receive(&a, 10, 9, MPGPUMid) == 13 && finish(&a, 13) == 13 &&
         writes == 1 && target == baseline);
  a = fresh();
  assert(!receive(&a, 10, 9, MPGPULow));
  assert(!receive(&a, 20, 19, baseline) && !finish(&a, 0) && writes == 2);
  a = fresh();
  assert(receive(&a, 60000000000ULL, 56000000000ULL, MPGPULow) == 23 &&
         writes == 0);
  puts(
      "PASS  会话换档、相同目标不写、过期、失联、原厂变化、冲突、保存归还状态");
}
int main(void) {
  @autoreleasepool {
    sessions();
    watchdog();
    assert(!test(0, 0, 112899) && writes == 0);
    for (int i = 0; i < 2; i++)
      assert(!test(0, i ? 20000 : 32000, 112899) && writes == 2 &&
             target == 112899);
    assert(test(0, 20000, 29000) == 11 && writes == 0);
    assert(test(1, 20000, 112899) == 13 && writes == 1 && target == 112899);
    assert(test(2, 20000, 112899) == 18 && writes == 1 && target == 9300);
    assert(test(3, 20000, 112899) == 21 && writes == 2 && target == 112899);
    assert(test(4, 32000, 112899) == 11 && writes == 0);
    assert(test(5, 32000, 112899) == 16 && writes == 1 && target == 112899);
    assert(test(6, 20000, 112899) == 11 && writes == 0);
    assert(apply(1000, 80000) == 5 && writes == 0);
    puts("PASS  "
         "只读、两档归还、请求被拒、已有目标、正常中断、他方改值和原厂限制");
  }
  return 0;
}
