# Veyra macOS Implementation Plan

> **For agentic workers:** Use superpowers:executing-plans in this checkout. Follow the repository's single-agent rule. Steps use checkbox syntax for tracking.

**Goal** 交付可双击运行的 Veyra.app，验证 Apple Silicon 上从输入到实际 Metal 呈现的闭环。

**Architecture** 顶层 CMake 增加 Darwin 分支，Swift 原生窗口和视频处理接入轻量 C++ 桥。保留其他平台的引擎、调度与构建路径。

**Tech Stack** C++20、Swift、AppKit、SwiftUI、AVFoundation、VideoToolbox、MetalKit、MetalFX。

**Spec** [已确认的设计](../specs/2026-12-10-macos-metal-design.md)

## Global Constraints

- Apple Silicon、macOS 26 及以上、SDR。以 M3 Ultra、4K 60 Hz 显示环境为验收目标。
- 独立配置和构建目录，编译最多 2 个并发，不改现有应用与系统设置。
- 单次测试不超过 300 秒。无外设时将实机验收明确留空。

## Review Focus

1. 原生 60 帧不得误用半速取样。
2. 断点、切源或暂停时，旧的异步结果不能进入新队列。
3. 不支持的像素格式、处理器失败和无效文件须给出原因并允许恢复。
4. 细节增强关闭时保持正常黑白电平，宽高比正确。
5. 拒绝权限、设备消失和窄窗口下始终可选择其他来源。

### Task 1 · 构建与时序

- [ ] 在 macos/Tests/TimingTests.swift 对 60/59.94 取样、30 帧直通、回退时间戳、过期队列和实际事件计数写断言，先验证缺少实现会失败。
- [ ] 在 macos/Core 和 macos/Bridge 中包装 CaptureHalfRate 和 FrameRateWindow，实现有界队列、时间戳及切源代次检查。由 macos/Package.swift 组织目标。
- [ ] 运行 swift test --package-path macos -j 2，确认断言通过后提交时序代码。

### Task 2 · GPU 和中间帧

- [ ] 在 macos/App/Verification.swift 中为 30 帧运动图案建立前后帧与中间帧差异、输出尺寸、黑白与色彩、失败回退检查，记录实现前的失败。
- [ ] macos/App/Interpolation.swift 使用 VTFrameProcessor 生成 0.5 相位帧。macos/App/Renderer.swift 和 macos/App/Enhance.metal 负责 NV12 转换、降噪、调色、抗锯齿、锐化、对照和 MetalFX 放大。
- [ ] 运行应用的 --self-test，核对真实像素与时间统计，保存结果并提交。

### Task 3 · 接入系统媒体与窗口

- [ ] 先用无声音轨的本地测试片和无效文件建立播放、跳转与切源检查。断开设备和权限失败走独立错误处理。
- [ ] 在 macos/App/Sources.swift 和 macos/App/Session.swift 接入 AVPlayerItemVideoOutput、AVCaptureSession 与测试源，共用帧队列。macos/App/Window.swift 创建原生主窗口、可收起的画质检查器、传输控制与全屏。
- [ ] 测试文件打开、暂停、跳转、切源、异常恢复与窗体缩放。核对界面显示的生成和呈现计数来自各自的完成事件，提交应用代码。

### Task 4 · 打包和验收

- [ ] 根 CMakeLists.txt 在 Linux 分支之前分流 macOS，macos/CMakeLists.txt、Info.plist 与打包脚本生成独立应用，加入摄像头用途说明、图标和本机代码签名。
- [ ] 运行 cmake -S . -B ../build-mac、cmake --build ../build-mac -j 2、ctest --test-dir ../build-mac --output-on-failure，验证签名、原生窗口和全屏。核实测试图持续 30→60、权限与设备可用性。
- [ ] 在 docs/MACOS.md 写明使用方法、验证数据与限制。交付应用和可重建源码，保留本地记录，不推送。
