#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// 同一串行队列上使用，首个快照在初始化后至少等待一个采样周期。
@interface MPDomainTelemetry : NSObject
@property(nonatomic, readonly) int status;
@property(nonatomic, readonly) NSArray<NSNumber *> *gpuTableMHz;
- (nullable NSDictionary<NSString *, id> *)snapshot;
@end
NS_ASSUME_NONNULL_END
