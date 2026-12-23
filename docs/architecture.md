# cane 内核架构（实现现状与导航）

本文件记录 `cane` 内核的实现结构、类型归属、测试设施与门禁，是代码层面的导航；语义与规则以 `docs/design.md` 为准，本文只引用、不复制。`cane/` 是独立 Gleam 包（`cane/gleam.toml`）：依赖 `gleam_stdlib`、`gleam_otp`（后者仅声明，纯内核不起进程），dev 依赖 `gleeunit`、`qcheck`。作者源码与测试使用 LF、不含 `atom` 子串、不 import `gleam/dynamic|io|erlang|time|random`。

## 1. 包与目录

| 路径 | 职责 |
|---|---|
| `cane/src/cane.gleam` | 只做公共类型别名：`InvalidName`/`InstanceName`、`InvalidKey`/`ServiceKey`、`ServiceValue`、`RawServiceTable`/`ServiceTable`/`ServiceTableView`/`Providers`/`UndeclaredKey`、`Undo`/`IterationDelta`、`Context`/`Step`/`Iterator`/`Component`、`Parent`/`InstanceData`/`Instance`、`Env`、`Event`/`Error`/`Action`、`Violation`、`InterruptBranch` |
| `cane/src/cane/model/` | 数据与接口层：标识、值、更新/撤回、effect、协议 |
| `cane/src/cane/kernel/` | 内核：实例、环境、查询、状态转换、驱动循环、不变量检查 |
| `cane/test/cane_test.gleam` | `gleeunit.main()` |
| `cane/test/cane_*_test.gleam` | 名字/值、数据层、查询、场景测试（`_test` 结尾函数由 gleeunit 自动发现） |
| `cane/test/support/fixtures.gleam` | 组件、表、键与迭代器构造辅助 |
| `.github/workflows/test.yml` | CI 的 `cane` job（见 §7.2） |

## 2. 模块依赖方向

依赖单向无环；下面只列 `cane/*` 内部 import（另有 `gleam/*` 标准库 import）：

- `model/identity`：叶子（无内部依赖）。
- `model/values` → `model/identity`。
- `model/changes` → `model/identity`、`model/values`。
- `model/effect` → `model/changes`、`model/identity`、`model/values`。
- `model/protocol` → `model/changes`、`model/effect`、`model/identity`。
- `kernel/instance` → `model/changes`、`model/effect`、`model/identity`、`model/values`。
- `kernel/env` → `kernel/instance`、`model/identity`。
- `kernel/query` → `kernel/env`、`kernel/instance`、`model/effect`、`model/identity`、`model/protocol`、`model/values`。
- `kernel/operations` → `kernel/env`、`kernel/instance`、`kernel/query`、`model/changes`、`model/effect`、`model/identity`、`model/protocol`、`model/values`。
- `kernel/step` → `kernel/env`、`kernel/instance`、`kernel/operations`、`kernel/query`、`model/effect`、`model/identity`、`model/protocol`、`model/values`。
- `kernel/invariant` → `kernel/env`、`kernel/instance`、`kernel/query`、`model/identity`。
- `cane.gleam` 只 import 类型模块做别名。

## 3. 类型归属

| 模块 | 拥有的类型与公开入口 |
|---|---|
| `model/identity` | `InstanceName`（opaque；`name` 拒收空串与 `$` 前缀，`generated` 生成 `$<index>`，`name_to_string`）、`InvalidName`；`ServiceKey`（opaque；`key` 按第一个 `/` 切分并校验两侧非空且无空白，`key_to_string`）、`InvalidKey` |
| `model/values` | `ServiceValue`（opaque；`new`/`to_string`）、`RawServiceTable = Dict(ServiceKey, ServiceValue)`（`sorted_keys`）、`UndeclaredKey`；`ServiceTable`（opaque；`verify` 构造即校验 `dom(table) ⊆ provides`，`empty_service_table`/`set_value`/`to_raw`/`view`）、`ServiceTableView`（opaque 只读视图；`from_raw`/`view_to_raw`/`get`/`has_key`）；`Providers = Dict(ServiceKey, InstanceName)`（`empty_providers`/`get_provider`/`same_providers`） |
| `model/changes` | `IterationDelta`（δ：`service_table` + `dependency_values`，`delta`/`table_only`/`service_table`/`dependency_values`）；`Undo`（`Withdraw`/`Restore`/`RestoreDependency`/`RetireInstance`/`Custom`，`written_keys`/`apply`/`apply_all`，作用在 `RawServiceTable`） |
| `model/effect` | `Context`（opaque；`new`/`name`/`service_table`/`dep_values`/`dep_value`）、`Step`（`Yield(IterationDelta, Undo, Iterator)` / `Instantiate(Component, fn(InstanceName) -> Iterator)` / `Raise`）、`Iterator`（opaque：owner 校验；`from_fn`/`done`/`owned_by`/`next`）、`Component(deps, provides, effect)` |
| `model/protocol` | `Event`（`Insert`/`InsertChild`/`InsertAnonymous`/`Retire`/`Remove`）、`Error`（含 `ServiceTableNotEmpty`/`UndeclaredDependencyKey`/`UnboundDependency`/`InvalidUndo`）、`Action`（`ExposeService`/`UnexposeService`/`RunUndo`/`StopComponent`/`Reject`） |
| `kernel/instance` | 阶段 `Inactive` / `Loading(remaining, undo, providers)` / `Active(undo, providers)` / `Unloading(undo, providers)`、`Parent`（`Root`/`Child`）、`InstanceData(service_table: ServiceTable)`、`Instance(phase)`、`new`/`retire` 与各阶段 parts 访问器 |
| `kernel/env` | `Env`（按阶段分 `inactive`/`loading`/`active`/`unloading` 四张表，加 `next_generated`）、`Entry`；`empty`/`find`/`has_name`/`has_child`/`all_entries`/按阶段 put·remove/`set_service_table`/`next_name` |
| `kernel/query` | 只读查询：`visible_services`/`provider_of`/`deps_satisfied`/`required_providers`/`entry_providers`/`has_dependents`/`is_settled`/`dep_values`/`context_for`/`is_installed` |
| `kernel/operations` | 状态转换：`insert`/`insert_child`/`insert_anonymous`/`instantiate`/`retire`/`remove`，加载阶段 `start_loading`/`apply_step`/`apply_instantiate`/`complete_loading`/`interrupt_loading`/`interrupt_instantiate`/`abort_loading`/`fail_loading`，停供 `stop_providing`/`finish_unloading` |
| `kernel/step` | `InterruptBranch`（`Land`/`Abort`）、`step`/`step_with`、内部轮次调度 |
| `kernel/invariant` | `Violation`（`ParentMissing`/`ProvisionOverlap`/`CommittedNotTotal`/`CommittedTargetMissing`/`CommittedTargetInactive`）、`violations` |

opaque 只用于必须守护构造不变量或只读语义的类型：`InstanceName`/`ServiceKey`（构造即校验）、`ServiceValue`、`ServiceTable`（保证 `dom(σ_n) ⊆ p_n` 只能经 `verify`/`set_value` 成立；`InstanceData.service_table` 直接存它）、`ServiceTableView`（只读投影）、`Context`（只能经 `effect.new` 或 `query.context_for` 装配）、`Iterator`（owner 校验，`effect.next` 只接受与 owner 同名的 Context）。

## 4. Context 语义（读写依赖值）

`Context` 由 `model/effect.gleam` 定义，四个字段：`name`（当前实例名）、`service_table`（自身服务表的只读视图 `ServiceTableView`）、`providers`（ω，已提交解析）、`dep_values`（`σ_m | d_n` 投影视图）。访问器为 `effect.name`/`service_table`/`dep_values`/`dep_value`（单键读取，未声明、未解析或提供者缺席时返回 `None`）。

- **装配单一入口**：有 `Env` 时唯一入口是 `query.context_for(env, name, providers) -> Result(Context, Error)`：先 `env.find`，未知名字返回 `Error(UnknownInstance)` 而非静默；再用实例 `service_table` 的视图、`deps` 与传入的 committed `providers` 调 `effect.new/4`。内核 `kernel/step.gleam` 的探测路径都经它装配。
- **`effect.new/4` 只用于无 `Env` 的合成场景**（如 `cane_data_test.gleam` 中的测试上下文）。
- **读经 committed ω**：`query.dep_values` 对每个 `k ∈ deps` 在 `providers` 中找提供者 `m`，再读 `m` 当前 `ServiceTable` 原始表中的 `k`；键域恰为 `deps`（重复只算一次）。`providers` 无 `k`、提供者不在注册表或提供者表无 `k` 时该键缺席——不 panic、不报错，缺席是合法常态；纯读，不写状态。
- **依赖键构造新值（Def 55(1) / Def 56）**：`Yield` 的 `IterationDelta` 携带 `dependency_values: List(#(ServiceKey, ServiceValue))`；内核核对每个键 ∈ `deps`、提供者存在于 committed `providers` 且当前表已绑定该键，然后用 `values.set_value` 构造提供者实例的新 `ServiceTable`（`env.set_service_table`），并按 LIFO 自动生成 `RestoreDependency(key, old_value)` 撤回项。组件不能在 `Yield.undo` 中自带 `RetireInstance`（`InvalidUndo`）；自身 `ServiceTable`/`Undo` 仍只允许自身键在 `provides` 内。

## 5. 状态转换与驱动

九条规则与 §4.4 `fail` 的纯函数都在 `kernel/operations.gleam`；规则语义见 `docs/design.md`，此处只记落点与契约：

- 编排：`insert`（O-Insert 根实例）、`insert_child`（O-Insert 子实例，`parent = Child(parent)`，父不存在返回 `UnknownInstance`；`Event.InsertChild` 走此入口）、`insert_anonymous`（名字由 `env.next_name` 取得并递增计数器，失败不递增）、`instantiate`（Def 52：为迭代器实例化子组件抽取 `$` 前缀的新鲜名字，`parent = Child(parent)`，返回子名字交给 continuation）、`retire`（O-Retire；只置 `retired`，幂等、不级联）、`remove`（O-Remove；前提 retired、Inactive、自身表空、无子实例，对应 `NotRetired`/`NotInactive`/`ServiceTableNotEmpty`/`RemovingWithChildren`）。O-Insert 依次拒绝组件内重复依赖键/提供键 `DuplicateKeyInComponent`、重名 `DuplicateName`、缺失父实例 `UnknownInstance`、与全部已登记实例（含 Inactive/retired）的提供键冲突 `DuplicateProvider`。
- 生命周期：`start_loading`（L-Begin；Inactive、error-free、`required_providers` 为 `Some(ω)` → `Loading(owned effect, [], ω)`，无 Action）、`apply_step`（L-Iter；Loading 且 target=ω，`IterationDelta` 的 `ServiceTable` 经 `values.verify` 按 `provides` 校验，依赖键写入与 `Undo` 校验后应用自身表与依赖值、撤回项连同自动生成的依赖恢复项前插栈、`remaining := owned_by(next, name)`，无 Action）、`apply_instantiate`（L-Iter 实例化；Loading 且 target=ω，插入子实例并把 `RetireInstance(child_name)` 前插栈、`remaining := owned_by(next(child_name), name)`，无 Action）、`complete_loading`（终止步；Loading 且 target=ω → Active，按 `values.sorted_keys` 发出 `ExposeService(key, name)`）、`interrupt_loading`（L-Divert landing；Loading 且 target≠ω，`Some(#(delta, undo))` 时应用并前插 undo，→ Unloading，无 Action）、`interrupt_instantiate`（L-Divert landing 实例化；插入子实例并把 `RetireInstance(child_name)` 前插栈，→ Unloading，无 Action）、`abort_loading`（L-Divert abort；不调用迭代器、不插入子实例，→ Unloading，无 Action）、`stop_providing`（L-Leave；Active 且 target≠ω → Unloading，按 `values.sorted_keys` 发出 `UnexposeService(key, name)`）、`finish_unloading`（L-Unload；Unloading 且 `¬has_dependents`，按栈顺序对整个 `Env` 应用撤回：自身 `RawServiceTable` 用 `Withdraw`/`Restore`、依赖键 `RestoreDependency` 经 `values.set_value` 写回提供者 `ServiceTable`、子实例 `RetireInstance` 置 retired；经 `values.verify` 重新校验自身表后 → Inactive 并丢弃 ω，按栈顺序发出 `RunUndo(name, undo)` 再发 `StopComponent(name)`）、`fail_loading`（§4.4；Loading 时记 `failure: Some(reason)`、→ Unloading，不应用本步 delta/undo，无 Action）。
- **驱动轮次**：`kernel/step.gleam` 的 `step_with(env, event, branch, fuel)` 先 `apply_event`（`Insert`→`operations.insert`、`InsertChild`→`operations.insert_child`、`InsertAnonymous`→`operations.insert_anonymous`、`Retire`→`operations.retire`、`Remove`→`operations.remove`），再反复执行四阶段直到 `query.is_settled`：`leave_phase` → `unload_phase` → `begin_phase` → `probe_phase`；各阶段按实例名字升序扫描，Action 顺序为 `leave`→`unload`→`begin`→`probe`。`step(env, event, fuel)` 等价于 `step_with(env, event, Land, fuel)`。
- **fuel 单位为轮且必须显式传入**：`settle_loop` 在 `rounds < fuel` 时继续，否则返回 `StepLimitExceeded`；内核不检查迭代器闭包长度、不提供默认值。`step_with` 在事件或稳定化失败时回退输入 `env` 并只返回 `[Reject(err)]`。`Reject` 只由 `apply_event` 或 `settle_loop` 的错误产生；其余 Action 只由 `complete_loading`（`ExposeService`）、`stop_providing`（`UnexposeService`）、`finish_unloading`（`RunUndo`、`StopComponent`）产生。
- **不变量**：`kernel/invariant.violations(env)` 只检查 Def 63 四条款：按实例/键名升序确定性输出 `ParentMissing`、`ProvisionOverlap`、`CommittedNotTotal`、`CommittedTargetMissing`、`CommittedTargetInactive`。

## 6. 测试

当前测试聚焦核心场景（基线 **28 passed**）：

- `cane_name_test.gleam`：实例名/服务键校验、匿名名生成、服务值往返。
- `cane_data_test.gleam`：`Undo` 应用与 LIFO、`ServiceTable` 校验/更新与视图读取、`Iterator` owner/终止、`Env` 匿名命名、原始表排序。
- `cane_query_test.gleam`：可见服务/提供者、依赖满足与 required providers、dependent 判定、静默判定、Context 读取依赖值。
- `cane_scenario_test.gleam`：依赖图加载顺序与 Expose 顺序、退役提供者后按 A→B→C→D 卸载、remove 前提、failure 记录与不自动重试、加载中断 abort/land、依赖键写入与撤回恢复、依赖值读取跟随写入、实例化子实例与父退役级联、实例化中断 abort/land、`InsertChild` 父指针、未声明依赖键写入拒绝、不变量检测 provider overlap。
- `support/fixtures.gleam`：测试用 Component/Iterator/Table 构造。

## 7. 验收与门禁

在 `D:\syrup\cane` 下执行；三条 gleam 命令必须退出 0，`gleam test` 必须全绿（0 failed、0 skipped）。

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

通过标准：三条 gleam 命令退出 0、`gleam test` 全绿；三条静态门禁分别输出 `NO_FORBIDDEN_IMPORT`、`NO_ATOM`、`LF_ONLY`。禁止 import 覆盖 `src`/`test` 的 `gleam/(dynamic|io|erlang|time|random)` 与 FFI 标记 `erlang:`/`os:`；`atom` 对 `cane` 下作者 `.gleam`（排除 `build/`）大小写不敏感；LF 要求 `src`/`test` 的 `.gleam` 不含 `\r`。

### 7.2 CI

根仓库 `.github/workflows/test.yml` 的 `cane` job（`working-directory: cane`，`ubuntu-latest`，OTP 29 / Gleam 1.19.2）依次运行 `gleam deps download`、`gleam build`、`gleam format --check src test`、`gleam test`，再执行静态核对步骤（`grep` 禁止 import/FFI 标记、`grep -niE atom` 排除 `build/`，通过打印 `OK: 静态核对通过`）；LF 门禁见 §7.1。

## 8. 扩展纪律

- **先归落点**：新需求先对照 `docs/design.md` §8.2 的四类扩展落点（替换能力实现 = 新组件提供独占服务键；增加能力贡献 = 组件激活时经效应注册；权威性拦截/策略 = 显式服务键提供者；全新能力维度 = 带命名空间服务键 + codec 与消费者依赖声明）。能归入四类之一的不改内核；要求内核理解 LLM/工具/权限等业务概念的需求属于放错层。
- **改内核的判据**：只有需求无法归入上述落点、且语义属于 `docs/design.md` 定义的组合语义时才改 `cane/`；必须保持 `step`/`operations` 纯函数性、确定性、`invariant.violations` 的 Def 63 四条款范围（不扩充为五条款），不引入 IO/时钟/随机源或禁止 import，不创建 atom；语义口径先更新 `docs/design.md`，再改实现与本文导航。
- **加测试的入口**：定点场景进 `cane/test/cane_scenario_test.gleam`，查询/数据/名字测试分别进 `cane_query_test.gleam`/`cane_data_test.gleam`/`cane_name_test.gleam`；共享构造辅助放 `cane/test/support/fixtures.gleam`，保持纯数据辅助可复用。
