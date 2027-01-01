// The last step of the picture: takes the finished PS2 frame (640x512) and scales it to the window.
//   Original  smooth scaling, nothing added        Pixels  hard pixel edges
//   MetalFX   Apple's spatial upscaler             AI      Apple's super resolution network (x2), then MetalFX
// The PS2 picture itself is never changed; gs_metal.mm draws it exactly as the console does.
#include "present.h"
#include "settings.h"
#include "ps2_runtime.h"
#include "runtime/ee_scheduler.h"
#include <raylib.h>
#include <array>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <dlfcn.h>
#import <AppKit/AppKit.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <VideoToolbox/VideoToolbox.h>

@interface AvatarPictureView : NSView
@end
@implementation AvatarPictureView
- (NSView *)hitTest:(NSPoint)p { return nil; } // mouse and keyboard stay with the game's own view
- (BOOL)isOpaque { return YES; }
@end

namespace
{
constexpr const char *kShader = R"(
#include <metal_stdlib>
using namespace metal;
struct V { float4 pos [[position]]; float2 uv; };
vertex V vs(uint i [[vertex_id]]) {
    float2 p = float2((i << 1) & 2, i & 2);
    return { float4(p * float2(2, -2) + float2(-1, 1), 0, 1), p };
}
constexpr sampler smooth(filter::linear, address::clamp_to_edge);
fragment float4 fsSmooth(V in [[stage_in]], texture2d<float> t [[texture(0)]]) { return float4(t.sample(smooth, in.uv).rgb, 1); }
// Hard pixels whose borders are blended over one screen pixel, so that uneven scales stay regular.
fragment float4 fsPixels(V in [[stage_in]], texture2d<float> t [[texture(0)]]) {
    float2 size(t.get_width(), t.get_height()), p = in.uv * size, w = max(fwidth(p), 1e-5);
    float2 base = floor(p - 0.5) + 0.5, f = saturate((p - base - 0.5) / w + 0.5);
    return float4(t.sample(smooth, (base + f) / size).rgb, 1);
}
// The network works on brightness and half size colour (BT.601, video range).
constant float3 kY(0.299, 0.587, 0.114);
kernel void toLuma(texture2d<float> s [[texture(0)]], texture2d<float, access::write> y [[texture(1)]], uint2 p [[thread_position_in_grid]]) {
    y.write((16 + 219 * dot(s.read(p).rgb, kY)) / 255, p);
}
kernel void toChroma(texture2d<float> s [[texture(0)]], texture2d<float, access::write> c [[texture(1)]], uint2 p [[thread_position_in_grid]]) {
    float3 a = s.sample(smooth, (float2(p) + 0.5) * 2 / float2(s.get_width(), s.get_height())).rgb;
    float l = dot(a, kY);
    c.write(float4((128 + 224 * float2((a.b - l) / 1.772, (a.r - l) / 1.402)) / 255, 0, 0), p);
}
// Brightness from the network; the colour comes from the original, which has twice its colour resolution.
kernel void fromLuma(texture2d<float> s [[texture(0)]], texture2d<float> y [[texture(1)]], texture2d<float, access::write> o [[texture(2)]],
                     uint2 p [[thread_position_in_grid]]) {
    float3 a = s.sample(smooth, (float2(p) + 0.5) / float2(o.get_width(), o.get_height())).rgb;
    float l = (y.read(p).r * 255 - 16) / 219;
    o.write(float4(saturate(a + (l - dot(a, kY))), 1), p);
}
)";

constexpr int kRing = 3;

struct API_AVAILABLE(macos(26.0)) Network // one super resolution session and its buffers
{
    VTFrameProcessor *processor;
    CVMetalTextureCacheRef cache = nullptr;
    struct Slot
    {
        CVPixelBufferRef in = nullptr, out = nullptr;
        CVMetalTextureRef refs[3] = {};
        id<MTLTexture> luma, chroma, outLuma, rgb;
        VTLowLatencySuperResolutionScalerParameters *params;
    } slots[kRing];

    ~Network()
    {
        for (Slot &s : slots)
        {
            for (CVMetalTextureRef r : s.refs) if (r) CFRelease(r);
            if (s.in) CVPixelBufferRelease(s.in);
            if (s.out) CVPixelBufferRelease(s.out);
        }
        if (cache) CFRelease(cache);
        [processor endSession];
    }

    id<MTLTexture> plane(CVPixelBufferRef b, int i, CVMetalTextureRef *ref)
    {
        CVMetalTextureCacheCreateTextureFromImage(nullptr, cache, b, (__bridge CFDictionaryRef)@{
            (id)kCVMetalTextureUsage : @(MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)},
            i ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm, CVPixelBufferGetWidthOfPlane(b, i), CVPixelBufferGetHeightOfPlane(b, i), i, ref);
        return *ref ? CVMetalTextureGetTexture(*ref) : nil;
    }

    // Loads the model; this can take a moment, so it runs beside the game.
    static std::shared_ptr<Network> make(id<MTLDevice> device, int w, int h, NSString **problem)
    {
        auto n = std::make_shared<Network>();
        const NSArray *factors = [VTLowLatencySuperResolutionScalerConfiguration supportedScaleFactorsForFrameWidth:w frameHeight:h];
        if (![factors containsObject:@2]) { *problem = @"The AI model does not accept this picture size."; return nullptr; }
        auto *config = [[VTLowLatencySuperResolutionScalerConfiguration alloc] initWithFrameWidth:w frameHeight:h scaleFactor:2];
        n->processor = [VTFrameProcessor new];
        NSError *error = nil;
        if (!config || ![n->processor startSessionWithConfiguration:config error:&error])
        {
            *problem = [NSString stringWithFormat:@"The AI model could not start: %@", error.localizedDescription ?: @"unknown error"];
            return nullptr;
        }
        CVMetalTextureCacheCreate(nullptr, nullptr, device, nullptr, &n->cache);
        auto buffer = [](int bw, int bh, NSDictionary *attributes, CVPixelBufferRef *out)
        {
            NSMutableDictionary *a = [attributes mutableCopy];
            a[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
            CVPixelBufferCreate(nullptr, bw, bh, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, (__bridge CFDictionaryRef)a, out);
        };
        for (Slot &s : n->slots)
        {
            buffer(w, h, config.sourcePixelBufferAttributes, &s.in);
            buffer(w * 2, h * 2, config.destinationPixelBufferAttributes, &s.out);
            if (s.in && s.out && n->cache)
            {
                s.luma = n->plane(s.in, 0, &s.refs[0]);
                s.chroma = n->plane(s.in, 1, &s.refs[1]);
                s.outLuma = n->plane(s.out, 0, &s.refs[2]);
                MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w * 2 height:h * 2 mipmapped:NO];
                d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
                d.storageMode = MTLStorageModePrivate;
                s.rgb = [device newTextureWithDescriptor:d];
                auto *in = [[VTFrameProcessorFrame alloc] initWithBuffer:s.in presentationTimeStamp:kCMTimeZero];
                auto *out = [[VTFrameProcessorFrame alloc] initWithBuffer:s.out presentationTimeStamp:kCMTimeZero];
                if (in && out) s.params = [[VTLowLatencySuperResolutionScalerParameters alloc] initWithSourceFrame:in destinationFrame:out];
            }
            if (!s.luma || !s.chroma || !s.outLuma || !s.rgb || !s.params) { *problem = @"The AI model's buffers could not be created."; return nullptr; }
        }
        return n;
    }
};

struct Presenter
{
    PS2Runtime *rt = nullptr;
    NSWindow *window;
    AvatarPictureView *view;
    CAMetalLayer *layer;
    NSTextField *label, *pauseLabel;
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> smooth, pixels;
    id<MTLComputePipelineState> toLuma, toChroma, fromLuma;
    id<MTLTexture> source[kRing], scaled, offscreen, lastShown;
    id<MTLFXSpatialScaler> scaler;
    std::shared_ptr<void> network; // a Network; macOS 26 and later
    bool networkLoading = false;
    std::string problem;

    std::vector<uint8_t> frame, next;
    uint32_t width = 0, height = 0;
    uint64_t lastTick = ~0ull;
    int ring = 0;
    std::atomic<int> inFlight{0};
    std::atomic<double> gpuMs{0};
    bool changed = false, busy = false;
    bool ghost = false; // tests: a real window outside the visible desktop
    bool hidden = false, paused = false, showRate = false;
    int mode = AvatarUpscalingOriginal, shape = AvatarShape4x3;
    std::chrono::steady_clock::time_point rateStart{}, lastMouse{};
    uint64_t rateTick = 0;
    uint32_t shown = 0;
    NSPoint mouse{};
    id<NSObject> activity;

    bool start(PS2Runtime &runtime);
    void step();
    bool fetch();
    void draw();
    void rate();
    void loadNetwork();
    id<MTLTexture> metalFX(id<MTLCommandBuffer> cb, id<MTLTexture> from, NSUInteger w, NSUInteger h);
};
Presenter *gP;

bool Presenter::start(PS2Runtime &runtime)
{
    rt = &runtime;
    ghost = std::getenv("AVATAR_GHOST") != nullptr;
    hidden = avatarIsTest() && !ghost;
    window = (__bridge NSWindow *)GetWindowHandle();
    device = MTLCreateSystemDefaultDevice();
    queue = [device newCommandQueue];
    NSError *error = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:@(kShader) options:nil error:&error];
    if (!window || !lib) { std::fprintf(stderr, "[present] %s\n", error ? error.localizedDescription.UTF8String : "no window"); return false; }
    auto render = [&](NSString *fs)
    {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [lib newFunctionWithName:@"vs"];
        d.fragmentFunction = [lib newFunctionWithName:fs];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        return [device newRenderPipelineStateWithDescriptor:d error:nil];
    };
    auto compute = [&](NSString *name) { return [device newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:nil]; };
    smooth = render(@"fsSmooth");
    pixels = render(@"fsPixels");
    toLuma = compute(@"toLuma");
    toChroma = compute(@"toChroma");
    fromLuma = compute(@"fromLuma");
    if (!smooth || !pixels || !toLuma || !toChroma || !fromLuma) return false;

    layer = [CAMetalLayer layer];
    layer.device = device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    layer.opaque = YES;
    layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    layer.colorspace = srgb;
    CGColorSpaceRelease(srgb);
    NSView *content = window.contentView;
    view = [[AvatarPictureView alloc] initWithFrame:content.bounds];
    view.layer = layer;
    view.wantsLayer = YES;
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [content addSubview:view];

    label = [NSTextField labelWithString:@""];
    label.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightSemibold];
    label.textColor = NSColor.whiteColor;
    label.wantsLayer = YES;
    label.drawsBackground = YES;
    label.backgroundColor = [NSColor colorWithWhite:0 alpha:0.55];
    label.hidden = YES;
    [view addSubview:label];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:10],
        [label.topAnchor constraintEqualToAnchor:view.topAnchor constant:10]]];

    pauseLabel = [NSTextField labelWithString:@""];
    pauseLabel.alignment = NSTextAlignmentCenter;
    pauseLabel.maximumNumberOfLines = 0;
    pauseLabel.wantsLayer = YES;
    pauseLabel.layer.backgroundColor = CGColorCreateGenericGray(0, 0.75);
    pauseLabel.layer.cornerRadius = 16;
    pauseLabel.hidden = YES;
    [view addSubview:pauseLabel];
    pauseLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [pauseLabel.centerXAnchor constraintEqualToAnchor:view.centerXAnchor],
        [pauseLabel.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        [pauseLabel.widthAnchor constraintEqualToConstant:380]]];

    window.collectionBehavior |= NSWindowCollectionBehaviorFullScreenPrimary;
    if (ghost)
    {
        [window orderBack:nil];
        [window setFrameOrigin:NSMakePoint(-6000, -6000)];
    }
    // Menus, sliders and window resizing hold up the game's own loop; keep the picture moving meanwhile.
    NSTimer *timer = [NSTimer timerWithTimeInterval:1.0 / 120 repeats:YES block:^(NSTimer *) { step(); }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSEventTrackingRunLoopMode];
    return true;
}

// Takes the picture the console shows now. False if it is the same as before.
bool Presenter::fetch()
{
    const uint64_t tick = rt->eeScheduler().currentVSyncTick();
    if (tick == lastTick) return false;
    lastTick = tick;
    rt->gs().latchHostPresentationFrame();
    uint32_t w = 0, h = 0;
    if (!rt->gs().copyLatchedHostPresentationFrame(next, w, h, nullptr, nullptr, nullptr) || !w || !h || next.size() < size_t(w) * h * 4) return false;
    if (w == width && h == height && next == frame) return false;
    frame.swap(next);
    width = w;
    height = h;
    return true;
}

void Presenter::loadNetwork()
{
    if (@available(macOS 26.0, *))
    {
        if (networkLoading || !problem.empty()) return;
        networkLoading = true;
        const int w = width, h = height;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *text = @"";
            std::shared_ptr<void> made = Network::make(device, w, h, &text);
            CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
                networkLoading = false;
                problem = text.UTF8String;
                if (!problem.empty()) std::fprintf(stderr, "[present] %s\n", problem.c_str());
                if (mode == AvatarUpscalingAI && w == int(width) && h == int(height)) network = made;
                changed = true;
            });
            CFRunLoopWakeUp(CFRunLoopGetMain());
        });
    }
}

id<MTLTexture> Presenter::metalFX(id<MTLCommandBuffer> cb, id<MTLTexture> from, NSUInteger w, NSUInteger h)
{
    if (w <= from.width || h <= from.height) return from; // it only enlarges
    if (!scaler || scaler.inputWidth != from.width || scaler.inputHeight != from.height || scaler.outputWidth != w || scaler.outputHeight != h)
    {
        MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
        d.inputWidth = from.width;
        d.inputHeight = from.height;
        d.outputWidth = w;
        d.outputHeight = h;
        d.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
        d.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
        d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        scaler = [d newSpatialScalerWithDevice:device];
        if (!scaler) return from;
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
        t.storageMode = MTLStorageModePrivate;
        t.usage = scaler.outputTextureUsage | MTLTextureUsageShaderRead;
        scaled = [device newTextureWithDescriptor:t];
    }
    scaler.colorTexture = from;
    scaler.outputTexture = scaled;
    [scaler encodeToCommandBuffer:cb];
    return scaled;
}

void Presenter::draw()
{
    const CGFloat scale = window.backingScaleFactor;
    const CGSize size = CGSizeMake(std::max(1.0, std::floor(view.bounds.size.width * scale)), std::max(1.0, std::floor(view.bounds.size.height * scale)));
    if (!CGSizeEqualToSize(layer.drawableSize, size))
    {
        layer.contentsScale = scale;
        layer.drawableSize = size;
        changed = true;
    }
    if (!changed || !width || inFlight.load() >= kRing) return;
    id<MTLTexture> target;
    id<CAMetalDrawable> drawable = nil;
    if (hidden)
    {
        if (!offscreen || offscreen.width != size.width || offscreen.height != size.height)
        {
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:size.width height:size.height mipmapped:NO];
            d.usage = MTLTextureUsageRenderTarget;
            offscreen = [device newTextureWithDescriptor:d];
        }
        target = offscreen;
    }
    else
    {
        if (!ghost && !(window.occlusionState & NSWindowOcclusionStateVisible)) return; // nobody sees it
        drawable = [layer nextDrawable];
        if (!drawable) return;
        target = drawable.texture;
    }

    ring = (ring + 1) % kRing;
    id<MTLTexture> __strong &src = source[ring];
    if (!src || src.width != width || src.height != height)
    {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:width height:height mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        src = [device newTextureWithDescriptor:d];
    }
    [src replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:frame.data() bytesPerRow:width * 4];

    double w = size.width, h = size.height;
    if (shape != AvatarShapeFill)
    {
        const double ratio = shape == AvatarShape16x9 ? 16.0 / 9 : 4.0 / 3;
        w = std::min(w, std::round(h * ratio));
        h = std::min(h, std::round(w / ratio));
    }

    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLTexture> picture = src;
    std::shared_ptr<void> used;
    if (mode == AvatarUpscalingAI)
    {
        if (@available(macOS 26.0, *))
        {
            if (auto n = std::static_pointer_cast<Network>(network); n && n->slots[0].luma.width == width && n->slots[0].luma.height == height)
            {
                Network::Slot &s = n->slots[ring];
                auto run = [&](id<MTLComputePipelineState> p, NSArray<id<MTLTexture>> *textures)
                {
                    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
                    [e setComputePipelineState:p];
                    for (NSUInteger i = 0; i < textures.count; ++i) [e setTexture:textures[i] atIndex:i];
                    const id<MTLTexture> out = textures.lastObject;
                    [e dispatchThreads:MTLSizeMake(out.width, out.height, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    [e endEncoding];
                };
                run(toLuma, @[ src, s.luma ]);
                run(toChroma, @[ src, s.chroma ]);
                [n->processor processWithCommandBuffer:cb parameters:s.params];
                run(fromLuma, @[ src, s.outLuma, s.rgb ]);
                picture = s.rgb;
                used = network;
            }
            else
            {
                network.reset();
                loadNetwork();
            }
        }
    }
    if (mode == AvatarUpscalingMetalFX || used) picture = metalFX(cb, picture, NSUInteger(w), NSUInteger(h));

    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:mode == AvatarUpscalingPixels ? pixels : smooth];
    [e setViewport:(MTLViewport){std::floor((size.width - w) / 2), std::floor((size.height - h) / 2), w, h, 0, 1}];
    [e setFragmentTexture:picture atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    if (drawable) [cb presentDrawable:drawable];
    ++inFlight;
    const auto begun = std::chrono::steady_clock::now();
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        (void)used; // the session lives until its last picture is finished
        gpuMs = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - begun).count();
        if (done.error) std::fprintf(stderr, "[present] %s\n", done.error.localizedDescription.UTF8String);
        --inFlight;
    }];
    [cb commit];
    lastShown = target;
    changed = false;
}

// Once a second: the small display in the corner and, in tests, the log.
void Presenter::rate()
{
    static const bool log = std::getenv("PS2X_PERF_LOG") != nullptr;
    const auto now = std::chrono::steady_clock::now();
    const double s = std::chrono::duration<double>(now - rateStart).count();
    if (s < (log ? 5.0 : 1.0)) return;
    const uint64_t tick = rt->eeScheduler().currentVSyncTick();
    if (rateStart.time_since_epoch().count())
    {
        if (log)
            std::fprintf(stderr, "[perf] vsync=%llu guest_vps=%.1f pictures=%.1f upscaling=%d latency_ms=%.1f\n", (unsigned long long)tick, (tick - rateTick) / s, shown / s,
                         mode == AvatarUpscalingAI && !network ? 0 : mode, gpuMs.load());
        label.stringValue = [NSString stringWithFormat:@" %.0f pictures/s · speed %.0f %% · scaling %.1f ms ", shown / s, (tick - rateTick) / s * 2, gpuMs.load()];
    }
    rateStart = now;
    rateTick = tick;
    shown = 0;
}

void Presenter::step()
{
    if (busy) return;
    busy = true;
    @autoreleasepool
    {
        if (fetch()) { changed = true; ++shown; }
        draw();
        rate();
        label.hidden = !showRate || paused;

        // Full screen: put the pointer away when it has not moved for two seconds.
        const auto now = std::chrono::steady_clock::now();
        const NSPoint p = NSEvent.mouseLocation;
        if (!NSEqualPoints(p, mouse)) { mouse = p; lastMouse = now; }
        else if (now - lastMouse > std::chrono::seconds(2) && window.isKeyWindow && avatarIsFullScreen()) [NSCursor setHiddenUntilMouseMoves:YES];

        const bool awake = !paused && !hidden; // no display sleep while somebody plays with a controller
        if (awake && !activity)
            activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical | NSActivityIdleDisplaySleepDisabled reason:@"Playing"];
        else if (!awake && activity) { [NSProcessInfo.processInfo endActivity:activity]; activity = nil; }
    }
    busy = false;
}
}

bool startPresenter(PS2Runtime &rt)
{
    auto *p = new Presenter;
    if (!p->start(rt)) { delete p; return false; }
    gP = p;
    g_hostPresenter = [] { gP->step(); };
    return true;
}

static bool savePng(CGImageRef image, const std::string &file)
{
    CGImageDestinationRef d = image ? CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(file.c_str())], (__bridge CFStringRef)UTTypePNG.identifier, 1, nullptr) : nullptr;
    if (!d) return false;
    CGImageDestinationAddImage(d, image, nullptr);
    const bool ok = CGImageDestinationFinalize(d);
    CFRelease(d);
    return ok;
}

bool savePresentedPicture(const std::string &file)
{
    if (gP && gP->ghost) // what the window server really shows, for each window of the game
    {
        usleep(300000); // let menu actions of the same moment take effect
        auto capture = reinterpret_cast<CGImageRef (*)(CGRect, uint32_t, uint32_t, uint32_t)>(dlsym(RTLD_DEFAULT, "CGWindowListCreateImage"));
        __block NSArray<NSNumber *> *ids;
        dispatch_sync(dispatch_get_main_queue(), ^{
            NSMutableArray *a = [NSMutableArray array];
            for (NSWindow *w in NSApp.windows)
                if (w.visible) { [a addObject:@(w.windowNumber)]; std::fprintf(stderr, "[ghost] window %ld at %s\n", (long)w.windowNumber, NSStringFromRect(w.frame).UTF8String); }
            ids = a;
        });
        bool ok = capture && ids.count;
        for (NSNumber *n in ids)
        {
            CGImageRef image = capture(CGRectNull, 1 << 3 /* this window */, n.unsignedIntValue, 1 /* without shadow */);
            ok = savePng(image, file + (n == ids.firstObject ? "" : "." + std::string(n.stringValue.UTF8String) + ".png")) && ok;
            if (image) CGImageRelease(image);
        }
        if (!ok) std::fprintf(stderr, "[ghost] no picture\n");
        return ok;
    }
    id<MTLTexture> t = gP ? gP->lastShown : nil;
    if (!t || !gP->hidden) return false;
    while (gP->inFlight.load()) usleep(1000);
    std::vector<uint8_t> px(t.width * t.height * 4);
    [t getBytes:px.data() bytesPerRow:t.width * 4 fromRegion:MTLRegionMake2D(0, 0, t.width, t.height) mipmapLevel:0];
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(px.data(), t.width, t.height, 8, t.width * 4, cs, uint32_t(kCGImageAlphaNoneSkipFirst) | uint32_t(kCGBitmapByteOrder32Little));
    CGImageRef image = CGBitmapContextCreateImage(c);
    const bool ok = savePng(image, file);
    CGImageRelease(image);
    CGContextRelease(c);
    CGColorSpaceRelease(cs);
    return ok;
}

// ---- settings -----------------------------------------------------------------------------------
bool avatarIsTest(void) { return std::getenv("AVATAR_HIDDEN") != nullptr; }
bool avatarUpscalingAvailable(int mode)
{
    if (!gP) return false;
    if (mode == AvatarUpscalingMetalFX) return [MTLFXSpatialScalerDescriptor supportsDevice:gP->device];
    if (mode != AvatarUpscalingAI) return true;
    if (@available(macOS 26.0, *)) return VTLowLatencySuperResolutionScalerConfiguration.supported;
    return false;
}
void avatarSetUpscaling(int mode)
{
    if (!gP || gP->mode == mode) return;
    gP->mode = avatarUpscalingAvailable(mode) ? mode : AvatarUpscalingOriginal;
    gP->problem.clear();
    gP->network.reset();
    gP->changed = true;
}
const char *avatarUpscalingProblem(void) { return gP ? gP->problem.c_str() : ""; }
void avatarSetShape(int shape)
{
    if (!gP) return;
    gP->shape = shape;
    // The window keeps the picture's shape while it is resized.
    if (shape == AvatarShapeFill) gP->window.contentResizeIncrements = NSMakeSize(1, 1);
    else
    {
        const NSSize ratio = shape == AvatarShape16x9 ? NSMakeSize(16, 9) : NSMakeSize(4, 3);
        int w, h;
        avatarGetWindowSize(&w, &h);
        gP->window.contentAspectRatio = ratio;
        if (w * ratio.height != h * ratio.width) avatarSetWindowSize(int(std::lround(h * ratio.width / ratio.height)), h);
    }
    gP->changed = true;
}
void avatarSetShowRate(bool on) { if (gP) gP->showRate = on; }
void avatarSetPaused(const char *hint)
{
    g_hostPaused = hint != nullptr;
    if (!gP) return;
    gP->paused = hint != nullptr;
    gP->pauseLabel.hidden = !hint;
    if (!hint) return;
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.alignment = NSTextAlignmentCenter;
    style.paragraphSpacing = 6;
    auto text = [&](NSString *s, CGFloat size, NSFontWeight weight, CGFloat white)
    {
        return [[NSAttributedString alloc] initWithString:s attributes:@{NSFontAttributeName : [NSFont systemFontOfSize:size weight:weight],
            NSForegroundColorAttributeName : [NSColor colorWithWhite:white alpha:1], NSParagraphStyleAttributeName : style}];
    };
    NSMutableAttributedString *all = [[NSMutableAttributedString alloc] initWithAttributedString:text(@"\nPaused\n", 34, NSFontWeightBold, 1)];
    [all appendAttributedString:text([@(hint) stringByAppendingString:@"\n"], 15, NSFontWeightRegular, 0.85)];
    if (![gP->pauseLabel.attributedStringValue isEqualToAttributedString:all]) gP->pauseLabel.attributedStringValue = all;
}
bool avatarIsFullScreen(void) { return gP && (gP->window.styleMask & NSWindowStyleMaskFullScreen); }
void avatarSetFullScreen(bool on) { if (gP && on != avatarIsFullScreen()) [gP->window toggleFullScreen:nil]; }
void avatarGetWindowSize(int *w, int *h)
{
    const NSSize s = gP ? gP->view.bounds.size : NSZeroSize;
    *w = int(std::lround(s.width));
    *h = int(std::lround(s.height));
}
void avatarGetScreenSize(int *w, int *h)
{
    NSScreen *screen = (gP ? gP->window.screen : nil) ?: NSScreen.mainScreen;
    const NSRect r = [NSWindow contentRectForFrameRect:screen.visibleFrame styleMask:NSWindowStyleMaskTitled];
    *w = int(r.size.width);
    *h = int(r.size.height);
}
void avatarSetWindowSize(int w, int h)
{
    if (!gP || avatarIsFullScreen()) return;
    int mw, mh;
    avatarGetScreenSize(&mw, &mh);
    const double k = std::min({1.0, double(mw) / w, double(mh) / h}); // never larger than the screen
    NSWindow *window = gP->window;
    const NSRect old = window.frame, inside = (window.screen ?: NSScreen.mainScreen).visibleFrame;
    NSRect f = [window frameRectForContentRect:NSMakeRect(0, 0, std::floor(w * k), std::floor(h * k))];
    f.origin.x = std::clamp(NSMidX(old) - f.size.width / 2, NSMinX(inside), std::max(NSMinX(inside), NSMaxX(inside) - f.size.width));
    f.origin.y = std::clamp(NSMidY(old) - f.size.height / 2, NSMinY(inside), std::max(NSMinY(inside), NSMaxY(inside) - f.size.height));
    [window setFrame:f display:YES];
}
