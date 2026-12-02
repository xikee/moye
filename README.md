# moye

一个借鉴 Typora 使用方式的 macOS Markdown 编辑器。原生 AppKit 窗口与菜单，WKWebView 内嵌 Milkdown 编辑器，运行时无需 Node.js、账户或服务器。

![moye 浅色界面](docs/preview-light.png)

![moye 深色界面](docs/preview-dark.png)

## 打开应用

构建产物：`build/moye.app`。双击即可启动，也可以把它拖入“应用程序”。当前构建适用于 Apple Silicon，要求 macOS 13 或更高版本。

## 功能

- Markdown 即时渲染，标题、列表、任务清单、引用、链接、图片、表格、代码高亮与数学公式。
- 源码模式使用 CodeMirror，支持语法高亮与行号。仅查看另一模式会保留撤销历史；另一模式修改内容后，重新建立目标编辑器的撤销基线，避免撤销时覆盖新内容。
- 文档大纲、文件夹内 Markdown 文件列表、最近打开文件。右键点击文件行，选择「在 Finder 中显示」可直接定位文件。
- 原生打开、保存、另存为，UTF-8 编码，原子写入；检测磁盘上的外部修改。
- 原生多标签编辑。连续打开文件或在打开面板中多选，每篇占一个标签，重复打开会选中已有标签。切换标签保留编辑位置和撤销历史，关闭有修改的标签时提醒保存。
- 「阅读」锁定正文和源码，支持选字、复制、查找、空格翻页和单击链接。点「编辑」继续写作。字号调整也会放大大纲和状态栏。
- 默认使用暖色配色：浅色为米白，深色为暖炭灰，搭配陶土橙点缀。未手动选过时，启动时跟随系统的明暗设置；手动切换后记住选择。
- 文档查找、字数和阅读时间、专注模式、打字机模式。
- 导出 HTML、分页 PDF，以及系统打印。HTML 会内嵌源文档目录内的相对图片，公式通过静态 MathML 离线排版。
- 支持从 Finder 的“打开方式”打开 `.md`、`.markdown` 和 `.mdown`。

打开的标签和草稿保存在 `~/Library/Application Support/MoYe/tabs.json`，升级时会读取旧版 `draft.json`。暂存不会自动覆盖原始 Markdown 文件，请使用 ⌘S 保存。重启时，已保存文件读取最新磁盘内容；未保存编辑保留草稿及原保存基线，以便保存时检测外部修改。原文件不可读的干净快照会恢复为未命名位置的文档。恢复完成前暂停文档操作，避免初始空状态覆盖草稿；选择“不保存”会同步恢复正文、源码和撤销基线。保存时若原文件已删除或无法读取，也需要明确确认后才能覆盖或重建。退出应用时逐篇确认未保存修改，下次启动会恢复仍打开的标签。

本地插入的图片会以 data URL 嵌入 Markdown，保证文件复制后仍可显示；每张图片上限 10 MB。相对图片路径从文档所在文件夹解析，不读取该文件夹之外的路径。远程图片需要网络。文档达到 20 MiB 时，打开及首次保存到该容量会提醒排版可能变慢，确认后仍可继续，避免保存的文档无法重新打开。

在正文模式中，按住 **⌘** 点按 `[接口说明](./api.md)` 会在 moye 打开另一篇笔记；点按 `[设计稿](./assets/design.pdf)` 会用系统默认 PDF 阅读器打开，当前笔记保持不变。普通点按仍用于编辑。请先保存当前文档：本地链接以它所在的目录为起点，支持该目录及子目录中的 `.md`、`.markdown`、`.mdown` 和 `.pdf`，文件名含空格可写成 `%20`。同一篇文档内可用 `[安装](#安装)` 跳到标题，再点「返回原位置」继续阅读。跨文档暂不支持标题锚点、绝对路径或 `file://`。

## 快捷键

| 操作 | 快捷键 |
| --- | --- |
| 新建标签 / 打开文件（可多选） | ⌘T 或 ⌘N / ⌘O |
| 关闭当前标签 | ⌘W |
| 打开文件夹 | ⌘⇧O |
| 保存 / 另存为 | ⌘S / ⌘⇧S |
| 源码与即时渲染切换 | ⌘/ |
| 查找 / 下一处 | ⌘F / ⌘G |
| 粗体 / 斜体 / 链接 | ⌘B / ⌘I / ⌘K |
| 切换侧边栏 | ⌘⇧L |
| 专注模式 | ⌘⇧F |
| 字体缩放 / 还原 | ⌘+、⌘− / ⌘0 |
| 打印 | ⌘P |

输入 `/` 可打开块插入菜单，选中文字可使用浮动格式工具栏。

## 开发与构建

依赖 Node.js 22 LTS 或 24 LTS、npm 与 Xcode Command Line Tools；无需完整 Xcode。

```sh
npm install
npm run build
open "build/moye.app"
```

`npm run dev` 只预览 Web 编辑界面；原生文件读写、文件夹与菜单功能需要运行 `.app`。

```sh
npm test
npm run test:native
check_dir=$(mktemp -d "$PWD/build/reader-qa.XXXXXX")
MOYE_READER_QA_ROOT="$PWD" MOYE_SMOKE_RESULT="$check_dir/result.json" "build/moye.app/Contents/MacOS/MoYe" --smoke-test
```

集成检查在真实的 macOS WKWebView 中验证编辑器初始化、离线资源、大纲、原文保留、源码与正文编辑、模式切换、原生保存、HTML 导出及单页与多页 PDF。测试模式不读写用户草稿。

源码结构：`native/` 负责窗口、文件、草稿和系统集成；`src/` 负责编辑交互；`scripts/` 负责生成应用与图标。修改应用图标后，将构建生成的 `build/AppIcon.iconset/icon_128x128.png` 同步到 `public/moye-mark.png`，作为侧边栏和帮助窗口的标志。每个原生标签拥有独立的编辑器、文档状态和本地资源目录。

[Typora 对比与定向重构依据](docs/TYPORA-ASSESSMENT.md)记录了 craft-anything 的实际检查结果、选型结论、改进范围及兼容性边界；[验证记录](docs/TESTING.md)列出当前自动检查覆盖。

构建使用本地 ad-hoc 签名，尚未使用 Apple Developer ID 签名或公证；跨设备分发前需要补充正式签名。若要构建 Intel 版本，可在对应机器将脚本目标改为 `x86_64-apple-macosx13.0`。

## 开源组件

编辑引擎来自 [Milkdown](https://github.com/Milkdown/milkdown)、[ProseMirror](https://github.com/ProseMirror/prosemirror) 和 [CodeMirror](https://github.com/codemirror/dev)，图标来自 [Lucide](https://github.com/lucide-icons/lucide)，公式排版来自 [KaTeX](https://github.com/KaTeX/KaTeX)。对应许可证随应用放在 `Contents/Resources/ThirdPartyNotices.txt`。
