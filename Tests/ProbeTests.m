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
