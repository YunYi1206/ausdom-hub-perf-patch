# ausdom-hub-perf-patch

修复阿斯盾 G03 V2 Pro 驱动「性能设置」页面打不开。

## 下载

**[点这里下载最新版 zip](https://github.com/YunYi1206/ausdom-hub-perf-patch/releases/latest)**

解压后双击 `apply.bat` 安装，`restore.bat` 还原。

> 页面右上角绿色 `Code` 按钮 → `Download ZIP` 也能下，但推荐用上面 Release 里的包，版本固定、不会跟 main 分支混在一起。

## 问题

阿斯盾 HUB 驱动（V1.6.7）左侧有「性能设置」这一项，但点进去是空白的，一张卡片都没有。原因是这个页面依赖官方那套设备配置读取链路，只要读不到配置就直接整块不渲染，也没有任何报错。

顺手测了下，鼠标本身是正常的，CompX 那套 HID 指令一直能通。所以这里绕过官方页面，在原来的空白位置直接画一个等价的面板，数据自己从 HID 读。

## 效果

![性能设置页](screenshots/perf-page.png)

![整体效果](screenshots/overview.png)

补出来的十项：轮询率、传感器模式（LP / HP / Corded）、LOD、休眠时间、火力全开、移动时关灯、轨迹同步、偏移修正、角度吸附、按键去抖。

另外顺手修了按键设置里的一个限制：官方把「组合键必须至少选一个修饰键」写死在代码里，所以按键没法直接设成单键，一直提示"请选择快捷方式"。脚本会把这个校验改成「只要有主键就放行」——之后在组合键里不选 Ctrl/Shift/Alt/Win、只填一个键，存下去就是纯单键。

## 用法

1. 装官方驱动，版本 **V1.6.7**，装完先打开一次，确认鼠标能被识别（先走有线，别用接收器）
2. 关掉驱动
3. 双击 `apply.bat`，会弹 UAC，点「是」
4. 等它解包完成（350MB 左右，一般 10 秒内）
5. 重新打开驱动，左侧「性能设置」就有了

如果自动找不到安装目录，可以手动指定：

```powershell
.\apply.ps1 -InstallDir "C:\Program Files\AUSDOM Hub"
```

## 还原

双击 `restore.bat`，会把 `app.asar.bak` 换回来，删掉解包出来的 `app` 目录，驱动回到官方原版。

## 支持范围

- 驱动版本：V1.6.7（其他版本没测过，`dist/index.html` 结构不一样的话会直接报错退出，不会写坏东西）
- 系统：Windows 10 / 11，64 位、32 位、ARM64 都可以——脚本只做文件层面的解包和注入，跟程序架构无关
- 设备：AUSDOM G03 V2 Pro

## 原理

驱动是 Electron 应用。安装目录里的 `resources/app.asar` 是打包后的前端代码，Electron 会优先加载它，所以直接放一个 `resources/app` 目录是不会生效的。

脚本做的事：

1. 把 `app.asar` 改名成 `app.asar.bak`（备份，不删）
2. 把原来的 `resources/app` 目录挪开——官方在这里放了语音 SDK、驱动包和音效样本，这些文件不在 asar 里，删掉驱动就起不来
3. 用纯 PowerShell 解析 asar 格式，解包到 `resources/app`
   - asar 就是个头 + JSON 目录表 + 连续的数据块，不需要 Node 或 npm
   - 标了 `unpacked` 的原生模块从 `app.asar.unpacked` 里取回来
4. 把第 2 步挪开的官方文件原样补回去
5. 把「组合键必须带修饰键」的校验改成可以留空，让按键能直接存成单键
6. 在 `dist/index.html` 的 `</body>` 前插一行 `<script>`，加载 `ausdom-perf-patch.js`
7. 把补丁脚本放进 `dist/`

补丁脚本里用 `require('node-hid')` 直接跟鼠标通信，官方主进程本来就是 `nodeIntegration: true`，所以渲染进程能直接 require。读写失败时静默退出，不影响驱动其他功能。

## 注意

- 这是非官方补丁，跟阿斯盾没有关系。
- 只在 G03 V2 Pro + V1.6.7 上实际跑通过。阿斯盾其他型号（比如 G03、A3 系列）大概率是同一套方案，但没设备验证，地址表不一样就调不动，试之前先备份。
- 只在 V1.6.7 上验证过。驱动升级后需要重新跑一次 `apply.bat`（升级会把 `app.asar` 装回来）。
- 无线接收器模式下，驱动有时候识别成 “AUSDOM Nona Receiver”，左侧菜单可能不出现。这是官方的问题，插线就好了。
- 打补丁前建议先备份一份安装目录，虽然脚本只做改名和新增文件，不动原始 `app.asar`。

## 许可

补丁脚本以 MIT 发布。仓库里不含任何阿斯盾官方的文件或二进制，官方的 `app.asar` 需要你自己安装驱动获得。
