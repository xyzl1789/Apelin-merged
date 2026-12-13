// SPDX-License-Identifier: MIT
// 与渲染器共用的纯几何计算；不读取屏幕、不创建窗口或触发手势。
#pragma once
#import "LPPetHUD.h"
#import <UIKit/UIKit.h>
#import <math.h>

typedef struct {
    CGSize fixed, canvas;
    CGRect pet, hit;
    CGFloat angle, scale;
    CGAffineTransform toFixed;
} LPGeometry;

static inline LPGeometry LPPetGeometryForScreen(LPSettings s, UIInterfaceOrientation orientation,
                                               CGRect visibleNormalized, CGSize fixed, CGFloat scale) {
    LPGeometry g = {.fixed = fixed, .scale = scale};
    if (g.fixed.width <= 0 || g.fixed.height <= 0 || g.scale <= 0) return g;
    g.canvas = UIInterfaceOrientationIsLandscape(orientation) ? CGSizeMake(g.fixed.height, g.fixed.width) : g.fixed;
    switch (orientation) {
        case UIInterfaceOrientationLandscapeLeft: g.angle = -M_PI_2; break;
        case UIInterfaceOrientationLandscapeRight: g.angle = M_PI_2; break;
        case UIInterfaceOrientationPortraitUpsideDown: g.angle = M_PI; break;
        default: break;
    }
    const CGFloat edgeInset = 4.0;
    CGFloat side = MIN(s.size, MIN(g.canvas.width, g.canvas.height) - 2 * edgeInset);
    if (side <= 0) return g;
    CGFloat x = edgeInset + s.x * (g.canvas.width - side - 2 * edgeInset);
    if (s.edge > 0.5) x = (s.edge < 1.5) ? 0 : MAX(0, g.canvas.width - side);
    CGFloat y = edgeInset + s.y * (g.canvas.height - side - 2 * edgeInset);
    g.pet = CGRectMake(round(x * g.scale) / g.scale, round(y * g.scale) / g.scale, side, side);
    g.hit = g.pet;
    if (s.edge > 0.5) {
        if (CGRectIsEmpty(visibleNormalized) || !isfinite(visibleNormalized.origin.x) ||
            !isfinite(visibleNormalized.origin.y) || !isfinite(visibleNormalized.size.width) ||
            !isfinite(visibleNormalized.size.height)) visibleNormalized = CGRectMake(0, 0, 1, 1);
        CGRect vis = CGRectMake(g.pet.origin.x + visibleNormalized.origin.x * side,
                                g.pet.origin.y + visibleNormalized.origin.y * side,
                                visibleNormalized.size.width * side, visibleNormalized.size.height * side);
        CGFloat minW = MIN(side, 22.0), minH = MIN(side, 26.0);
        CGFloat hitLeft, hitRight;
        if (s.edge < 1.5) {
            hitLeft = CGRectGetMinX(g.pet);
            hitRight = MAX(CGRectGetMaxX(vis) + 4.0, hitLeft + minW);
        } else {
            hitRight = CGRectGetMaxX(g.pet);
            hitLeft = MIN(CGRectGetMinX(vis) - 4.0, hitRight - minW);
        }
        CGFloat hitTop = CGRectGetMinY(vis) - 4.0, hitBottom = CGRectGetMaxY(vis) + 4.0;
        if (hitBottom - hitTop < minH) {
            CGFloat extra = (minH - (hitBottom - hitTop)) * 0.5;
            hitTop -= extra; hitBottom += extra;
        }
        hitLeft = MAX(CGRectGetMinX(g.pet), MIN(hitLeft, CGRectGetMaxX(g.pet) - minW));
        hitRight = MIN(CGRectGetMaxX(g.pet), MAX(hitRight, hitLeft + minW));
        hitTop = MAX(CGRectGetMinY(g.pet), MIN(hitTop, CGRectGetMaxY(g.pet) - minH));
        hitBottom = MIN(CGRectGetMaxY(g.pet), MAX(hitBottom, hitTop + minH));
        hitLeft = MAX(CGRectGetMinX(g.pet), floor(hitLeft * g.scale) / g.scale);
        hitRight = MIN(CGRectGetMaxX(g.pet), ceil(hitRight * g.scale) / g.scale);
        hitTop = MAX(CGRectGetMinY(g.pet), floor(hitTop * g.scale) / g.scale);
        hitBottom = MIN(CGRectGetMaxY(g.pet), ceil(hitBottom * g.scale) / g.scale);
        if (hitRight > hitLeft && hitBottom > hitTop) g.hit = CGRectMake(hitLeft, hitTop, hitRight - hitLeft, hitBottom - hitTop);
    }
    CGAffineTransform t = CGAffineTransformMakeTranslation(g.fixed.width / 2, g.fixed.height / 2);
    t = CGAffineTransformRotate(t, g.angle);
    g.toFixed = CGAffineTransformTranslate(t, -g.canvas.width / 2, -g.canvas.height / 2);
    return g;
}
