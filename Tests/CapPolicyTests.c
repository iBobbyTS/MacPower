#include "CapPolicy.h"
#include <assert.h>
#include <stdio.h>
/* 独立的实机频表预期，避免生产表误删档位时测试也跟着漏测。 */
static const uint32_t performance[] = {1260, 1512, 1800, 2088, 2352, 2616, 2868,
                                       3096, 3300, 3468, 3624, 3756, 3828, 3888,
                                       3948, 3996, 4044, 4104, 4416, 4512};
static const uint32_t efficiency[] = {1020, 1404, 1788, 2112, 2352, 2532, 2592};
#define COUNT(a) (sizeof(a) / sizeof((a)[0]))
static unsigned cases;
static void verify(MPFactoryChoice input, MPCapLease lease, MPContext ctx,
                   enum MPReason why) {
  MPSimulatedResult r = mp_simulate(input, lease, ctx);
  assert(r.reason == why);
  assert(input.e == r.choice.e && input.core_mask == r.choice.core_mask);
  assert(input.valid == r.choice.valid);
  for (unsigned i = 0; i < 2; i++) {
    uint32_t v = i ? input.p1 : input.p0, out = i ? r.choice.p1 : r.choice.p0;
    uint32_t want = why == MP_APPLIED && v > lease.mode ? lease.mode : v;
    assert(out == want);
  }
  cases++;
}
int main(void) {
  MPContext c = {100, 11, 0, 1};
  MPCapLease l = {11, 50, 120, MP_CAP_3096, 1, 1};
  for (unsigned m = 0; m < COUNT(performance); m++) {
    l.mode = performance[m];
    for (unsigned e = 0; e < COUNT(efficiency); e++)
      for (unsigned i = 0; i < COUNT(performance); i++)
        for (unsigned j = 0; j < COUNT(performance); j++) {
          MPFactoryChoice x = {efficiency[e], performance[i], performance[j],
                               0x3fff, 1};
          verify(x, l, c, MP_APPLIED);
        }
  }
  printf("正常组合 %u\n", cases);
  for (unsigned m = 0; m < COUNT(performance); m++) {
    l.mode = performance[m];
    // 相同租期内两簇分别降档、升档、空闲。撤销后直接使用新的原厂选档。
    MPFactoryChoice sequence[] = {
        {2592, 4512, 4512, 0x3fff, 1}, {1020, 1260, 4512, 0x3fff, 1},
        {2532, 2868, 2868, 0x3fff, 1}, {1788, 1260, 2868, 0x3fff, 1},
        {0, 4512, 1260, 0x3ff0, 1},    {1404, 0, 4512, 0x3e0f, 1},
        {2112, 4512, 0, 0x01ff, 1},    {0, 0, 0, 0, 1},
        {2352, 4416, 4044, 0x3fff, 1}};
    for (unsigned i = 0; i < COUNT(sequence); i++) {
      MPContext step = c;
      step.now += i;
      verify(sequence[i], l, step, MP_APPLIED);
    }
    MPContext revoked = c;
    revoked.now += COUNT(sequence);
    revoked.revoke = 1;
    verify(sequence[0], l, revoked, MP_REVOKED);
    MPCapLease unsupported = l;
    unsupported.independent_input = 0;
    verify(sequence[0], unsupported, c, MP_UNAVAILABLE);
    MPContext unverified = c;
    unverified.factory_priority_verified = 0;
    verify(sequence[0], l, unverified, MP_UNAVAILABLE);
    l.mode = performance[m] - 1;
    verify(sequence[0], l, c, MP_INCOMPLETE);
    l.mode = performance[m] + 1;
    verify(sequence[0], l, c, MP_INCOMPLETE);
  }
  l.mode = MP_CAP_3756;
  MPFactoryChoice x = {1020, 4512, 1260, 0x227, 1};
  /* 两簇不对称、休眠后旧代、掉电、错档、计时错误、缺少独立接口。 */
  MPCapLease t = l;
  MPContext k = c;
  t.mode = 0;
  verify(x, t, c, MP_NO_LIMIT);
  t.mode = 3000;
  verify(x, t, c, MP_INCOMPLETE);
  t.mode = UINT32_MAX;
  verify(x, t, c, MP_INCOMPLETE);
  t = l;
  t.both_clusters = 0;
  verify(x, t, c, MP_INCOMPLETE);
  t = l;
  t.independent_input = 0;
  verify(x, t, c, MP_UNAVAILABLE);
  t = l;
  t.acquired = 101;
  verify(x, t, c, MP_EXPIRED);
  t = l;
  t.deadline = 100;
  verify(x, t, c, MP_EXPIRED);
  t = l;
  t.deadline = 0;
  verify(x, t, c, MP_EXPIRED);
  t = l;
  t.generation--;
  verify(x, t, c, MP_REVOKED);
  k = c;
  k.now = 120;
  verify(x, l, k, MP_EXPIRED);
  k.now = UINT64_MAX;
  verify(x, l, k, MP_EXPIRED);
  k = c;
  k.now = 50;
  verify(x, l, k, MP_APPLIED);
  k = c;
  k.revoke = 1;
  verify(x, l, k, MP_REVOKED);
  k = c;
  k.factory_priority_verified = 0;
  verify(x, l, k, MP_UNAVAILABLE);
  k = c;
  k.generation = 0;
  t = l;
  t.generation = 0;
  verify(x, t, k, MP_REVOKED);
  x.valid = 0;
  verify(x, l, c, MP_INCOMPLETE);
  x.valid = 1;
  x.p0 = 0;
  x.p1 = 2868;
  verify(x, l, c, MP_APPLIED);
  x.p0 = 1260;
  x.p1 = 4512;
  verify(x, l, c, MP_APPLIED);
  printf("合计 %u 次离线检查通过。未执行 CPU 调频。\n", cases);
  return 0;
}
