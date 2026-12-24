//// Cane component runtime: layered lifecycle state machine and distributed
//// binding table. Use the submodules for schema, effect, and environment APIs.

import cane/core
import cane/supervisor as sup
import gleam/otp/actor

pub fn start() -> Result(core.CoreHandle, actor.StartError) {
  core.start()
}

pub fn start_supervised() -> Result(sup.Supervised, sup.SupervisorError) {
  sup.start()
}
