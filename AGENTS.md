# 海马卷卷工程规范

海马卷卷是面向 iPhone 的生活记忆 App，最低支持 iOS 27.0。日常开发使用仓库共享的 `LifeMem` scheme。本地构建、路线回归和真机配置见 [README](README.md)。

## 代码职责

| 路径 | 职责 |
| --- | --- |
| `LifeMem/LifeMemApp.swift`、`LifeMem/RouteStore.swift` | 应用入口、顶层导航和本机 SwiftData 容器 |
| `LifeMem/RouteModels.swift`、`LifeMem/LocationPoint.swift` | SwiftData 路线模型、值类型定位点和采样规则 |
| `LifeMem/SegmentBuilder.swift`、`LifeMem/TimelineSegment.swift`、`LifeMem/Routes.swift` | 活动分段、时间轴数据、按日投影与地点分组 |
| `LifeMem/RouteRecorder.swift`、`LifeMem/AutomaticTrips.swift` | 手动及自动记录、权限、系统停留、保存与中断恢复 |
| `LifeMem/RecordView.swift`、`LifeMem/DayTimelineList.swift`、`LifeMem/DayDetailView.swift` | 今天地图和记录面板、共用时间线、日详情和选择状态 |
| `LifeMem/HistoryFeedView.swift`、`LifeMem/PlacesView.swift`、`LifeMem/SettingsView.swift`、`LifeMem/RouteViews.swift` | 回顾卡片和日历、地点总览、用户设置、原始记录管理及历史到访导航 |
| `LifeMem/RouteMapContainer.swift`、`LifeMem/FootprintSnapshot.swift`、`LifeMem/RouteMapProjection.swift`、`LifeMem/DesignSystem.swift`、`LifeMem/RouteStyle.swift` | 交互地图、内存快照、坐标投影、设计令牌与界面样式 |
| `LifeMem/SavedPlace.swift`、`LifeMem/PlaceResolver.swift`、`LifeMem/PlaceSuggestions.swift` | 地点别名、自动地名与分类建议 |
| `LifeMem/DayMemories.swift`、`LifeMem/MemorySearch.swift`、`LifeMem/MemorySearchView.swift` | 按日读取留言与附件、记忆检索和结果展示 |
| `LifeMem/DayPhotoLibrary.swift`、`LifeMem/MemoryPhotos.swift`、`LifeMem/PhotoVoiceMemo.swift`、`LifeMem/EntryMemoryView.swift` | 本机照片匹配、附件操作、照片语音及留言编辑 |
| `LifeMem/DailyJournal.swift`、`LifeMem/JournalEdition.swift`、`LifeMem/JournalShare.swift`、`LifeMem/JournalMovie.swift` | 日记排版、收录范围与图文、视频导出 |
| `LifeMem/HealthWorkouts.swift`、`LifeMem/WorkoutTiming.swift`、`LifeMem/WorkoutTimeline.swift`、`LifeMem/WorkoutLinks.swift` | 健康授权、训练时间计算、时间线与手动关联 |
| `LifeMem/RouteSummary.swift`、`LifeMem/RouteAnalytics.swift`、`LifeMem/RouteBehavior.swift`、`LifeMem/RouteInsights.swift`、`LifeMem/AnalyticsView.swift` | 每日摘要、时间覆盖与出行规律、多周期洞察、训练统计和同期对比 |
| `tests/RouteChecks.swift` | 可在 Mac 上运行的路线逻辑与持久化回归检查 |
| `tests/AcceptanceTests.swift`、`tests/ReviewUITests.swift`、`tests/JournalMovieTests.swift` | 模拟器界面流程与日记图文、视频导出回归 |
| `tests/replay/TripReplay.swift`、`tests/upgrade/AnchorUpgradeChecks.swift` | 行程分段回放评分与旧版合成数据库升级检查 |

- 视图调用记录器执行采集操作。采样和分段由 `LocationPoint.swift` 与 `SegmentBuilder.swift` 提供，按日投影和地点分组集中在 `Routes.swift`，保证界面和检查程序使用同一套逻辑。
- Swift 沿用现有风格。使用四空格缩进，类型用 `UpperCamelCase`，方法和属性用 `lowerCamelCase`。将仅供内部使用的成员和辅助类型标为 `private`。采样阈值变更时同步更新 README 所链接的[采样与分段规则](docs/route-rules.md)。
- 优先使用已有实现和系统框架。引入新依赖、拆分模块或提高最低系统版本时，在变更说明里写明原因及影响。

## 记录状态和本机数据

- 自动记录默认开启，首次定位须由用户授权。已有定位权限且自动记录开启时，启动后可自动接续。保留用户关闭自动记录的选择，手动模式由用户点按开始。暂停、定位权限撤销或写入失败时，沿用记录器的状态转换和停止采集路径。调整异步回调时，检查回调是否仍属于当前记录会话。
- 将路线点和对应的点数、距离一起保存。保存失败时回滚本次写入，保留之前已保存的轨迹，并给用户可操作的提示。重开 App 时，先检查最新一条未结束的路线。若该路线为手动记录，则以暂停状态恢复，优先于自动记录。自动记录仍开启且有权限时，按本次开启时间查找最近的自动路线，恢复采集或等待出发。
- 修改 SwiftData 模型、路线关系或存储位置时，用旧版本生成的合成数据验证升级。确认历史路线仍可回看、未完成路线可恢复、删除路线会关联删除定位点。打开存储失败时保留原数据库。
- 路线原始数据保存在本机，维持现有的 iOS 文件保护、云备份排除和禁用 CloudKit 同步配置。新增数据传输或权限时，先确认用途和用户预期。测试和演示使用合成轨迹。分享日志、截图或提交 PR 前，移除真实坐标、行程时间和签名凭证。

## 变更验证

| 变更 | 验证方式 |
| --- | --- |
| Swift 或 Xcode 工程配置 | 运行 README 中的模拟器构建命令 |
| 采样、活动分类、分段、分组或持久化 | 运行 README 中的路线回归检查，并为变化的行为补充针对性断言 |
| 行程分段或停留识别 | 另运行[合成轨迹回放](tests/replay/README.md#合成基准集)，核对评分变化 |
| 留言、附件或自选日记的存储与迁移 | 另运行[旧版数据升级检查](README.md#旧版数据升级检查)，为新增迁移场景补充合成样本 |
| 定位、运动权限、后台采集或记录状态 | 在 iPhone 上验证受影响的路径，例如权限拒绝或撤销、锁屏续录、暂停后停止采集、恢复后新开分段、重开后恢复未完成记录 |
| 记录、历史或地图界面 | 在模拟器或真机走一遍受影响的操作，用合成轨迹检查正常与空状态，按需检查失败提示 |
| 文档 | 检查链接，并核对描述和示例命令是否与当前项目一致。统计和记忆规则见[洞察统计](docs/insights-rules.md)与[记忆和日记](docs/memory-rules.md) |

变更说明记录实际运行过的检查、结果和待验证场景。涉及后台定位或系统传感器的行为以真机结果为准。

## 每次更新 iPhone 前的四类验收

每次更新真机，包括只要求「更新手机」的场景，都先在将要安装的版本上运行 [自动验收](README.md#更新手机前的自动验收)。使用 `./scripts/update-iphone.sh` 串联验收、签名构建、原位安装和版本核对。验收未完成、有失败、必测项缺失或跳过、验收后代码改变时停止安装。查明原因并复测，不能沿用上一次更新的结果。完整排查 App 时另跑 `./tests/acceptance.sh --full`，覆盖共享 scheme 下全部测试，记录失败和复测结果。

1. **操作效率**。在权限已处理、入口可见时，从主栏开始随记、从照片开始录音、录音中保存、从回顾开始语音提问、从今天打开日记和点封面看大图，各只需一次点击。自动断言点击后的实际状态，不用额外点击或重试掩盖步骤增加。
2. **导航返回**。检查保存、取消、删除、编辑完成与系统返回。验证来源页、选中项、滚动位置、搜索词和筛选条件，覆盖连续分类、最后一项消失和跨标签随记。删除当前项后检查下一项或空状态。
3. **UI 一致性**。横向检查随记、照片原声、留言编辑、问问记忆的输入框、录音与键盘切换、取消和提交位置，检查可点击区域、遮挡、空态、失败提示和大字号。保留合成截图供对照。业务差异要明确，例如提问不写入留言、照片保留原声。
4. **用户完整流程**。用同一天、同一份隔离存储串联路线、照片、补录原声、随记、健康训练、地点整理、搜索、问答及日记，复核返回、重启后的来源与内容。检索同时检查索引和回退，排除草稿、隐藏和删除的内容。

新增或调整入口时，同时补充可重复的断言与合成样本。测试报告区分产品缺陷、脚本问题、环境阻塞和真机待验。不得把模拟音频、注入的转写、合成定位或健康记录当作真实设备验证。实际 Siri 唤起、锁屏认证、麦克风与蓝牙中断、后台定位、真实相册和健康授权、耗电发热仍在真机确认。

## 开发、PR 与合并

1. 从最新的 `main` 建立独立分支。开发完成后运行适用的检查，用 `git diff --cached` 核对暂存范围，用 `git diff --cached --check` 检查空白错误，然后提交到开发分支。提交标题沿用 `feat:`、`fix:`、`refactor:`、`test:`、`docs:` 等前缀。提交中排除构建产物、本机 Xcode 状态、签名凭证和路线数据库。
2. 推送开发分支，向 `main` 提交 PR，说明改动原因、用户可见行为和实际验证结果。涉及权限、持久化数据或最低系统版本时，注明兼容性影响。
3. 每次创建 PR 后，新开一个独立的 Codex 会话，由该会话审查最新的 PR 差异，并在 PR 上记录所审提交和审查结论。开发会话逐条处理审查意见，在 PR 上说明修复方式或处理理由。每次推送新提交后，由审查会话复查最新差异并更新结论。
4. 确认所有审查意见均已处理、独立审查会话已确认最新提交可以合并，且适用检查和仓库要求的批准均已通过后，通过 GitHub 合并 PR，再同步本地 `main`。开发改动统一通过 PR 进入 `main`。
5. 每次 PR 合并后，在同步后的 `main` 按上述四类验收要求更新配对的 iPhone。沿用现有 App 的 Bundle ID 和签名团队，用更高的构建号原位安装，以保留本机轨迹。安装后核对 iPhone 上的构建号，并在交付时报告结果。若设备暂时无法连接，报告真机更新待完成。
