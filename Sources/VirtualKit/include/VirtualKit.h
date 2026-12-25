#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Owns one WindowServer display until the last strong reference goes away.
@interface LLDisplayLease : NSObject
@property(nonatomic, readonly) CGDirectDisplayID displayID;
+ (BOOL)available;
- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithName:(NSString *)name
                                serial:(uint32_t)serial
                                 width:(uint32_t)width
                                height:(uint32_t)height
                               refresh:(double)refresh
                               retina:(BOOL)retina
                                error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
