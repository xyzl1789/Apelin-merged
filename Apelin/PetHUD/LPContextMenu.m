// SPDX-License-Identifier: MIT
// 桌宠独立渲染层；基于固定上游 Luros 的选择性移植。
#import "LPContextMenu.h"
#import "LPFont.h"
#include "../../Shared/PetControl/PetControl.h"
#import <dlfcn.h>
#import <math.h>

@protocol LPMenuContext <NSObject>
+ (instancetype)remoteContextWithOptions:(NSDictionary *)options;
@property (nonatomic, strong) CALayer *layer;
@property (nonatomic, readonly) unsigned contextId;
@property (nonatomic) float level;
- (void)invalidate;
- (void)orderAbove:(unsigned)contextId;
@end

@protocol LPMenuHost <NSObject>
- (void)registerWindowWithContextID:(unsigned)contextId atLevel:(double)level;
- (void)unregisterWindowWithContextID:(unsigned)contextId;
@end

@interface LPMenuAccessibilityElement : UIAccessibilityElement
@property (nonatomic, copy) BOOL (^activate)(void);
@end
@implementation LPMenuAccessibilityElement
- (BOOL)accessibilityActivate { return self.activate ? self.activate() : NO; }
@end

@interface LPMenuHitTarget : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) UIAccessibilityTraits traits;
@property (nonatomic) CGRect rect;
@property (nonatomic, copy) dispatch_block_t action;
@end
@implementation LPMenuHitTarget
@end

static NSDictionary<NSString *, id<CAAction>> *LPNoImplicitActions(void) {
    static NSDictionary<NSString *, id<CAAction>> *actions = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id null = (id)NSNull.null;
        actions = @{
            @"position": null,
            @"bounds": null,
            @"frame": null,
            @"hidden": null,
            @"opacity": null,
            @"sublayers": null,
            @"contents": null,
            @"backgroundColor": null,
            @"borderColor": null,
            @"transform": null,
            @"affineTransform": null,
        };
    });
    return actions;
}

@implementation LPContextMenu {
    id<LPMenuHost> _host;
    LPResolveLocalizedBlock _localizer;
    id<LPMenuContext> _context;
    CALayer *_root;
    CALayer *_plane;
    CALayer *_shadow;
    CALayer *_card;
    CGRect _cardFrame;
    NSMutableArray<LPMenuHitTarget *> *_targets;
    NSMutableDictionary<NSString *, NSString *> *_targetLabels;
    NSMutableDictionary<NSString *, NSNumber *> *_targetTraits;
    NSUInteger _renderEpoch;
    BOOL _trackingInside;
    unsigned _registeredID;
    NSArray<LPHUDMenuSessionItem *> *_lastSessions;
    LPHUDPendingApproval *_currentApproval;
    NSArray<LPHUDPluginAction *> *_lastPluginActions;
    NSString *_lastPassThroughActionID;
    NSString *_lastPinnedID;
    BOOL _lastTucked;
    CGRect _lastAnchor;
    CGSize _lastCanvas;
    CGFloat _lastScale;
    CGFloat _lastAngle;
    CGSize _lastFixed;
    NSMutableSet<NSString *> *_selectedLabels;
}

- (instancetype)initWithHost:(id)host localizer:(LPResolveLocalizedBlock)localizer {
    if (!(self = [super init])) return nil;
    _host = host;
    _localizer = [localizer copy];
    _targets = [NSMutableArray array];
    _targetLabels = [NSMutableDictionary new];
    _targetTraits = [NSMutableDictionary new];
    _selectedLabels = [NSMutableSet set];
    [self setupCanvas];
    return self;
}

- (NSString *)tr:(NSString *)key {
    if (_localizer) {
        NSString *v = _localizer(key);
        if (v.length) return v;
    }
    return key;
}

- (unsigned)contextID {
    return _context ? [_context contextId] : 0;
}

- (void)setupCanvas {
    Class<LPMenuContext> cls = (Class)NSClassFromString(@"CAContext");
    CFStringRef const *ignore = dlsym(RTLD_DEFAULT, "kCAContextIgnoresHitTest");
    CFStringRef const *display = dlsym(RTLD_DEFAULT, "kCAContextDisplayable");
    if (!ignore || !display || ![cls respondsToSelector:@selector(remoteContextWithOptions:)]) return;
    BOOL directDisplay = (_host == nil);
    _context = [cls remoteContextWithOptions:@{
        (__bridge NSString *)*ignore: @NO,
        (__bridge NSString *)*display: @(directDisplay)
    }];
    if (!_context) return;
    if (directDisplay) {
        if ([_context respondsToSelector:@selector(setLevel:)]) {
            _context.level = (float)(UIWindowLevelStatusBar + 500.0);
        }
        if ([_context respondsToSelector:@selector(orderAbove:)]) {
            [_context orderAbove:0];
        }
    }
    _root = [CALayer layer];
    _root.actions = LPNoImplicitActions();
    _root.anchorPoint = CGPointZero;
    _root.position = CGPointZero;
    _root.hidden = YES;

    _plane = [CALayer layer];
    _plane.actions = LPNoImplicitActions();
    [_root addSublayer:_plane];

    _shadow = [CALayer layer];
    _shadow.actions = LPNoImplicitActions();
    _shadow.backgroundColor = [UIColor colorWithWhite:0 alpha:0.50].CGColor;
    [_plane addSublayer:_shadow];

    _card = [CALayer layer];
    _card.actions = LPNoImplicitActions();
    _card.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.15 alpha:0.97].CGColor;
    _card.borderWidth = 2.0;
    _card.borderColor = [UIColor colorWithRed:0.52 green:0.64 blue:0.94 alpha:1.0].CGColor;
    [_plane addSublayer:_card];

    if (_host && _context.contextId && !_registeredID) {
        _registeredID = _context.contextId;
        [_host registerWindowWithContextID:_registeredID atLevel:UIWindowLevelStatusBar + 50.0];
    }
}

- (void)rebindDisplayContext {
    [self rebindWithHost:_host];
}

- (void)rebindWithHost:(id)host {
    if (_registeredID && [_host respondsToSelector:@selector(unregisterWindowWithContextID:)]) {
        [_host unregisterWindowWithContextID:_registeredID];
    }
    _registeredID = 0;
    _host = host;
    if (!_root) return;

    Class<LPMenuContext> cls = (Class)NSClassFromString(@"CAContext");
    CFStringRef const *ignore = dlsym(RTLD_DEFAULT, "kCAContextIgnoresHitTest");
    CFStringRef const *display = dlsym(RTLD_DEFAULT, "kCAContextDisplayable");
    if (!ignore || !display || ![cls respondsToSelector:@selector(remoteContextWithOptions:)]) return;
    if (_context) {
        _context.layer = nil;
        [_context invalidate];
        _context = nil;
    }
    BOOL directDisplay = (_host == nil);
    _context = [cls remoteContextWithOptions:@{
        (__bridge NSString *)*ignore: @NO,
        (__bridge NSString *)*display: @(directDisplay)
    }];
    if (!_context) return;
    if (directDisplay) {
        if ([_context respondsToSelector:@selector(setLevel:)]) {
            _context.level = (float)(UIWindowLevelStatusBar + 500.0);
        }
        if ([_context respondsToSelector:@selector(orderAbove:)]) {
            [_context orderAbove:0];
        }
    }
    if (_visible) {
        _context.layer = _root;
    }
    if (_host && _context.contextId) {
        _registeredID = _context.contextId;
        [_host registerWindowWithContextID:_registeredID atLevel:UIWindowLevelStatusBar + 50.0];
    }
    [CATransaction flush];
}

- (void)reregisterWithHost {
    if (!_host || !_context) return;
    unsigned cid = _context.contextId;
    if (!cid) return;
    if (_registeredID && [_host respondsToSelector:@selector(unregisterWindowWithContextID:)]) {
        [_host unregisterWindowWithContextID:_registeredID];
    }
    _registeredID = cid;
    [_host registerWindowWithContextID:_registeredID atLevel:UIWindowLevelStatusBar + 50.0];
}

- (void)addTargetRect:(CGRect)rectInCard action:(dispatch_block_t)action {
    LPMenuHitTarget *t = [LPMenuHitTarget new];
    t.rect = CGRectOffset(rectInCard, _cardFrame.origin.x, _cardFrame.origin.y);
    t.action = action;
    NSString *key = NSStringFromCGRect(rectInCard);
    t.name = _targetLabels[key] ?: @"桌宠操作";
    t.traits = UIAccessibilityTraitButton | [_targetTraits[key] unsignedLongLongValue];
    [_targets addObject:t];
}

- (CALayer *)makePixelButtonInFrame:(CGRect)frame
                              title:(NSString *)title
                          textColor:(UIColor *)textColor
                            bgColor:(UIColor *)bgColor
                        borderColor:(UIColor *)borderColor
                              scale:(CGFloat)scale
                           fontSize:(CGFloat)fontSize
                          alignment:(CATextLayerAlignmentMode)alignment {
    _targetLabels[NSStringFromCGRect(frame)] = [title isEqualToString:@"×"] ? @"关闭菜单" : title;
    CALayer *btn = [CALayer layer];
    btn.actions = LPNoImplicitActions();
    btn.frame = frame;
    btn.backgroundColor = bgColor.CGColor;
    btn.borderWidth = 1.5;
    btn.borderColor = borderColor.CGColor;
    btn.contentsScale = scale;

    CATextLayer *label = [CATextLayer layer];
    label.actions = LPNoImplicitActions();
    UIFont *font = LPPixelFont(fontSize, YES);
    label.font = (__bridge CFTypeRef)font;
    label.fontSize = fontSize;
    label.foregroundColor = textColor.CGColor;
    label.alignmentMode = alignment;
    label.truncationMode = kCATruncationEnd;
    label.wrapped = NO;
    label.contentsScale = scale;
    label.string = title;
    CGFloat textH = fontSize + 4.0;
    CGFloat insetX = [alignment isEqualToString:kCAAlignmentLeft] ? 8.0 : 4.0;
    label.frame = CGRectMake(insetX, floor((frame.size.height - textH) * 0.5) + 1.0, MAX(4.0, frame.size.width - insetX * 2), textH);
    [btn addSublayer:label];
    [_card addSublayer:btn];
    return btn;
}

- (CALayer *)makePixelButtonInFrame:(CGRect)frame
                              title:(NSString *)title
                          textColor:(UIColor *)textColor
                            bgColor:(UIColor *)bgColor
                        borderColor:(UIColor *)borderColor
                              scale:(CGFloat)scale
                           fontSize:(CGFloat)fontSize {
    return [self makePixelButtonInFrame:frame
                                  title:title
                              textColor:textColor
                                bgColor:bgColor
                            borderColor:borderColor
                                  scale:scale
                               fontSize:fontSize
                              alignment:kCAAlignmentCenter];
}

- (void)showWithSessions:(NSArray<LPHUDMenuSessionItem *> *)sessions
         pendingApproval:(LPHUDPendingApproval *)pendingApproval
           pluginActions:(NSArray<LPHUDPluginAction *> *)pluginActions
     passThroughActionID:(NSString *)passThroughActionID
         pinnedSessionID:(NSString *)pinnedSessionID
                  tucked:(BOOL)tucked
             anchorFrame:(CGRect)petFrame
              canvasSize:(CGSize)canvasSize
                   scale:(CGFloat)scale
                   angle:(CGFloat)angle
                   fixed:(CGSize)fixedSize {
    if (!_context) return;

    if (!pendingApproval || ![_currentApproval.approvalID isEqualToString:pendingApproval.approvalID]) {
        [_selectedLabels removeAllObjects];
    }
    _lastSessions = sessions ? [sessions copy] : @[];
    _currentApproval = pendingApproval;
    _lastPluginActions = pluginActions ? [pluginActions copy] : @[];
    _lastPassThroughActionID = passThroughActionID.copy;
    _lastPinnedID = pinnedSessionID.copy;
    _lastTucked = tucked;
    _lastAnchor = petFrame;
    _lastCanvas = canvasSize;
    _lastScale = scale;
    _lastAngle = angle;
    _lastFixed = fixedSize;

    [self renderMenu];
}

- (void)renderMenu {
    if (!_context) return;
    _visible = YES;
    _trackingInside = NO;
    [_targets removeAllObjects];
    [_targetLabels removeAllObjects];
    [_targetTraits removeAllObjects];
    ++_renderEpoch;

    NSArray<LPHUDMenuSessionItem *> *sessions = _lastSessions ?: @[];
    LPHUDPendingApproval *approval = _currentApproval;
    NSString *pinnedSessionID = _lastPinnedID;
    BOOL tucked = _lastTucked;
    CGRect petFrame = _lastAnchor;
    CGSize canvasSize = _lastCanvas;
    CGFloat scale = _lastScale;
    CGFloat angle = _lastAngle;
    CGSize fixedSize = _lastFixed;

    CGFloat menuW = MIN(280.0, canvasSize.width - 20.0);
    CGFloat pad = 10.0;
    CGFloat innerW = menuW - pad * 2;
    CGFloat headerH = 22.0;
    BOOL hasApproval = (approval != nil);
    BOOL isQuestion = (hasApproval && !approval.reviewOnly && approval.questionText.length > 0 && approval.questionOptions.count > 0);
    UIFont *bodyFont = LPPixelFont(10.5, NO);
    UIFont *optDetailFont = LPPixelFont(9.0, NO);
    NSString *approvalBodyText = isQuestion
        ? approval.questionText
        : (approval.detail.length ? approval.detail : (approval.tool.length ? approval.tool : @""));
    CGFloat bodyMaxW = innerW - 16.0;
    CGFloat bodyH = 0;
    if (hasApproval && approvalBodyText.length) {
        CGRect measured = [approvalBodyText boundingRectWithSize:CGSizeMake(bodyMaxW, 48.0)
                                                       options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                                    attributes:@{NSFontAttributeName: bodyFont}
                                                       context:nil];
        bodyH = fmin(48.0, fmax(15.0, ceil(measured.size.height) + 2.0));
    }

    NSArray<LPHUDQuestionOption *> *options = isQuestion ? approval.questionOptions : @[];
    NSUInteger optCount = MIN(options.count, (NSUInteger)4);
    NSMutableArray<NSNumber *> *optHeights = [NSMutableArray arrayWithCapacity:optCount];
    CGFloat totalOptsH = 0;
    for (NSUInteger i = 0; i < optCount; i++) {
        LPHUDQuestionOption *opt = options[i];
        CGFloat h = opt.detail.length ? 34.0 : 25.0;
        [optHeights addObject:@(h)];
        totalOptsH += h + 4.0;
    }

    CGFloat approvalHeaderH = 18.0;
    CGFloat actionRowH = 26.0;
    CGFloat approvalBoxH = 0;
    if (hasApproval) {
        approvalBoxH = 8.0 + approvalHeaderH + 4.0 + (bodyH > 0 ? bodyH + 6.0 : 0) + totalOptsH + actionRowH + 8.0;
    }

    NSUInteger maxSessions = hasApproval ? 2 : 4;
    NSUInteger shownCount = MIN(sessions.count, maxSessions);
    CGFloat sessionRowH = 32.0;
    CGFloat sessionsSectionH = shownCount > 0 ? (shownCount * (sessionRowH + 4.0)) : (hasApproval ? 0.0 : 32.0);
    NSArray<LPHUDPluginAction *> *pluginActions = _lastPluginActions ?: @[];
    NSUInteger pluginActionCount = MIN(pluginActions.count, (NSUInteger)4);
    NSUInteger pluginRows = (pluginActionCount + 1) / 2;
    CGFloat pluginBtnH = 24.0;
    CGFloat pluginSectionH = pluginRows > 0 ? (pluginRows * (pluginBtnH + 4.0) + 6.0) : 0.0;

    CGFloat dividerH = 8.0;
    CGFloat gridBtnH = 26.0;
    CGFloat quitBtnH = 26.0;
    CGFloat menuH = pad + headerH + 6.0
        + (hasApproval ? (approvalBoxH + 8.0) : 0.0)
        + sessionsSectionH
        + pluginSectionH
        + (sessionsSectionH > 0 ? dividerH : 2.0)
        + (gridBtnH * 2 + 6.0) + 6.0 + quitBtnH + pad;

    CGFloat x = CGRectGetMidX(petFrame) - menuW * 0.5;
    x = fmax(10.0, fmin(canvasSize.width - menuW - 10.0, x));
    CGFloat y = CGRectGetMinY(petFrame) - menuH - 8.0;
    if (y < 16.0) {
        y = CGRectGetMaxY(petFrame) + 8.0;
    }
    y = fmax(16.0, fmin(canvasSize.height - menuH - 16.0, y));
    _cardFrame = CGRectMake(round(x), round(y), round(menuW), round(menuH));

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    for (CALayer *sub in _card.sublayers.copy) {
        [sub removeFromSuperlayer];
    }

    _root.bounds = (CGRect){CGPointZero, fixedSize};
    _root.affineTransform = (_host == nil) ? CGAffineTransformMakeScale(scale, scale) : CGAffineTransformIdentity;
    _root.contentsScale = _plane.contentsScale = _card.contentsScale = scale;

    _plane.bounds = (CGRect){CGPointZero, canvasSize};
    _plane.position = CGPointMake(fixedSize.width / 2, fixedSize.height / 2);
    _plane.affineTransform = CGAffineTransformMakeRotation(angle);

    _card.frame = _cardFrame;
    _shadow.frame = CGRectOffset(_cardFrame, 3, 3);
    _root.hidden = NO;
    CATextLayer *header = [CATextLayer layer];
    header.actions = LPNoImplicitActions();
    UIFont *headerFont = LPPixelFont(12, YES);
    header.font = (__bridge CFTypeRef)headerFont;
    header.fontSize = 12;
    header.foregroundColor = [UIColor colorWithRed:0.80 green:0.88 blue:1.0 alpha:1.0].CGColor;
    header.contentsScale = scale;
    header.string = @"Apelin";
    header.frame = CGRectMake(pad, pad + 2, innerW - 26, 18);
    [_card addSublayer:header];

    CGRect closeRect = CGRectMake(menuW - pad - 22, pad, 22, 20);
    [self makePixelButtonInFrame:closeRect
                           title:@"×"
                       textColor:[UIColor colorWithWhite:0.90 alpha:1.0]
                         bgColor:[UIColor colorWithRed:0.20 green:0.22 blue:0.30 alpha:1.0]
                     borderColor:[UIColor colorWithRed:0.38 green:0.43 blue:0.58 alpha:1.0]
                           scale:scale
                        fontSize:12];
    __weak LPContextMenu *weakSelf = self;
    [self addTargetRect:closeRect action:^{
        LPContextMenu *s = weakSelf;
        if (!s) return;
        [s hide];
        if (s.onDismiss) s.onDismiss();
    }];

    CGFloat cursorY = pad + headerH + 6.0;
    if (hasApproval) {
        CGRect boxRect = CGRectMake(pad, cursorY, innerW, approvalBoxH);
        CALayer *box = [CALayer layer];
        box.actions = LPNoImplicitActions();
        box.frame = boxRect;
        box.borderWidth = 1.5;
        box.contentsScale = scale;
        if (isQuestion) {
            box.backgroundColor = [UIColor colorWithRed:0.11 green:0.16 blue:0.25 alpha:1.0].CGColor;
            box.borderColor = [UIColor colorWithRed:0.36 green:0.74 blue:0.98 alpha:1.0].CGColor;
        } else if (approval.requiresRoot) {
            box.backgroundColor = [UIColor colorWithRed:0.24 green:0.12 blue:0.14 alpha:1.0].CGColor;
            box.borderColor = [UIColor colorWithRed:0.95 green:0.35 blue:0.40 alpha:1.0].CGColor;
        } else {
            box.backgroundColor = [UIColor colorWithRed:0.20 green:0.16 blue:0.11 alpha:1.0].CGColor;
            box.borderColor = [UIColor colorWithRed:0.96 green:0.65 blue:0.18 alpha:1.0].CGColor;
        }
        [_card addSublayer:box];

        CGFloat bx = pad + 8.0;
        CGFloat by = cursorY + 8.0;

        NSString *badgeTitle = nil;
        if (isQuestion) {
            badgeTitle = approval.questionMultiple
                ? [NSString stringWithFormat:@"%@ · %@", [self tr:@"Question"], [self tr:@"Multi-Select"]]
                : [self tr:@"Question"];
        } else {
            NSString *baseTitle = approval.title.length ? approval.title : [self tr:@"Approval Required"];
            badgeTitle = (approval.tool.length && ![baseTitle isEqualToString:approval.tool])
                ? [NSString stringWithFormat:@"%@ · %@", baseTitle, approval.tool]
                : baseTitle;
        }

        CATextLayer *aTitle = [CATextLayer layer];
        aTitle.actions = LPNoImplicitActions();
        UIFont *aTitleFont = LPPixelFont(10.5, YES);
        aTitle.font = (__bridge CFTypeRef)aTitleFont;
        aTitle.fontSize = 10.5;
        aTitle.foregroundColor = isQuestion
            ? [UIColor colorWithRed:0.56 green:0.86 blue:1.0 alpha:1.0].CGColor
            : (approval.requiresRoot
               ? [UIColor colorWithRed:1.0 green:0.62 blue:0.64 alpha:1.0].CGColor
               : [UIColor colorWithRed:1.0 green:0.80 blue:0.40 alpha:1.0].CGColor);
        aTitle.truncationMode = kCATruncationEnd;
        aTitle.wrapped = NO;
        aTitle.contentsScale = scale;
        aTitle.string = badgeTitle;
        aTitle.frame = CGRectMake(bx, by, bodyMaxW, approvalHeaderH);
        [_card addSublayer:aTitle];
        by += approvalHeaderH + 4.0;

        if (bodyH > 0) {
            CATextLayer *aBody = [CATextLayer layer];
            aBody.actions = LPNoImplicitActions();
            aBody.font = (__bridge CFTypeRef)bodyFont;
            aBody.fontSize = 10.5;
            aBody.foregroundColor = [UIColor colorWithRed:0.94 green:0.95 blue:0.98 alpha:1.0].CGColor;
            aBody.wrapped = YES;
            aBody.truncationMode = kCATruncationEnd;
            aBody.contentsScale = scale;
            aBody.string = approvalBodyText;
            aBody.frame = CGRectMake(bx, by, bodyMaxW, bodyH);
            [_card addSublayer:aBody];
            by += bodyH + 6.0;
        }

        NSString *sid = approval.sessionID.copy;
        NSString *aid = approval.approvalID.copy;
        NSString *actionID = approval.approvalActionID.copy;

        if (approval.reviewOnly) {
            CGRect reviewRect = CGRectMake(bx, by, bodyMaxW, actionRowH);
            [self makePixelButtonInFrame:reviewRect title:@"前往原会话处理"
                               textColor:UIColor.whiteColor
                                 bgColor:[UIColor colorWithRed:0.20 green:0.36 blue:0.65 alpha:1.0]
                             borderColor:[UIColor colorWithRed:0.46 green:0.68 blue:1.0 alpha:1.0]
                                   scale:scale fontSize:10.5];
            [self addTargetRect:reviewRect action:^{
                LPContextMenu *s = weakSelf;
                if (!s) return;
                [s hide];
                // 原配对交给控制层重新校验，绝不把点击解释为批准或回答。
                if (s.onReviewApproval) s.onReviewApproval(sid, aid);
            }];
        } else if (isQuestion) {
            for (NSUInteger i = 0; i < optCount; i++) {
                LPHUDQuestionOption *opt = options[i];
                CGFloat oh = optHeights[i].doubleValue;
                CGRect optRect = CGRectMake(bx, by, bodyMaxW, oh);
                BOOL selected = approval.questionMultiple && [_selectedLabels containsObject:opt.label];

                CALayer *optLayer = [CALayer layer];
                optLayer.actions = LPNoImplicitActions();
                optLayer.frame = optRect;
                optLayer.borderWidth = 1.25;
                optLayer.contentsScale = scale;
                optLayer.backgroundColor = selected
                    ? [UIColor colorWithRed:0.16 green:0.38 blue:0.54 alpha:1.0].CGColor
                    : [UIColor colorWithRed:0.15 green:0.19 blue:0.28 alpha:1.0].CGColor;
                optLayer.borderColor = selected
                    ? [UIColor colorWithRed:0.46 green:0.86 blue:1.0 alpha:1.0].CGColor
                    : [UIColor colorWithRed:0.34 green:0.44 blue:0.64 alpha:1.0].CGColor;
                [_card addSublayer:optLayer];

                NSString *displayLabel = approval.questionMultiple
                    ? [NSString stringWithFormat:@"%@ %@", selected ? @"✓" : @"○", opt.label]
                    : opt.label;
                CATextLayer *oLabel = [CATextLayer layer];
                oLabel.actions = LPNoImplicitActions();
                UIFont *oFont = LPPixelFont(10.0, YES);
                oLabel.font = (__bridge CFTypeRef)oFont;
                oLabel.fontSize = 10.0;
                oLabel.foregroundColor = UIColor.whiteColor.CGColor;
                oLabel.truncationMode = kCATruncationEnd;
                oLabel.wrapped = NO;
                oLabel.contentsScale = scale;
                oLabel.string = displayLabel;
                oLabel.frame = CGRectMake(7, opt.detail.length ? 3 : floor((oh - 14.0) * 0.5) + 1.0, bodyMaxW - 14, 14);
                [optLayer addSublayer:oLabel];

                if (opt.detail.length) {
                    CATextLayer *oDetail = [CATextLayer layer];
                    oDetail.actions = LPNoImplicitActions();
                    oDetail.font = (__bridge CFTypeRef)optDetailFont;
                    oDetail.fontSize = 9.0;
                    oDetail.foregroundColor = [UIColor colorWithRed:0.72 green:0.78 blue:0.90 alpha:1.0].CGColor;
                    oDetail.truncationMode = kCATruncationEnd;
                    oDetail.wrapped = NO;
                    oDetail.contentsScale = scale;
                    oDetail.string = opt.detail;
                    oDetail.frame = CGRectMake(7, 18, bodyMaxW - 14, 12);
                    [optLayer addSublayer:oDetail];
                }

                NSString *optLabel = opt.label.copy;
                BOOL multi = approval.questionMultiple;
                _targetLabels[NSStringFromCGRect(optRect)] = opt.label;
                _targetTraits[NSStringFromCGRect(optRect)] = @(selected ? UIAccessibilityTraitSelected : 0);
                [self addTargetRect:optRect action:^{
                    LPContextMenu *s = weakSelf;
                    if (!s) return;
                    if (multi) {
                        if ([s->_selectedLabels containsObject:optLabel]) {
                            [s->_selectedLabels removeObject:optLabel];
                        } else {
                            [s->_selectedLabels addObject:optLabel];
                        }
                        [s renderMenu];
                    } else {
                        [s hide];
                        if (s.onSubmitApproval && actionID.length) s.onSubmitApproval(actionID, AP_PET_APPROVAL_ANSWER, (uint32_t)1 << i);
                    }
                }];
                by += oh + 4.0;
            }
            if (approval.questionMultiple) {
                CGFloat gap = 5.0;
                CGFloat subW = floor((bodyMaxW - gap * 2) * 0.34);
                CGFloat otherW = floor((bodyMaxW - gap * 2) * 0.40);
                CGFloat skipW = bodyMaxW - gap * 2 - subW - otherW;
                BOOL canSubmit = _selectedLabels.count > 0;

                CGRect subRect = CGRectMake(bx, by, subW, actionRowH);
                [self makePixelButtonInFrame:subRect
                                       title:[self tr:@"Submit"]
                                   textColor:canSubmit ? UIColor.whiteColor : [UIColor colorWithWhite:0.55 alpha:1.0]
                                     bgColor:canSubmit
                                         ? [UIColor colorWithRed:0.18 green:0.54 blue:0.36 alpha:1.0]
                                         : [UIColor colorWithRed:0.18 green:0.20 blue:0.26 alpha:1.0]
                                 borderColor:canSubmit
                                         ? [UIColor colorWithRed:0.38 green:0.86 blue:0.62 alpha:1.0]
                                         : [UIColor colorWithRed:0.30 green:0.34 blue:0.42 alpha:1.0]
                                       scale:scale
                                    fontSize:10.0];
                _targetTraits[NSStringFromCGRect(subRect)] = @(canSubmit ? 0 : UIAccessibilityTraitNotEnabled);
                [self addTargetRect:subRect action:^{
                    LPContextMenu *s = weakSelf;
                    if (!s || !s->_selectedLabels.count) return;
                    uint32_t mask = 0;
                    NSArray<LPHUDQuestionOption *> *currentOptions = s->_currentApproval.questionOptions;
                    if (![s->_currentApproval.approvalActionID isEqual:actionID]) return;
                    for (NSUInteger index = 0; index < MIN(currentOptions.count, (NSUInteger)4); ++index) {
                        if ([s->_selectedLabels containsObject:currentOptions[index].label]) mask |= (uint32_t)1 << index;
                    }
                    if (!mask) return;
                    [s hide];
                    if (s.onSubmitApproval && actionID.length) s.onSubmitApproval(actionID, AP_PET_APPROVAL_ANSWER, mask);
                }];

                CGRect otherRect = CGRectMake(bx + subW + gap, by, otherW, actionRowH);
                [self makePixelButtonInFrame:otherRect
                                       title:[self tr:@"Other in Apelin"]
                                   textColor:UIColor.whiteColor
                                     bgColor:[UIColor colorWithRed:0.18 green:0.30 blue:0.52 alpha:1.0]
                                 borderColor:[UIColor colorWithRed:0.44 green:0.66 blue:0.96 alpha:1.0]
                                       scale:scale
                                    fontSize:9.5];
                [self addTargetRect:otherRect action:^{
                    LPContextMenu *s = weakSelf;
                    if (!s) return;
                    [s hide];
                    if (s.onOpenSession) s.onOpenSession(sid);
                }];

                CGRect skipRect = CGRectMake(bx + subW + gap + otherW + gap, by, skipW, actionRowH);
                [self makePixelButtonInFrame:skipRect
                                       title:[self tr:@"Skip"]
                                   textColor:[UIColor colorWithRed:1.0 green:0.84 blue:0.86 alpha:1.0]
                                     bgColor:[UIColor colorWithRed:0.42 green:0.16 blue:0.20 alpha:1.0]
                                 borderColor:[UIColor colorWithRed:0.84 green:0.36 blue:0.42 alpha:1.0]
                                       scale:scale
                                    fontSize:10.0];
                [self addTargetRect:skipRect action:^{
                    LPContextMenu *s = weakSelf;
                    if (!s) return;
                    [s hide];
                    if (s.onSubmitApproval && actionID.length) s.onSubmitApproval(actionID, AP_PET_APPROVAL_DENY, 0);
                }];
            } else {
                CGFloat gap = 6.0;
                CGFloat otherW = floor((bodyMaxW - gap) * 0.62);
                CGFloat skipW = bodyMaxW - gap - otherW;

                CGRect otherRect = CGRectMake(bx, by, otherW, actionRowH);
                [self makePixelButtonInFrame:otherRect
                                       title:[self tr:@"Other in Apelin"]
                                   textColor:UIColor.whiteColor
                                     bgColor:[UIColor colorWithRed:0.18 green:0.30 blue:0.52 alpha:1.0]
                                 borderColor:[UIColor colorWithRed:0.44 green:0.66 blue:0.96 alpha:1.0]
                                       scale:scale
                                    fontSize:10.0];
                [self addTargetRect:otherRect action:^{
                    LPContextMenu *s = weakSelf;
                    if (!s) return;
                    [s hide];
                    if (s.onOpenSession) s.onOpenSession(sid);
                }];

                CGRect skipRect = CGRectMake(bx + otherW + gap, by, skipW, actionRowH);
                [self makePixelButtonInFrame:skipRect
                                       title:[self tr:@"Skip"]
                                   textColor:[UIColor colorWithRed:1.0 green:0.84 blue:0.86 alpha:1.0]
                                     bgColor:[UIColor colorWithRed:0.42 green:0.16 blue:0.20 alpha:1.0]
                                 borderColor:[UIColor colorWithRed:0.84 green:0.36 blue:0.42 alpha:1.0]
                                       scale:scale
                                    fontSize:10.0];
                [self addTargetRect:skipRect action:^{
                    LPContextMenu *s = weakSelf;
                    if (!s) return;
                    [s hide];
                    if (s.onSubmitApproval && actionID.length) s.onSubmitApproval(actionID, AP_PET_APPROVAL_DENY, 0);
                }];
            }
        } else if (approval.requiresRoot) {
            CGFloat gap = 6.0;
            CGFloat verifyW = floor((bodyMaxW - gap) * 0.65);
            CGFloat denyW = bodyMaxW - gap - verifyW;

            CGRect verifyRect = CGRectMake(bx, by, verifyW, actionRowH);
            [self makePixelButtonInFrame:verifyRect
                                   title:[self tr:@"Verify in Apelin"]
                               textColor:UIColor.whiteColor
                                 bgColor:[UIColor colorWithRed:0.20 green:0.36 blue:0.65 alpha:1.0]
                             borderColor:[UIColor colorWithRed:0.46 green:0.68 blue:1.0 alpha:1.0]
                                   scale:scale
                                fontSize:10.0];
            [self addTargetRect:verifyRect action:^{
                LPContextMenu *s = weakSelf;
                if (!s) return;
                [s hide];
                if (s.onOpenSession) s.onOpenSession(sid);
            }];

            CGRect denyRect = CGRectMake(bx + verifyW + gap, by, denyW, actionRowH);
            [self makePixelButtonInFrame:denyRect
                                   title:[self tr:@"Deny"]
                               textColor:[UIColor colorWithRed:1.0 green:0.82 blue:0.84 alpha:1.0]
                                 bgColor:[UIColor colorWithRed:0.48 green:0.16 blue:0.20 alpha:1.0]
                             borderColor:[UIColor colorWithRed:0.90 green:0.36 blue:0.42 alpha:1.0]
                                   scale:scale
                                fontSize:10.0];
            [self addTargetRect:denyRect action:^{
                LPContextMenu *s = weakSelf;
                if (!s) return;
                [s hide];
                if (s.onSubmitApproval && actionID.length) s.onSubmitApproval(actionID, AP_PET_APPROVAL_DENY, 0);
            }];
        } else if (approval.allowsSessionScope) {
            CGFloat gap = 5.0;
            CGFloat allowW = floor((bodyMaxW - gap * 2) / 3.0);
            CGFloat alwaysW = allowW;
            CGFloat denyW = bodyMaxW - gap * 2 - allowW - alwaysW;

            CGRect allowRect = CGRectMake(bx, by, allowW, actionRowH);
            [self makePixelButtonInFrame:allowRect
                                   title:[self tr:@"Allow"]
                               textColor:UIColor.whiteColor
                                 bgColor:[UIColor colorWithRed:0.18 green:0.52 blue:0.34 alpha:1.0]
                             borderColor:[UIColor colorWithRed:0.38 green:0.86 blue:0.60 alpha:1.0]
                                   scale:scale
                                fontSize:10.0];
            [self addTargetRect:allowRect action:^{
                LPContextMenu *s = weakSelf;
                if (!s) return;
                [s hide];
                if (s.onSubmitApproval && actionID.length) s.onSubmitApproval(actionID, AP_PET_APPROVAL_ONCE, 0);
            }];

            CGRect alwaysRect = CGRectMake(bx + allowW + gap, by, alwaysW, actionRowH);
            [self makePixelButtonInFrame:alwaysRect
                                   title:[self tr:@"Always"]
                               textColor:UIColor.whiteColor
                                 bgColor:[UIColor colorWithRed:0.16 green:0.36 blue:0.56 alpha:1.0]
                             borderColor:[UIColor colorWithRed:0.42 green:0.74 blue:0.98 alpha:1.0]
                                   scale:scale
                                fontSize:10.0];
            [self addTargetRect:alwaysRect action:^{
                LPContextMenu *s = weakSelf;
                if (!s) return;
                [s hide];
                if (s.onSubmitApproval && actionID.length) s.onSubmitApproval(actionID, AP_PET_APPROVAL_SESSION, 0);
            }];

            CGRect denyRect = CGRectMake(bx + allowW + gap + alwaysW + gap, by, denyW, actionRowH);
            [self makePixelButtonInFrame:denyRect
                                   title:[self tr:@"Deny"]
                               textColor:[UIColor colorWithRed:1.0 green:0.82 blue:0.84 alpha:1.0]
                                 bgColor:[UIColor colorWithRed:0.48 green:0.16 blue:0.20 alpha:1.0]
                             borderColor:[UIColor colorWithRed:0.90 green:0.36 blue:0.42 alpha:1.0]
                                   scale:scale
                                fontSize:10.0];
            [self addTargetRect:denyRect action:^{
                LPContextMenu *s = weakSelf;
                if (!s) return;
                [s hide];
                if (s.onSubmitApproval && actionID.length) s.onSubmitApproval(actionID, AP_PET_APPROVAL_DENY, 0);
            }];
        } else {
            CGFloat gap = 6.0;
            CGFloat allowW = floor((bodyMaxW - gap) * 0.56);
            CGFloat denyW = bodyMaxW - gap - allowW;

            CGRect allowRect = CGRectMake(bx, by, allowW, actionRowH);
            [self makePixelButtonInFrame:allowRect
                                   title:[self tr:@"Allow"]
                               textColor:UIColor.whiteColor
                                 bgColor:[UIColor colorWithRed:0.18 green:0.52 blue:0.34 alpha:1.0]
                             borderColor:[UIColor colorWithRed:0.38 green:0.86 blue:0.60 alpha:1.0]
                                   scale:scale
                                fontSize:10.5];
            [self addTargetRect:allowRect action:^{
                LPContextMenu *s = weakSelf;
                if (!s) return;
                [s hide];
                if (s.onSubmitApproval && actionID.length) s.onSubmitApproval(actionID, AP_PET_APPROVAL_ONCE, 0);
            }];

            CGRect denyRect = CGRectMake(bx + allowW + gap, by, denyW, actionRowH);
            [self makePixelButtonInFrame:denyRect
                                   title:[self tr:@"Deny"]
                               textColor:[UIColor colorWithRed:1.0 green:0.82 blue:0.84 alpha:1.0]
                                 bgColor:[UIColor colorWithRed:0.48 green:0.16 blue:0.20 alpha:1.0]
                             borderColor:[UIColor colorWithRed:0.90 green:0.36 blue:0.42 alpha:1.0]
                                   scale:scale
                                fontSize:10.5];
            [self addTargetRect:denyRect action:^{
                LPContextMenu *s = weakSelf;
                if (!s) return;
                [s hide];
                if (s.onSubmitApproval && actionID.length) s.onSubmitApproval(actionID, AP_PET_APPROVAL_DENY, 0);
            }];
        }

        cursorY += approvalBoxH + 8.0;
    }
    if (shownCount == 0 && !hasApproval) {
        CGRect openRect = CGRectMake(pad, cursorY, innerW, 28.0);
        [self makePixelButtonInFrame:openRect
                               title:[self tr:@"Open Apelin"]
                           textColor:UIColor.whiteColor
                             bgColor:[UIColor colorWithRed:0.20 green:0.36 blue:0.65 alpha:1.0]
                         borderColor:[UIColor colorWithRed:0.45 green:0.68 blue:1.0 alpha:1.0]
                               scale:scale
                            fontSize:11];
        [self addTargetRect:openRect action:^{
            LPContextMenu *s = weakSelf;
            if (!s) return;
            [s hide];
            if (s.onOpenApp) s.onOpenApp();
        }];
        cursorY += 32.0;
    } else if (shownCount > 0) {
        for (NSUInteger i = 0; i < shownCount; i++) {
            LPHUDMenuSessionItem *item = sessions[i];
            CGRect rowRect = CGRectMake(pad, cursorY, innerW, sessionRowH);
            CALayer *rowBg = [CALayer layer];
            rowBg.actions = LPNoImplicitActions();
            rowBg.frame = rowRect;
            rowBg.backgroundColor = [UIColor colorWithRed:0.15 green:0.17 blue:0.23 alpha:1.0].CGColor;
            rowBg.borderWidth = 1.0;
            rowBg.borderColor = item.waitingApproval
                ? [UIColor colorWithRed:0.96 green:0.65 blue:0.18 alpha:1.0].CGColor
                : [UIColor colorWithRed:0.32 green:0.37 blue:0.52 alpha:1.0].CGColor;
            rowBg.contentsScale = scale;
            [_card addSublayer:rowBg];

            CALayer *dot = [CALayer layer];
            dot.actions = LPNoImplicitActions();
            dot.frame = CGRectMake(6, 12, 6, 6);
            dot.backgroundColor = item.waitingApproval
                ? [UIColor colorWithRed:0.96 green:0.65 blue:0.18 alpha:1.0].CGColor
                : (item.isFailed
                   ? [UIColor colorWithRed:0.95 green:0.35 blue:0.42 alpha:1.0].CGColor
                   : [UIColor colorWithRed:0.36 green:0.80 blue:0.60 alpha:1.0].CGColor);
            [rowBg addSublayer:dot];

            CGFloat actionBtnW = 40.0;
            CGFloat stopBtnW = 36.0;
            CGFloat textW = innerW - 16.0 - actionBtnW - stopBtnW - 12.0;

            CATextLayer *sTitle = [CATextLayer layer];
            sTitle.actions = LPNoImplicitActions();
            UIFont *sFont = LPPixelFont(10.5, YES);
            sTitle.font = (__bridge CFTypeRef)sFont;
            sTitle.fontSize = 10.5;
            sTitle.foregroundColor = UIColor.whiteColor.CGColor;
            sTitle.truncationMode = kCATruncationEnd;
            sTitle.wrapped = NO;
            sTitle.contentsScale = scale;
            sTitle.string = item.title.length ? item.title : @"Apelin";
            sTitle.frame = CGRectMake(16, 2, textW, 14);
            [rowBg addSublayer:sTitle];

            CATextLayer *sSub = [CATextLayer layer];
            sSub.actions = LPNoImplicitActions();
            UIFont *subFont = LPPixelFont(9.5, NO);
            sSub.font = (__bridge CFTypeRef)subFont;
            sSub.fontSize = 9.5;
            sSub.foregroundColor = item.waitingApproval
                ? [UIColor colorWithRed:1.0 green:0.80 blue:0.42 alpha:1.0].CGColor
                : [UIColor colorWithRed:0.70 green:0.76 blue:0.88 alpha:1.0].CGColor;
            sSub.truncationMode = kCATruncationEnd;
            sSub.wrapped = NO;
            sSub.contentsScale = scale;
            sSub.string = item.project.length
                ? [NSString stringWithFormat:@"%@ · %@", item.project, item.statusLabel]
                : item.statusLabel;
            sSub.frame = CGRectMake(16, 16, textW, 13);
            [rowBg addSublayer:sSub];

            NSString *sid = item.sessionID.copy;
            CGRect openTapRect = CGRectMake(pad, cursorY, textW + 16.0, sessionRowH);
            _targetLabels[NSStringFromCGRect(openTapRect)] = [NSString stringWithFormat:@"%@，%@", item.title, item.statusLabel];
            [self addTargetRect:openTapRect action:^{
                LPContextMenu *s = weakSelf;
                if (!s) return;
                [s hide];
                if (s.onOpenSession) s.onOpenSession(sid);
            }];

            BOOL isPinned = pinnedSessionID.length && [pinnedSessionID isEqualToString:sid];
            CGRect pinRect = CGRectMake(pad + innerW - stopBtnW - actionBtnW - 8.0, cursorY + 4, actionBtnW, 24);
            [self makePixelButtonInFrame:pinRect
                                   title:isPinned ? [self tr:@"Pinned"] : [self tr:@"Focus"]
                               textColor:UIColor.whiteColor
                                 bgColor:isPinned
                                     ? [UIColor colorWithRed:0.20 green:0.55 blue:0.42 alpha:1.0]
                                     : [UIColor colorWithRed:0.22 green:0.26 blue:0.38 alpha:1.0]
                             borderColor:isPinned
                                     ? [UIColor colorWithRed:0.42 green:0.88 blue:0.68 alpha:1.0]
                                     : [UIColor colorWithRed:0.42 green:0.50 blue:0.70 alpha:1.0]
                                   scale:scale
                                fontSize:9.5];
            _targetLabels[NSStringFromCGRect(pinRect)] = @"固定会话";
            _targetTraits[NSStringFromCGRect(pinRect)] = @(isPinned ? UIAccessibilityTraitSelected : 0);
            [self addTargetRect:pinRect action:^{
                LPContextMenu *s = weakSelf;
                if (!s) return;
                [s hide];
                if (s.onPinSession) s.onPinSession(sid);
            }];

            NSString *stopActionID = item.stopActionID ?: @"";
            BOOL canStop = stopActionID.length > 0 && self.onDispatchAction != nil;
            CGRect stopRect = CGRectMake(pad + innerW - stopBtnW - 3.0, cursorY + 4, stopBtnW, 24);
            [self makePixelButtonInFrame:stopRect
                                   title:canStop ? [self tr:@"Stop Task"] : [self tr:@"Open Apelin"]
                               textColor:[UIColor colorWithRed:1.0 green:0.82 blue:0.84 alpha:1.0]
                                 bgColor:[UIColor colorWithRed:0.48 green:0.16 blue:0.20 alpha:1.0]
                             borderColor:[UIColor colorWithRed:0.90 green:0.36 blue:0.42 alpha:1.0]
                                   scale:scale
                                fontSize:9.5];
            _targetLabels[NSStringFromCGRect(stopRect)] = canStop ? @"停止此agent任务" : @"打开会话";
            [self addTargetRect:stopRect action:^{
                LPContextMenu *s = weakSelf;
                if (!s) return;
                [s hide];
                if (canStop && s.onDispatchAction) s.onDispatchAction(stopActionID);
                else if (s.onOpenSession) s.onOpenSession(sid);
            }];

            cursorY += sessionRowH + 4.0;
        }
    }
    if (sessionsSectionH > 0) {
        CALayer *divider = [CALayer layer];
        divider.actions = LPNoImplicitActions();
        divider.frame = CGRectMake(pad, cursorY + 3.0, innerW, 1.0);
        divider.backgroundColor = [UIColor colorWithRed:0.32 green:0.36 blue:0.48 alpha:1.0].CGColor;
        [_card addSublayer:divider];
        cursorY += dividerH;
    } else {
        cursorY += 2.0;
    }
    if (pluginActionCount > 0) {
        CGFloat pColGap = 6.0;
        CGFloat pColW = floor((innerW - pColGap) * 0.5);
        UIColor *pBg = [UIColor colorWithRed:0.16 green:0.24 blue:0.32 alpha:1.0];
        UIColor *pBorder = [UIColor colorWithRed:0.36 green:0.72 blue:0.92 alpha:1.0];
        for (NSUInteger i = 0; i < pluginActionCount; i++) {
            LPHUDPluginAction *act = pluginActions[i];
            NSUInteger row = i / 2;
            NSUInteger col = i % 2;
            BOOL isLastSingle = (col == 0 && i + 1 == pluginActionCount);
            CGFloat bx = pad + (col == 0 ? 0.0 : (pColW + pColGap));
            CGFloat bw = isLastSingle ? innerW : (col == 0 ? pColW : (innerW - pColW - pColGap));
            CGRect actRect = CGRectMake(bx, cursorY + row * (pluginBtnH + 4.0), bw, pluginBtnH);
            [self makePixelButtonInFrame:actRect
                                   title:act.title.length ? act.title : act.actionID
                               textColor:[UIColor colorWithRed:0.86 green:0.96 blue:1.0 alpha:1.0]
                                 bgColor:pBg
                             borderColor:pBorder
                                   scale:scale
                                fontSize:10.0];
            NSString *pid = act.pluginID.copy;
            NSString *aid = act.actionID.copy;
            [self addTargetRect:actRect action:^{
                LPContextMenu *s = weakSelf;
                if (!s) return;
                [s hide];
                if (s.onDispatchAction) s.onDispatchAction(aid);
                else if (s.onRunPluginAction) s.onRunPluginAction(pid, aid);
            }];
        }
        cursorY += pluginRows * (pluginBtnH + 4.0) + 6.0;
    }
    CGFloat colGap = 6.0;
    CGFloat colW = floor((innerW - colGap) * 0.5);
    UIColor *ctrlBg = [UIColor colorWithRed:0.18 green:0.20 blue:0.28 alpha:1.0];
    UIColor *ctrlBorder = [UIColor colorWithRed:0.42 green:0.48 blue:0.66 alpha:1.0];

    CGRect edgeRect = CGRectMake(pad, cursorY, colW, gridBtnH);
    [self makePixelButtonInFrame:edgeRect
                           title:tucked ? [self tr:@"Pop Out"] : [self tr:@"Dock to Edge"]
                       textColor:UIColor.whiteColor
                         bgColor:ctrlBg
                     borderColor:ctrlBorder
                           scale:scale
                        fontSize:10.5];
    [self addTargetRect:edgeRect action:^{
        LPContextMenu *s = weakSelf;
        if (!s) return;
        [s hide];
        if (s.onToggleEdge) s.onToggleEdge();
    }];

    CGRect avatarRect = CGRectMake(pad + colW + colGap, cursorY, innerW - colW - colGap, gridBtnH);
    [self makePixelButtonInFrame:avatarRect
                           title:[self tr:@"Switch Pet"]
                       textColor:UIColor.whiteColor
                         bgColor:ctrlBg
                     borderColor:ctrlBorder
                           scale:scale
                        fontSize:10.5];
    [self addTargetRect:avatarRect action:^{
        LPContextMenu *s = weakSelf;
        if (!s) return;
        [s hide];
        if (s.onNextAvatar) s.onNextAvatar();
    }];

    cursorY += gridBtnH + 6.0;

    BOOL canSwitchPassThrough = self.onSwitchPassThrough != nil && _lastPassThroughActionID.length > 0;
    if (canSwitchPassThrough) {
        CGRect passRect = CGRectMake(pad, cursorY, colW, gridBtnH);
        [self makePixelButtonInFrame:passRect title:[self tr:@"Pass-Through"]
                           textColor:UIColor.whiteColor bgColor:ctrlBg borderColor:ctrlBorder scale:scale fontSize:10.5];
        [self addTargetRect:passRect action:^{
            LPContextMenu *s = weakSelf;
            if (!s) return;
            [s hide];
            if (s.onSwitchPassThrough) s.onSwitchPassThrough();
        }];
    }

    CGRect settingsRect = canSwitchPassThrough ? CGRectMake(pad + colW + colGap, cursorY, innerW - colW - colGap, gridBtnH)
                                              : CGRectMake(pad, cursorY, innerW, gridBtnH);
    [self makePixelButtonInFrame:settingsRect
                           title:[self tr:@"Pet Settings"]
                       textColor:UIColor.whiteColor
                         bgColor:[UIColor colorWithRed:0.20 green:0.32 blue:0.56 alpha:1.0]
                     borderColor:[UIColor colorWithRed:0.46 green:0.66 blue:0.98 alpha:1.0]
                           scale:scale
                        fontSize:10.5];
    [self addTargetRect:settingsRect action:^{
        LPContextMenu *s = weakSelf;
        if (!s) return;
        [s hide];
        if (s.onOpenSettings) s.onOpenSettings();
    }];

    cursorY += gridBtnH + 6.0;

    CGRect quitRect = CGRectMake(pad, cursorY, innerW, quitBtnH);
    [self makePixelButtonInFrame:quitRect
                           title:[self tr:@"Close Pet HUD"]
                       textColor:[UIColor colorWithRed:1.0 green:0.86 blue:0.88 alpha:1.0]
                         bgColor:[UIColor colorWithRed:0.46 green:0.15 blue:0.19 alpha:1.0]
                     borderColor:[UIColor colorWithRed:0.88 green:0.36 blue:0.42 alpha:1.0]
                           scale:scale
                        fontSize:10.5];
    [self addTargetRect:quitRect action:^{
        LPContextMenu *s = weakSelf;
        if (!s) return;
        [s hide];
        if (s.onQuitHUD) s.onQuitHUD();
    }];

    if (_host == nil) {
        if ([_context respondsToSelector:@selector(setLevel:)]) {
            _context.level = (float)(UIWindowLevelStatusBar + 500.0);
        }
        if ([_context respondsToSelector:@selector(orderAbove:)]) {
            [_context orderAbove:0];
        }
    }
    if (_context.layer != _root) {
        _context.layer = _root;
    }

    [CATransaction commit];
    [CATransaction flush];
    if (self.onAccessibilityChanged) self.onAccessibilityChanged();
}

- (NSArray<UIAccessibilityElement *> *)accessibilityElementsForContainer:(id)container {
    if (!_visible) return @[];
    NSMutableArray *elements = [NSMutableArray new];
    CGAffineTransform transform = CGAffineTransformMakeTranslation(_lastFixed.width / 2, _lastFixed.height / 2);
    transform = CGAffineTransformRotate(transform, _lastAngle);
    transform = CGAffineTransformTranslate(transform, -_lastCanvas.width / 2, -_lastCanvas.height / 2);
    NSUInteger epoch = _renderEpoch;
    __weak LPContextMenu *weakSelf = self;
    for (LPMenuHitTarget *target in _targets) {
        LPMenuAccessibilityElement *element = [[LPMenuAccessibilityElement alloc] initWithAccessibilityContainer:container];
        element.accessibilityLabel = target.name;
        element.accessibilityTraits = target.traits;
        element.accessibilityFrame = CGRectApplyAffineTransform(target.rect, transform);
        element.activate = ^BOOL {
            LPContextMenu *owner = weakSelf;
            if (!owner || !owner.visible || owner->_renderEpoch != epoch || !target.action ||
                (target.traits & UIAccessibilityTraitNotEnabled)) return NO;
            target.action();
            return YES;
        };
        [elements addObject:element];
    }
    return elements;
}

- (BOOL)reloadActionsIfNeeded:(LPHUDResolvedSnapshot *)snapshot passThrough:(LPMenuVoidBlock)passThrough {
    if (!_visible || _trackingInside || _currentApproval || snapshot.pendingApproval || snapshot.suppressed) return NO;
    NSArray<LPHUDPluginAction *> *actions = snapshot.pluginActions ?: @[];
    NSArray<LPHUDMenuSessionItem *> *sessions = snapshot.activeSessions ?: @[];
    BOOL changed = (self.onSwitchPassThrough != nil) != (passThrough != nil) ||
        ![(_lastPassThroughActionID ?: @"") isEqual:(snapshot.passThroughActionID ?: @"")] ||
        actions.count != _lastPluginActions.count || sessions.count != _lastSessions.count;
    for (NSUInteger i = 0; !changed && i < actions.count; i++) {
        changed = ![_lastPluginActions[i].actionID isEqual:actions[i].actionID] ||
                  ![_lastPluginActions[i].title isEqual:actions[i].title];
    }
    for (NSUInteger i = 0; !changed && i < sessions.count; i++) {
        LPHUDMenuSessionItem *old = _lastSessions[i], *item = sessions[i];
        changed = ![old.sessionID isEqual:item.sessionID] || ![old.title isEqual:item.title] ||
                  ![(old.project ?: @"") isEqual:(item.project ?: @"")] || ![old.statusLabel isEqual:item.statusLabel] ||
                  old.waitingApproval != item.waitingApproval || old.isFailed != item.isFailed || old.isWorking != item.isWorking ||
                  ![(old.stopActionID ?: @"") isEqual:(item.stopActionID ?: @"")];
    }
    if (!changed) return NO;
    // 仅穿透票据变化时也要更新渲染代次，使旧辅助功能项无法触发新的回调。
    self.onSwitchPassThrough = passThrough;
    _lastPassThroughActionID = snapshot.passThroughActionID.copy;
    _lastSessions = [sessions copy];
    _lastPluginActions = [actions copy];
    [self renderMenu];
    return YES;
}

- (BOOL)handleTouchAtCanvasPoint:(CGPoint)point down:(BOOL)down up:(BOOL)up {
    if (!_visible) return NO;
    if (down) {
        _trackingInside = CGRectContainsPoint(_cardFrame, point);
        if (!_trackingInside) {
            [self hide];
            if (self.onDismiss) self.onDismiss();
        }
        return YES;
    }
    if (up) {
        if (!_trackingInside) {
            [self hide];
            if (self.onDismiss) self.onDismiss();
            return YES;
        }
        _trackingInside = NO;
        for (LPMenuHitTarget *target in _targets) {
            if (CGRectContainsPoint(target.rect, point)) {
                if (target.action) target.action();
                return YES;
            }
        }
        return YES;
    }
    return YES;
}

- (void)hide {
    if (!_visible && _root.hidden && _context.layer == nil) return;
    _visible = NO;
    _trackingInside = NO;
    [_targets removeAllObjects];
    [_targetLabels removeAllObjects];
    [_targetTraits removeAllObjects];
    ++_renderEpoch;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (_context) {
        _context.layer = nil;
    }
    if (_root) {
        _root.hidden = YES;
    }
    if (_card) {
        for (CALayer *sub in _card.sublayers.copy) {
            [sub removeFromSuperlayer];
        }
        _card.frame = CGRectZero;
    }
    if (_shadow) {
        _shadow.frame = CGRectZero;
    }
    _cardFrame = CGRectZero;
    [CATransaction commit];
    [CATransaction flush];
    if (self.onAccessibilityChanged) self.onAccessibilityChanged();
}

- (void)close {
    [self hide];
    if (_registeredID && [_host respondsToSelector:@selector(unregisterWindowWithContextID:)]) {
        [_host unregisterWindowWithContextID:_registeredID];
    }
    _registeredID = 0;
    if (_context) {
        _context.layer = nil;
        [_context invalidate];
        _context = nil;
    }
    _root = nil;
    _host = nil;
}
@end
