# cane 内核架构（实现现状与导航）

本文件记录 `cane` 内核的实现结构、类型归属、测试设施与门禁，是代码层面的导航；论文语义、规则含义与定理陈述一律以 `docs/design.md` 为准，本文只引用、不复制。`cane/` 是独立 Gleam 包（`cane/gleam.toml`）：依赖 `gleam_stdlib`、`gleam_otp`（`gleam_otp` 仅声明，纯内核不起进程），dev 依赖 `gleeunit`、`qcheck`。作者源码与测试使用 LF、不含 `atom` 子串、不 import `gleam/dynamic|io|erlang|time|random`。

## 1. 包与目录

| 路径 | 职责 |
|---|---|
| `cane/src/cane.gleam` | 只做类型别名（别名不转发构造子）：`InvalidName`/`InstanceName`、`InvalidKey`/`ServiceKey`、`ServiceValue`、`Table`/`Resolution`、`Undo`、`Update`/`UndeclaredKey`、`Bindings`、`Context`、`Step`/`Iterator`、`Component`、`Parent`/`Lifecycle`/`Instance`、`State`/`UnknownInstance`、`Event`、`KernelError`、`Action`、`Violation`、`DivertBranch`、`StateView`/`InstanceView`/`LifecycleView`/`Probe`；不别名 `rules`/`derivation` |
| `cane/src/cane/*.gleam` | 20 个实现模块（见 §2–§5） |
| `cane/test/cane_test.gleam` | `gleeunit.main()` |
| `cane/test/cane_*_test.gleam` | 单元、规则 smoke、不变量、定点场景、qcheck 属性（`_test` 结尾函数由 gleeunit 自动发现） |
| `cane/test/support/` | `harness`/`model`/`driver`/`generator` 四模块，供测试复用，不被 gleeunit 发现 |
| `.github/workflows/test.yml` | CI 的 `cane` job（见 §7.3） |

## 2. 模块依赖方向

依赖单向无环；下面只列 `cane/*` 内部 import（另有 `gleam/*` 标准库 import）：

- 叶子（无内部依赖）：`instance_name`、`service_key`、`service_value`。
- 基础记录：`table` → `instance_name`/`service_key`/`service_value`；`undo` → `service_key`/`service_value`；`update` → `service_key`/`table`；`bindings` → `service_key`/`table`/`update`。
- 上下文与迭代器：`context` → `bindings`/`instance_name`/`service_key`/`service_value`/`table`；`iterator` → `context`/`instance_name`/`undo`/`update`；`component` → `iterator`/`service_key`。
- 实例与状态：`instance` → `bindings`/`instance_name`/`iterator`/`service_key`/`table`/`undo`；`state` → `instance`/`instance_name`/`table`。
- 派生：`derivation` → `bindings`/`context`/`instance`/`instance_name`/`service_key`/`state`/`table`/`undo`。
- 事件、错误、动作：`event` → `component`/`instance_name`；`kernel_error` → `instance_name`/`service_key`/`state`/`update`；`action` → `instance_name`/`kernel_error`/`service_key`/`undo`。
- 规则与入口：`rules` → `action`/`bindings`/`component`/`derivation`/`instance`/`instance_name`/`iterator`/`kernel_error`/`service_key`/`state`/`table`/`undo`/`update`；`step` → `action`/`derivation`/`event`/`instance`/`instance_name`/`iterator`/`kernel_error`/`rules`/`state`/`table`；`cane.gleam` 只 import 类型模块做别名。
- 检查与等价：`invariant` → `derivation`/`instance`/`instance_name`/`service_key`/`state`/`table`；`equiv` → `bindings`/`context`/`derivation`/`instance`/`instance_name`/`iterator`/`service_key`/`state`/`table`/`undo`/`update`。`equiv` import `derivation` 是为了让 `equiv.states_equiv` 经 `derivation.context_for` 装配探测用的 Context（单一装配入口，不重复投影逻辑）；`equiv` 不被任何 `cane/*` 模块 import，依赖图无环。

## 3. 类型归属

| 模块 | 拥有的类型与公开入口 |
|---|---|
| `instance_name` | `InstanceName`（opaque；`new` 拒收空串与 `$` 前缀，`generated` 生成 `$<index>`，`to_string`）、`InvalidName` |
| `service_key` | `ServiceKey`（opaque；`new` 按第一个 `/` 切分并校验两侧非空且无空白）、`InvalidKey`、`to_string` |
| `service_value` | `ServiceValue`（opaque）、`new`/`to_string` |
| `table` | `Table = Dict(ServiceKey, ServiceValue)`、`Resolution = Dict(ServiceKey, InstanceName)`、`sorted_keys` |
| `undo` | `Undo`（`Withdraw(ServiceKey)`/`Restore(ServiceKey, ServiceValue)`/`Custom(String)`）、`written_keys` |
| `update` | `Update`（opaque；`new` 构造即校验 `dom(table) ⊆ provides`，`provides`/`table`/`matches_provides`）、`UndeclaredKey` |
| `bindings` | `Bindings`（opaque；`from_update`/`empty`/`table`/`provides`，保持 `dom(table) ⊆ provides`） |
| `context` | `Context`（opaque；`new`/`name`/`bindings`/`resolution`/`dep_values`/`dep_value`） |
| `iterator` | `Iterator`（opaque：owner `Option(InstanceName)` + `fn(Context) -> Option(Step)`）、`Step`（`Yield(update, undo, next)`/`Raise(reason)`）、`from_fn`/`done`/`owned_by`/`next` |
| `component` | `Component(deps, provides, effect)` |
| `instance` | `Parent`（`Root`/`Child(InstanceName)`）、`Lifecycle`（`Inactive`/`Reloading`/`Active`/`Unloading`，后三态携带 `accumulator`/`resolution`，`Reloading` 另带 `remaining`）、`Instance` |
| `state` | `State(instances, unowned, next_generated)`、`UnknownInstance`、`empty`/`lookup` |
| `event` | `Event`（`Insert`/`InsertAnonymous`/`Retire`/`Remove`） |
| `kernel_error` | `KernelError`（`DuplicateName`/`DuplicateKeyInComponent`/`DuplicateProvider`/`UnknownInstance`/`NotRetired`/`NotInactive`/`BindingsNotEmpty`/`RemovingWithChildren`/`NotReloading`/`UndeclaredKey`/`UndeclaredUndoKey`/`StepLimitExceeded`/`NotActive`/`NotUnloading`/`TargetUnavailable`/`TargetDrifted`/`TargetUnchanged`/`Failed`/`ReliedOn`） |
| `action` | `Action`（`ExposeService`/`UnexposeService`/`RunUndo`/`StopComponent`/`Reject`） |
| `step` | `DivertBranch`（`Land`/`Abort`）、`step`/`step_with`/`stabilize` |
| `invariant` | `Violation`（`ParentMissing`/`ProvisionOverlap`/`CommittedNotTotal`/`CommittedTargetMissing`/`CommittedTargetInactive`）、`violations` |
| `equiv` | `LifecycleView`/`InstanceView`/`StateView`/`Probe`、`state_view`/`states_equiv` |
| `rules` | 无自有类型；持有九条规则与 §4.4 `fail` 的纯函数（见 §5） |
| `derivation` | 无自有类型；持有派生函数与 Context 装配（`visible_bindings`/`provider_of`/`deps_satisfied`/`expected_resolution`/`is_installed`/`is_relied_on`/`same_resolution`/`is_settled`/`apply_undo`/`apply_undos`/`dep_values`/`context_for`） |

opaque 只用于必须守护构造不变量的类型：`InstanceName`/`ServiceKey`（构造即校验）、`ServiceValue`、`Update`/`Bindings`（保证 `dom(σ_n) ⊆ p_n` 只能经校验入口成立）、`Context`（只能经 `context.new` 或 `derivation.context_for` 装配）、`Iterator`（owner 校验，`iterator.next` 只接受与 owner 同名的 Context）。`Table`/`Resolution` 是别名而非带校验 newtype；`State`/`Instance`/`Component`/`Undo` 等为公开记录，测试与支持代码可直接构造。

## 4. Context 语义（读依赖值）

`Context` 由 `context.gleam` 定义，四个字段：`name`（当前实例名）、`bindings`（σ_n）、`resolution`（ω，已提交解析）、`dep_values`（`σ_m | d_n` 投影）。访问器为 `context.name`/`bindings`/`resolution`/`dep_values`/`dep_value`（单键读取，未声明、未解析或提供者缺席时返回 `None`）。

- **装配单一入口**：有 `State` 时唯一入口是 `derivation.context_for(state, name, resolution) -> Result(Context, UnknownInstance)`：先 `state.lookup(name)`，未知名字返回 `Error(UnknownInstance)` 而非静默；再用实例的 `bindings`、`deps` 与传入的 committed `resolution` 调 `context.new/4`。内核 `step.gleam` 的 `probe_equal_target`/`probe_diverted_target`、`equiv.states_equiv`（经 `observation_resolution`）、测试支持 `model.state_obs` 与 `driver.probe_move` 都经它装配。
- **`context.new/4` 只用于无 `State` 的合成场景**（如 `cane_data_test.gleam` 中的测试上下文）。
- **读经 committed ω**：`derivation.dep_values(state, deps, resolution)` 对每个 `k ∈ deps` 在 `resolution` 中找提供者 `m`，再读 `state.instances[m].bindings.table` 中的 `k`；键域恰为 `deps`（重复只算一次）。`resolution` 无 `k`、提供者不在注册表或提供者表无 `k` 时该键缺席——不 panic、不报错，缺席是合法常态；纯读，不写状态。
- **写依赖键仍不提供**：`Update` 只替换自身 `bindings`；`rules.advance` 核对 `update.matches_provides(update, inst.provides)` 且 `undo.written_keys` ⊆ `inst.provides`，不提供跨表写。规则与定理不变，理论口径见 `docs/design.md` §5.1、§5.3。

## 5. 规则与 Action 的实现位置

九条规则与 §4.4 `fail` 全部在 `rules.gleam`，均为纯函数；规则含义见 `docs/design.md`，此处只记落点与契约：

- 编排：`insert`（O-Insert；依次拒绝组件内重复依赖键/提供键 `DuplicateKeyInComponent`、重名 `DuplicateName`、与全部已登记实例（含 Inactive/retired）的提供键冲突 `DuplicateProvider`；建 `Inactive` 实例、`parent: Root`、`effect: iterator.owned_by(effect, name)`）、`insert_anonymous`（名字取 `instance_name.generated(state.next_generated)` 并递增计数器，失败不递增）、`retire`（O-Retire；只置 `retired`，幂等、不级联）、`remove`（O-Remove；前提 retired、Inactive、bindings 表空、无子实例，对应 `NotRetired`/`NotInactive`/`BindingsNotEmpty`/`RemovingWithChildren`）。
- 生命周期：`begin`（L-Begin；Inactive、error-free、`expected_resolution` 为 `Some(ω)` → `Reloading(owned effect, [], ω)`，无 Action）、`advance`（L-Iter；Reloading 且 target=ω，校验 update/undo 键后 `bindings := update`、undo 前插 `accumulator`、`remaining := owned_by(next, name)`，无 Action）、`finish`（终止步；Reloading 且 target=ω → `Active(g, ω)`，按 `table.sorted_keys` 发出 `ExposeService(key, name)`）、`divert`（L-Divert landing；Reloading 且 target≠ω，`Some(#(update, undo))` 时应用并前插 undo，→ `Unloading(g, ω)`，无 Action）、`divert_without_step`（L-Divert abort；不调用迭代器，→ `Unloading(g, ω)`，无 Action）、`leave`（L-Leave；Active 且 target≠ω → `Unloading(g, ω)`，按 `sorted_keys` 发出 `UnexposeService(key, name)`）、`unload`（L-Unload；Unloading 且 `¬is_relied_on`，用 `derivation.apply_undos` 复原表并经 `update.new` 校验，按累加器顺序发出 `RunUndo(name, undo)` 再发 `StopComponent(name)`，→ `Inactive` 并丢弃 ω）、`fail`（§4.4；Reloading 时记 `outcome: Some(reason)`、→ `Unloading(g, ω)`，不应用本步 update/undo，无 Action）。

**`step.gleam` 的判定表与轮次**：`step(state, event, fuel) = step_with(state, event, Land, fuel)`。`step_with` 先 `apply_event`（`Insert`→`rules.insert`、`InsertAnonymous`→`rules.insert_anonymous`、`Retire`→`rules.retire`、`Remove`→`rules.remove`），再 `stabilize_checked` 反复执行 `settle_loop` 直到 `derivation.is_settled`。一轮 `run_round` 顺序固定：`leave_phase`（Active 且 target≠ω → `rules.leave`）→ `unload_phase`（Unloading 且 `¬is_relied_on` → `rules.unload`）→ `begin_phase`（Inactive 且 error-free 且 target 可用 → `rules.begin`）→ `probe_phase`（按名字升序处理 Reloading：`expected_resolution` 等于 ω 时用 `derivation.context_for(state, name, ω)` 组装 Context 并 `iterator.next`：`None`→`rules.finish`、`Some(Yield(update, undo, next))`→`rules.advance`、`Some(Raise(reason))`→`rules.fail`；偏离 ω 时 `Abort`→`rules.divert_without_step`，`Land` 调用一次 `iterator.next`：`Some(Yield(update, undo, _))`→`rules.divert(..., Some(#(update, undo)))`、`None`→`rules.divert(..., None)`、`Some(Raise(reason))`→`rules.fail`）。各阶段均按实例名字 `string.compare` 升序扫描；Action 顺序为 `leave`→`unload`→`begin`→`probe`。

- **fuel 单位为轮且必须显式传入**：`settle_loop` 在 `rounds < fuel` 时继续，否则返回 `StepLimitExceeded`；内核不检查迭代器闭包长度、不提供默认值。`step_with`/`stabilize` 在事件或稳定化失败时回退输入 `state` 并只返回 `[Reject(err)]`。`Reject` 只由 `apply_event` 或 `stabilize_checked` 的错误产生；其余 Action 只由 `rules.finish`（`ExposeService`）、`rules.leave`（`UnexposeService`）、`rules.unload`（`RunUndo`、`StopComponent`）产生。
- **`invariant.gleam` 只检查 Def 63 四条款**：`violations(state)` 按实例/键名升序确定性输出 `ParentMissing`（① 父不在注册表）、`ProvisionOverlap`（② 任意两个已登记实例的 provides 交集，含 Inactive/retired）、`CommittedNotTotal`/`CommittedTargetMissing`（③ installed 实例的 ω 在 d_n 上不全定义、含多余键或值不在注册表）、`CommittedTargetInactive`（④ ω 目标未 installed）。不加入实现层断言；Action 轨迹、可见性与 LIFO 等由测试的 `model.ActionModel` 检查。

## 6. 测试基础设施与统一推进

用例分布：`cane_rules_smoke_test.gleam`（规则逐条、撤回见证键校验、显式 fuel）、`cane_scenario_test.gleam`（定理定点场景、Raise 注入、身份/原地覆盖、访问与匿名名字、`dep_values_*` 六个读依赖值场景）、`cane_property_test.gleam`（qcheck 定理属性、匿名名字、访问/合法性、读受限性质）、`cane_invariant_test.gleam`（Def 63 正反例、`equiv` 有界观察、`support_set`、`step_checked`、ActionModel）、`cane_data_test.gleam`/`cane_name_test.gleam`/`cane_derive_test.gleam`（数据层、名字/键校验、派生函数单测）。

- **`support/harness.gleam`**：`Move`（`ByEvent(Event, DivertBranch)`/`ByRule(Rule)`）与 `Rule`（12 个构造子，覆盖 `insert`/`insert_anonymous`/`retire`/`remove`/`begin`/`advance`/`fail`/`finish`/`divert`/`divert_without_step`/`leave`/`unload`）。`step_checked(state, move, ctx) -> #(State, List(Action), ModelCtx)` 是唯一推进入口：`ByEvent` 走 `step.step_with`（事件后自驱到静默），`ByRule` 走单个 `rules.*` 函数；每次推进校验输入/输出 `invariant.violations == []`、同一 `(state, move)` 重跑两次的 `equiv.states_equiv` 与 Action 列表一致、`Reject` 时仅 `[Reject(err)]` 且 `state_view` 不变、合法路径无 `StepLimitExceeded`，再经 `model.ActionModel` 校验 Action 轨迹并更新 `EpisodeTracker`/`RefReplay`/轨迹。`fuel_for(instances, max_script_len) = 4 * (instances + 2) * (max_script_len + 4)`（轮）；`describe_move` 生成轨迹标签；失败 `panic` 带 move、轨迹与 seed，不打印闭包。
- **`support/model.gleam`**：`ActionModel`（`action_model_from_state`/`action_model_check`/`action_model_error_to_string`，跟踪 Active 集、可见键到提供者映射、每名字 undo 栈）、`EpisodeTracker`（`episode_tracker_from_state`/`_record`/`_step`/`episodes`/`observations`/`episodes_of`/`observations_of`，记录 episode 起止步与每步 target/ω）、`RefReplay`（`replay_record`/`replay_entries`/`replay_entries_between`/`replay_tables`）、`support_set`（Def 74 支持集，只读 τ/π/d/p，取最小不动点）、`ModelCtx`/`model_ctx_new`，以及 `state_obs`/`iterator_obs` 与 `StateObs`/`InstanceObs`/`IteratorObs` 纯数据有界观察。
- **`support/driver.gleam`**：规则级微步调度，判定表与 `step.gleam` 的四阶段 × `Schedule`（`KernelOrder`/`ReverseOrder`/`ReversePhases`）逐条一致；`next_lifecycle_move` 选下一条生命周期微步，`lifecycle_rule_applies` 不探测地判断是否存在可适用规则（Thm 73 用）；`run_new`/`run_apply`/`run_lifecycle_steps`/`settle`（上限 `fuel_for`，超限或无规则可施即 panic）；`run_table_history`/`run_unloads`/`run_acted_on` 记录纯数据；驱动判定的生命周期微步若被内核 `Reject`，`assert_move_accepted` 直接 panic 报告判定表不一致。
- **`support/generator.gleam`**：纯数据描述 `Edit`/`Script`/`ComponentSpec`/`Schedule`/`Ref`/`Orchestration`/`Scenario`/`IllegalEvent`/`IllegalCase`/`Sentinel` 与 `BuildError`；`script_steps` 把编辑折叠为“完整新表 Update + 单键 Undo”，`iterator_from_script` 包成 `iterator.from_fn` 闭包，`component_of` 校验名字/键并构造 `Component`。qcheck 生成器：`scenario_gen`、`total_scenario_gen`、`pool_scenario_gen`、`illegal_event_gen`、`scenario_with_illegals_gen`、`illegal_case_gen`、`raise_script_gen`、`sentinel_gen`/`sentinel_iterator`。生成值与记录值均为纯数据（不含闭包），失败 `panic` 打印 Script + 规则轨迹 + seed；shrink 只收缩数据。
- **已知限制**：
  - 端点式检查：`ActionModel` 只用 `old_state`/`new_state` + Action 列表校验，`RunUndo` 对旧 `Active`/`Unloading` 严格相等、对旧 `Reloading` 只要求后缀匹配；`RefReplay` 只自动记录成功的 `ByRule(RAdvance)` 与 `ByRule(RDivert(name, Some(_)))`；`EpisodeTracker` 只记录端点的 episode 边界与每步 target/ω。需要精确 LIFO / episode 边界 / 重放表的性质（Thm 68、70、71）必须用规则级微步驱动，不能用复合 `ByEvent` 步。
  - `ActionModel` 假阳性：对 `old_state` 中不存在的名字，只要 Action 序列出现其 `RunUndo`/`StopComponent` 组，`validate_names` 会报 `UnloadWhileInactive`；复合 `ByEvent(Insert …)` 一步内若发生 Insert→Begin→Raise(`fail`)→Unload 就会命中。含 raise 的编排必须用规则级微步（`RInsert`/`RBegin`/…/`RFail`/`RUnload`）；Thm 68/70/71 同样必须规则级微步。

## 7. 验收与门禁

固定 seeds `[1, 42, 20_261_223]`，每个属性 `with_test_count(300)`（`cane_property_test.gleam` 的 `for_seeds` 与 `prop_reads_confined_to_declared_deps_test`）。在 `D:\syrup\cane` 下执行；三条 gleam 命令必须退出 0，`gleam test` 必须全绿（0 failed、0 skipped；当前基线 86 passed）。

### 7.1 代理自检（pwsh）

```powershell
cd D:\syrup\cane
gleam build
gleam format --check src test
gleam test
$bad = Get-ChildItem src,test -Recurse -Filter *.gleam | Select-String -Pattern '^\s*import\s+gleam/(dynamic|io|erlang|time|random)(\b|\.)|erlang:|os:'; if ($bad) { $bad } else { 'NO_FORBIDDEN_IMPORT' }
$atom = Get-ChildItem -Recurse -Filter *.gleam | Where-Object { $_.FullName -notmatch '\\build\\' } | Select-String -Pattern '(?i)atom'; if ($atom) { $atom } else { 'NO_ATOM' }
$crlf = Get-ChildItem src,test -Recurse -Filter *.gleam | Where-Object { (Get-Content $_.FullName -Raw) -match "`r" }; if ($crlf) { $crlf.FullName } else { 'LF_ONLY' }
```

通过标准：三条 gleam 命令退出 0、`gleam test` 全绿（0 failed、0 skipped）；三条静态门禁分别输出 `NO_FORBIDDEN_IMPORT`、`NO_ATOM`、`LF_ONLY`（有命中时打印命中项而非通过标记）：禁止 import 覆盖 `src`/`test` 的 `gleam/(dynamic|io|erlang|time|random)` 与 FFI 标记 `erlang:`/`os:`；`atom` 对 `cane` 下作者 `.gleam`（排除 `build/`）大小写不敏感；LF 要求 `src`/`test` 的 `.gleam` 不含 `\r`。

### 7.2 人工验收（nushell 0.114.1）

```nu
cd 'D:\syrup\cane'
gleam build
gleam format --check src test
gleam test

if ('src' | path type) != 'dir' { print 'FAIL: src/ 路径不存在或不是目录'; exit 1 }
if ('test' | path type) != 'dir' { print 'FAIL: test/ 路径不存在或不是目录'; exit 1 }

# src/ 与 test/：禁止 gleam/dynamic、gleam/io、gleam/erlang、gleam/time、gleam/random（含前缀形式）；同时禁止 FFI 标记 erlang:/os:
let forbidden = '^\s*import\s+gleam/(dynamic|io|erlang|time|random)(\b|\.)|erlang:|os:'
let bad = (glob 'src/**/*.gleam' | append (glob 'test/**/*.gleam') | each {|f|
  open --raw $f | lines | enumerate
  | where {|r| $r.item =~ $forbidden }
  | each {|r| $"($f):($r.index + 1): ($r.item)" }
} | flatten)
if ($bad | is-not-empty) { $bad | each {|l| print $l }; exit 1 }

# 全仓库（作者源码，排除 build/）不得出现 atom（大小写不敏感，含 binary_to_atom、gleam/erlang/atom）
let sources = (glob '**/*.gleam' | where {|p| not ($p | str contains 'build') })
let atom_hits = ($sources | each {|f|
  open --raw $f | lines | enumerate
  | where {|r| $r.item =~ '(?i)atom' }
  | each {|r| $"($f):($r.index + 1): ($r.item)" }
} | flatten)
if ($atom_hits | is-not-empty) { $atom_hits | each {|l| print $l }; exit 1 }
print 'OK: src/test 静态核对通过（无禁止 import、无 atom）'
```

通过时打印 `OK: src/test 静态核对通过（无禁止 import、无 atom）`；命中时逐行打印 `路径:行号: 原文` 并退出 1；`src`/`test` 不存在时打印 `FAIL` 并退出 1。

### 7.3 CI

根仓库 `.github/workflows/test.yml` 的 `cane` job（`working-directory: cane`，`ubuntu-latest`，OTP 29 / Gleam 1.19.2）依次运行 `gleam deps download`、`gleam build`、`gleam format --check src test`、`gleam test`，再执行静态核对步骤（`grep` 禁止 import/FFI 标记、`grep -niE atom` 排除 `build/`，通过打印 `OK: 静态核对通过`）；LF 门禁见 §7.1/§7.2。

## 8. 扩展纪律

- **先归落点**：新需求先对照 `docs/design.md` §8.2 的四类扩展落点（替换能力实现 = 新组件提供独占服务键；增加能力贡献 = 组件激活时经效应注册；权威性拦截/策略 = 显式服务键提供者；全新能力维度 = 带命名空间服务键 + codec 与消费者依赖声明）。能归入四类之一的不改内核；要求内核理解 LLM/工具/权限等业务概念的需求属于放错层。
- **改内核的判据**：只有需求无法归入上述落点、且语义属于 `docs/design.md` 定义的组合语义时才改 `cane/`；必须保持 `step`/`rules` 纯函数性、确定性、`invariant.violations` 的 Def 63 四条款范围（不扩充为五条款），不引入 IO/时钟/随机源或禁止 import，不创建 atom；语义口径先更新 `docs/design.md`，再改实现与本文导航。
- **加测试的入口**：定点场景进 `cane/test/cane_scenario_test.gleam`，属性进 `cane/test/cane_property_test.gleam`（固定 seeds + `with_test_count(300)`），两者都经 `support/harness.step_checked` 推进；数据层/派生/规则单测分别放在 `cane_data_test.gleam`/`cane_derive_test.gleam`/`cane_rules_smoke_test.gleam`，Def 63 与模型检查放 `cane_invariant_test.gleam`。需规则级微步或纯数据生成器时，先在 `support/{model,driver,generator}.gleam` 增加纯数据辅助，保持生成值可 shrink、不含闭包。
