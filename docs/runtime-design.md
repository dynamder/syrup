# 组件运行时设计

系统由两个核心概念组成：**分层状态机** + **分布式符号表**。

- **分层状态机**：Environment 管全局阶段（`EnvState`），每个 Component 管自己的生命周期；Effect 是 Component 加载过程中的内部状态机。
- **分布式符号表**：key 是符号标识符，Value（`Dynamic`）只存在提供它的 Component.table 中；其他 Component 通过 key 解析 provider，并调用该 key 的操作。

## 概念对照

| 论文/旧概念 | 工程概念 | 含义 |
|---|---|---|
| Fiber | **Component** | 组件实例；运行时对应一个 BEAM process |
| Component（定义 d,p,e） | **ComponentSchema** | 不可变的组件定义，被多个 Component 共享 |
| System / 全局状态 | **Environment** | 全局状态：EnvState + Component registry |
| GlobalPhase | **EnvState** | `Stable` / `Unstable` |
| Realm | **Namespace** | key 的解析作用域 |
| HostRequest / Host | **Custom** | 宿主副作用闭包 `fn() -> Dynamic`；返回的 Dynamic 是 Custom 结果，不是 key 的 Value |
| 论文 Value | **Dynamic** | Gleam 的 `gleam/dynamic.Dynamic`，每个 key 的语义由契约解释 |
| Effect iterator | **Effect** | 组件加载/卸载的 effect 状态机 |

## 1. 分布式符号表

### 1.1 key 与 Value

- key 是符号标识符，标识一个可提供/可依赖的绑定；不是词法变量。
- 每个 key 有自己的操作集合和语义契约；强类型实现可把 key 建模为接口/trait handle。
- `Value` 统一使用 Gleam 的 `Dynamic`：

```gleam
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}

pub type Key = String
pub type Value = Dynamic
pub type Bindings = Dict(Key, Value)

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
```

`cane/symbol_table` 提供上述原语以及通用 `SymbolTable(provider)` 抽象；`effect` 负责 `SchemaBuilder` 与 effect 协议。

- `Namespace`：key 的解析作用域。`default_namespace()` 返回 `Default`；`named_namespace(name)` 去除首尾空白并拒绝空名，返回 `Result`。`Default` 与 `Named("default")` 是不同作用域，`namespace_label(ns)` 仅用于显示（两者都显示为 `"default"`），不能作为作用域身份。
- `KeySchema` 携带 `Namespace`；`key_schema(namespace, name, ops)` 校验并返回 `Result`，拒绝空或全空白的 key；`scope_key_schema(key_schema, namespace)` 生成同 key/ops 的新作用域 schema。
- `SymbolTable(provider)` 统一管理 claims、已发布 provider 索引和依赖解析，不存储 key 值：`claim` 在 Loading 开始时登记，`publish` 在 Active 时发布，`withdraw_provider` 在 Unloading 或崩溃时同时撤销 claims 与发布；`resolve`、`provider_of`、`is_published` 查询该表。provider 类型参数化以避免与 `effect` 循环依赖。

### 1.2 所有权与全局视图

```rust
struct Environment {
    state: EnvState,                      // Stable | Unstable
    components: HashMap<ComponentId, Component>, // registry + 生命周期 + 调度
    symbols: SymbolTable<ComponentId>,    // claims + 发布索引 + 解析
}

enum EnvState { Stable, Unstable }

struct Component {
    id: ComponentId,
    parent: Option<ComponentId>,
    schema: Rc<ComponentSchema>,
    table: HashMap<Key, Value>,           // 本 Component 自己 provide 的绑定
    retired: bool,
    state: ComponentState,
}

struct ComponentSchema {
    namespace: Namespace,
    name: String,
    deps: Vec<Key>,
    provides: Vec<Key>,
    effect: fn() -> Effect,
    operations: Dict<Key, Dict<String, OperationHandler>>,
}
```

- `ComponentId` 为 opaque 类型，仅通过 `initial_component_id`、`component_id_from_int`（拒绝 `<= 0`）、`component_id_to_int`、`component_id_successor` 在边界转换；按 id 排序时使用 `component_id_to_int`。
- `ComponentSchema` 由 `SchemaBuilder` 构建：`eff.schema(name, effect)` 默认 `default_namespace()`、空 deps/provides/operations，再依次 pipe `eff.in_namespace`、`eff.requires`、`eff.provides`、`eff.operation`，最后 `eff.build`；`effect` 为 `fn() -> Effect`。
- Environment 拥有所有 Component，并只保留 registry、生命周期和调度；provider claims、发布索引与依赖解析交给 `symbols: SymbolTable(ComponentId)`。
- Component 拥有自己的 `table`、`state`、`undo`、`view`。
- key 的值只存在 provider Component.table 中。
- 全局符号表不是第二份存储，而是 `SymbolTable` 中的 claims/发布索引与由此得到的查询结果：

```rust
fn lookup(env: &Environment, caller: ComponentId, key: Key) -> Option<&Value> {
    let namespace = env.components.get(&caller)?.schema.namespace;
    let provider = provider_of(&env.symbols, namespace, key)?;
    env.components.get(&provider)?.table.get(&key)
}
```

- 一个 key 在任意时刻至多有一个 Active provider。
- `view: HashMap<Key, ComponentId>` 只缓存 deps → provider id，不复制值。
- Provide 写自己的 `table`；Call 写 provider 的 `table`。

### 1.3 Provide 与 Call

- `Provide`：创建/发布自己的绑定。`key ∈ schema.provides`；写自己的 `table`；逆操作为删除该绑定；无 outcome。
- `Call`：对已有 key 的 provider 调用操作。写 `provider.table[key]`；逆操作为恢复旧值；返回 outcome。
- `Call` 通常操作依赖 key，也可以操作自己已提供的 key。

### 1.4 何时才需要 key

需要 key：

- 值被多个 Component 共享；
- 需要替换 provider / mock / 多实现 / 多租户；
- 需要依赖自动激活、自动卸载；
- 需要把修改纳入全局可撤回体系。
- 典型的例如数据库，且需要可切换即后端数据提供者无关。

不需要 key：

- 没有共享、没有替换需求的一次性 OS/终端 I/O；直接走 `EffectAction::RunCustom(fn() -> Dynamic)`。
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
        view: HashMap<Key, ComponentId>,
    },
    Active {
        undo: Vec<Undo>,
        view: HashMap<Key, ComponentId>,
    },
    Unloading {
        undo: Vec<Undo>,
        view: HashMap<Key, ComponentId>,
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

- `Inactive` 不进入全局符号表视图。
- `Loading` 只写自己的 `table`，绑定对其他 Component 不可见。
- `Active` 后 `table` 才进入全局视图，依赖它的 Component 才能解析到它。
- `Unloading` 已不对外提供，保留 `table` 和 `undo`，等待依赖者退出后逆序回滚。
- `retired` 只是标记；只有 `retired && Inactive` 才从 registry 删除。
- 加载中 target provider 视图变化时中止当前迭代并进入 `Unloading`。

### 2.3 第三层：Component 内部的 Effect 状态机

```rust
trait Effect {
    fn next(&mut self, last: EffectFeedback) -> EffectOp;
}

enum EffectOp {
    Next(EffectAction),
    Done,   // -> Active
    Abort,  // -> Unloading（论文缺失，需扩展）
}

type Custom = fn() -> Dynamic; // 宿主副作用闭包；返回的 Dynamic 是 Custom 结果，语义上不是 key 的 Value

enum EffectAction {
    Provide { key: Key, value: Value },
    Call { key: Key, op: String, arg: Value },
    Instantiate { schema: Rc<ComponentSchema> },
    RunCustom(Custom),
}

enum EffectFeedback {
    Nothing,
    Value(Value),
    Component(ComponentId),
    Custom(Dynamic), // Custom 步骤返回的宿主结果，与 key 的 Value 语义区分
}

enum Undo {
    RemoveOwnBinding { component: ComponentId, key: Key },
    RestoreProviderValue { provider: ComponentId, key: Key },
    RetireChild { root: ComponentId },
    CustomUndo(fn() -> Nil),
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
                EffectOp::Next(EffectAction::RunCustom(|| start_db()))
            }
            InitPhase::WaitDb => match last {
                EffectFeedback::Custom(v) if is_ok(&v) => {
                    self.phase = InitPhase::WaitLogin;
                    EffectOp::Next(EffectAction::RunCustom(|| login()))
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

运行时只保存 `Box<dyn Effect>`；分支、循环、重试、失败都在 `next` 的状态机里表达。

### 2.4 EffectAction 的产出去向

| EffectAction | 修改哪里 | 逆操作去向 | 结果回喂 |
|---|---|---|---|
| `Provide` | 当前 Component.table | 当前 Component.undo | `EffectFeedback::Nothing` |
| `Call` | provider Component.table | 当前 Component.undo | `EffectFeedback::Value(outcome)` |
| `Instantiate` | Environment.components 插入子 Component（Inactive） | 当前 Component.undo（retire 子树） | `EffectFeedback::Component(child_id)` |
| `RunCustom(fn() -> Dynamic)` | 交给 OTP Task/worker 进程独立执行闭包；不是 key 上的操作 | 可选写入当前 Component.undo | 返回 Dynamic，作为 `EffectFeedback::Custom(Dynamic)` 回喂 |
| `Done` | Loading → Active | 保留 undo/view | 迭代结束 |
| `Abort` | Loading → Unloading | 执行已有 undo | 迭代结束 |

### 2.5 论文缺口：主动 Abort

论文 iterator 只有 `Just` / `Nothing`，`Nothing` 必然进入 Active；没有运行期探测失败后放弃加载的表示。L-Divert 只覆盖 target view 变化。

扩展 `EffectOp::Abort`：Loading → Unloading，不发布 provides，不进入 Active，执行已累积 undo。

## 3. Gleam + Erlang/OTP 映射

| 设计概念 | OTP 机制 |
|---|---|
| Component | 一个 BEAM process（`gleam/otp/actor`） |
| ComponentSchema | 不可变模块数据 |
| Environment / EnvState | core actor（orchestrator）持有的整个 Env 状态机 |
| ComponentState | actor state |
| Component 消息 | actor message enum |
| 动态 Component 创建 | `factory_supervisor` |
| 固定结构 | `static_supervisor` |
| 重启/停止 | supervisor child spec、restart、shutdown timeout |
| 父子失败传播 | `process.link` |
| provider 死亡感知 | `process.monitor` + DOWN 消息 |
| 同步 Call | `process.call` |
| 异步事件 | `process.send` |
| 定时/超时 | `process.send_after` |
| provider 注册表 | core actor + ETS 缓存 |
| Custom 闭包 | OTP Task/worker process 独立执行，Custom 结果消息回喂 |
| Namespace | 注册表按 Namespace 分区解析 key |

调度分工：

```text
Core actor（Orchestrator）：持有整个 Env 状态机；处理 Insert / Retire / 激活 / 卸载 / 依赖图 / provider claims / Component DOWN
Provider Component：Call 直接进 provider mailbox 串行执行，不经过 Core actor
Custom 闭包：交给 OTP Task/worker 进程独立执行，完成后以 Custom 结果消息回喂调用 Component；它不是 key 上的操作
```

内核测试：Env 状态机位于 core actor；Custom 执行器等 OTP 边界可注入 mock，内核语义可在不启动真实副作用进程的情况下确定性测试。Custom 返回的 `Dynamic` 只作为 `EffectFeedback::Custom(Dynamic)` 回喂，不与 key 的 `EffectFeedback::Value(Value)` 混用。

`process.call` 等价于：发送带 reply Subject 的消息，然后 current process selective receive 等 reply/DOWN/timeout；只有当前进程阻塞，BEAM 调度器继续运行其他进程。

BEAM 函数是一等值，可放消息/结构；但跨节点需模块已加载，代码 purge 后旧 fun 可能 `badfun`，闭包可能捕获大堆数据。消息协议优先使用 enum/record，undo 优先数据化命令，只有小型 Custom 闭包才传函数。

## 4. 失败与崩溃语义

- `EffectOp::Abort`：加载期主动失败，走 Unloading，回滚已积累 undo。
- 优雅卸载：先停止对外提供，等待依赖者离开，再逆序执行 undo。
- 意外崩溃：进程内 undo 丢失；OTP 只能通过 monitor/supervisor 通知 DOWN，不能替进程执行清理。
- 外部副作用清理至少满足一条：
  1. 资源由独立 Component/provider 持有，owner 死亡自动释放；
  2. supervised cleanup worker 记录补偿；
  3. 外部系统 TTL/lease/finalizer；
  4. 启动时清理孤儿。

## 5. 实施顺序

1. M0：单 actor 跑通：Component actor 状态机、消息协议、`process.call`、supervisor。
2. M1：生命周期：Inactive/Loading/Active/Unloading、settle、insert/retire、undo 栈。
3. M2：Effect 协议：Provide/Call/Instantiate/RunCustom、Abort 扩展。
4. M3：Environment + registry：依赖图、provider 注册、monitor、EnvState。
5. M4：动态 Component 树：factory_supervisor、父子 link、卸载顺序、崩溃清理。
6. M5：类型化能力：typed key helpers、opaque Namespace、SymbolTable、SchemaBuilder、替换实现测试。
