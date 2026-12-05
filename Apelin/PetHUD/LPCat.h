// SPDX-License-Identifier: MIT
// 桌宠独立渲染层；基于固定上游 Luros 的选择性移植。
#pragma once

#import "LPPetHUD.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSArray *LPCatFramesForMood(LPMood mood);
FOUNDATION_EXPORT NSArray *LPCatPeekFrames(LPMood mood, BOOL leftSide);
FOUNDATION_EXPORT NSUInteger LPFrameCountForMood(LPMood mood);
FOUNDATION_EXPORT const char *LPAgentStateKey(LPMood mood);

NS_ASSUME_NONNULL_END
