#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
NS_ASSUME_NONNULL_BEGIN
/// One loaded RIFE v4 model. Use from a single thread.
@interface FlowEngine : NSObject
- (nullable instancetype)initWithModelDirectory:(NSURL *)dir error:(NSError **)error;
- (nullable CVPixelBufferRef)interpolate:(CVPixelBufferRef)a with:(CVPixelBufferRef)b
    timestep:(float)t scale:(float)scale CF_RETURNS_RETAINED NS_SWIFT_NAME(interpolate(_:_:timestep:scale:));
- (void)unload;
@end
NS_ASSUME_NONNULL_END
