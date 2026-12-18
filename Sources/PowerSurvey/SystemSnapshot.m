#import "SystemSnapshot.h"
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/pwr_mgt/IOPMLib.h>

static NSNumber *asNumber(id o) {
  return [o isKindOfClass:NSNumber.class] && isfinite([o doubleValue]) ? o
                                                                       : nil;
}
static NSString *rc(IOReturn code) {
  return [NSString stringWithFormat:@"0x%08x", (unsigned)code];
}
void MPReadSystemSnapshot(NSMutableDictionary *s) {
  NSProcessInfo *p = NSProcessInfo.processInfo;
  s[@"thermal"] = @(p.thermalState);
  s[@"lowPowerMode"] = @(p.lowPowerModeEnabled);
  s[@"logicalCPUs"] = @(p.processorCount);
  s[@"lowBatteryWarning"] = @(IOPSGetBatteryWarningLevel());
  uint32_t level = 0;
  IOReturn wr = IOPMGetThermalWarningLevel(&level);
  s[@"warningRC"] = rc(wr);
  if (!wr)
    s[@"thermalWarning"] = @(level);
  CFDictionaryRef cpu = NULL;
  IOReturn cr = IOPMCopyCPUPowerStatus(&cpu);
  s[@"cpuStatusRC"] = rc(cr);
  NSDictionary *d = CFBridgingRelease(cpu);
  if (!cr && [d isKindOfClass:NSDictionary.class]) {
    s[@"speedLimitPct"] = asNumber(d[@"CPU_Speed_Limit"]);
    s[@"schedulerLimitPct"] = asNumber(d[@"CPU_Scheduler_Limit"]);
    s[@"availableCPUs"] = asNumber(d[@"CPU_Available_CPUs"]);
  }
  CFTypeRef snapshot = IOPSCopyPowerSourcesInfo();
  s[@"source"] = @"unknown";
  if (snapshot) {
    NSString *supply =
        (__bridge NSString *)IOPSGetProvidingPowerSourceType(snapshot);
    if ([supply isEqual:@kIOPMACPowerKey])
      s[@"source"] = @"AC";
    if ([supply isEqual:@kIOPMBatteryPowerKey])
      s[@"source"] = @"battery";
    if ([supply isEqual:@kIOPMUPSPowerKey])
      s[@"source"] = @"UPS";
    NSArray *list = CFBridgingRelease(IOPSCopyPowerSourcesList(snapshot));
    if ([list isKindOfClass:NSArray.class]) {
      BOOL seenBattery = NO, seenUPS = NO, badType = NO;
      for (id item in list) {
        NSDictionary *v =
            (__bridge NSDictionary *)IOPSGetPowerSourceDescription(
                snapshot, (__bridge CFTypeRef)item);
        if (![v isKindOfClass:NSDictionary.class] || !v[@kIOPSTypeKey]) {
          badType = YES;
          continue;
        }
        if ([v[@kIOPSIsPresentKey] isEqual:@NO])
          continue;
        if ([v[@kIOPSTypeKey] isEqual:@kIOPSUPSType])
          seenUPS = YES;
        if (![v[@kIOPSTypeKey] isEqual:@kIOPSInternalBatteryType])
          continue;
        seenBattery = YES;
        NSNumber *charge = asNumber(v[@kIOPSCurrentCapacityKey]),
                 *capacity = asNumber(v[@kIOPSMaxCapacityKey]);
        if (charge && capacity.doubleValue > 0 && charge.doubleValue >= 0 &&
            charge.doubleValue <= capacity.doubleValue)
          s[@"batteryPercent"] =
              @(100.0 * charge.doubleValue / capacity.doubleValue);
        s[@"charging"] = asNumber(v[@kIOPSIsChargingKey]);
        s[@"batteryCurrentMA"] = asNumber(v[@kIOPSCurrentKey]);
        s[@"reportedBatteryC"] = asNumber(v[@kIOPSTemperatureKey]);
        id failure = v[@kIOPSInternalFailureKey],
           modes = v[@kIOPSBatteryFailureModesKey];
        if ([failure isEqual:@YES] ||
            [failure isEqual:@kIOPSPermanentFailureValue] ||
            ([modes isKindOfClass:NSArray.class] && [modes count] > 0))
          s[@"batteryFailure"] = @YES;
      }
      if (!badType || seenBattery)
        s[@"batteryPresent"] = @(seenBattery);
      if (!badType || seenUPS)
        s[@"upsPresent"] = @(seenUPS);
    }
    CFRelease(snapshot);
  }
  NSDictionary *ac = CFBridgingRelease(IOPSCopyExternalPowerAdapterDetails());
  if ([ac isKindOfClass:NSDictionary.class])
    s[@"adapterRatedW"] = asNumber(ac[@kIOPSPowerAdapterWattsKey]);
}
