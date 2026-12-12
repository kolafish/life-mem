# 行程分段回放与评估

用于把原始轨迹送入与 App 相同的分段逻辑（`RouteReview`），对照人工标注的真实停留计算分段误差，防止改一条规则破坏其他场景。

## 命令

从仓库根目录执行。日常回归直接运行[合成基准集](#合成基准集)。需要在本机排查个人轨迹时，先将数据库的一致副本放到 `tests/replay/private/store/`，包括 `routes.store` 和同时存在的 `routes.store-wal`、`routes.store-shm`。导出器会再复制到临时目录读取。

导出会覆盖同名轨迹文件。生成标注模板时若目标已存在，工具会拒绝覆盖。请逐条核对模板中带 `CHECK:` 的候选，修正起止时间、删除误报、补上漏判后再评分。

```sh
# 1. 从数据库副本导出轨迹（球面旋转至赤道并保留双精度时间戳；可选 --shift-days N 平移日期）
./tests/replay/run.sh export tests/replay/private/store tests/replay/private/trace.json

# 2. 按当前算法生成标注模板（包含识别出的停留及疑似停留的长空档）
./tests/replay/run.sh template tests/replay/private/trace.json tests/replay/private/truth.json

# 3. 查看当前算法按天切分出的时间线（指定日期时包含跨午夜延续条目）
./tests/replay/run.sh show tests/replay/private/trace.json  # 可在末尾追加 yyyy-MM-dd 格式的日期

# 4. 对照标注打分（可传多组 trace/truth，也可用 --max-errors 设上限）
./tests/replay/run.sh eval tests/replay/private/trace.json tests/replay/private/truth.json

# 5. 运行回放与评分器自检
./tests/replay/run.sh self-test
```

## 回放数据

同一次自动记录可跨越多个每日分片。保留路线的 `automaticSessionStart`、`previousAutomaticRouteID`、`automaticPauseAt` 和 `endedAtRest`，让回放能区分会话、前一分片与静止暂停。定位点的 `run` 标记新一轮采集，`resumed` 对应静止恢复，`excludesPreviousDistance` 表示不累计上一点到该点的里程。回放使用 App 的归档逻辑重新分段，分片边界不一定是行程边界。

导出的可选 `visits` 数组保存系统停留。坐标使用与轨迹点相同的球面旋转，到达、离开和接收时间均随 `--shift-days` 平移。未知的到达或离开时间省略。

## 标注格式（`truth.json`）

只需填写你**真实停留**的时间段（`stays`）；两次停留之间有观测记录的时间自动视为真实行程。记不清或未记录的时间段可放入 `unknown`，评估时跳过。

```json
{
  "stays": [
    { "start": "2026-01-10 09:20", "end": "2026-01-10 11:00", "label": "商场" }
  ],
  "timeZone": "Asia/Shanghai",
  "unknown": []
}
```

## 合成基准集

`tests/replay/fixtures/` 包含 10 组完全合成的轨迹与真值，包括系统停留覆盖室内和跨午夜断讯的用例，用于无真机数据时的回归评估：

```sh
./tests/replay/eval-fixtures.sh --max-errors 0
```

## 真实多日轨迹回归集

`tests/replay/real/` 包含一组真实 iPhone 多日自动记录轨迹与人工标注真值，用于行程分段算法的回归测试：

- `tests/replay/real/2026-11-28_4day.trace.json`：真实 4 天连续记录的原始轨迹（`2026-11-28` 至 `2026-12-01`，共 8 条路由、4410 个定位点，导出时经 `TripReplay export` 对坐标做球面旋转，保留完整时间戳、精度与运动模式）。
- `tests/replay/real/2026-11-28_4day.truth.json`：由数据本人标注的 4 天真实停留区间（14 处停留、15 趟行程，全部轨迹均已覆盖标注）。

运行评估命令：

```sh
./tests/replay/run.sh eval --max-errors 0 tests/replay/real/2026-11-28_4day.trace.json tests/replay/real/2026-11-28_4day.truth.json
```

也可在修改算法时带上 `--max-errors` 作为回归门禁（四天基线为 `ERRORS 0`，使用 `--max-errors 0` 验证）。

## 隐私说明

球面旋转仍保留路线形状和相对距离，默认也保留完整时间戳。`--shift-days N` 将时间统一偏移 N × 86,400 秒，仍保留事件间隔。两种处理都不能保证匿名。

- 从真机拉取的原始 SQLite 数据库（`routes.store`）及本地临时导出的个人轨迹统一放在 `tests/replay/private/`，该目录已加入 `.gitignore`，**切勿提交**。
- `tests/replay/real/` 仅收录经数据本人明确授权用于公开测试的 JSON 轨迹与标注样本。
