#import "SignalReview.h"
#include <assert.h>
#include <stdio.h>
static unsigned cases;
static NSMutableDictionary *record(BOOL extended) {
  NSMutableDictionary *s = [@{
    @"source" : @"AC",
    @"thermal" : @0,
    @"lowPowerMode" : @NO,
    @"warningRC" : @"0xe00002f0",
    @"cpuStatusRC" : @"0xe00002f0",
    @"lowBatteryWarning" : @1,
    @"elapsedS" : @1,
    @"intervalS" : @1,
    @"logicalCPUs" : @14
  } mutableCopy];
  if (extended) {
    s[@"batteryPresent"] = @YES;
    s[@"batteryPercent"] = @42;
    s[@"lidClosed"] = @NO;
    s[@"local"] = [@{
      @"P0Fixed" : @0,
      @"P1Fixed" : @0,
      @"P0" : @{},
      @"P1" : @{},
      @"E" : @{},
      @"leastActiveCore" : @0.15,
      @"cpuMeanC" : @61,
      @"cpuPeakC" : @72,
      @"sensorCount" : @112,
      @"validSensors" : @112,
      @"fan0RPM" : @1300,
      @"fan1RPM" : @1400,
      @"batteryMaxC" : @33,
      @"batteryReadings" : @{
        @"TB0T" : @33,
        @"TB1T" : @33,
        @"TB2T" : @33,
        @"TG0B" : @33,
        @"TG1B" : @33,
        @"TG2B" : @33,
        @"B0AT" : @33
      },
      @"batteryPairDeltaC" : @0,
      @"cpuW" : @6,
      @"packageW" : @12,
      @"systemW" : @24
    } mutableCopy];
  }
  return s;
}
static void check(NSDictionary *s, NSString *status) {
  NSDictionary *r = [[MPSignalReview new] review:s];
  assert([r[@"status"] isEqual:status]);
  assert([r[@"hardwareWrites"] isEqual:@NO]);
  cases++;
}
static void change(NSString *key, id value) {
  NSMutableDictionary *s = record(YES);
  MPSignalReview *v = [MPSignalReview new];
  [v review:s];
  s[key] = value;
  if (![key isEqual:@"elapsedS"])
    s[@"elapsedS"] = @2;
  NSDictionary *r = [v review:s];
  assert([r[@"transitions"] count] > 0);
  cases++;
}
int main(void) {
  @autoreleasepool {
    NSMutableDictionary *s = record(NO);
    check(s, @"observed"); // 桌面机无需电池与风扇字段。
    s[@"upsPresent"] = @YES;
    check(s, @"observed");
    s[@"source"] = @"UPS";
    check(s, @"signal");
    s[@"source"] = @"unknown";
    check(s, @"partial");
    [s removeObjectForKey:@"source"];
    check(s, @"partial");
    s = record(YES);
    check(s, @"observed");
    NSDictionary *initial = [[MPSignalReview new] review:s];
    assert([initial[@"unreported"] count] == 5);
    assert([initial[@"missing"] count] == 0);
    for (NSDictionary *items in @[
           @{@"source" : @"battery"},
           @{@"lowPowerMode" : @YES},
           @{@"thermal" : @1},
           @{@"thermal" : @2},
           @{@"thermal" : @3},
           @{@"thermalWarning" : @5},
           @{@"speedLimitPct" : @75},
           @{@"schedulerLimitPct" : @73},
           @{@"availableCPUs" : @10},
           @{@"batteryFailure" : @YES},
           @{@"batteryCurrentMA" : @-50},
           @{@"lowBatteryWarning" : @2},
           @{@"lowBatteryWarning" : @3},
           @{@"lidClosed" : @YES},
           @{@"batteryNoticeC" : @33},
           @{@"cpuNoticeC" : @72}
         ]) {
      s = record(YES);
      [s addEntriesFromDictionary:items];
      check(s, @"signal");
    }
    for (NSString *k in
         @[ @"P0Fixed", @"P1Fixed", @"EFixed", @"batteryPairDeltaC" ]) {
      s = record(YES);
      s[@"local"][k] = @2;
      check(s, @"signal");
    }
    for (NSString *k in @[
           @"batteryReadings", @"batteryMaxC", @"sensorCount", @"validSensors",
           @"cpuPeakC", @"cpuMeanC", @"P0Fixed", @"P1Fixed", @"P0", @"P1", @"E",
           @"leastActiveCore", @"fan0RPM", @"fan1RPM", @"cpuW", @"packageW",
           @"systemW"
         ]) {
      s = record(YES);
      [s[@"local"] removeObjectForKey:k];
      check(s, @"partial");
    }
    s = record(YES);
    s[@"thermal"] = @4;
    check(s, @"partial");
    s = record(YES);
    s[@"local"][@"cpuMeanC"] = @80;
    check(s, @"partial");
    s = record(YES);
    s[@"local"][@"cpuMeanC"] = @(NAN);
    check(s, @"partial");
    s = record(YES);
    s[@"local"][@"validSensors"] = @111;
    check(s, @"partial");
    s = record(YES);
    s[@"local"][@"fan0RPM"] = @0;
    check(s, @"observed");
    s[@"thermal"] = @2;
    assert([[[MPSignalReview new] review:s][@"signals"] count] == 2);
    cases++;
    s = record(YES);
    s[@"charging"] = @NO;
    s[@"adapterRatedW"] = @35;
    check(s, @"observed");
    s = record(YES);
    s[@"warningRC"] = @"0xe00002c1";
    check(s, @"partial");
    s = record(YES);
    s[@"cpuStatusRC"] = @"0xe00002c1";
    check(s, @"partial");
    s = record(YES);
    s[@"readMS"] = @2500;
    check(s, @"transition");
    change(@"lidClosed", @YES);
    change(@"source", @"battery");
    change(@"source", @"UPS");
    change(@"charging", @YES);
    change(@"lowPowerMode", @YES);
    change(@"adapterRatedW", @65);
    change(@"elapsedS", @41);
    change(@"elapsedS", @0);
    change(@"elapsedS", @1);
    printf("只读状态检查 %u 项通过。\n", cases);
    return 0;
  }
}
