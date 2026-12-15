# P5 Cast 的本地警频识别补丁

基于 [Veyra-LocalizationPlus v2.2.5.2](https://github.com/liusihang/Veyra-LocalizationPlus/releases/tag/v2.2.5.2) 的 `scripts/gamesub` 和本机警频库 `2026.12.9-mile-zero`。上游作者 Likely7 和 Veyra contributors，沿用上游 GPL-3.0-only 和 NOTICE.md 的附加许可。这里只保存改动和本机构建工具，资源文件、运行环境和生成的索引留在本机。

## 工作方式

- `police-search.patch` 修改上游的 `python/gamesub/compat_group.py`、`python/gamesub/priority_verify.py`、`python/gamesub/police_sequence.py` 和 `native/compat/compat.cpp`。快速查询和左右声道的补查继续使用原索引。仅在补查立体声的中间信号时，使用全量索引找候选。保留六个不同声纹的要求、去重和显示期限。
- 在采样率相同的连续音频段内，使用接收端已有的累计样本数判断补查间隔，避免把时间戳微小波动放大成整个 125 毫秒窗口的延后。遇到缺失游标、段切换、采样率变化或游标回退时，间隔判断回到原时间戳逻辑。重置时两种计时记录一起清空。时间戳仍用于同步、连续性检查和过期判定。
- 单个统一警频库的原始补查间隔为 250 毫秒时，在每两个完整窗口之间增加一次 125 毫秒处的中间声道查询。额外窗口跳过左右声道和残差查询，继续使用有界队列。
- 中间声道未找到候选时，`p5_mid.py` 对查询副本进行 300 Hz 高通滤波，在另外两个相位增加峰值配对。遇到中间有较长停顿的稀疏音频，最多取 48 个强峰，检查相邻时间差。配对只用于提名，原始样本用于验证。
- 先用 120 毫秒对齐。初次匹配未获确认、存在反向证据、至少六个声纹、拟合相关值不低于 0.50 时，允许用 240 毫秒重新对齐。两个假设独立核验，无分数叠加。新对齐要求相关值不低于 0.55、偏移差不超过 5 毫秒且至少两个独立的验证片段支持。已显示的语音不能重新对齐。
- 首次显示前，如果相关值低于 0.50，且有反向证据或已观察十个以上音频块仍缺乏频谱佐证，需等到第三个独立的支持片段。这会让部分不确定匹配多等一段时间。
- 原生检索器在大批量投票排序前用邻域计数估算票数上界。相距一帧以内的投票可能支持同一中心，任意两票之间最多相距两帧。只有上界不足的键会被剔除。哈希冲突只会使上界变宽，最终保留的候选和票数仍由精确计算确定。返回命中时也先用位图筛除未入选的音轨，再查精确集合。
- `stage.py` 和 `reindex.c` 校验已有的逐轨指纹、长度和计数，再按指纹反向索引。当前产物约 1.13 GiB。打包时记录 SHA-256，部署前核对。运行时由 `p5_mid.py` 在首次补查时以只读方式映射，检查版本、签名和数组结构。缺失、格式不兼容或版本不符时沿用原查询。运行时没有逐字节扫描整个文件。
- P5 Cast 每次开启警频字幕时创建新的识别进程。旧进程可自然结束。无需修改 Swift 界面、视频、采集和音频播放逻辑。

## 本地构建与回归

在本目录执行。传入原版源码目录、P5 Cast 已有的 PoliceRadio 根目录和不存在的输出目录。需要本机的 Clang、系统 patch、codesign 和带 NumPy 的现有 Python 环境。脚本只生成独立目录，不改动当前安装。构建失败后换用新的空路径，避免使用半成品。

```sh
root="$HOME/Library/Application Support/P5 Cast/PoliceRadio"
py="$root/runtime/bin/python3"
"$py" -IB test_search.py -v
"$py" -IB stage.py "$upstream" "$root" "$out"
"$py" -IB test_schedule.py "$out" -v
"$py" -IB test_radio_recovery.py "$out" -v
codesign --verify --strict "$out/gamesub/libgamesub_compat.dylib"
```

验证时明确指定待测包路径，避免导入当前安装的同名包。先对比相同查询的候选、票数和命中顺序，再用相同音频按原速对比每句的音频编号、译文、首条字幕时间和额外输出。独立记录冷启动和已命中句子的时延。切换前保留原 `runtime/lib/python3.12/site-packages/gamesub` 整个目录，校验新旧两版，再在相同卷上交换目录。切勿直接覆写已加载的动态库或内存映射文件。
