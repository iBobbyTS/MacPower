#pragma once

// 26A434、Mac16,5、32 核 G16X 上核验过的协议常量，单位为 mW。
// 更换控制域须重新验证协议。用户目标和告警门槛见 Defaults.json。
enum { MPGPULow = 20000, MPGPUMid = 32000, MPGPUBase = 112899, MPGPUUnrestricted = 65536 };

enum { MPGPUFloorW = 5, MPGPUCeilingW = 50 };
static inline int MPGPUAllowed(unsigned long long target) {
  return target == MPGPUBase || (target >= MPGPUFloorW * 1000 &&
         target <= MPGPUCeilingW * 1000 && target % 1000 == 0);
}
