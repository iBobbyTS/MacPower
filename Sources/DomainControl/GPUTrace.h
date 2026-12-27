#pragma once
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#include "../GPUControl/PowerLevels.h"

// Mac16,5 / 26A434 only. AGX emits the actual update before the CLPC
// notification. A write by this app emits the first event alone.
typedef struct {
  uint64_t agxAt, nativeAt;
  int agxMW, nativeMW;
} GPUEvents;

// One serial ktrace queue produces events. The supervisor can also read
// this memory after a worker crash. Never wait on a dead writer's lock.
typedef struct {
  _Atomic uint64_t revision, agxAt, nativeAt;
  atomic_int agxMW, nativeMW;
} GPUStream;
static GPUStream *gpuStream;
static bool gpuEvents(GPUEvents *out) {
  for (int n=0;n<4;n++) {
    uint64_t seq=gpuStream->revision;
    if (seq&1) continue;
    GPUEvents v={gpuStream->agxAt,gpuStream->nativeAt,gpuStream->agxMW,gpuStream->nativeMW};
    if (seq==gpuStream->revision) { *out=v; return true; }
  }
  return false;
}
static int gpuMilliwatts(uint64_t raw) {
  uint32_t bits=(uint32_t)raw;
  float value;
  memcpy(&value,&bits,sizeof value);
  if (!isfinite(value) || value<=0 || value>INT32_MAX/1000) return 0;
  return (int)roundf(value*1000.0f);
}
enum { gpuPairTicks=2400, gpuFreshTicks=2400000 }; // 100 µs and 100 ms at 24 MHz
static void agxUpdate(const uint64_t *t) {
  if (!t[0] || t[0]<=gpuStream->agxAt) return;
  gpuStream->revision++;
  gpuStream->agxAt=t[0];
  gpuStream->agxMW=t[1] && t[1]<=INT32_MAX && t[1]==t[2] ? (int)t[1] : 0;
  gpuStream->revision++;
}
static bool nativeUpdate(const uint64_t *t) {
  uint64_t at=gpuStream->agxAt;
  int mw=gpuMilliwatts(t[1]);
  if (!at || at<=gpuStream->nativeAt || t[0]<at || t[0]-at>gpuPairTicks ||
      !mw || gpuStream->agxMW!=mw) return false;
  gpuStream->revision++;
  gpuStream->nativeMW=mw;
  gpuStream->nativeAt=at;
  gpuStream->revision++;
  return true;
}
static bool nativeMatches(GPUEvents v,int live,uint64_t now) {
  // At rest the factory may leave its hardware default unchanged for hours.
  if (live==MPGPUBase && !v.agxAt) return true;
  if (!v.agxAt || v.nativeAt!=v.agxAt || v.nativeMW!=live || v.agxMW!=live ||
      now<v.nativeAt || live<=0) return false;
  return live==MPGPUBase || now-v.nativeAt<=gpuFreshTicks;
}
