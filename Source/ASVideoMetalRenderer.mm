//
//  ASVideoMetalRenderer.mm
//  Texture
//

#import "ASVideoMetalRenderer.h"

#if AS_USE_VIDEO

#import <CoreVideo/CoreVideo.h>
#import <simd/simd.h>

#pragma mark - Shader

static NSString * const kASVideoMetalShaderSource = @""
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct VertexOut {\n"
"    float4 position [[position]];\n"
"    float2 texCoord;\n"
"};\n"
"\n"
"struct FragUniforms {\n"
"    float2 viewSize;\n"
"    float cornerRadius;\n"
"    float2 textureScale;\n"
"};\n"
"\n"
"vertex VertexOut vertexShader(uint vid [[vertex_id]]) {\n"
"    float2 positions[4] = { {-1,-1}, {1,-1}, {-1,1}, {1,1} };\n"
"    float2 texCoords[4] = { {0,1}, {1,1}, {0,0}, {1,0} };\n"
"    VertexOut out;\n"
"    out.position = float4(positions[vid], 0, 1);\n"
"    out.texCoord = texCoords[vid];\n"
"    return out;\n"
"}\n"
"\n"
"// Signed distance from a rounded rect centered at origin with half-size `b` and radius `r`\n"
"float roundedRectSDF(float2 p, float2 b, float r) {\n"
"    float2 q = abs(p) - b + r;\n"
"    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;\n"
"}\n"
"\n"
"fragment float4 fragmentShader(VertexOut in [[stage_in]],\n"
"                               texture2d<float> tex [[texture(0)]],\n"
"                               constant FragUniforms &uniforms [[buffer(0)]]) {\n"
"    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
"    // Apply textureScale around the centre of the texture coords. textureScale < 1\n"
"    // crops (aspect-fill); > 1 letterboxes (aspect-fit) — see -renderTexture:videoSize:.\n"
"    float2 centred = in.texCoord - 0.5;\n"
"    float2 scaled  = centred * uniforms.textureScale + 0.5;\n"
"    bool outOfBounds = any(scaled < 0.0) || any(scaled > 1.0);\n"
"    float4 color = outOfBounds ? float4(0.0) : tex.sample(s, scaled);\n"
"\n"
"    float r = uniforms.cornerRadius;\n"
"    if (r > 0.0) {\n"
"        float2 pixelPos = in.texCoord * uniforms.viewSize - uniforms.viewSize * 0.5;\n"
"        float2 halfSize = uniforms.viewSize * 0.5;\n"
"        float dist = roundedRectSDF(pixelPos, halfSize, r);\n"
"        float alpha = 1.0 - smoothstep(-1.0, 0.5, dist);\n"
"        color.a *= alpha;\n"
"    }\n"
"\n"
"    return color;\n"
"}\n";

typedef struct {
  simd_float2 viewSize;
  float cornerRadius;
  float _padding;
  simd_float2 textureScale;
} ASVideoFragUniforms;

#pragma mark - Shared Metal Pipeline

/// Shared pipeline so we compile the shader once across all renderer instances.
/// Mirrors `MetalPipeline.shared` in MetalVideoRenderer.swift.
@interface ASVideoMetalPipeline : NSObject
@property (nonatomic, readonly, nullable) id<MTLDevice> device;
@property (nonatomic, readonly, nullable) id<MTLCommandQueue> commandQueue;
@property (nonatomic, readonly, nullable) id<MTLRenderPipelineState> pipelineState;
+ (nullable instancetype)shared;
@end

@implementation ASVideoMetalPipeline

+ (nullable instancetype)shared
{
  static ASVideoMetalPipeline *sShared;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    sShared = [[ASVideoMetalPipeline alloc] init];
    if (sShared.device == nil) {
      sShared = nil;
    }
  });
  return sShared;
}

- (instancetype)init
{
  if (!(self = [super init])) { return nil; }

  _device = MTLCreateSystemDefaultDevice();
  if (!_device) { return self; }

  _commandQueue = [_device newCommandQueue];
  if (!_commandQueue) { _device = nil; return self; }

  NSError *error = nil;
  id<MTLLibrary> library = [_device newLibraryWithSource:kASVideoMetalShaderSource
                                                 options:nil
                                                   error:&error];
  if (!library) {
    NSLog(@"ASVideoMetalRenderer: shader compile failed: %@", error);
    _device = nil;
    _commandQueue = nil;
    return self;
  }

  MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
  descriptor.vertexFunction   = [library newFunctionWithName:@"vertexShader"];
  descriptor.fragmentFunction = [library newFunctionWithName:@"fragmentShader"];
  descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
  descriptor.colorAttachments[0].blendingEnabled = YES;
  descriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
  descriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
  descriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
  descriptor.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

  _pipelineState = [_device newRenderPipelineStateWithDescriptor:descriptor error:&error];
  if (!_pipelineState) {
    NSLog(@"ASVideoMetalRenderer: pipeline state failed: %@", error);
    _device = nil;
    _commandQueue = nil;
    return self;
  }

  return self;
}

@end

#pragma mark - ASVideoMetalRenderer

@implementation ASVideoMetalRenderer {
  ASVideoMetalPipeline *_pipeline;
  CAMetalLayer *_metalLayer;
  CADisplayLink *_displayLink;

  AVPlayerItemVideoOutput *_videoOutput;
  AVPlayerItem *_attachedItem;
  CVMetalTextureCacheRef _textureCache;
}

- (instancetype)initWithFrame:(CGRect)frame
{
  ASVideoMetalPipeline *pipeline = [ASVideoMetalPipeline shared];
  if (!pipeline) { return nil; }

  if (!(self = [super initWithFrame:frame])) { return nil; }

  _pipeline = pipeline;
  _videoGravity = AVLayerVideoGravityResizeAspect;

  _metalLayer = [CAMetalLayer layer];
  _metalLayer.device = pipeline.device;
  _metalLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
  _metalLayer.framebufferOnly = NO;
  _metalLayer.opaque = NO;
  [self.layer addSublayer:_metalLayer];

  return self;
}

- (void)didMoveToWindow
{
  [super didMoveToWindow];
  UIScreen *screen = self.window.windowScene.screen;
  if (screen) {
    _metalLayer.contentsScale = screen.scale;
  }
  [self updateMetalLayerSize];
}

- (void)layoutSubviews
{
  [super layoutSubviews];
  [self updateMetalLayerSize];
}

- (void)updateMetalLayerSize
{
  _metalLayer.frame = self.bounds;
  CGFloat scale = _metalLayer.contentsScale;
  if (self.bounds.size.width <= 0 || self.bounds.size.height <= 0 || scale <= 0) {
    return;
  }
  _metalLayer.drawableSize = CGSizeMake(self.bounds.size.width * scale,
                                         self.bounds.size.height * scale);
}

#pragma mark - Lifecycle

- (void)startRendering
{
  if (_displayLink) { return; }
  _displayLink = [CADisplayLink displayLinkWithTarget:self
                                              selector:@selector(displayLinkFired:)];
  if (@available(iOS 15.0, tvOS 15.0, *)) {
    _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(24, 60, 30);
  }
  [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stopRendering
{
  [_displayLink invalidate];
  _displayLink = nil;
}

- (void)attachToPlayerItem:(AVPlayerItem *)playerItem
{
  if (_attachedItem == playerItem) { return; }
  [self detach];
  if (!playerItem) { return; }

  NSDictionary *attrs = @{
    (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
    (id)kCVPixelBufferMetalCompatibilityKey: @YES,
  };
  _videoOutput = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:attrs];
  [playerItem addOutput:_videoOutput];
  _attachedItem = playerItem;

  CVReturn err = CVMetalTextureCacheCreate(kCFAllocatorDefault,
                                            NULL,
                                            _pipeline.device,
                                            NULL,
                                            &_textureCache);
  if (err != kCVReturnSuccess) {
    [self detach];
  }
}

- (void)detach
{
  [self stopRendering];
  if (_attachedItem && _videoOutput) {
    [_attachedItem removeOutput:_videoOutput];
  }
  _videoOutput = nil;
  _attachedItem = nil;
  if (_textureCache) {
    CVMetalTextureCacheFlush(_textureCache, 0);
    CFRelease(_textureCache);
    _textureCache = NULL;
  }
}

- (void)dealloc
{
  [self detach];
}

#pragma mark - Display Link

- (void)displayLinkFired:(CADisplayLink *)link
{
  if (!_videoOutput || !_textureCache) { return; }

  CFTimeInterval hostTime = link.targetTimestamp;
  CMTime itemTime = [_videoOutput itemTimeForHostTime:hostTime];
  if (![_videoOutput hasNewPixelBufferForItemTime:itemTime]) { return; }

  CVPixelBufferRef pixelBuffer = [_videoOutput copyPixelBufferForItemTime:itemTime
                                                       itemTimeForDisplay:NULL];
  if (!pixelBuffer) { return; }

  size_t width  = CVPixelBufferGetWidth(pixelBuffer);
  size_t height = CVPixelBufferGetHeight(pixelBuffer);

  CVMetalTextureRef cvTexture = NULL;
  CVReturn err = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                            _textureCache,
                                                            pixelBuffer,
                                                            NULL,
                                                            MTLPixelFormatBGRA8Unorm,
                                                            width, height, 0,
                                                            &cvTexture);
  if (err == kCVReturnSuccess && cvTexture) {
    id<MTLTexture> texture = CVMetalTextureGetTexture(cvTexture);
    if (texture) {
      [self renderTexture:texture videoSize:CGSizeMake(width, height)];
    }
    CFRelease(cvTexture);
  }
  CVPixelBufferRelease(pixelBuffer);

  // Periodic flush keeps the cache from accumulating stale entries when the
  // pixel-buffer pool churns (e.g. on dimension changes after a seek).
  CVMetalTextureCacheFlush(_textureCache, 0);
}

#pragma mark - Render

- (void)renderTexture:(id<MTLTexture>)texture videoSize:(CGSize)videoSize
{
  CGSize drawableSize = _metalLayer.drawableSize;
  if (drawableSize.width <= 0 || drawableSize.height <= 0) { return; }

  id<CAMetalDrawable> drawable = [_metalLayer nextDrawable];
  if (!drawable) { return; }

  id<MTLCommandBuffer> commandBuffer = [_pipeline.commandQueue commandBuffer];
  if (!commandBuffer) { return; }

  MTLRenderPassDescriptor *passDescriptor = [MTLRenderPassDescriptor new];
  passDescriptor.colorAttachments[0].texture = drawable.texture;
  passDescriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
  passDescriptor.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
  passDescriptor.colorAttachments[0].storeAction = MTLStoreActionStore;

  id<MTLRenderCommandEncoder> encoder =
      [commandBuffer renderCommandEncoderWithDescriptor:passDescriptor];
  if (!encoder) { return; }

  [encoder setRenderPipelineState:_pipeline.pipelineState];
  [encoder setFragmentTexture:texture atIndex:0];

  // Translate videoGravity into a texture-coord scale around (0.5, 0.5).
  // The shader applies: scaled = (texCoord - 0.5) * textureScale + 0.5.
  // textureScale > 1 letterboxes (sampling reaches outside [0,1] near edges,
  //   shader returns transparent → letterbox bars).
  // textureScale < 1 crops (only the central region of the texture is sampled).
  float viewAspect  = (drawableSize.height > 0)
      ? (float)(drawableSize.width / drawableSize.height) : 1.0f;
  float videoAspect = (videoSize.height > 0)
      ? (float)(videoSize.width / videoSize.height) : 1.0f;

  simd_float2 textureScale = simd_make_float2(1.0f, 1.0f);
  if ([_videoGravity isEqualToString:AVLayerVideoGravityResizeAspect]) {
    if (videoAspect > viewAspect) { textureScale.y = videoAspect / viewAspect; }
    else                          { textureScale.x = viewAspect / videoAspect; }
  } else if ([_videoGravity isEqualToString:AVLayerVideoGravityResizeAspectFill]) {
    if (videoAspect > viewAspect) { textureScale.x = viewAspect / videoAspect; }
    else                          { textureScale.y = videoAspect / viewAspect; }
  }
  // AVLayerVideoGravityResize: (1, 1) — stretch to fill.

  ASVideoFragUniforms uniforms;
  uniforms.viewSize = simd_make_float2((float)drawableSize.width,
                                        (float)drawableSize.height);
  uniforms.cornerRadius = (float)(_cornerRadius * _metalLayer.contentsScale);
  uniforms._padding = 0.0f;
  uniforms.textureScale = textureScale;
  [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];

  [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
  [encoder endEncoding];

  [commandBuffer presentDrawable:drawable];
  [commandBuffer commit];
}

@end

#endif
