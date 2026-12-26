# 组件运行时设计

系统由两个核心概念组成：**分层状态机** + **分布式符号表**。

- **分层状态机**：Environment 管全局阶段（`EnvState`），每个 Component 管自己的生命周期；Effect 是 Component 加载过程中的内部状态机。
- **分布式符号表**：符号表是动态语言风格的运行环境，条目为符号标识符 `Key` -> `Binding(value, operations)`。每个 Component actor 拥有自己的本地 `SymbolTable`；全局/分布式符号表由各 Component 的本地环境共同实现。`ProviderIndex` 负责跨组件的路由、claims 与已发布 provider 索引，是调度基础设施，不是符号表本身。

## 概念对照

| 论文/旧概念 | 工程概念 | 含义 |
|---|---|---|
| Fiber | **Component** | 组件实例；运行时对应一个 BEAM process |
| Component（定义 d,p,e） | **ComponentSchema** | 不可变的组件定义，被多个 Component 共享 |
| System / 全局状态 | **Environment** | 全局状态：EnvState + Component registry + ProviderIndex |
| GlobalPhase | **EnvState** | `Stable` / `Unstable` |
| Realm | **Namespace** | key 的解析作用域 |
| HostRequest / Host | **Custom** | 宿主副作用闭包 `fn() -> Dynamic`；返回的 Dynamic 是 Custom 结果，不是 key 的 Value |
| 论文 Value | **Dynamic** | Gleam 的 `gleam/dynamic.Dynamic`，每个 key 的语义由契约解释 |
| Effect iterator | **Effect** | 组件加载/卸载的 effect 状态机 |

## 1. 分布式符号表

### 1.1 key、Binding 与环境

- key 是符号标识符，标识一个可提供/可依赖的绑定；不是词法变量。
- 每个 key 有自己的操作集合和语义契约；强类型实现可把 key 建模为接口/trait handle。
- 符号表条目是 `Binding(value, operations)`：当前绑定值 + 该符号定义的操作函数。这等价于动态类型语言的环境（identifier -> binding）。
- `Value` 统一使用 Gleam 的 `Dynamic`：

```gleam
// cane/key: 符号身份与契约
pub type Key =
  String

pub opaque type Namespace {
  Default
  Named(String)
}

pub type ScopedKey {
  ScopedKey(namespace: Namespace, key: Key)
}

pub type KeySchema {
  KeySchema(namespace: Namespace, name: Key, ops: List(String))
}

// cane/component/symbol_table: 组件本地环境
pub type Value =
  Dynamic

pub type OperationArg =
  Dynamic

pub type OperationOutcome =
  Dynamic

pub type OperationHandler =
  fn(OperationArg, Option(Value)) -> Result(#(Value, OperationOutcome), String)

pub type Binding {
  Binding(value: Value, operations: Dict(String, OperationHandler))
}

pub opaque type SymbolTable {
  SymbolTable(bindings: Dict(Key, Binding))
}

// cane/provider_index: 分布式路由与 claims
pub type DependencyProviders(provider) =
  Dict(Key, provider)

pub opaque type ProviderIndex(provider) {
  ProviderIndex(
    published: Dict(ScopedKey, provider),
    claims: Dict(ScopedKey, provider),
  )
}
```

模块职责与 stdlib 风格一致（每模块一个重要类型 + 其操作，独立重要类型才拆伴随模块）：

- `cane/key`：符号身份与契约。`default_namespace()` 返回内置 `Default` 作用域；`named_namespace(name)` 去除首尾空白并拒绝空名以及保留名 `"default"`，返回 `Result`。`namespace_label(default_namespace())` 仅用于显示 `"default"`，不能作为作用域身份。`key_schema(namespace, name, ops)` 校验并返回 `Result`，拒绝空或全空白的 key。
- `cane/component/symbol_table`：本地环境 `Key -> Binding(value, operations)`，提供真实环境操作：`empty`、`bind`（拒绝重复 key）、`unbind`、`get`、`value`、`has_key`、`keys`（任意顺序，调用方按需排序）、`rebind_value`、`call`。
- `cane/provider_index`：按 `ScopedKey` 管理 claims、已发布 provider 索引和依赖解析的通用 `ProviderIndex(provider)`，提供 `new_providers`、`claim`、`publish`、`withdraw_provider`、`resolve`、`is_published`；同时定义依赖 provider 映射别名 `DependencyProviders(provider)`（`Dict(Key, provider)`，将组件声明的依赖 key 映射到 provider 组件 id）。provider 类型参数化以避免与 `effect` 循环依赖。它不存储 binding。

`symbol_table.call(table, key, op, arg)` 在绑定上按 `op` 取 handler 并以 `handler(arg, Some(current_value))` 调用，成功时返回更新后的表、`Some(previous_value)` 与 outcome；缺失绑定、未知操作或 handler 返回 `Error` 都显式暴露为 `Error`。handler panic 不被捕获，仍会崩溃 provider actor，以保留 DOWN 语义。`rebind_value(table, key, value)` 只替换已有绑定的值并保留 operations，绑定缺失时显式报错。移除绑定由 `unbind(table, key)` 负责。handler 签名中的 `OperationArg` 与 `OperationOutcome` 都是 `Dynamic` 的类型别名，只用于标明意图：入参、绑定值与回给调用者的 outcome 三者不可互换，outcome 永不作为 key 的值存储。

### 1.2 所有权与全局视图

```rust
struct Environment {
    state: EnvState,                            // Stable | Unstable
    components: HashMap<ComponentId, Component>, // registry + 生命周期 + 调度
    providers: ProviderIndex<ComponentId>,      // claims + 已发布路由索引（非符号表）
    id_generator: ComponentIdGenerator,         // 运行时拥有的 opaque id 分配器
}

enum EnvState { Stable, Unstable }

struct Component {
    id: ComponentId,
    parent: Option<ComponentId>,
    schema: Rc<ComponentSchema>,
    table: SymbolTable,                         // 本 Component 的本地符号表: Key -> Binding
    retired: bool,
    state: ComponentState,
}

struct Binding {
    value: Dynamic,
    operations: HashMap<String, OperationHandler>,
}

enum Dependency { Required(Key), Optional(Key) }

struct ComponentSchema {
    namespace: Namespace,
    name: String,
    deps: Vec<Dependency>,
    provides: Vec<Key>,
    effect: fn() -> Effect,
    operations: Dict<Key, Dict<String, OperationHandler>>,
    on_event: Option<fn(Event) -> Nil>,
}
```

- `ComponentId` 为 opaque 类型，只能由运行时拥有的 opaque `Generator` 分配（`Env` 内部持有，`core` 通过 `env.allocate_id` + `env.insert_component` 使用）；不提供任何 `Int` <-> `ComponentId` 构造或转换。相等性用 `==`，需要确定性排序时用 `id.compare`；`id.format` 仅用于显示或日志，不能反解析回 id。测试中的独立 actor 通过 `id.new_generator()` + `id.allocate` 走同一分配能力，不注入任意 id。
- `ComponentSchema` 由 `SchemaBuilder` 构建：`eff.schema(name, effect)` 默认 `default_namespace()`、空 deps/provides/operations、无 `on_event`，再依次 pipe `eff.in_namespace`、`eff.required`、`eff.optional`、`eff.provides`、`eff.operation`、`eff.on_event`，最后 `eff.build`；`deps` 为 `List(Dependency)`，`effect` 为 `fn() -> Effect`，`operations` 为 `Dict(Key, Dict(String, OperationHandler))`，`on_event` 为 `Option(fn(peer.Event) -> Nil)`。用户侧声明层 `cane/component/schema` 纯委托它。
- Environment 拥有所有 Component，只保留 registry、生命周期、调度、运行时拥有的 id 分配器与 `providers: ProviderIndex<ComponentId>`；不存储 binding 值或操作函数。
- Component 拥有自己的本地 `SymbolTable`（`table`）、`state`、`undo`、`committed_dependency_providers`。
- key 的当前值与操作函数只存在 provider Component 的本地 `SymbolTable` 中。
- 全局符号表不是第二份存储，而是 `ProviderIndex` 的 claims/发布路由与各 Component 本地 `SymbolTable` 的组合：先按调用者 namespace 解析 provider id，再由 provider actor 的 `CoreRequestedBindingRead` 读出本地绑定值：

```rust
fn lookup(env: &Environment, caller: ComponentId, key: Key) -> Option<&Value> {
    let namespace = env.components.get(&caller)?.schema.namespace;
    let providers = resolve(&env.providers, namespace, vec![key]).ok()?;
    let provider = providers.get(&key)?;
    env.components.get(provider)?.table.value(key).ok()
}
```

- 一个 key 在任意时刻至多有一个 Active provider。
- `committed_dependency_providers: HashMap<Key, ComponentId>` 只记录组件加载开始时捕获的 deps → provider id，不复制值；Env 的 `current_dependency_providers(env, id)` 按当前已发布 provider 重新解析同一映射，二者不一致时组件停止并重新加载。
- `Provide` 写自己的本地 `SymbolTable`；`Call` 在 provider 的本地 `SymbolTable` 上执行并更新其 binding 值。

### 1.3 Provide 与 Call

- `Provide`：创建/发布自己的绑定。`key ∈ schema.provides`；用 `schema.operations[key]`（或空表）与值构造 `Binding(value, operations)`，通过 `symbol_table.bind` 写入自己的本地 `SymbolTable`，重复绑定显式报错；逆操作为 `RemoveOwnBinding`（`symbol_table.unbind`）；无 outcome。
- `Call`：对已有 key 的 provider 调用操作。`symbol_table.call` 调用 binding 的 per-op handler，更新 `provider.table[key]` 的 value（保留 operations），返回之前值与 outcome；逆操作为 `RestoreProviderValue(provider, key, previous: Option<Value>)`：旧值为 `Some(v)` 时用 `symbol_table.rebind_value` 恢复，旧值为 `None` 时用 `symbol_table.unbind` 移除；undo 不产生 outcome。缺失 provider/binding/op 均显式报错。
- `Call` 通常操作依赖 key，也可以操作自己已提供的 key。

### 1.4 何时才需要 key

需要 key：

- 值被多个 Component 共享；
- 需要替换 provider / mock / 多实现 / 多租户；
- 需要依赖自动激活、自动卸载；
- 需要把修改纳入全局可撤回体系。
- 典型的例如数据库，且需要可切换即后端数据提供者无关。

不需要 key：

- 没有共享、没有替换需求的一次性 OS/终端 I/O；直接走 `EffectOp::RunCustom(fn() -> Dynamic)`。
- 只有需要自动补偿时，才让 Custom 闭包自己登记 inverse/undo。

## 2. 分层状态机

### 2.1 第一层：Environment 全局状态机

- `EnvState::Stable`：没有可推进的转换。
- `EnvState::Unstable`：存在可推进的转换；`settle()` 反复推进直到稳定。

```rust
fn insert_component(
    env: &mut Environment,
    parent: Option<ComponentId>,
    schema: Rc<ComponentSchema>,
) -> ComponentId {
    assert!(matches!(env.state, EnvState::Stable));
    env.state = EnvState::Unstable;
    let id = env.insert_component(parent, schema); // 初始 Inactive
    env.settle();
    env.state = EnvState::Stable;
    id
}
```

### 2.2 第二层：Component 生命周期状态机

```rust
enum ComponentState {
    Inactive,
    Loading {
        iter: Box<dyn Effect>,
        input: EffectFeedback,
        undo: Vec<Undo>,
        committed_dependency_providers: HashMap<Key, ComponentId>,
    },
    Active {
        undo: Vec<Undo>,
        committed_dependency_providers: HashMap<Key, ComponentId>,
    },
    Unloading {
        undo: Vec<Undo>,
        committed_dependency_providers: HashMap<Key, ComponentId>,
    },
}
```

```text
Inactive  --deps_ready--> Loading
Loading   --advance-----> Loading
Loading   --Done--------> Active
Loading   --Abort-------> Unloading   // 扩展：加载期主动失败
Active    --deps lost / retired--> Unloading
Unloading --pop undo----> Unloading
Unloading --undo empty--> Inactive
retired + Inactive -----> 从 Environment.components 删除
```

- `Inactive` 不进入全局符号表视图，也不在 `ProviderIndex` 中发布。
- `Loading` 只写自己的本地 `SymbolTable`；开始加载时在 `ProviderIndex` 登记 claim。
- `Active` 后在 `ProviderIndex` 发布，依赖它的 Component 才能解析到它并读取其本地 `SymbolTable`。
- `Unloading` 已从 `ProviderIndex` 撤销发布与 claim，保留本地 `SymbolTable` 和 `undo`，等待依赖者退出后逆序回滚。
- `retired` 只是标记；只有 `retired && Inactive` 才从 registry 删除。
- 加载中当前 dependency providers 映射与 `committed_dependency_providers` 不一致时中止当前迭代并进入 `Unloading`。
- 必填依赖缺失不启动；可选依赖缺失不阻塞启动与核心功能。Active 期可选依赖的 provider 出现、消失或替换由 core 向组件 actor 投递依赖句柄更新，不触发卸载；必填依赖 provider 变化仍卸载并重载。
- Active 期组件在自身消息循环中同步调用 `on_event` handler；handler 拿到的 `Peer` 只包调用闭包，不暴露裸 `ActorRef`。

### 2.3 第三层：Component 内部的 Effect 状态机

```gleam
pub type Effect {
  Effect(next: fn(EffectFeedback) -> #(EffectOp, Effect))
}

pub type EffectOp {
  Provide(key: Key, value: Value)
  Call(key: Key, op: String, arg: Dynamic)
  Instantiate(schema: ComponentSchema)
  RunCustom(run: Custom)
  Done
  Abort
}

type Custom =
  fn() -> Dynamic

pub type EffectFeedback {
  Nothing
  Value(value: Value)
  Component(component: ComponentId)
  Custom(value: Dynamic)
  Unavailable(reason: String)
}

pub type Undo {
  RemoveOwnBinding(component: ComponentId, key: Key)
  RestoreProviderValue(provider: ComponentId, key: Key, previous: Option(Value))
  RetireChild(root: ComponentId)
  CustomUndo(run: fn() -> Nil)
}
```

执行进度和中间数据保存在 Effect 自己的 struct 字段里：

```rust
struct InitEffect {
    phase: InitPhase,
    db: Option<DbHandle>,
}

enum InitPhase { StartDb, WaitDb, WaitLogin, Done }

impl Effect for InitEffect {
    fn next(&mut self, last: EffectFeedback) -> EffectOp {
        match self.phase {
            InitPhase::StartDb => {
                self.phase = InitPhase::WaitDb;
                EffectOp::RunCustom(|| start_db())
            }
            InitPhase::WaitDb => match last {
                EffectFeedback::Custom(v) if is_ok(&v) => {
                    self.phase = InitPhase::WaitLogin;
                    EffectOp::RunCustom(|| login())
                }
                _ => {
                    self.phase = InitPhase::Done;
                    EffectOp::Abort
                }
            },
            InitPhase::WaitLogin => { self.phase = InitPhase::Done; EffectOp::Done },
            InitPhase::Done => EffectOp::Done,
        }
    }
}
```

运行时只保存 `Effect` 闭包状态机；分支、循环、重试、失败都在 `next` 的状态机里表达。

### 2.4 EffectOp 的产出去向

| EffectOp | 修改哪里 | 逆操作去向 | 结果回喂 |
|---|---|---|---|
| `Provide` | 当前 Component 的本地 `SymbolTable`（`symbol_table.bind`） | 当前 Component.undo（`RemoveOwnBinding`） | `EffectFeedback::Nothing` |
| `Call` | provider Component 的本地 `SymbolTable`（`symbol_table.call`） | 当前 Component.undo（`RestoreProviderValue(previous)`） | `EffectFeedback::Value(outcome)` |
| `Instantiate` | Environment.components 插入子 Component（Inactive） | 当前 Component.undo（retire 子树） | `EffectFeedback::Component(child_id)` |
| `RunCustom(fn() -> Dynamic)` | 交给 OTP Task/worker 进程独立执行闭包；不是 key 上的操作 | 可选写入当前 Component.undo | 返回 Dynamic，作为 `EffectFeedback::Custom(Dynamic)` 回喂 |
| `Done` | Loading → Active | 保留 undo 与 `committed_dependency_providers` | 迭代结束 |
| `Abort` | Loading → Unloading | 执行已有 undo | 迭代结束 |

### 2.5 论文缺口：主动 Abort

论文 iterator 只有 `Just` / `Nothing`，`Nothing` 必然进入 Active；没有运行期探测失败后放弃加载的表示。L-Divert 只覆盖 dependency providers 变化。

扩展 `EffectOp::Abort`：Loading → Unloading，不发布 provides，不进入 Active，执行已累积 undo。

## 3. Gleam + Erlang/OTP 映射

| 设计概念 | OTP 机制 |
|---|---|
| Component | 一个 BEAM process（`gleam/otp/actor`） |
| ComponentSchema | 不可变模块数据 |
| Environment / EnvState | core actor（orchestrator）持有的整个 Env 状态机 |
| ComponentState | actor state |
| Component 本地 `SymbolTable` | 组件 actor state 中的 `Key -> Binding(value, operations)` 环境 |
| `ProviderIndex` | core actor 持有的 claims / 发布路由索引 |
| Component 消息 | actor message enum |
| 动态 Component 创建 | `factory_supervisor` |
| 固定结构 | `static_supervisor` |
| 重启/停止 | supervisor child spec、restart、shutdown timeout |
| 父子失败传播 | `process.link` |
| provider 死亡感知 | `process.monitor` + DOWN 消息 |
| 同步 Call | `process.call` |
| 异步事件 | `process.send` |
| 定时/超时 | `process.send_after` |
| Custom 闭包 | OTP Task/worker process 独立执行，Custom 结果消息回喂 |
| Namespace | `ProviderIndex` 与本地解析按 `(Namespace, Key)` 分区 |

调度分工：

```text
Core actor（Orchestrator）：持有整个 Env 状态机；处理 ClientRequestedComponentInsertion / ClientRequestedComponentRetirement / 激活 / 卸载 / 依赖图 / ProviderIndex claims + published / Component DOWN
Provider Component：持有本地 SymbolTable；Call 直接进 provider mailbox 串行执行 symbol_table.call，不经过 Core actor
Custom 闭包：交给 OTP Task/worker 进程独立执行，完成后以 Custom 结果消息回喂调用 Component；它不是 key 上的操作
```

内核测试：Env 状态机位于 core actor；Custom 执行器等 OTP 边界可注入 mock，内核语义可在不启动真实副作用进程的情况下确定性测试。Custom 返回的 `Dynamic` 只作为 `EffectFeedback::Custom(Dynamic)` 回喂，不与 key 的 `EffectFeedback::Value(Value)` 混用。

`process.call` 等价于：发送带 reply Subject 的消息，然后 current process selective receive 等 reply/DOWN/timeout；只有当前进程阻塞，BEAM 调度器继续运行其他进程。

BEAM 函数是一等值，可放消息/结构；但跨节点需模块已加载，代码 purge 后旧 fun 可能 `badfun`，闭包可能捕获大堆数据。消息协议优先使用 enum/record，undo 优先数据化命令，只有小型 Custom 闭包才传函数。

BEAM 没有私有/公开 API 的强制隔离：任何可编译到 BEAM 的程序都可以直接调用任意函数，或向组件 mailbox 投递任意消息。因此 `symbol_table` 中 schema 声明的 operation 就是组件的公开 API 契约，`provides` / `operations` 声明是唯一被支持的交互面；`Peer` 是受支持的类型化调用入口，不是安全边界（`peer.new` 同样公开）。未在 schema 中声明的调用路径属于未定义行为，不做防护。

## 4. 失败与崩溃语义

- `EffectOp::Abort`：加载期主动失败，走 Unloading，回滚已积累 undo。
- 优雅卸载：先从 `ProviderIndex` 撤销发布与 claim，等待依赖者离开，再逆序执行 undo（操作本地 `SymbolTable`）。
- 意外崩溃：进程内本地 `SymbolTable` 与 undo 丢失；OTP 只能通过 monitor/supervisor 通知 DOWN，不能替进程执行清理。
- 外部副作用清理至少满足一条：
  1. 资源由独立 Component/provider 持有，owner 死亡自动释放；
  2. supervised cleanup worker 记录补偿；
  3. 外部系统 TTL/lease/finalizer；
  4. 启动时清理孤儿。

## 5. 模块布局

按 Gleam stdlib 风格拆分：每个模块围绕一个重要类型及其操作，只有独立重要类型才使用伴随模块。

- `key.gleam`：符号身份与契约 — `Key`、opaque `Namespace`、`ScopedKey`、`KeySchema` 以及校验/作用域辅助函数。
- `component/symbol_table.gleam`：组件本地动态语言式环境 — `Value`（`Dynamic`）、`OperationHandler`、`Binding(value, operations)`、opaque `SymbolTable` 及环境操作 `empty/bind/unbind/get/value/has_key/keys/rebind_value/call`。
- `provider_index.gleam`：分布式路由与 claims 索引 — opaque `ProviderIndex(provider)`、依赖 provider 映射别名 `DependencyProviders(provider)`、`new_providers/claim/publish/withdraw_provider/resolve/is_published`。
- `component/id.gleam`：不透明组件身份与运行时拥有的 id 分配 — opaque `ComponentId`、opaque `Generator`、`new_generator/allocate/compare/format`；只能通过生成器分配，无 `Int` 互转，`format` 仅用于显示，`compare` 用于确定性排序。
- `effect.gleam`：effect 协议与 schema 构建 — `Effect/EffectOp（Provide/Call/Instantiate/RunCustom/Done/Abort）/EffectFeedback（含 Unavailable）/Undo`、`Dependency（Required/Optional）`、`ComponentSchema`（含 `deps`、`on_event`）、`SchemaBuilder`、`advance/provide/decode_outcome/register_undo`。
- `component/peer.gleam`：窄调用能力（叶子模块，只依赖 `key` 与 `symbol_table`）— opaque `Peer`（`new`/`call`）与 `Event`（`DependencyAdded`/`DependencyRemoved`）。
- `component/yield.gleam`：组件 body 协程形状 — opaque `Handle`、`run`、`yield`；body 跑在 worker 进程里，每次 `yield` 交给内核一个 op，正常返回等价于 `eff.Done`。
- `component/schema.gleam`：用户侧 schema 声明层 — `new/in_namespace/required/optional/on_event/provides/operation/start/build` 与 `read/write` handler；纯委托 `effect.gleam` 的 `SchemaBuilder`。
- `env.gleam`：Environment — `EnvState`、组件 registry、生命周期与调度、运行时拥有的 id 分配、`ProviderIndex`。
- `component.gleam`：组件 actor — 生命周期阶段、effect 迭代、本地 `SymbolTable`、undo 栈、committed dependency providers、Active 期依赖句柄事件投递。
- `core.gleam`：core orchestrator actor；`protocol.gleam`：actor 消息协议与跨层错误/结果；`supervisor.gleam`：固定运行时监督。
- `runtime/`：OTP actor 边界、opaque `process` 门面与 Erlang FFI（`runtime/ffi.gleam` 仅由 `runtime/process.gleam` 引用）。
- `cane.gleam`：包入口，`start` / `start_supervised` 委托给 `core.start` 与 `supervisor.start`。

运行示例位于独立消费者包 `cane_example/`（依赖 `cane = { path = "../cane" }` 与 `simplifile`）：在该目录执行 `gleam run`。示例引导一个多租户日志服务：每个租户加载分层配置（内置默认、系统级、用户级、项目级，后层覆盖前层并记录每个键的来源层），创建日志目录与日志文件并发布契约。**组件 body 只负责初始化与注册清理**（每个已提交 op 压一条撤销项，卸载时按提交逆序排空）；**运行期行为走 peer 事件循环**——`on_event` 收到 `DependencyAdded` / `DependencyRemoved` 后用 `peer.call` 调用依赖的 operation，自身也提供 operation 供其他组件调用。确定性输出覆盖类型化契约、provider+call、动态子组件、命名空间隔离、`core.replace` 触发必填依赖者卸载重载、可选依赖出现/消失/调用失败降级、初始化失败时按提交逆序撤销已获取的文件系统资源。模块地图、配置层级与输出行说明见 `cane_example/README.md`。
