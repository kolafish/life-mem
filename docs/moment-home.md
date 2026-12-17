# 今天的片段验收

[今天的片段](../README.md#今天的片段)是默认首页，中央话筒用于随记，地图与今日日记可直接打开。跨日推荐和发现页另行验收。

## 可重复场景

通过 [ReviewUITests](../tests/ReviewUITests.swift) 的启动方法注入合成记录。每次启动使用独立的临时数据库和设置。手表训练只从模拟器的合成健康数据读取。运行 [模拟器测试](../README.md#界面与日记导出回归) 时可按测试名选择以下用例。

| 场景 | 应看到的内容 | 测试 |
| --- | --- | --- |
| `health-moment-run` | 同一次晚跑的 1 张桥景图、1 条照片原声、1 条手记、1 条 Siri 留言、1 次训练。能播放、展开、打开地图和返回 | `testMomentSourcesAndReturnFromMap` |
| `moment-home` | 1 组居家停留，3 条留言按时间排列，没有原声 | `testMomentHomeGroupsSources` |
| `moment-note`、`health-moment-watch`、`moment-route` | 无轨迹的单句留言、独立训练、仅有轨迹的足迹摘要 | `testMomentSingleSources` |
| `empty` | 可直接写字，取消口述保留原标签，保存只新增一条，隐藏后正文不再出现 | `testMomentQuickNote` |
| `empty` | 手动开始、暂停、继续和结束，进入地图不改变记录模式 | `testMomentRecordingControls` |
| `moment-note` | 从地点新建后回到今天，进出地图仍能找到新旧留言 | `testMomentRepeatedNotesAcrossTabs` |
| `empty`，默认索引 | 键盘保存中文随记，在回顾中命中索引并可打开原文 | `testMomentIndexedKeyboardNote` |
| `moment-preview` | 暂不完成自动归档。片段详情和跨日入口不可编辑，地图、设置和中央话筒仍可用 | `testMomentReadOnlyArchivePreview` |
| `history-many` | 从首页日期进入详情，连续向前翻三天仍显示已记录的路线 | `testMomentFullHistoryFromDate` |

## 真机复核

- 在随记和「回顾 → 问问记忆」各口述一次，停止后用键盘补字。前者保存后回原页，后者只在点提问后查询。试拒绝识别权限和听写中断，确认仍可手动输入。
- 在无原声的照片上点话筒，录完直接保存，重开确认可播放。另试停止后修改转写、转写期间只存原声、取消重录保留旧录音。只浏览大图和日记照片时不应开麦。
- 在「地点 → 待分类与常用地点建议」连续分类，取消、保存和处理最后一条后都应留在列表。用返回键回到地点概览。
- 按[检索规则](memory-rules.md#本机检索)检查中文关键词与单字回退，分别试运行[留言](../README.md#siri-留言)与[问问记忆](../README.md#siri-问问记忆)快捷指令。

## 2026 年 12 月 17 日的基线

主线 `1bac7ef`，Xcode 27.2，Debug。检索和归档由 Mac 上的路线检查程序单独测量。数值为本次本机运行结果，工作负载会影响绝对耗时。

- `./tests/check-routes.sh --memory-benchmark` 的 3,650 条合成记录中，原始检索 P95 为 36.72 毫秒，索引检索为 4.66 毫秒。36,520 条时分别为 101.03 与 5.61 毫秒。计时不包含首轮建库。
- `./tests/check-routes.sh --archive-benchmark` 的 90 天合成轨迹中，冷预览为 0.328 秒，首次可编辑归档为 9.117 秒，持续保存期间预览中位数为 0.228 秒。

真实设备的首屏速度、持续记录内存、锁屏 Siri、实际听写、拒绝权限与中断恢复仍需[真机核验](https://github.com/kolafish/life-mem/issues/204)。
