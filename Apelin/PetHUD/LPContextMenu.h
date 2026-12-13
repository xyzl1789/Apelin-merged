// SPDX-License-Identifier: MIT
// 桌宠独立渲染层；基于固定上游 Luros 的选择性移植。
#pragma once

#import "LPPetHUD.h"
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^LPMenuVoidBlock)(void);
typedef void (^LPMenuSessionBlock)(NSString *sessionID);
typedef void (^LPMenuActionBlock)(NSString *actionID);

@interface LPContextMenu : NSObject
@property (nonatomic, copy, nullable) LPMenuVoidBlock onAccessibilityChanged;
- (NSArray<UIAccessibilityElement *> *)accessibilityElementsForContainer:(id)container;
@property (nonatomic, readonly) BOOL visible;
@property (nonatomic, readonly) unsigned contextID;

@property (nonatomic, copy, nullable) LPMenuSessionBlock onOpenSession;
@property (nonatomic, copy, nullable) LPMenuSessionBlock onPinSession;
@property (nonatomic, copy, nullable) LPMenuSessionBlock onStopSession;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onOpenApp;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onToggleEdge;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onNextAvatar;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onSwitchPassThrough;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onOpenSettings;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onQuitHUD;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onDismiss;
@property (nonatomic, copy, nullable) LPReviewApprovalBlock onReviewApproval;
@property (nonatomic, copy, nullable) LPSubmitApprovalBlock onSubmitApproval;
@property (nonatomic, copy, nullable) LPRunPluginActionBlock onRunPluginAction;
@property (nonatomic, copy, nullable) LPMenuActionBlock onDispatchAction;

- (instancetype)initWithHost:(nullable id)host
                   localizer:(nullable LPResolveLocalizedBlock)localizer;
- (void)showWithSessions:(NSArray<LPHUDMenuSessionItem *> *)sessions
         pendingApproval:(nullable LPHUDPendingApproval *)pendingApproval
           pluginActions:(NSArray<LPHUDPluginAction *> *)pluginActions
     passThroughActionID:(nullable NSString *)passThroughActionID
         pinnedSessionID:(nullable NSString *)pinnedSessionID
                  tucked:(BOOL)tucked
             anchorFrame:(CGRect)petFrame
              canvasSize:(CGSize)canvasSize
                   scale:(CGFloat)scale
                   angle:(CGFloat)angle
                   fixed:(CGSize)fixedSize;
- (BOOL)reloadActionsIfNeeded:(LPHUDResolvedSnapshot *)snapshot passThrough:(nullable LPMenuVoidBlock)passThrough;
- (BOOL)handleTouchAtCanvasPoint:(CGPoint)point down:(BOOL)down up:(BOOL)up;
- (void)hide;
- (void)rebindDisplayContext;
- (void)rebindWithHost:(nullable id)host;
- (void)reregisterWithHost;
- (void)close;
@end

NS_ASSUME_NONNULL_END
