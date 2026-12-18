// 离线测试只用内存中的通道描述、频表和计数。
#define MP_DOMAIN_TEST
#import "../Sources/PowerSurvey/DomainTelemetry.m"
#import "../Research/PowerSurvey/DomainMeter.m"
#include <assert.h>
int main(void) {
  @autoreleasepool {
    (void)report;
    (void)usage;
    uint32_t table[32] = {0};
    for (int i = 1; i < 16; i++)
      table[2 * i] = (i + 2) * 100000000;
    table[22] = table[16];
    table[24] = table[14];
    NSData *bytes = [NSData dataWithBytes:table length:sizeof table];
    NSArray *gpu = gpuTable(bytes);
    assert(gpu.count == 16 && [gpu[8] isEqual:gpu[11]] &&
           [gpu[12] doubleValue] < [gpu[10] doubleValue]);
    assert(!gpuTable([bytes subdataWithRange:NSMakeRange(0, 127)]));
    table[0] = 1;
    assert(!gpuTable([NSData dataWithBytes:table length:sizeof table]));
    NSDictionary *d = activeGPU(
        gpu,
        @{@"P8" : @1,
          @"P11" : @1,
          @"P12" : @2,
          @"OFF" : @4});
    assert([d[@"gpuMeanMHz"] doubleValue] == 950 &&
           [d[@"gpuActive"] doubleValue] == .5);
    assert([d[@"gpuTopMHz"] doubleValue] == 1000);
    d = activeGPU(gpu, @{@"OFF" : @10});
    assert(!d[@"gpuMeanMHz"] && [d[@"gpuActive"] isEqual:@0]);
    for (NSString *k in
         @[ @"P0", @"P16", @"P01", @"SW_P1", @"", @"P-1", @"P1oops" ]) {
      NSDictionary *bad = @{k : @1};
      assert(!activeGPU(gpu, bad));
    }
    assert(!activeGPU(gpu, @{@"P1" : @(-4)}));
    assert(!activeGPU(gpu, @{@"P1" : @0}));
    assert([energyValue(@"gpuEnergyW", @"nJ", 5000000000, 250000000)
               doubleValue] == 20);
    assert([energyValue(@"eDeltaMJ", @"mJ", 3400, 250000000) integerValue] ==
           3400);
    assert(!energyValue(@"gpuEnergyW", @"mJ", 1, 10));
    assert(!energyValue(@"eDeltaMJ", @"nJ", 1, 10));
    assert(!energyValue(@"gpuEnergyW", @"nJ", -4, 1000));
    assert(!energyValue(@"gpuEnergyW", @"nJ", 4, 0));
    NSDictionary *channel = @{
      @"LegendChannel" : @[ @306290446408, @68719607810 ],
      @"IOReportGroupName" : @"GPU Stats",
      @"IOReportSubGroupName" : @"GPU Performance States"
    };
    assert([channelName(channel) isEqual:@"GPUPH"]);
    assert([kind(channel) isEqual:@"gpuTicks"]);
    NSDictionary *other = @{
      @"LegendChannel" : @[ @306290446408, @68719607810 ],
      @"IOReportGroupName" : @"GPU Stats",
      @"IOReportSubGroupName" : @"GPU Software Performance States"
    };
    assert(!kind(other));
    assert(!kind(@{}));
    assert(!measure(nil, 1, gpu));
    puts("PASS  硬件档序、重复频点、无活跃驻留、稀疏能量、量纲和异常通道");
  }
  return 0;
}
