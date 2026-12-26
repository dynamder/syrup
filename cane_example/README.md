# cane_example

基于 cane 组件运行时的多租户日志服务引导示例。

示例为每个租户初始化一套“分层配置 + 日志文件”服务：配置按内置默认值、系统级、用户级、项目级四层覆盖并记录每个键的来源；日志组件真实创建目录与文件，追加带递增序号的行；服务组件在运行期通过 peer 事件循环调用依赖，并演示可选依赖的迟到、消失、调用失败降级以及配置热更新。初始化失败时，已获得的文件系统资源按逆序撤销清理。

## 运行

```powershell
Set-Location cane_example
gleam build
gleam test
gleam run
gleam format --check src test
```

每次运行会先清空 `build/workspace/`，结束后打印工作区最终目录树。正常运行时退出码为 0，且连续多次运行的程序输出段逐行一致（不使用时间戳、随机数或绝对路径）。

## 模块地图

- `src/cane_example.gleam`：入口。重置工作区、受监管启动运行时、执行场景、停机，并打印工作区最终目录树。
- `src/cane_example/app.gleam`：场景编排。每个阶段对应一个命名私有函数，按顺序执行，并通过 `gleam/io` 打印稳定标签的输出行。
- `src/cane_example/runtime.gleam`：运行时辅助。受监管启停、`insert`/`insert_expecting_failure`/`replace`/`retire`、类型化 `lookup`、追踪通道打包与有界等待。
- `src/cane_example/trace.gleam`：追踪消息类型、通道/主体打包与单行渲染，以及共享的 `teardown_marker`（只注册清理追踪的 custom op）与 `fail`（发送错误追踪后失败）辅助。组件只向这里定义的通道发送消息，不直接打印。
- `src/cane_example/contracts.gleam`：key 契约与租户命名空间的唯一来源。集中构造租户命名空间与 `settings`、`log`、`metrics`、`service` 四个契约，并提供表驱动的依赖探测入口 `probe`。
- `src/cane_example/workspace.gleam`：工作区路径与文件系统适配。唯一直接调用 `simplifile` 的模块，所有错误经 `simplifile.describe_error` 转为可读文本。
- `src/cane_example/settings.gleam`：纯逻辑配置模块。四层配置解析、合并、来源追踪、快照渲染与绑定值编解码，无 IO。
- `src/cane_example/components/config.gleam`：配置组件。初始化时逐层读取并解析配置、写 `effective.conf` 快照并注册撤销，提供 `settings` 契约。
- `src/cane_example/components/logger.gleam`：日志组件。依赖 `settings`，创建日志目录与文件、注册撤销，提供 `log` 契约与 `append` 写操作。
- `src/cane_example/components/service.gleam`：业务组件。依赖 `log`、可选依赖 `metrics`，提供 `service` 契约与 `status` 操作，初始化期 `eff.Instantiate` 动态子组件，运行期在 `on_event` 中按 `contracts.probe` 调用依赖。
- `src/cane_example/components/metrics.gleam`：metrics provider。提供 `metrics` 契约与 `record` 操作，支持 `healthy` 与 `failing` 两种模式。
- `src/cane_example/components/child.gleam`：service 初始化期实例化的动态子组件。依赖 `service`，在事件循环中用 `peer.call` 调用服务的 `status` 操作。
- `test/settings_test.gleam`：`settings` 纯逻辑单元测试（解析、行号错误、覆盖合并、来源、快照、编解码）。
- `test/cane_example_test.gleam`：gleeunit 入口，供 `gleam test` 发现并运行测试模块。

## 配置覆盖层级

后层覆盖前层的同名键，最终每个键都记录来源层：

1. 内置默认值：`settings.defaults`（`log_dir`、`log_file`、`log_level`、`retention_days`、`service_name`）
2. 系统级：`build/workspace/etc/<tenant>.conf`
3. 用户级：`build/workspace/home/<tenant>.conf`
4. 项目级：`build/workspace/project/<tenant>.conf`

文件格式为 `key = value` 行，`#` 开头为注释，空行忽略。层文件缺失会跳过；存在但格式错误会使配置初始化失败，错误信息包含文件路径与行号（例如 `build/workspace/project/tenant-bad.conf:3: expected 'key = value'`）。

场景中的租户：

- `tenant-a`：四层都有配置；应用启动后通过更新项目级覆盖层触发热更新，`log_dir` 切到 `tenant-a/logs-v2`。
- `tenant-b`：只有系统级与用户级；与 `tenant-a` 同名 key 各自解析到本命名空间的值。
- `tenant-bad`：项目级配置第 3 行缺少 `=`，用于演示解析失败。
- `tenant-fail`：`log_dir` 指向已存在的普通文件 `build/workspace/logs-occupied`，用于演示 logger 初始化失败与资源回滚。

## 输出行说明

所有行以稳定标签开头，首尾为 `=== ... ===`：

- `[setup]`：工作区夹具与配置层文件写入完成。
- `[check]`：契约自检，包括类型化解码、错误类型拒绝与 `eff.decode_outcome` 拒绝 `Custom` 反馈。
- `[config]`：配置组件的追踪。`layer` 表示逐层读取结果（`keys=0` 表示缺失/空层），`snapshot written` 表示写入快照，`undo ...` 表示撤销清理，`error` 携带解析/文件系统错误（含路径与行号）。
- `[config-effective]`：入口读取到某租户的生效配置，列出 `key`、`value` 与 `source` 来源层。
- `[logger]`：日志组件的追踪。`init created-dir/created-file` 为初始化副作用，`append` 为写操作（带递增 `seq`），`undo delete-file/delete-dir/stopped` 为提交逆序的清理追踪，`error` 为初始化失败原因。
- `[service]`：服务组件的追踪。`init` 为初始化与启动日志序号，`child spawned` 为动态子组件 id，`dependency added` 为运行期每个依赖事件经 `contracts.probe` 决定的单次 `peer.call` 结果（`op` 与 `result` 随 probe 变化），`dependency removed` 只上报降级，`undo stopped` 为清理追踪，`error` 为初始化错误。
- `[child]`：动态子组件追踪；`dependency added` 展示子组件通过 `peer.call` 调用服务的 `status` 操作。
- `[metrics]`：metrics provider 的初始化与撤销追踪，模式为 `healthy` 或 `failing`。
- `[bootstrap]`：某个租户的 config/logger/service 组件 id 与引导完成摘要。
- `[isolation]`：同名 key (`settings`、`log`) 在两个租户命名空间中解析到各自的值。
- `[logfile]`：入口读取真实日志文件打印的行（`raw=` 后为文件中的原始内容，含递增序号）。
- `[optional]`：可选依赖场景摘要（迟到成功、retire 后不重载、调用失败降级继续）。
- `[hot-update]`：配置热更新摘要，包括覆盖层写入、旧目录/文件消失与新目录/文件重建校验。
- `[config-failure]`：格式错误的配置层导致初始化失败，且未留下快照。
- `[rollback]`：初始化失败回滚摘要：logger 失败、`log` key 缺失、快照与租户目录被清理、夹具文件保持完好。
- `[dynamic-child]`：服务绑定值中保存的动态子组件 id 校验。
- `[shutdown]`：停机前 retire 所有组件，并校验生成的文件/目录已清理干净。
- `[workspace] tree`：入口打印的工作区最终目录树，仅保留输入配置层文件与 `logs-occupied` 夹具文件。
- `[error]`：场景编排中出现非预期 IO/校验错误时的暴露行。

## 组件职责要点

- 组件 body 负责初始化副作用与注册撤销；不打印任何内容，只发送 `trace.Message`。
- `config` 只为快照与它新建的租户目录注册撤销；后者在快照之后注册，卸载时按 LIFO 先删快照再删目录。
- `logger` 先 `eff.Call(settings, "get", ...)` 取得 `log_dir` 与 `log_file`，再依次创建目录、文件并注册撤销；卸载时按 LIFO 先删文件再删目录。
- `logger` 的绑定值是 `#(path, next_sequence)`，`append` 用 `cs.write` 推进序号并返回新序号。
- `service` 在初始化期写启动日志并实例化子组件；Active 后 `DependencyAdded` 经 `contracts.probe` 得到一次 `peer.call` 的 `op` 与参数并上报结果，`DependencyRemoved` 只上报降级，不卸载自身。
- 服务自身提供 `status` 操作由子组件通过 `peer.call` 调用；初始化失败时经 `trace.fail` 发送错误追踪后失败，组件按提交逆序清理。
- `contracts` 集中定义租户命名空间、四个 key 契约与依赖 probe 行表，组件不再各自构造契约或比较 key 名。
- 每个组件在 body 前部用 `trace.teardown_marker` 注册清理追踪，先于创建资源与子组件，卸载时其 undo 最后执行。
