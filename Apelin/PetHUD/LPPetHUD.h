// SPDX-License-Identifier: MIT
// 桌宠独立渲染层；基于固定上游 Luros 的选择性移植。
#pragma once

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <stdbool.h>
#import <stdint.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, LPMood) {
    LPMoodIdle = 0,
    LPMoodThinking,
    LPMoodTyping,
    LPMoodHappy,
    LPMoodSad,
    LPMoodSleeping,
    LPMoodToolUse,
    LPMoodWaitingTool,
    LPMoodNeedsInput,
    LPMoodRetrying,
    LPMoodCount
};

typedef NS_ENUM(NSInteger, LPBuiltinAvatar) {
    LPBuiltinCat = 0,
    LPBuiltinGirl,
    LPBuiltinPony,
    LPBuiltinWhale,
    LPBuiltinCount
};

typedef NS_ENUM(NSInteger, LPEdge) {
    LPEdgeFree = 0,
    LPEdgeLeft,
    LPEdgeRight
};

// 贴左时与贴右镜像对齐；角标不能停留在精灵透明画布的另一端。
NS_INLINE CGRect LPPetBadgeFrame(CGRect petFrame, LPEdge edge) {
    const CGFloat side = 18.0;
    CGFloat x = edge == LPEdgeLeft ? CGRectGetMinX(petFrame) - 2.0
                                  : CGRectGetMaxX(petFrame) - side + 2.0;
    return CGRectMake(x, CGRectGetMinY(petFrame) - 2.0, side, side);
}

typedef NS_ENUM(NSInteger, LPBubbleMode) {
    LPBubbleSmartTap = 0,
    LPBubbleManualOnly = 1,
    LPBubbleTapAutoHide = 2,
    LPBubbleAlwaysWorking = 3
};

typedef NS_ENUM(NSInteger, LPTapAction) {
    LPTapToggleBubble = 0,
    LPTapOpenMenu = 1,
    LPTapOpenLuros = 2,
    LPTapToggleDock = 3
};

typedef struct {
    double size;
    double x;
    double y;
    double fps;
    double action;
    double edge;
    double bubbleMode;
    double idleOpacity;
    double edgeDocking;
    double lockPosition;
    double tapAction;
    double suppressed;
} LPSettings;

typedef struct {
    uint32_t contextID;
    int32_t pid;
    LPSettings settings;
    double left, top, width, height;
    double canvasWidth, canvasHeight;
    uint32_t frames;
    uint32_t interactive;
    uint32_t taps;
    uint32_t drags;
    uint32_t dragging;
    uint32_t agentState;
} LPReport;
@interface LPHUDMenuSessionItem : NSObject
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy, nullable) NSString *project;
@property (nonatomic, copy) NSString *statusLabel;
@property (nonatomic) BOOL waitingApproval;
@property (nonatomic) BOOL isWorking;
@property (nonatomic) BOOL isFailed;
@property (nonatomic, copy, nullable) NSString *stopActionID;
@end
@interface LPHUDQuestionOption : NSObject
@property (nonatomic, copy) NSString *label;
@property (nonatomic, copy, nullable) NSString *detail;
@end
@interface LPHUDPendingApproval : NSObject
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) NSString *approvalID;
@property (nonatomic, copy) NSString *sessionTitle;
@property (nonatomic, copy) NSString *tool;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic) BOOL allowsSessionScope;
@property (nonatomic) BOOL requiresRoot;
// 缺少本轮认证票据时只回跳；直接回复必须携带完整当前卡片的一次性 actionID。
@property (nonatomic) BOOL reviewOnly;
@property (nonatomic, copy, nullable) NSString *approvalActionID;
@property (nonatomic, copy, nullable) NSString *questionText;
@property (nonatomic, copy) NSArray<LPHUDQuestionOption *> *questionOptions;
@property (nonatomic) BOOL questionMultiple;
@end
@interface LPHUDPluginAction : NSObject
@property (nonatomic, copy) NSString *pluginID;
@property (nonatomic, copy) NSString *actionID;
@property (nonatomic, copy) NSString *title;
@end
@interface LPHUDResolvedSnapshot : NSObject
@property (nonatomic) BOOL suppressed;
@property (nonatomic) LPMood mood;
@property (nonatomic, copy) NSString *headline;
@property (nonatomic, copy) NSString *marqueeText;
@property (nonatomic, copy, nullable) NSString *badgeText;
@property (nonatomic) BOOL badgeUrgent;
@property (nonatomic) BOOL celebrationFlash;
@property (nonatomic) double focusCompletedAt;
@property (nonatomic, copy, nullable) NSString *focusSessionID;
@property (nonatomic, copy, nullable) NSString *workProp;
@property (nonatomic, copy) NSArray<LPHUDMenuSessionItem *> *activeSessions;
@property (nonatomic, strong, nullable) LPHUDPendingApproval *pendingApproval;
@property (nonatomic, copy) NSArray<LPHUDPluginAction *> *pluginActions;
@property (nonatomic, copy, nullable) NSString *passThroughActionID;
@property (nonatomic, copy, nullable) NSString *pluginBubbleID;
@property (nonatomic, copy, nullable) NSString *pluginBubbleText;
@property (nonatomic) double pluginBubbleExpiresAt;
@property (nonatomic) double pluginBubbleLeaseExpiresAt;
@property (nonatomic) double pluginBubbleDuration;
@property (nonatomic, copy, nullable) NSString *actionFeedback;
@end
typedef NSString * _Nonnull (^LPResolveDataRootBlock)(void);
typedef LPHUDResolvedSnapshot * _Nonnull (^LPResolveSnapshotBlock)(NSString * _Nullable pinnedSessionID,
                                                                   NSString * _Nullable currentFocusID);
typedef void (^LPOpenSessionBlock)(NSString *sessionID);
typedef void (^LPStopSessionBlock)(NSString *sessionID);
typedef NSArray<NSString *> * _Nonnull (^LPListAvatarIDsBlock)(void);
typedef NSString * _Nonnull (^LPResolveLocalizedBlock)(NSString *key);
typedef void (^LPSubmitApprovalBlock)(NSString *actionID, uint32_t decision, uint32_t optionMask);
typedef void (^LPReviewApprovalBlock)(NSString *sessionID, NSString *approvalID);
typedef void (^LPRunPluginActionBlock)(NSString *pluginID, NSString *actionID);

FOUNDATION_EXPORT void LPPetHUDRegisterCallbacks(
    LPResolveDataRootBlock dataRootBlock,
    LPResolveSnapshotBlock snapshotBlock,
    LPStopSessionBlock stopSessionBlock,
    LPListAvatarIDsBlock listAvatarsBlock,
    LPResolveLocalizedBlock localizedBlock
);
FOUNDATION_EXPORT void LPPetHUDRegisterOpenSessionCallback(LPOpenSessionBlock openSessionBlock);
FOUNDATION_EXPORT void LPPetHUDRegisterReviewApprovalCallback(LPReviewApprovalBlock reviewApprovalBlock);
// 直接决定仍由后台票据和原会话 gate 复核；此回调不持有通用服务权限。
FOUNDATION_EXPORT void LPPetHUDRegisterApprovalCallback(LPSubmitApprovalBlock submitApprovalBlock);
FOUNDATION_EXPORT void LPPetHUDRegisterPluginActionCallback(LPRunPluginActionBlock runPluginActionBlock);
typedef void (^LPDispatchHUDActionBlock)(NSString *actionID);
FOUNDATION_EXPORT void LPPetHUDRegisterActionCallback(LPDispatchHUDActionBlock actionBlock);
typedef BOOL (^LPShouldKeepHUDRunningBlock)(void);
typedef void (^LPHUDWindowReadyBlock)(BOOL ready);
FOUNDATION_EXPORT void LPPetHUDRegisterLifecycleCallbacks(LPHUDWindowReadyBlock windowReady,
                                                         LPShouldKeepHUDRunningBlock shouldKeepRunning);
FOUNDATION_EXPORT int LPPetHUDRun(BOOL interactive);
FOUNDATION_EXPORT LPSettings LPDefaultSettings(void);
FOUNDATION_EXPORT LPSettings LPSanitizeSettings(LPSettings settings);
FOUNDATION_EXPORT LPSettings LPLoadSettings(void);
FOUNDATION_EXPORT BOOL LPSaveSettings(LPSettings settings);
FOUNDATION_EXPORT NSString *LPLoadAvatarID(void);
FOUNDATION_EXPORT BOOL LPSaveAvatarID(NSString *avatarID);
FOUNDATION_EXPORT CALayer *LPNewPreviewLayer(void);
FOUNDATION_EXPORT void LPAnimateLayerWithAvatar(CALayer *layer,
                                                NSString * _Nullable avatarID,
                                                LPMood mood,
                                                double fps,
                                                BOOL reduceMotion,
                                                LPEdge edge,
                                                NSString * _Nullable petsRootPath);
FOUNDATION_EXPORT void LPClearExternalAvatarCache(void);
// 只读普通角色目录，不创建目录或写偏好；快捷切换每次读取并复核实际可用包。
FOUNDATION_EXPORT NSArray<NSString *> *LPPetHUDAvailableAvatarIDs(NSString *dataRoot);

typedef NS_OPTIONS(uint32_t, LPFieldMask) {
    LPFieldSize       = 1 << 0,
    LPFieldHorizontal = 1 << 1,
    LPFieldVertical   = 1 << 2,
    LPFieldRate       = 1 << 3,
    LPFieldAction     = 1 << 4,
    LPFieldEdge       = 1 << 5,
    LPFieldBubbleMode   = 1 << 6,
    LPFieldIdleOpacity  = 1 << 7,
    LPFieldEdgeDocking  = 1 << 8,
    LPFieldLockPosition = 1 << 9,
    LPFieldTapAction    = 1 << 10,
    LPFieldSuppressed   = 1 << 11,
    LPFieldPosition   = LPFieldHorizontal | LPFieldVertical,
    LPFieldAll        = LPFieldSize | LPFieldPosition | LPFieldRate | LPFieldAction | LPFieldEdge | LPFieldBubbleMode
                       | LPFieldIdleOpacity | LPFieldEdgeDocking | LPFieldLockPosition | LPFieldTapAction | LPFieldSuppressed
};

NS_ASSUME_NONNULL_END
