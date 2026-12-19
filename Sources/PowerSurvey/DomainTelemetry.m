#import "DomainTelemetry.h"
// Mac16,5 / 26A434 的用户态只读对照。原厂 CPU 和封装读数沿用 MPLocalTelemetry。
#import "LocalTelemetry.h"
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

extern CFMutableDictionaryRef IOReportCopyChannelsInGroup(CFStringRef,
                                                          CFStringRef, uint64_t,
                                                          uint64_t, uint64_t);
extern CFTypeRef IOReportCreateSubscription(void *, CFMutableDictionaryRef,
                                            CFMutableDictionaryRef *, int,
                                            CFTypeRef);
extern CFDictionaryRef IOReportCreateSamples(CFTypeRef, CFMutableDictionaryRef,
                                             CFTypeRef);
extern CFDictionaryRef IOReportCreateSamplesDelta(CFDictionaryRef,
                                                  CFDictionaryRef, CFTypeRef);
extern int IOReportStateGetCount(CFDictionaryRef);
extern CFStringRef IOReportStateGetNameForIndex(CFDictionaryRef, int);
extern int64_t IOReportStateGetResidency(CFDictionaryRef, int);
extern int64_t IOReportSimpleGetIntegerValue(CFDictionaryRef, int);
extern CFStringRef IOReportChannelGetUnitLabel(CFDictionaryRef);

static uint64_t nanos(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static id readKey(io_service_t s, NSString *key) {
  return s ? CFBridgingRelease(IORegistryEntryCreateCFProperty(
                 s, (__bridge CFStringRef)key, NULL, 0))
           : nil;
}
static NSString *info(const char *k) {
  char b[128] = {0};
  size_t n = sizeof b;
  return sysctlbyname(k, b, &n, NULL, 0) == 0 && n && n <= sizeof b && !b[n - 1]
             ? [NSString stringWithUTF8String:b]
             : nil;
}
static NSString *channelName(NSDictionary *c) {
  NSArray *a = c[@"LegendChannel"];
  if (![a isKindOfClass:NSArray.class] || a.count < 2)
    return nil;
  if (a.count > 2 && [a[2] isKindOfClass:NSString.class] && [a[2] length])
    return a[2];
  if (![a[0] isKindOfClass:NSNumber.class])
    return nil;
  uint64_t bits = [a[0] unsignedLongLongValue];
  char s[9] = {0};
  int begin = 8;
  while (bits && begin) {
    s[--begin] = bits & 255;
    bits >>= 8;
  }
  return [NSString stringWithUTF8String:s + begin];
}
static NSString *kind(NSDictionary *c) {
  if (![c isKindOfClass:NSDictionary.class])
    return nil;
  NSString *g = c[@"IOReportGroupName"], *s = c[@"IOReportSubGroupName"],
           *n = channelName(c);
  if (!n)
    return nil;
  if ([g isEqual:@"Energy Model"])
    return (@{
      @"EACC_CPU" : @"eDeltaMJ",
      @"PACC0_CPU" : @"p0DeltaMJ",
      @"PACC1_CPU" : @"p1DeltaMJ",
      @"CPU Energy" : @"cpuDeltaMJ",
      @"GPU Energy" : @"gpuEnergyW",
      @"GPU" : @"gpuDeltaMJ",
      @"DRAM" : @"dramDeltaMJ",
      @"ANE" : @"aneDeltaMJ"
    })[n];
  if ([g isEqual:@"GPU Stats"])
    return (@{
      @"GPU Performance States" : @"gpuTicks",
      @"GPU Power Controller States" : @"controlTicks",
      @"CLTM-induced GPU Performance States" : @"gpuCltmTicks"
    })[s ?: @""];
  if ([g isEqual:@"PPM Stats"] && [s isEqual:@"CPMS Power Reduction"] &&
      [@[ @"SysInst", @"Sys100ms", @"Sys1s" ] containsObject:n])
    return n;
  return nil;
}
// 保留硬件档位下标。不同档可能同频，频率也可能随下标下降。
static NSArray *gpuTable(NSData *raw) {
  if (![raw isKindOfClass:NSData.class] || raw.length != 16 * 8)
    return nil;
  NSMutableArray *table = [NSMutableArray array];
  for (int i = 0; i < 16; i++) {
    uint32_t f = 0;
    [raw getBytes:&f range:NSMakeRange(i * 8, 4)];
    if ((i == 0 && f) || (i && (f < 100000000 || f > 3000000000u)))
      return nil;
    [table addObject:@(f / 1e6)];
  }
  return table;
}
static NSDictionary *activeGPU(NSArray *mhz, NSDictionary *ticks) {
  if (mhz.count != 16 || !ticks.count)
    return nil;
  double active = 0, total = 0, sum = 0, top = 0;
  for (NSString *k in ticks) {
    NSNumber *t = ticks[k];
    if (![t isKindOfClass:NSNumber.class] || t.longLongValue < 0)
      return nil;
    total += t.doubleValue;
    if ([k isEqual:@"OFF"])
      continue;
    if (k.length < 2 || ![k hasPrefix:@"P"])
      return nil;
    NSInteger i = [[k substringFromIndex:1] integerValue];
    if (i < 1 || i > 15 ||
        ![[NSString stringWithFormat:@"P%ld", (long)i] isEqual:k])
      return nil;
    if (!t.longLongValue)
      continue;
    double f = [mhz[i] doubleValue];
    sum += f * t.doubleValue;
    active += t.doubleValue;
    top = fmax(f, top);
  }
  if (total <= 0)
    return nil;
  if (active == 0)
    return @{@"gpuActive" : @0};
  return @{
    @"gpuActive" : @(active / total),
    @"gpuMeanMHz" : @(sum / active),
    @"gpuTopMHz" : @(top)
  };
}
static NSNumber *energyValue(NSString *key, NSString *unit, int64_t delta,
                             uint64_t dt) {
  if (delta < 0 || !dt)
    return nil;
  BOOL gpu = [key isEqual:@"gpuEnergyW"];
  if (![unit isEqual:gpu ? @"nJ" : @"mJ"])
    return nil;
  // PMGR 按批发布毫焦，不能把批量增量解释成一个短采样窗口的功率。
  if (!gpu)
    return @(delta);
  double w = delta / (double)dt;
  return isfinite(w) && w >= 0 && w < 1000 ? @(w) : nil;
}
static NSMutableDictionary *selectChannels(void) {
  NSMutableArray *chosen = [NSMutableArray array];
  NSMutableSet *seen = [NSMutableSet set];
  for (NSString *g in @[ @"GPU Stats", @"Energy Model", @"PPM Stats" ]) {
    NSDictionary *all = CFBridgingRelease(
        IOReportCopyChannelsInGroup((__bridge CFStringRef)g, NULL, 0, 0, 0));
    if (![all isKindOfClass:NSDictionary.class] ||
        ![all[@"IOReportChannels"] isKindOfClass:NSArray.class])
      return nil;
    for (NSDictionary *c in all[@"IOReportChannels"]) {
      NSString *key = kind(c);
      if (!key)
        continue;
      if ([seen containsObject:key])
        return nil;
      [seen addObject:key];
      [chosen addObject:c];
    }
  }
  if (chosen.count != ([seen containsObject:@"aneDeltaMJ"] ? 14u : 13u))
    return nil;
  return [@{@"IOReportChannels" : chosen} mutableCopy];
}
static NSDictionary *measure(NSDictionary *sample, uint64_t dt, NSArray *mhz) {
  if (!dt || ![sample isKindOfClass:NSDictionary.class] ||
      ![sample[@"IOReportChannels"] isKindOfClass:NSArray.class])
    return nil;
  NSMutableDictionary *s = [NSMutableDictionary dictionary];
  for (NSDictionary *c in sample[@"IOReportChannels"]) {
    NSString *key = kind(c);
    if (!key || s[key])
      return nil;
    CFDictionaryRef z = (__bridge CFDictionaryRef)c;
    NSString *unit = (__bridge NSString *)IOReportChannelGetUnitLabel(z);
    NSArray *header = c[@"LegendChannel"];
    if (![header isKindOfClass:NSArray.class] || header.count < 2 || ![header[1] isKindOfClass:NSNumber.class])
      return nil;
    int fmt = [header[1] intValue] & 255;
    if ([key hasSuffix:@"W"] || [key hasSuffix:@"DeltaMJ"]) {
      if (fmt != 1)
        return nil;
      NSNumber *w =
          energyValue(key, unit, IOReportSimpleGetIntegerValue(z, 0), dt);
      if (!w)
        return nil;
      s[key] = w;
    } else {
      if (fmt != 2 || ![unit isEqual:@"24Mticks"])
        return nil;
      int count = IOReportStateGetCount(z);
      int expected = [key isEqual:@"gpuTicks"]       ? 16
                     : [key isEqual:@"gpuCltmTicks"] ? 17
                     : [key isEqual:@"controlTicks"] ? 20
                                                     : 12;
      if (count != expected)
        return nil;
      NSMutableDictionary *ticks = [NSMutableDictionary dictionary];
      NSMutableSet *labels = [NSMutableSet set];
      for (int j = 0; j < count; j++) {
        NSString *label =
            (__bridge NSString *)IOReportStateGetNameForIndex(z, j);
        int64_t t = IOReportStateGetResidency(z, j);
        if (!label.length || [labels containsObject:label] || t < 0)
          return nil;
        if ([key isEqual:@"gpuTicks"] &&
            ![label isEqual:j ? [NSString stringWithFormat:@"P%d", j] : @"OFF"])
          return nil;
        [labels addObject:label];
        if (t)
          ticks[label] = @(t);
      }
      // 零增量直方图不代表其他能量或测温通道失效。空表没有可推断的活跃率。
      s[key] = ticks;
    }
  }
  if (s.count != (s[@"aneDeltaMJ"] ? 14u : 13u))
    return nil;
  NSDictionary *gpu = [s[@"gpuTicks"] count] ? activeGPU(mhz, s[@"gpuTicks"]) : @{};
  if (!gpu)
    return nil;
  [s addEntriesFromDictionary:gpu];
  s[@"domainWindowS"] = @(dt / 1e9);
  return s;
}
static void publicState(NSMutableDictionary *s) {
  NSProcessInfo *p = NSProcessInfo.processInfo;
  s[@"lowPower"] = @(p.lowPowerModeEnabled);
  s[@"thermal"] = @(p.thermalState);
  CFTypeRef power = IOPSCopyPowerSourcesInfo();
  if (power) {
    NSString *name =
        (__bridge NSString *)IOPSGetProvidingPowerSourceType(power);
    if ([name isEqual:@kIOPMACPowerKey])
      s[@"source"] = @"AC";
    if ([name isEqual:@kIOPMBatteryPowerKey])
      s[@"source"] = @"battery";
    CFRelease(power);
  }
}
static void agxState(io_service_t service, NSMutableDictionary *out) {
  for (NSString *key in @[
         @"MaxGPUAbsolutePower", @"FilteredGPUPower", @"GPUMaxPower",
         @"PPMGPUPowerMax", @"PPMPerfMax", @"CLTMPerfMax",
         @"GPUCLPCDynamicSplitRatio"
       ]) {
    id n = readKey(service, key);
    if ([n isKindOfClass:NSNumber.class])
      out[key] = n;
  }
  // 仅保留此构建返回的 16 字节块中的第三个原始字段，不推断官方热阈值。
  NSData *temp = readKey(service, @"GPUMtrMaxOverallTemp");
  if ([temp isKindOfClass:NSData.class] && temp.length == 16) {
    uint32_t data[4] = {0};
    [temp getBytes:data length:16];
    if (!data[1] && !data[3] && data[2] > 0 && data[2] < 160)
      out[@"gpuMtrMaxRaw"] = @(data[2]);
  }
}

@implementation MPDomainTelemetry {
  io_service_t agx;
  CFMutableDictionaryRef channels;
  CFTypeRef stream;
  CFDictionaryRef last;
  MPLocalTelemetry *base;
  NSArray *mhz;
  uint64_t start, t0;
  BOOL started;
}
- (instancetype)init {
  if ((self = [super init]))
    _status = [self connect];
  return self;
}
- (NSArray<NSNumber *> *)gpuTableMHz {
  return mhz ?: @[];
}
- (int)connect {
  if (![MPLocalTelemetry supportsModel:info("hw.model")
                                 build:info("kern.osversion")])
    return 65;
  agx = IOServiceGetMatchingService(kIOMainPortDefault,
                                    IOServiceMatching("AGXAccelerator"));
  io_service_t pmgr = IOServiceGetMatchingService(
      kIOMainPortDefault, IOServiceNameMatching("pmgr"));
  io_service_t sgx = IOServiceGetMatchingService(kIOMainPortDefault,
                                                 IOServiceNameMatching("sgx"));
  NSData *table = readKey(pmgr, @"voltage-states9"),
         *other = readKey(sgx, @"perf-states");
  mhz = gpuTable(table);
  if (pmgr)
    IOObjectRelease(pmgr);
  if (sgx)
    IOObjectRelease(sgx);
  int status = 65;
  do {
    if (!agx ||
        ![readKey(agx, @"CFBundleIdentifier") isEqual:@"com.apple.AGXG16X"] ||
        ![readKey(agx, @"gpu-core-count") isEqual:@32] || !mhz ||
        ![other isKindOfClass:NSData.class] || other.length != 4 * 128 ||
        ![[other subdataWithRange:NSMakeRange(0, 128)] isEqual:table])
      break;
    BOOL matched = YES;
    for (int j = 1; j < 4; j++)
      if (![gpuTable([other subdataWithRange:NSMakeRange(j * 128, 128)])
              isEqual:mhz])
        matched = NO;
    if (!matched)
      break;
    status = 69;
    base = [MPLocalTelemetry new];
    NSMutableDictionary *sel = selectChannels();
    if (!base || !sel)
      break;
    stream = IOReportCreateSubscription(
        NULL, (__bridge CFMutableDictionaryRef)sel, &channels, 0, NULL);
    if (!stream || !channels)
      break;
    last = IOReportCreateSamples(stream, channels, NULL);
    if (!last)
      break;

    t0 = start = nanos();
    status = 0;
  } while (0);
  return status;
}
- (NSDictionary *)snapshot {
  if (_status)
    return nil;
  CFDictionaryRef cur = IOReportCreateSamples(stream, channels, NULL);
  uint64_t end = nanos();
  if (!cur) {
    _status = 69;
    return nil;
  }
  NSDictionary *delta =
      CFBridgingRelease(IOReportCreateSamplesDelta(last, cur, NULL));
  CFRelease(last);
  last = cur;
  NSMutableDictionary *v = [measure(delta, end - t0, mhz) mutableCopy];
  t0 = end;
  if (!v) {
    _status = 70;
    return nil;
  }
  v[@"uptimeNS"] = @(end);
  v[@"elapsedS"] = @((end - start) / 1e9);
  if (!started)
    v[@"gpuTableMHz"] = mhz;
  agxState(agx, v);
  NSDictionary *cpu = [base snapshot];
  if (!cpu) {
    _status = 70;
    return nil;
  }
  [v addEntriesFromDictionary:cpu];
  [v addEntriesFromDictionary:[base gpuTemperatures]];
  started = YES;
  publicState(v);
  v[@"readMS"] = @((nanos() - end) / 1e6);

  return v;
}
- (void)dealloc {
  if (last)
    CFRelease(last);
  if (channels)
    CFRelease(channels);
  if (stream)
    CFRelease(stream);
  if (agx)
    IOObjectRelease(agx);
}
@end
