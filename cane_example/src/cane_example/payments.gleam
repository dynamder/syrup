//// Payment side effects: charge via a custom effect and refund via undo.

import cane/effect as eff
import cane/runtime/process as cane_process
import cane_example/trace
import gleam/dynamic

pub fn charge(
  tenant: String,
  order: String,
  quantity: Int,
  ledger: cane_process.ActorRef(trace.Message),
) -> eff.EffectOp {
  eff.RunCustom(fn() -> dynamic.Dynamic {
    let reference = "PAY-" <> order
    let refund = fn() -> Nil {
      cane_process.send(
        ledger,
        trace.PaymentRefunded(tenant, order, reference, quantity),
      )
    }
    eff.register_undo(refund)
    cane_process.send(
      ledger,
      trace.PaymentCharged(tenant, order, reference, quantity),
    )
    dynamic.string(reference)
  })
}
