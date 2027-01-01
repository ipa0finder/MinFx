#import "FlowEngine.h"
#include <algorithm>
#include <memory>
#include <vector>
#if __has_include(<ncnn/ncnn/net.h>)
#include <ncnn/ncnn/net.h>
#include <ncnn/ncnn/layer.h>
#include <ncnn/ncnn/gpu.h>
#else
#include <ncnn/net.h>
#include <ncnn/layer.h>
#include <ncnn/gpu.h>
#endif

// RIFE's custom "rife.Warp" layer: bilinear backward warp (CPU; ncnn moves data to/from the GPU).
class RifeWarp : public ncnn::Layer {
public:
    RifeWarp() { one_blob_only = false; }
    int forward(const std::vector<ncnn::Mat>& in, std::vector<ncnn::Mat>& out, const ncnn::Option& opt) const override {
        const ncnn::Mat& img = in[0];
        const ncnn::Mat& flow = in[1];
        const int w = img.w, h = img.h;
        ncnn::Mat& dst = out[0];
        dst.create(w, h, img.c, (size_t)4u, 1, opt.blob_allocator);
        if (dst.empty()) return -100;
        const ncnn::Mat fx = flow.channel(0), fy = flow.channel(1);
        for (int c = 0; c < img.c; c++) {
            const ncnn::Mat src = img.channel(c);
            float* d = dst.channel(c);
            for (int y = 0; y < h; y++) {
                for (int x = 0; x < w; x++) {
                    float sx = std::min(std::max(x + fx.row(y)[x], 0.f), w - 1.f);
                    float sy = std::min(std::max(y + fy.row(y)[x], 0.f), h - 1.f);
                    int x0 = (int)sx, y0 = (int)sy;
                    int x1 = std::min(x0 + 1, w - 1), y1 = std::min(y0 + 1, h - 1);
                    float ax = sx - x0, ay = sy - y0;
                    const float* r0 = src.row(y0);
                    const float* r1 = src.row(y1);
                    *d++ = (r0[x0] * (1 - ax) + r0[x1] * ax) * (1 - ay)
                         + (r1[x0] * (1 - ax) + r1[x1] * ax) * ay;
                }
            }
        }
        return 0;
    }
};
DEFINE_LAYER_CREATOR(RifeWarp)

static NSError *FlowError(NSString *msg) {
    return [NSError errorWithDomain:@"MinFx.Flow" code:1 userInfo:@{NSLocalizedDescriptionKey: msg}];
}

@implementation FlowEngine { std::unique_ptr<ncnn::Net> _net; }

- (nullable instancetype)initWithModelDirectory:(NSURL *)dir error:(NSError **)error {
    if (!(self = [super init])) return nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *mvk = [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"MoltenVK.framework/MoltenVK"];
        ncnn::create_gpu_instance(mvk.fileSystemRepresentation);
    });
    if (ncnn::get_gpu_count() == 0) { if (error) *error = FlowError(@"No Vulkan GPU (MoltenVK failed to load)."); return nil; }
    _net = std::make_unique<ncnn::Net>();
    _net->opt.use_vulkan_compute = true;
    _net->opt.use_fp16_packed = true;
    _net->opt.use_fp16_storage = true;
    _net->opt.use_fp16_arithmetic = false;
    _net->register_custom_layer("rife.Warp", RifeWarp_layer_creator);
    if (_net->load_param([dir URLByAppendingPathComponent:@"flownet.param"].fileSystemRepresentation) != 0 ||
        _net->load_model([dir URLByAppendingPathComponent:@"flownet.bin"].fileSystemRepresentation) != 0) {
        if (error) *error = FlowError(@"Model failed to load. Use a RIFE v4 ncnn model.");
        return nil;
    }
    return self;
}

static ncnn::Mat LoadFrame(CVPixelBufferRef pb, int w, int h, int pw, int ph) {
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    ncnn::Mat m = ncnn::Mat::from_pixels_resize((const unsigned char *)CVPixelBufferGetBaseAddress(pb),
        ncnn::Mat::PIXEL_BGRA2RGB, (int)CVPixelBufferGetWidth(pb), (int)CVPixelBufferGetHeight(pb),
        (int)CVPixelBufferGetBytesPerRow(pb), w, h);
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    const float norm[3] = {1 / 255.f, 1 / 255.f, 1 / 255.f};
    m.substract_mean_normalize(0, norm);
    ncnn::Mat padded;
    ncnn::copy_make_border(m, padded, 0, ph - h, 0, pw - w, ncnn::BORDER_CONSTANT, 0.f);
    return padded;
}

- (nullable CVPixelBufferRef)interpolate:(CVPixelBufferRef)a with:(CVPixelBufferRef)b timestep:(float)t scale:(float)scale {
    if (!_net) return nil;
    int w = std::max(64, (int)(CVPixelBufferGetWidth(a) * scale));
    int h = std::max(64, (int)(CVPixelBufferGetHeight(a) * scale));
    int pw = (w + 63) / 64 * 64, ph = (h + 63) / 64 * 64;
    ncnn::Mat time(pw, ph, 1);
    time.fill(t);
    ncnn::Mat out, cropped;
    {
        ncnn::Extractor ex = _net->create_extractor();
        ex.input("in0", LoadFrame(a, w, h, pw, ph));
        ex.input("in1", LoadFrame(b, w, h, pw, ph));
        ex.input("in2", time);
        if (ex.extract("out0", out) != 0) return nil;
    }
    ncnn::copy_cut_border(out, cropped, 0, ph - h, 0, pw - w);
    const float denorm[3] = {255.f, 255.f, 255.f};
    cropped.substract_mean_normalize(0, denorm);
    NSDictionary *attrs = @{(id)kCVPixelBufferMetalCompatibilityKey: @YES,
                            (id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    CVPixelBufferRef result = nil;
    if (CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)attrs, &result) != kCVReturnSuccess) return nil;
    CVPixelBufferLockBaseAddress(result, 0);
    cropped.to_pixels((unsigned char *)CVPixelBufferGetBaseAddress(result), ncnn::Mat::PIXEL_RGB2BGRA,
                      (int)CVPixelBufferGetBytesPerRow(result));
    CVPixelBufferUnlockBaseAddress(result, 0);
    return result;
}

- (void)unload { _net.reset(); }
@end
