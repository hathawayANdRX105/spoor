---
name: spoor-usage
description: >
  spoor CLI 的执行手册。用户要运行/配置/排查 spoor，或询问数据库路径、config/环境变量、
  fact/tag/edge/multi/incremental/terrain/novel/temporal 命令、ask 0 轮时，使用本技能。
allowed-tools: Bash, Read, Grep, Glob
license: MIT
---

# spoor 执行手册

spoor 是 Zig CLI，SQLite 保存事实记忆，提供标签纵向导航、事实图横向扩散、多标签合并、二维地形、增量重算、小说领域数据和 temporal RAG 映射。

本手册按“先确定环境，再理解模型，再执行命令，最后验证”组织。命令可在 spoor 仓库根目录或目标项目目录执行。

## 1. 构建与版本

```bash
zig build -Doptimize=ReleaseSafe --prefix "$HOME/.local"
spoor --help
spoor --version
```

用途：

- `zig build`：编译并安装 CLI 到 `~/.local/bin`。
- `spoor --help`：输出当前全部命令与用法。
- `spoor --version`：输出版本号，验证安装成功。

预期输出：

```text
$ spoor --help
spoor v<版本> — 简化 RAG + 调查任务 harness
用法：
  （省略 db 路径时使用项目内 .spoor/spoor.db）
  ...

$ spoor --version
spoor <版本>
```

## 2. 解析数据库路径

spoor 没有全局默认数据库。路径解析规则如下：

- 用户给了 db 路径：使用该路径，例如 `spoor ~/.local/share/spoor/spoor.db fact list`。
- 用户没给 db 路径：使用当前项目目录下的 `.spoor/spoor.db`；`.spoor/` 不存在时自动创建。
- 临时验证使用 `:memory:`，进程退出即消失。

执行：

```bash
spoor fact list
spoor ~/.local/share/spoor/spoor.db fact list
spoor :memory: fact list
```

## 3. 加载配置

配置通过环境变量完成，没有 config 文件。仓库内示例：

```text
config/spoor.env.example
```

在 spoor 仓库根目录执行：

```bash
set -a; . ./config/spoor.env.example; set +a
```

含义：

- `SPOOR_JUDGE_URL`：judge rerank 服务端地址；为空表示关闭 judge 重排。
- `SPOOR_JUDGE_MODEL`：judge 模型名，默认 `spoor-judge`。
- `SPOOR_JUDGE_KEY`：judge 访问 key。
- `SPOOR_MAX_ROUNDS`：`ask` 最大问答轮数，默认 3。
- `SPOOR_WEBSEARCH_URL`：SearXNG 根地址，用于问答联网。
- `SPOOR_NO_WEB`：任意值表示不问网；本地跑 `ask` 时设为 1。
- `SPOOR_TEMPORAL_SUBJECT`：启用 temporal 的实体 subject；为空不启用。
- `SPOOR_TEMPORAL_RELATION`：temporal 过滤关系。
- `SPOOR_TEMPORAL_VALID_AT`：temporal 世界时间点。
- `SPOOR_TEMPORAL_MODE`：`hard_filter` 严格过滤或 `boost_only` 只加分。

本地问答示例：

```bash
SPOOR_NO_WEB=1 spoor ask retrieval
```

## 4. 概念模型与写小说时的用法

这一节说明每个概念在写小说的流程里负责什么任务：什么时候触发、输出读什么、读完做什么决定。命令细节见第 6 节，完整循环示例见第 5 节。

### 4.1 事实 fact

事实是故事世界的一条断言，格式 `subject relation object`，如 `Mira located_at Harbor 25`（主体、关系、对象、生效时间）。人物位置、阵营归属、物品流转、事件结果，一条事实只装一个断言。

写任何一章之前，先把相关事实读出来再动笔，防止同一地点、同一人物关系前后矛盾；产生新设定后 `fact create` 入库。

事实只追加、不覆盖。已写进正文的旧值无法悄悄改掉：`fact correct` 追加新版本、`fact_id` 不变，`fact versions` 可查全部历史；`fact end` 与 `fact retract` 也是追加版本，不删记录。因此每个事实带两套时间，用途不同：

- 世界时间 `valid_from` / `valid_to`：这条设定在故事里何时成立。
- 系统时间 `tx_from` / `tx_to`：这个版本是什么时候写入系统的。

查询对应两个参数：`--valid-at` 按故事时间取当时成立的版本，写正文对齐设定用这个；`--known-at` 按写入时间取“系统当时知道什么”，修订设定后回头查旧稿状态用这个。选错参数会读到错误版本的设定。

### 4.2 标签 tag

标签把事实按场景、地点、人物、线索聚成集合，查询入口 `fact list --tag ID`。写以某个场景或人物为主的一章前，先按标签拉出全部既有事实；写完后新事实挂上同一标签，下一章仍能整批取到。

标签分两类：manual 由你手工挂载（`fact tag` / `fact untag`）；auto 由系统按内容归类写入（`tag auto` 显式重跑）。标签查询同样支持 `--valid-at` 按故事时间过滤。

标签是纵向维度（按类归拢事实），边是横向维度（事实互相牵动，见 4.3），`multi` 同时走两个方向（见 4.4）。

### 4.3 边与事实图

边是两个事实之间的横向关系：`from` → `to`，`kind` 描述关系类型（如 `causes`），`weight` 是路径强度，`valid-from` 是边在故事中的生效时间。标签回答“事实属于哪一类”，边回答“一件事怎么牵动另一件”。

查情节链完整性时从种子事实出发：`edge expand --seed FACT --depth N` 沿边逐跳扩散，输出带每个节点的 `depth`（到种子的跳数）和 `path_strength`（路径上的最小 `weight`）。`--max-nodes` 限制扩散规模，`truncated` 表示触顶截断。

### 4.4 多标签 multi

multi query 对一个查询同时做两件事：对每个 `--tag` 分别纵向取事实，再沿事实图横向扩散合并。跨场景情节（一条线索同时牵扯两个地点或多个人物）用它把分散在两个标签下的事实汇到一起。

结果按 `coverage` 降序：该事实被几个查询标签命中；并列时看 `best_path_strength`（从任一标签扩散出的最强路径强度）。`truncated` 说明结果被 `--top-k` 截断，可调大预算重查。

### 4.5 地形 terrain

地形把每个标签的事实密度按时间桶铺成二维地图，用于写完一批章节后体检全书节奏：哪条线索写厚了、哪条线长时间没有推进、规划下一章写哪条线最合适。

什么时候运行：

- 追加、修改或撤回过一批事实之后。密度是按当前事实算出来的派生数据，不刷新，读到的就是旧设定。
- 规划下一章写哪条线之前。先读地图，再决定动笔方向。
- 完成一批章节的写作之后。体检全书节奏，找写厚了的线索和断档的线。

标准动线：先刷新地形，再查地图，再下钻定位。

```bash
spoor terrain refresh --bucket-width 10
spoor terrain query --from 0 --to 400 --full
spoor terrain cell 1 20
```

- `refresh` 用给定桶宽从当前事实全量重建密度，`--bucket-width` 是故事时间的桶宽（例：10 表示每 10 单位一桶）。
- `terrain update --tag ID` 只更新指定标签，此时桶宽必须与库中已有地形一致，否则报 `BucketWidthMismatch`；要换桶宽只能用 `refresh`。
- `query --from/--to` 是半开故事时间窗，与窗口相交的桶都入选，两个参数必填。默认只回峰和区域坐标，加 `--full` 才回完整密度网格。
- 输出三部分，各回答一个问题：
  - `regions`：哪些标签区域存在。每个标签的地图坐标 `tag_id`、`x`、`y`；已有标签坐标固定不变，新标签在 refresh/update 时分配。
  - `cells`（仅 `--full`）：哪个区域在哪个时间段有多少当前事实。`tag_id` + `time_bucket`（按桶宽对齐的桶起点）+ `elevation`（该标签在该桶内的当前事实条数）。
  - `peaks`：每条线的高潮在哪。各标签的局部高点 `tag_id`、`time_bucket`、`elevation`；`--delta` 控制判峰门槛，默认 1，等高峰值取最早桶。
- 密度只数当前事实：已撤回的事实、没有 `valid_from` 的事实不进网格。
- 读图决策：`cells` 里某标签连续多个桶缺失，说明这条线在故事里久未推进；`elevation` 明显偏高的桶说明该场景事实扎堆，检查写法是否臃肿、节奏失衡。
- `terrain cell TAG_ID BUCKET` 返回该桶内的事实 id（JSON 字段 `fact_ids`），用来从地图定位回具体设定，再决定改哪几章。

### 4.6 增量 incremental

密度地形和多标签结果是按当前事实算出的派生数据：事实改过之后不刷新，读到的就是旧设定。

- `incremental dirty`：列出自上次刷新以来被修改的事件、事实、标签。
- `incremental recompute`：只重算受影响标签的密度和坐标。
- `incremental rebuild`：从全部当前事实全量重建。

日常动线：改完事实跑 `dirty` 看影响面，再 `recompute` 收尾；换桶宽或怀疑派生数据失真时才 `rebuild`。

### 4.7 小说 novel

在通用事实层之上提供小说写作的专用元数据，覆盖四类任务：

叙事顺序 `narrative`：章节的讲述顺序与故事时间不是一回事（倒叙、插叙）。`narrative set EVENT ORDER` 把事件排到叙事序号，`narrative facts ORDER` 取该叙事位置上应写的事实。

谁知道什么 `knowledge`：写角色视角前的信息差管理。`knowledge set ENTITY FACT --valid-from T` 记录角色从时间 T 起知道该事实；写该角色戏份前 `knowledge known ENTITY --at T` 拿可知集合，避免角色说出当时不可能知道的信息。

势力归属 `faction`：`faction set ENTITY FACTION --valid-from T` 记录角色属于哪个势力及时间区间，立场转换、叛变按区间查。

互斥规则 `exclusive` / `conflicts`：`exclusive set RELATION` 声明某关系不允许同一主体同时持多个值（如“位于”）。写完一批设定跑 `novel conflicts`，返回同主体同关系的值冲突，直接指出矛盾设定。

### 4.8 temporal / RAG 映射

temporal 给文档块（chunk）挂上事实时间，让检索按事实时间过滤候选文档。先 `temporal link FACT CHUNK` 建立映射；`temporal search` 返回与匹配的当前有效事实关联的 chunk id（可按 `--subject`、`--relation`、`--valid-at`、`--known-at`、`--limit` 收窄）；`temporal filter CANDIDATES...` 对给定候选 chunk id 做同样过滤，只保留符合事实时间的部分。

用途：设定文档、参考资料按故事时间归档后，问答和检索只引用当前成立的文档，避免引到已修改的旧设定。

## 5. 写小说的标准动线

把第 4 节的概念串成一个可复制的循环：先立设定，再动笔，再入库刷新，最后用地形规划下一章。以下命令都在项目目录执行，库为默认的 `.spoor/spoor.db`。

立场景与标签，让事实有类可归：

```bash
spoor tag create --label harbor
spoor tag create --label mirage
spoor fact create --subject Mira --relation located_at --object Harbor --valid-from 10
spoor fact tag 1 1
```

写新一章之前，先把这一章涉及的场景、人物的事实全部读出来，按读到的设定动笔：

```bash
spoor fact list --tag 1 --valid-at 15
spoor multi query --tag 1 --tag 2 --valid-at 15
spoor novel knowledge known Mira --at 15
```

写的过程中产生新设定，随写随入库并挂标签、连因果：

```bash
spoor fact create --subject Mira --relation allied_with --object Harbor --valid-from 16
spoor fact tag 2 1
spoor edge create --from 1 --to 2 --kind causes --weight 0.8 --valid-from 16
```

设定变了不新建事实，追加版本让历史可追溯：

```bash
spoor fact correct 1 --object Inland
spoor novel narrative set 1 3
```

每批事实写完后收尾，保证派生数据和当前设定一致：

```bash
spoor incremental dirty
spoor incremental recompute
spoor novel conflicts
spoor terrain refresh --bucket-width 10
spoor terrain query --from 0 --to 400
```

规划下一章：读 `peaks` 和 `cells` 找写厚了的线索和断档的线，用 `spoor terrain cell 1 20` 下钻定位到具体事实，再回到“写新一章之前”那一步。

## 6. 命令详细说明

### 6.1 fact

```bash
spoor fact create --subject Mira --relation located_at --object Harbor --valid-from 10
```

参数：

- `--subject`：事实主体。
- `--relation`：关系。
- `--object`：对象。
- `--valid-from`：世界开始时间。
- `--valid-to`：世界结束时间。
- `--confidence`：置信度。

输出：

```json
{ "fact_id": 1 }
```

```bash
spoor fact show 1 --valid-at 15
spoor fact versions 1
spoor fact correct 1 --object Inland
spoor fact end 1 --valid-to 40
spoor fact retract 1
```

- `show` 返回 scope 选择后的当前版本。
- `versions` 返回全部历史版本。
- `correct` 追加新版本。
- `end` 和 `retract` 都追加版本，不删历史。

### 6.2 tag

```bash
spoor tag create --label harbor
spoor fact tag 1 1
spoor fact untag 1 1
spoor fact list --tag 1 --valid-at 15
spoor tag auto 1
```

- `--valid-at` 按世界时间过滤事实。
- `fact list` 返回 fact 数组，含当前 FactVersion。
- `fact tag` 输出 `applied` 表示是否写入。

### 6.3 edge

```bash
spoor edge create --from 1 --to 2 --kind causes --weight 0.8 --valid-from 10
spoor edge expand --seed 1 --depth 2 --max-nodes 10
spoor edge versions 1
```

- `--seed`：扩散起点。
- `--depth`：最大跳数。
- `--max-nodes`：最大扩散节点数。

输出：

- `expand` 返回 `facts`、`accepted_nodes`、`truncated`。
- `depth` 是该节点到种子的跳数。
- `path_strength` 是路径上的最小 `weight`。

### 6.4 multi

```bash
spoor multi query --tag 1 --tag 2 --valid-at 15 --top-k 10
```

参数：

- `--tag`：查询标签，可重复。
- `--valid-at`：世界时间点。
- `--depth`：图扩散跳数。
- `--top-k`：返回结果条数。

输出：按 `coverage`、`best_path_strength`、`valid_from`、`fact_id` 排序，`truncated` 表示是否被预算截断。

### 6.5 terrain

```bash
spoor terrain refresh --bucket-width 10
spoor terrain update --tag 1 --bucket-width 10
spoor terrain query --from 0 --to 40
spoor terrain cell 1 10
```

参数：

- `--bucket-width`：时间桶宽度。
- `--from/--to`：半开故事时间窗。
- `--full`：返回全部密度网格。
- `--delta`：峰值判定阈值。

用途：

- `refresh` 全量重建。
- `update` 只更新指定标签。
- `query` 返回区域、峰和可选网格。
- `cell` 放大查桶内事实 id。

### 6.6 incremental

```bash
spoor incremental dirty
spoor incremental recompute
spoor incremental rebuild
```

输出：

- `dirty` 返回 `event_ids`、`fact_ids`、`tag_ids`。
- `recompute` 返回 `facts`、`tags`、`edges` 统计。
- `rebuild` 与 `recompute` 语义相同，但覆盖全部数据。

### 6.7 novel

```bash
spoor novel narrative set 1 1
spoor novel narrative facts 1
spoor novel knowledge set hero 1 --valid-from 20
spoor novel knowledge known hero --at 20
spoor novel faction set hero 7 --valid-from 10
spoor novel exclusive set located_at
spoor novel conflicts
```

含义：

- `narrative set EVENT ORDER`：把事件标到叙事序号 ORDER。
- `narrative facts ORDER`：查该叙事序号下的事实。
- `knowledge set ENTITY FACT --valid-from T`：角色 ENTITY 从时间 T 知道 FACT。
- `knowledge known ENTITY --at T`：查角色 ENTITY 在 T 时知道的事实。
- `faction set ENTITY FACTION --valid-from T`：设置角色势力归属区间。
- `exclusive set RELATION`：声明关系互斥。
- `conflicts`：返回同主体同关系的值冲突。

### 6.8 temporal

```bash
spoor temporal link 1 1
spoor temporal search --subject hero --valid-at 15
spoor temporal filter 1 2 --subject hero --valid-at 15
```

含义：

- `link FACT CHUNK`：把事实和文档块关联。
- `search`：按有效事实找关联 chunk id。
- `filter CANDIDATES...`：对候选 chunk 按事实资格过滤。

## 7. 验证执行结果

每次写操作后执行：

```bash
spoor fact list --tag 1 --valid-at 15
spoor incremental dirty
spoor terrain query --from 0 --to 40
spoor --version
```

判定标准：

- 命令退出码为 0。
- 写命令返回 JSON 且包含预期 id 或 `applied:true`。
- `incremental dirty` 显示受影响 fact/tag。
- `terrain query` 显示区域与峰变化。
- `spoor --version` 可输出版本号。

## 8. 排障

- `spoor` 找不到：先执行 `zig build -Doptimize=ReleaseSafe --prefix "$HOME/.local"`。
- 数据库为空：确认当前目录是否生成 `.spoor/spoor.db`。
- ask 0 轮：确认查询词在 seed 或 chunk 中出现；用 `SPOOR_NO_WEB=1` 排除 web 噪音。
- temporal 结果为空：确认 `SPOOR_TEMPORAL_SUBJECT` 非空且已执行 `temporal link`。
- 查询报 `InvalidTimeWindow`：确认 `--from` 小于 `--to`。
- fact/edge 报 `Retracted`：对象已撤回，不能再修订/删除。
- 设计稿与实现签名漂移：以 `src/store/*.zig` 和 `spoor --help` 为准。

## 9. 相关文件

- 配置示例：`config/spoor.env.example`
- 设计稿：`docs/design/p1-vertical.md` … `p6-domain.md`
