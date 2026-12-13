// SPDX-License-Identifier: MIT
// 桌宠独立渲染层；基于固定上游 Luros 的选择性移植。
#pragma once

#import "LPPetHUD.h"
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class LPContextMenu;
@interface LPPetWindow : NSObject
@property (nonatomic, copy, nullable) void (^tap)(void);
@property (nonatomic, copy, nullable) void (^openMenu)(void);
- (void)syncAccessibilityMenu:(LPContextMenu *)menu;
- (void)setStatusText:(NSString *)text;
- (void)setPrivacyHidden:(BOOL)hidden;
@property (nonatomic, readonly) unsigned contextID;
@property (nonatomic, readonly) CALayer *petLayer;
@property (nonatomic, readonly) NSUInteger tapCount;
@property (nonatomic, copy, nullable) void (^move)(CGPoint fixedCenter, UIGestureRecognizerState phase);

+ (BOOL)prepareApplication;
+ (NSString *)diagnostic;
- (instancetype)initWithFrame:(CGRect)fixedFrame;
- (BOOL)placeInFrame:(CGRect)fixedFrame rotation:(CGFloat)rotation edge:(LPEdge)edge;
- (BOOL)placeInFrame:(CGRect)fixedFrame canvasSize:(CGSize)canvasSize spriteFrame:(CGRect)spriteFrame edge:(LPEdge)edge rotation:(CGFloat)rotation;
- (void)setSuppressed:(BOOL)suppressed opacity:(CGFloat)opacity;
- (void)setBadgeText:(nullable NSString *)text urgent:(BOOL)urgent;
- (void)celebrate;
- (void)cancelDrag;
- (void)rebindDisplayContext;
- (void)close;
@end

NS_ASSUME_NONNULL_END
