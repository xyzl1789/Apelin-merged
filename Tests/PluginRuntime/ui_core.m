// 只运行合成插件，不读取用户文件、会话、偏好或窗口，不启动生产宿主。
#import "APPluginInternal.h"
#include <stdlib.h>

static unsigned checks;
static void Check(BOOL value, NSString *message) {
    checks++;
    if (!value) { fprintf(stderr, "插件原生界面回归失败：%s\n", message.UTF8String); exit(1); }
}
static NSString *JSON(id value) {
    NSData *bytes = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingFragmentsAllowed error:nil];
    Check(bytes != nil, @"合成 JSON 编码");
    return [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
}
static APPreparedPlugin *Prepared(NSString *body, BOOL ui, NSError **error) {
    NSDictionary *manifest = @{@"schemaVersion": @1, @"id": @"com.xyzl.ui-fixture", @"name": @"合成界面", @"version": @"1",
        @"contributes": @{@"ui": ui ? @YES : @NO}, @"permissions": ui ? @[@"ui.register"] : @[]};
    return APPreparePlugin(JSON(manifest), [@"module.exports=function(ctx){" stringByAppendingFormat:@"%@};", body], error);
}
static APPluginRuntime *Active(NSString *body) {
    NSError *error = nil; APPreparedPlugin *p = Prepared(body, YES, &error);
    Check(p != nil && !error, @"显式界面能力准备");
    APPluginRuntime *r = [[APPluginRuntime alloc] initWithPreparedPlugin:p];
    Check([r activateEnabled:YES approvedDigest:p.reviewDigest capabilities:p.requestedCapabilities error:&error] && !error, @"签名探针中明确启用合成实例");
    return r;
}
static NSDictionary *Snapshot(APPluginRuntime *r) {
    NSError *error = nil; NSDictionary *s = [r uiSnapshot:&error];
    Check(s != nil && !error, @"只读快照有效");
    Check(APPluginValidateUISnapshot(JSON(s), s[@"pluginID"], s[@"reviewDigest"]), @"原生快照封闭校验");
    return s;
}
static NSDictionary *Action(APPluginRuntime *r, NSString *surface, NSString *target, NSNumber *revision, NSDictionary *input, NSError **error) {
    return [r runUIAction:surface requestJSON:JSON(@{@"target": target, @"revision": revision, @"input": input}) error:error];
}
static void BadScript(NSString *body) {
    NSError *error = nil; APPreparedPlugin *p = Prepared(body, YES, &error);
    Check(p != nil, @"坏注册的清单本身合法");
    APPluginRuntime *r = [[APPluginRuntime alloc] initWithPreparedPlugin:p];
    Check(![r activateEnabled:YES approvedDigest:p.reviewDigest capabilities:p.requestedCapabilities error:&error] && error && !r.isRunning, @"越界注册失败关闭，即使脚本吞掉异常");
}
int main(void) {
    @autoreleasepool {
        NSError *error = nil;
        APPreparedPlugin *p = Prepared(@"if(typeof ctx.ui!=='undefined')throw 1;", NO, &error);
        Check(p != nil, @"无 UI 能力的准备保持兼容");
        APPluginRuntime *plain = [[APPluginRuntime alloc] initWithPreparedPlugin:p];
        Check([plain activateEnabled:YES approvedDigest:p.reviewDigest capabilities:p.requestedCapabilities error:&error], @"未授权实例没有 ctx.ui");
        Check([Snapshot(plain)[@"slots"] count] == 0, @"未声明插件不产生自有控件");
        [plain stop];

        APPluginRuntime *panel = Active(@"ctx.ui.onMessage(function(method,payload){if(method==='echo')return {method:method,payload:payload};return null;});");
        NSDictionary *panelReply = [panel runUIPanelMessage:@"echo" payloadJSON:@"{\"value\":\"中文\"}" error:&error];
        Check([panelReply[@"result"][@"method"] isEqual:@"echo"] && [panelReply[@"result"][@"payload"][@"value"] isEqual:@"中文"] &&
              [panelReply[@"pluginID"] isEqual:@"com.xyzl.ui-fixture"] && [panelReply[@"reviewDigest"] length] == 64,
              @"面板消息只执行本插件 handler 并保留原生来源");
        Check([panel runUIPanelMessage:@"missing" payloadJSON:@"null" error:&error][@"result"] == NSNull.null, @"未知方法名仅交给插件自有 handler 作纯数据分派");
        Check([panel runUIPanelMessage:@"" payloadJSON:@"null" error:&error] == nil && error && panel.isRunning, @"空方法名在执行 JS 前拒绝且不破坏实例");
        Check([panel runUIPanelMessage:@"echo" payloadJSON:@"{" error:&error] == nil && error && panel.isRunning, @"无效 JSON 在执行 handler 前拒绝");
        [panel stop];
        BadScript(@"ctx.ui.onMessage(function(){return null;});try{ctx.ui.onMessage(function(){return null;});}catch(e){}");
        panel = Active(@"ctx.ui.onMessage(async function(method,payload){await Promise.resolve();return {method:method,payload:payload};});");
        NSDictionary *asyncPanel = [panel runUIPanelMessage:@"echo" payloadJSON:@"{\"value\":\"中文\"}" error:&error];
        Check([asyncPanel[@"result"][@"method"] isEqual:@"echo"] && [asyncPanel[@"result"][@"payload"][@"value"] isEqual:@"中文"] && !error && panel.isRunning,
              @"面板handler支持限时异步纯JSON结果");
        [panel stop];

        APPluginRuntime *command = Active(@"ctx.ui.commands.register({name:'echo-args',description:'合成回显',handler:function(x){return {message:x.args};}});");
        NSDictionary *commandSnapshot = Snapshot(command);
        Check([commandSnapshot[@"slots"] count] == 1 && [commandSnapshot[@"slots"][0][@"surface"] isEqual:@"command"], @"命令只注册到自有快照，不在注册时调用处理器");
        NSDictionary *commandResult = Action(command, @"command", @"echo-args", commandSnapshot[@"revision"], @{@"args": @"中文参数 😀"}, &error);
        Check([commandResult[@"response"][@"message"] isEqual:@"中文参数 😀"], @"发送后有界参数原样进入命令处理器");
        Check(Action(command, @"command", @"echo-args", commandSnapshot[@"revision"], @{@"args": @"重放"}, &error) == nil, @"旧命令修订不能重放");
        for (NSDictionary *input in @[@{}, @{@"args": @YES}, @{@"args": @"参数", @"chatID": @"不传会话"}, @{@"args": @"参数", @"ownerVerified": @YES}]) {
            NSNumber *revision = Snapshot(command)[@"revision"];
            Check(Action(command, @"command", @"echo-args", revision, input, &error) == nil, @"命令拒绝缺失、错误类型及附带身份");
            Check([Snapshot(command)[@"revision"] isEqual:revision], @"拒绝的命令输入不消耗合法修订");
        }
        Check(Action(command, @"command", @"echo-args", Snapshot(command)[@"revision"], @{@"args": [@"x" stringByPaddingToLength:4097 withString:@"x" startingAtIndex:0]}, &error) == nil, @"命令参数最多4096字节");
        [command revoke];
        Check(Action(command, @"command", @"echo-args", @0, @{@"args": @""}, &error) == nil && !command.isRunning, @"撤销后命令立即不可调用");
        [command stop];
        BadScript(@"ctx.ui.commands.register({name:'bad/name',handler:function(){}});");
        BadScript(@"ctx.ui.commands.register({name:'Bad',handler:function(){}});");
        BadScript(@"try{ctx.ui.commands.register({get name(){return 'getter';},handler:function(){}});}catch(e){}");
        BadScript(@"ctx.ui.commands.register({name:'escape',handler:function(){},ownerVerified:true});");
        command = Active(@"ctx.ui.commands.register({name:'evil',handler:function(){return {sendPrompt:'越权'};}});");
        Check(Action(command, @"command", @"evil", Snapshot(command)[@"revision"], @{@"args": @""}, &error) == nil && !command.isRunning, @"命令返回不能执行提示或审批指令");
        [command stop];

        APPluginRuntime *r = Active(@"let n=0;ctx.ui.composer.setItem({id:'counter',kind:'badge',title:'计数',text:'0',onTap:function(){n++;ctx.ui.composer.setItem({id:'counter',kind:'badge',title:'计数',text:''+n});return {message:'已加一',openPanel:true};}});ctx.ui.settings.addRow({id:'switch',title:'开关',toggleValue:false,onToggle:function(x){ctx.ui.banners.set({id:'state',title:x.value?'已开':'已关'});}});ctx.ui.menus.add({id:'m',slot:'chat.more',title:'菜单',onTap:function(){return '菜单回应';}});ctx.ui.sidebar.setItem({id:'s',title:'侧栏'});ctx.ui.navbar.setItem({id:'n',title:'导航',screen:'ChatController'});ctx.ui.overlays.set({id:'o',title:'浮层',kind:'pill'});");
        NSDictionary *first = Snapshot(r); Check([first[@"slots"] count] == 6, @"六类初始声明进入统一快照");
        NSNumber *initialRevision = first[@"revision"];
        for (int i = 0; i < 8; i++) Check([Snapshot(r)[@"revision"] isEqual:initialRevision], @"读取快照不执行 JS 或消耗修订");
        NSDictionary *result = Action(r, @"composer", @"counter", initialRevision, @{}, &error);
        Check(result && !error && [result[@"response"][@"message"] isEqual:@"已加一"], @"按钮回调真实执行并返回封闭响应");
        Check([result[@"snapshot"][@"revision"] unsignedLongLongValue] > initialRevision.unsignedLongLongValue, @"点击及更新推进原生修订");
        Check(Action(r, @"composer", @"counter", initialRevision, @{}, &error) == nil, @"旧控件修订不能重放");
        NSDictionary *next = Snapshot(r);
        result = Action(r, @"composer", @"counter", next[@"revision"], @{}, &error);
        Check(result != nil, @"更新描述但省略 onTap 会保留原回调");
        BOOL countTwo = NO;
        for (NSDictionary *item in result[@"snapshot"][@"slots"]) if ([item[@"id"] isEqual:@"counter"]) countTwo = [item[@"text"] isEqual:@"2"];
        Check(countTwo, @"旧重放未执行，下一次真实点击只增加一次");
        result = Action(r, @"settingsToggle", @"switch", Snapshot(r)[@"revision"], @{@"value": @YES}, &error);
        Check(result && !error && [result[@"snapshot"][@"slots"] count] == 7, @"开关把自身真实布尔值传入回调并更新横幅");
        NSDictionary *current = Snapshot(r);
        for (NSDictionary *input in @[@{@"value": @1}, @{@"value": @YES, @"sessionID": @"secret"}, @{}, @{@"ownerVerified": @YES}]) {
            Check(Action(r, @"settingsToggle", @"switch", current[@"revision"], input, &error) == nil, @"开关输入拒绝整数冒充、额外上下文和缺失值");
            Check([Snapshot(r)[@"revision"] isEqual:current[@"revision"]], @"拒绝的输入不消耗合法修订");
        }
        Check(Action(r, @"composer", @"counter", current[@"revision"], @{@"text": @"聊天内容"}, &error) == nil, @"点击不得附带页面或聊天文字");
        Check(Action(r, @"settingsToggle", @"switch", @YES, @{@"value": @NO}, &error) == nil, @"修订不能用布尔值冒充数字");
        Check(Action(r, @"approval", @"switch", current[@"revision"], @{}, &error) == nil, @"不能任意选择原生接口表面");
        Check(Action(r, @"menu", @"missing", current[@"revision"], @{}, &error) == nil, @"不存在的处理器不执行");
        [r revoke]; Check([r uiSnapshot:&error] == nil && !r.isRunning, @"撤销立即使界面与回调不可用"); [r stop]; [r stop];

        for (NSString *body in @[
            @"try{ctx.ui.menus.add({id:'x',slot:'chat.more',title:'覆盖',target:'Stop'});}catch(e){}",
            @"ctx.ui.settings.addRow({id:'x',title:'越界',targetRow:'preferences'});",
            @"ctx.ui.navbar.setItem({id:'x',title:'越界',screen:'*Approval*'});",
            @"ctx.ui.overlays.set({id:'x',title:'网页',kind:'html',html:'<script/>'});",
            @"ctx.ui.composer.setItem({id:'x',title:'假进度',progress:true});",
            @"ctx.ui.composer.setItem({id:'x',title:'超进度',progress:1.1});",
            @"ctx.ui.composer.setItem({id:'x',title:'坏回调',onTap:1});",
            @"try{ctx.ui.composer.setItem({id:'x',get title(){return '读 getter';}});}catch(e){}",
            @"ctx.ui.composer.setItem({id:'x',title:'错开关',onToggle:function(){}});",
            @"for(let i=0;i<33;i++)ctx.ui.sidebar.setItem({id:'x'+i,title:'过量'});",
            @"for(let i=0;i<32;i++)ctx.ui.composer.setItem({id:'x'+i,title:'过大',text:'文'.repeat(680)});"
        ]) BadScript(body);
        for (NSString *response in @[@"{sendPrompt:'越权'}", @"{ownerVerified:true}", @"{openPanel:1}", @"Promise.resolve({sendPrompt:'越权'})", @"{get message(){return 'getter';}}"] ) {
            r = Active([NSString stringWithFormat:@"ctx.ui.composer.setItem({id:'x',title:'恶意返回',onTap:function(){return %@;}});", response]);
            Check(Action(r, @"composer", @"x", Snapshot(r)[@"revision"], @{}, &error) == nil && !r.isRunning, @"恶意同步或异步结果不能成为应用指令"); [r stop];
        }
        r = Active(@"ctx.ui.composer.setItem({id:'async',title:'异步',onTap:async function(){await Promise.resolve();return {message:'异步安全结果'};}});");
        NSDictionary *asyncSnapshot = Snapshot(r);
        NSDictionary *asyncAction = Action(r, @"composer", @"async", asyncSnapshot[@"revision"], @{}, &error);
        Check(asyncAction && !error && [asyncAction[@"response"][@"message"] isEqual:@"异步安全结果"] && r.isRunning, @"UI点击支持限时异步纯数据结果");
        [r stop];
        r = Active(@"ctx.ui.composer.setItem({id:'x',title:'超时',onTap:function(){while(true){}}});");
        Check(Action(r, @"composer", @"x", Snapshot(r)[@"revision"], @{}, &error) == nil && error.code == APPluginTimedOut && !r.isRunning, @"UI 回调忙循环沿用真实 CPU 中断预算");
        [r stop];
        r = Active(@"ctx.ui.sidebar.setItem({id:'x',title:'移除',onTap:function(){ctx.ui.sidebar.removeItem('x');}});");
        result = Action(r, @"sidebar", @"x", Snapshot(r)[@"revision"], @{}, &error);
        Check(result && [result[@"snapshot"][@"slots"] count] == 0, @"处理器可移除自己的条目，undefined 返回按无副作用响应处理");
        NSDictionary *s = Snapshot(r); NSString *encoded = JSON(s);
        Check(!APPluginValidateUISnapshot([@"{\"pluginID\":\"fake\"," stringByAppendingString:[encoded substringFromIndex:1]], s[@"pluginID"], s[@"reviewDigest"]), @"重复来源键不能绕过快照校验");
        Check(!APPluginValidateUISnapshot(encoded, @"other", s[@"reviewDigest"]), @"原生来源不能由另一插件自述替换");
        NSMutableDictionary *forged = s.mutableCopy; forged[@"revision"] = @YES;
        Check(!APPluginValidateUISnapshot(JSON(forged), s[@"pluginID"], s[@"reviewDigest"]), @"快照修订严格区分布尔值");
        forged = s.mutableCopy; forged[@"slots"] = @[@{@"surface": @"composer", @"id": @"x", @"title": @"伪造", @"hasTap": @1, @"hasToggle": @NO}];
        Check(!APPluginValidateUISnapshot(JSON(forged), s[@"pluginID"], s[@"reviewDigest"]), @"快照回调标志严格区分布尔值");
        [r stop];
        printf("插件原生界面核心：%u 项断言通过；仅合成脚本，未展示窗口或启动生产宿主。\n", checks);
    }
    return 0;
}
