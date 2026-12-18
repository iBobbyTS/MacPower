#import "DomainTelemetry.h"
#include <time.h>
static int report(long count, long ms, BOOL json) {
  MPDomainTelemetry *meter = [MPDomainTelemetry new];
  if (meter.status)
    return meter.status;
  uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  if (!json)
    puts("只读   E MHz   E ΔmJ  GPU MHz  目标 W  滤波 W  GPU W   CPU W   封装 "
         "W  整机 W   风扇 RPM");
  int status = 0;
  for (long i = 0; i < count; i++) {
    @autoreleasepool {
      uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW),
               next = t0 + ms * 1000000ULL;
      if (now < next)
        [NSThread sleepForTimeInterval:(next - now) / 1e9];
      NSDictionary *v = [meter snapshot];
      if (!v)
        return meter.status;
      t0 = [v[@"uptimeNS"] unsignedLongLongValue];
      if (json) {
        NSData *line =
            [NSJSONSerialization dataWithJSONObject:v
                                            options:NSJSONWritingSortedKeys
                                              error:NULL];
        if (!line ||
            fwrite(line.bytes, 1, line.length, stdout) != line.length ||
            putchar('\n') == EOF) {
          status = 74;
          break;
        }
      } else {
        NSArray *cols = @[
          v[@"E"][@"meanMHz"] ?: NSNull.null, v[@"eDeltaMJ"] ?: NSNull.null,
          v[@"gpuMeanMHz"] ?: NSNull.null,
          v[@"MaxGPUAbsolutePower"] ?: NSNull.null,
          v[@"FilteredGPUPower"] ?: NSNull.null,
          v[@"gpuEnergyW"] ?: NSNull.null, v[@"cpuW"] ?: NSNull.null,
          v[@"packageW"] ?: NSNull.null, v[@"systemW"] ?: NSNull.null,
          v[@"fan0RPM"] ?: NSNull.null, v[@"fan1RPM"] ?: NSNull.null
        ];
        printf("%4ld", i + 1);
        for (unsigned j = 0; j < cols.count; j++) {
          if (cols[j] == NSNull.null)
            printf("      --");
          else
            printf((j == 0 || j == 2 || j >= 9) ? "%8.0f" : "%8.2f",
                   [cols[j] doubleValue] / (j == 3 || j == 4 ? 1000.0 : 1.0));
        }
        putchar('\n');
      }
      if (fflush(stdout)) {
        status = 74;
        break;
      }
    }
  }
  return status;
}
static int usage(int code) {
  fprintf(code ? stderr : stdout,
          "用法  macpower-domains [--samples 1..1200] [--interval-ms "
          "250..5000] [--jsonl]\n只读，仅支持 26A434 的 Mac16,5 14 核 CPU 和 "
          "32 核 GPU。-- 表示无数据或无活跃驻留。\n");
  return code;
}
#ifndef MP_DOMAIN_TEST
int main(int argc, char **argv) {
  @autoreleasepool {
    long n = 5, ms = 500;
    BOOL json = NO;
    for (int i = 1; i < argc; i++) {
      if (!strcmp(argv[i], "--help"))
        return usage(0);
      if (!strcmp(argv[i], "--jsonl")) {
        json = YES;
        continue;
      }
      BOOL count = !strcmp(argv[i], "--samples");
      if ((!count && strcmp(argv[i], "--interval-ms")) || ++i >= argc)
        return usage(64);
      char *tail = NULL;
      long k = strtol(argv[i], &tail, 10);
      if (!*argv[i] || *tail || k < (count ? 1 : 250) ||
          k > (count ? 1200 : 5000))
        return usage(64);
      if (count)
        n = k;
      else
        ms = k;
    }
    int rc = report(n, ms, json);
    if (rc)
      fprintf(stderr,
              "观测中止（%d）。65 为机型或频表不符，69 为订阅失败，70 "
              "为样本格式、单位或数据异常，74 为输出错误。\n",
              rc);
    return rc;
  }
}
#endif
