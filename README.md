# Anything

原生 macOS 极速文件搜索工具（对标 Windows Everything），支持本地实时索引、毫秒级多核检索与只读本地 MCP 接口。

![Anything 主界面](docs/screenshot.png)

## 核心特性

- **高性能扫描与实时索引**：基于 POSIX `getattrlistbulk` 的 16 线程工作窃取扫描器，结合 macOS `FSEvents` 实现增量同步与实时监听。
- **二进制索引快照**：支持快速持久化与启动增量回放，并采用连续 UTF-8 `SearchArena` 实现毫秒级多核查询与闲时内存回收。
- **Everything 风格检索语法**：支持空格 AND、`|` OR、`!` NOT、`*`/`?` 通配符、引号短语、路径匹配、区分大小写、正则表达式、内置分类与自定义筛选器。
- **原生 AppKit 体验**：菜单栏常驻、全局快捷键（`⌥Space`）、多标签页、虚拟滚动列表、QuickLook 预览、Finder 拖拽与右键菜单。
- **只读本地 MCP 接口**：单二进制 `--mcp` 模式，通过 `0600` 权限本机 Unix Domain Socket 与主进程通信，内置目录白名单与敏感路径过滤。

## 目录结构

```text
.
├── Package.swift              # SwiftPM 包清单
├── Sources/
│   ├── AnythingCore/          # 核心索引、扫描、搜索与 MCP 引擎库
│   │   ├── Engine/
│   │   └── Models/
│   └── Anything/              # 原生 AppKit 应用入口与界面
│       ├── Resources/
│       └── UI/
├── Tests/
│   └── AnythingTestRunner/    # 零依赖自动化回归测试与基准压测工具
├── Packaging/                 # macOS .app 打包清单与图标资源
│   ├── AppIcon.icns
│   └── Info.plist
├── docs/                      # 文档与界面截图
│   └── screenshot.png
└── scripts/
    └── build_app.sh           # 编译、打包与自动代码签名脚本
```

## 环境要求

- macOS 13.0+（Apple Silicon / Intel）
- Swift 5.9+（仅需 Command Line Tools，无需完整 Xcode）

## 构建与打包

```bash
# 编译 Release 并打包至 build/Anything.app（自动识别本机代码签名证书）
./scripts/build_app.sh

# 编译打包并自动启动 / 重启应用
./scripts/build_app.sh --launch

# 生成包含 Applications 快捷方式的 .dmg 安装包
./scripts/build_app.sh --dmg

# 生成 .zip 分发压缩包
./scripts/build_app.sh --zip

# 仅使用本机证书重签已有 build/Anything.app
./scripts/build_app.sh --sign-only

# 查看当前环境检测到的可用代码签名证书
./scripts/build_app.sh --list-identities
```

> 可通过环境变量 `SIGN_IDENTITY` 显式指定证书名称或 SHA-1 指纹，或传入 `--adhoc` 强制 ad-hoc 签名。

## 测试与压测

```bash
# 运行全部自动化回归测试
./.build/release/AnythingTestRunner

# 运行 200k 条目性能与内存基准测试
./.build/release/AnythingTestRunner --bench
```

## 本地 MCP 接入

确保 Anything 主程序正在运行且在「设置 → MCP 接口」中开启服务，然后在 MCP 客户端（Claude Desktop / Cursor 等）配置：

```json
{
  "mcpServers": {
    "anything": {
      "command": "/path/to/Anything.app/Contents/MacOS/Anything",
      "args": ["--mcp"]
    }
  }
}
```

也可以在应用「设置 → MCP 接口」页面点击「复制 MCP 配置 JSON」一键生成当前可执行文件路径的配置。
