// 只在已核对的 26A434 机型及核心配置启用。
// 能耗描述和 SMC 布局参考 macmon 0.12.2，见 macmon-LICENSE.txt。
#import "LocalTelemetry.h"
#include "../ClusterFrequencies.h"
#import "SMCReadings.h"
#import <IOKit/IOKitLib.h>
#import <sys/sysctl.h>
#import <time.h>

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

static int sysNumber(const char *key) {
  int x = 0;
  size_t size = sizeof(x);
  return sysctlbyname(key, &x, &size, NULL, 0) == 0 && size == sizeof(x) ? x
                                                                         : -1;
}
static id property(io_service_t service, CFStringRef key) {
  if (!service)
    return nil;
  return CFBridgingRelease(
      IORegistryEntryCreateCFProperty(service, key, NULL, 0));
}
static NSNumber *numeric(io_service_t svc, CFStringRef key) {
  id v = property(svc, key);
  return [v isKindOfClass:NSNumber.class] && isfinite([v doubleValue]) ? v
                                                                       : nil;
}
typedef struct {
  CFTypeRef handle;
  CFMutableDictionaryRef channels;
  CFDictionaryRef previous;
  uint64_t uptime;
} SampleStream;
static void closeStream(SampleStream *s) {
  if (s->previous)
    CFRelease(s->previous);
  if (s->channels)
    CFRelease(s->channels);
  if (s->handle)
    CFRelease(s->handle);
  *s = (SampleStream){0};
}
static void subscribe(SampleStream *s, NSMutableDictionary *channels) {
  if (!channels)
    return;
  s->handle = IOReportCreateSubscription(
      NULL, (__bridge CFMutableDictionaryRef)channels, &s->channels, 0, NULL);
  if (!s->handle || !s->channels) {
    closeStream(s);
    return;
  }
  s->previous = IOReportCreateSamples(s->handle, s->channels, NULL);
  s->uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}
static NSArray *readDelta(SampleStream *s, uint64_t *duration) {
  if (!s->handle)
    return nil;
  CFDictionaryRef curr = IOReportCreateSamples(s->handle, s->channels, NULL);
  uint64_t stop = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  *duration = stop > s->uptime ? stop - s->uptime : 0;
  NSDictionary *delta = nil;
  if (s->previous) {
    if (curr && *duration)
      delta = CFBridgingRelease(
          IOReportCreateSamplesDelta(s->previous, curr, NULL));
    CFRelease(s->previous);
  }
  s->previous = curr;
  s->uptime = stop;
  if (![delta isKindOfClass:NSDictionary.class])
    return nil;
  NSArray *a = delta[@"IOReportChannels"];
  return [a isKindOfClass:NSArray.class] ? a : nil;
}
static NSMutableDictionary *counter(uint64_t registry, uint64_t key,
                                    NSString *label) {
  return [@{
    @"DriverName" : @"AppleCLPC",
    @"DriverID" : @(registry),
    @"IOReportGroupName" : @"CLPC",
    @"IOReportSubGroupName" : @"Energy Counters",
    @"LegendChannel" : @[ @(key), @(0x100020001ULL), label ],
    @"IOReportChannelInfo" :
        @{@"IOReportChannelUnit" : @((3ULL << 56) | (118ULL << 32))}
  } mutableCopy];
}
static NSString *channelLabel(NSDictionary *channel) {
  NSArray *v = channel[@"LegendChannel"];
  return [v isKindOfClass:NSArray.class] && v.count >= 3 &&
                 [v[2] isKindOfClass:NSString.class]
             ? v[2]
             : nil;
}
static NSDictionary *states(NSDictionary *channel, BOOL isP) {
  int n = isP ? MPPerformanceCount : MPEfficiencyCount;
  const unsigned *table = isP ? mpPerformanceMHz : mpEfficiencyMHz;
  CFDictionaryRef ref = (__bridge CFDictionaryRef)channel;
  if (IOReportStateGetCount(ref) != n + 2)
    return nil;
  double busy = 0, off = 0, sum = 0;
#ifdef MP_CLUSTER_OBSERVER
  int64_t inactive[2] = {0};
#endif
  unsigned low = 0, high = 0;
  NSMutableDictionary *ticks = [NSMutableDictionary dictionary];
  for (int i = 0; i < n + 2; i++) {
    NSString *name = (__bridge NSString *)IOReportStateGetNameForIndex(ref, i);
    NSString *expected =
        i < 2 ? (i ? @"IDLE" : @"DOWN")
              : [NSString stringWithFormat:@"V%dP%d", i - 2, n + 1 - i];
    int64_t t = IOReportStateGetResidency(ref, i);
    if (t < 0 || ![name isEqual:expected])
      return nil;
    if (i < 2) {
#ifdef MP_CLUSTER_OBSERVER
      inactive[i] = t;
#endif
      off += t;
      continue;
    }
    if (!t)
      continue;
    unsigned mhz = table[i - 2];
    busy += t;
    sum += t * (double)mhz;
    ticks[@(mhz).stringValue] = @(t);
    if (!low)
      low = mhz;
    high = mhz;
  }
  if (busy + off <= 0)
    return nil;
  NSMutableDictionary *d = [@{
    @"active" : @(busy / (busy + off)),
#ifdef MP_CLUSTER_OBSERVER
    @"downTicks" : @(inactive[0]),
    @"idleTicks" : @(inactive[1]),
#endif
    @"ticksByMHz" : ticks
  } mutableCopy];
  if (busy > 0) {
    d[@"meanMHz"] = @(sum / busy);
    d[@"minMHz"] = @(low);
    d[@"maxMHz"] = @(high);
  }
  return d;
}
@implementation MPLocalTelemetry {
  SampleStream _energy, _frequency;
  io_service_t _pmgr, _root;
  BOOL _useSMC;
}
+ (NSArray<NSNumber *> *)clusterFrequencies:(BOOL)performance {
  const unsigned *table = performance ? mpPerformanceMHz : mpEfficiencyMHz;
  size_t n = performance ? MPPerformanceCount : MPEfficiencyCount;
  NSMutableArray *values = [NSMutableArray arrayWithCapacity:n];
  for (size_t i = 0; i < n; i++)
    [values addObject:@(table[i])];
  return values;
}
+ (BOOL)supportsModel:(NSString *)model build:(NSString *)build {
  return [model isEqual:@"Mac16,5"] && [build isEqual:@"26A434"] &&
         sysNumber("hw.logicalcpu") == 14 &&
         sysNumber("hw.perflevel0.physicalcpu") == 10 &&
         sysNumber("hw.perflevel1.physicalcpu") == 4;
}
- (instancetype)init {
  self = [super init];
  if (!self)
    return nil;
  _pmgr = IOServiceGetMatchingService(kIOMainPortDefault,
                                      IOServiceMatching("AppleT6041PMGR"));
  _root = IOServiceGetMatchingService(kIOMainPortDefault,
                                      IOServiceMatching("IOPMrootDomain"));
  _useSMC = sensor_init();
  NSMutableDictionary *g = CFBridgingRelease(
      IOReportCopyChannelsInGroup(CFSTR("CPU Stats"), NULL, 0, 0, 0));
  subscribe(&_frequency, g);
  io_service_t clpc = IOServiceGetMatchingService(
      kIOMainPortDefault, IOServiceMatching("AppleCLPC"));
  uint64_t rid = 0;
  if (clpc &&
      [property(clpc, CFSTR("CFBundleIdentifier"))
          isEqual:@"com.apple.driver.AppleT6041CLPC"] &&
      !IORegistryEntryGetRegistryEntryID(clpc, &rid)) {
    NSMutableArray *c = [NSMutableArray
        arrayWithObjects:counter(rid, 0x10263cf1f0ULL, @"CPU Energy"),
                         counter(rid, 0x09f70848a3ULL, @"Package Energy"), nil];
    subscribe(&_energy, [@{@"IOReportChannels" : c} mutableCopy]);
  }
  if (clpc)
    IOObjectRelease(clpc);
  return self;
}
- (NSDictionary *)snapshot {
  NSMutableDictionary *v = [NSMutableDictionary dictionary];
  uint64_t ns = 0;
  NSArray *f = readDelta(&_frequency, &ns);
  if (f)
    v[@"residencyWindowS"] = @(ns / 1e9);
  NSDictionary *keys = @{@"ECPU" : @"E", @"PCPU" : @"P0", @"PCPU1" : @"P1"};
  NSMutableSet *seen = [NSMutableSet set];
  NSMutableDictionary *cores = [NSMutableDictionary dictionary];
  unsigned pCount = 0, eCount = 0;
  BOOL good = YES;
  double minimum = 1;
  for (NSDictionary *channel in f) {
    if ([channel isKindOfClass:NSDictionary.class] &&
        [channel[@"IOReportSubGroupName"]
            isEqual:@"CPU Core Performance States"]) {
      NSArray *header = channel[@"LegendChannel"];
      if (![header isKindOfClass:NSArray.class] ||
          ![header.firstObject isKindOfClass:NSNumber.class]) {
        good = NO;
        continue;
      }
      uint64_t value = [header.firstObject unsignedLongLongValue];
      char name[9] = {0};
      for (int j = 0; j < 8; j++)
        name[j] = (char)(value >> (56 - j * 8));
      NSString *label = [NSString stringWithUTF8String:name];
      if (!label.length || (name[0] != 'E' && name[0] != 'P') || cores[label]) {
        good = NO;
        continue;
      }
      BOOL isP = name[0] == 'P';
      NSDictionary *core = states(channel, isP);
      if (!core) {
        good = NO;
        continue;
      }
      if (isP)
        pCount++;
      else
        eCount++;
      cores[label] = core[@"active"];
      minimum = fmin(minimum, [core[@"active"] doubleValue]);
      continue;
    }
    if (![channel isKindOfClass:NSDictionary.class] ||
        ![channel[@"IOReportSubGroupName"]
            isEqual:@"CPU Complex Performance States"])
      continue;
    NSString *name = channelLabel(channel), *key = name ? keys[name] : nil;
    if (!key)
      continue;
    if ([seen containsObject:key]) {
      [v removeObjectForKey:key];
      continue;
    }
    [seen addObject:key];
    v[key] = states(channel, ![key isEqual:@"E"]);
  }
  if (good && pCount == 10 && eCount == 4 && cores.count == 14) {
    v[@"coreActive"] = cores;
    v[@"leastActiveCore"] = @(minimum);
  }
  NSArray *en = readDelta(&_energy, &ns);
  if (en.count == 2 && ns) {
    v[@"energyWindowS"] = @(ns / 1e9);
    for (NSDictionary *ch in en) {
      if (![ch isKindOfClass:NSDictionary.class])
        continue;
      NSString *name = channelLabel(ch);
      NSString *key =
          [name isEqual:@"CPU Energy"]
              ? @"cpuW"
              : ([name isEqual:@"Package Energy"] ? @"packageW" : nil);
      if (!key)
        continue;
      int64_t x =
          IOReportSimpleGetIntegerValue((__bridge CFDictionaryRef)ch, 0);
      if (x >= 0 && x / (double)ns < 1000)
        v[key] = @(x / (double)ns);
    }
  }
  v[@"P0Fixed"] = numeric(_pmgr, CFSTR("ApplePMGRPCPUFixedFreq"));
  v[@"P1Fixed"] = numeric(_pmgr, CFSTR("ApplePMGRPCPU1FixedFreq"));
  v[@"EFixed"] = numeric(_pmgr, CFSTR("ApplePMGRECPUFixedFreq"));
  int hold=sysNumber("kern.suspend_cluster_powerdown");
  if (hold==0 || hold==1) v[@"clusterHold"]=@(hold);
  if (_pmgr && (!v[@"P0Fixed"] || !v[@"P1Fixed"])) {
    CFMutableDictionaryRef properties=NULL;
    if (IORegistryEntryCreateCFProperties(_pmgr,&properties,NULL,0)==KERN_SUCCESS && properties) {
      NSDictionary *all=CFBridgingRelease(properties);
      if (!all[@"ApplePMGRPCPUFixedFreq"]) v[@"P0Unpublished"]=@YES;
      if (!all[@"ApplePMGRPCPU1FixedFreq"]) v[@"P1Unpublished"]=@YES;
    }
  }
  v[@"lidClosed"] = numeric(_root, CFSTR("AppleClamshellState"));
  if (_useSMC)
    smcSnapshot(v);
  return v;
}
- (NSDictionary *)gpuTemperatures {
  if (!_useSMC)
    return @{};
  static const char *keys[] = {
      "Tg04", "Tg05", "Tg0K", "Tg0L", "Tg0R", "Tg0S", "Tg0X", "Tg0Y", "Tg0d",
      "Tg0e", "Tg0j", "Tg0k", "Tg0y", "Tg0z", "Tg1E", "Tg1F", "Tg1U", "Tg1V",
      "Tg1c", "Tg1d", "Tg1k", "Tg1l", "Tg21", "Tg22", "Tg2H", "Tg2I", "Tg2P",
      "Tg2Q", "Tg2X", "Tg2Y", "Tg2f", "Tg2g", "Tg2n", "Tg2o", "Tg33", "Tg34",
      "Tg3J", "Tg3K", "Tg3Z", "Tg3a", "Tg3h", "Tg3i", "Tg3p", "Tg3q"};
  const size_t count = sizeof(keys) / sizeof(keys[0]);
  double sum = 0, peak = -INFINITY;
  size_t valid = 0;
  for (size_t i = 0; i < count; ++i) {
    NSNumber *v = readNumeric(keys[i], "flt ", 1, 160);
    if (!v)
      continue;
    valid++;
    peak = fmax(peak, v.doubleValue);
    sum += v.doubleValue;
  }
  if (valid != count)
    return @{@"gpuSensorCount" : @(valid)};
  return @{
    @"gpuSensorCount" : @(valid),
    @"gpuPeakC" : @(peak),
    @"gpuMeanC" : @(sum / count)
  };
}
- (void)dealloc {
  if (conn) {
    IOServiceClose(conn);
    conn = 0;
  }
  if (_pmgr)
    IOObjectRelease(_pmgr);
  if (_root)
    IOObjectRelease(_root);
  closeStream(&_frequency);
  closeStream(&_energy);
}
@end
