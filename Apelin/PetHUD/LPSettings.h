// SPDX-License-Identifier: MIT
#pragma once
#import "LPPetHUD.h"

NS_ASSUME_NONNULL_BEGIN
// 仅本进程中的设置合并，不是可被外部进程调用的命令协议。
typedef NS_ENUM(uint32_t, LPOperation) {
    LPOpQuery = 1, LPOpApply, LPOpStop, LPOpReloadAppearance
};
LPFieldMask LPChangedFields(LPSettings oldSettings, LPSettings updatedSettings);
LPSettings LPMergeFields(LPSettings base, LPSettings updated, LPFieldMask fields);
BOOL LPSaveFields(LPSettings settings, LPFieldMask fields);
BOOL LPLoadEnabled(void);
BOOL LPLoadInteractive(void);
NSInteger LPLoadLifecycle(void);
BOOL LPSaveLifecycle(NSInteger lifecycle);
BOOL LPSaveEnabled(BOOL enabled);
BOOL LPSaveInteractive(BOOL interactive);
BOOL LPLoadShowInApp(void);
BOOL LPSaveShowInApp(BOOL showInApp);
// 只使已运行 HUD 重新读取外观，不改任何偏好或申请主应用保活。
void LPNotifyPetAppearanceChanged(void);
void LPOpenDeepLink(NSString *urlString);
NS_ASSUME_NONNULL_END
