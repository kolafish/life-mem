# 行程分段回放与评估

用于把原始轨迹送入与 App 相同的分段逻辑（`RouteReview`），对照人工标注的真实停留计算分段误差，防止改一条规则破坏其他场景。

## 命令

```sh
# 1. 从本机复制的 routes.store 导出脱敏轨迹（球面旋转至赤道并保留双精度时间戳；可选 --shift-days N 平移日期）
./tests/replay/run.sh export tests/replay/private/store tests/replay/private/trace.json

# 2. 按当前算法生成标注模板（包含识别出的停留及疑似停留的长空档）
./tests/replay/run.sh template tests/replay/private/trace.json tests/replay/private/truth.json

# 3. 查看当前算法按天切分出的时间线（指定日期时包含跨午夜延续条目）
./tests/replay/run.sh show tests/replay/private/trace.json [yyyy-MM-dd]

# 4. 对照标注打分（可传多组 trace/truth，也可用 --max-errors 设上限）
./tests/replay/run.sh eval tests/replay/private/trace.json tests/replay/private/truth.json

# 5. 运行回放与评分器自检
./tests/replay/run.sh self-test
```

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
./tests/replay/eval-fixtures.sh
```

## 真实多日轨迹回归集

`tests/replay/real/` 包含一组真实 iPhone 多日自动记录轨迹与人工标注真值，用于行程分段算法的回归测试：

- `tests/replay/real/2026-11-28_4day.trace.json`：真实 4 天连续记录的原始轨迹（`2026-11-28` 至 `2026-12-01`，共 8 条路由、4410 个定位点，导出时经 `TripReplay export` 对坐标做球面旋转，保留完整时间戳、精度与运动模式）。
- `tests/replay/real/2026-11-28_4day.truth.json`：由数据本人标注的 4 天真实停留区间（14 处停留、15 趟行程，全部轨迹均已覆盖标注）。

运行评估命令：

```sh
./tests/replay/run.sh eval tests/replay/real/2026-11-28_4day.trace.json tests/replay/real/2026-11-28_4day.truth.json
```

也可在修改算法时带上 `--max-errors` 作为回归门禁（当前 PR #70 后基线为 `ERRORS 6`，其余 3 天为 `0` 误差，剩余 6 处集中在首日无 `automaticSessionStart` 的旧版历史路线上）。

## 隐私说明

- 从真机拉取的原始 SQLite 数据库（`routes.store`）及本地临时导出的个人轨迹统一放在 `tests/replay/private/`，该目录已加入 `.gitignore`，**切勿提交**。
- `tests/replay/real/` 仅收录经数据本人明确授权用于公开测试的 JSON 轨迹与标注样本。
