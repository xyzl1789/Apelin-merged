extension BuiltInSkills {
    static let createPlugin = SkillDocument(
        name: "apelin-create-plugin",
        description: "创建、修改、调试或热重载 Apelin 的 JS 插件。涵盖工具、钩子、聊天卡片、HTML 面板、界面插槽、原生授权、桌宠动作和后台服务。兼容 luros-create-plugin。",
        body: """
        # 开发 JS 插件

        先确认用户要在哪个页面触发什么操作。修改已有插件时先读清单和入口，保留 ID、设置键与旧数据。后端运行于独立 JS 宿主，没有浏览器 DOM。面板使用应用内 WebView，两者通过消息通信。

        ## 1. 插件目录
        在当前项目下建立独立目录，根目录放 manifest.json 和 backend.js，可选面板放 ui/index.html。用稳定的小写反向域名作为 ID。以下清单配合下一节代码可展示一张结果卡，省略面板时也删去 ui 字段。

        ```json
        {"schemaVersion":1,"id":"local.xyzl.counter","name":"计数器","version":"1.0.0","main":"backend.js","ui":{"entry":"ui/index.html","title":"计数器"}}
        ```

        多语言名称和说明用 localizedNames、localizedDescriptions。需要全屏时设置 ui.presentation 为 fullScreen。面板资源使用相对路径，和入口一起放在插件目录中。不要把运行时绝对路径、凭据或用户数据放进分发包。

        ## 2. 入口与生命周期
        backend.js 使用 CommonJS。activate(ctx) 注册本次实例的工具和回调。deactivate() 清理已创建的定时器及订阅，避免热重载后重复触发。

        ```js
        module.exports = {
          activate(ctx) {
            let count = 0;
            ctx.tools.register({
              name: 'count_once', description: '计数加一并展示结果',
              parameters: {type:'object', properties:{}, additionalProperties:false},
              handler() {
                const value = String(++count);
                return {text:'当前计数 '+value, card:{title:'计数器', height:110,
                  html:'<p>本次启动已计数</p><strong>'+value+'</strong>'}};
              }
            });
            ctx.ui.onMessage((method) => {
              if (method === 'read') return {count};
              throw new Error('未知面板操作');
            });
          },
          deactivate() {}
        };
        ```

        ## 3. 界面插槽
        优先使用声明式 API。以插件内唯一的 id 注册，更新时复用相同 id。导航栏用 ctx.ui.navbar.setItem，输入栏用 ctx.ui.composer.setItem，侧栏用 ctx.ui.sidebar.setItem。横幅用 ctx.ui.banners.set，菜单用 ctx.ui.menus.add，设置用 ctx.ui.settings.addRow，浮层用 ctx.ui.overlays.set。按钮返回 {openPanel:true} 可请求打开面板。保留可读标题，适配深浅色与动态字体，不遮挡发送、停止或审批控件。只为用户要求的界面注册动作。

        ## 4. 原生能力
        常规卡片、面板和插槽无需申请 native。确有原生交互需求时说明用途，在 capabilities 中声明所需能力，让用户在插件详情确认。处理拒绝、撤销、页面消失和重新加载。只管理插件自己的视图与资源，避免跨实例缓存句柄。不得替用户处理审批。

        ## 5. 工具、钩子、桌宠与后台
        工具必须有清楚的用途与输入结构。返回字符串或 {text,isError,card}。卡片需要非空 html，可带 title、height、panelId。高度限制在 96 到 420 点。卡片展示离线 HTML 与内联样式，动态文本先转义。需要脚本和消息交互时用「打开」进入面板。不要依赖历史消息回放再次执行插件。
        ctx.hooks.on 可注册 PreToolUse、PostToolUse、BeforePrompt、AfterTurn。只有工具和 PostToolUse 的 card 会生成聊天卡片。钩子数据按本次批准的输入提供，后置附注不覆盖真实输出。调用和钩子分别按次审批，拒绝后不要自动重试。避免把大文件或敏感值放进事件。
        用 ctx.pet.registerAction({id,title,icon,handler}) 注册桌宠动作，返回简短结果，必要时用 ctx.pet.showBubble。不要自动开启桌宠。用 ctx.storage 保存非敏感状态，ctx.config 读取设置。用 ctx.service.setInterval 和 clearInterval 配对维护定时器，网络操作设置超时及错误提示，避免重复请求。用 ctx.log.info、warn、error 记录阶段与错误类别，不记录凭据和完整用户输入。

        ## 6. HTML 面板
        ui/index.html 示例。桥接对象沿用 window.luros，invoke 将方法和参数交给后端 ctx.ui.onMessage。面板里不要使用 Node 模块或依赖远程脚本。

        ```html
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{font:17px -apple-system;background:var(--luros-bg);color:var(--luros-fg)}button{min-height:44px}</style>
        <button id="refresh">刷新</button> <output id="value" aria-live="polite"></output>
        <script>
        document.getElementById('refresh').onclick = async function () {
          const out = document.getElementById('value');
          try { out.textContent = String((await window.luros.invoke('read', {})).count); }
          catch (error) { out.textContent = '读取失败，请检查插件是否已启用'; }
        };
        </script>
        ```

        ## 7. 调试与热重载
        1. 校验清单、JS 语法、入口和相对资源，检查每个注册名仅出现一次。通过设置中的插件管理导入目录或 ZIP，确认名称、版本和授权范围，再由用户启用。
        2. 对已安装的副本进行热重载。修改的是项目源目录时先重新导入更新，再从插件详情点热重载。可用面板 API window.luros.reload() 重载本插件，window.luros.getLogs(window.luros.plugin.id, 40) 查看最近日志。不要假设存在额外的插件开关工具。
        3. 发送一条新消息刷新工具目录，按界面批准一次计数操作。核对结果卡只出现一次，打开面板并刷新应看到相同计数。声明 ui 后仍没有入口时检查插件启用状态、清单路径与激活日志。
        4. 关闭插件检查插槽与动作消失。重启后核对旧回调失效、计时器不叠加和预期的持久化行为。只报告实际测过的结果。
        """
    )
}
