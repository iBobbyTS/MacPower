#import <Foundation/Foundation.h>
#import "SMCReadings.h"
#include <assert.h>

// Accept optional raw JSON lines for lab replay. No SMC connection.
static NSDictionary *classify(NSDictionary *raw) {
  MPProbeBank banks[3] = {0};
  for (NSString *k in raw)
    addProbe(banks,tag(k.UTF8String),[raw[k] floatValue]);
  NSMutableDictionary *out = [NSMutableDictionary dictionary];
  publishProbes(out,banks,112);
  return out;
}
int main(int argc, char **argv) {
  @autoreleasepool {
    (void)sensor_init;
    (void)smcSnapshot;
    MPGPUProbes bank = {0};
    for (int i=0; i<42; ++i) addGPUProbe(&bank,@85);
    MPGPUProbes two=bank;
    addGPUProbe(&two,@0);
    addGPUProbe(&two,@(-4));
    NSDictionary *partial=gpuProbeSummary(two);
    assert([partial[@"gpuKnownGap"] boolValue] && !partial[@"gpuMeanC"] && !partial[@"gpuPeakC"]);
    assert([partial[@"gpuMeanUpperC"] doubleValue] == (42*85+320)/44.0);
    addGPUProbe(&bank,@96);
    for (NSNumber *v in @[@0,@(-4)]) {
      MPGPUProbes one=bank;
      addGPUProbe(&one,v);
      partial=gpuProbeSummary(one);
      assert([partial[@"gpuSensorCount"] intValue]==43 && [partial[@"gpuVisiblePeakC"] intValue]==96);
      assert([partial[@"gpuMeanUpperC"] doubleValue] == (42*85+96+160)/44.0);
      assert([partial[@"gpuVisibleSumC"] doubleValue] == 42*85+96 && !partial[@"gpuMeanC"]);
    }
    for (NSNumber *v in @[@0.1,@161,@(NAN),@(INFINITY)]) {
      MPGPUProbes unknown=bank;
      addGPUProbe(&unknown,v);
      partial=gpuProbeSummary(unknown);
      assert(!partial[@"gpuKnownGap"] && !partial[@"gpuMeanUpperC"] && !partial[@"gpuMeanC"]);
    }
    addGPUProbe(&bank,nil);
    assert(!gpuProbeSummary(bank)[@"gpuMeanUpperC"]);
    addGPUProbe(&bank,@88);
    assert([gpuProbeSummary(bank)[@"gpuMeanC"] doubleValue] == (42*85+96+88)/44.0);
    assert(!gpuProbeSummary(bank)[@"gpuMeanUpperC"]);
    MPGPUProbes many={0};
    for (int i=0;i<44;++i) addGPUProbe(&many,i<3?@(-4):@52);
    assert(!gpuProbeSummary(many)[@"gpuKnownGap"] && !gpuProbeSummary(many)[@"gpuMeanUpperC"]);
    puts("PASS  GPU 单路及双路缺样按实测和求保护上界，未知码、读取失败和整组缺失无推算");
    NSMutableDictionary *raw = [NSMutableDictionary dictionary];
    for (NSString *prefix in @[@"Tp0",@"Tp2",@"Te0"]) {
      for (int j=0;j<([prefix hasPrefix:@"Te"]?10:51);j++)
        raw[[NSString stringWithFormat:@"%@%c",prefix,48+j]] = @65;
    }
    raw[@"Tp00"]=@40;
    assert(classify(raw)[@"cpuMeanC"]);
    for (NSString *key in raw.allKeys)
      if ([key hasPrefix:@"Tp0"]) raw[key]=@40;
    NSDictionary *d=classify(raw);
    assert(!d[@"cpuMeanC"] && [d[@"cpuUniformTp"] intValue]==51 &&
           [d[@"cpuReferenceC"] intValue]==65);
    for (NSNumber *value in @[@0,@(-4),@1.5,@1.9,@5.2]) {
      raw[@"Tp00"]=value;
      assert([classify(raw)[@"cpuKnownGap"] boolValue]);
    }
    raw[@"Te00"]=@0;
    assert(!classify(raw)[@"cpuKnownGap"]);
    [raw removeObjectForKey:@"Te00"];
    assert(!classify(raw)[@"cpuKnownGap"]);
    if (argc==2) {
      NSString *path=[NSString stringWithUTF8String:argv[1]];
      NSString *lines=[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
      assert(lines);
      for (NSString *line in [lines componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        NSDictionary *row=[NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
        NSDictionary *summary=classify(row[@"raw"]);
        assert(summary[@"cpuMeanC"] || summary[@"cpuKnownGap"]);
        assert([summary[@"cpuVisiblePeakC"] isEqual:row[@"cpuVisiblePeakC"]]);
        NSMutableDictionary *output=[row mutableCopy];
        [output removeObjectsForKeys:@[@"raw",@"cpuMeanC",@"cpuPeakC"]];
        [output addEntriesFromDictionary:summary];
        NSData *data=[NSJSONSerialization dataWithJSONObject:output options:0 error:NULL];
        assert(data && fwrite(data.bytes,1,data.length,stdout)==data.length);
        putchar('\n');
      }
    }
  }
  return 0;
}
