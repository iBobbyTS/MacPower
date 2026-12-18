#pragma once
#import <Foundation/Foundation.h>
#define MP_SERVICE "local.macpower.limiter.helper"
#define MP_APP "local.macpower.limiter"
#define MP_PROTOCOL 1
NSString * _Nonnull MPModeProgram(void);
BOOL MPRequest(NSString * _Nonnull operation, NSString * _Nonnull endpoint,
               NSArray<NSNumber *> * _Nonnull values,
               void (^ _Nonnull completion)(int,NSString * _Nonnull));
