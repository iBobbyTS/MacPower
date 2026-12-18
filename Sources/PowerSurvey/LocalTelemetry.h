#import <Foundation/Foundation.h>

// 私有遥测只在本机已核对的机型、系统构建及核心配置下开启。
@interface MPLocalTelemetry : NSObject
+ (NSArray<NSNumber *> *)clusterFrequencies:(BOOL)performance;
+ (BOOL)supportsModel:(NSString *)model build:(NSString *)build;
- (NSDictionary *)snapshot;
// 仅在调用时读取 Mac16,5 的 44 个 Tg 传感器。
- (NSDictionary *)gpuTemperatures;
@end
