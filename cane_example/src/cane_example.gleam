//// Entry point for the multi-tenant log service bootstrap example.

import cane_example/app
import cane_example/runtime
import cane_example/workspace
import gleam/io
import gleam/list

pub fn main() -> Nil {
  io.println("=== multi-tenant log service bootstrap ===")
  case workspace.reset() {
    Ok(Nil) -> Nil
    Error(reason) -> {
      io.println("[workspace] reset-error reason=" <> reason)
      panic as { reason }
    }
  }
  let rt = runtime.start()
  app.run(rt)
  runtime.stop(rt)
  print_tree()
  io.println("=== multi-tenant log service bootstrap complete ===")
  Nil
}

fn print_tree() -> Nil {
  let entries = case workspace.tree() {
    Ok(found) -> found
    Error(reason) -> {
      io.println("[workspace] tree-error reason=" <> reason)
      panic as { reason }
    }
  }
  entries
  |> list.each(fn(entry) {
    io.println("[workspace] tree kind=" <> entry.kind <> " path=" <> entry.path)
  })
}
