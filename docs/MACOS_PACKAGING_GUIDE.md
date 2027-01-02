# macOS 原生应用规范化打包与 DMG 制作复用指南

本文档总结了一套**零第三方依赖、无需 Finder 自动化权限、适配现代 macOS（macOS 13–27）**的原生应用打包与分发方案，可直接复用到其他 Swift / AppKit / SwiftUI / C++ macOS 桌面项目。

---

## 1. 标准产物目录与交付规范

将编译生成的 `.app` 本体与面向用户的可发布归档分离，统一归口至 `build/dist/`（且 `build/` 整体被 `.gitignore` 忽略）：

```text
build/
├── <AppName>.app                          # 已签名的应用本体
└── dist/                                  # 标准 GitHub Release / 分发资产目录
    ├── <AppName>-<Ver>-macOS-<arch>.dmg   # 带自定义背景、卷图标、窗口布局与签名的只读安装镜像
    ├── <AppName>-<Ver>-macOS-<arch>.zip   # ditto 打包的 .app 归档（供脚本/Homebrew Cask 使用）
    └── SHA256SUMS.txt                     # 纯相对文件名校验清单
```

### 各资产规范要点
- **DMG 镜像**：
  - 使用 `HFS+` 作为镜像内文件系统（跨 macOS 版本兼容性最佳，且完整支持自定义卷图标与 `.DS_Store` 背景引用）。
  - 最终以只读高压缩 `UDZO`（`-imagekey zlib-level=9`）输出，并对 `.dmg` 文件本身签名。
  - 内置 `<AppName>.app`、`/Applications` 符号链接、隐藏的 `.VolumeIcon.icns` 与 `.background/dmg_background.tiff`。
- **ZIP 归档**：
  - 必须使用 macOS 原生 `ditto -c -k --sequesterRsrc --keepParent`，**不要**使用普通 `zip -r`，否则会破坏代码签名、扩展属性（xattr）或符号链接。
- **SHA256SUMS.txt**：
  - 在 `dist/` 目录内执行 `shasum -a 256 <filename>` 生成**不含绝对路径**的校验清单，用户下载后可直接执行 `shasum -a 256 -c SHA256SUMS.txt` 一键校验。

---

## 2. 代码签名最佳实践

1. **自动证书解析与防重名**：
   - 解析 `security find-identity -v -p codesigning`，按 `SIGN_IDENTITY` 环境变量 → 项目专属证书 → `Developer ID Application` → `Apple Development` → 首个有效证书的优先级选取。
   - 向 `codesign --sign` 传入 **40 位 SHA-1 指纹**而非证书名称，彻底避免钥匙串存在同名证书时报错 `ambiguous`。
   - 无钥匙串访问权限（如受限沙盒或无证书 CI）时自动降级为 `ad-hoc (-)`。
2. **签名参数与校验**：
   - 非 `ad-hoc` 签名 `.app` 时启用 `--deep --options runtime`（Hardened Runtime）。
   - 使用 `Developer ID Application` 证书时附加 `--timestamp`（满足 Apple 公证要求）。
   - 签名后必须执行 `codesign --verify --deep --strict <AppName>.app` 做完整性校验。

---

## 3. 零权限依赖的 DMG 窗口美化方案

传统的 `osascript` 控制 Finder 方案在 CI、受限终端或未授权 Automation 权限的环境下极易静默失败或弹窗阻塞。本方案通过纯 Swift 直接在挂载的临时可读写镜像上生成原生 `.DS_Store` 文件，实现 100% 可复现、零权限弹窗的自动化打包。

### 3.1 背景图必须使用双分辨率 HiDPI TIFF
- **关键坑点**：macOS Finder 加载单张 `.png` 作为文件夹背景时会忽略 DPI 元数据，直接按 1:1 像素裁切（例如 `1200×800` 的 Retina PNG 在 `600×400` 窗口里只显示左上角四分之一）。
- **正确做法**：分别渲染 `1x`（`600×400`）与 `2x`（`1200×800`）两张 PNG，使用系统自带 `tiffutil` 合并为多帧 HiDPI TIFF：
  ```bash
  tiffutil -cathidpicheck bg_1x.png bg_2x.png -out Packaging/dmg_background.tiff
  ```
- **窗口与坐标系对齐**：
  - `WindowBounds` 设为 `{{200, 140}, {600, 428}}`（其中标题栏约 `28pt`，内容区域精确为 `600×400`）。
  - Finder 图标坐标 `Iloc` 使用**左上角为原点**（例如左图标 `{165, 190}`、右图标 `{435, 190}`）；CoreGraphics 绘制背景图使用**左下角为原点**，垂直坐标换算为 `cgY = 400 - finderY = 210`。

### 3.2 现代 macOS `.DS_Store` 必备记录清单
直接构造 `.DS_Store`（`Bud1` Buddy Allocator + 单叶节点 B-tree）时，必须满足以下 4 项硬性要求，否则 Finder 会拒收或忽略背景图：

1. **完整的 Buddy Allocator Free Lists**：
   - `block[0]`（Allocator Root）中的 32 阶空闲块链表不能全填 0，必须与已分配块（如 `0x0040/32`、`0x1000/4096`、`0x2000/2048`）构成合法的伙伴分裂表，否则 Finder 会将 `.DS_Store` 视为损坏文件直接忽略。
2. **背景图引用必须写入独立顶级记录 `pBBk`**：
   - 现代 macOS Finder 读取的是卷根目录 `"."` 下独立的 **`pBBk`（Picture Background Bookmark）** 记录（`blob` 类型），其值通过在挂载卷路径 `/Volumes/<VolName>/.background/dmg_background.tiff` 上调用 Apple 原生 `URL.bookmarkData(options: [])` 生成。
   - 同时在 `icvp` 字典中保留 `backgroundType = 2` 与 Carbon Alias v2（`backgroundImageAlias`）以覆盖全版本兼容。
3. **视图与版本记录完整**：
   - `"."` 下写入 `bwsp`（隐藏 Toolbar/Sidebar/StatusBar/Pathbar + `WindowBounds`）、`icvp`（`iconSize = 112.0`、`arrangeBy = "none"`、`scrollPositionX/Y = 0.0`、`viewOptionsVersion = 1`）、`pBBk`、`vSrn`（`long = 1`）、`vstl`（`type = "icnv"`）。
   - 各条目写入 `Iloc`（16 字节大端坐标 `x, y, 0xFFFFFFFF, 0xFFFF0000`），且 B-tree 内所有记录严格按**不区分大小写的文件名 + FourCC 字典序**排列。
4. **隐藏辅助文件与启用卷图标**：
   - 挂载临时 `UDRW` 镜像后，使用 `chflags hidden` 隐藏 `.background` 和 `.VolumeIcon.icns`；若系统安装有 Xcode CLT 的 `SetFile`，执行 `SetFile -a C <mountPoint>` 启用自定义卷图标。

---

## 4. 图标制作规范（AppIcon + 菜单栏模板图标）

- **主应用图标（`AppIcon.png` / `AppIcon.icns`）**：
  - 遵循 Apple HIG 网格：`1024×1024` 透明画布，圆角主体 `824×824` 居中（圆角半径约 `22.37%`）+ 柔和底部投影。
  - 设计以低分辨率（`32×32` / `16×16`）清晰可辨为底线：大色块、高对比、去细碎纹路。
  - `.icns` 需包含完整 10 档 PNG 块（`icp4`, `ic11`, `icp5`, `ic12`, `ic07`, `ic13`, `ic08`, `ic14`, `ic09`, `ic10`）；在受限沙盒下 `iconutil` 不可用时，可直接用 Swift 按标准 `icns` 容器头 + FourCC 块封装。
- **菜单栏图标**：
  - 推荐纯 CoreGraphics 矢量绘制 `18×18 pt` 的 `NSImage` 并设置 `image.isTemplate = true`，自动适配深/浅色菜单栏与 Retina 分辨率，且与主图标保持同源视觉符号。

---

## 5. 跨项目快速复用清单

在新 macOS 项目中复用本套体系，只需拷贝并调整以下 3 个文件：

1. [scripts/build_app.sh](file:///Users/jax/project/FileRay/scripts/build_app.sh)
   - 修改顶部 `APP_NAME`（以及若非 SwiftPM 构建则替换编译段为 `xcodebuild` / `cargo` / `cmake` 输出 `.app`）。
2. [scripts/generate_dmg_dsstore.swift](file:///Users/jax/project/FileRay/scripts/generate_dmg_dsstore.swift)
   - **几乎零修改直接复用**；如需调整窗口尺寸、图标大小或左右坐标，仅修改 `WindowBounds`、`iconSize` 与 `Iloc` 中的 `x, y` 数值。
3. [Packaging/dmg_background.tiff](file:///Users/jax/project/FileRay/Packaging/dmg_background.tiff)
   - 替换为目标项目的 `600×400`（1x）+ `1200×800`（2x）HiDPI TIFF 背景图即可。

### 常用发布命令
```bash
# 查看可用签名证书
./scripts/build_app.sh --list-identities

# 仅编译、打包并签名 .app
./scripts/build_app.sh

# 完整编译、签名并生成 build/dist/ 下的 DMG + ZIP + SHA256SUMS.txt
./scripts/build_app.sh --release

# 仅对已有 .app 重签并生成全套发布产物
./scripts/build_app.sh --sign-only --release

# 校验发布产物完整性
(cd build/dist && shasum -a 256 -c SHA256SUMS.txt)
```
