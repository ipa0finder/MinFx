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
        const float* fx = flow.channel(0);
        const float* fy = flow.channel(1);
        const float* source = (const float*)img.data;
        float* target = (float*)dst.data;
        const size_t inStep = img.cstep, outStep = dst.cstep;
        const int channels = img.c;
        // Rows run in parallel; sample positions are computed once and shared by all channels.
        dispatch_apply(h, DISPATCH_APPLY_AUTO, ^(size_t row) {
            const int y = (int)row;
            for (int x = 0; x < w; x++) {
                const int i = y * w + x;
                float sx = std::min(std::max(x + fx[i], 0.f), w - 1.f);
                float sy = std::min(std::max(y + fy[i], 0.f), h - 1.f);
                int x0 = (int)sx, y0 = (int)sy;
                int x1 = std::min(x0 + 1, w - 1), y1 = std::min(y0 + 1, h - 1);
                float ax = sx - x0, ay = sy - y0;
                int a = y0 * w + x0, b = y0 * w + x1, c = y1 * w + x0, d = y1 * w + x1;
                for (int k = 0; k < channels; k++) {
                    const float* p = source + k * inStep;
                    target[k * outStep + i] = (p[a] * (1 - ax) + p[b] * ax) * (1 - ay)
                                            + (p[c] * (1 - ax) + p[d] * ax) * ay;
                }
            }
        });
        return 0;
    }
};
DEFINE_LAYER_CREATOR(RifeWarp)

static NSError *FlowError(NSString *msg) {
    return [NSError errorWithDomain:@"MinFx.Flow" code:1 userInfo:@{NSLocalizedDescriptionKey: msg}];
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

static void StartGPU(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *mvk = [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"MoltenVK.framework/MoltenVK"];
        ncnn::create_gpu_instance(mvk.fileSystemRepresentation);
    });
}

@implementation FlowEngine {
    std::unique_ptr<ncnn::Net> _net;
    CVPixelBufferRef _keys[2];   // retained, so a pointer can't be reused while cached
    ncnn::Mat _inputs[2];
    int _next;
}

- (ncnn::Mat)input:(CVPixelBufferRef)pb width:(int)w height:(int)h paddedWidth:(int)pw paddedHeight:(int)ph {
    for (int i = 0; i < 2; i++)
        if (_keys[i] == pb && _inputs[i].w == pw && _inputs[i].h == ph) { _next = 1 - i; return _inputs[i]; }
    int slot = _next;
    _next = 1 - slot;
    CVPixelBufferRetain(pb);
    CVPixelBufferRelease(_keys[slot]);
    _keys[slot] = pb;
    _inputs[slot] = LoadFrame(pb, w, h, pw, ph);
    return _inputs[slot];
}

- (void)dealloc { [self unload]; }

- (nullable instancetype)initWithModelDirectory:(NSURL *)dir error:(NSError **)error {
    if (!(self = [super init])) return nil;
    StartGPU();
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
        ex.input("in0", [self input:a width:w height:h paddedWidth:pw paddedHeight:ph]);
        ex.input("in1", [self input:b width:w height:h paddedWidth:pw paddedHeight:ph]);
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

- (void)unload {
    for (int i = 0; i < 2; i++) {
        CVPixelBufferRelease(_keys[i]);
        _keys[i] = NULL;
        _inputs[i].release();
    }
    _net.reset();
}
@end

@implementation MatteEngine { std::unique_ptr<ncnn::Net> _net; }

- (nullable instancetype)initWithModelDirectory:(NSURL *)dir error:(NSError **)error {
    if (!(self = [super init])) return nil;
    StartGPU();
    _net = std::make_unique<ncnn::Net>();
    _net->opt.use_vulkan_compute = ncnn::get_gpu_count() > 0;
    if (_net->load_param([dir URLByAppendingPathComponent:@"model.param"].fileSystemRepresentation) != 0 ||
        _net->load_model([dir URLByAppendingPathComponent:@"model.bin"].fileSystemRepresentation) != 0) {
        if (error) *error = FlowError(@"The anime matting model is missing or did not load. Use the Apple engine.");
        return nil;
    }
    return self;
}

- (nullable NSData *)matteForFrame:(CVPixelBufferRef)frame {
    CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    ncnn::Mat in = ncnn::Mat::from_pixels_resize((const unsigned char *)CVPixelBufferGetBaseAddress(frame),
        ncnn::Mat::PIXEL_BGRA2RGB, (int)CVPixelBufferGetWidth(frame), (int)CVPixelBufferGetHeight(frame),
        (int)CVPixelBufferGetBytesPerRow(frame), 1024, 1024);
    CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    const float mean[3] = {0.485f * 255, 0.456f * 255, 0.406f * 255};
    const float norm[3] = {1 / 255.f, 1 / 255.f, 1 / 255.f};
    in.substract_mean_normalize(mean, norm);
    ncnn::Mat out;
    ncnn::Extractor ex = _net->create_extractor();
    ex.input("in0", in);
    if (ex.extract("out0", out) != 0 || out.empty()) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)out.w * out.h * sizeof(float)];
    const ncnn::Mat channel = out.channel(0);
    for (int y = 0; y < out.h; y++)
        memcpy((float *)data.mutableBytes + y * out.w, channel.row(y), out.w * sizeof(float));
    return data;
}
@end
