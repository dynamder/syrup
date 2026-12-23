# syrup 设计文档：OTP 上的可组合 agent harness 内核

- 状态：v0.8（2026-12-24）
- 修订说明（v0.8，2026-12-24）：内核按工程可读性重构：`State` 改为 `Env`（按阶段分 `inactive` / `loading` / `active` / `unloading` 四张表）；`Lifecycle` 改为 `instance_phase` 模块中的 `Inactive` / `Loading` / `Active` / `Unloading`；`Reloading` 改名 `Loading`（首次加载与重新加载共用同一阶段）；`Instance` 以阶段类型参数做 type state；`rules.gleam` 改为 `operations.gleam`；`derivation.gleam` 改为 `query.gleam`；`expected_resolution` 改为 `required_providers`；`Resolution` 改为 `Providers`；`Instance.outcome` 改为 `failure`；`equiv` 移出生产 `src`。语义与论文契约未变。
- 修订说明（v0.7，2026-12-23）：`Context` 增加依赖值读取投影 `dep_values`（`σ_m | d_n`，经 committed ω 读，Def 55(2) p38）；读依赖值已提供、写依赖键仍不提供（组件语言裁剪，规则与定理不变）。
- 修订说明：v0.6：`Value` 改名 `ServiceValue`（模块 `cane/service_value`）；终止探测协议已由人确认为等价变换；语义未变。v0.5：对齐 cane spec v3.2（M0-1c：16 模块拆分、论文术语↔工程命名映射表、§5.1/§5.3 按 `Instance`/`Bindings`/`Update`/`Resolution`/`Undo`/`Context`/`next -> Option(Step)`/`owned_by` 对齐、补充注册表键与实例名字必须是 binary 且禁止 atom 的约束）；此前 v0.4：补回 interception 用途说明、§5.1 示意类型对齐并标注仅示意；v0.3：效应模型改为内核自驱纯闭包迭代器 + M1 host-applies-δ；v0.2：理论层按论文 arXiv:2608.25512 校订。
- v0.2 清单外调整：v0.2 除 42 条清单外还做了若干一致性调整，逐条见 `docs/tmp/cane/design-revision-log.md` 的“顺带调整”一节。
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
- **fiber**：组件 (d,p,e) 的一次运行时实例，以注册表中的新鲜名字标识，字段为 ⟨d,p,e,π,σ,τ,θ⟩：依赖声明 d、提供声明 p、效应迭代器 e、父指针 π（实例化它的 fiber 名或 root）、自身 coeffect 表 σ、退役标记 τ、四态生命周期 Inactive / Reloading / Active / Unloading（各态携带累加器与 committed view）（Def 49，p32）。
- **可逆效应**：每次上下文变换成对交出正向操作与逆操作；逆操作按 LIFO 累积；加载中断时只回滚已执行部分（Def 17，p15；p36；p37；p56）。
- **响应式余效应**：共享上下文 σ_γ 是各 Active fiber 自身 coeffect 表的并（派生而非独立存储，p33 式(46)）；fiber 只能经自己声明键的效应写自己的表，读取时经 committed view 指向提供者的表（p36）；组件声明依赖集 d，变化按依赖满足与否分类为激活 / 停用 / 中性（Def 22，p18）。**committed view 记录依赖键到提供者 fiber 身份的映射，而不是只记录值**（Def 49，p32；p36）；即使新提供者提供相等的值，也必须重新解析（p36）。
- **L-Leave 与 L-Unload 分离**：L-Leave 先停止对外提供（新消费者不再解析到它）而保留已有消费者的 committed view（p37）；当不存在其它 installed（θ≠Inactive，含 Reloading）fiber 的 committed view 引用它（¬relied_n，Def 54，p36）时，L-Unload 应用累加器、丢弃 committed view 并回到 Inactive（p37）；终止组件进程是 OTP 外壳动作，不属于论文规则（实现选择，论文未规定）。

### 2.2 九条规则（实现对照表）

| 规则 | 类型 | 含义 |
|---|---|---|
| O-Insert | 编排 | 取一个未使用的新名字，父指针为已登记 fiber 名或 root，组件 (d,p,e) 合法，且其提供键集 p 与所有已登记 fiber 的 p_m 不相交；新增条目 ⟨d,p,e,π,∅,⊥,Inactive⟩（p34） |
| O-Retire | 编排 | 只把该 fiber 的退役标记 τ_n 置 ⊤，对所有生命周期状态无条件适用；它不改变状态机、不级联修改消费者，消费者因目标解析变 ⊥ 自行经 L-Leave→L-Unload 停用（p34–35） |
| O-Remove | 编排 | 仅当该 fiber 已退役、处于 Inactive、自身表为空且没有子 fiber（没有其它条目的父指针指向它）时，将其从注册表移除；释放的名字可被后续 O-Insert 复用（p34；p43） |
| L-Begin | 生命周期 | 依赖满足（θ=Inactive 且 target_n(γ)≠⊥）→ 固化 committed view，进入 Reloading，开始执行效应（p36） |
| L-Iter | 生命周期 | 仅当当前目标解析仍等于已固化的 committed view ω 时，消耗迭代器一步，把新逆操作按 LIFO 组合进累加器，剩余迭代器 i' 与 ω 留在 Reloading(i', g∘h, ω) 中（p36） |
| L-Finish | 生命周期 | 加载正常结束且解析未变 → Active（p36） |
| L-Divert | 生命周期 | 当目标解析偏离已固化 ω 时，将 fiber 连同已累积的累加器路由到 Unloading（中止当前迭代或让其落地；异步宿主只取落地分支）；不在 L-Divert 中执行逆操作或重启，随后由 L-Unload 在 ¬relied_n 时回滚至 Inactive，条件再满足时由另一次 L-Begin 重新激活（p37；p48；p55） |
| L-Leave | 生命周期 | 提供者停止对外提供键，已有消费者绑定保持有效（p37） |
| L-Unload | 生命周期 | 当 fiber 处于 Unloading 且 ¬relied_n 时，应用累加器并丢弃 committed view，回到 Inactive（p37）；停止组件进程与回收进程内资源是 OTP 外壳的附加动作，不是论文演算的规则（实现选择，论文未规定） |

### 2.3 论文保证的性质（验收目标）

- 保持性（Thm 64）：每一步都维持注册表良构（Def 63，p43；Thm 64，p43）
- 时间可组合（Thm 68 / Cor 69，p46–47）：任意交错下应用组件累加器后，各 fiber 的表落在“其余步骤作用于其起始状态”会得到的位置（按表相等 ≃_K，逐绑定仅到 ≃_k；控制字段不参与比较，已发出的消息不撤回）；episode 结束时该 fiber 自身表为空；若其实例化的 fiber 在区间内步进，则不解读为“从未插入”。
- 空间顺序（Thm 70，p47）：只有当消费者 m 的 committed view 把某声明键解析到提供者 n 时，m 的 episode 才严格开在 n 的 episode 内、且在 n 的 episode 闭合时先于 n 闭合（提供者 episode 不闭时无此闭合次序）；该解析在 m 的 episode 内不变，且该键在提供者表中存在、其值只由声明该键的 fiber 的操作修改。
- 解析一致性（Thm 71，p48）：一次激活的 Reloading 区间内所有迭代都面对同一已固化解析 ω；若目标解析在完成前偏离，则下一步恰为 L-Finish（进入 Active）或 L-Divert（进入 Unloading 并经 L-Unload 回滚）；L-Divert 落地的那一步可能基于已失效的解析安装效应，但随后由累加器撤回。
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
| — | `UnknownFiber` | `error.Error` / `env.Entry` |
| `F_γ : 𝔑 ⇀ 𝔉Γ`（Def 50 p32） | `State.fibers` | `Env` 的 `inactive` / `loading` / `active` / `unloading` 四张阶段表 |
| σ_n：该实例自己建立的绑定表 | `Own` / `own` | `Bindings` / `bindings` |
| δ：一次迭代写下的完整新 bindings（不是补丁） | `Delta` | `Update` |
| Def 48 p31 `dom(σ_n) ⊆ p_n` | `UndeclaredProvide`（单模块） | `update.UndeclaredKey` |
| `i(γ)` 读取的上下文 | `IteratorContext` | `Context`（含 `bindings` / `providers` / `dep_values`） |
| ω（Def 49 p32）：依赖键 → 提供者名字，只记身份 | `CommittedView` | `Providers`（字段名 `providers`） |
| h（Def 17 p15）：本步的撤回见证 | `Inverse` | `Undo` |
| σ_γ（式 46 p33）：只并 Active 实例 | `sigma_gamma` | `query.visible_services` |
| γ ⊧ d（p33） | `models` | `query.deps_satisfied` |
| target_n（Def 53 式 48 p35） | `target` / `target_by_name` | `query.required_providers`（唯一入口） |
| installed_n（式 44 p32） | `installed` | `query.is_installed` |
| relied_n（Def 54 式 50 p36） | `relied` | `query.has_dependents` |
| quiet（Def 53 式 49 p35 + §4.4 p56） | `quiet` | `query.is_settled` |
| g 的 LIFO 应用（p36） | `apply_inverse` / `apply_accumulator` | `undo.apply` / `undo.apply_all` |
| 阶段 θ | `Lifecycle` | `instance_phase.Inactive` / `Loading` / `Active` / `Unloading`；`Instance(phase)` 做 type state |
| §4.4 error outcome | `outcome` | `InstanceData.failure: Option(String)` |
| O-Remove 前提 `σ_n=∅`（p34） | `KernelError.TableNotEmpty` | `error.Error.BindingsNotEmpty` |
| L-Unload 逐个发出逆操作（p37） | `Action.RunInverse` | `Action.RunUndo` |
| 键在 `service_key.new` 构造即校验，事件路径不可达 | `KernelError.InvalidKey` | 删除 |
| 契约 2：未知名字在调用点不可表示 | `FiberRef` | 删除；改为“不存在静默路径”（按名字的公开函数返回 `Result`，唯一例外 `is_relied_on`：Def 54 量词 + Def 63(3) 的数学结论） |

保留不改：`Component`（Def 48 的 `(d,p,e)`）、`Parent`（π）、`Step.Yield/Raise`、`deps/provides/retired/failure`、`provider_of`、`Table`。模块归属：`Instance`/`InstanceData`/`Parent` 归 `cane/instance`，阶段数据归 `cane/instance_phase`，`Providers` 归 `cane/providers`，登记表 `Env` 归 `cane/env`，只读判断归 `cane/query`，状态转换归 `cane/operations`，驱动循环归 `cane/step`，`Iterator`/`Step` 归 `cane/iterator`，`Table` 归 `cane/table`；`src/cane.gleam` 只做类型别名。

## 3. Cordis 语义 → Gleam / BEAM 映射

| 论文 / cordis 概念 | syrup 实现 | 说明 |
|---|---|---|
| fiber | 受监督的组件进程（actor） | （实现映射，非论文语义）fiber 由受监督组件进程承载，每个组件实例一个进程，拥有独立堆与邮箱 |
| 可逆效应 | M0 内核按组件记录的逆操作栈（LIFO，来自迭代器的 Yield）；进程堆丢弃与 monitor 通知属 M1 外壳 | （实现映射，非论文语义）内核态撤销由内核逆操作栈按 LIFO 实现；进程/监控与外部效应执行属 M1 外壳（§5.3）；论文语义是任意上下文变换的逆操作，其见证由组件作者负责、内核不验证（Def 8/17，p12/15；p59） |
| 故障恢复 | supervisor/内核按策略重启组件 + Down 迁移 | （实现映射，非论文语义）组件故障后的重启属 OTP 外壳策略，论文未规定进程与崩溃；重启前先撤销注册贡献，再由新实例重新激活 |
| 响应式余效应 | 内核服务表 + 纯函数迁移 `step` | 依赖声明、激活/停用分类由内核完成 |
| committed view | `Resolution`（M0 为 `Dict(ServiceKey, InstanceName)`；M1 可扩为 `Binding(provider_id, generation, target)`） | committed view ω 记录每个声明键对应的提供者 fiber 身份而非值（Def 49，p32；p36）；generation 与目标 Subject 是 syrup 的实现字段（对应 p63 的 fiber.committed 与 target 摘要），论文无 generation 概念（实现选择，论文未规定） |
| L-Leave | 撤回服务表中的键，新解析不再指向该提供者；旧消费者手里的 Subject 仍可用 | 旧绑定在消费者侧保持有效直到其停用（p37）；Subject 为实现承载（实现选择，论文未规定） |
| L-Unload | 守卫是谓词 ¬relied_n：不存在其它 installed（θ≠Inactive，含 Reloading/Unloading）且非自身的 fiber 的 committed view 引用 n 时执行累加器并停止提供者进程 | 计数是其等价编码（Def 54，p36；p37）；“崩溃经 monitor 自动扣减”属于 M1 外壳（实现选择，论文未规定） |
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

### 5.1 数据模型（示意）

v0.8 当前实现以 `cane/src` 为准：`Env` 按 `InstancePhase` 的四张阶段表存储，`Instance(phase)` 用阶段类型参数做 type state；当前权威类型见 `cane/env.gleam`、`cane/instance.gleam`、`cane/instance_phase.gleam`。以下保留早先的 M1 承载示意，仅用于对照 generation/target/pid 等未来字段；M0 代码不含这些字段。

```gleam
// 仅示意：命名与 cane 规格 spec v3.2 对齐；权威签名见 docs/tmp/cane/spec.md §2
pub type ServiceKey = String

// M1 实现字段示意：generation/target 是外壳扩展（实现选择，论文未规定；论文 ω 只记身份，Def 49 p32）
pub type Binding {
  Binding(
    provider: String,          // 组件实例 id（论文 ω 中的提供者身份，Def 49，p32）
    generation: Int,           // 实现字段：解析代际；提供者替换即递增（论文无 generation）
    target: Subject(Envelope), // 实现字段（对应 p63 的 fiber.target 摘要）
  )
}

// spec v3.2 的 M0 定义：Resolution = Dict(ServiceKey, InstanceName)（只记身份）；此处 Binding 是 M1 承载
pub type Resolution = Dict(ServiceKey, Binding)

// spec v3.2 同名类型为 Undo（h 的编码：Withdraw / Restore / Custom）
pub type Undo {
  Withdraw(ServiceKey)
  Restore(ServiceKey, String)
  Custom(String)
}

pub type Iterator {
  Iterator(fn(Context) -> Option(Step))
}

pub type Step {
  Yield(update: Update, undo: Undo, next: Iterator)
  Raise(reason: String)
}

pub type Context {
  Context(
    name: InstanceName,
    bindings: Bindings,
    resolution: Resolution,
    dep_values: Table, // σ_m | d_n 投影：读经 committed ω（Def 55(2) p38）
  )
}

pub type Lifecycle {
  Inactive
  // 剩余迭代器 i、累加器 g（逆序栈 List(Undo)）、已提交 resolution ω（Def 49，p32）
  Reloading(remaining: Iterator, accumulator: List(Undo), resolution: Resolution)
  // Active 必须保留累加器，否则不能在 Active→Unloading→Inactive 路径 LIFO 回滚（Def 49，p32）
  Active(accumulator: List(Undo), resolution: Resolution)
  Unloading(accumulator: List(Undo), resolution: Resolution)
}

pub type Instance {
  Instance(
    deps: List(ServiceKey),     // d
    provides: List(ServiceKey), // p
    effect: Iterator,           // e：效应迭代器，γ 的纯函数（Def 17，p15；§5.3）
    parent: Parent,             // π：实例化者或 root（spec v3.2：Parent { Root | Child(InstanceName) }）
    bindings: Bindings,         // σ：自身 coeffect 表；spec v3.3 的 Table = Dict(ServiceKey, ServiceValue)，此处 M1 承载 Subject（实现选择，论文未规定）
    retired: Bool,              // τ
    outcome: Option(String),    // §4.4 error outcome；None = error-free
    state: Lifecycle,           // θ
    pid: Option(ProcessId),     // pid 是 M1 外壳字段（实现选择，论文无 pid）
  )
}

pub type State {
  State(
    instances: Dict(InstanceName, Instance), // 注册表 F_γ：名字是键（InstanceName），不是 Instance 的字段
    unowned: Table,                          // Γ 中不属于任何实例的其余绑定（Def 50 p32）；M0 不读写
    next_generated: Int,                     // 匿名实例名字计数器；$ 前缀保留给内核生成
    epoch: Int,                              // M1 日志/外壳编码（实现选择，论文无此概念；spec v3.2 的 State 无 epoch）
  )
}

// 纯迁移：内核 actor 外壳只负责执行返回的 Action
pub fn step(state: State, event: Event) -> #(State, List(Action))
```

说明：

- `Lifecycle` 的累加器在论文是复合函数 g，实现用逆序栈编码；`Active` 必须保留累加器，否则不能在 Active→Unloading→Inactive 路径 LIFO 回滚（Def 49，p32；实现选择）。`Reloading.remaining` 必须与实例同名 owner（`iterator.owned_by`）。
- `Context.dep_values` 是 `σ_m | d_n` 投影（Def 55(2)，p38）：键域恰为该实例声明的依赖键，读经 committed ω（不是当前解析）；键缺席合法（不 panic、不报错）。有 `State` 时经 `derivation.context_for` 装配，`context.new/4` 只用于无 `State` 的合成场景。读依赖值已提供、写依赖键仍不提供（组件语言裁剪，规则与定理不变）。
- `Undo` 语义上是任意上下文变换函数（Def 8/17，p12/15），其“确实复原”的见证由组件作者负责、内核不验证（p59）；`Undo` 构造器枚举（撤回提供、退订事件、移除工具、取消定时器、停止子进程等）是 M0 的编码选择（实现选择，论文未规定）；事件/工具/定时器概念不在论文中。spec v3.3 把 M0 编码收为 `Withdraw(ServiceKey)` / `Restore(ServiceKey, ServiceValue)` / `Custom(String)` 三构造器（`docs/tmp/cane/spec.md` §2），语义同此。组件进程内的清理闭包由组件在优雅卸载路径执行（实现选择，论文未规定）。
- `generation` 单调递增，用于拒绝已死或已替换提供者的迟到消息/旧绑定（实现选择，论文未规定；论文无 generation/epoch 概念，ω 只记提供者身份，p32；p63 的 uid 永不复用）。
- 依赖满足判定：`deps ⊆ dom(σ_γ)`（σ_γ 由所有 Active 实例的自身 bindings 表并出，p18 式(22)；p33 式(46)）；激活时把每个依赖键解析成 `Resolution`（ω：依赖键 → 提供者名字，只记身份）固化进 Reloading/Active/Unloading（Def 49，p32；p36）。
- 反向依赖表 `relied_by` 不单独持久化，可由所有 resolution 推导；L-Unload 的守卫 `¬is_relied_on`：存在其它实例 m≠n 处于 installed（非 Inactive，含 Reloading/Active/Unloading）且其 resolution 把某声明键解析到 n 时，n 被 rely；引用必须来自其它实例（m≠n，自依赖不阻塞自身 L-Unload）（Def 54，p36）。

### 5.2 组件状态与事件

事件类型（概念）：

- 编排：`Insert(spec)`、`Retire(id)`、`Remove(id)`
- 组件反馈：`Started(id, gen)`、`StartFailed(id, reason)`、`EffectApplied(id, inverse)`、`LeaveAcked(id)`、`Unloaded(id)`
- 外部：`Down(id, reason)`（monitor 报告）、`ServiceChanged(key)`

其中“组件反馈”一类是 M1 外壳与组件进程之间的内部协调事件（实现选择，论文未规定）；M0 内核的事件契约只有编排事件 Insert / Retire / Remove，迭代由内核直接调用纯闭包 `i` 表达（§5.3）。

迁移要点：

- 只有 `deps ⊆ dom(σ_γ)` 的实例能进入 Reloading（L-Begin；target_n(γ)≠⊥ 蕴含 ¬τ 与 γ⊧d，p36）。
- Reloading 期间固化 committed view；解析偏离时触发 L-Divert：把 fiber 与已累积累加器路由到 Unloading（不立即执行逆操作）；待 `¬relied_n` 时由 L-Unload 回滚至 Inactive 并清空 committed view；之后若解析满足由 L-Begin 重新激活，否则停在 Inactive 等待（p37；p48）。
- Active 实例的提供键自 L-Finish 进入 Active 起才进入 σ_γ 对外可见；Reloading/Unloading 期间自身表可有绑定但不被解析（论文固定语义，非实现选择；p33 式(46)）。
- 退役一个提供者是 O-Retire：只把其 τ 置 ⊤，不向消费者级联；消费者因目标解析失效自行经 L-Leave→L-Unload 停用，若之后出现新提供者会自动重新 L-Begin；提供者自己的 L-Leave/L-Unload 由 target 变化与 `¬relied_n` 守卫驱动（p34–35；p36–37）。
- （M1 外壳实现，论文未规定）非预期进程退出（`Down`）由内核按“立即停供 + 保留已登记逆操作 + 在 ¬relied 时 LIFO 回滚 + 按策略重新插入或重试”处理；论文只定义了 Failure 扩展（迭代 raise → 回滚到 Inactive、错误 outcome 留在 fiber、重试即重新插入），没有崩溃、监督或退避概念（§4.4 Failure，p56）。

### 5.3 效应模型：内核自驱纯闭包迭代器 + M1 host-applies-δ

论文的 effect iterator 是 `e(γ) = (δ, h, o)`（Def 17，p15–16）：输入上下文 γ，产出新上下文 δ、逆操作 h 与续体 o（Nothing 或 Just i'）；它是 **γ 的纯函数**，不是挂在组件进程调用栈上的续体。Failure 扩展允许一次迭代用 `Raise` 代替 yield（§4.4 Failure，p56）。syrup 在 M0 直接照此编码：非泛型不透明类型 `Iterator` 包裹 owner 与 `fn(Context) -> Option(Step)`；`iterator.next(iterator, ctx)` 返回 `None` 即 `o = Nothing`（终止），`Some(Yield(update, undo, next))` 即 `(δ, h, Just i')`，`Some(Raise(reason))` 即 §4.4 raise；`Yield.next` 必填，要终止传 `iterator.done()`。`Iterator` 带 owner 校验：`iterator.owned_by(iterator, owner)` 绑定 owner，`next` 校验 `owner == context.name(ctx)`，未绑定或不匹配直接 `panic`（内核不变量，构造上不可能；panic 让误用在测试期炸出来）。`Context` 含 `name` / `bindings` / `resolution` / `dep_values`（`σ_m | d_n` 投影，经 committed ω 读提供者表，Def 55(2) p38）；内核在 Insert 时 `owned_by`，每步把 `Yield.next` 重新 `owned_by` 后存入 `Reloading.remaining`。闭包本身就是续体；M1 在其外再套一层驱动外壳，执行 δ 描述的外部效应并把结果写回上下文，再让内核调下一次 `iterator.next`——即论文 Alg 1 的 host-applies-δ（p59；Alg 4–5，p62–63）。

```gleam
// M0 内核直接调用；Iterator 为非泛型不透明名义类型，只由 iterator 模块构造
pub type Step {
  Yield(update: Update, undo: Undo, next: Iterator)
  Raise(reason: String)
}

pub opaque type Iterator {
  Iterator(owner: Option(InstanceName), next: fn(Context) -> Option(Step))
}

pub type Context {
  Context(
    name: InstanceName,
    bindings: Bindings,
    resolution: Resolution,
    dep_values: Table,
  )
}

pub fn from_fn(next: fn(Context) -> Option(Step)) -> Iterator
pub fn done() -> Iterator
pub fn owned_by(iterator: Iterator, owner: InstanceName) -> Iterator
pub fn next(iterator: Iterator, ctx: Context) -> Option(Step)
```

**M0：内核自驱。** 论文的 i 是 `Γ → Γ × (Γ → Γ) × Maybe(ℑ)`；M0 的 `iterator.next` 返回 `Option(Step)`：`Some(Yield(update, undo, next))` 对应三元组 `(δ, h, Just i')`，`None` 对应 Nothing，`Some(Raise(reason))` 对应 p56 的 raise。内核规则自己消费迭代器，不需要外壳喂事件：L-Begin 只固化 resolution 进入 Reloading；随后每轮对每个 Reloading 实例算 `expected_resolution`——若与已提交 ω 偏离则 divert（Land 分支调用一次 `next` 并应用 `Some(Yield)` 的 update/undo；`None` 为恒等；Abort 分支不调用 `next`、不应用结果）；若相等则调用一次 `next`：`Some(Yield(update, undo, next))` 走 L-Iter（`bindings := update` 为完整新表、undo 前插进累加器、`remaining := owned_by(next, name)`），`None` 走 finish（θ→Active，按当前 bindings 全键发 Expose，**不携带 δ**），`Some(Raise)` 沿 p56 的 Failure 路径进入 Unloading（不应用该步 update/undo，error 作为 outcome 留在实例）。终止探测使论文 L-Finish 拆成“应用 δ 的 L-Iter 步 + 探测到 `None` 的 finish 步”，是不满足论文 L-Finish 字面前提的编码改写（详见 spec §3/§10.5；已确认为等价变换）；空迭代器首次 `next` 返回 `None` 则直接 Active 不发布任何键。`Update` 是实例自身 bindings 的**完整新表**而不是补丁：接受一步即 `bindings := update`；`update.new` 构造即校验 `dom(table) ⊆ provides`，内核在接受前核对 `update.matches_provides(update, p_n)`，不匹配即拒绝并原子回退。续体完全由闭包承担，没有 `IteratorId` 或字符串句柄，状态里保存的是真实函数。因此 State 不以结构相等为等价：论文的 ≃ 对函数与迭代器是外延行为关系（Def 34，p24；Def 58，p39–40），M0 测试以 StateView 加有界迭代器观察实现（实现选择，论文未规定）。

状态机可见性不变：提供键只在 finish 进入 Active 之后才并入 σ_γ 对外可见（Reloading/Unloading 期间 bindings 可有值但不被解析；p33 式(46)）。目标解析偏离 ω 时，L-Divert 只把实例连同累加器路由到 Unloading，随后由 L-Unload 在 `¬is_relied_on` 时 LIFO 应用累加器；它既不执行逆操作也不重启（p37）。对 Reloading 中的迭代器：landing 分支调用一次 `iterator.next` 并应用 `Some(Yield)` 的 update/undo 后进入 Unloading，探测到 `None` 视为恒等；abort 分支**不调用** `next`（bindings 不变、undo 不入栈），对应论文 L-Divert 的 abort 前提 `(δ,h)=(γ,id_Γ)`（p37）。不采用“先调用后丢弃”：M0 纯闭包下状态确实不可区分，但 M1 的组件闭包可能持有副作用，多调一次会产生论文没有的可观察行为（p55）。论文的异步宿主是惯性宿主，只提供 landing 分支（§4.4 Asynchrony，p55），M1 遵循这一点；M0 同步模型两者都可由规则/驱动选择（实现选择，论文未规定）。

**M1 接缝：外层 driver 与 host-applies-δ（实现选择，论文未规定）。** 论文的 Asynchrony 扩展把迭代与逆操作的结果视为 future（p55）；Alg 1 的 `execute(callback, guard)` 每步先查 guard 再 `await iter.next()`，把逆操作折成 `value ∘ inverse`（p59）；Alg 4–5 把组件 apply 绑定为 `fiber.apply`、以 target 是否变化决定 reload/unload 链（p62–63）。syrup 的 M1 照此把外部世界接上：内核仍是自驱的纯函数，外壳逐迭代驱动内核规则；每个 `Yield(update, undo, next)` 之后，外壳执行 δ 描述的外部效应（起进程、拿 Subject、绑定端口等），把结果写回上下文 γ（下一轮由 `context.new` 组装的 `Context(name, bindings, resolution, dep_values)`），再让内核调下一次 `iterator.next`。内核不执行 IO，只按纯函数推进状态机；外壳不决定生命周期，只落实每一步已经描述好的效应。需要宿主回执的效果（例如先起组件进程拿到 Subject，再把它写进 bindings 的 provide 表）拆成**请求步 + 应用步**两次迭代：请求步的 `update` 描述要做的外部动作，外壳执行后把句柄写回上下文；应用步再产出注册用的完整新 bindings 表。这一模式由库侧 helper / 组合子（如 `request_then_apply`、`provide_service`、`register_tool`、`on_dispose` 等）封装“请求步 + 应用步”的模板（实现选择，论文未规定），组件作者用组合子拼装迭代器即可，因此不存在“组件作者更难写”的代价。

**step-ack 的定位。** 内核的事件契约只有编排事件 `Insert` / `Retire` / `Remove`（§2.2、§5.2）；迭代由内核直接调用 `i` 表达，不是事件。M1 外壳在落实一步 δ 的外部效应时，可以与组件进程使用请求/回复确认（step-ack）：外壳等组件确认该外部动作完成后再把结果写回上下文、驱动下一次迭代。若保留 ack，它**仅是外壳内部的执行/背压协议**（实现选择，论文未规定），不是内核事件契约，也不构成论文 effect iterator 的中断边界——中断边界是 `i(γ)` 返回 Yield / Raise 的迭代边界本身（Def 17，p15；Alg 1，p59）。稳态数据面仍走异步消息 + reply Subject（§6.2），不经过迭代器。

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
| 增加全新能力维度 | 自定义带命名空间的服务键 + 自己的 codec；消费者声明依赖 | 否 | 提供者/消费者都在期望集合中 |

事件订阅只用于**观察与可逆增强**：订阅本身是效应，随组件卸载自动退订；顺序由显式注册顺序加内核确定性 tie-break 决定，并可通过内省列出当前订阅者。policy-critical 的行为必须走服务键，不走“谁先注册谁拦截”。

规则不变：每个新需求必须能归入上表之一，否则才允许改内核。内核只做业务无关的组合语义；要求内核理解 LLM/工具/权限业务概念的需求，说明放错层了。

### 8.3 组合模型：单一、完整、可验证的期望集合

类型示意：

```gleam
pub type Entry {
  Entry(id: String, module: String, config: Dynamic)
}

pub type Composition {
  Composition(entries: List(Entry))
}
```

规则：

- 组合是**完整的期望组件列表**：没有层、没有 patch、没有 include/extends、没有 last-wins。
- `id` 是一次运行内组件的唯一实例名，用于日志、监控与依赖解析，不用来做跨层覆盖；重复 id 直接校验失败。
- `module` 是插件入口 BEAM 模块；`manifest/0` 静态声明 `deps` 与 `provides`，`config` 由插件在启动时解码校验。重载 = 加载新 beam + 以新实例重新激活组件（对应论文 HMR 的处置旧 fiber 并从重载模块实例化新 fiber，§5.2.2，p67–69；generation 为 syrup 实现概念，论文未规定）。
- **清单静态**：config 只能参数化组件声明范围内的行为，不能改变 `deps`/`provides` 集合；可选能力拆成独立组件。依赖图在启动前完全可知。
- 每个独占服务键在期望集合中至多一个提供者；冲突是校验错误。
- 配置是纯数据：无表达式、无脚本、无条件、无嵌套合并。密钥等外部输入可由启动器以环境变量注入 config 值，但不影响结构。

定制方式：

- **零编译定制**：预设是代码里的完整 `Composition` 值。用户可用 `syrup config dump --preset <name>` 导出**完整**组合文件，直接编辑该单文件并 `--config` 启动；预设与自定义文件二选一，不叠加，没有“只写差异”的补丁层。
- **代码级定制**：在 Gleam 里构造/变换 `Composition`（普通函数调用与列表操作，类型检查、控制流可见），例如 `preset_standard() |> replace_entry("core/llm", new_entry)`；变换是显式代码，不是配置语言。
- **启动前校验（plan）**：解析 module/manifest，检查重复 id、独占键冲突、缺失依赖、循环依赖、配置解码失败（可调用插件导出的校验入口）；输出计算出的激活顺序与依赖图；有错误则不启动。plan 将输入规范化为确定的编排步序列（排序），故相同期望集合产生相同的编排步序列；在此基础上按 Thm 80（前提：各组件 total on provision、≺ 无环、终止），最终静默态在模实例化名字改名与 ≃ 下相等（p54）。
- **运行时变更**：通过显式的 `reconcile(desired: Composition)` 操作（或 add/remove/replace entry 命令）实施，内核按 O-Retire / O-Insert 迁移；每次变更写入 append-only 会话日志（`composition.changed`，记录调用者与前后状态），可恢复、可审计。默认不监听配置文件；若提供 watch 模式，reload 也必须转化为显式 reconcile 事件并记日志。
- **插件分发**：插件包不携带自动生效的 patch 文件；安装 ≠ 启用。包可以附带示例条目或预设函数供复制，但必须由用户在组合里显式引用。
- **内省**：`syrup plan` / 内核可导出解析后的组件表、依赖图、服务键到提供者、事件订阅者、各组件贡献；没有藏在配置里的东西。

### 8.4 配置来源本身是组件：config provider

配置由谁产生，本身做成独占服务键 `core/config`：provider 的产出是一份完整的 `Composition`，内核是它的唯一消费者。配置不再被内核写死成某种文件解析器，而是和其他能力一样可替换、可升级，遵循同一套生命周期与 generation 语义。

- **自举**：启动器只给一个最小 boot 组合（`core/config` 的一个 provider 条目 + 它的 bootstrap 配置）。provider 启动后发布 `Composition`；内核校验（必须包含该 provider 自身条目以保证自持，合法、无冲突）后把期望集合切换过去。暂时没有处于 active 状态的 config provider 时（也就是更换期间），内核保留上一次有效的期望集合，不把系统拆空。
- **改配置 = 换 config provider**：修改 Gleam 配置模块 → 编译成新的 `.beam` → 加载并启动新 generation 的 provider → 它产出的新 `Composition` 通过 plan 校验 → 内核按 O-Retire / O-Insert 做差量 reconcile；旧 provider 退役；未受影响的组件保持 active。若新 provider 启动失败、产出非法或校验不通过，则丢弃新实例，保留旧 provider 与旧期望集合——配置更新是原子的。plan 将新的 `Composition` 规范化为确定编排步序列后，按 Thm 80（前提：各组件 total on provision、≺ 无环、终止）最终静默态在模实例化名字改名与 ≃ 下相等（p54）；不同编排步序列不保证汇聚到同一状态（p51）。
- **两类内置 provider**（同一接口、同一生命周期）：
  - `config-file`：读单个完整 JSON/TOML 文件产出 `Composition`；零编译、可复制粘贴，适合运维/快速修改，也是无工具链用户的默认与兜底。
  - `config-gleam`：Gleam 模块导出 `pub fn composition() -> Composition`（或接收 bootstrap 配置），用类型化 helper、预设函数与普通代码构造组合；需要 Gleam + Erlang/OTP 工具链，但配置与插件、预设同语言同类型，可复用、可测试、编译期报错。
- **编译型配置的纪律**：密钥等随部署变化的值不编进 beam，由 provider 启动时从环境变量/密钥存储读取并解码；配置模块只产出结构与普通配置值。工具链要求与插件编译一致：配置是独立编译单元，分发时可只分发编译好的 beam，只有修改者需要工具链。Gleam 1.19+ 的 Erlang 后端输出 Erlang abstract forms 交给 OTP 编译器后端（不再生成 Erlang 源码文本，也不自行产出字节码），所以编译机仍需 Gleam + Erlang/OTP；换来的是构建更快、BEAM 堆栈行号准确对应 Gleam 源码。
- **插件即配置源**：第三方可以实现自己的 config provider（读远端、密钥系统、动态发现等），只要提供 `core/config`；它同样在组合中显式选择。配置文件格式因此不再是框架的一部分，而是某个 provider 的内部实现细节。


### 8.5 明确禁止的扩展方式

- 按 id 覆盖/插入的 patch 层、多层配置叠加、last-wins
- 插件安装时自动修改宿主组合
- 配置中的表达式、脚本标签、条件包含、隐式合并
- config 改变声明的 deps/provides
- 通过静默事件订阅顺序决定权威策略
- 隐式配置文件监听（如有，必须成为显式且记入日志的 reconcile）

### 8.6 v1 核心 seam 与事件

v1 核心 seam（预置类型化门面，不是封闭目录）：

| 键 | 职责 |
|---|---|
| `core/config` | 期望组合来源（config provider）；内核是唯一消费者；`config-file` / `config-gleam` 等可替换，改配置走同一 generation 替换 |
| `core/llm` | 模型适配器；补全/流式请求与响应；模型错误作为领域数据 |
| `core/sessions` | append-only 会话日志：追加、读取、查询、恢复、分叉；核心事件 + 自定义事件 |
| `core/tools` | 工具注册（效应）、定义元数据、参数 schema、执行分发、结果回传 |
| `core/loop` | agent 循环驱动：turn/step 语义；可替换为不同模式（标准/极简/code mode） |
| `core/prompt` | 系统提示词装配与入口 |
| `core/sandbox` | 文件/命令/执行环境边界；工具面向此 seam，本地或远程沙箱可替换 |

典型事件：`tool.call.before`（waterfall：可校验/改写/拦截，但权威策略应走 `core/tool-policy` 之类的服务键）、`session.event.appended`（emit）、`loop.step.finished`（emit）、`turn.start`/`turn.end`。事件分发模式：emit（广播）、parallel（并发）、serial（顺序）、bail（短路）、waterfall（链式改写）。事件总线与五种分发模式是 syrup 的扩展设计，论文未规定；若保留有序链式分发（serial/waterfall），必须与可交换的集合式监听表分开，不在论文 Def 44/Thm 47 的可交换性与恢复保证内（p29）（实现选择，论文未规定）。

### 8.7 开发感觉示例（小原型）

一个最小扩展：`my_harness/tool_guard.gleam`，作为组件提供 `core/tool-policy`，按配置拒绝指定工具。

```gleam
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/result
import syrup/component.{type Ctx}
import syrup/config as cfg
import syrup/seam/tool_policy.{type PolicyCall, Allow, Deny}

pub type Config {
  Config(deny_tools: List(String))
}

pub fn manifest() -> #(List(String), List(String)) {
  #([], [tool_policy.key])
}

pub fn entry(id: String, options: Config) -> cfg.Entry {
  cfg.entry(
    id: id,
    module: "my_harness/tool_guard",
    config: cfg.object([#("deny_tools", cfg.list(list.map(options.deny_tools, cfg.text)))]),
  )
}

pub fn start(ctx: Ctx, raw: Dynamic) -> Result(Nil, String) {
  use deny_tools <- result.try(decode_config(raw))
  tool_policy.provide(ctx, fn(call: PolicyCall) {
    case list.contains(deny_tools, call.tool) {
      True -> Deny("blocked by guard: " <> call.tool)
      False -> Allow
    }
  })
  Ok(Nil)
}

fn decode_config(raw: Dynamic) -> Result(List(String), String) {
  let decoder = {
    use deny_tools <- decode.field("deny_tools", decode.list(decode.string))
    decode.success(deny_tools)
  }
  decode.run(raw, decoder)
  |> result.map_error(fn(_) { "tool_guard: expected { deny_tools: [String] }" })
}
```

用户配置就是一个普通 Gleam 模块，由 `config-gleam` provider 加载：

```gleam
// my_harness/config.gleam
import my_harness/llm_openai
import my_harness/sessions_file
import my_harness/tool_guard
import syrup/config.{type Composition, Composition}
import syrup/config_gleam

pub fn composition() -> Composition {
  Composition(entries: [
    config_gleam.entry(id: "config", user_module: "my_harness/config"),
    llm_openai.entry("llm", llm_openai.Config(model: "gpt-5", temperature: 0.2, api_key_env: "OPENAI_API_KEY")),
    sessions_file.entry("sessions", sessions_file.Config(dir: "./.syrup/sessions")),
    tool_guard.entry("guard", tool_guard.Config(deny_tools: ["shell"])),
  ])
}
```

改配置就是改上面的模块再 apply：

```diff
-    llm_openai.entry("llm", llm_openai.Config(model: "gpt-5", ...)),
+    llm_openai.entry("llm", llm_openai.Config(model: "gpt-5-mini", ...)),
-    tool_guard.entry("guard", tool_guard.Config(deny_tools: ["shell"])),
+    tool_guard.entry("guard", tool_guard.Config(deny_tools: ["shell", "web_fetch"])),
```

```text
$ gleam build
$ syrup config apply --module my_harness/config
plan: config provider 'config' generation 2
  ~ llm       config changed (model: gpt-5 -> gpt-5-mini)
  ~ guard     config changed (deny_tools: +web_fetch)
  = sessions  unchanged
reconcile: 2 replaced, 0 added, 0 removed; session log: composition.changed
```

编译失败、provider 启动失败或产出不合法时，新 generation 被丢弃，旧 provider 与旧配置继续生效。零工具链用户用内置 `config-file` provider 读等价的 JSON 条目即可。

从原型里得到的开发感觉：

- **写扩展**：只写 `manifest`、配置编码 `entry`、`start` 三小块，不接触 Envelope / Subject / mailbox；策略本体是纯函数，可直接单测；`Dynamic` 只出现在配置编解码边界。
- **改配置**：改普通 Gleam 模块，类型错误在编译期暴露；apply 后只替换变化的条目，未变组件保持 active，失败保留旧状态，没有 patch 层需要追踪。
- **已看到的摩擦点**：每个插件要手写 Config 的 encode/decode（后续可用 codec 辅助减少重复）；自持条目里还要重复写自己的模块名，可改由 provider 自动注入或提供 `self_entry`；manifest 的键尽量用 seam 导出的常量，不要手写字符串。
- **与 §5.3 的接口衔接**：组件效应入口改为产出效应迭代器；上面 `start` 风格的注册调用由库侧组合子封装为“请求步 + 应用步”的 Yield 序列，示例门面形态不变（实现选择，论文未规定）。

## 9. 正确性验收：把论文定理变成测试

内核验收不依赖 harness 能力，全部针对纯迁移 `step` 与小型 actor 集成场景：

| 测试 | 对应性质 | 做法 |
|---|---|---|
| 注册表良构不变量（Def 63，p43） | Thm 64 | (1) 每个条目的父指针落在注册表或 root；(2) 所有已登记条目的提供键集两两不交（含 Inactive/retired）；(3) 每个 installed（θ≠Inactive）fiber 的 committed view 在其依赖上全定义且值指向已登记 fiber；(4) committed view 指向的 fiber 也是 installed（θ≠Inactive，含 Reloading）。不检查“committed == 当前解析”或 relied 计数 |
| 汇合性（Thm 80，p54） | Thm 80 | 固定同一编排步序列，只随机化生命周期步调度与 L-Divert 出口；要求各组件 total on provision 且 ≺ 无环；最终静默态在模实例化名字改名后按 ≃ 相等（表按 ≃_k，控制字段 θ,τ,π,d,p,e 一并比较） |
| 交错精确回滚（Thm 68 / Cor 69，p46–47） | Thm 68 / Cor 69 | 组件效应操作与其它组件操作随机交错；应用该组件累加器后各 fiber 表回到“其余步骤作用于起始状态”的位置（≃_K，逐绑定仅到 ≃_k；控制字段不参与比较），episode 结束时其自身表为空；失败注入后已安装键全部撤回并留下 error outcome（p56）；若该组件实例化的 fiber 在区间内步进，则不解读为“从未插入”；已发出的消息不撤回（p47） |
| 提供者覆盖消费者（Thm 70，p47） | Thm 70 | 任意迁移中，提供者逆操作执行时不存在引用它的消费者（前提：消费者 committed view 引用提供者、m≠n 且两者 installed，p47；p37）；消费者先完成停用；L-Leave 后既有消费者仍可完成调用 |
| 解析一致性（Thm 71，p48） | Thm 71 | 一次激活的 Reloading 区间内所有迭代面对同一已固化解析 ω；若目标解析偏离，下一步恰为 L-Finish（进入 Active）或 L-Divert（进入 Unloading 并经 L-Unload 回滚）；L-Divert 落地的那一步可能基于已失效解析安装效应，随后由累加器撤回 |
| 循环与终止（Thm 73，p49） | Thm 73 / §6.5 | 构造互赖环：相关实例因 L-Begin 前提 γ⊧d 永不满足而保持 Inactive，不阻塞其它实例（§6.5，p74）；在 ≺ 无环、len(e_n)≤K、N 有限三条假设下所有生命周期过程在有限步内到达静默态 |
| 身份而非值 | committed view | 用行为相同的新提供者替换旧提供者，消费者仍被重新激活（p36）；提供者原地覆盖自身绑定不被观察（p63） |
| 访问检查 | — | 未声明 resolve / provide 被拒绝；Inactive 实例不可访问服务（§5.1.4，p64） |
| 崩溃级联（集成） | OTP 协同（论文无崩溃/进程语义） | 杀掉提供者进程：内核撤回提供、停用消费者、回滚内核效应；插入新提供者后自动恢复；订阅/工具注册计数回到基线，无泄漏（M1 外壳扩展；Failure 语义见 §5.2/§5.3，p56） |

## 10. 路线图（个人开发）

| 阶段 | 内容 | 估算 |
|---|---|---|
| M0 纯内核 | `State`/`step`、Def 63 良构四条款、九条规则的状态机、按修订后论文陈述的验收（Thm 70/71 精确条件、Thm 73 三条假设、Thm 80 同编排步与 ≃ 比较）；无进程 | 1.5–2 周 |
| M1 内核外壳 | kernel actor、组件包装与 `Ctx`、monitor/退出级联、效应记录与 LIFO 回滚、优雅/强制卸载、generation 替换；示例组件（Provider/Consumer/Failing）；进程/崩溃/重试/generation 为论文未规定的实现 | 1–2 周 |
| M2 开放边界 | 服务表 + Envelope + RPC 助手、核心 seam 类型化门面、事件总线、动态插件加载（FFI `code:load_file` + `erlang:apply`）、config provider seam（文件 provider）+ plan 校验 | 1–2 周 |
| M3 harness MVP | sessions（append-only + replay/fork）、llm 接一个 provider、tools + 基础工具、默认 loop、prompt、sandbox、headless/CLI 入口；预设 = 组件集合 | 主要工作量，按能力递进 |
| M4 深化 | Gleam config provider 与配置热替换、interception（工具策略、prompt 变换、权限衰减，按 Def 26–27 机制实现否则不能引用论文保证）、realm/隔离（按 Def 24–25 机制实现）、组合 plan/校验与 reconcile 审计、流控、BEAM 热代码加载、进程外插件桥、不可信隔离 | 按需 |

v1 砍掉的东西（防止水多加面）：不写通用 DI、不写 HMR 框架、不写配置 DSL、不做拦截器与 realm、不做多节点。

## 11. 建议代码结构

```
src/
  syrup.gleam                    # 对外入口与便捷重导出
  syrup/kernel/state.gleam       # 状态、事件、不变量
  syrup/kernel/step.gleam        # 纯迁移与 Action 生成
  syrup/kernel/runtime.gleam     # 内核 actor 外壳
  syrup/kernel/loader.gleam      # 装配表与动态模块加载
  syrup/component.gleam          # 组件规格与进程包装
  syrup/context.gleam            # Ctx 与效应 API
  syrup/service.gleam            # 服务表、解析、committed view
  syrup/wire.gleam               # Envelope / Reply（唯一放 Dynamic 的内核边界）
  syrup/rpc.gleam                # 请求/回复、monitor、超时助手
  syrup/event.gleam              # 事件总线与五种分发
  syrup/seam/llm.gleam
  syrup/seam/tools.gleam
  syrup/seam/sessions.gleam
  syrup/seam/loop.gleam
  syrup/seam/prompt.gleam
  syrup/seam/sandbox.gleam
test/
  kernel_conformance_test.gleam
  kernel_property_test.gleam
  kernel_runtime_test.gleam
docs/
  design.md
```

## 12. 风险与开放问题

1. **逆操作正确性**（论文明确保留）：只能靠 API 约定与每个 seam 的成对测试；考虑在测试工具里提供“插入前后快照对比”助手。
2. **在途 turn 与热替换**：组件停用只保证组件级顺序；一次工具执行/模型流可能仍在跑。需要定义 turn 静默协议：退役时等待在途 turn drain 或显式中止并写入会话日志。v1 先规定“组件卸载会中断其长任务，会话日志记录中止”，后续再细化 drain。论文的异步宿主只让在途迭代落地（§4.4 Asynchrony，p55），超时与强杀是 syrup 扩展（实现选择，论文未规定）。
3. **长连接/流与提供者替换**：替换提供者会重启消费者，长连接/流随之中断；若某能力需要跨替换保持连接，应由独立组件（如连接池）承担，而不是依赖 committed view 的旧绑定。
4. **背压与流式**：邮箱无界；流式 chunk 需要订阅者侧限流或有界缓冲策略，M4 前给出方案。
5. **内核单写者吞吐**：几百个组件的规模没有问题；需要多租户/大量并行动态组件时可考虑按 realm 分片，v1 不做。
6. **插件入口与配置格式**：Gleam 编译期组件可直接用类型化配置；动态插件用 `Dynamic`（JSON/外部 term 由 loader 决定）。配置来源是 `core/config` 的 provider（§8.4）：v1 先做 `config-file` 的序列化格式（JSON/TOML 待定）与 plan 校验，`config-gleam`（需工具链）随后；运行时 reconcile 的审计事件格式在 M2 定案。
7. **服务粒度**：v1 每个提供键一个 Subject，按 method 分发；是否拆分 method 级 Subject 视性能与权限需求再定。
8. **gleam_otp 边界与持久状态迁移**：gleam_otp 不支持热代码升级，接受“加载新模块 + 重启进程”的替换模型（实现选择，论文未规定）；持久状态版本演进采用“显式迁移或从会话日志重建、不做自动回滚”是 syrup 的设计选择（实现选择，论文未规定）；论文 §7.3 把 OTP/DSU/HMR 的迁移-重启立场列为相关工作，论文自身实现撤销并重装、内存态不跨重载（p80）。若某组件确实需要跨替换迁移内存态，再在 M4 增加可选的 `migrate_state` 入口（类似 `code_change/3`），并先把会话日志的版本迁移做出来。

## 13. 参考

- 论文：A Programming Paradigm for Spatiotemporal Composability，Yifan Shi、Wei Zhang、Tianyi Cui，arXiv:2608.25512，https://arxiv.org/abs/2608.25512
- 阅读笔记：https://davidlxu.github.io/posts/2026/11/spatiotemporal-composability-cordis-paper-notes
- Cordis 源码：https://github.com/cordiverse/cordis
- DeepSeek Harness：https://github.com/deepseek-ai/deepseek-harness
- Pi：https://github.com/earendil-works/pi （扩展文档 packages/coding-agent/docs/extensions.md，chord 运行时 packages/chord）
- gleam_otp：https://github.com/gleam-lang/otp （actor、static_supervisor、factory_supervisor、supervision）
- gleam_erlang process：https://hexdocs.pm/gleam_erlang/gleam/erlang/process.html
- gleam/dynamic 与 decode：https://hexdocs.pm/gleam_stdlib/gleam/dynamic.html ，https://hexdocs.pm/gleam_stdlib/gleam/dynamic/decode.html
