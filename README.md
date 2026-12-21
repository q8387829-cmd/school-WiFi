# 校园网连接正式版 v2.1.1

最新正式版：**v2.1.1**，GitHub 发布日期：2026-12-21。

面向 Windows 的 Dr.COM 校园网认证与自动重连助手，提供连接状态、账号设置、恢复倒计时、网络诊断和托盘入口。当前适配学校认证服务 `10.10.102.50`，其他学校需要另行适配。

## 下载与使用

- [最新正式版与下载附件](https://github.com/q8387829-cmd/school-WiFi/releases/latest)
- [下载 v2.1.1 完整 ZIP](https://github.com/q8387829-cmd/school-WiFi/releases/download/v2.1.1/school-WiFi-v2.1.1-windows-x64.zip)
- [下载 ZIP 的 SHA-256 校验文件](https://github.com/q8387829-cmd/school-WiFi/releases/download/v2.1.1/school-WiFi-v2.1.1-windows-x64.zip.sha256)

1. 下载完整 ZIP 并解压到当前用户可写、准备长期保留的位置，保持目录层级完整。
2. 在 `校园网连接正式版v2` 文件夹内运行 `check-release.cmd` 检查依赖与文件。
3. 双击 `打开校园网助手.cmd`，在“账号与设置”填写自己的账号、运营商与密码。
4. 按需启用自动监测与开机启动；切换前先退出旧版。

已有账号并启用“打开助手时自动监测”时，程序可能自动提交校园网认证。关闭窗口会驻留托盘，彻底退出请使用托盘菜单。

## 运行条件

Windows 10/11 x64、Windows PowerShell 5.1、.NET Framework 4.8+、Windows 脚本宿主，以及 [Microsoft Edge WebView2 Evergreen Runtime x64](https://developer.microsoft.com/microsoft-edge/webview2/)。不需要 Node.js、Python 或开发工具链。

这是需要完整解压并满足系统依赖的目录发行。包内 WebView2 SDK DLL 不能替代浏览器运行库。

## v2.1.1 的主要变化

- 修复开机后 Dr.COM 明确返回空会话时未触发自动重连的问题。会话数据矛盾或含维护提示时继续复查。
- 收到系统唤醒或检测到时间断层后等待 4 秒，使用最新网卡和路由复查。若会话已恢复，则跳过重复登录。
- 细化认证失败分类和日志。临时校验失败进入重试流程，并与未分类拒绝共享冷却计数。
- 修复连续拖动窗口边框时 WebView2 背景闪黑。WebGL 画布在同一帧内调整尺寸并完成绘制。

## 仓库与文档

完整发行目录位于 [校园网连接正式版v2](<校园网连接正式版v2/>)，与下载包中的目录内容一致；旧版本保留在 Git 提交历史中。

- [完整使用说明](<校园网连接正式版v2/docs/使用说明.md>)
- [升级、迁移与回退](<校园网连接正式版v2/docs/迁移说明.md>)
- [更新说明](<校园网连接正式版v2/docs/更新说明.md>)
- [发行结构、依赖和二进制来源](<校园网连接正式版v2/docs/发行与验证.md>)
- [已有验证记录与真实网络验证边界](<校园网连接正式版v2/docs/验证记录.md>)

原生宿主和进程查询 DLL 沿用已有二进制，未重新编译、未带发布者数字签名；本仓库未包含其 C# 原始源码。可审查和修改随包提供的 PowerShell 与 Web 界面源码，完整原生宿主无法仅凭本包重现构建。

## 个人数据

仓库与下载包不包含个人账号、密码、令牌、运行日志或浏览器缓存。自己的账号记录和设置保存在本机 `app/data/`，浏览器状态保存在 `app/CampusNetwork-Lens/state/`，这两个目录均已通过 `.gitignore` 排除，请勿强制加入版本控制或手动上传。

密码使用 Windows DPAPI 在本机加密保存，账号字段仍是普通文本；学校认证接口使用 HTTP，本机加密不会改变请求的传输方式。
