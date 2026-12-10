#import "CVirtualDisplayBridge.h"

#if TARGET_OS_OSX

// Private CoreGraphics Virtual Display declarations (available macOS 14+ / Apple Silicon)
@interface CGVirtualDisplayMode : NSObject
@property (readonly, nonatomic) double refreshRate;
@property (readonly, nonatomic) NSUInteger width;
@property (readonly, nonatomic) NSUInteger height;
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) NSUInteger hiDPI;
@property (retain, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
- (instancetype)init;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) NSUInteger maxPixelsWide;
@property (nonatomic) NSUInteger maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) uint32_t serialNum;
@property (nonatomic) uint32_t productID;
@property (nonatomic) uint32_t vendorID;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
@property (copy, nonatomic) void (^terminationHandler)(id, id);
- (instancetype)init;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

@interface NSVirtualDisplayHandle ()
@property (nonatomic, strong, nullable) CGVirtualDisplay *display;
@property (nonatomic, strong) dispatch_queue_t displayQueue;
@property (nonatomic, readwrite) CGDirectDisplayID displayID;
@property (nonatomic, readwrite) NSUInteger pixelWidth;
@property (nonatomic, readwrite) NSUInteger pixelHeight;
@property (nonatomic, readwrite) double refreshRate;
@property (nonatomic, readwrite) BOOL hiDPI;
@end

@implementation NSVirtualDisplayHandle

+ (nullable instancetype)createWithName:(NSString *)name
                             pixelWidth:(NSUInteger)pixelWidth
                            pixelHeight:(NSUInteger)pixelHeight
                            refreshRate:(double)refreshRate
                                  hiDPI:(BOOL)hiDPI
                                  error:(NSError * _Nullable * _Nullable)error {
    Class descriptorCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayCls = NSClassFromString(@"CGVirtualDisplay");
    Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");

    if (!descriptorCls || !displayCls || !settingsCls || !modeCls) {
        if (error) {
            *error = [NSError errorWithDomain:@"com.neosei.virtualdisplay"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"CGVirtualDisplay private classes not found in CoreGraphics"}];
        }
        return nil;
    }

    dispatch_queue_t queue = dispatch_queue_create("com.neosei.virtualdisplay", DISPATCH_QUEUE_SERIAL);
    CGVirtualDisplayDescriptor *desc = [[descriptorCls alloc] init];
    desc.queue = queue;
    desc.name = name;
    // Allow headroom up to 4K so dynamic resize/rotation can applySettings in-place
    desc.maxPixelsWide = MAX(pixelWidth, 3840);
    desc.maxPixelsHigh = MAX(pixelHeight, 3840);

    // Physical size in mm (~220 PPI for HiDPI, ~110 PPI for standard)
    double ppi = hiDPI ? 220.0 : 110.0;
    desc.sizeInMillimeters = CGSizeMake((double)pixelWidth / ppi * 25.4,
                                        (double)pixelHeight / ppi * 25.4);
    desc.vendorID = 0x4E53; // "NS" (Neosei)
    desc.productID = 0x0001;
    desc.serialNum = 0x0001;

    // Display P3 / sRGB-like primaries (sRGB D65)
    desc.redPrimary = CGPointMake(0.6400, 0.3300);
    desc.greenPrimary = CGPointMake(0.3000, 0.6000);
    desc.bluePrimary = CGPointMake(0.1500, 0.0600);
    desc.whitePoint = CGPointMake(0.3127, 0.3290);

    CGVirtualDisplay *display = [[displayCls alloc] initWithDescriptor:desc];
    if (!display || display.displayID == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"com.neosei.virtualdisplay"
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey: @"CGVirtualDisplay initialization returned nil or displayID == 0"}];
        }
        return nil;
    }

    NSVirtualDisplayHandle *handle = [[NSVirtualDisplayHandle alloc] init];
    handle.display = display;
    handle.displayQueue = queue;
    handle.displayID = display.displayID;

    BOOL applied = [handle applyPixelWidth:pixelWidth
                               pixelHeight:pixelHeight
                               refreshRate:refreshRate
                                     hiDPI:hiDPI];
    if (!applied) {
        [handle invalidate];
        if (error) {
            *error = [NSError errorWithDomain:@"com.neosei.virtualdisplay"
                                         code:3
                                     userInfo:@{NSLocalizedDescriptionKey: @"Failed to apply CGVirtualDisplaySettings"}];
        }
        return nil;
    }

    return handle;
}

- (BOOL)applyPixelWidth:(NSUInteger)pixelWidth
            pixelHeight:(NSUInteger)pixelHeight
            refreshRate:(double)refreshRate
                  hiDPI:(BOOL)hiDPI {
    if (!self.display) { return NO; }

    Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");

    CGVirtualDisplaySettings *settings = [[settingsCls alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;

    // Align pixel dimensions to even numbers so HiDPI 2x scaling never truncates odd widths/heights
    NSUInteger alignedW = (pixelWidth % 2 == 0) ? pixelWidth : (pixelWidth + 1);
    NSUInteger alignedH = (pixelHeight % 2 == 0) ? pixelHeight : (pixelHeight + 1);

    NSMutableArray<CGVirtualDisplayMode *> *modes = [NSMutableArray array];
    if (hiDPI && alignedW >= 2 && alignedH >= 2) {
        CGVirtualDisplayMode *logicalMode = [[modeCls alloc] initWithWidth:(alignedW / 2)
                                                                    height:(alignedH / 2)
                                                               refreshRate:refreshRate];
        [modes addObject:logicalMode];
    }
    CGVirtualDisplayMode *nativeMode = [[modeCls alloc] initWithWidth:alignedW
                                                               height:alignedH
                                                          refreshRate:refreshRate];
    [modes addObject:nativeMode];
    settings.modes = modes;

    BOOL ok = [self.display applySettings:settings];
    if (ok) {
        self.pixelWidth = alignedW;
        self.pixelHeight = alignedH;
        self.refreshRate = refreshRate;
        self.hiDPI = hiDPI;
    }
    return ok;
}

- (void)invalidate {
    self.display = nil;
    self.displayID = 0;
}

- (void)dealloc {
    [self invalidate];
}

@end

#endif
