#ifndef MACPOWER_CLUSTER_FREQUENCIES_H
#define MACPOWER_CLUSTER_FREQUENCIES_H

/* Mac16,5 · 26A434。PMGR 的两张 P 簇表相同。按活跃档序列出 MHz。
 * 0 表示没有活跃档或没有附加请求，不在频表内。 */
static const unsigned mpPerformanceMHz[] = {
    1260, 1512, 1800, 2088, 2352, 2616, 2868, 3096, 3300, 3468,
    3624, 3756, 3828, 3888, 3948, 3996, 4044, 4104, 4416, 4512};
static const unsigned mpEfficiencyMHz[] = {1020, 1404, 1788, 2112,
                                           2352, 2532, 2592};
enum {
  MPPerformanceCount = sizeof(mpPerformanceMHz) / sizeof(mpPerformanceMHz[0]),
  MPEfficiencyCount = sizeof(mpEfficiencyMHz) / sizeof(mpEfficiencyMHz[0])
};

static inline int mpIsClusterFrequency(unsigned mhz, int performance) {
  const unsigned *table = performance ? mpPerformanceMHz : mpEfficiencyMHz;
  unsigned count = performance ? MPPerformanceCount : MPEfficiencyCount;
  for (unsigned i = 0; i < count; ++i)
    if (mhz == table[i])
      return 1;
  return 0;
}

#endif
