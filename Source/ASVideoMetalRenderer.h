//
//  ASVideoMetalRenderer.h
//  Texture
//

#import <AsyncDisplayKit/ASAvailability.h>

#if AS_USE_VIDEO

#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Metal-backed view that renders frames pulled from an AVPlayerItemVideoOutput
/// via a main-thread CADisplayLink. Mirrors the architecture of Demi's
/// MetalVideoRenderer.swift, ported to ObjC++.
///
/// Lifecycle ownership:
///   - The renderer creates and owns the AVPlayerItemVideoOutput
///   - Caller calls -attachToPlayerItem: when the player item is ready
///   - Caller drives -startRendering / -stopRendering from visible-state hooks
///   - Caller calls -detach during preload-exit / dealloc
@interface ASVideoMetalRenderer : UIView

/// Attaches an AVPlayerItemVideoOutput to the given player item.
/// Idempotent w.r.t. the same item; will detach previous item if different.
- (void)attachToPlayerItem:(AVPlayerItem *)playerItem;

/// Removes the video output from the current player item, releases the
/// CVMetalTextureCache, stops the display link.
- (void)detach;

/// Starts the CADisplayLink. Called from didEnterVisibleState.
- (void)startRendering;

/// Stops the CADisplayLink. Called from didExitVisibleState.
- (void)stopRendering;

/// Corner radius applied via the fragment shader's SDF (matches MetalVideoRenderer).
@property (nonatomic) CGFloat cornerRadius;

/// One of AVLayerVideoGravityResizeAspect (default), AVLayerVideoGravityResizeAspectFill,
/// AVLayerVideoGravityResize. Translated into shader texture-coordinate scaling. Setting
/// this is main-thread only.
@property (nonatomic, copy) NSString *videoGravity;

@end

NS_ASSUME_NONNULL_END

#endif
