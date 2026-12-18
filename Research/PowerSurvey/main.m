#import "SystemSnapshot.h"
#import "SignalReview.h"
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <sys/sysctl.h>
#import <time.h>
#import <unistd.h>
#if MP_LOCAL
#import "LocalTelemetry.h"
#endif

static double now(void) {
  return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e9;
}
static NSString *info(const char *key) {
  char buf[120] = {0};
  size_t n = sizeof(buf) - 1;
  if (sysctlbyname(key, buf, &n, NULL, 0))
    return @"unknown";
  return [NSString stringWithUTF8String:buf] ?: @"unknown";
}
static NSNumber *asNumber(id o) {
  return [o isKindOfClass:NSNumber.class] && isfinite([o doubleValue]) ? o
                                                                       : nil;
}
static NSString *fmt(id obj, NSString *fmt) {
  if (!asNumber(obj))
    return @"—";
  return [NSString stringWithFormat:fmt, [obj doubleValue]];
}
static void printReview(NSDictionary *s) {
  NSMutableString *line = [NSMutableString
      stringWithFormat:@"%.2fs  %@  热状态 %@  低电量模式 %@",
                       [s[@"elapsedS"] doubleValue], s[@"source"],
                       s[@"thermal"],
                       [s[@"lowPowerMode"] boolValue] ? @"开" : @"关"];
  if ([s[@"batteryPresent"] boolValue])
    [line appendFormat:@"  电量 %@%%", fmt(s[@"batteryPercent"], @"%.0f")];
  NSDictionary *d = s[@"local"];
  if (d) {
    [line
        appendFormat:@"  CPU 热点/均值 %@/%@°C  电池最高 %@°C  风扇 %@/%@ RPM",
                     fmt(d[@"cpuPeakC"], @"%.1f"), fmt(d[@"cpuMeanC"], @"%.1f"),
                     fmt(d[@"batteryMaxC"], @"%.1f"),
                     fmt(d[@"fan0RPM"], @"%.0f"), fmt(d[@"fan1RPM"], @"%.0f")];
    [line appendFormat:
              @"  CPU/封装/整机 %@/%@/%@ W  P0/P1/E 活跃均频 %@/%@/%@ MHz",
              fmt(d[@"cpuW"], @"%.1f"), fmt(d[@"packageW"], @"%.1f"),
              fmt(d[@"systemW"], @"%.1f"), fmt(d[@"P0"][@"meanMHz"], @"%.0f"),
              fmt(d[@"P1"][@"meanMHz"], @"%.0f"),
              fmt(d[@"E"][@"meanMHz"], @"%.0f")];
  }
  if (d[@"leastActiveCore"])
    [line appendFormat:@"  最低每核活跃度 %.1f%%",
                       100 * [d[@"leastActiveCore"] doubleValue]];
  puts(line.UTF8String);
  static NSArray *prev;
  NSArray *unreported = s[@"review"][@"unreported"];
  if (![unreported isEqual:prev] && unreported.count)
    printf("  系统未提供  %s（热警告 %s，CPU %s）\n",
           [[unreported componentsJoinedByString:@"、"] UTF8String],
           [s[@"warningRC"] UTF8String], [s[@"cpuStatusRC"] UTF8String]);
  prev = unreported;
  for (NSString *key in @[ @"signals", @"missing", @"transitions" ]) {
    NSArray *arr = s[@"review"][key];
    if (arr.count)
      printf("  %s  %s\n", [@{
               @"signals" : @"提示",
               @"missing" : @"缺项",
               @"transitions" : @"变化"
             }[key] UTF8String],
             [[arr componentsJoinedByString:@"、"] UTF8String]);
  }
}
static int help(int rc) {
  fprintf(
      rc ? stderr : stdout,
#if MP_LOCAL
      "macpower-observe [--local] [--jsonl] [--samples 1..3600] [--interval-ms "
      "250..5000]\n"
      "扩展模式可传 --cpu-notice-c 数值 或 --battery-notice-c "
      "数值，仅输出提示。\n"
      "--local 增加本机私有只读传感器。\n"
#else
      "macpower-public [--jsonl] [--samples 1..3600] [--interval-ms 250..5000]\n"
      "通用版只读取 macOS 公开指标。\n"
#endif
      "默认每秒读取一次系统状态，共 5 次。未读到的数值留空。\n"
      "不调频、不调风扇、不切换电源模式。无提示不代表没有降频或硬件异常。\n");
  return rc;
}
int main(int argc, char **argv) {
  @autoreleasepool {
    BOOL local = NO, json = NO;
    long n = 5, ms = 1000;
    NSNumber *cpuNotice = nil, *batteryNotice = nil;
    for (int i = 1; i < argc; i++) {
      if (!strcmp(argv[i], "--help"))
        return help(0);
      if (!strcmp(argv[i], "--local")) {
        local = YES;
        continue;
      }
      if (!strcmp(argv[i], "--jsonl")) {
        json = YES;
        continue;
      }
      BOOL cpuFlag = !strcmp(argv[i], "--cpu-notice-c");
      if (cpuFlag || !strcmp(argv[i], "--battery-notice-c")) {
        if (i + 1 >= argc)
          return help(64);
        char *end = NULL;
        double limit = strtod(argv[++i], &end);
        if (!argv[i][0] || *end || !isfinite(limit) || limit <= 0 ||
            limit > 160)
          return help(64);
        if (cpuFlag)
          cpuNotice = @(limit);
        else
          batteryNotice = @(limit);
        continue;
      }
      BOOL count = !strcmp(argv[i], "--samples");
      if ((!count && strcmp(argv[i], "--interval-ms")) || i + 1 >= argc)
        return help(64);
      char *tail;
      long value = strtol(argv[++i], &tail, 10);
      if (!argv[i][0] || *tail || value < (count ? 1 : 250) ||
          value > (count ? 3600 : 5000))
        return help(64);
      if (count)
        n = value;
      else
        ms = value;
    }
    if ((cpuNotice || batteryNotice) && !local)
      return help(64);
    NSString *model = info("hw.model"), *build = info("kern.osversion");
#if MP_LOCAL
    MPLocalTelemetry *add = nil;
    if (local) {
      if (![MPLocalTelemetry supportsModel:model build:build]) {
        fprintf(stderr, "扩展读数只适配 Mac16,5 的 14 核版、26A434。请移除 "
                        "--local 获取通用信息。\n");
        return 65;
      }
      add = [MPLocalTelemetry new];
      if (!add) {
        fprintf(stderr, "本机遥测初始化失败，请移除 --local 获取通用信息。\n");
        return 69;
      }
    }
#else
    if (local) {
      fprintf(stderr, "通用版没有私有读取模块。\n");
      return 65;
    }
#endif
    if (!json)
      printf("只读观测  %s  %s  工具不调整频率。热状态 0 正常、1 轻度、2 "
             "严重、3 危急。\n",
             model.UTF8String, build.UTF8String);
    double start = now(), interval = ms / 1000.0, deadline = start + interval;
    MPSignalReview *review = [MPSignalReview new];
    for (long i = 0; i < n; i++) {
      @autoreleasepool {
        double wait = deadline - now();
        if (wait > 0)
          [NSThread sleepForTimeInterval:wait];
        double sampleStart = now();
        deadline = sampleStart + interval;
        NSMutableDictionary *s = [@{
          @"model" : model,
          @"build" : build,
          @"elapsedS" : @(sampleStart - start),
          @"intervalS" : @(interval)
        } mutableCopy];
        MPReadSystemSnapshot(s);
        if (cpuNotice)
          s[@"cpuNoticeC"] = cpuNotice;
        if (batteryNotice)
          s[@"batteryNoticeC"] = batteryNotice;
#if MP_LOCAL
        if (add) {
          NSDictionary *v = [add snapshot];
          s[@"local"] = v ?: @{};
          if (v[@"lidClosed"])
            s[@"lidClosed"] = v[@"lidClosed"];
        }
#endif
        s[@"readMS"] = @((now() - sampleStart) * 1000);
        s[@"review"] = [review review:s];
        if (json) {
          NSData *data =
              [NSJSONSerialization dataWithJSONObject:s
                                              options:NSJSONWritingSortedKeys
                                                error:NULL];
          if (!data ||
              fwrite(data.bytes, 1, data.length, stdout) != data.length ||
              putchar('\n') == EOF)
            return 74;
        } else
          printReview(s);
        if (fflush(stdout))
          return 74;
      }
    }
    return 0;
  }
}
