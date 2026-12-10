#import <Foundation/Foundation.h>
#import <TargetConditionals.h>

#if TARGET_OS_OSX
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@interface NSVirtualDisplayHandle : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly) NSUInteger pixelWidth;
@property (nonatomic, readonly) NSUInteger pixelHeight;
@property (nonatomic, readonly) double refreshRate;
@property (nonatomic, readonly) BOOL hiDPI;

/// Creates a headless virtual display sized for a remote client.
/// Returns nil if CGVirtualDisplay classes are unavailable or creation fails.
+ (nullable instancetype)createWithName:(NSString *)name
                             pixelWidth:(NSUInteger)pixelWidth
                            pixelHeight:(NSUInteger)pixelHeight
                            refreshRate:(double)refreshRate
                                  hiDPI:(BOOL)hiDPI
                                  error:(NSError * _Nullable * _Nullable)error;

/// Reapplies resolution / refresh rate without recreating the display if supported.
- (BOOL)applyPixelWidth:(NSUInteger)pixelWidth
            pixelHeight:(NSUInteger)pixelHeight
            refreshRate:(double)refreshRate
                  hiDPI:(BOOL)hiDPI;

/// Releases the underlying CGVirtualDisplay immediately so macOS tears down the screen.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
#endif
