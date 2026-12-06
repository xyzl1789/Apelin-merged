// SPDX-License-Identifier: MIT
// 基于 Luros v1.0.8 的 PluginNativeValues；版权声明见同目录 LICENSE。
#pragma once
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

NS_ASSUME_NONNULL_BEGIN
// 只转换传入的 JSON 与离屏原生值，不读取窗口、不提供反射或授权。
// 此模块不是完整 ctx.native；生产调用须另行经过实例绑定和原生能力授权。
FOUNDATION_EXPORT NSErrorDomain const APPluginNativeValueErrorDomain;
FOUNDATION_EXPORT id APPluginNativeEncode(id _Nullable value);
FOUNDATION_EXPORT id _Nullable APPluginNativeDecode(id json, NSString * _Nullable hint, NSError **error);
FOUNDATION_EXPORT NSString * _Nullable APPluginNativeHint(NSString *key);
FOUNDATION_EXPORT NSDictionary *APPluginNativeDescribePath(CGPathRef _Nullable path);
FOUNDATION_EXPORT NSDictionary *APPluginNativeDescribeLayer(CALayer *layer);
FOUNDATION_EXPORT id APPluginNativeReadLayerValue(CALayer *layer, NSString *key);
// nil 且无 error 表示不属于 CG 类型字段；失败不能退回 KVC 尝试错误的指针类型。
FOUNDATION_EXPORT NSDictionary * _Nullable APPluginNativeApplyLayerValue(
    CALayer *layer, NSString *key, id json, NSString * _Nullable hint, NSError **error);
// 捕获原生原值（包括 nil），不从描述性 JSON 重建；不强持有目标图层。
typedef void (^APPluginNativeLayerUndo)(CALayer *target);
FOUNDATION_EXPORT APPluginNativeLayerUndo _Nullable APPluginNativeSnapshotLayerValue(CALayer *layer, NSString *key);
NS_ASSUME_NONNULL_END
