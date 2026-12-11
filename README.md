# 墨读 ModuReader

一款用 Swift 编写的 iOS EPUB 阅读器（仅 iPhone）。**阅读渲染默认使用 Readium，可选 foliate-js**，
导入时的元数据解析优先走 Readium，EPUBKit 只做兜底：

| 用途 | 依赖 | 说明 |
|---|---|---|
| 阅读渲染（默认） | [readium/swift-toolkit](https://github.com/readium/swift-toolkit) `3.11.1`（~560★，BSD-3） | 分页、字体、主题、目录、阅读位置全由 Readium 的 `EPUBNavigatorViewController` 承担 |
| 阅读渲染（可选） | [johnfactotum/foliate-js](https://github.com/johnfactotum/foliate-js)（MIT）+ [zip.js](https://github.com/gildas-lormeau/zip.js)（BSD-3） | WKWebView 里按需解压 EPUB，支持 Range 读取；见下文「双引擎」 |
| 导入解析 | 同上（`PublicationOpener`） + [witekbobrowski/EPUBKit](https://github.com/witekbobrowski/EPUBKit) `0.4.0`（~320★，MIT） | 元数据/封面优先用 Readium（与阅读同源），EPUBKit 仅作兜底 |

> 导入的原则是**先落盘、后解析**：文件复制进书库就算导入成功，
> 元数据读不出来只影响书名和封面，绝不让「解析失败」挡住这本书。
> 早期版本要求 EPUBKit 解析必须先成功，而它要求 `spine@toc` 且能找到 NCX/NAV，
> 大量正常 EPUB 3 会解析失败，表现就是「选了文件却打不开」。

## 功能

- **本地添加**：书架页 `+` 按钮调起系统文件选择器，支持一次多选
- **通过分享添加**：系统分享面板中出现「导入到墨读」，文件先落 App Group 共享目录，主 App 下次启动自动入库
- **其它入口**：`文件` App / 邮件 / 微信「用其他应用打开」直接交给本 App；`modu://import?path=<url>` URL Scheme
- 阅读：分页 / 滚动两种阅读方式，分页下可选「平移 / 仿真」翻页效果（仿真翻页模拟纸张卷起，Readium 与 Foliate 共用原生截屏动画），主题（白天 / 羊皮纸 / 夜间）、字号、行距、段间距、上 / 下 / 左右页边距、字体、两端对齐、书籍自带排版开关
- **双引擎**：设置里可切换 Readium（默认）/ Foliate；Foliate 用 Range 按需读取压缩包，
  大文件更省内存，且「原书版式」下不往书里注入任何 CSS（见下文「双引擎」）
- **全屏阅读**：阅读页隐藏状态栏与 Home 指示条，正文不避让安全区、铺满整屏；悬浮工具栏 3 秒后自动让位，点屏幕中部随时呼出
- 可折叠目录（按章节层级展开 / 收起）、目录跳转、阅读进度自动记忆（用 Readium `Locator` 精确到章内位置）
- **字体管理**：导入 `.ttf / .otf / .ttc` 自定义字体，分别设置「全局字体」与「阅读字体」；全局字体作用于软件界面，阅读字体通过 `@font-face` 注入两套阅读引擎
- 封面提取、书库搜索、排序（最近 / 添加时间 / 书名 / 作者）、网格 / 列表切换
- 去重导入（EPUB identifier 或同名同大小文件）
- **Liquid Glass 视觉**：书架/设置/阅读页统一使用玻璃卡片与悬浮玻璃胶囊工具栏；
  最低系统已抬到 iOS 27，玻璃统一走系统原生 `glassEffect`（`Reader/UI/LiquidGlass.swift`）

## 翻页效果

外观面板「翻页」提供两种分页效果：

- **平移**：保持原来的行为。Readium 用 `DirectionalNavigationAdapter` + 自带滚动视图翻页，Foliate 在 `shell.js` 里调用 `view.goRight()` / `view.goLeft()`。
- **仿真**：翻页前先用 `PageCurlAnimator` 截下当前页面，让引擎瞬时切页，再用 Core Animation 的 `pageCurl` 转场把截图卷走，露出新页面。

选择「滚动阅读（不分页）」时没有翻页动作，仿真效果自动不生效。仿真翻页只在分页模式下接管手势：Readium 会关掉内部翻页滚动视图的 pan，Foliate 会在 iframe 的捕获阶段拦下横向滑动，避免引擎和原生各翻一次。

## 字体管理

设置页「字体管理」支持导入 `.ttf / .otf / .ttc` 字体，并分成两类：

- **全局字体**：用于书架、设置、工具栏等软件界面。通过 SwiftUI 的 `appFontName` 环境与统一的
  `.appFont()` 修饰符应用；未选时使用系统字体。
- **阅读字体**：只用于书里的正文。Readium 通过 `Configuration.fontFamilyDeclarations` 注入
  `@font-face`，Foliate 把字体文件挂在本地 HTTP 服务的 `/fonts/` 下、把 `@font-face` 拼进正文 CSS。

字体文件保存在 `<container>/Library/Fonts/`，同目录的 `fonts.json` 记录字体族名、PostScript 名和显示名；
启动时会重新注册字体并校验失效的选择。打开「使用书籍自带排版」时不会向书里注入自定义字体。

## 构建环境：必须使用 macOS

**`xcodegen generate` 与 `xcodebuild` 都只能在 macOS 上运行**，虚拟机绕不过去：

| 方案 | 能否跑 xcodegen | 能否编译 iOS App | 说明 |
|---|---|---|---|
| Windows + 虚拟机装 macOS | ⚠️ 理论可行 | ❌（Apple Silicon 宿主除外） | 在 Intel/AMD 的 Windows 上装 macOS 虚拟机，违反 Apple EULA；而且没有 Metal 直通，Xcode 与模拟器基本不可用 |
| Linux + Docker `xcodegen` | ✅ 可以 | ❌ | 有社区维护的 xcodegen Linux 镜像，但只能生成 `.xcodeproj`，无法编译、无法签名 |
| 真实 Mac / Mac 租赁（MacStadium、MacinCloud） | ✅ | ✅ | 唯一完整可用的路径 |
| GitHub Actions `macos-15` runner | ✅ | ✅ | 免费额度 2000 分钟/月，最省事 |

所以本仓库采用「**Windows 上写代码 + 离线静态校验 → Mac/CI 上生成工程并编译**」的方式。

### Windows 上能做的校验

```bash
python tools/check_project.py            # 校验 project.yml
python tools/check_project.py --verbose  # 打印全部通过项
python tools/test_check_project.py       # 校验器自测（需 PyYAML，可选）
```

`check_project.py` 复刻了 XcodeGen 对 `project.yml` 的主要校验（源目录存在性、excludes 命中、
包/target 依赖合法性、entitlements 与 App Group、`NSExtensionActivationRule` 括号平衡、
PrincipalClass 对应类是否存在、bundle id 前缀一致性）。当前结果：**38 项通过，0 警告，0 失败**。

> 注意：它不生成 `.xcodeproj`，也不替代编译。

### 没有 Mac 时怎么拿到编译反馈

`.github/workflows/build-ios-unsigned.yml` 在 GitHub 的 `xcode-27`（macOS 27 + Xcode 27）runner 上跑
`xcodegen generate` → `xcodebuild build`（不签名），并把编译错误写进 Actions 的
Job Summary、上传 `build.log` 和打包好的未签名 IPA。

工程最低系统是 iOS 27，构建需要 iOS 27 SDK，也就是 Xcode 27：更老的 Xcode 会直接报
「deployment target 27.0 超出支持的版本范围」。

push 到 GitHub 后到 Actions 页面看结果即可；公开仓库不消耗额度。

### 在 Mac 上生成工程

```bash
brew install xcodegen
cd Reader                # 本仓库根目录
xcodegen generate        # 产出 Reader.xcodeproj
open Reader.xcodeproj
```

在 Xcode 里：

1. 选中 `Reader` 和 `ShareExtension` 两个 target → Signing & Capabilities →
   勾选 **Automatically manage signing** 并选择你的 **Team**。
2. 确认两个 target 的 **App Groups** capability 里都有 `group.com.sjzcook.modureader`
   （当前工程使用 group.com.sjzcook.modureader；必须先在 Apple Developer → Certificates, Identifiers & Profiles → Identifiers 中创建该 App Group，并为 App ID 启用 App Groups。未签名 IPA 本身不能授予此权限，最终重新签名时也必须包含该组的 entitlement）。
3. 当前 Bundle ID：`com.sjzcook.modureader`（主 App）、`com.sjzcook.modureader.share`（分享扩展）；App Group：`group.com.sjzcook.modureader`。如使用自己的 Apple Developer Team，请在开发者后台注册对应 App IDs 和 App Group，并确保签名配置授权此 App Group。改标识符后需要重新生成并构建，已安装应用可能会被视为另一款应用。

依赖（Readium、EPUBKit）通过 Swift Package Manager 在首次构建时自动拉取。

## 工程结构

```
project.yml                  # XcodeGen 描述：两个 target、依赖、Info.plist
tools/
  check_project.py           # project.yml 离线校验（Windows 可用）
  test_check_project.py      # 校验器自测：手写 YAML 解析器 vs PyYAML
.github/workflows/build.yml  # macOS runner 上 xcodegen + xcodebuild
Reader/
  App/ReaderApp.swift        # @main、Inbox 消化、URL Scheme / 文件打开入口
  Core/
    FileLocations.swift      # App Group 容器目录约定（Books / Covers / Inbox）
    Book.swift               # 书籍模型（元数据 + 阅读进度）
    LibraryStore.swift       # 书库（JSON 索引 + 文件管理）
    SettingsStore.swift      # 设置（外观、导入行为、渲染引擎），存共享 UserDefaults
    AppearanceSettings.swift # 外观模型（含翻页效果）
    FontLibrary.swift        # 自定义字体导入、注册、持久化
    ReaderEngineKind.swift   # 渲染引擎枚举（readium / foliate）
    ImportService.swift      # EPUB 解析入库、封面提取、去重
  Reader/
    ReaderScreen.swift       # 阅读页外壳：工具栏、目录、外观面板
    Readium/                 # Readium 封装（Publication、EPUBPreferences、Locator）
    Foliate/
      LocalHTTPServer.swift  # 只监听回环的极简 HTTP/1.1 服务（Range + token）
      FoliateSession.swift   # WKWebView 宿主、消息桥、外观/位置
      FoliateReaderView.swift# UIViewRepresentable
      FoliateReadingContainer.swift # Foliate 版阅读页 + 进度落盘
      FoliateAppearance.swift# AppearanceSettings → 注入 CSS / 分栏参数
  UI/
    LibraryScreen.swift      # 书架
    SettingsScreen.swift     # 设置页（含渲染引擎切换、字体管理入口）
    FontManagementScreen.swift # 字体管理：全局字体 / 阅读字体 / 导入与删除
    AppFont.swift            # 软件界面字体环境与 `.appFont()` 统一入口
    LiquidGlass.swift        # 液态玻璃设计系统：玻璃表面 / 光晕背景 / 玻璃分组卡片
    PageCurlAnimator.swift   # 仿真翻页：截屏 + Core Animation pageCurl 转场
    CoverImageCache.swift    # 封面解码缓存（NSCache）
  Resources/
    Assets.xcassets          # AppIcon、AccentColor
    Reader.entitlements      # App Group
    foliate/                 # foliate-js + shell.html/shell.js + zip.js（整体拷进 bundle）
ShareExtension/
  ShareViewController.swift  # 分享扩展：只把文件拷进 App Group Inbox，解析留给主 App
  ShareExtension.entitlements
```

## 为什么只保留 Readium（历史）

> 2026-12-02 更新：可选的 foliate-js 渲染路径又加回来了，见下一节「双引擎」。
> 下面这段是当时把「自研 WKWebView 引擎」拿掉的理由；其中「多一套路径就要多维护一套排版/进度」
> 的代价今天依然成立，所以 foliate 只作为可选项，默认仍是 Readium。

早期有两套实现：Readium，以及「EPUBKit 解析 + WKWebView + CSS 多栏自行分页」的自研引擎。
后者能完全掌控 DOM，但固定版式、内嵌 JS、SVG 外层包裹这些 EPUB 都会退化成普通流式排版，
长章节首次分页也偏慢，维护成本一直在涨。有一段时间里只保留 Readium：

- 一套渲染路径，排版、主题、目录、进度（`Locator` 标准序列化）行为完全一致，用户不会
  因为选了不同引擎看到不同的书；
- 阅读直接用原始 `.epub` 文件，不再往 `Library/Extracted/` 解压一份副本，省掉一倍磁盘占用
  （旧版本留下的目录会在启动时自动清理）；
- 代价是二进制略大，排版自由度受 Readium CSS 约束。

EPUBKit 仍然留在依赖里，但只在导入链路兜底（Readium 读不出元数据时才用），不再参与阅读。

## 原书版式：尽量不碰书自己的排版

「使用书籍自带排版」打开后，`ReadiumEngine.preferences` 只下发翻页方式（滚动 / 分页、
单栏 / 双栏），字体、字号、行高、段距、对齐、字体族、前景 / 背景色、页边距一律不下发。
原因：Readium 的 `publisherStyles` 只关掉 Readium CSS 的「高级设置」那一组，
`--USER__fontSize` / `--USER__textColor` / `--USER__pageMargins` 仍然会以 `!important`
注入（见 `ReadiumCSS-after.css`），不逐项跳过的话，打开开关后字号照样被放大
（19/16 = 1.1875 倍）、正文颜色照样被替换、body 边距照样被覆盖。

即便这样，仍有一些偏差来自 Readium 无条件注入的样式，App 侧用 `EPUBPreferences`
去不掉：

| 偏差 | 来源 | 影响 |
|---|---|---|
| body 左右 20px 内边距被固定 | `after.css` `body{padding:0 var(--RS__pageGutter)!important}` | 书自己的 body padding 无法恢复；已在原书版式下用 `pageMargins = 0` 清零 |
| body 最大行宽 40rem 且水平居中 | `after.css` `body{max-width:var(--RS__maxLineLength)!important}`；滚动模式另有一条把它钉在 40rem | 竖屏手机（窄于 640pt）无影响；横屏大屏两侧留白 |
| 根元素字号被钉死为 100% | `after.css` `:root{font-size:100%!important}` | 依赖 `html{font-size:62.5%}` 做 rem 换算的书会偏大 |
| 图片最大高度 95vh | `before.css` `img{max-height:var(--RS__maxMediaHeight)!important}` | 整页插图会缩到 95% 屏高 |
| 追加 viewport meta、删除并重写 `dir`、补 `lang` | `ReadiumCSS.swift` | 极少数书（尤其 RTL）会有出入 |

另外，分页模式本身就是「按屏幕重新断页」，属于重排：要谈「还原」，应使用滚动阅读。
固定版式（`rendition:layout=pre-paginated`）不走上述注入，页面按自己的 viewport
在 iframe 里等比缩放，是唯一能接近像素级还原的一类。

也没有用 `CSSRSProperties` 去覆盖 `--RS__maxLineLength`：滚动模式下 `after.css` 会把
该变量在 `body` 上重新钉成 `40rem !important`，覆盖 :root 无效；而分页模式下去掉
`40rem` 反而会让单栏行宽超过 640pt。同理，`--RS__maxMediaHeight: none` 会顶掉书里的
`max-height`，在分页模式下把整页封面裁掉，收益不足。这两处要改只能 fork 样式表。

要做到真正零注入，只有 fork readium-css 删掉分页 / 主题模块，或另做一个不注入
CSS 的 WKWebView 渲染层——后者正是早先被移除的自研引擎。

## 全屏阅读与长时间阅读的流畅度

### 全屏

- 阅读页用 `fullScreenCover` 呈现，再叠上 `.statusBarHidden(true)` 与
  `.persistentSystemOverlays(.hidden)`：状态栏、Home 指示条都不占位，正文排到屏幕边缘；
  `ReaderHostController` 里同时重写 `prefersStatusBarHidden` / `prefersHomeIndicatorAutoHidden` 兜底。
- Readium 默认会把刘海 / 灵动岛 / Home 指示条算成上下内容边距。阅读页要整屏铺满，
  所以 `ReadiumReaderView.Coordinator` 实现了 `navigatorContentInset(_:)` 直接返回 `.zero`
  （这个回调优先于 `Configuration.contentInset`），配置里的边距也同步成 0：
  正文从屏幕最上沿一直排到最下沿，不再避让安全区。
- 代价是竖屏第一行可能压到灵动岛下方；要恢复避让，把该回调改成返回
  `navigator.view.window?.safeAreaInsets` 即可。
- 悬浮工具栏仍留在安全区内（返回键、目录按钮不会被刘海 / 灵动岛挡住），
  默认显示 3 秒后自动收起，点屏幕中部随时呼出（目录、外观面板仍从工具栏进入）。

### 长时间阅读为什么会越来越卡

主要是三处「每翻一页都做一遍」的开销，读得越久累计越多：

| 问题 | 以前 | 现在 |
|---|---|---|
| 偏好提交 | `updateUIViewController` 每次都 `submitPreferences`，Readium 会重新注入 CSS、重新分页、重建当前章节的 WebView；而翻页本身就会触发一次 body 重算 → 每翻一页重排一次全书 | `ReadiumReaderView.Coordinator` 记住上次提交的 `EPUBPreferences`，只有真的变了才提交，并对拖动字号 / 行距滑块做 180ms 防抖 |
| 进度落盘 | 每次位置变化立刻 `library.update`：整份书库索引重新编码写盘，`books` 变化又让书架重算一遍 | `ReaderProgressWriter` 防抖 1.2 秒，离开阅读页 / 退到后台时再补一次 |
| 工具栏状态 | 进度与章节名是阅读容器的 `@State`，翻页会重算整个容器（连带 `updateUIViewController`） | 移到独立的 `ReaderChromeModel`，容器只持有不订阅，翻页只重算工具栏 |

外加两处「一直跑着」的 GPU 开销：

- 书架背景光晕是「大半径模糊 + 无限循环缩放」。阅读页 / 设置弹窗盖住它时（或退到后台、
  开了「减弱动态效果」）会停掉动画，看不见就不再烧 GPU；
- 封面以前每次重算 body 都 `UIImage(contentsOfFile:)` 重新读盘解码，现在走
  `CoverImageCache`（NSCache，48MB 上限，收到内存警告清空）。

书库索引也不再 `.prettyPrinted`：索引只给程序读，缩进会让文件大三成左右，而进度落盘要反复编码整份索引。

## 导入链路（先落盘、后解析）

三条入口（书架「添加」、分享扩展的 Inbox、其它 App 打开）最后都汇到 `ImportService.importFile`：

1. **复制进书库**：`startAccessingSecurityScopedResource` → `NSFileCoordinator` 协调读取 →
   直接复制 → `Data` 读写，三层降级；成功即视为导入成功。
2. **读元数据**：优先 `PublicationOpener`（与阅读同一套解析器），失败回退 EPUBKit，
   再失败就用文件名当书名。**解析失败不再中断导入。**
3. **去重 + 入库 + 封面**，失败原因通过常驻弹窗展示（不再用 2 秒 toast）。

## 分享导入的流转

1. 分享扩展把 EPUB **原样拷贝**到 App Group 的 `Library/Inbox/`（不做解析，几秒内完成），
   并在共享 UserDefaults 写入待处理计数。
2. 主 App 启动 / 回前台时扫描 Inbox：逐个解析、生成封面、搬进正式书库，然后删除收件文件。
3. 解析失败的文件保留 7 天后清理，避免丢书。

### ⚠️ 分享扩展依赖 App Group 授权

扩展和主 App 是两个进程、两个沙盒，**App Group 是它们之间唯一能传文件的通道**。
没有它，扩展写不进主 App 的书库，也不可能绕开：

- 未签名 IPA（CI 用 `CODE_SIGNING_ALLOWED=NO` 出包）+ 自签名重签，会丢掉
  `com.apple.security.application-groups` 权限，`containerURL(...)` 返回 `nil`；
- 想让分享导入真正可用，必须在开发者账号里注册 App Group `group.com.sjzcook.modureader`，
  并让**主 App 与扩展**都用包含该 group 的 provisioning profile 签名；
- 拿不到权限时代码会优雅降级：分享扩展直接提示改走下面两条路，设置页「存储 → 分享导入」
  会显示「不可用」，主 App 仍能正常用（书库退回沙盒 `Documents`）。
  可用入口：书架右上角「+」；或在「文件」App 里长按 EPUB → 共享 → 用其他应用打开 → 墨读。

> 书库位置会随签名方式变化（有 App Group 在共享容器，没有则在沙盒 `Documents`）。
> `FileManager.migrateLegacyLibraryIfNeeded()` 会在启动时把旧位置的 `Library/` 复制过去，
> 避免换签名后书架突然变空。

## 双引擎：Readium / Foliate

设置页「阅读引擎」可以切换，默认 Readium，下次打开书籍生效。两套引擎共用书库、导入链路、
目录面板、外观面板和进度模型，只有渲染层不同。

### Foliate 是怎么接的

- `LocalHTTPServer`：只监听 `127.0.0.1` 的极简 HTTP/1.1 服务，URL 带一次性 token，只读注册过的文件/目录。
  WKWebView 对自定义 URL scheme 的 `fetch` + `Range` 支持不可靠，走普通 HTTP 才能保证 206 语义，
  否则 zip.js 会退化成整本下载，OOM 就回来了。
- `Reader/Resources/foliate/`：foliate-js 原样 vendor（MIT），外层是 `shell.html` / `shell.js`；
  另外放了完整的 zip.js（BSD-3）——foliate 自带的那份是裁剪过的，只导出 `BlobReader` 等 5 个符号，
  没有 `HttpReader`，读不了 Range。`fixed-layout.js` 首行的裸模块名 import 已去掉（最低 iOS 27，
  原生支持 constructable stylesheets）。
- `shell.js`：用 zip.js 的 `HttpReader` 建 loader，`new EPUB(loader).init()` 后交给 `<foliate-view>`；
  排版走 `renderer.setStyles(css)` + `flow / max-column-count / max-inline-size / gap / margin` 属性；
  `relocate` 事件只回传可序列化的 `cfi / fraction / index / tocLabel`（DOM `Range` 过不了桥）。
- `FoliateSession`：起服务、加载 shell、用 `callAsyncJavaScript` 下发打开/跳转/外观命令；
  位置存成 `FoliateStoredLocation`（CFI + 总进度）进 `Book.foliateLocationJSON`，
  和 Readium 的 `readiumLocatorJSON` 各存一份，互不覆盖。
- `FoliateReadingContainer`：外壳（工具栏 / 目录 / 外观面板 / 全屏）与 Readium 版一致；
  页边距直接做在 WebView 的宽度上，不写进书的 CSS。

### 大文件 OOM 是怎么解决的

- **整本不进内存**：zip.js 用 `HttpReader` 按 Range 读取。浏览器里实测一本 33 MB 的测试书，
  打开 + 翻页总共只读了约 70 KB，最大单次 64 KB；foliate 换章时会 `unload` 旧章并
  `revokeObjectURL`，内存只跟「当前章」有关，跟整本大小无关。
- **单章兜底**：打开前检查 spine 各项解压后大小，超过 24 MB 直接回退 Readium 并提示原因，
  不会先 OOM 再崩。
- **渲染进程兜底**：`webViewWebContentProcessDidTerminate`（WebKit 因内存压力回收进程）
  也自动回退 Readium，不会白屏。
- 页边距用 SwiftUI padding，不复制正文、不额外解压。

### 安全

- shell 页有 CSP（`script-src 'self'`、`frame-src blob:`），书页是 blob: iframe；
  父页 CSP 会继承进 blob 文档（Chromium 实测有效）；
- 另外在 `transformTarget` 里剥掉书里的 `<script>`、`on*` 属性和 `javascript:` 链接，双保险
  （`allow-scripts` 是 WebKit bug 218086 逼出来的，iframe sandbox 形同虚设，不能只靠它）；
- HTTP 服务只监听回环、URL 带随机 token、只读、只注册当前书和资源目录；
- 外链（http/https/mailto/tel）交给系统浏览器，不在 WebView 里打开。

### 验证状态

- **JS 层已跑通**（Chromium + 支持 Range 的测试服务）：打开、翻页、点击翻页、目录跳转、CFI 恢复、
  深色/字号注入、滚动模式、固定版式、脚本剥离、33 MB 大文件 Range 读取、单章上限回退。
- **Swift 层尚未编译**：本地 HTTP 服务、WKWebView 宿主、设置/回退 UI 都要等 CI 的 Xcode 27 编译
  和真机验证。iOS 上重点看三件事：blob iframe 的渲染与点击、自定义 SHA-1 是否覆盖所有字体混淆、
  滚动模式的手势是否被 WKWebView 的 UIScrollView 抢走。
- 已知差距：选中/复制/查词/朗读没有 Readium 完整；固定版式只做了冒烟。

### 与 Readium 的取舍

| | Foliate | Readium |
|---|---|---|
| 原书版式 | 真零注入（`setStyles('')` 时一个字节都不写） | Readium CSS 会无条件注入字号/颜色/边距 |
| 大文件 | Range 按需读取，内存跟单章走 | 按章加载，但排版层更重 |
| 进度 | CFI + 全节比例 | 标准 `Locator` |
| 原生体验 | 自己实现选中/菜单/无障碍 | 原生选中、朗读、无障碍 |
| 格式 | EPUB 已接；MOBI/FB2/CBZ 有潜力 | EPUB/PDF |

两套进度格式不通用，切换引擎时各按各的字段恢复：Readium 用 `readiumLocatorJSON`，
Foliate 用 `foliateLocationJSON`。

## 已知限制

- **代码尚未在真机/模拟器上编译过**（作者开发机为 Windows，无 Swift 工具链）。
  所有 Readium API 的签名均对照 [3.11.1 tag 源码](https://github.com/readium/swift-toolkit/tree/3.11.1)
  与官方文档逐个核验，但编译期错误仍可能存在，首次构建若报错多为小问题（缺失 import、
  可选解包），可按报错位置微调。
- **Foliate 引擎的 Swift 层同样未编译**：本地 HTTP 服务、WKWebView 宿主、设置与回退 UI
  需要 CI 的 Xcode 27 编译 + 真机验证；JS 层已在 Chromium 里跑过（见「双引擎 → 验证状态」）。
- **仿真翻页的视觉效果需要在真机确认**：动画使用 Core Animation 的 `pageCurl` 转场；
  Readium 内部分页滚动视图的手势接管依赖视图层级查找，首次打开后如果翻页仍按平移方式
  响应，重点检查 `ReadiumReaderView` 里 `findPagingScrollView` 是否找到了分页用的 UIScrollView。
- Foliate 引擎下选中/复制/查词/朗读、无障碍不如 Readium 完整；两套引擎的阅读进度不能互转，
  只按各自字段恢复。
- iOS 27.0+，仅 iPhone（`TARGETED_DEVICE_FAMILY: 1`）。
