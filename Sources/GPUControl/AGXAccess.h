#pragma once
#import "PowerLevels.h"
// 每个命令行执行端只持有一个 AGX 服务。策略先核对归属，底层只提交一个字段。
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#include <signal.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
static volatile sig_atomic_t quit;
// Default remains AC-only for manual sessions and standalone research tools.
static BOOL allowBattery;
static void stop(int n) {
  (void)n;
  quit = 1;
}
static uint64_t ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static BOOL match(const char *k, const char *value) {
  char str[128] = {0};
  size_t n = sizeof str;
  return !sysctlbyname(k, str, &n, NULL, 0) && n == strlen(value) + 1 &&
         !memcmp(str, value, n);
}
static io_service_t agx;
static id prop(NSString *s) {
  return CFBridgingRelease(
      IORegistryEntryCreateCFProperty(agx, (__bridge CFStringRef)s, NULL, 0));
}
static int number(NSString *s) {
  id v = prop(s);
  if (![v isKindOfClass:NSNumber.class] || [v longLongValue] < 0 ||
      [v longLongValue] > INT_MAX)
    return -1;
  return [v intValue];
}
enum { baseline = MPGPUBase };
typedef struct {
  int target, chip, ppm, ct, pt;
  BOOL ac, normal, battery, pressure;
} View;
static View view(void) {
  CFTypeRef source = IOPSCopyPowerSourcesInfo();
  BOOL ac =
      source && [(__bridge NSString *)IOPSGetProvidingPowerSourceType(source)
                    isEqual:@kIOPMACPowerKey];
  BOOL battery = source && [(__bridge NSString *)IOPSGetProvidingPowerSourceType(source)
                               isEqual:@kIOPMBatteryPowerKey];
  if (source)
    CFRelease(source);
  NSProcessInfo *p = NSProcessInfo.processInfo;
  BOOL pressure=p.thermalState != NSProcessInfoThermalStateNominal;
  View v = {.chip = number(@"GPUMaxPower"),
            .ppm = number(@"PPMGPUPowerMax"),
            .ct = number(@"CLTMPerfMax"),
            .pt = number(@"PPMPerfMax"),
            .ac = ac, .battery = battery,
            .normal = (!p.lowPowerModeEnabled && !pressure), .pressure=pressure};
  v.target = number(@"MaxGPUAbsolutePower");
  return v;
}
static BOOL clearState(View v, int expected) {
  return v.target == expected && v.chip == baseline && v.ppm == baseline &&
         v.ct == MPGPUUnrestricted && v.pt == MPGPUUnrestricted &&
         (v.ac || (allowBattery && v.battery && IOPSGetBatteryWarningLevel() == kIOPSLowBatteryWarningNone)) &&
         v.normal;
}
static void show(const char *tag, View v) {
  printf("%s %llu target=%d chip=%d ppm=%d cltm=%d ppmp=%d ac=%d normal=%d\n",
         tag, ns(), v.target, v.chip, v.ppm, v.ct, v.pt, v.ac, v.normal);
  fflush(stdout);
}
static kern_return_t submitAGX(int target) {
  NSDictionary *d = @{@"SetMaxGPUAbsolutePower": @YES, @"AbsoluteTarget": @((int64_t)target)};
  return IORegistryEntrySetCFProperties(agx, (__bridge CFDictionaryRef)d);
}
static inline int changeTarget(int from, int to) {
  if (from == to || !MPGPUAllowed(from) || !MPGPUAllowed(to))
    return 5;
  View v = view();
  // 撤回本会话仍持有的绝对目标时，热状态、电源或独立 PPM 预算可能已改变。
  if (to == baseline ? (v.target != from || v.chip != baseline) : !clearState(v, from)) {
    show("conflict", v);
    return 6;
  }
  kern_return_t rc = submitAGX(to);
  printf("request %llu %d -> %d status=0x%08x\n", ns(), from, to, rc);
  fflush(stdout);
  return rc ? 7 : 0;
}
static int connectGPU(void) {
  if (!match("hw.model", "Mac16,5") || !match("kern.osversion", "26A434"))
    return 65;
  agx = IOServiceGetMatchingService(kIOMainPortDefault,
                                    IOServiceMatching("AGXAcceleratorG16X"));
  if (!agx || ![prop(@"CFBundleIdentifier") isEqual:@"com.apple.AGXG16X"] ||
      number(@"gpu-core-count") != 32)
    return 66;
  return 0;
}
