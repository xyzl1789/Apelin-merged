// SPDX-License-Identifier: MIT
#pragma once
#import "LPPetHUD.h"

// 所有角色共用的像素道具。单独挂层，不改角色包、帧缓存或命中区域。
static inline NSString *LPWorkPropName(LPHUDResolvedSnapshot *state) {
    if (!state.focusSessionID.length || state.suppressed) return nil;
    switch (state.mood) {
        case LPMoodThinking: return state.workProp ?: @"idea";
        case LPMoodTyping: return @"keyboard";
        case LPMoodToolUse: return state.workProp ?: @"wrench";
        case LPMoodWaitingTool: return @"stack";
        case LPMoodNeedsInput: return @"bell";
        case LPMoodRetrying: return @"signal";
        case LPMoodHappy: return @"star";
        case LPMoodSad: return @"drop";
        default: return nil;
    }
}

// 固定 11 × 11 的透明网格。只在道具变化时解码，使用最近邻放大。
static inline CGImageRef LPCreateWorkProp(NSString *name) CF_RETURNS_RETAINED {
    static const struct { __unsafe_unretained NSString *name; const char *rows[11]; } art[] = {
        {@"book", {"", ".####.####", "#wwww#wwww#", "#wbbw#wbbw#", "#wwww#wwww#", "#wbbw#wbbw#", "#wwww#wwww#", "#bbbb#bbbb#", "#####b#####", ".....#"}},
        {@"pencil", {".......##", "......#rr#", ".....#wrrr#", "....#yyww#", "...#yyyy#", "..#yyyy#", ".#yyyy#", ".#wyy#", "#www#", "### v######", "##"}},
        {@"lens", {"..####", ".#wwbb#", "#wwbbbb#", "#wbbbbb#", "#bbbbbb#", "#bbbbw b#", ".#bbbb##", "..#####y#", ".......#yy#", "........#y#", ".........#"}},
        {@"hammer", {"....####", "...#wwbb#", "..####wbb#", ".....##wbb#", "....#yy#bb#", "...#yy#.##", "..#yy#", ".#yy#", "#rr#", "#r#", ".#"}},
        {@"terminal", {"", ".#########", "#rgyvvvvvv#", "###########", "#vgvvvvvvv#", "#vvgvvvvvv#", "#vgvvvvvvv#", "#vvvvggggv#", "#vvvvvvvvv#", ".#########"}},
        {@"parcel", {"..#######", ".#yywwyyy#", "#yywwyyyyy#", "###########", "#yyywwwyyy#", "#yyywwwyyy#", "#yyy###yyy#", "#yyyyyyyyy#", "#rryyyyyrr#", ".#########"}},
        {@"branch", {".###...###", "#wgg#.#wbb#", "#ggg#.#bbb#", ".###...###", "..#...##", "..####", "..#", ".###", "#wgg#", "#ggg#", ".###"}},
        {@"globe", {"...#####", "..#wwgbb#", ".#ggggbbb#", "#gbggbbbbg#", "#bbbbbgggg#", "#bbbbggggb#", "#bggbbggbb#", "#bgggbbbbb#", ".#bggbbbb#", "..#gbbbb#", "...#####"}},
        {@"wrench", {"......##..#", "....#w#.#b#", ".....#b##b#", ".....#bbbb#", "....#bb###", "...#bb#", "..#bb#", ".#bb#", "#wb#", "#b#", ".#"}},
        {@"idea", {"....###", "..##www##", ".#wyyyyyy#", ".#wyyyyyy#", ".#yywywyy#", "..#yywyy#", "...#ywy#", "...#####", "...#bbb#", "...#####", "....###"}},
        {@"keyboard", {"....###", "...#", "....#", ".#########", "#bbbbbbbbb#", "#wvwvwvwvw#", "#bbbbbbbbb#", "#wvwvwvwvw#", "#bbwwwwwbb#", ".#########"}},
        {@"compress", {".....#", "...#y#y#", "....#y#", ".....#", "###########", "#bwwbwwbww#", "###########", ".....#", "....#y#", "...#y#y#", ".....#"}},
        {@"stack", {"...#######", "..#ggggggg#", ".#######gg#", "#wwwwwww#g#", "#wbbbbb w#g#", "#wwwwwww#g#", "#wbbbbb w##", "#wwwwwww#", "#bbbbbbb#", ".#######"}},
        {@"bell", {"....###", "....#y#", "..##yyy##", "..#wyyyy#", "..#wyyyy#", "..#yyyyy#", ".#yyyyyyy#", "#rrrrrrrrr#", ".#########", "....#y#", ".....#"}},
        {@"signal", {"", "...#####", ".##bbbbb##", "#bb#####bb#", ".##.....##", "...#####", "..#bgggb#", "...#####", ".....#", "....#g#", ".....#"}},
        {@"star", {".....#", "....#y#", "....#y#", ".###yyy###", "#ywwyyyyyy#", ".#yyyyyyy#", "..#yyyyy#", "..#yyyyy#", ".#yyy#yyy#", ".#y##.##y#", "..#.....#"}},
        {@"drop", {".....#", "....#b#", "....#b#", "...#bbb#", "..#wbbbb#", ".#wwbbbbb#", ".#wbbbbbb#", ".#bbbbbbb#", "..#bbbbb#", "...#####"}},
    };
    const char *const *rows = NULL;
    for (size_t i = 0; i < sizeof(art) / sizeof(art[0]); i++) {
        if ([name isEqual:art[i].name]) { rows = art[i].rows; break; }
    }
    if (!rows) return NULL;
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, 11, 11, 8, 0, rgb, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(rgb);
    if (!ctx) return NULL;
    CGContextClearRect(ctx, CGRectMake(0, 0, 11, 11));
    for (int y = 0; y < 11 && rows[y]; ++y) {
        for (int x = 0; x < 11 && rows[y][x]; ++x) {
            uint32_t c;
            switch (rows[y][x]) {
                case '#': c = 0x342E49; break;
                case 'v': c = 0x51436B; break;
                case 'w': c = 0xFFFAEC; break;
                case 'b': c = 0x78C9F0; break;
                case 'g': c = 0x82DEAD; break;
                case 'r': c = 0xF4838E; break;
                case 'y': c = 0xFFD572; break;
                default: continue;
            }
            CGContextSetRGBFillColor(ctx, (c >> 16) / 255., ((c >> 8) & 255) / 255., (c & 255) / 255., 1);
            CGContextFillRect(ctx, CGRectMake(x, 10 - y, 1, 1));
        }
    }
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return image;
}

static inline CAKeyframeAnimation *LPPropMotion(NSString *name) {
    NSString *path = @"transform.translation.y";
    NSArray *values = @[@0, @-2, @0, @0];
    if ([name isEqual:@"hammer"] || [name isEqual:@"wrench"] || [name isEqual:@"bell"]) {
        path = @"transform.rotation.z"; values = @[@0, @(-0.5), @0.24, @(-0.14), @0, @0];
    } else if ([name isEqual:@"pencil"] || [name isEqual:@"lens"]) {
        path = @"transform.translation.x"; values = @[@0, @-2, @2, @-1, @0, @0];
    } else if ([name isEqual:@"compress"] || [name isEqual:@"stack"]) {
        path = @"transform.scale.y"; values = @[@1, @0.55, @0.55, @1.04, @1];
    } else if ([name isEqual:@"book"]) {
        path = @"transform.scale.x"; values = @[@1, @1, @0.56, @1, @1];
    } else if ([name isEqual:@"keyboard"] || [name isEqual:@"terminal"]) {
        values = @[@0, @1.5, @0, @1.5, @0, @0, @0];
    } else if ([name isEqual:@"drop"]) {
        values = @[@0, @2, @2, @0];
    } else if ([name isEqual:@"star"] || [name isEqual:@"signal"]) {
        path = @"transform.scale"; values = @[@1, @0.84, @1.1, @1, @1];
    }
    CAKeyframeAnimation *motion = [CAKeyframeAnimation animationWithKeyPath:path];
    motion.values = values;
    motion.duration = [name isEqual:@"hammer"] ? 0.88 : 1.42;
    motion.repeatCount = [name isEqual:@"bell"] ? 2 : HUGE_VALF;
    return motion;
}
