# cane_example

多租户商店下单流水线的 cane 运行时示例包。

## 运行

```powershell
Set-Location cane_example
gleam build
gleam run
```

检查格式：

```powershell
gleam format --check src
```

## 模块地图

- `src/cane_example.gleam`：入口，打印首尾行，受监管启动/停止运行时并交给流水线执行。
- `src/cane_example/pipeline.gleam`：按顺序编排流水线各阶段（契约自检、首单、无定价订单、晚到定价 provider、库存热替换、降级定价、降级后订单、库存不足），阶段间显式传递租户会话与追踪通道，按固定顺序接收并打印追踪行。
- `src/cane_example/contracts.gleam`：租户命名空间下的类型化 key 契约、解码器、依赖探测表与契约自检。
- `src/cane_example/warehouse.gleam`：库存 provider，提供 `stock`，实现读操作 `level` 与扣减写操作 `reserve`。
- `src/cane_example/pricing.gleam`：定价 provider，提供 `price` 与 `quote`，包含返回错误的降级变体。
- `src/cane_example/payments.gleam`：扣款自定义 op 与退款补偿（`register_undo`），流水写入 main 持有的账本 subject。
- `src/cane_example/shipment.gleam`：发货子组件，提供订单级 `shipment-<order>` 与 `track`。
- `src/cane_example/checkout.gleam`：下单组件，依次扣款、占库存、取报价（可选依赖失败走兜底价）、实例化发货子组件并发布小票；事件 handler 通过契约探测与 Peer 刷新依赖值。
- `src/cane_example/tenant.gleam`：租户接线，创建契约、插入库存/定价 provider 与下单组件，返回组件 id。
- `src/cane_example/runtime.gleam`：运行时辅助，受监管启动/停止、insert/replace/retire、类型化 lookup、追踪通道打包与有界消息等待。
- `src/cane_example/trace.gleam`：追踪消息类型、组件侧通道与 main 侧主体打包类型及单行渲染。

## 输出行

- `[tenant-a] order a-1 ...` / `[tenant-b] order b-1 ...`：某个租户某笔订单的流水。
- `payment charged` / `payment refunded`：账本流水，显示付款单号与数量。
- `stock reserved qty=... remaining=...`：必填库存依赖的写操作结果。
- `price unit=... source=quote`：定价依赖成功报价；`source=fallback reason=...` 表示缺失或调用失败时使用兜底价。
- `shipment spawned child=...`：动态实例化的发货子组件 id。
- `dependency added key=... op=... result=...`：依赖句柄出现后由事件 handler 通过 Peer 调用的刷新结果。
- `dependency removed key=...`：可选依赖退出，下单组件保持存活；`still active no-reload=true` 表示未重载。
- `receipt=...`：通过类型化解码器读取到的订单小票。
- `stock provider replaced` / `price provider replaced`：provider 热替换，必填依赖者会卸载、退款并重载重跑。
- `isolation key=stock ...`：同名 key 在两个租户命名空间中解析到各自的值。
- `failed=stock-shortage ...`：库存不足导致必填调用失败，组件卸载且扣款被退款。
- `[contracts] typed-boundary ...`：契约自检，确认类型化解码与对自定义反馈的拒绝。

`stock` 与 `price` 是租户级共享 key；`shipment` 与 `receipt` 按订单区分，避免同命名空间下多个存活订单声明同一 provider key。
