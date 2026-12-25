//// Cane component runtime: layered lifecycle state machine with distributed
//// symbol-table environments and provider routing. Use the submodules for key
//// contracts, symbol tables, provider index, effects, and environment APIs.

import cane/core
import cane/supervisor as sup
import gleam/otp/actor

pub fn start() -> Result(core.CoreHandle, actor.StartError) {
  core.start()
}

pub fn start_supervised() -> Result(sup.Supervised, sup.SupervisorError) {
  sup.start()
}
