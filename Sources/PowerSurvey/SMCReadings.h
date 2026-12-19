// Fixed, read-only power telemetry via AppleSMC; layout as used by macmon
// 0.12.2 https://github.com/vladkens/macmon/blob/v0.12.2/src/sources.rs
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <inttypes.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
typedef struct {
  uint32_t size, type;
  uint8_t attrs;
} Key;
typedef struct {
  uint32_t code;
  struct {
    uint8_t v[4];
    uint16_t release;
  } version;
  struct {
    uint16_t ver, n;
    uint32_t cpu, gpu, ram;
  } limits;
  Key key;
  uint8_t result, status, op;
  uint32_t data;
  uint8_t bytes[32];
} Payload;
_Static_assert(sizeof(Payload) == 80 && offsetof(Payload, bytes) == 48,
               "layout");
static io_connect_t conn;
static uint32_t tag(const char *key) {
  uint32_t n = 0;
  for (int i = 0; i < 4; i++)
    n = n << 8 | (unsigned char)key[i];
  return n;
}
static int query(const Payload *req, Payload *res) {
  size_t n = sizeof *res;
  if (req->op != 9 && req->op != 8 && req->op != 5)
    return -1;
  kern_return_t kr =
      IOConnectCallStructMethod(conn, 2, req, sizeof *req, res, &n);
  if (kr)
    return kr;
  if (n != sizeof *res)
    return -2;
  return res->result;
}

#include <math.h>
static Payload probes[180];
static size_t nprobes = 0;
static int sensor_init(void) {
  if (conn)
    return 0;
  nprobes = 0;
  io_service_t service = IOServiceGetMatchingService(
      kIOMainPortDefault, IOServiceMatching("AppleSMC"));
  if (!service)
    return 0;
  io_name_t name = {0};
  kern_return_t ok = IOObjectGetClass(service, name);
  if (ok || strcmp(name, "AppleSMCKeysEndpoint")) {
    IOObjectRelease(service);
    return 0;
  }
  ok = IOServiceOpen(service, mach_task_self(), 0, &conn);
  IOObjectRelease(service);
  if (ok)
    return 0;
  Payload q = {.code = tag("#KEY"), .op = 9}, info = {0}, out = {0};
  if (query(&q, &info) || info.key.size != 4)
    return 0;
  q.op = 5;
  q.key = info.key;
  if (query(&q, &out))
    return 0;
  uint32_t count = tag((const char *)out.bytes);
  if (count > 8192)
    return 0;
  for (uint32_t j = 0; j < count; j++) {
    Payload idx = {.data = j, .op = 8}, r = {0};
    if (query(&idx, &r))
      continue;
    if ((r.code >> 16) != (tag("Tp00") >> 16) &&
        (r.code >> 16) != (tag("Te00") >> 16))
      continue;
    Payload rq = {.code = r.code, .op = 9}, meta = {0};
    if (query(&rq, &meta) || meta.key.type != tag("flt ") ||
        meta.key.size != 4 || !(meta.key.attrs & 128))
      continue;
    if (nprobes == sizeof(probes) / sizeof(*probes))
      return 0;
    rq.op = 5;
    rq.key = meta.key;
    probes[nprobes++] = rq;
  }
  return nprobes >= 14;
}

// 所有调用者使用固定键名。下面的区间仅排除格式错误值，不是温度保护阈值。
static NSNumber *readNumeric(const char *name, const char *type, double lo,
                             double hi) {
  Payload r = {.code = tag(name), .op = 9}, m = {0}, out = {0};
  if (query(&r, &m) || !(m.key.attrs & 128) || m.key.type != tag(type) ||
      m.key.size == 0 || m.key.size > 8)
    return nil;
  r.op = 5;
  r.key = m.key;
  if (query(&r, &out))
    return nil;
  double value;
  if (m.key.type == tag("flt ") && m.key.size == 4) {
    float f;
    memcpy(&f, out.bytes, sizeof(f));
    value = f;
  } else if (m.key.type == tag("ioft") && m.key.size == 8) {
    int64_t n;
    memcpy(&n, out.bytes, sizeof(n));
    value = n / 65536.0;
  } else if (r.code == tag("B0AT") && m.key.type == tag("ui16") &&
             m.key.size == 2) {
    uint16_t n;
    memcpy(&n, out.bytes, sizeof(n));
    value = ((int)n - 2732) / 10.0;
  } else
    return nil;
  return isfinite(value) && value >= lo && value <= hi ? @(value) : nil;
}
// Mac16,5: two observed Tp banks and the Te bank. This grouping is
// telemetry only, never proof of cluster power or permission to write.
typedef struct {
  unsigned seen, missing, forties;
  double sum, peak;
  bool unknown;
} MPProbeBank;

enum { MPGPUChannelCount = 44, MPGPUProbeMaximum = 160 };

typedef struct {
  size_t valid, missing;
  double sum, peak;
} MPGPUProbes;

static inline void addGPUProbe(MPGPUProbes *bank, NSNumber *value) {
  if (!value) return;
  double c = value.doubleValue;
  if (c == -4 || c == 0) {
    bank->missing++;
    return;
  }
  if (!isfinite(c) || c < 1 || c > MPGPUProbeMaximum) return;
  bank->valid++;
  bank->sum += c;
  bank->peak = fmax(bank->peak, c);
}

static inline NSDictionary *gpuProbeSummary(MPGPUProbes bank) {
  NSMutableDictionary *v = [@{@"gpuSensorCount": @(bank.valid)} mutableCopy];
  if (bank.valid == MPGPUChannelCount && !bank.missing) {
    v[@"gpuPeakC"] = @(bank.peak);
    v[@"gpuMeanC"] = @(bank.sum / MPGPUChannelCount);
  } else {
    if (bank.valid) v[@"gpuVisiblePeakC"] = @(bank.peak);
    // Only explicit sentinel values count. A failed or out-of-range read
    // leaves a hole in the total and cannot qualify for the short grace.
    if (bank.missing > 0 && bank.missing <= 2 &&
        bank.valid + bank.missing == MPGPUChannelCount) {
      v[@"gpuKnownGap"] = @YES;
      v[@"gpuVisibleSumC"] = @(bank.sum);
      // This is a safety bound, never an estimate for display or regulation.
      v[@"gpuMeanUpperC"] = @((bank.sum + bank.missing * MPGPUProbeMaximum) / MPGPUChannelCount);
    }
  }
  return v;
}

static void addProbe(MPProbeBank banks[3], uint32_t key, float c) {
  unsigned prefix = (key >> 8) & 255, suffix = key & 255;
  bool te = (key >> 16) == (tag("Te00") >> 16);
  unsigned index = te ? 2 : (prefix == '0' || (prefix == 'x' && suffix <= '5') ? 0 : 1);
  MPProbeBank *b = &banks[index];
  b->seen++;
  if (!te && (c == 0 || c == -4 || c == 1.5f || c == 1.9f || c == 5.2f)) {
    b->missing++;
  } else if (!isfinite(c) || c < 1 || c > 160) {
    b->unknown = true;
    b->missing++;
  } else {
    if (c == 40) b->forties++;
    b->sum += c;
    b->peak = fmax(b->peak, c);
  }
}

static void publishProbes(NSMutableDictionary *v, MPProbeBank banks[3], size_t total) {
  unsigned valid = 0, trusted = 0, placeholders = 0;
  double sum = 0, peak = 0;
  bool known = total == 112;
  for (unsigned i = 0; i < 3; ++i) {
    MPProbeBank b = banks[i];
    unsigned expected = i == 2 ? 10 : 51;
    known = known && b.seen == expected && !b.unknown;
    peak = fmax(peak, b.peak);
    // A single real 40°C reading is fine. Reject an entire uniform bank.
    bool uniform = i != 2 && b.forties == expected;
    if (uniform) placeholders += expected;
    else valid += b.seen - b.missing;
    if (!uniform && b.seen == expected && !b.missing) {
      trusted += b.seen;
      sum += b.sum;
    }
  }
  v[@"sensorCount"] = @(total);
  v[@"validSensors"] = @(valid);
  v[@"cpuUnavailableTp"] = @(banks[0].missing + banks[1].missing + placeholders);
  v[@"cpuUniformTp"] = @(placeholders);
  v[@"cpuTrustedCount"] = @(trusted);
  if (peak > 0) v[@"cpuVisiblePeakC"] = @(peak);
  if (!known || !trusted) return;
  if (trusted == 112) {
    v[@"cpuPeakC"] = @(peak);
    v[@"cpuMeanC"] = @(sum / trusted);
  } else {
    v[@"cpuKnownGap"] = @YES;
    v[@"cpuReferenceC"] = @(sum / trusted);
  }
}

static void smcSnapshot(NSMutableDictionary *v) {
  MPProbeBank banks[3] = {0};
  for (size_t i = 0; i < nprobes; i++) {
    Payload p = {0};
    if (query(&probes[i], &p)) continue;
    float c;
    memcpy(&c, p.bytes, sizeof(c));
    addProbe(banks, probes[i].code, c);
  }
  publishProbes(v, banks, nprobes);
  v[@"fan0RPM"] = readNumeric("F0Ac", "flt ", 0, 20000);
  v[@"fan1RPM"] = readNumeric("F1Ac", "flt ", 0, 20000);
  v[@"systemW"] = readNumeric("PSTR", "flt ", 0, 1000);
  NSMutableDictionary *b = [NSMutableDictionary dictionary];
  double peak = -INFINITY, delta = 0;
  for (NSString *k in
       @[ @"TB0T", @"TB1T", @"TB2T", @"TG0B", @"TG1B", @"TG2B", @"B0AT" ]) {
    const char *type =
        [k hasPrefix:@"TB"] ? "flt " : ([k hasPrefix:@"TG"] ? "ioft" : "ui16");
    NSNumber *value = readNumeric(k.UTF8String, type, -30, 120);
    if (value) {
      b[k] = value;
      peak = fmax(peak, value.doubleValue);
    }
  }
  v[@"batteryReadings"] = b;
  if (b.count == 7) {
    for (int j = 0; j < 3; j++) {
      NSNumber *a = b[[NSString stringWithFormat:@"TB%dT", j]],
               *g = b[[NSString stringWithFormat:@"TG%dB", j]];
      delta = fmax(delta, fabs(a.doubleValue - g.doubleValue));
    }
    v[@"batteryMaxC"] = @(peak);
    v[@"batteryPairDeltaC"] = @(delta);
  }
}
