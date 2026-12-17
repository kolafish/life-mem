# 今天的片段试用验收

[打开试用](../README.md#今天的片段试用)后，当前版本仍保留今天、回顾、地点和洞察。中央话筒是随记操作。跨日推荐和发现页另行验收。

## 可重复场景

通过 [ReviewUITests](../tests/ReviewUITests.swift) 的启动方法注入合成记录。每次启动使用独立的临时数据库和设置。手表训练只从模拟器的合成健康数据读取。运行 [模拟器测试](../README.md#界面与日记导出回归) 时可按测试名选择以下用例。

| 场景 | 应看到的内容 | 测试 |
| --- | --- | --- |
| `health-moment-run` | 同一次晚跑的 1 张桥景图、1 条照片原声、1 条手记、1 条 Siri 留言、1 次训练。能播放、展开、打开地图和返回 | `testMomentSourcesAndReturnFromMap` |
| `moment-home` | 1 组居家停留，3 条留言按时间排列，没有原声 | `testMomentHomeGroupsSources` |
| `moment-note`、`health-moment-watch`、`moment-route` | 无轨迹的单句留言、独立训练、仅有轨迹的足迹摘要 | `testMomentSingleSources` |
| `empty` | 可直接写字，取消口述保留原标签，保存只新增一条，隐藏后正文不再出现 | `testMomentQuickNote` |
| `empty` | 手动开始、暂停、继续和结束，切换首页不改变记录模式 | `testMomentRecordingControls` |
| `moment-note` | 从旧首页打开试用，从地点新建后回到今天，关闭试用仍能找到新旧留言 | `testMomentToggleAndRepeatedNotes` |
| `empty`，启用索引 | 键盘保存中文随记，在回顾中命中索引并可打开原文 | `testMomentIndexedKeyboardNote` |
| `moment-preview` | 暂不完成自动归档。片段详情和跨日入口不可编辑，地图、设置和中央话筒仍可用 | `testMomentReadOnlyArchivePreview` |
| `history-many` | 从首页日期进入详情，连续向前翻三天仍显示已记录的路线 | `testMomentFullHistoryFromDate` |

## 2026 年 12 月 17 日的基线

主线 `1bac7ef`，Xcode 27.2，Debug。检索和归档由 Mac 上的路线检查程序单独测量。数值为本次本机运行结果，工作负载会影响绝对耗时。

- `./tests/check-routes.sh --memory-benchmark` 的 3,650 条合成记录中，原始检索 P95 为 36.72 毫秒，索引检索为 4.66 毫秒。36,520 条时分别为 101.03 与 5.61 毫秒。计时不包含首轮建库。
- `./tests/check-routes.sh --archive-benchmark` 的 90 天合成轨迹中，冷预览为 0.328 秒，首次可编辑归档为 9.117 秒，持续保存期间预览中位数为 0.228 秒。
- `testMomentLaunchComparison` 在同一个试用构建中分别关闭和打开开关，用同一份无轨迹合成留言测量启动到首条留言可点的时间。iPhone 17 模拟器、iOS 27.2 首次观察分别为 12.31 秒和 9.71 秒，含启动自动化会话及等待空闲的时间。新旧首页截图保存在测试结果附件中。

真实设备的首屏速度、持续记录内存、锁屏 Siri、实际听写、拒绝权限与中断恢复仍需在[默认切换前](https://github.com/kolafish/life-mem/issues/204)核验。
