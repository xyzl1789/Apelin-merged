// SPDX-License-Identifier: MIT
// 只运行纯函数：不读写偏好，不创建窗口，不操作屏幕。
#import "LPSettings.h"
#import "LPGeometry.h"
#import <math.h>
#import <stdio.h>
#import <stdlib.h>

static unsigned checks = 0;
static void Require(BOOL value, const char *message) {
    checks++;
    if (!value) { fprintf(stderr, "失败：%s\n", message); exit(1); }
}
static BOOL Near(CGFloat a, CGFloat b) { return fabs(a - b) < 0.000001; }

static void CheckSettings(void) {
    LPSettings base = LPDefaultSettings();
    Require(base.size == 80 && base.fps == 9, "保留原版尺寸与帧率默认值");
    Require(base.idleOpacity == 1 && base.edgeDocking == 1 && base.lockPosition == 0 &&
            base.tapAction == LPTapToggleBubble && base.suppressed == 0, "新版行为默认值");
    LPSettings clean = LPSanitizeSettings((LPSettings){
        .size = NAN, .x = INFINITY, .y = -INFINITY, .fps = NAN, .action = NAN, .edge = NAN,
        .bubbleMode = NAN, .idleOpacity = NAN, .edgeDocking = NAN, .lockPosition = NAN,
        .tapAction = NAN, .suppressed = NAN
    });
    Require(LPChangedFields(base, clean) == 0, "所有非有限数按各自默认值回退");
    LPSettings next = base;
    next.size = 200; next.fps = 1; next.x = -1; next.y = 2;
    next.idleOpacity = 0.01; next.edgeDocking = 0.49; next.lockPosition = 0.5;
    next.tapAction = 40; next.suppressed = 3;
    clean = LPSanitizeSettings(next);
    Require(clean.size == 144 && clean.fps == 4 && clean.x == 0 && clean.y == 1, "尺寸帧率与位置裁剪");
    Require(Near(clean.idleOpacity, 0.3) && clean.edgeDocking == 0 && clean.lockPosition == 1 &&
            clean.tapAction == LPTapToggleDock && clean.suppressed == 1, "行为字段裁剪");
    for (int percent = 30; percent <= 100; percent += 5) {
        next = base; next.idleOpacity = percent / 100.0;
        Require(Near(LPSanitizeSettings(next).idleOpacity, next.idleOpacity), "透明度每5%保存精确");
    }
    next = base; next.idleOpacity = 0.62;
    Require(Near(LPSanitizeSettings(next).idleOpacity, 0.6), "透明度舍入到5%");
    next = base; next.idleOpacity = 0.3; next.edgeDocking = 0; next.lockPosition = 1;
    next.tapAction = LPTapOpenMenu; next.suppressed = 1; next.x = 0.2; next.y = 0.3;
    LPFieldMask flags[] = {LPFieldIdleOpacity, LPFieldEdgeDocking, LPFieldLockPosition,
                          LPFieldTapAction, LPFieldSuppressed, LPFieldHorizontal, LPFieldVertical};
    for (unsigned i = 0; i < sizeof(flags) / sizeof(flags[0]); i++) {
        LPSettings merged = LPMergeFields(base, next, flags[i]);
        Require(LPChangedFields(base, merged) == flags[i], "单字段合并不能写回其他旧快照");
    }
    clean = LPMergeFields(base, next, LPFieldPosition);
    Require(clean.x == 0.2 && clean.y == 0.3 && clean.tapAction == base.tapAction &&
            clean.suppressed == 0, "拖动仅保存位置，不覆盖动作或临时隐藏");
    LPFieldMask behaviors = LPFieldTapAction | LPFieldIdleOpacity | LPFieldLockPosition | LPFieldEdgeDocking;
    Require((LPFieldAll & behaviors) == behaviors, "全字段掩码包含新版偏好");
}

static void CheckGeometry(void) {
    CGSize fixed = CGSizeMake(393, 852);
    CGRect full = CGRectMake(0, 0, 1, 1);
    CGRect leftVisible = CGRectMake(0, 0.2, 0.25, 0.25);
    CGRect rightVisible = CGRectMake(0.75, 0.2, 0.25, 0.25);
    UIInterfaceOrientation orientations[] = {UIInterfaceOrientationPortrait,
        UIInterfaceOrientationLandscapeLeft, UIInterfaceOrientationLandscapeRight,
        UIInterfaceOrientationPortraitUpsideDown};
    for (unsigned i = 0; i < 4; i++) {
        for (int edge = 0; edge < 3; edge++) {
            for (int size = 32; size <= 144; size += 2) {
                LPSettings settings = LPDefaultSettings(); settings.edge = edge; settings.size = size;
                CGRect visible = edge == 1 ? leftVisible : rightVisible;
                LPGeometry g = LPPetGeometryForScreen(settings, orientations[i], visible, fixed, 3);
                Require(Near(g.pet.size.width, size) && Near(g.pet.size.height, size), "触摸收缩不改变精灵画布尺寸");
                Require(CGRectContainsRect(g.pet, g.hit), "触摸区始终位于精灵画布内");
                if (!edge) Require(CGRectEqualToRect(g.pet, g.hit), "未贴边时保留完整拖动范围");
                else {
                    Require(g.hit.size.width >= 22 && g.hit.size.height >= 26, "贴边仍保留最小可点击范围");
                    Require(g.hit.size.width < g.pet.size.width, "贴边透明区域不占据完整方形热区");
                    Require(edge == 1 ? Near(CGRectGetMinX(g.hit), 0) : Near(CGRectGetMaxX(g.hit), g.canvas.width), "左右热区分别贴靠屏幕边缘");
                }
                CGPoint center = CGPointMake(g.canvas.width / 2, g.canvas.height / 2);
                CGPoint transformed = CGPointApplyAffineTransform(center, g.toFixed);
                Require(Near(transformed.x, fixed.width / 2) && Near(transformed.y, fixed.height / 2), "所有旋转都围绕固定屏幕中心");
                CGPoint original = CGPointMake(CGRectGetMidX(g.hit), CGRectGetMidY(g.hit));
                CGPoint result = CGPointApplyAffineTransform(CGPointApplyAffineTransform(original, g.toFixed), CGAffineTransformInvert(g.toFixed));
                Require(Near(result.x, original.x) && Near(result.y, original.y), "命中坐标正反变换一致");
            }
        }
    }
    LPSettings settings = LPDefaultSettings(); settings.edge = 1;
    LPGeometry invalid = LPPetGeometryForScreen(settings, UIInterfaceOrientationPortrait, CGRectMake(NAN, 0, 1, 1), fixed, 3);
    LPGeometry fallback = LPPetGeometryForScreen(settings, UIInterfaceOrientationPortrait, full, fixed, 3);
    Require(CGRectEqualToRect(invalid.hit, fallback.hit), "无效透明区域回退完整热区");
    LPGeometry zero = LPPetGeometryForScreen(settings, UIInterfaceOrientationPortrait, full, CGSizeZero, 3);
    Require(CGRectIsEmpty(zero.pet) && CGRectIsEmpty(zero.hit), "无效画布不能生成虚假热区");
    CGRect badge = LPPetBadgeFrame(CGRectMake(0, 20, 24, 30), LPEdgeLeft);
    Require(Near(badge.origin.x, -2) && Near(badge.origin.y, 18), "左贴边角标跟随可见区域");
}

int main(void) {
    @autoreleasepool {
        CheckSettings(); CheckGeometry();
        printf("桌宠设置与生产几何纯函数回归通过：%u项断言；未读写偏好或操作界面。\n", checks);
    }
    return 0;
}
