#import "SignalReview.h"

static BOOL number(id x) {
  return [x isKindOfClass:NSNumber.class] && isfinite([x doubleValue]);
}

@implementation MPSignalReview {
  NSDictionary *_last;
}

- (NSDictionary *)review:(NSDictionary *)s {
  NSMutableArray *signals = [NSMutableArray array];
  NSMutableArray *missing = [NSMutableArray array];
  NSMutableArray *changes = [NSMutableArray array];
  NSString *src = s[@"source"];
  if (![src isKindOfClass:NSString.class] ||
      ![(@[ @"AC", @"battery", @"UPS" ]) containsObject:src])
    [missing addObject:@"电源来源"];
  else if ([src isEqual:@"UPS"])
    [signals addObject:@"UPS 正在供电，请核对系统的后备关机设置"];
  else if ([src isEqual:@"battery"])
    [signals addObject:@"正在使用内置电池"];
  if (!number(s[@"thermal"]) || [s[@"thermal"] integerValue] < 0 ||
      [s[@"thermal"] integerValue] > 3)
    [missing addObject:@"系统热状态"];
  else if ([s[@"thermal"] intValue] >= 2)
    [signals addObject:@"系统热压力严重或危急，建议停止额外重负载"];
  else if ([s[@"thermal"] intValue] == 1)
    [signals addObject:@"系统热压力升高，建议减少非必要负载"];
  if ([s[@"lowPowerMode"] isEqual:@YES])
    [signals addObject:@"系统已请求低电量模式"];
  if (number(s[@"lowBatteryWarning"]) &&
      [s[@"lowBatteryWarning"] intValue] >= 2)
    [signals addObject:@"系统已发出低电量警告"];
  if (number(s[@"thermalWarning"]) && [s[@"thermalWarning"] intValue] != 0)
    [signals addObject:@"存在系统热警告或未知热警告级别"];
  if (number(s[@"speedLimitPct"]) && [s[@"speedLimitPct"] intValue] < 100)
    [signals addObject:@"系统报告 CPU 速度受限"];
  if (number(s[@"schedulerLimitPct"]) &&
      [s[@"schedulerLimitPct"] intValue] < 100)
    [signals addObject:@"系统报告 CPU 调度受限"];
  if (number(s[@"availableCPUs"]) && number(s[@"logicalCPUs"]) &&
      [s[@"availableCPUs"] intValue] < [s[@"logicalCPUs"] intValue])
    [signals addObject:@"系统报告可用 CPU 数量减少"];
  if ([s[@"batteryFailure"] isEqual:@YES])
    [signals addObject:@"系统报告电池异常"];
  if ([s[@"batteryPresent"] isEqual:@YES]) {
    if (!number(s[@"batteryPercent"]))
      [missing addObject:@"内置电池电量"];
    if ([src isEqual:@"AC"] && number(s[@"batteryCurrentMA"]) &&
        [s[@"batteryCurrentMA"] intValue] < 0)
      [signals
          addObject:@"外接电源下电池报告负电流，请结合持续时间与电量变化判断"];
  }
  if (number(s[@"readMS"]) && number(s[@"intervalS"]) &&
      [s[@"readMS"] doubleValue] >= [s[@"intervalS"] doubleValue] * 1000)
    [changes addObject:@"采集耗时超过采样间隔"];
  if (_last) {
    for (NSString *key in @[
           @"source", @"lowPowerMode", @"batteryPresent", @"upsPresent",
           @"charging", @"adapterRatedW", @"lidClosed"
         ]) {
      if ((s[key] || _last[key]) && ![s[key] isEqual:_last[key]])
        [changes addObject:key];
    }
    if (!number(s[@"elapsedS"]) || !number(_last[@"elapsedS"]) ||
        [s[@"elapsedS"] doubleValue] <= [_last[@"elapsedS"] doubleValue] ||
        [s[@"elapsedS"] doubleValue] - [_last[@"elapsedS"] doubleValue] >
            [s[@"intervalS"] doubleValue] * 2.0 + 0.25)
      [changes addObject:@"采样中断或时钟异常，历史窗口失效"];
  }
  NSDictionary *local = s[@"local"];
  if (local) {
    if (number(local[@"cpuPeakC"]) && number(s[@"cpuNoticeC"]) &&
        [local[@"cpuPeakC"] doubleValue] >= [s[@"cpuNoticeC"] doubleValue])
      [signals addObject:@"CPU 热点达到自选提示值"];
    if (number(local[@"batteryMaxC"]) && number(s[@"batteryNoticeC"]) &&
        [local[@"batteryMaxC"] doubleValue] >=
            [s[@"batteryNoticeC"] doubleValue])
      [signals addObject:@"电池温度达到自选提示值"];
    if ([s[@"lidClosed"] isEqual:@YES])
      [signals addObject:@"当前合盖，无法从合盖信号推断通风条件"];
    if (number(local[@"fan0RPM"]) && number(local[@"fan1RPM"]) &&
        ([local[@"fan0RPM"] doubleValue] == 0 ||
         [local[@"fan1RPM"] doubleValue] == 0) &&
        number(s[@"thermal"]) && [s[@"thermal"] intValue] > 0)
      [signals addObject:@"热压力升高且出现风扇零转速读数，请检查散热条件"];
    if (![s[@"batteryPresent"] isEqual:@YES])
      [missing addObject:@"本机内置电池状态"];
    if (!number(s[@"lidClosed"]))
      [missing addObject:@"合盖状态"];
    if (!number(local[@"cpuPeakC"]) || !number(local[@"cpuMeanC"]) ||
        [local[@"cpuPeakC"] doubleValue] < [local[@"cpuMeanC"] doubleValue] ||
        [local[@"sensorCount"] intValue] != 112 ||
        [local[@"validSensors"] intValue] != 112)
      [missing addObject:@"完整 CPU 温度组"];
    if (!number(local[@"fan0RPM"]) || !number(local[@"fan1RPM"]))
      [missing addObject:@"双风扇转速"];
    if (!number(local[@"leastActiveCore"]))
      [missing addObject:@"14 核活跃度"];
    if (!number(local[@"systemW"]))
      [missing addObject:@"整机功耗"];
    if (!number(local[@"cpuW"]) || !number(local[@"packageW"]))
      [missing addObject:@"CPU 或封装功耗"];
    if (!number(local[@"batteryMaxC"]) ||
        [local[@"batteryReadings"] count] != 7)
      [missing addObject:@"完整电池温度组"];
    if (!number(local[@"P0Fixed"]) || !number(local[@"P1Fixed"]))
      [missing addObject:@"P 簇固定请求读回"];
    for (NSString *k in @[ @"P0Fixed", @"P1Fixed", @"EFixed" ]) {
      if (number(local[k]) && [local[k] integerValue] != 0)
        [signals
            addObject:[NSString
                          stringWithFormat:@"%@ 非零，无法确认原厂独立控制",
                                           k]];
    }
    for (NSString *k in @[ @"P0", @"P1", @"E" ])
      if (![local[k] isKindOfClass:NSDictionary.class])
        [missing addObject:[k stringByAppendingString:@" 驻留计数"]];
    if (number(local[@"batteryPairDeltaC"]) &&
        [local[@"batteryPairDeltaC"] doubleValue] > 1.0)
      [signals addObject:@"电池同名通道差异大于 1°C，请核对读数"];
  }
  NSMutableArray *unreported = [NSMutableArray array];
  if (!number(s[@"thermalWarning"]))
    [unreported addObject:@"热警告"];
  if (!number(s[@"speedLimitPct"]))
    [unreported addObject:@"CPU 速度上限"];
  if (!number(s[@"schedulerLimitPct"]))
    [unreported addObject:@"CPU 调度上限"];
  if (!number(s[@"availableCPUs"]))
    [unreported addObject:@"可用核心数限制"];
  if ([s[@"batteryPresent"] isEqual:@YES] && !number(s[@"reportedBatteryC"]))
    [unreported addObject:@"公开电池温度"];
  if (s[@"warningRC"] && ![s[@"warningRC"] isEqual:@"0xe00002f0"] &&
      ![s[@"warningRC"] isEqual:@"0x00000000"])
    [missing addObject:@"热警告查询出错"];
  if (s[@"cpuStatusRC"] && ![s[@"cpuStatusRC"] isEqual:@"0xe00002f0"] &&
      ![s[@"cpuStatusRC"] isEqual:@"0x00000000"])
    [missing addObject:@"CPU 限制查询出错"];
  _last = [s copy];
  return @{
    @"signals" : signals,
    @"missing" : missing,
    @"transitions" : changes,
    @"unreported" : unreported,
    @"hardwareWrites" : @NO,
    @"status" : signals.count
        ? @"signal"
        : (missing.count ? @"partial"
                         : (changes.count ? @"transition" : @"observed"))
  };
}
@end
