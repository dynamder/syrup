# cane 架构导航

`cane` 分为纯函数内核与进程运行时两层。`src/cane/model/` 定义身份、值、协议、变更与 effect 类型；`src/cane/kernel/` 只计算 `Env` 上的状态转移，返回新的 `Env` 与 `List(Action)`；`src/cane/runtime/` 持有内核进程、执行 task、按链调度并通过 Erlang FFI 访问进程原语。`src/cane.gleam` 重新导出公开类型。

## 分层

### `model`

- `cane/model/identity`：身份与名字。`Namespace` 用 `global()` 表示全局根节点、`namespace(raw)` 构造命名空间；`InstanceName` 由 `name(raw)` 校验（禁止空串与 `$` 前缀，后者保留给 `generated(index)` 生成的匿名名字）；`InstanceId` 是命名空间 + 名字，名字只在命名空间内唯一；`ServiceKey` 由 `key(raw)` 按第一个 `/` 校验为 `package/key`。校验失败分别返回 `InvalidNamespace`、`InvalidName`、`InvalidKey`。
- `cane/model/values`：值边界。`Value` 就是 `Dynamic`；`ServiceEntry` 是 `fn(List(Dynamic)) -> Value`，metadata 以列表形式原样传入，条目必须纯且不持久化 metadata。`ServiceTable` 不透明，只能经 `verify` / `set_entry` 保证键都在声明的 provides 内，`to_raw` 取回 `RawServiceTable`。`EntryChange`（`SetEntry` / `DeleteEntry`）描述按键写入；`Providers` 把依赖键映射到提供者 `InstanceId`，配以 `get_provider`、`same_providers`、`empty_providers`。
- `cane/model/protocol`：内核输入与输出。`Event` 有 `Insert`、`InsertChild`、`InsertAnonymous`、`Retire`、`Remove`；`Action` 有 `ExposeService`、`UnexposeService`、`RunEffect`、`RunCustom`、`RunCustomBestEffort`、`StopComponent`、`Reject`；`Error` 列出所有拒绝原因；`ReadError` 有 `MissingInstance`、`UndeclaredAccess`、`InactiveAccess`；`FailureCause` 区分 `FailureError` 与 `FailureReason`。
- `cane/model/changes`：变更与撤销。`IterationDelta` 携带一次迭代构造的新自身服务表、依赖键新条目与可选 `Custom` 补偿，由 `delta`、`delta_with_custom`、`table_only` 构造；`Undo` 有 `Withdraw`、`Restore`、`RestoreDependency`、`RetireInstance`、`Custom`；`apply` 与 `apply_all` 在原始服务表上应用撤销记录。
- `cane/model/effect`：迭代器与副作用形状。`SideEffect` 是 `fn() -> Dynamic`，`Continuation` 是 `fn(Dynamic) -> Iterator`；`IterationStep` 有 `Yield(delta, effect, next)`、`Instantiate(component, next)`、`Raise(reason)`；`Iterator` 不透明，由 `from_fn`、`done`、`owned_by` 构造并经 `next` 运行（owner 不匹配返回 `OwnerMismatch`，未绑定返回 `IteratorNotBound`）；`Component` 声明 `deps`、`provides`、`effect` 与 `identity`（用于祖先链再实例化检测）。

### `kernel`

内核模块不执行副作用、不创建进程、不运行 `Custom` 回调；给定 `Env` 与输入，返回新的 `Env` 与待执行动作。

- `cane/kernel/env`：两层 `Env` 树。根是全局命名空间节点，其余命名空间各是一个节点；每个 `Node` 持有四张相位表（`inactive`、`loading`、`active`、`unloading`，键为 `InstanceName`，值为对应相位的 `Instance`）与匿名名字计数器 `next_generated`；`Env` 另持有全局单调的 resume 令牌计数器 `next_token`。`node(env, namespace)` 对不存在的命名空间返回空节点，键只在所在节点解析、不向上回退。`Entry` 包装四种相位的实例；`find`、`has_instance`、`entries_in`、`all_entries`、`has_child` 用于查询，`put_inactive` / `put_loading` / `put_active` / `put_unloading` 与对应的 `remove_inactive` / `remove_loading` / `remove_active` / `remove_unloading` 改表，`set_service_table`、`allocate_token`、`next_name` 提供写入辅助。
- `cane/kernel/instance`：实例四态与实例数据。生命周期的四种相位类型是 `Inactive`、`Loading`、`Active`、`Unloading`：`Loading` 保存剩余迭代器、已积累撤销栈、绑定的 committed 提供者视图、已消耗步数与 `pending`；`Active` 与 `Unloading` 保存撤销栈与提供者视图；`PendingStep` 保存暂停中的 `token`、`delta`、`effect`、`next` 与 `landing` 标记。`Parent` 是 `Root` 或 `Child(InstanceId)`；`InstanceData` 保存 `deps`、`provides`、`effect`、`parent`、`service_table`、`retired`、`outcome`（预期内失败原因）与 `component_identity`。辅助函数有 `new`、`retire`、`loading_parts`、`loading_steps`、`loading_pending`、`active_parts`、`unloading_parts`。
- `cane/kernel/query`：只读查询与读入口。`visible_services` 汇总某一命名空间内活跃实例的服务表；`provider_of`、`deps_satisfied`、`required_providers` 计算 target 视图；`entry_providers` 取实例当前绑定的提供者视图（Inactive 为 `None`）；`has_dependents` / `dependents` 按提供者视图判断依赖者；`is_settled` 与 `is_quiescent` 判断内核是否还有可推进的工作（带 pending 步的 Loading 视为静止，等待 runtime 回传）；`read(env, id, key, metadata)` 按实例绑定的提供者视图路由到提供者表条目，把 metadata 原样交给条目，越界返回 `UndeclaredAccess` 或 `InactiveAccess`。
- `cane/kernel/operations`：注册校验与状态转移。`insert`、`insert_child`、`insert_anonymous` 校验重复身份、组件内重复键、命名空间内 provides 冲突、自依赖、依赖环与祖先链再实例化；`insert` 拒绝 `$` 前缀名字（`ReservedName`），`insert_child` 只接受同一命名空间内正在 Loading 且无 pending 步的父实例、且名字必须是下一个 fresh 生成名（`ChildNameNotFresh` / `ChildParentNotInStep`）。`instantiate`、`retire`、`remove` 分别处理子实例化、退役与移除（`remove` 要求已退役、Inactive、自身表为空且无子实例）。`start_loading` 把依赖已满足且无 `outcome` 的实例从 Inactive 转入 Loading 并绑定 committed 视图。`stage_step` 校验 delta 并分配 token、写入 `PendingStep`、返回 `RunEffect`，此时不应用 Env 变更；`apply_step` 在副作用成功后重新校验 target 与依赖 base，再调用 `apply_delta` 合并自身表与依赖键条目并推导撤销（`Withdraw` 新键、`Restore` 旧条目、`RestoreDependency` 提供者旧条目、`RetireInstance` 子实例、`Custom`）。`apply_instantiate` 插入子实例并把 `RetireInstance(child)` 记到父实例撤销栈。`complete_loading` 在迭代器耗尽时转 Active 并发出 `ExposeService`；`interrupt_loading`、`land_loading`、`discard_loading`、`interrupt_instantiate`、`abort_loading` 实现 target 翻转时的 landing / abort；`stop_providing` 把 Active 转 Unloading 并发出 `UnexposeService`；`finish_unloading` 在没有依赖者时按撤销栈恢复并转回 Inactive，发出 `StopComponent`；`fail_loading` 回滚已积累撤销、写入 `outcome` 并转回 Inactive；`write_dependencies` 只允许改已声明且提供者表中已存在的依赖键值，增删依赖键被拒绝；`panic_instance` 实现 panic 路径的内核序列（见下）。
- `cane/kernel/step`：事件入口与推进循环。`step_with(env, event, branch, fuel)` 先应用事件（外部 `InsertChild` 被拒为 `ChildParentNotInStep`），然后在 `query.is_quiescent(env)` 前反复执行一轮 `leave_phase` → `unload_phase` → `begin_phase` → `probe_phase`：Active 在 target 变化时停供（`stop_providing`）；Unloading 在无依赖者时卸载（`finish_unloading`）；Inactive 在无 `outcome` 且依赖满足时开始加载（`start_loading`）；Loading 无 pending 时推进一步迭代器。Target 与已绑定 committed 视图不同则走 L-Divert：`Abort` 直接中止，`Land` 暂存该步并以 `landing` 标记落地或在实例化处中止。Target 相同则取 `effect.next`：`None` 完成加载；`Raise` 走预期内失败；`Yield` 检查 `fuel`（只计 `Yield` / `Instantiate` 步，终止不耗步）并暂存待决步；`Instantiate` 插入子实例并用其身份继续 continuation。`branch` 类型 `InterruptBranch` 取 `Land` 或 `Abort`，`step` 使用默认 `Land`。`resume_effect_with(env, id, token, result, branch, fuel)` 接收副作用结果：先核对实例与 pending 的 token，失败时回滚并走预期内失败；成功时若 pending 带 `landing` 或 target 相对 committed 已变则按 L-Divert 落地 / 丢弃，否则调用 `apply_step` 应用并继续推进；`resume_effect` 使用默认 `Land`。`panic_instance` 调用内核 panic 序列。

### `runtime`

runtime 持有唯一的 Env 执行者（内核进程）、任务进程与 Erlang FFI。

- `cane/runtime/runner`：内核进程与公开控制面。`start(options)` 启动持有 `Env` 的内核进程；`submit` 提交 `Event`，`deliver_effect` 按原 token 回传副作用结果，`await_idle` 等待所有链空闲且 `query.is_quiescent(env)`，`snapshot` 返回 `Snapshot`（当前 `Env` 与累积 `Report`），`stop` 结束内核进程。`Options` 包含 `fuel`、`effect_timeout_ms`、`custom_timeout_ms`、`transition_timeout_ms`、`control_timeout_ms` 与 `branch`；`default_options` 给出默认值。`Report` 累积 `rejects`、`custom_failures`（`CustomFailure`，原因为 `CustomCrashed` 或 `CustomTimedOut`）与 `stops`；控制面自身失败以 `RuntimeError`（`RuntimeTimedOut` / `RuntimeStoppedUnexpectedly`）暴露。内核循环 `kernel_loop` 串行处理 `Request`（`SubmitEvent`、`DeliverEffect`、`AwaitIdle`、`CancelAwait`、`SnapshotRequest`、`StopRequest`）与 `KernelCast`（`EffectFinished`、`CustomFinished`）；正常转换路径（事件提交、副作用结果回传与任务结果回传 `resume_from_effect`）在受监视的独立任务中经 `perform_transition` 运行 `step_with` 或 `resume_effect_with`，返回完整新 `Env` 与动作后才原子替换内核 `Env`，转换超时或崩溃不会留下半应用状态；恢复路径（`handle_effect_timeout`、`handle_effect_crash`、`recover_event_timeout`、`recover_event_crash`、`handle_custom_outcome`）在内核进程内直接调用内核转换、`fail_loading` 或 `panic_instance` 序列，不经 `perform_transition`，也没有 `transition_timeout_ms` 监护。`dispatch_actions` 把 `RunEffect`、`RunCustom`、`RunCustomBestEffort` 入队到链，把 `Reject` / `StopComponent` 记入报告。
- `cane/runtime/chains`：链划分。`component(env_state, id)` 在同一命名空间内按 deps / provides 相交关系求依赖图连通分量并排序返回；不同命名空间不连成同一条链。
- `cane/runtime/ffi`：Gleam 侧 Erlang FFI 绑定。类型有 `Process`、`Monitor`、`TaskOutcome(a)`（`TaskReturned`、`TaskCrashed`、`TaskTimedOut`）、`ReplyOutcome(a)`（`Replied`、`TimedOut`）与 `Call(message)`；函数 `spawn_monitor`、`spawn_linked_monitor`、`await`、`demonitor`、`kill`、`trap_exits`、`send`、`send_tagged`、`receive_message`、`request`、`send_call` 全部以 `@external(erlang, "cane_runtime_ffi", ...)` 绑定到同目录的 Erlang 模块。
- `cane/runtime/cane_runtime_ffi.erl`：Erlang 原语实现。`spawn_monitor/1` 与 `spawn_linked_monitor/1` 创建任务并返回进程、监视引用与 tag，任务结束发 `{task_result, Tag, Value}`；`await/4` 用选择性 receive 等待结果、`{'DOWN', Ref, process, Pid, Reason}` 或 `after Timeout`（超时 demonitor 并 kill 任务），三态对应 `TaskReturned` / `TaskCrashed` / `TaskTimedOut`；`demonitor/1`、`kill/1`、`trap_exits/0`、`send/2`、`send_tagged/3`、`receive_message/1` 提供消息原语；`request/3` 以 `{call, Self, Tag, Message}` / `{Tag, Reply}` 实现带超时的控制调用，`send_call/2` 发送不需要回复的调用。

## 数据流

1. **事件进入内核进程。** 调用方通过 `runner` 的 `submit` 发送 `SubmitEvent(event)`。内核进程在 `handle_call` 中调用 `perform_transition`，在受监视任务中运行 `step_with`，以 `transition_timeout_ms` 为界等待它返回 `#(Env, List(Action))`。成功时内核整体替换 `Env`，再由 `dispatch_actions` 分派动作；事件校验失败只产生 `Reject` 并记入 `Report`，不会部分改表。

2. **推进到 quiescent。** `step_with` 在每一轮按 `leave_phase` → `unload_phase` → `begin_phase` → `probe_phase` 顺序处理所有实例，直到 `query.is_quiescent(env)` 成立。带 pending 步的 Loading 实例算作静止：它们等待 runtime 回传副作用结果，不会阻塞其他链或事件。

3. **一步迭代的暂存。** `probe_one` 遇到 Loading 且无 pending 的实例时，比较当前 `required_providers` 与实例绑定的 committed 视图：
   - target 已变：走 L-Divert。`Abort` 中止加载；`Land` 对 `Yield` 暂存 `landing = True` 的一步，对迭代器结束或 `Instantiate` 走中断路径。
   - target 未变：取 `effect.next`。`None` 调用 `complete_loading` 转 Active 并发出 `ExposeService`；`Raise` 进入预期内失败；`Instantiate` 在新鲜生成名上插入子实例（父实例撤销栈记 `RetireInstance`）并用子实例身份继续；`Yield` 先检查 `fuel`，再经 `stage_step` 校验 delta、分配 resume `token`、写入 `PendingStep` 并返回 `RunEffect(id, token, effect)`，**此时只更新 pending 状态与 token，不应用 delta 中的服务表与依赖键变更**。

4. **执行副作用与回传结果。** `dispatch_actions` 把 `RunEffect` 变成 `EffectTask` 加入该实例所在链。链内串行：每条链同时至多一个运行中的 task；链之间并行。worker 在 `run_worker` 中 `trap_exits` 并用 `await_task`（`spawn_linked_monitor` + `await`，超时取 `effect_timeout_ms`）运行副作用，结束后向内核发送 `Cast(EffectFinished(id, token, outcome))`。内核在 `handle_cast` 中移除运行任务，若实例仍存在则：
   - 超时（`TaskTimedOut`）：以 `Error("timeout")` 调用 `resume_effect_with`，走预期内失败；外部经 `DeliverEffect` 回传的 `Error(reason)` 同样走预期内失败；
   - 崩溃（`TaskCrashed`）：若该实例仍在等待同一 token（`awaiting_token`）则走 panic 路径（`panic_instance`），否则按过期崩溃走预期内失败；
   - 正常返回：`resume_from_effect` 调用 `resume_effect_with`。内核先核对 token，重复 / 迟到的回传被拒为 `ResumeTokenMismatch` 或 `NotAwaiting`。

5. **校验 base / target 后应用。** `resume_effect_with` 成功分支在 `resume_transition` 中再次判断 pending 的 `landing` 标记与最新 target 是否仍等于 committed 视图：若已漂移则按 L-Divert 调用 `land_loading`（先应用该步 delta 再转 Unloading）或 `discard_loading`（保留该步的 `Custom` 到撤销栈后转 Unloading）；若未漂移则调用 `apply_step`。`apply_step` 重新校验 target 等于 committed（否则 `TargetDrifted`），并在 `apply_delta` 中按当前 Env 校验自身表键域与依赖键；依赖键仍通过该实例绑定的 `Providers` 解析到提供者实例，且该键必须仍存在于提供者当前服务表（base 缺失返回 `UnboundDependency`），校验通过后按键合并到提供者表。应用成功后 continuation `pending.next(value)` 产生下一次迭代器，pending 清空，继续推进到 quiescent。整个过程保证「先等副作用成功，才应用该步的 Env 变更」。

6. **撤销栈按后进先出应用。** 每应用一步，`apply_delta` 从旧表推导新的撤销记录，`apply_step` 把这些记录前插到实例的撤销栈（最新在前）。卸载时 `finish_unloading` 要求实例无依赖者，然后按栈序（最新在前）折叠应用：`Withdraw` / `Restore` 改自身服务表，`RestoreDependency` 恢复提供者表中的旧条目，`RetireInstance` 退役本步实例化的子实例，`Custom` 生成 `RunCustom` 动作。`Custom` 动作按同一栈序进入 runtime 的链队列，在链内串行执行，因此组件补偿与内核追踪的 Env 逆保持同栈 LIFO 次序。最后发出 `StopComponent`，实例回到 Inactive。

7. **预期内失败。** 迭代器 `Raise`、fuel 耗尽、副作用超时 / 返回失败、转换超时、过期崩溃，以及副作用恢复路径中的步骤与实例化校验失败都以预期内失败处理：`fail_loading` 回滚已积累的撤销栈（尽量恢复自身表、为已登记 `Custom` 生成 `RunCustom` 动作、发出 `StopComponent`），实例写 `outcome` 并回到 Inactive。事件推进时 `probe_equal_target` 的校验失败（如 `stage_step` 校验 delta、`apply_instantiate` 或迭代器错误）是例外：`step_with` 以 `RejectEvent` 模式结算，把 `Env` 整体回滚到事件前并只返回 `Reject(error)`，被插入的实例不存在也不写 `outcome`（见 `cane/kernel/step.gleam` 的 `step_with` 与 `cane_write_test.gleam` 的写越界测试）。失败不向父实例或兄弟实例传播，也不自动重试（`begin_phase` 与 `start_loading` 都跳过带 `outcome` 的实例）。回滚过程中无法恢复的条目以 `Reject(RollbackFailed(id, cause, error))` 暴露并进入 `Report.rejects`。

8. **panic 路径。** 任务崩溃且 token 仍被等待、事件转换本身崩溃（`recover_event_crash`）或非 best-effort 的 `Custom` 崩溃 / 超时（`handle_custom_outcome`）都走 panic 路径。内核 `panic_instance` 先按依赖与子实例关系求后序（先子后父，并包含依赖该子树提供者的实例，避免留下悬空提供者视图），对每个实例依次退役、停供、以 best-effort 应用撤销栈（发出 `RunCustomBestEffort`，失败只记录并暴露，不阻塞）并 `remove`。runtime 通过 `prune_removed_tasks` 丢弃被移除实例的排队任务并 `kill` 正在运行的任务；被移除实例的后续结果被忽略。panic 路径不写 `outcome`，它不依赖失败记录。

## 门禁边界

仓库内只有一份静态核对脚本：`cane/scripts/check_gate.sh`。CI 的 `cane` job 在 `cane` 目录下执行 `sh scripts/check_gate.sh`；本地用同一入口复现：

```sh
cd cane
sh scripts/check_gate.sh
```

脚本检查以下边界，任一失败打印命中位置并以非零退出：

- **禁止 import 与 FFI**：`src` 与 `test` 下的 `*.gleam` 不得出现 `import gleam/io`、`import gleam/erlang`、`import gleam/time`、`import gleam/random`，也不得出现 `os:` FFI 标记。内核与组件代码只通过标准库的纯数据模块和显式类型工作；副作用由 runtime 的 task 执行，组件不直接做 IO、时间、随机数或操作系统调用。
- **允许 `import gleam/dynamic`**：值与 metadata 的边界统一用 `Dynamic` 擦除。`Value` 就是 `Dynamic`，`ServiceEntry` 接收 `List(Dynamic)` 并返回 `Value`，`SideEffect` 返回 `Dynamic`；内核不解释值的内容，也不合并、解释或存储 metadata。组件不一定用 Gleam 编写，只要能编译到 BEAM 字节码即可参与这条边界，因此边界类型不能绑定到某个具体 Gleam 类型。
- **Erlang FFI 只在 runtime**：字面量 `erlang:` 标记与 `@external(erlang, ...)` 只允许出现在 `src/cane/runtime/` 下的 `*.gleam`；`src/cane/runtime/cane_runtime_ffi.erl` 只放 runtime 需要的进程原语。`model` 与 `kernel` 保持纯运算，不接触进程、消息与 Erlang 运行时，这样内核可单测、结果确定，副作用与等待全部收敛在 runtime。
- **禁止 `atom` 子串**：除 `build` 目录外，作者源码的 `*.gleam` 中不得出现忽略大小写的 `atom` 子串。身份、命名空间、服务键与元数据都不应依赖 BEAM atom：atom 全局驻留且不回收，绕过 `Dynamic` 边界会破坏值的不透明性，也可能因用户输入无限累积符号。内核只用显式的 `InstanceId`、`Namespace`、`ServiceKey`、`Dynamic` 表示数据。
