# syrup 设计文档：OTP 上的可组合 agent harness 内核

- 状态：v0.10（2026-12-24）
- 修订说明（v0.10，2026-12-24）：服务表与 delta 命名按语义拆分：`Update` 改 `ServiceTable`（σ_n，构造即校验 `dom(table) ⊆ provides`），`Change` 改 `IterationDelta`（δ：`service_table` + `dependency_values`）；`Table` 拆为 `RawServiceTable`（原始 `Dict`）与 `ServiceTableView`（只读投影，供 Context 自身表视图、`dep_values`、`visible_services`）；`InstanceData.bindings`/`Context.bindings` 改 `service_table`；`Error.BindingsNotEmpty` 改 `ServiceTableNotEmpty`；`changes.apply` 作用于 `RawServiceTable`。语义不变。
- 修订说明（v0.9，2026-12-24）：对齐论文基础演算（§4.1–4.3）的完整效应能力：`Step` 增加 `Instantiate`（Def 52；子实例 `parent` 为当前实例、内核抽取新鲜名字并交给 continuation、撤回为对子实例的 O-Retire）；`Yield` 改为携带 `Change`（自身 `Update` + 声明依赖键处构造的新值，依赖值经 committed `providers` 写入提供者实例的表并按 LIFO 生成 `RestoreDependency` 撤回）；`Undo` 增加 `RestoreDependency`/`RetireInstance`；O-Insert 支持 `InsertChild` 与父指针；依赖键的读与新值构造均已提供（Gleam 数据不可变，“写”即构造新数据）。仍不建模 §4.4 的 isolation/interception/configuration 与异步宿主执行（M1）。
- 修订说明（v0.8，2026-12-24）：内核按工程可读性重构并整理模块边界：数据与接口归 `cane/src/cane/model/`（`identity` / `values` / `changes` / `effect` / `protocol`），内核归 `cane/src/cane/kernel/`（`instance` / `env` / `query` / `operations` / `step` / `invariant`）；`State` 改为 `Env`（按阶段分四张表），阶段 `Inactive` / `Loading` / `Active` / `Unloading` 与 `Instance(phase)` 类型状态同归 `kernel/instance`；`Loading` 改名 `Loading`；`rules.gleam` 改为 `kernel/operations.gleam`；`query.gleam` 改为 `kernel/query.gleam`；`required_providers` 改为 `required_providers`；`Resolution` 改为 `Providers`；`Bindings` 合并入 `Update`（`InstanceData.bindings` 直接存 `Update`）；`Instance.outcome` 改为 `failure`；`equiv`、旧 `providers.insert`、`context.providers` 与 `step.stabilize` 已删除。语义与论文契约未变。
- 修订说明（v0.7，2026-12-23）：`Context` 增加依赖值读取投影 `dep_values`（`σ_m | d_n`，经 committed ω 读，Def 55(2) p38）；读依赖值已提供、写依赖键仍不提供（组件语言裁剪，规则与定理不变）。
- 修订说明：v0.6：`Value` 改名 `ServiceValue`（模块 `cane/model/values`）；终止探测协议已由人确认为等价变换；语义未变。v0.5：对齐 cane spec v3.2（论文术语↔工程命名映射表、§5.1/§5.3 按 `Instance`/`Update`/`Providers`/`Undo`/`Context`/`next -> Option(Step)`/`owned_by` 对齐、补充注册表键与实例名字必须是 binary 且禁止 atom 的约束）；此前 v0.4：补回 interception 用途说明、§5.1 示意类型对齐并标注仅示意；v0.3：效应模型改为内核自驱纯闭包迭代器 + M1 host-applies-δ；v0.2：理论层按论文 arXiv:2608.25512 校订。
- 范围：内核语义、进程与通信模型、类型化策略、扩展规则、验收测试与路线图
- 目标读者：syrup 作者及后续贡献者

### 理论依据与分层原则

- 理论权威是论文 arXiv:2608.25512 的形式化演算与元理论（上下文 Γ∞、fiber 与九条规则、良构与各定理）；本文档中凡涉及论文语义的断言一律以论文为准，与论文冲突时以论文为准。
- 实现层（OTP 进程模型、消息与 RPC、step-ack、generation、崩溃/重试与退避、监督树、配置、CI 等）由本文档自行决定，论文未规定，**不得表述为论文保证**；文中凡属此类均显式标注“实现选择，论文未规定”。
- 论文明确没有的语义：消息、邮箱、时钟、超时、进程崩溃、在途调用、epoch/generation、进程与监督重启；这些只是 syrup 的实现手段。论文的 Failure 扩展只到“迭代 raise → 沿 Unloading→Inactive 退出、error outcome 留在 fiber、重试即重新插入”（§4.4 Failure，p56）。

## 1. 目标与定位

syrup 是一个用 Gleam 编写、运行在 BEAM 上的高度可扩展、可定制的 agent harness 框架。它不追求复刻 cordis 的 TypeScript 实现手段（Proxy、声明合并、generator），而是追求论文《A Programming Paradigm for Spatiotemporal Composability》（arXiv:2608.25512）所定义的可组合语义的**功能等价**：

1. **时间可组合性**：组件卸载时，它在系统内产生的一切副作用可被完整撤销（LIFO 回滚）；加载中途失败只回滚已执行的步骤（Def 17，p15；Thm 68 / Cor 69，p46–47；§4.4 Failure，p56）。
2. **空间可组合性**：组件声明依赖，运行时根据服务表变化自动激活/停用；消费者先停、提供者后拆；解析以提供者身份（而非值）为准（Thm 70，p47；Thm 71，p48；p36）。
3. **汇合性（同编排步序列）**：给定同一编排步序列（相同 Insert/Retire/Remove 及其顺序），在论文前提（各组件 total on provision、优先关系 ≺ 无环、终止）下，最终静默态在模实例化名字改名后相等（Thm 80，p54）；不同编排步序列不保证汇聚到同一状态（p51）。syrup 的 plan 将期望集合规范化为确定的编排步序列，从而在实际使用中获得路径无关的效果（§8.3）。

选择这条路的两个支点：

- **论文给了可检验的语义规范**，内核正确性可以变成属性测试，而不是靠经验堆叠。
- **BEAM/OTP 提供了现成的运行时原语**：进程隔离、monitor/link、监督树、选择性接收与超时、模块动态加载、抢占式调度。它承担故障隔离、监督重启与生命周期基础设施；但论文 §7.3 只是把 Erlang/OTP 与 DSU/HMR 列为相关工作：它们靠手写迁移（`code_change/3`）与监督重启恢复处理状态，而不撤销效应；论文自身的 Cordis 实现相反——撤销旧组件的受追踪效应并从干净状态重装，组件内存态不跨重载，前向迁移列为 future work（p80）。所以可逆效应与响应式余效应这两块论文核心仍由 syrup 的薄内核自己实现，并非 OTP 赠送；而“显式迁移或不做恢复”地对待内存态是 syrup 的设计选择（实现选择，论文未规定）。个人开发的信心来自：只造这一层语义内核，其余踩在久经检验的 OTP 上。

与两个参考路线的关系：

| 路线 | 本质 | syrup 的态度 |
|---|---|---|
| pi | 核心 + 事件/工具扩展点（钩子总线） | 保留其扩展体验，但不把钩子当组合基础，避免能力堆量与核心打补丁 |
| dsh / cordis | 一切皆插件，运行时 DI 元框架 | 借其语义（依赖、生命周期、可逆效应、配置组合），不借其 TS 实现手段 |

非目标（v1 明确不做）：

- 通用 DI 容器、动态属性代理、声明合并式类型扩展
- 自研 HMR 框架（用模块重载 + 进程重启替代）
- 配置 DSL / schema 语言（代码装配 + JSON 值即可）
- 多租户、权限系统、分布式节点编排（预留边界，不实现）
- 不可信第三方代码的同节点安全运行（必须进程外/独立节点隔离）

## 2. 理论依据：论文的语义契约

论文把动态组合拆成两个正交维度，统一在递归上下文类型 Γ∞ 中，并用三条例程编排规则 + 六条自动生命周期规则描述运行时（p34–37）。syrup 需要保留的契约：

### 2.1 概念

- **组件**：三元组 (d, p, e)——依赖键集合 d、提供键集合 p、可逆效应迭代器 e（Def 49，p32）。
- **fiber**：组件 (d,p,e) 的一次运行时实例，以注册表中的新鲜名字标识，字段为 ⟨d,p,e,π,σ,τ,θ⟩：依赖声明 d、提供声明 p、效应迭代器 e、父指针 π（实例化它的 fiber 名或 root）、自身 coeffect 表 σ、退役标记 τ、四态生命周期 Inactive / Loading / Active / Unloading（各态携带累加器与 committed view）（Def 49，p32）。
- **可逆效应**：每次上下文变换成对交出正向操作与逆操作；逆操作按 LIFO 累积；加载中断时只回滚已执行部分（Def 17，p15；p36；p37；p56）。
- **响应式余效应**：共享上下文 σ_γ 是各 Active fiber 自身 coeffect 表的并（派生而非独立存储，p33 式(46)）；fiber 只能经自己声明键的效应写自己的表，读取时经 committed view 指向提供者的表（p36）；组件声明依赖集 d，变化按依赖满足与否分类为激活 / 停用 / 中性（Def 22，p18）。**committed view 记录依赖键到提供者 fiber 身份的映射，而不是只记录值**（Def 49，p32；p36）；即使新提供者提供相等的值，也必须重新解析（p36）。
- **L-Leave 与 L-Unload 分离**：L-Leave 先停止对外提供（新消费者不再解析到它）而保留已有消费者的 committed view（p37）；当不存在其它 installed（θ≠Inactive，含 Loading）fiber 的 committed view 引用它（¬relied_n，Def 54，p36）时，L-Unload 应用累加器、丢弃 committed view 并回到 Inactive（p37）；终止组件进程是 OTP 外壳动作，不属于论文规则（实现选择，论文未规定）。

### 2.2 九条规则（实现对照表）

| 规则 | 类型 | 含义 |
|---|---|---|
| O-Insert | 编排 | 取一个未使用的新名字，父指针为已登记 fiber 名或 root，组件 (d,p,e) 合法，且其提供键集 p 与所有已登记 fiber 的 p_m 不相交；新增条目 ⟨d,p,e,π,∅,⊥,Inactive⟩（p34） |
| O-Retire | 编排 | 只把该 fiber 的退役标记 τ_n 置 ⊤，对所有生命周期状态无条件适用；它不改变状态机、不级联修改消费者，消费者因目标解析变 ⊥ 自行经 L-Leave→L-Unload 停用（p34–35） |
| O-Remove | 编排 | 仅当该 fiber 已退役、处于 Inactive、自身表为空且没有子 fiber（没有其它条目的父指针指向它）时，将其从注册表移除；释放的名字可被后续 O-Insert 复用（p34；p43） |
| L-Begin | 生命周期 | 依赖满足（θ=Inactive 且 target_n(γ)≠⊥）→ 固化 committed view，进入 Loading，开始执行效应（p36） |
| L-Iter | 生命周期 | 仅当当前目标解析仍等于已固化的 committed view ω 时，消耗迭代器一步，把新逆操作按 LIFO 组合进累加器，剩余迭代器 i' 与 ω 留在 Loading(i', g∘h, ω) 中（p36） |
| L-Finish | 生命周期 | 加载正常结束且解析未变 → Active（p36） |
| L-Divert | 生命周期 | 当目标解析偏离已固化 ω 时，将 fiber 连同已累积的累加器路由到 Unloading（中止当前迭代或让其落地；异步宿主只取落地分支）；不在 L-Divert 中执行逆操作或重启，随后由 L-Unload 在 ¬relied_n 时回滚至 Inactive，条件再满足时由另一次 L-Begin 重新激活（p37；p48；p55） |
| L-Leave | 生命周期 | 提供者停止对外提供键，已有消费者绑定保持有效（p37） |
| L-Unload | 生命周期 | 当 fiber 处于 Unloading 且 ¬relied_n 时，应用累加器并丢弃 committed view，回到 Inactive（p37）；停止组件进程与回收进程内资源是 OTP 外壳的附加动作，不是论文演算的规则（实现选择，论文未规定） |

### 2.3 论文保证的性质（验收目标）

- 保持性（Thm 64）：每一步都维持注册表良构（Def 63，p43；Thm 64，p43）
- 时间可组合（Thm 68 / Cor 69，p46–47）：任意交错下应用组件累加器后，各 fiber 的表落在“其余步骤作用于其起始状态”会得到的位置（按表相等 ≃_K，逐绑定仅到 ≃_k；控制字段不参与比较，已发出的消息不撤回）；episode 结束时该 fiber 自身表为空；若其实例化的 fiber 在区间内步进，则不解读为“从未插入”。
- 空间顺序（Thm 70，p47）：只有当消费者 m 的 committed view 把某声明键解析到提供者 n 时，m 的 episode 才严格开在 n 的 episode 内、且在 n 的 episode 闭合时先于 n 闭合（提供者 episode 不闭时无此闭合次序）；该解析在 m 的 episode 内不变，且该键在提供者表中存在、其值只由声明该键的 fiber 的操作修改。
- 解析一致性（Thm 71，p48）：一次激活的 Loading 区间内所有迭代都面对同一已固化解析 ω；若目标解析在完成前偏离，则下一步恰为 L-Finish（进入 Active）或 L-Divert（进入 Unloading 并经 L-Unload 回滚）；L-Divert 落地的那一步可能基于已失效的解析安装效应，但随后由累加器撤回。
- 进展（Thm 73，p49；前提：优先关系 ≺ 无环、len(e_n)≤K、名字集 N 有限）：所有生命周期步序列无死锁并在有限步内到达静默态；依赖环内组件因 L-Begin 前提 γ⊧d 永不满足而保持 Inactive（§6.5，p74），这是该前提的性质而非 Thm 73 的结论。
- 汇合性（Thm 80，p54；前提：各组件 total on provision、≺ 无环、终止）：给定同一编排步序列（相同 Insert/Retire/Remove 及其顺序），无论生命周期规则以何种调度顺序、以 L-Finish 还是 L-Divert 出口执行，最终静默态在模去实例化名字改名后相等（按 ≃，含控制字段，表逐键 ≃_k）；不同编排步序列不保证汇聚到同一状态。

### 2.4 论文划定的边界（设计必须显式处理）

- **逆操作正确性是作者义务**：内核无法验证清理函数真的撤销了副作用。靠 API 设计、审查与测试约束（Def 37，p25；p29；p59）。
- **不可逆的外部发射**：文件写入、网络请求、LLM 调用、token 消耗不随组件卸载回滚。内核管理的状态可逆；对外发射进入 append-only 会话日志，作为既成事实；卸载/替换只影响后续 turn（§6.1，p70–71；会话日志为实现选择，论文未规定）。
- **循环依赖**：互相依赖的组件保持 Inactive，应拆成 core + 集成组件（§6.5，p74）。
- **名义键**：键是字符串，存在接口漂移与键冲突风险；通过 `包名/键名` 命名空间约束（§6.6，p75）。
- **不可信代码**：同节点只能做协作式隔离；不可信插件需要独立进程/节点/Wasm，经 RPC 接入（§6.3，p72–73）。

### 2.5 持久状态与升级：论文 §7.3 对 OTP 的准确引用

论文 §7.3 把 Erlang/OTP 与 DSU/HMR 一系列为相关工作：它们以手写迁移（`code_change/3`）与重启恢复处理状态，而不撤销效应；论文自身的 Cordis 实现相反——撤销旧组件的受追踪效应并从干净状态重装新组件，组件内存态不跨重载，DSU 式前向迁移列为未来工作（p80）。以“显式迁移或不做恢复”对待内存态是 syrup 的设计选择，而非论文处方（实现选择，论文未规定）。这划清了 OTP 能给 syrup 什么、不能给什么：

- OTP 给的是故障隔离、监督重启、monitor 通知、代码加载与状态迁移钩子；
- 论文核心的**可逆效应**（干净撤销组件的注册贡献）和**响应式余效应**（依赖驱动的激活/停用）不是 OTP 机制，仍由 syrup 的薄内核实现（Thm 68，p46；Thm 70，p47）。

据此把系统状态分成四类，各有明确策略：

| 状态类型 | 例子 | 策略 |
|---|---|---|
| 内核注册状态 | 服务表、事件订阅、工具注册 | 可逆效应：内核逆操作栈 LIFO 撤销 |
| 组件进程内存状态 | actor 堆里的变量、连接、缓存 | 不承诺恢复；崩溃或替换即丢失，需要延续就从下一类重建 |
| 持久/外部状态 | 会话日志、文件、凭据、外部数据库 | 显式迁移或事件溯源，不做撤销；会话日志是 append-only 事实源，恢复/分叉/回放都在它上面进行 |
| 对外发射 | 模型调用、命令执行、网络请求 | 写入会话日志留痕，不撤销；“只影响后续 turn” |

设计后果：**重启 ≠ 回滚**：组件崩溃或换代后，内核撤销其注册贡献并由新实例重新激活；崩溃、监督重启与重试属于 OTP 外壳（实现选择，论文未规定）。论文的 Failure 扩展只规定迭代 raise 时沿 Unloading→Inactive 退出、把错误记为 fiber 上的 outcome，重试等同于重新插入一次（§4.4 Failure，p56）。不会也不应该把世界恢复原状。若某组件需要在换代之间延续持久状态，由它自己从会话日志/外部存储加载，或在 M4 提供可选的显式迁移入口（类似 `code_change/3`，旧版本状态 → 新版本状态）（实现选择，论文未规定）；这属于组件/数据层职责，不是内核语义的一部分。

### 2.6 论文术语 ↔ 工程命名（cane M0，spec v3.2）

| 论文术语（锚点） | 曾用名（M0-1b） | 工程命名（cane M0） |
|---|---|---|
| fiber（Def 49 p32：注册表 `F_γ` 的一行） | `Fiber` | `Instance` |
| 名字集 𝔑（注册表的键） | `FiberName` | `InstanceName` |
| — | `UnknownFiber` | `protocol.Error` / `kernel/env.Entry` |
| `F_γ : 𝔑 ⇀ 𝔉Γ`（Def 50 p32） | `State.fibers` | `Env` 的 `inactive` / `loading` / `active` / `unloading` 四张阶段表 |
| σ_n：该实例自己建立的服务表 | `Own` / `own` | `ServiceTable`（`InstanceData.service_table`；`Context.service_table` 为 `ServiceTableView` 只读投影） |
| δ：一次迭代对状态构造的新数据（自身完整新 `ServiceTable` + 依赖键新值） | `Delta` | `IterationDelta`（`service_table` 为完整新表，不是补丁；`dependency_values` 落在提供者表） |
| Def 48 p31 `dom(σ_n) ⊆ p_n` | `UndeclaredProvide`（单模块） | `changes.UndeclaredKey` |
| `i(γ)` 读取的上下文 | `IteratorContext` | `effect.Context`（含 `service_table` / `providers` / `dep_values`） |
| ω（Def 49 p32）：依赖键 → 提供者名字，只记身份 | `CommittedView` | `values.Providers`（Context 字段名 `providers`） |
| h（Def 17 p15）：本步的撤回见证 | `Inverse` | `Undo` |
| σ_γ（式 46 p33）：只并 Active 实例 | `sigma_gamma` | `query.visible_services` |
| γ ⊧ d（p33） | `models` | `query.deps_satisfied` |
| target_n（Def 53 式 48 p35） | `target` / `target_by_name` | `query.required_providers`（唯一入口） |
| installed_n（式 44 p32） | `installed` | `query.is_installed` |
| relied_n（Def 54 式 50 p36） | `relied` | `query.has_dependents` |
| quiet（Def 53 式 49 p35 + §4.4 p56） | `quiet` | `query.is_settled` |
| g 的 LIFO 应用（p36） | `apply_inverse` / `apply_accumulator` | `changes.apply` / `changes.apply_all` |
| 阶段 θ | `Lifecycle` | `kernel/instance` 的 `Inactive` / `Loading` / `Active` / `Unloading`；`Instance(phase)` 做 type state |
| §4.4 error outcome | `outcome` | `InstanceData.failure: Option(String)` |
| O-Remove 前提 `σ_n=∅`（p34） | `KernelError.TableNotEmpty` | `protocol.Error.ServiceTableNotEmpty` |
| L-Unload 逐个发出逆操作（p37） | `Action.RunInverse` | `Action.RunUndo` |
| 键在 `identity.key` 构造即校验，事件路径不可达 | `KernelError.InvalidKey` | 删除 |
| 契约 2：未知名字在调用点不可表示 | `FiberRef` | 删除；改为“不存在静默路径”（按名字的公开函数返回 `Result`，唯一例外 `has_dependents`：Def 54 量词 + Def 63(3) 的数学结论） |

保留不改：`Component`（Def 48 的 `(d,p,e)`）、`Parent`（π）、`Step.Yield/Instantiate/Raise`、`deps/provides/retired/failure`、`provider_of`。模块归属：`Instance`/`InstanceData`/`Parent` 与阶段 `Inactive`/`Loading`/`Active`/`Unloading` 归 `kernel/instance`；`InstanceName`/`ServiceKey` 归 `model/identity`；`ServiceValue`/`RawServiceTable`/`ServiceTable`/`ServiceTableView`/`Providers`/`UndeclaredKey` 归 `model/values`；`IterationDelta`/`Undo` 归 `model/changes`；`Context`/`Iterator`/`Step`/`Component` 归 `model/effect`；`Event`/`Error`/`Action` 归 `model/protocol`；登记表 `Env` 归 `kernel/env`；只读判断归 `kernel/query`；状态转换归 `kernel/operations`；驱动循环归 `kernel/step`；不变量检查归 `kernel/invariant`；`src/cane.gleam` 只做类型别名。

## 3. Cordis 语义 → Gleam / BEAM 映射

| 论文 / cordis 概念 | syrup 实现 | 说明 |
|---|---|---|
| fiber | 受监督的组件进程（actor） | （实现映射，非论文语义）fiber 由受监督组件进程承载，每个组件实例一个进程，拥有独立堆与邮箱 |
| 可逆效应 | M0 内核按组件记录的逆操作栈（LIFO，来自迭代器的 Yield）；进程堆丢弃与 monitor 通知属 M1 外壳 | （实现映射，非论文语义）内核态撤销由内核逆操作栈按 LIFO 实现；进程/监控与外部效应执行属 M1 外壳（§5.3）；论文语义是任意上下文变换的逆操作，其见证由组件作者负责、内核不验证（Def 8/17，p12/15；p59） |
| 故障恢复 | supervisor/内核按策略重启组件 + Down 迁移 | （实现映射，非论文语义）组件故障后的重启属 OTP 外壳策略，论文未规定进程与崩溃；重启前先撤销注册贡献，再由新实例重新激活 |
| 响应式余效应 | 内核服务表 + 纯函数迁移 `step` | 依赖声明、激活/停用分类由内核完成 |
| committed view | `Providers`（M0 为 `Dict(ServiceKey, InstanceName)`；M1 可扩为 `Binding(provider_id, generation, target)`） | committed view ω 记录每个声明键对应的提供者 fiber 身份而非值（Def 49，p32；p36）；generation 与目标 Subject 是 syrup 的实现字段（对应 p63 的 fiber.committed 与 target 摘要），论文无 generation 概念（实现选择，论文未规定） |
| L-Leave | 撤回服务表中的键，新解析不再指向该提供者；旧消费者手里的 Subject 仍可用 | 旧绑定在消费者侧保持有效直到其停用（p37）；Subject 为实现承载（实现选择，论文未规定） |
| L-Unload | 守卫是谓词 ¬relied_n：不存在其它 installed（θ≠Inactive，含 Loading/Unloading）且非自身的 fiber 的 committed view 引用 n 时执行累加器并停止提供者进程 | 计数是其等价编码（Def 54，p36；p37）；“崩溃经 monitor 自动扣减”属于 M1 外壳（实现选择，论文未规定） |
| isolation（realm） | 按上下文 realm 表 ρ 把键解析到 realm（域外键解析到自身），get/set 经 k→ρ(k)→σ(ρ(k))；isolate 派生新上下文、无前提无逆（Def 24–25，p19–20） | realm 在 fiber 插入时固定时论文全部保证成立；运行中重赋 realm 视为接口修订（O-Retire 后重新插入，§4.4，p56）；阶段四的每会话/每租户覆盖须实现为按键 realm 绑定（实现选择，论文未规定） |
| interception | 每个键携带元数据幺半群，访问时把组件声明的元数据与上下文携带的元数据右偏合并后交给提供者函数解释（Def 26–27，p20–21） | 它是权限衰减、工具过滤、prompt 变换的正规位置；它随上下文派生、无效应/逆操作、不是 fiber 字段、不触发 reload，也不影响依赖满足与退役（§4.4，p56；p72）；“拦截器链”式的执行顺序与中间件组合是 syrup 扩展，不在论文保证内（实现选择，论文未规定） |
| HMR | 加载新 beam + 并以新实例重新激活组件 | （实现映射）论文 HMR 的对应做法是处置旧 fiber（撤销其效应）并从重载模块实例化新 fiber（§5.2.2，p67–69），不含 generation 概念（论文无 generation，实现选择） |
| 事件总线 | 内核事件服务：字符串键 + 动态载荷；核心事件有类型化门面（实现选择，论文未规定） | 分发模式 emit / parallel / serial / bail / waterfall 是 syrup 的扩展设计；若保留有序链式分发（serial/waterfall），必须与可交换的集合式监听表分开，且不在论文 Def 44/Thm 47 的可交换性与恢复保证内（p29） |
| 配置组合 | 单一、完整、显式的期望组件集合 + 每实例配置值 | 不做分层 patch 或 last-wins（实现选择，论文未规定；论文 §5.2.1 p65–67 的 loader 为 entry 树）；预设可 dump 成单文件编辑（§8） |

核心判断：**静态类型作用域是编译单元，动态性在装配与调用边界。** 类型与灵活性不冲突，关键是分层。

## 4. 架构总览

```
+--------------------------------------------------------------+
| 装配层（期望组件集合 / 预设 / 配置）                          |
+--------------------------------------------------------------+
| Harness 能力层（全部以组件形式存在）                          |
|   core/llm  core/sessions  core/tools  core/loop              |
|   core/prompt  core/sandbox  ...（用户自定义键）              |
+--------------------------------------------------------------+
| 扩展机制层                                                    |
|   服务提供/替换 · 工具注册 · 事件与 hook · 拦截器 · realm      |
+--------------------------------------------------------------+
| 服务/协议层                                                   |
|   开放服务表（ServiceKey -> Subject(Envelope)）               |
|   Envelope / RPC / 类型化门面（核心 seam）                    |
+--------------------------------------------------------------+
| 内核（纯状态机 + actor 外壳）                                 |
|   fiber 生命周期 · 依赖解析 · committed view · 效应栈         |
|   monitor 驱动的退出/级联 · 动态加载                          |
+--------------------------------------------------------------+
| BEAM / OTP：process · monitor · supervisor · mailbox          |
+--------------------------------------------------------------+
```

组件与内核的分工：

- **内核**只做生命周期与依赖语义：谁该激活、激活时看到哪个解析、谁先停、逆操作何时执行。它不理解 LLM、会话、工具的业务含义。
- **组件**承载全部业务能力，通过类型化门面或自定义协议交互。
- **插件包**是一组组件入口（编译进核心或运行时动态加载）；插件不获得任何内核特权。

## 5. 内核设计

### 5.1 数据模型

当前实现以 `cane/src` 为准：数据与组件接口在 `cane/model/`，内核状态与算法在 `cane/kernel/`。`Env` 按四张阶段表存储，`Instance(phase)` 用阶段类型参数做 type state；权威定义见 `cane/kernel/env.gleam`、`cane/kernel/instance.gleam` 与 `cane/model/` 下各模块。

```gleam
pub type InstanceData {
  InstanceData(
    deps: List(ServiceKey),
    provides: List(ServiceKey),
    effect: Iterator,
    parent: Parent,
    service_table: ServiceTable,
    retired: Bool,
    failure: Option(String),
  )
}

pub type Instance(phase) {
  Instance(data: InstanceData, phase: phase)
}

pub type Inactive {
  Inactive
}

pub type Loading {
  Loading(remaining: Iterator, undo: List(Undo), providers: Providers)
}

pub type Active {
  Active(undo: List(Undo), providers: Providers)
}

pub type Unloading {
  Unloading(undo: List(Undo), providers: Providers)
}

pub type Env {
  Env(
    inactive: Dict(InstanceName, Instance(Inactive)),
    loading: Dict(InstanceName, Instance(Loading)),
    active: Dict(InstanceName, Instance(Active)),
    unloading: Dict(InstanceName, Instance(Unloading)),
    next_generated: Int,
  )
}
```

说明：

- 阶段载荷中 `Loading` 携带剩余迭代器、已累积 undo 栈与固化 providers；`Active`/`Unloading` 携带 undo 栈与固化 providers；`Inactive` 不携带运行态。`InstanceData.service_table` 直接存已校验的 `ServiceTable`（σ_n，构造即保证 `dom(table) ⊆ provides`），`provides`（p_n）只在 `InstanceData` 保存一份。`Loading.remaining` 必须与实例同名 owner（`effect.owned_by`）。
- 服务表分三层：`RawServiceTable` 是底层 `Dict(ServiceKey, ServiceValue)`；`ServiceTable` 是经 `values.verify(provides, raw)` 校验的自身服务表（`to_raw` 取回原始表，`set_value` 保留校验）；`ServiceTableView` 是只读视图/投影（`Context.service_table`、`Context.dep_values`、`query.visible_services` 均返回它，`values.get`/`has_key` 读取）。
- `Context.dep_values` 是 `σ_m | d_n` 投影（Def 55(2)，p38）：键域恰为该实例声明的依赖键，读经 committed `providers`（不是当前解析）；键缺席合法（不 panic、不报错）。有 `Env` 时经 `query.context_for` 装配，`effect.new/4` 只用于无 `Env` 的合成场景。
- 依赖键的“写”在 Gleam 中就是构造新数据：`IterationDelta.dependency_values: List(#(ServiceKey, ServiceValue))`（Def 55(1)/Def 56）只允许声明依赖键，内核核对提供者存在且当前已绑定该键后，用 `values.set_value` 构造提供者的新 `ServiceTable` 并自动前插 `Undo.RestoreDependency(key, 旧值)`；`Context.dep_values` 在后续迭代中读到更新后的值。组件自身 `ServiceTable`/`Undo` 仍限于自身 `provides`。
- `Undo` 语义上是任意上下文变换函数（Def 8/17，p12/15），其“确实复原”的见证由组件作者负责（实例化的 `RetireInstance` 与依赖值的自动恢复由内核构造）；`Undo` 构造器枚举（撤回提供、退订事件、移除工具、取消定时器、停止子进程等）是 M0 的编码选择（实现选择，论文未规定）；事件/工具/定时器概念不在论文中。M0 编码收为 `Withdraw(ServiceKey)` / `Restore(ServiceKey, ServiceValue)` / `RestoreDependency(ServiceKey, ServiceValue)` / `RetireInstance(InstanceName)` / `Custom(String)`（见 `cane/src/cane/model/changes.gleam` 与 `docs/architecture.md` §3），语义同此。组件进程内的清理闭包由组件在优雅卸载路径执行（实现选择，论文未规定）。
- M1 的 `generation`/`epoch`/`pid` 是外壳扩展字段（实现选择，论文未规定；当前 M0 不包含）。论文的 ω 只记提供者身份（Def 49，p32；p63 的 uid 永不复用）。
- 依赖满足判定：`deps ⊆ dom(σ_γ)`（σ_γ 由所有 Active 实例的自身绑定表并出，p18 式(22)；p33 式(46)）；激活时把每个依赖键解析成 `Providers`（ω：依赖键 → 提供者名字，只记身份）固化进 `Loading`/`Active`/`Unloading`（Def 49，p32；p36）。
- 反向依赖表 `relied_by` 不单独持久化，可由所有 providers 推导；L-Unload 的守卫 `¬has_dependents`：存在其它实例 m≠n 处于 installed（非 Inactive，含 `Loading`/`Active`/`Unloading`）且其 providers 把某声明键解析到 n 时，n 被 rely；引用必须来自其它实例（m≠n，自依赖不阻塞自身 L-Unload）（Def 54，p36）。

### 5.2 组件状态与事件

事件类型（概念）：

- 编排：`Insert(spec)`、`InsertChild(parent, spec)`、`InsertAnonymous(spec)`、`Retire(id)`、`Remove(id)`
- 组件反馈：`Started(id, gen)`、`StartFailed(id, reason)`、`EffectApplied(id, inverse)`、`LeaveAcked(id)`、`Unloaded(id)`
- 外部：`Down(id, reason)`（monitor 报告）、`ServiceChanged(key)`

其中“组件反馈”一类是 M1 外壳与组件进程之间的内部协调事件（实现选择，论文未规定）；M0 内核的事件契约只有编排事件 Insert / InsertChild / InsertAnonymous / Retire / Remove，迭代由内核直接调用纯闭包 `i` 表达（§5.3）。

迁移要点：

- 只有 `deps ⊆ dom(σ_γ)` 的实例能进入 Loading（L-Begin；target_n(γ)≠⊥ 蕴含 ¬τ 与 γ⊧d，p36）。
- Loading 期间固化 committed view；解析偏离时触发 L-Divert：把 fiber 与已累积累加器路由到 Unloading（不立即执行逆操作）；待 `¬relied_n` 时由 L-Unload 回滚至 Inactive 并清空 committed view；之后若解析满足由 L-Begin 重新激活，否则停在 Inactive 等待（p37；p48）。
- Active 实例的提供键自 L-Finish 进入 Active 起才进入 σ_γ 对外可见；Loading/Unloading 期间自身表可有绑定但不被解析（论文固定语义，非实现选择；p33 式(46)）。
- 退役一个提供者是 O-Retire：只把其 τ 置 ⊤，不向消费者级联；消费者因目标解析失效自行经 L-Leave→L-Unload 停用，若之后出现新提供者会自动重新 L-Begin；提供者自己的 L-Leave/L-Unload 由 target 变化与 `¬relied_n` 守卫驱动（p34–35；p36–37）。
- （M1 外壳实现，论文未规定）非预期进程退出（`Down`）由内核按“立即停供 + 保留已登记逆操作 + 在 ¬relied 时 LIFO 回滚 + 按策略重新插入或重试”处理；论文只定义了 Failure 扩展（迭代 raise → 回滚到 Inactive、错误 outcome 留在 fiber、重试即重新插入），没有崩溃、监督或退避概念（§4.4 Failure，p56）。

### 5.3 效应模型：内核自驱纯闭包迭代器 + M1 host-applies-δ

论文的 effect iterator 是 `e(γ) = (δ, h, o)`（Def 17，p15–16）：输入上下文 γ，产出新上下文 δ、逆操作 h 与续体 o（Nothing 或 Just i'）；它是 **γ 的纯函数**，不是挂在组件进程调用栈上的续体。Failure 扩展允许一次迭代用 `Raise` 代替 yield（§4.4 Failure，p56）。syrup 在 M0 直接照此编码：非泛型不透明类型 `Iterator` 包裹 owner 与 `fn(Context) -> Option(Step)`；`effect.next(iterator, ctx)` 返回 `None` 即 `o = Nothing`（终止），`Some(Yield(delta, undo, next))` 即 `(δ, h, Just i')`（`delta` 为 `IterationDelta`），`Some(Instantiate(component, next))` 即 Def 52 的迭代内实例化（内核抽取新鲜名字、以 `π = n` 执行 O-Insert，把子名字交给 `next: fn(InstanceName) -> Iterator`，撤回为 `RetireInstance(子名)`），`Some(Raise(reason))` 即 §4.4 raise；`Yield.next`/`Instantiate.next` 必填，要终止传 `effect.done()`。`Iterator` 带 owner 校验：`effect.owned_by(iterator, owner)` 绑定 owner，`next` 校验 `owner == effect.name(ctx)`，未绑定或不匹配直接 `panic`（内核不变量，构造上不可能；panic 让误用在测试期炸出来）。`Context` 含 `name` / `service_table` / `providers` / `dep_values`（`service_table` 是自身 `ServiceTableView`，`dep_values` 是 `σ_m | d_n` 投影视图，经 committed ω 读写提供者表，Def 55 p38）；内核在 Insert 时 `owned_by`，每步把续体重新 `owned_by` 后存入 `Loading.remaining`。闭包本身就是续体；M1 在其外再套一层驱动外壳，执行 δ 描述的外部效应并把结果写回上下文，再让内核调下一次 `effect.next`——即论文 Alg 1 的 host-applies-δ（p59；Alg 4–5，p62–63）。

```gleam
// M0 内核直接调用；Iterator 为非泛型不透明名义类型，只由 effect 模块构造
pub type Step {
  Yield(delta: IterationDelta, undo: Undo, next: Iterator)
  Instantiate(component: Component, next: fn(InstanceName) -> Iterator)
  Raise(reason: String)
}

pub type IterationDelta {
  IterationDelta(
    service_table: ServiceTable,
    dependency_values: List(#(ServiceKey, ServiceValue)),
  )
}

pub opaque type Iterator {
  Iterator(owner: Option(InstanceName), next: fn(Context) -> Option(Step))
}

pub type Context {
  Context(
    name: InstanceName,
    service_table: ServiceTableView,
    providers: Providers,
    dep_values: ServiceTableView,
  )
}

pub fn from_fn(next: fn(Context) -> Option(Step)) -> Iterator
pub fn done() -> Iterator
pub fn owned_by(iterator: Iterator, owner: InstanceName) -> Iterator
pub fn next(iterator: Iterator, ctx: Context) -> Option(Step)
```

**M0：内核自驱。** 论文的 i 是 `Γ → Γ × (Γ → Γ) × Maybe(ℑ)`；M0 的 `effect.next` 返回 `Option(Step)`：`Some(Yield(delta, undo, next))` 对应三元组 `(δ, h, Just i')`，`Some(Instantiate(component, next))` 对应 Def 52 的实例化迭代，`None` 对应 Nothing，`Some(Raise(reason))` 对应 p56 的 raise。内核规则自己消费迭代器，不需要外壳喂事件：L-Begin 只固化 resolution 进入 Loading；随后每轮对每个 Loading 实例算 `required_providers`——若与已提交 ω 偏离则中断加载（Land 分支调用一次 `next` 并应用 `Some(Yield)` 的 delta/undo 或 `Some(Instantiate)` 的 O-Insert，`None` 为恒等；Abort 分支由 `abort_loading` 直接进入 Unloading，不调用 `next`、不应用结果）；若相等则调用一次 `next`：`Some(Yield(delta, undo, next))` 走 L-Iter（`IterationDelta.service_table` 是完整新 `ServiceTable`、依赖键新值写入提供者表、undo 与自动生成的依赖恢复项前插进累加器、`remaining := owned_by(next, name)`），`Some(Instantiate(component, next))` 走 L-Iter 实例化（插入子实例并把 `RetireInstance(child_name)` 前插进累加器、`remaining := owned_by(next(child_name), name)`），`None` 走 finish（θ→Active，按当前 `service_table` 全键发 Expose，**不携带 δ**），`Some(Raise)` 沿 p56 的 Failure 路径进入 Unloading（不应用该步 delta/undo，error 作为 failure 留在实例）。终止探测使论文 L-Finish 拆成“应用 δ 的 L-Iter 步 + 探测到 `None` 的 finish 步”，是不满足论文 L-Finish 字面前提的编码改写（已确认为等价变换）；空迭代器首次 `next` 返回 `None` 则直接 Active 不发布任何键。`ServiceTable` 是实例自身服务表 `σ_n` 的**完整快照**而不是补丁：接受一步即替换；`values.verify(provides, raw)` 构造即校验 `dom(table) ⊆ provides`，内核在接受前再次按实例 `provides` 校验，不通过即拒绝并原子回退。`IterationDelta` 的依赖键新值按 committed `providers` 定位提供者表、核对声明依赖键与当前键存在，用 `values.set_value` 构造提供者新表，撤回在 L-Unload 按栈顺序应用到整个 `Env`（自身表、提供者表、`RetireInstance` 子实例）。续体完全由闭包承担，没有 `IteratorId` 或字符串句柄，状态里保存的是真实函数。因此 Env 不以结构相等为等价：论文的 ≃ 对函数与迭代器是外延行为关系（Def 34，p24；Def 58，p39–40），当前测试以场景与不变量检查覆盖核心行为（实现选择，论文未规定）。

状态机可见性不变：提供键只在 finish 进入 Active 之后才并入 σ_γ 对外可见（Loading/Unloading 期间 `service_table` 可有值但不被解析；p33 式(46)）。目标解析偏离 ω 时，L-Divert 只把实例连同累加器路由到 Unloading，随后由 L-Unload 在 `¬has_dependents` 时 LIFO 应用累加器；它既不执行逆操作也不重启（p37）。对 Loading 中的迭代器：landing 分支调用一次 `effect.next` 并应用 `Some(Yield)` 的 delta/undo 或 `Some(Instantiate)` 的 O-Insert 后进入 Unloading，探测到 `None` 视为恒等；abort 分支**不调用** `next`（`service_table` 不变、undo 不入栈、不插入子实例），对应论文 L-Divert 的 abort 前提 `(δ,h)=(γ,id_Γ)`（p37）。不采用“先调用后丢弃”：M0 纯闭包下状态确实不可区分，但 M1 的组件闭包可能持有副作用，多调一次会产生论文没有的可观察行为（p55）。论文的异步宿主是惯性宿主，只提供 landing 分支（§4.4 Asynchrony，p55），M1 遵循这一点；M0 同步模型两者都可由规则/驱动选择（实现选择，论文未规定）。

**M1 接缝：外层 driver 与 host-applies-δ（实现选择，论文未规定）。** 论文的 Asynchrony 扩展把迭代与逆操作的结果视为 future（p55）；Alg 1 的 `execute(callback, guard)` 每步先查 guard 再 `await iter.next()`，把逆操作折成 `value ∘ inverse`（p59）；Alg 4–5 把组件 apply 绑定为 `fiber.apply`、以 target 是否变化决定 reload/unload 链（p62–63）。syrup 的 M1 照此把外部世界接上：内核仍是自驱的纯函数，外壳逐迭代驱动内核规则；每个 `Yield(delta, undo, next)` 或 `Instantiate(component, next)` 之后，外壳执行 δ 描述的外部效应（起进程、拿 Subject、绑定端口等），把结果写回上下文 γ（下一轮由 `effect.new` 组装的 `Context(name, service_table, providers, dep_values)`），再让内核调下一次 `effect.next`。内核不执行 IO，只按纯函数推进状态机；外壳不决定生命周期，只落实每一步已经描述好的效应。需要宿主回执的效果（例如先起组件进程拿到 Subject，再把它写进 `service_table` 的 provide 项）拆成**请求步 + 应用步**两次迭代：请求步的 `IterationDelta`（经 `ServiceTable` 表项/效应）描述要做的外部动作，外壳执行后把句柄写回上下文；应用步再产出注册用的完整新 `ServiceTable`。这一模式由库侧 helper / 组合子（如 `request_then_apply`、`provide_service`、`register_tool`、`on_dispose` 等）封装“请求步 + 应用步”的模板（实现选择，论文未规定），组件作者用组合子拼装迭代器即可，因此不存在“组件作者更难写”的代价。

**step-ack 的定位。** 内核的事件契约只有编排事件 `Insert` / `InsertChild` / `InsertAnonymous` / `Retire` / `Remove`（§2.2、§5.2）；迭代由内核直接调用 `i` 表达，不是事件。M1 外壳在落实一步 δ 的外部效应时，可以与组件进程使用请求/回复确认（step-ack）：外壳等组件确认该外部动作完成后再把结果写回上下文、驱动下一次迭代。若保留 ack，它**仅是外壳内部的执行/背压协议**（实现选择，论文未规定），不是内核事件契约，也不构成论文 effect iterator 的中断边界——中断边界是 `i(γ)` 返回 Yield / Raise 的迭代边界本身（Def 17，p15；Alg 1，p59）。稳态数据面仍走异步消息 + reply Subject（§6.2），不经过迭代器。

**保留的约定。** 内核态效应（服务表、事件订阅、工具注册等共享状态）必须有内核可执行的逆操作；外部不可逆发射（调模型、写文件、执行命令）不是内核效应，写入 append-only 会话日志，不做“撤销”承诺；逆操作正确性是组件作者义务（Def 37，p25；p59），内核不验证，每个 seam 的提供者应有一组“插入 → 移除 → 状态还原”的测试；每次激活的逆操作按 LIFO 累积、在 L-Unload 时各执行一次（Thm 16，p15；Def 17，p15）。M1 另外规定优雅卸载的进程内清理与超时强杀（实现选择，论文未规定；§12）。

### 5.4 内核外壳与 OTP 分工

- 内核本身是一个受监督的 actor；内部状态由 `step` 纯函数演进。外壳负责：执行 Action、监视组件进程、驱动定时器/控制消息，以及按 §5.3 的 host-applies-δ 接缝逐迭代驱动内核——每次 `Yield` 后执行 δ 描述的外部效应并写回上下文，再让内核调下一次 `i`（实现选择，论文未规定）。内核自身不执行 IO。
- 组件进程挂在 dynamic/factory supervisor 下，以 **temporary** 子进程方式启动：是否重启由内核的迁移决定，保证“理解与决策的唯一来源”在内核，而不是 supervisor 和内核各管一半。
- 内核自身由顶层 static supervisor 监督；内核重启按期望配置全量重新插入组件重建（实现选择，论文未规定）；论文汇合性针对同一编排步序列的最终静默态，不保证从当前服务表快照恢复（Thm 80，p54）。旧组件进程随之停止，按配置重新激活。
- 组件崩溃是正常事件（`Down`），不是异常分支；内核不针对插件行为写防御性 try/catch。内核自身的正确性交给纯函数测试与属性测试，而不是运行时兜底。
- **重启 ≠ 回滚**（§2.5）：组件崩溃或换代后，内核撤销其注册贡献并由新实例重新激活；崩溃、监督重启与重试属于 OTP 外壳（实现选择，论文未规定）。论文的 Failure 扩展只规定迭代 raise 时沿 Unloading→Inactive 退出、把错误记为 fiber 上的 outcome，重试等同于重新插入一次（§4.4 Failure，p56）；进程堆状态不恢复，持久状态靠会话日志/外部存储重建或显式迁移（实现选择，论文未规定）。
- **命名必须是 binary，禁止 atom（M1 实现约束）**：注册表键（`ServiceKey`）与实例名字（`InstanceName`）必须是 binary，禁止 `binary_to_atom`（含 `gleam/erlang/atom`）；OTP 进程注册/注册表不得用内核生成的名字（尤其匿名实例的 `$` 前缀名）做 atom——atom 不可回收，循环里动态建 atom 会持续膨胀。

## 6. 进程与通信模型

actor 关系总览（双箭头 = 请求/回复的异步消息；虚线 = 监督、监视或模块加载；图中只画代表性链路，实际任意组件都可声明任意服务键依赖）：

```mermaid
flowchart TB
  Desired["装配层<br/>期望组件集合 + 每实例配置"]

  subgraph OTP["OTP 监督结构"]
    Top["Top Static Supervisor"]
    Dsup["Dynamic / Factory Supervisor<br/>（组件以 temporary 子进程启动）"]
    Kernel["Kernel Actor<br/>fibers · services · committed views · effect stacks<br/>纯函数 step(state, event) 驱动"]
  end

  subgraph Comp["组件 actor（每个组件实例 = 一个进程）"]
    Loop["Agent Loop<br/>core/loop 消费者"]
    LLM["LLM 适配器<br/>core/llm 提供者"]
    Tools["工具组件<br/>core/tools 提供者"]
    Sessions["会话日志<br/>core/sessions 提供者"]
    Sandbox["沙箱<br/>core/sandbox 提供者"]
    Custom["自定义插件组件<br/>myorg/foo"]
  end

  Beam["插件 .beam 模块<br/>code:load_file 动态加载"]
  Beam -.->|"manifest/0 · start/2"| Custom

  Desired -->|"O-Insert / O-Retire / O-Remove"| Kernel
  Top -->|"permanent"| Kernel
  Top -->|"supervises"| Dsup
  Dsup -->|"temporary child"| Loop
  Dsup -->|"temporary child"| LLM
  Dsup -->|"temporary child"| Tools
  Dsup -->|"temporary child"| Sessions
  Dsup -->|"temporary child"| Sandbox
  Dsup -->|"temporary child"| Custom

  Kernel <-->|"M1 外壳 host-applies-δ：逐迭代调用内核规则<br/>执行 δ 的外部效应 · 写回上下文 · 再调下一次 i<br/>（step-ack 仅为外壳内部执行/背压协议，实现选择）"| Comp
  Kernel -.->|"monitor：DOWN → 停用消费者 · 回滚已登记效应"| Comp

  Loop <-->|"mailbox：complete（Subject(Envelope)）"| LLM
  Loop <-->|"mailbox：执行工具"| Tools
  Tools <-->|"mailbox：exec / fs"| Sandbox
  Loop <-->|"mailbox：append / read"| Sessions
  Tools <-->|"mailbox：追加工具结果事件"| Sessions
  Custom <-->|"mailbox：自定义方法 + 自有 codec"| LLM
```

### 6.1 插件 = 受监督 actor，跨组件只走 mailbox

- 插件包可以安装一个或多个组件；**组件是 actor**，拥有独立状态与邮箱。
- 组件间所有交互都通过消息；没有共享可变状态、没有跨组件直接函数调用。
- 每个提供键对应一个 `Subject(Envelope)`；提供者进程按 `method` 自行分发。
- 收益：进程隔离、崩溃即状态丢弃、monitor 级联、天然能力边界（只暴露 Subject）、将来移到独立节点时协议不变。

### 6.2 信封与 RPC

```gleam
pub type Envelope {
  Envelope(
    method: String,
    payload: Dynamic,
    reply: Option(Subject(Reply)),
  )
}

pub type Reply =
  Result(Dynamic, RpcError)

pub type RpcError {
  UnknownMethod(String)
  InvalidPayload(String)
}
```

- **单向消息**：`reply = None`，例如事件式通知、流式 chunk。
- **请求/回复**：调用方创建一次性 reply subject，提供者回复；调用方监视提供者并处理超时（可用选择性接收或统一的等待助手）。
- **基础设施失败不变成 Reply**：提供者进程退出或超时，是 exit/DOWN 事件；等待方按 let it crash 让进程退出，由内核迁移与监督策略接管。提供者死亡本身会触发内核停用消费者，因此消费者崩溃与内核状态迁移是一致的，不需要“调用前检查活着没”的防御代码。
- **领域错误是数据**：模型 API 报错、工具执行失败、用户取消、外部输入解码失败，进入回复载荷，由业务逻辑决定呈现给模型或用户。
- **调用方向单向**：agent loop → tools → sandbox 这类链式方向；禁止提供者同步回调消费者形成环。需要回调时使用异步 reply subject 或事件订阅。
- **背压**：BEAM 邮箱无界；流式输出与长任务必须设计准入/限流或显式流控（v1 先保证有界缓冲，细节见开放问题）。
- **顺序**：同一发送者对同一接收者 FIFO；不同发送者之间无全局顺序。

### 6.3 类型化门面与自定义协议

核心 seam 由核心发布类型化客户端函数，插件作者在编译期获得完整检查：

```gleam
// syrup/seam/llm.gleam
pub fn complete(
  ctx: Ctx,
  req: CompletionRequest,
  timeout_ms: Int,
) -> Result(CompletionResponse, ModelError)
// 内部：编码 -> Envelope(method: 'complete', ...) -> 发送 -> 等回复/监视 -> 解码
```

- **插件自定义服务和协议**：键名带命名空间（`myorg/browser`），双方共享 codec；同一生态可抽独立 Gleam 接口包，跨语言用 JSON/外部 term。内核只负责路由信封，从不解析自定义载荷。
- **事件**同理：核心事件有类型化 helper；自定义事件用字符串键 + 动态载荷，双方自行约定 codec。

## 7. 类型化策略：尽可能类型化，边界开放

| 层 | 类型状态 | 内容 |
|---|---|---|
| 内核与状态机 | 完全静态 | 生命周期、依赖图、committed view、效应栈、监视与调度 |
| 核心 seam 门面 | 完全静态 | llm / tools / sessions / loop / prompt / sandbox 的请求、响应与客户端函数 |
| 开放注册表与信封 | 动态边界 | 字符串键、`Envelope.payload: Dynamic`、插件 config、自定义事件载荷 |
| 外部输入 | 边界解码 | `gleam/dynamic/decode` 解码 config、工具参数、模型结构化输出 |
| 插件作者接口 | 编译期静态 | 插件是独立 Gleam 包，依赖核心 API 包获得编译期检查 |

纪律：

- `Dynamic` 只允许出现在 `syrup/wire*`、RPC 助手、seam codec、插件入口适配器；`kernel/` 与核心状态中不得导入 `gleam/dynamic`（CI 检查）。
- 不设封闭的 seam 枚举作为注册表；核心 seam 只是预置的类型化门面。新增能力维度不需要改内核。
- **跨边界数据视为 wire 数据**：显式编解码；核心内部结构变化不承诺被旧插件二进制直接理解。
- ABI 漂移接受为 BEAM 常态：插件按核心 API 版本重编；不匹配时加载失败或进程启动即崩，由监督树记录并退出，不做兼容层。配置/工具参数/模型输出的解码是为了校验外部输入，不是 ABI 防御。
- 键命名空间：`{package}/{key}`；核心键以 `core/` 开头。注册时内核校验格式。

## 8. 扩展与组合机制

### 8.1 拒绝配置补丁：为什么不做 cordis.patch.yaml 式分层

cordis.patch.yaml 模式（准确地说是 dsh 的 bundle / profile / home / CLI 多层 patch 文件）把插件组合建模为：按 bundle 顺序依次应用 patch，每项要么 `insert` 新行，要么按 `id` 覆盖已有行的 config（整行替换），越晚的层覆盖越早的层。它的问题不是难用，而是产生隐藏控制流：

- 实际生效的插件图不在任何单一文件里，而是多层 patch 按顺序叠加后的结果；要判断“到底跑了什么”，必须知道层序、bundle 安装顺序和全部 id 冲突。
- 顺序就是语义：bundle、profile、home、CLI 的先后，谁晚谁赢；id 冲突静默覆盖。
- 配置改动能改变插件行为乃至注册哪些能力，配置本身承担了控制流。
- 插件包自带会自动生效的 patch，安装即改变宿主组合；id 命名空间成为跨包耦合点。
- 配置是运行时才校验的非类型化数据，还允许 `!!js` 这类标签在配置里执行任意代码。

syrup 的立场：**行为在代码里，组合是显式的数据，配置只传值。**

### 8.2 四类扩展落点

| 扩展需求 | 机制 | 是否改核心 | 组合层表现 |
|---|---|---|---|
| 替换某个能力实现（LLM、loop、sessions、sandbox…） | 新组件提供同一个独占服务键（seam provider），或选择另一个已有提供者 | 否 | 在期望集合中选择该提供者；同一独占键出现两个提供者 = 校验错误，不自动覆盖 |
| 增加能力贡献（工具、skill、命令、事件处理器、后台任务） | 组件激活时通过效应注册（带组件 id 命名空间） | 否 | 组件在期望集合中即生效；贡献可经内省查看归属 |
| 权威性拦截/策略（权限、工具过滤、模型路由） | 建模为显式服务键的提供者（如 `core/tool-policy`），而不是靠订阅顺序抢控制权 | 否 | 与其他 seam 一样在组合中显式选择提供者 |
