#import <Foundation/Foundation.h>

// 报告的语义始终是是否观察到风险信号，不表达硬件安全，也不允许写入。
@interface MPSignalReview : NSObject
- (NSDictionary *)review:(NSDictionary *)sample;
@end
