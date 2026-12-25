#import "VirtualKit.h"

// Runtime-only types keep this target loadable if CoreGraphics removes these
// private classes. Keep all interactions here, outside the Swift UI and capture.
@interface LLDescriptorABI : NSObject
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, copy) NSString *name;
@property(nonatomic) unsigned vendorID, productID, serialNum, serialNumber;
@property(nonatomic) unsigned maxPixelsWide, maxPixelsHigh;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) CGPoint whitePoint, redPrimary, greenPrimary, bluePrimary;
@end

@interface LLSettingsABI : NSObject
@property(nonatomic) unsigned hiDPI;
@property(nonatomic, strong) NSArray *modes;
@end

@interface LLModeABI : NSObject
- (instancetype)initWithWidth:(unsigned)width height:(unsigned)height refreshRate:(double)rate;
@end

@interface LLDisplayABI : NSObject
- (instancetype)initWithDescriptor:(LLDescriptorABI *)descriptor;
- (BOOL)applySettings:(LLSettingsABI *)settings;
@property(nonatomic, readonly) unsigned displayID;
@end

static id failLease(NSError **error, NSInteger code, NSString *message) {
    if (error) {
        *error = [NSError errorWithDomain:@"LumaLink.VirtualKit" code:code
                                  userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return nil;
}

@implementation LLDisplayLease {
    LLDisplayABI *_display;
}

+ (BOOL)available {
    Class descriptor = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class settings = NSClassFromString(@"CGVirtualDisplaySettings");
    Class mode = NSClassFromString(@"CGVirtualDisplayMode");
    Class display = NSClassFromString(@"CGVirtualDisplay");
    return [descriptor instancesRespondToSelector:@selector(setQueue:)] &&
           [descriptor instancesRespondToSelector:@selector(setSerialNum:)] &&
           [settings instancesRespondToSelector:@selector(setHiDPI:)] &&
           [settings instancesRespondToSelector:@selector(setModes:)] &&
           [mode instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)] &&
           [display instancesRespondToSelector:@selector(initWithDescriptor:)] &&
           [display instancesRespondToSelector:@selector(applySettings:)] &&
           [display instancesRespondToSelector:@selector(displayID)];
}

- (instancetype)initWithName:(NSString *)name serial:(uint32_t)serial
                       width:(uint32_t)width height:(uint32_t)height
                     refresh:(double)refresh retina:(BOOL)retina error:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    if (![LLDisplayLease available]) {
        return failLease(error, 1, @"Extended displays are unavailable on this version of macOS. Try mirroring.");
    }
    if (!serial || width < 320 || height < 200 || width > 8192 || height > 8192 ||
        (width | height) & 1 || !(refresh >= 1 && refresh <= 240)) {
        return failLease(error, 2, @"Invalid display size or refresh rate.");
    }

    @try {
        LLDescriptorABI *descriptor = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
        descriptor.queue = dispatch_get_main_queue();
        descriptor.name = name;
        descriptor.vendorID = 0x318C; // Synthetic LLL identifier
        descriptor.productID = 1;
        descriptor.serialNum = serial;
        if ([descriptor respondsToSelector:@selector(setSerialNumber:)]) {
            descriptor.serialNumber = serial;
        }
        descriptor.maxPixelsWide = width;
        descriptor.maxPixelsHigh = height;
        double mmPerPixel = 25.4 / (retina ? 218.0 : 109.0);
        descriptor.sizeInMillimeters = CGSizeMake(width * mmPerPixel, height * mmPerPixel);
        // D65 and sRGB / Rec. 709 primaries for the SDR stream.
        descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
        descriptor.redPrimary = CGPointMake(0.640, 0.330);
        descriptor.greenPrimary = CGPointMake(0.300, 0.600);
        descriptor.bluePrimary = CGPointMake(0.150, 0.060);

        unsigned scale = retina ? 2 : 1;
        LLModeABI *mode = [(LLModeABI *)[NSClassFromString(@"CGVirtualDisplayMode") alloc]
                            initWithWidth:width / scale height:height / scale refreshRate:refresh];
        LLSettingsABI *settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
        if (!descriptor || !mode || !settings) {
            return failLease(error, 3, @"macOS could not prepare the requested display mode.");
        }
        settings.hiDPI = retina ? 1 : 0;
        settings.modes = @[mode];
        _display = [(LLDisplayABI *)[NSClassFromString(@"CGVirtualDisplay") alloc]
                    initWithDescriptor:descriptor];
        if (!_display || ![_display applySettings:settings] || !_display.displayID) {
            return failLease(error, 4, @"macOS declined the extended display. Try a lower resolution or mirror a display.");
        }
        return self;
    } @catch (NSException *exception) {
        _display = nil;
        return failLease(error, 5, @"The extended display API changed or failed. Try mirroring.");
    }
}

- (CGDirectDisplayID)displayID { return _display.displayID; }
@end
