/* 直接调用生产类型渲染器；无引擎、无主应用、无目标运行时。 */
#import "../../Extensions/AgentTools/ReverseAnalysis/Sources/ObjCTypeEncoding.m"

static NSUInteger checks;
static void expect(BOOL okay, NSString *message) {
    checks++; if (!okay) { fprintf(stderr, "类型渲染检查失败：%s\n", message.UTF8String); exit(1); }
}
int main(void) { @autoreleasepool {
    RAObjCTypeContext *context = [RAObjCTypeContext new];
    expect([RAObjCType(@"q", @"value", context) isEqual:@"long long value"], @"整数");
    expect([RAObjCType(@"r^i", @"p", context) isEqual:@"const int *p"], @"限定指针");
    expect([RAObjCType(@"^ri", @"p", context) isEqual:@"const int *p"], @"指向常量");
    expect([RAObjCType(@"[4q]", @"items", context) isEqual:@"long long items[4]"], @"数组");
    expect([RAObjCType(@"^[4q]", @"p", context) isEqual:@"long long (*p)[4]"], @"数组指针");
    expect([RAObjCType(@"@\"Sample<P><Q>\"", @"object", context) isEqual:@"Sample<P, Q> * object"], @"对象与多协议");
    expect([context.classes containsObject:@"Sample"] && context.protocols.count == 2, @"前向声明收集");
    expect([RAObjCType(@"{Pair=\"x\"d\"y\"d}", @"pair", context) containsString:@"double x; double y;"], @"聚合字段");
    expect([RAObjCType(@"(Choice=iq)", @"u", context) hasPrefix:@"union {"], @"联合体");
    expect([RAObjCType(@"b3", @"bits", context) isEqual:@"unsigned long long bits : 3"], @"位域");
    expect([RAObjCMethod(@"add:to:", @"q32@0:8q16q24", NO, context) isEqual:@"- (long long)add:(long long)arg0 to:(long long)arg1;"], @"方法选择子");
    expect([RAObjCMethod(@"available", @"B16@0:8", YES, context) isEqual:@"+ (BOOL)available;"], @"类方法");
    expect([RAObjCProperty(@"title", @"T@\"NSString\",C,N,V_title", NO, context) isEqual:@"@property (copy, nonatomic) NSString * title;"], @"属性修饰");
    expect([RAObjCProperty(@"ready", @"TB,R,N,GisReady", NO, context) containsString:@"getter=isReady"], @"自定义访问器");
    expect([RAObjCProperty(@"kind", @"T@\"NSString\",R,N", YES, context) containsString:@"(class, readonly, nonatomic)"], @"类属性");
    RAObjCTypeContext *warnings = [RAObjCTypeContext new];
    expect([RAObjCType(@"@?", @"block", warnings) isEqual:@"id block"] && warnings.warnings.count == 1, @"Block 明示降级");
    for (NSString *invalid in @[@"", @"{Bad=", @"[0i]", @"[999999999999999i]", @"^?", @"i<script>", @"@\"A*/B\"", @"b65"]) expect([RAObjCType(invalid, @"value", warnings) isEqual:@"void * value"], @"畸形类型安全占位");
    NSString *deep = [[@"" stringByPaddingToLength:40 withString:@"^" startingAtIndex:0] stringByAppendingString:@"i"];
    expect([RAObjCType(deep, @"value", warnings) isEqual:@"void * value"], @"递归深度上限");
    for (NSString *invalid in @[@"bad:extra", @"name;\n@end", @"wrong:"]) expect([RAObjCMethod(invalid, @"v16@0:8", NO, warnings) hasPrefix:@"/*"], @"非法方法不注入头文件");
    expect([RAObjCProperty(@"p*/\n@end", @"Ti", NO, warnings) hasPrefix:@"/*"], @"非法属性名");
    expect([RAObjCProperty(@"p", @"Ti,Sbad", NO, warnings) hasPrefix:@"/*"], @"非法 setter");
    for (NSUInteger i = 0; i < 100; i++) RAObjCWarning(warnings.warnings, [NSString stringWithFormat:@"警告%lu", (unsigned long)i]);
    expect(warnings.warnings.count == 64 && [warnings.warnings.lastObject containsString:@"合并"], @"警告数量上限");
    printf("{\"checks\":%lu}\n", (unsigned long)checks); return 0;
}}
