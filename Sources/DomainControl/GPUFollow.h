#pragma once
// Included by DomainSession.m after the shared recovery journal and CPU gate.
// The worker is the only writer until it exits. A GPU pair contains app values
// only. The pre-write factory value never grants ownership of a shared field.
static unsigned gpuPhase;
static int loggedCap;
static unsigned gpuWrites, gpuLost, gpuSkipped;
static uint64_t lastGPUEvent, restoredFrom, restoredUntil;

static bool gpuNative(GPUEvents v,int live,uint64_t now) {
  return nativeMatches(v,live,now) ||
         (live==baseline && v.agxMW==baseline && restoredFrom &&
          restoredFrom<=v.agxAt && v.agxAt<=restoredUntil);
}
static bool stillOurs(GPUEvents v,int live) {
  uint64_t pair=shared->pair[3];
  if (!pair || live<=0) return false;
  uint64_t start=shared->gpuStart, end=shared->gpuEnd;
  // A later AGX event supersedes our write even if the number is identical.
  // CLPC can also write inside the call, just before our own AGX event.
  if (!owns(pair,live) || (end && v.agxAt>end) ||
      (v.nativeAt>=start && v.nativeAt && v.nativeAt==v.agxAt && v.nativeMW==live)) {
    shared->pair[3]=0;
    gpuLost++;
    return false;
  }
  if (v.nativeAt && v.nativeAt>=start && (!end || v.nativeAt<=end) &&
      v.nativeMW>0 && v.nativeMW<shared->gpuBase) {
    shared->gpuBase=v.nativeMW;
  }
  return true;
}

// First allow a pending driver update to take effect. A number outside the
// transaction, including a newer factory event at the same wattage, is left alone.
static bool releaseGPU(void) {
  if (!shared->pair[3]) return true;
  int live=number(@"MaxGPUAbsolutePower");
  GPUEvents v;
  if (live<=0 || !gpuEvents(&v)) return false;
  if (!stillOurs(v,live)) return true;
  // Audit failure blocks new caps but must not prevent a best-effort return.
  recordEvent(true,"clear domain=3 value=%d prior=%d",live,(int)shared->gpuBase);
  usleep(25000);
  if (number(@"GPUMaxPower")!=baseline) return false;
  live=number(@"MaxGPUAbsolutePower");
  if (live<=0 || !gpuEvents(&v)) return false;
  if (!stillOurs(v,live)) return true;
  int prior=shared->gpuBase;
  if (prior<=0 || prior>baseline || !MPGPUAllowed(live) || live==baseline) return false;
  GPUEvents final;
  if (number(@"MaxGPUAbsolutePower")!=live || !gpuEvents(&final) ||
      final.agxAt!=v.agxAt || final.nativeAt!=v.nativeAt) return false;
  if (prior!=live) {
    restoredFrom=ticks();
    int rc=submitAGX(prior);
    restoredUntil=ticks();
    if (rc) return false;
  }
  int ack=number(@"MaxGPUAbsolutePower");
  recordEvent(false,"clear_ack domain=3 actual=%d prior=%d",ack,prior);
  if (ack<=0 || (ack==live && prior!=live)) return false;
  shared->pair[3]=0;
  return true;
}

static int gpuFollow(Targets *owned,int cap) {
  if (!MPGPUAllowed(cap)) return 24;
  if (loggedCap!=cap) {
    // Sync a change of intent, not every CLPC callback. Each real write still
    // has a shared in-flight record, a log entry and a fresh hardware readback.
    if (!recordEvent(true,"gpu_cap old=%d target=%d",loggedCap,cap)) return 44;
    loggedCap=cap;
  }
  gpuRequested=cap!=baseline;
  if (cap==baseline) {
    if (!releaseGPU()) return 22;
    owned->gpu=baseline;
    gpuPhase=MPGPUReleased;
    return 0;
  }
  int live=number(@"MaxGPUAbsolutePower");
  if (live<=0) return 18;
  GPUEvents events;
  if (!gpuEvents(&events)) { gpuPhase=MPGPUReadOnly; return 0; }
  bool held=stillOurs(events,live);
  owned->gpu=held?live:baseline;
  gpuPhase=MPGPUReadOnly;
  uint64_t now=ticks();
  if (!held && !gpuNative(events,live,now)) return 0;
  int native=held?shared->gpuBase:live;
  if (native<=0 || native>baseline) return 0;
  if (native<=cap) {
    if (held && !releaseGPU()) return 22;
    owned->gpu=baseline;
    gpuPhase=MPGPUFactory;
    return 0;
  }
  if (held && live==cap) { gpuPhase=MPGPUOwned; return 0; }
  // Never replay the same dynamic notification after losing ownership.
  if (!held && live!=baseline && events.nativeAt<=lastGPUEvent) return 0;
  gpuPhase=MPGPUFollowing;
  View platform=view();
  if (platform.target!=live) { gpuSkipped++; return 0; }
  if (!clearState(platform,live)) return platform.pressure ? MPPlatformPressure : 16;
  if (invalid || finished || !origin) return 41;
  if (quit || stamp()>=deadline || getppid()!=supervisor) return 23;
  if (!connected()) return clientClosed;
  if (!cpuMatches(current(),*owned)) return 18;
  if (armed) {
    int rc=gate(owned->e!=0);
    if (rc) return rc;
  }
  if (!recordEvent(false,"gpu_plan from=%d native=%d target=%d eventTicks=%llu",
                   live,native,cap,events.nativeAt)) return 44;
  GPUEvents final;
  if (number(@"MaxGPUAbsolutePower")!=live || !gpuEvents(&final) ||
      final.agxAt!=events.agxAt || final.nativeAt!=events.nativeAt ||
      (!held && !gpuNative(final,live,ticks()))) {
    gpuSkipped++;
    return 0;
  }
  if (invalid || finished) return 41;
  if (quit || stamp()>=deadline) return 23;
  if (!connected()) return clientClosed;
  if (!held) shared->gpuBase=native;
  shared->touched=true;
  shared->gpuEnd=0;
  shared->gpuStart=ticks();
  shared->pair[3]=transaction(held?live:0,cap);
  int rc=submitAGX(cap);
  shared->gpuEnd=ticks();
  int ack=number(@"MaxGPUAbsolutePower");
  if (!held) lastGPUEvent=events.nativeAt;
  gpuWrites++;
  if (ack==cap) {
    shared->pair[3]=transaction(cap,cap);
    owned->gpu=cap;
    gpuPhase=MPGPUOwned;
  } else if (ack>0 && !(held && ack==live)) {
    shared->pair[3]=0;
    owned->gpu=baseline;
    gpuLost++;
  }
  if (!recordEvent(false,"ack domain=3 sent=%d actual=%d rc=%d ticks=%llu",
                   cap,ack,rc,shared->gpuEnd-shared->gpuStart)) return 44;
  if (rc || ack<=0 || (ack==live && (held || live==baseline)) ||
      shared->gpuEnd-shared->gpuStart>4320000) return 13;
  // The factory is free to replace the request before even our first read.
  return 0;
}
