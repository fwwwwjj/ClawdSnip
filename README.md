# ClawdSnip

ClawdSnip — a tiny pixel Clawd that lives in the corner of your Mac screen. Click it to snip a screenshot; it copies straight to your clipboard, paste it anywhere. Need video? Start a screen recording from its pixel menu. Want to chat? Open the built-in pixel chat window powered by your local Claude CLI.

- One-click region screenshot from a pixel pet, copied to clipboard
- Built-in screen recording (ScreenCaptureKit, saves MP4 to ~/Desktop, red pixel dot while recording)
- Built-in pixel chat window powered by your local Claude CLI, with image/file attachments
- Pixel menu on hover, draggable, remembers its spot
- Unofficial personal tool, not affiliated with Anthropic

Install: clone this repo and run ./build.sh (needs macOS + Xcode command line tools), then grant Screen Recording permission.

**Download:** [ClawdSnip v1.0.0 (.zip)](https://github.com/fwwwwjj/ClawdSnip/releases/tag/v1.0.0) — unzip, move to Applications, right-click Open first time.

![demo](demo.gif)

---

一只住在屏幕角落的像素 Clawd，顺手帮你截图到剪贴板，还能录屏。

![ClawdSnip 预览：Clawd 的各种状态和悬停菜单](docs/preview.png)

> 这是个人做的非官方小工具，与 Anthropic 无关。

## 它能做什么

- **常驻最前的小悬浮窗**：Clawd 会自己散步、吃点心、东张西望、打盹；透明的地方点击会穿透，不挡字
- **悬停展开菜单**：鼠标移上去，Clawd 害羞地跳一下，弹出像素风菜单
- **一键截图**：单击 Clawd 直接框选截图，复制到剪贴板，⌘V 粘贴到任何地方
- **录屏**：菜单 → 开始录屏，录主显示器全屏，存到 ~/Desktop；录制中 Clawd 头顶亮红点，菜单里停止
- **Claude 对话框**：菜单里点"打开对话框"，弹出悬浮小窗直接和 Claude 聊天，可以带图片和文件。用的是你本机登录的 Claude 账号，不需要 API 密钥
- **可拖动**：拖动 Clawd 换位置，会记住
- **省电**：大部分时间不刷新画面；锁屏、显示器睡眠、截图时完全停；低电量模式下只发呆和打盹

## 系统要求

- macOS（Apple 芯片和 Intel 都可以）
- Xcode 命令行工具（提供 Swift 编译器，**不需要**安装完整的 Xcode）
- 对话框需要本机有 Claude 命令行（Claude Code）：Claude 桌面版自带一份，单独安装的也可以

## 安装

整个过程在「终端」App 里完成（启动台 → 其他 → 终端，或 Spotlight 搜"终端"）。

**1. 安装命令行工具**（装过的话会提示已安装，跳过即可）

```bash
xcode-select --install
```

**2. 下载源码**

```bash
git clone https://github.com/fwwwwjj/ClawdSnip.git
cd ClawdSnip
```

> 没有 git？在本页面点绿色的 **Code → Download ZIP**，解压后在终端里 `cd` 进解压出的文件夹，然后从第 3 步继续。

**3. 编译并安装**（装到 `~/Applications/ClawdSnip.app`，大约需要一分钟）

```bash
./build.sh
```

看到 `installed: .../ClawdSnip.app` 就成功了。编译时用单核、低优先级，避免电脑发热。

**4. 打开**

```bash
open ~/Applications/ClawdSnip.app
```

Clawd 会出现在屏幕右侧，并提示"Clawd 就位 · 悬停展开"。

## 第一次使用要开的权限

| 权限 | 用来做什么 | 在哪里开 |
| --- | --- | --- |
| 屏幕录制 | 截图和录屏 | 系统设置 → 隐私与安全性 → 屏幕与系统录音 |

系统会在需要时弹窗询问，按提示打开即可。打开屏幕录制权限后如果仍然截不到其他窗口的内容，退出 ClawdSnip 再重新打开一次。

> 建议在第一次 `./build.sh` 之前先运行一次 `./setup-signing.sh`：它会生成一个只在本机用的固定签名（放在单独的钥匙串文件里，不碰登录钥匙串），以后重新编译，系统授权也不会失效。不运行的话会用临时签名，每次重新编译后系统都可能要求重新授权。如果权限列表里还留着旧的 ClawdSnip，先选中它点"−"删掉，再重新打开应用授权。

## 使用方法

| 操作 | 效果 |
| --- | --- |
| 鼠标移到 Clawd 身上 | 弹出菜单 |
| 单击 Clawd | 框选截图，复制到剪贴板 |
| 拖动 Clawd | 移动位置（会记住） |
| 截图时按 Esc | 取消 |
| 菜单 → 窗口截图 | 点选一个窗口截图 |
| 菜单 → 开始录屏 / 停止录屏 | 录主显示器全屏，存到 ~/Desktop |
| 菜单 → 打开对话框 | 弹出对话窗口；已经开着就把它叫到最前 |
| 菜单 → 退出 | 退出 ClawdSnip |

## 对话框

| 操作 | 效果 |
| --- | --- |
| 拖标题栏 | 移动窗口 |
| 拖四边、四角或右下角的手柄 | 调整大小（最小 320×300） |
| Enter | 发送 |
| Shift+Enter | 换行 |
| 输入框左边的 ＋ | 选图片或文件，随下一条消息发出 |
| 把文件、图片拖进窗口 | 同上 |
| ⌘V | 剪贴板里是图片（比如刚截的图）或复制的文件，就当附件加上；是文字就照常粘贴 |
| Esc，或回复时点发送键 | 停止回复 |
| 右上角的垃圾桶 | 清空对话和上下文 |
| ✕ 或 ⌘W | 关闭窗口（对话还在，再打开接着聊） |

窗口的位置和大小会记住。

**发图片和文件。** 加进来的附件先排在输入框上方（点 ✕ 可以拿掉），和下一条消息一起发出；只发附件、不写字也可以。一条消息最多带 10 个。

| 类型 | 说明 |
| --- | --- |
| 图片 | PNG、JPEG、GIF、WebP、HEIC 等。长边超过 2000 像素的会先缩小再发 |
| PDF | 最大 10 MB、100 页；有密码保护的读不了 |
| 文本和代码 | 任何内容是文字的文件（txt、md、csv、各种源代码……），最大 256 KB；UTF-8 和 GB18030 等常见编码都认 |
| Word 文档 | docx、doc、rtf、odt：取出里面的文字发送（不含图片和版式） |

Excel、PowerPoint、压缩包这些发不了，先导出成 PDF 或 CSV 再发。文件在加进来的时候就读好了，之后原文件挪走、改动都不影响已经加上的那份。

**第一次使用要登录一次。** 对话框通过本机的 Claude 命令行和 Claude 对话，它需要用你的 Claude 账号登录。没登录时，发出消息后会看到提示和一个"去登录"按钮：点它会打开终端运行官方的登录流程，按提示在浏览器里完成，再回到对话框点"重试"。通常只需要登录这一次。

几点说明：

- 对话走的是你 Claude 账号的订阅额度，不产生 API 费用
- 这里是纯聊天：没有给 Claude 任何工具，它不能自己去读你电脑上的文件、运行代码或上网；要给它看什么，用附件发过去
- 回复按纯文本显示，不渲染 Markdown
- 每条消息会启动一次命令行，回复完就退出，所以发出后要稍等一下才开始出字
- 对话记录由命令行保存在 `~/.claude/projects/` 下；"清空"只是让对话框从头开始，不会删除这些记录
- 命令行装在不常见的位置时，可以指定路径：`defaults write local.fwj.ClawdSnip claudePath /你的/claude`

## 开机自动启动

系统设置 → 通用 → 登录项与扩展 → 在"登录时打开"下点"＋"，选择个人文件夹里"应用程序"中的 ClawdSnip。

## 更新到新版本

```bash
cd ClawdSnip
git pull
./build.sh
```

## 卸载

先在菜单里点"退出"，然后在终端运行：

```bash
rm -rf ~/Applications/ClawdSnip.app
```

想同时清掉记住的位置（包括对话框的位置和大小）和设置：

```bash
defaults delete local.fwj.ClawdSnip
```

最后到系统设置的"屏幕与系统录音"列表里把 ClawdSnip 删掉。

## 自己动手改

代码只有两个文件：`main.swift`（Clawd、菜单、截图、录屏）和 `chat.swift`（对话框）。

- **加菜单功能**：改最上面的 `buildMenu()`，往数组里加一个 `MenuItem`
- **调散步范围 / 动画帧率**：改 `walkSlack` / `tickHz`
- **给对话框换一个服务**：在 `chat.swift` 里写一个实现 `ChatBackend` 协议的类，再把 `ChatController` 里的 `backend` 换成它
- **重新生成预览图**：`~/Applications/ClawdSnip.app/Contents/MacOS/ClawdSnip --render-preview docs/preview.png`

改完重新运行 `./build.sh` 即可。
