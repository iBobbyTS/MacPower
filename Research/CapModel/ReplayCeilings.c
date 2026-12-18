/* 只回放随研究包保存的两种 CLPC 选档 CSV。每条记录只有一个簇的决策，
 * 其余簇使用空闲占位，绝不把不同时间的记录拼成同一次原厂决策。 */
#include "../../Sources/ClusterFrequencies.h"
#include "CapPolicy.h"
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
  unsigned lower[2], equal[2], clipped[2], missed[2], unchangedE;
} Counts;

static int replay(FILE *input, Counts totals[MPPerformanceCount]) {
  char line[256];
  if (!fgets(line, sizeof line, input))
    return 0;
  line[strcspn(line, "\r\n")] = 0;
  const char *header = line;
  if (!strncmp(header, "\xef\xbb\xbf", 3))
    header += 3;
  int indexed = !strcmp(header, "trace_ns,cluster,demand_index,limit_index,"
                                "selected_index,demand_MHz,limit_MHz,"
                                "selected_MHz,below_demand");
  if (!indexed && strcmp(header, "trace_ns,cluster,demand_MHz,"
                                 "merged_limit_MHz,selected_MHz"))
    return 0;
  unsigned long long last = 0;
  while (fgets(line, sizeof line, input)) {
    unsigned long long time;
    unsigned demand, limit, chosen;
    char name[3], extra;
    if (indexed) {
      unsigned di, li, si, below;
      int n =
          sscanf(line, "%19llu,%2[EP01],%2u,%2u,%2u,%4u,%4u,%4u,%1u %c", &time,
                 name, &di, &li, &si, &demand, &limit, &chosen, &below, &extra);
      if (n != 9 || name[0] != 'P' || di >= MPPerformanceCount ||
          li >= MPPerformanceCount || si >= MPPerformanceCount ||
          demand != mpPerformanceMHz[di] || limit != mpPerformanceMHz[li] ||
          chosen != mpPerformanceMHz[si] || below != (chosen < demand))
        return 0;
    } else if (sscanf(line, "%19llu,%2[EP01],%4u,%4u,%4u %c", &time, name,
                      &demand, &limit, &chosen, &extra) != 5) {
      return 0;
    }
    if (!time || time < last || time == UINT64_MAX)
      return 0;
    last = time;
    int e = !strcmp(name, "E"), p0 = !strcmp(name, "P0"),
        p1 = !strcmp(name, "P1");
    if (!(e || p0 || p1) || !mpIsClusterFrequency(demand, !e) ||
        !mpIsClusterFrequency(limit, !e) ||
        chosen != (demand < limit ? demand : limit))
      return 0;
    MPFactoryChoice row = {e ? chosen : 0, p0 ? chosen : 0, p1 ? chosen : 0,
                           0x3fff, 1};
    MPContext ctx = {time, 1, 0, 1};
    for (unsigned i = 0; i < MPPerformanceCount; ++i) {
      unsigned cap = mpPerformanceMHz[i];
      MPCapLease lease = {1, 0, UINT64_MAX, cap, 1, 1};
      MPSimulatedResult r = mp_simulate(row, lease, ctx);
      unsigned want = chosen < cap ? chosen : cap;
      if (r.reason != MP_APPLIED || r.choice.e != row.e ||
          r.choice.p0 != (p0 ? want : 0) || r.choice.p1 != (p1 ? want : 0) ||
          r.choice.core_mask != row.core_mask)
        return 0;
      Counts *c = &totals[i];
      if (e) {
        c->unchangedE++;
      } else {
        c->lower[p1] += chosen < cap;
        c->equal[p1] += chosen == cap;
        c->clipped[p1] += chosen > cap;
        c->missed[p1] += chosen < cap && limit >= cap;
      }
    }
  }
  return !ferror(input) && last != 0;
}

int main(int argc, char *argv[]) {
  Counts totals[MPPerformanceCount] = {0};
  if (argc < 2) {
    fputs("只读回放用法  replay-ceilings 选档.csv [其他选档.csv ...]\n",
          stderr);
    return 64;
  }
  for (int i = 1; i < argc; ++i) {
    FILE *input = fopen(argv[i], "r");
    int ok = input && replay(input, totals);
    if (input)
      fclose(input);
    if (!ok) {
      fprintf(stderr, "无法校验原厂选档或离线结果  %s\n", argv[i]);
      return 1;
    }
  }
  puts("上限MHz,P0保留低档,P0原档相等,P0裁剪,P0仅看上限会漏掉,"
       "P1保留低档,P1原档相等,P1裁剪,P1仅看上限会漏掉,E原样保留");
  for (unsigned i = 0; i < MPPerformanceCount; ++i) {
    const Counts *c = &totals[i];
    printf("%u", mpPerformanceMHz[i]);
    for (unsigned p = 0; p < 2; ++p)
      printf(",%u,%u,%u,%u", c->lower[p], c->equal[p], c->clipped[p],
             c->missed[p]);
    printf(",%u\n", c->unchangedE);
  }
  return fflush(stdout) || ferror(stdout) ? 1 : 0;
}
