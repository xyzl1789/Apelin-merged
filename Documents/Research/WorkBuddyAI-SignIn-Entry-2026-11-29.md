# WorkBuddy AI 第三方登录入口排查

## 范围与结论强度

时间：2026-11-29（Asia/Shanghai）。以下仅描述本机当前网络、无账号凭据的公开请求，不代表所有地区、客户端版本或账号的结果。

- **已观察**：底层官方登录表单仍包含 `social-google` 和 `social-github`，因此不能声称官方已移除 Google/GitHub 授权能力。
- **已观察**：国际版官网的外层登录组件会请求入口策略，在 `enable_oneid_only_login` 为真时添加样式，隐藏第三方按钮所在的容器并切到邮箱页签。
- **已观察**：同一个公开策略接口，用依赖当前的 WorkBuddy User-Agent 和 iOS Safari User-Agent 请求，两次业务响应均成功，字段均为真。
- **已观察**：按当前依赖申请的临时授权页是官网 `/login`，`platform=workbuddy-ai`；加载的入口脚本与普通官网登录页相同，运行时国际版标记为真。
- **推断**：当前官网路径足以解释用户遇到的“仅 OneID”。这不是完整登录验收，也没有证明所有官方客户端都只能 OneID。
- **未知**：仍显示第三方入口的官方客户端/网页的版本、入口及实际策略响应；第三方授权端到端是否仍能成功。

之前将此概括为“服务端策略，所以没有第三方登录”过强。准确描述是：**当前公开接口下发仅 OneID 标志，外层网页据此隐藏仍存在的底层按钮；其他官方入口是否不同尚无成功对照。**

## 可复查证据

### 1. 官网与客户端申请的入口

官网脚本生成的登录路径：`https://www.workbuddy.ai/login`，携带 `platform=website`、`state=2`、`product=workbuddy` 及返回地址。

当前依赖向 `https://www.workbuddy.ai/v2/plugin/auth/state?platform=workbuddy-ai` 发送一次无凭据 POST，得到业务成功和官网 `/login?platform=workbuddy-ai&state=…`。未保存临时 state、完整授权链接或 Cookie；没有轮询账号/令牌，也没有提交登录。

两条路径均加载：

- 基础目录：`https://download.codebuddy.ai/web/login/1732db9bf3f50ed3614bd5969b129bfa756117b6/assets/`
- 入口脚本：`index-CCDW370r.js`
- 入口脚本 SHA-256：`25fa76284c709eb37841aa2dead963246046ecaddcde161693d3deda0f2c1ed3`
- HTML 运行时标记：`IS_INTERNATIONAL_EDITION = 'true'`。

### 2. 外层组件与入口策略

国际登录组件 `index-B6kShXy8.js`：

- SHA-256：`1529d110520c3596440369c1566a931bf670783c32849829cd97ad430fc05832`。
- 从 `index-BJ3ogXbF.js` 导入入口策略函数，读取 `enable_oneid_only_login`；布尔 true、字符串 true、数字 1 和字符串 1 都视为开启。
- 开启时向同源 iframe 插入 `oneid-only-login-style`，隐藏 `.login-tabs`、`#account-tab`、`#kc-social-providers`、`#kc-social-providers-login` 和注册容器，并切到 email 页签。
- 策略获取失败时回退为非仅 OneID。没有模拟策略失败或修改该行为。
- iframe 地址构造带 `client_id=console`、`response_type=code`、`v=2210`、`product=workbuddy`；仅 OneID 时另带 `tab=email`。

API 模块 `index-BJ3ogXbF.js`：

- SHA-256：`005d2aa9913c6ea1476c7b447321f5626aa27ad34330fa85c496271b8128bf58`。
- 入口策略为 GET `/v2/plugin/login/entry-policy`，前端超时 3000 毫秒；该调用自身不传 platform、version 或 loginSessionId。

只读请求 `https://www.workbuddy.ai/v2/plugin/login/entry-policy`：HTTP 200，业务 code 为 0，`data.enable_oneid_only_login` 为 true。请求不带账号凭据或 Cookie，先用 `WorkBuddy/5.5.6`，再只改 User-Agent 为 iOS 16.3.1 Safari，结果一致。这两次检查不是持续性或跨区域测试。

### 3. 底层表单

使用官方组件的公开 OIDC 表单参数，返回地址指向同源 `/login/select`，读取未登录页面，不点击任何第三方按钮。返回 HTTP 200，HTML 同时包含 `social-google`、`social-github` 及其登录/注册文案，容器 ID 与外层隐藏规则相符。

该检查仅证明表单和按钮存在，不证明第三方授权业务可用；底层表单也不是本地客户端应绕过入口策略使用的替代入口。动态表单字节及其会话参数未保存。

## 尚需验收与边界

1. 取得一个当前确实显示第三方按钮的官方成功对照，记录客户端版本/网址、未登录状态及完整跳转的结构；敏感查询值不入库。
2. 对照其入口、策略响应和登录组件，逐项改变变量，不能先改 platform、版本号或域名后宣布修复。
3. 使用新构建在设备上验证 Google/GitHub 实际可见和授权完成，再分别核对首账号与第二账号身份。
4. 本轮只做公开请求及静态脚本分析；没有观察真实浏览器渲染，没有执行账号登录，没有修改应用授权逻辑，也没有构建或安装新包。
5. 不修改官方 DOM、不屏蔽策略接口、不伪造策略响应、不拼接旧入口来强制恢复按钮。
