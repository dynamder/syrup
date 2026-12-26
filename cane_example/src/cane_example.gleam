//// Multi-tenant checkout pipeline example for the cane runtime.

import cane_example/pipeline
import cane_example/runtime
import gleam/io

pub fn main() -> Nil {
  io.println("=== multi-tenant checkout pipeline ===")
  let rt = runtime.start()
  pipeline.run(rt)
  runtime.stop(rt)
  io.println("=== multi-tenant checkout pipeline complete ===")
  Nil
}
