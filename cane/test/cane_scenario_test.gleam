import cane/action.{
  type Action, ExposeService, Reject, RunUndo, StopComponent, UnexposeService,
}
import cane/bindings
import cane/component.{type Component, Component as ComponentCtor}
import cane/context
import cane/derivation
import cane/equiv
import cane/event.{Insert, Remove, Retire}
import cane/instance.{
  type Instance, type Lifecycle, type Parent, Active, Child, Inactive,
  Instance as InstanceCtor, Reloading, Root, Unloading,
}
import cane/instance_name.{type InstanceName}
import cane/invariant
import cane/iterator.{type Iterator, Yield}
import cane/kernel_error
import cane/service_key.{type ServiceKey}
import cane/service_value.{type ServiceValue}
import cane/state
import cane/step.{type DivertBranch, Abort, Land}
import cane/table.{type Resolution, type Table}
import cane/undo.{type Undo, Custom, Restore, Withdraw}
import cane/update
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import support/driver
import support/generator
import support/harness.{
  type Move, ByEvent, ByRule, RAdvance, RBegin, RDivert, RDivertWithoutStep,
  RFail, RInsert, RInsertAnonymous, RLeave, RRemove, RRetire, RUnload, fuel_for,
  step_checked,
}
import support/model

fn key(raw: String) -> ServiceKey {
  let assert Ok(parsed) = service_key.new(raw)
  parsed
}

fn keys(raws: List(String)) -> List(ServiceKey) {
  list.map(raws, key)
}

fn name(raw: String) -> InstanceName {
  let assert Ok(parsed) = instance_name.new(raw)
  parsed
}

fn val(raw: String) -> ServiceValue {
  service_value.new(raw)
}

fn table(entries: List(#(String, String))) -> Table {
  dict.from_list(list.map(entries, fn(entry) { #(key(entry.0), val(entry.1)) }))
}

fn resolution(entries: List(#(String, String))) -> Resolution {
  dict.from_list(
    list.map(entries, fn(entry) { #(key(entry.0), name(entry.1)) }),
  )
}

fn update_for(
  provides: List(String),
  entries: List(#(String, String)),
) -> update.Update {
  let assert Ok(parsed) = update.new(keys(provides), table(entries))
  parsed
}

fn bindings_for(provides: List(String), bound: Table) -> bindings.Bindings {
  let assert Ok(parsed) = update.new(keys(provides), bound)
  bindings.from_update(parsed)
}

fn describe_build_error(error: generator.BuildError) -> String {
  case error {
    generator.InvalidComponentName(raw) -> "InvalidComponentName(" <> raw <> ")"
    generator.InvalidDependencyKey(raw) -> "InvalidDependencyKey(" <> raw <> ")"
    generator.InvalidProvidedKey(raw) -> "InvalidProvidedKey(" <> raw <> ")"
    generator.InvalidEditKey(raw) -> "InvalidEditKey(" <> raw <> ")"
    generator.UndeclaredUpdateKey(raw) -> "UndeclaredUpdateKey(" <> raw <> ")"
  }
}

fn component_of_spec(
  spec: generator.ComponentSpec,
) -> #(InstanceName, Component) {
  case generator.component_of(spec) {
    Ok(built) -> built
    Error(error) ->
      panic as { "component_of failed: " <> describe_build_error(error) }
  }
}

fn build_component_with_script(
  component_name: String,
  deps: List(String),
  provides: List(String),
  script_value: generator.Script,
) -> #(InstanceName, Component) {
  component_of_spec(generator.ComponentSpec(
    name: component_name,
    deps: deps,
    provides: provides,
    script: script_value,
  ))
}

fn build_component(
  component_name: String,
  deps: List(String),
  provides: List(String),
  script_edits: List(generator.Edit),
) -> #(InstanceName, Component) {
  build_component_with_script(
    component_name,
    deps,
    provides,
    generator.Script(edits: script_edits, raise_at: None, reason: ""),
  )
}

fn ctx_for(
  initial: state.State,
  instances: Int,
  script_len: Int,
) -> model.ModelCtx {
  model.model_ctx_new(
    initial,
    iterator.next,
    8,
    fuel_for(instances, script_len),
    None,
  )
}

fn driver_run(
  initial: state.State,
  schedule: generator.Schedule,
  branch: DivertBranch,
  max_script_len: Int,
) -> driver.Run {
  let ctx = ctx_for(initial, 8, max_script_len)
  driver.run_new(initial, ctx, schedule, branch, max_script_len)
}

fn expect_next_move(run: driver.Run) -> Move {
  case driver.next_lifecycle_move(run) {
    Some(move) -> move
    None -> panic as "expected a lifecycle move"
  }
}

fn assert_no_reject(actions: List(Action), label: String) -> Nil {
  case
    list.any(actions, fn(action) {
      case action {
        Reject(_) -> True
        _ -> False
      }
    })
  {
    True -> panic as { label <> " was rejected" }
    False -> Nil
  }
}

fn ensure(condition: Bool, message: String) -> Nil {
  case condition {
    True -> Nil
    False -> panic as message
  }
}

fn has_expose(actions: List(Action)) -> Bool {
  list.any(actions, fn(action) {
    case action {
      ExposeService(_, _) -> True
      _ -> False
    }
  })
}

fn must_get_named(s: state.State, target: InstanceName) -> Instance {
  case state.lookup(s, target) {
    Ok(instance) -> instance
    Error(_) ->
      panic as { "missing instance " <> instance_name.to_string(target) }
  }
}

fn has_instance(s: state.State, target: InstanceName) -> Bool {
  case state.lookup(s, target) {
    Ok(_) -> True
    Error(_) -> False
  }
}

fn is_active(instance: Instance) -> Bool {
  case instance.state {
    Active(_, _) -> True
    _ -> False
  }
}

fn is_inactive(instance: Instance) -> Bool {
  case instance.state {
    Inactive -> True
    _ -> False
  }
}

fn is_reloading(instance: Instance) -> Bool {
  case instance.state {
    Reloading(_, _, _) -> True
    _ -> False
  }
}

fn is_unloading(instance: Instance) -> Bool {
  case instance.state {
    Unloading(_, _) -> True
    _ -> False
  }
}

fn table_of_named(s: state.State, target: InstanceName) -> Table {
  bindings.table(must_get_named(s, target).bindings)
}

fn expected_of_named(
  s: state.State,
  target: InstanceName,
) -> Option(Resolution) {
  case derivation.expected_resolution(s, target) {
    Ok(value) -> value
    Error(_) ->
      panic as { "unknown instance " <> instance_name.to_string(target) }
  }
}

fn active_resolution_named(s: state.State, target: InstanceName) -> Resolution {
  case must_get_named(s, target).state {
    Active(_, omega) -> omega
    _ ->
      panic as { "instance is not Active: " <> instance_name.to_string(target) }
  }
}

fn resolution_total_on(omega: Resolution, deps: List(ServiceKey)) -> Bool {
  list.all(deps, fn(dep_key) { dict.has_key(omega, dep_key) })
}

fn resolution_in_dom(s: state.State, omega: Resolution) -> Bool {
  omega
  |> dict.to_list
  |> list.all(fn(entry) { dict.has_key(s.instances, entry.1) })
}

fn installed_resolutions(s: state.State) -> List(Resolution) {
  s.instances
  |> dict.to_list
  |> list.filter_map(fn(entry) {
    case entry.1.state {
      Reloading(_, _, omega) -> Ok(omega)
      Active(_, omega) -> Ok(omega)
      Unloading(_, omega) -> Ok(omega)
      Inactive -> Error(Nil)
    }
  })
}

fn resolution_points_to(omega: Resolution, target: InstanceName) -> Bool {
  omega
  |> dict.to_list
  |> list.any(fn(entry) { entry.1 == target })
}

fn has_children(s: state.State, parent: InstanceName) -> Bool {
  s.instances
  |> dict.to_list
  |> list.any(fn(entry) {
    case entry.1.parent {
      Child(found) -> found == parent
      Root -> False
    }
  })
}

fn surviving_parent_points_to(s: state.State, parent: InstanceName) -> Bool {
  let view = equiv.state_view(s)
  list.any(view.instances, fn(entry) {
    case entry.1.parent {
      Child(found) -> found == parent
      Root -> False
    }
  })
}

fn lifecycle_view_of_named(
  s: state.State,
  target: InstanceName,
) -> equiv.LifecycleView {
  let view = equiv.state_view(s)
  case list.find(view.instances, fn(entry) { entry.0 == target }) {
    Ok(entry) -> entry.1.lifecycle
    Error(Nil) ->
      panic as { "missing view for " <> instance_name.to_string(target) }
  }
}

fn active_names(s: state.State) -> List(InstanceName) {
  equiv.state_view(s).instances
  |> list.filter_map(fn(entry) {
    case entry.1.lifecycle {
      equiv.ViewActive(_, _) -> Ok(entry.0)
      _ -> Error(Nil)
    }
  })
}

fn table_for_named(
  tables: Dict(InstanceName, Table),
  target: InstanceName,
) -> Table {
  case dict.get(tables, target) {
    Ok(found) -> found
    Error(Nil) -> dict.new()
  }
}

pub fn unload_accumulator(
  records: List(driver.UnloadRecord),
  raw: String,
) -> List(Undo) {
  unload_accumulator_named(records, name(raw))
}

fn unload_accumulator_named(
  records: List(driver.UnloadRecord),
  target: InstanceName,
) -> List(Undo) {
  case
    list.find(records, fn(record) {
      let driver.UnloadRecord(_, record_name, _) = record
      record_name == target
    })
  {
    Ok(record) -> {
      let driver.UnloadRecord(_, _, accumulator) = record
      accumulator
    }
    Error(Nil) ->
      panic as {
        "missing unload record for " <> instance_name.to_string(target)
      }
  }
}

fn make_instance(
  deps: List(String),
  provides: List(String),
  bound: Table,
  parent: Parent,
  retired: Bool,
  outcome: Option(String),
  lifecycle: Lifecycle,
) -> Instance {
  InstanceCtor(
    deps: keys(deps),
    provides: keys(provides),
    effect: iterator.done(),
    parent: parent,
    bindings: bindings_for(provides, bound),
    retired: retired,
    outcome: outcome,
    state: lifecycle,
  )
}

fn make_state(entries: List(#(String, Instance))) -> state.State {
  state.State(
    instances: dict.from_list(
      list.map(entries, fn(entry) { #(name(entry.0), entry.1) }),
    ),
    unowned: dict.new(),
    next_generated: 0,
  )
}

fn overwrite_bindings(
  s: state.State,
  target: InstanceName,
  new_bindings: bindings.Bindings,
) -> state.State {
  case dict.get(s.instances, target) {
    Error(Nil) -> panic as "missing instance to overwrite"
    Ok(instance) -> {
      let updated =
        InstanceCtor(
          deps: instance.deps,
          provides: instance.provides,
          effect: instance.effect,
          parent: instance.parent,
          bindings: new_bindings,
          retired: instance.retired,
          outcome: instance.outcome,
          state: instance.state,
        )
      state.State(
        instances: dict.insert(s.instances, target, updated),
        unowned: s.unowned,
        next_generated: s.next_generated,
      )
    }
  }
}

fn remove_attempt(s: state.State, raw: String) -> #(state.State, List(Action)) {
  let ctx = ctx_for(s, 4, 4)
  let #(next, actions, _next_ctx) =
    step_checked(s, ByRule(RRemove(name(raw))), ctx)
  #(next, actions)
}

type DivertEvidence {
  DivertEvidence(run_label: String, step: Int, move: String)
}

fn lifecycle_of(s: state.State, target: InstanceName) -> Option(Lifecycle) {
  case state.lookup(s, target) {
    Ok(instance) -> Some(instance.state)
    Error(_) -> None
  }
}

fn consumer_mid_episode(
  s: state.State,
  consumer: InstanceName,
  provider: InstanceName,
) -> Bool {
  case lifecycle_of(s, consumer), lifecycle_of(s, provider) {
    Some(Reloading(_, accumulator, _)), Some(Active(_, _)) -> {
      let applied = list.length(accumulator)
      applied >= 1 && applied < 3
    }
    _, _ -> False
  }
}

fn advance_until_consumer_mid(
  run: driver.Run,
  consumer: InstanceName,
  provider: InstanceName,
  remaining: Int,
) -> driver.Run {
  case consumer_mid_episode(driver.run_state(run), consumer, provider) {
    True -> run
    False ->
      case remaining <= 0 {
        True -> panic as "consumer never reached mid-episode Reloading state"
        False ->
          advance_until_consumer_mid(
            driver.run_lifecycle_steps(run, 1),
            consumer,
            provider,
            remaining - 1,
          )
      }
  }
}

fn move_divert_evidence(
  run_label: String,
  step: Int,
  move: Move,
) -> Option(DivertEvidence) {
  case move {
    ByRule(RDivert(target, Some(_))) ->
      Some(DivertEvidence(
        run_label: run_label,
        step: step,
        move: "RDivertWithStep(" <> instance_name.to_string(target) <> ")",
      ))
    ByRule(RDivert(target, None)) ->
      Some(DivertEvidence(
        run_label: run_label,
        step: step,
        move: "RDivertWithoutStepUpdate("
          <> instance_name.to_string(target)
          <> ")",
      ))
    ByRule(RDivertWithoutStep(target)) ->
      Some(DivertEvidence(
        run_label: run_label,
        step: step,
        move: "RDivertWithoutStep(" <> instance_name.to_string(target) <> ")",
      ))
    _ -> None
  }
}

fn advance_to_settled_observed(
  run: driver.Run,
  run_label: String,
  remaining: Int,
  evidence: List(DivertEvidence),
) -> #(driver.Run, List(DivertEvidence)) {
  case derivation.is_settled(driver.run_state(run)) {
    True -> #(run, evidence)
    False ->
      case remaining <= 0 {
        True -> panic as "failed to settle while observing divert moves"
        False ->
          case driver.next_lifecycle_move(run) {
            None -> panic as "state not settled but no lifecycle rule applies"
            Some(move) -> {
              let step =
                model.episode_tracker_step(driver.run_ctx(run).episodes) + 1
              let next_evidence = case
                move_divert_evidence(run_label, step, move)
              {
                Some(found) -> list.append(evidence, [found])
                None -> evidence
              }
              advance_to_settled_observed(
                driver.run_apply(run, move),
                run_label,
                remaining - 1,
                next_evidence,
              )
            }
          }
      }
  }
}

fn run_thm80_micro(
  schedule: generator.Schedule,
  branch: DivertBranch,
  run_label: String,
  p_name: InstanceName,
  p_comp: Component,
  c_name: InstanceName,
  c_comp: Component,
  q_name: InstanceName,
  q_comp: Component,
) -> #(driver.Run, driver.Run, List(DivertEvidence)) {
  let run0 = driver_run(state.empty(), schedule, branch, 3)
  let run1 = driver.run_apply(run0, ByRule(RInsert(p_name, p_comp)))
  let run2 = driver.run_apply(run1, ByRule(RInsert(c_name, c_comp)))
  assert !derivation.is_settled(driver.run_state(run2))
  let run3 = advance_until_consumer_mid(run2, c_name, p_name, 16)
  assert !derivation.is_settled(driver.run_state(run3))
  let run4 = driver.run_apply(run3, ByRule(RRetire(p_name)))
  let #(before_remove, evidence1) =
    advance_to_settled_observed(run4, run_label, 64, [])
  assert derivation.is_settled(driver.run_state(before_remove))
  let run5 = driver.run_apply(before_remove, ByRule(RRemove(p_name)))
  let run6 = driver.run_apply(run5, ByRule(RInsert(q_name, q_comp)))
  let #(final_run, evidence2) =
    advance_to_settled_observed(run6, run_label, 64, evidence1)
  assert derivation.is_settled(driver.run_state(final_run))
  #(before_remove, final_run, evidence2)
}

fn run_thm80_step(
  p_name: InstanceName,
  p_comp: Component,
  c_name: InstanceName,
  c_comp: Component,
  q_name: InstanceName,
  q_comp: Component,
) -> #(driver.Run, driver.Run) {
  let run0 = driver_run(state.empty(), generator.KernelOrder, Abort, 3)
  let run1 = driver.run_apply(run0, ByEvent(Insert(p_name, p_comp), Abort))
  let run2 = driver.run_apply(run1, ByEvent(Insert(c_name, c_comp), Abort))
  let run3 = driver.run_apply(run2, ByEvent(Retire(p_name), Abort))
  assert derivation.is_settled(driver.run_state(run3))
  let run4 = driver.run_apply(run3, ByEvent(Remove(p_name), Abort))
  let run5 = driver.run_apply(run4, ByEvent(Insert(q_name, q_comp), Abort))
  assert derivation.is_settled(driver.run_state(run5))
  #(run3, run5)
}

fn drive_until_failed(run: driver.Run, target: InstanceName) -> driver.Run {
  let instance = must_get_named(driver.run_state(run), target)
  case instance.outcome {
    Some(_) -> run
    None ->
      case driver.next_lifecycle_move(run) {
        None -> panic as "no lifecycle move while waiting for failure"
        Some(move) ->
          case move {
            ByRule(RFail(_, _)) -> driver.run_apply(run, move)
            ByRule(RAdvance(_, _, _, _)) ->
              drive_until_failed(driver.run_apply(run, move), target)
            _ -> panic as "unexpected move while waiting for failure"
          }
      }
  }
}

fn drive_land_or_abort(
  branch: DivertBranch,
) -> #(driver.Run, driver.Run, InstanceName, InstanceName) {
  let #(p_name, p_comp) =
    build_component("p", [], ["ns/k"], [generator.Put("ns/k", "pv")])
  let #(n_name, n_comp) =
    build_component("n", ["ns/k"], ["ns/out"], [
      generator.Put("ns/out", "v1"),
      generator.Put("ns/out", "v2"),
    ])
  let run0 = driver_run(state.empty(), generator.KernelOrder, branch, 2)
  let run1 = driver.run_apply(run0, ByRule(RInsert(p_name, p_comp)))
  let run2 = driver.settle(run1)
  let run3 = driver.run_apply(run2, ByRule(RInsert(n_name, n_comp)))
  let begin_move = expect_next_move(run3)
  case begin_move {
    ByRule(RBegin(target)) -> ensure(target == n_name, "unexpected target")
    _ -> panic as "expected RBegin for n"
  }
  let run4 = driver.run_apply(run3, begin_move)
  let advance_move = expect_next_move(run4)
  case advance_move {
    ByRule(RAdvance(target, _, _, _)) ->
      ensure(target == n_name, "unexpected target")
    _ -> panic as "expected RAdvance for n"
  }
  let run5 = driver.run_apply(run4, advance_move)
  let run6 = driver.run_apply(run5, ByRule(RRetire(p_name)))
  let leave_move = expect_next_move(run6)
  case leave_move {
    ByRule(RLeave(target)) -> ensure(target == p_name, "unexpected target")
    _ -> panic as "expected RLeave for p"
  }
  let run7 = driver.run_apply(run6, leave_move)
  let divert_move = expect_next_move(run7)
  case branch {
    Land ->
      case divert_move {
        ByRule(RDivert(target, Some(_))) ->
          ensure(target == n_name, "unexpected target")
        _ -> panic as "expected landing RDivert for n"
      }
    Abort ->
      case divert_move {
        ByRule(RDivertWithoutStep(target)) ->
          ensure(target == n_name, "unexpected target")
        _ -> panic as "expected RDivertWithoutStep for n"
      }
  }
  let run8 = driver.run_apply(run7, divert_move)
  #(run8, driver.settle(run8), p_name, n_name)
}

pub fn thm64_o_insert_establishes_1_2_test() {
  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(first_name, first) =
    build_component("first", [], ["ns/a"], [generator.Put("ns/a", "v")])
  let #(s1, actions1, _ctx1) =
    step_checked(state.empty(), ByEvent(Insert(first_name, first), Land), ctx0)
  assert actions1 == [ExposeService(key("ns/a"), first_name)]
  assert invariant.violations(s1) == []
  let first_inst = must_get_named(s1, first_name)
  assert first_inst.parent == Root
  assert first_inst.provides == keys(["ns/a"])

  let #(overlap_name, overlap) =
    build_component("overlap", [], ["ns/a"], [generator.Put("ns/a", "x")])
  let ctx_overlap = ctx_for(s1, 8, 8)
  let #(s2, actions2, _ctx2) =
    step_checked(s1, ByEvent(Insert(overlap_name, overlap), Land), ctx_overlap)
  assert actions2
    == [Reject(kernel_error.DuplicateProvider(key("ns/a"), first_name))]
  assert equiv.state_view(s2) == equiv.state_view(s1)
  assert invariant.violations(s2) == []

  let #(second_name, second) =
    build_component("second", ["ns/a"], ["ns/b"], [generator.Put("ns/b", "w")])
  let ctx_third = ctx_for(s2, 8, 8)
  let #(s3, actions3, _ctx3) =
    step_checked(s2, ByEvent(Insert(second_name, second), Land), ctx_third)
  assert actions3 == [ExposeService(key("ns/b"), second_name)]
  assert invariant.violations(s3) == []
  let second_inst = must_get_named(s3, second_name)
  assert second_inst.parent == Root
  assert second_inst.provides == keys(["ns/b"])
  let first_still = must_get_named(s3, first_name)
  assert list.all(second_inst.provides, fn(provided) {
    !list.contains(first_still.provides, provided)
  })
}

pub fn thm64_l_begin_establishes_3_test() {
  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(p_name, p_comp) =
    build_component("p", [], ["ns/k"], [generator.Put("ns/k", "pv")])
  let #(s1, actions1, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(p_name, p_comp), Land), ctx0)
  assert actions1 == [ExposeService(key("ns/k"), p_name)]
  assert invariant.violations(s1) == []

  let #(c_name, c_comp) =
    build_component("c", ["ns/k"], ["ns/out"], [generator.Put("ns/out", "cv")])
  let #(s2, actions2, ctx2) =
    step_checked(s1, ByRule(RInsert(c_name, c_comp)), ctx1)
  assert actions2 == []
  assert is_inactive(must_get_named(s2, c_name))
  assert invariant.violations(s2) == []

  let omega = case expected_of_named(s2, c_name) {
    Some(found) -> found
    None -> panic as "consumer target must be available before begin"
  }
  assert omega == dict.from_list([#(key("ns/k"), p_name)])
  assert resolution_total_on(omega, [key("ns/k")])
  assert resolution_in_dom(s2, omega)

  let #(s3, actions3, _ctx3) = step_checked(s2, ByRule(RBegin(c_name)), ctx2)
  assert actions3 == []
  case must_get_named(s3, c_name).state {
    Reloading(_, accumulator, committed) -> {
      assert accumulator == []
      assert committed == omega
    }
    _ -> panic as "L-Begin must move the consumer Inactive -> Reloading"
  }
  assert expected_of_named(s3, c_name) == Some(omega)
  assert resolution_total_on(omega, [key("ns/k")])
  assert resolution_in_dom(s3, omega)
  assert invariant.violations(s3) == []
}

pub fn thm64_l_unload_guard_preserves_3_4_test() {
  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(p_name, p_comp) =
    build_component("p", [], ["ns/k"], [generator.Put("ns/k", "pv")])
  let #(s1, _a1, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(p_name, p_comp), Land), ctx0)
  let #(c_name, c_comp) =
    build_component("c", ["ns/k"], ["ns/out"], [generator.Put("ns/out", "cv")])
  let #(s2, _a2, ctx2) =
    step_checked(s1, ByEvent(Insert(c_name, c_comp), Land), ctx1)
  assert is_active(must_get_named(s2, p_name))
  assert is_active(must_get_named(s2, c_name))

  let #(s3, a3, ctx3) = step_checked(s2, ByRule(RRetire(p_name)), ctx2)
  assert a3 == []
  let #(s4, a4, ctx4) = step_checked(s3, ByRule(RLeave(p_name)), ctx3)
  assert a4 == [UnexposeService(key("ns/k"), p_name)]
  assert is_unloading(must_get_named(s4, p_name))
  let #(s5, a5, ctx5) = step_checked(s4, ByRule(RLeave(c_name)), ctx4)
  assert a5 == [UnexposeService(key("ns/out"), c_name)]
  assert is_unloading(must_get_named(s5, c_name))
  assert is_unloading(must_get_named(s5, p_name))
  assert derivation.is_relied_on(s5, p_name)
  assert invariant.violations(s5) == []

  let #(s6, a6, ctx6) = step_checked(s5, ByRule(RUnload(p_name)), ctx5)
  assert a6 == [Reject(kernel_error.ReliedOn(p_name))]
  assert equiv.state_view(s6) == equiv.state_view(s5)
  assert invariant.violations(s6) == []
  assert is_unloading(must_get_named(s6, p_name))

  let #(s7, a7, ctx7) = step_checked(s6, ByRule(RUnload(c_name)), ctx6)
  assert a7
    == [
      RunUndo(c_name, Withdraw(key("ns/out"))),
      StopComponent(c_name),
    ]
  assert is_inactive(must_get_named(s7, c_name))
  assert table_of_named(s7, c_name) == dict.new()
  assert is_unloading(must_get_named(s7, p_name))
  assert !derivation.is_relied_on(s7, p_name)

  let #(s8, a8, _ctx8) = step_checked(s7, ByRule(RUnload(p_name)), ctx7)
  assert a8 == [RunUndo(p_name, Withdraw(key("ns/k"))), StopComponent(p_name)]
  assert is_inactive(must_get_named(s8, p_name))
  assert table_of_named(s8, p_name) == dict.new()
  assert !list.any(installed_resolutions(s8), fn(omega) {
    resolution_points_to(omega, p_name)
  })
  assert invariant.violations(s8) == []
}

pub fn thm64_o_remove_preserves_all_test() {
  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(p_name, p_comp) =
    build_component("p", [], ["ns/k"], [generator.Put("ns/k", "pv")])
  let #(q_name, q_comp) =
    build_component("q", [], ["ns/q"], [generator.Put("ns/q", "qv")])
  let #(s1, _a1, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(p_name, p_comp), Land), ctx0)
  let #(s2, _a2, ctx2) =
    step_checked(s1, ByEvent(Insert(q_name, q_comp), Land), ctx1)
  assert invariant.violations(s2) == []

  let #(s3, a3, ctx3) = step_checked(s2, ByEvent(Retire(p_name), Land), ctx2)
  assert_no_reject(a3, "retire p")
  let p3 = must_get_named(s3, p_name)
  assert p3.retired
  assert is_inactive(p3)
  assert bindings.table(p3.bindings) == dict.new()
  assert !has_children(s3, p_name)
  assert invariant.violations(s3) == []

  let #(s4, a4, _ctx4) = step_checked(s3, ByRule(RRemove(p_name)), ctx3)
  assert a4 == []
  assert !has_instance(s4, p_name)
  assert !surviving_parent_points_to(s4, p_name)
  assert !list.any(installed_resolutions(s4), fn(omega) {
    resolution_points_to(omega, p_name)
  })
  assert is_active(must_get_named(s4, q_name))
  assert table_of_named(s4, q_name) == table([#("ns/q", "qv")])
  assert invariant.violations(s4) == []
}

pub fn thm68_land_abort_episode_test() {
  let #(land_diverted, land_closed, p_name, n_name) = drive_land_or_abort(Land)
  let #(abort_diverted, abort_closed, _, _) = drive_land_or_abort(Abort)

  let land_state = driver.run_state(land_diverted)
  let land_n = must_get_named(land_state, n_name)
  assert land_n.outcome == None
  case land_n.state {
    Unloading(accumulator, omega) -> {
      assert bindings.table(land_n.bindings) == table([#("ns/out", "v2")])
      assert accumulator
        == [Restore(key("ns/out"), val("v1")), Withdraw(key("ns/out"))]
      assert omega == dict.from_list([#(key("ns/k"), p_name)])
    }
    _ -> panic as "landing divert must move n to Unloading"
  }

  let abort_state = driver.run_state(abort_diverted)
  let abort_n = must_get_named(abort_state, n_name)
  assert abort_n.outcome == None
  case abort_n.state {
    Unloading(accumulator, omega) -> {
      assert bindings.table(abort_n.bindings) == table([#("ns/out", "v1")])
      assert accumulator == [Withdraw(key("ns/out"))]
      assert omega == dict.from_list([#(key("ns/k"), p_name)])
    }
    _ -> panic as "abort divert must move n to Unloading"
  }

  assert is_inactive(must_get_named(driver.run_state(land_closed), n_name))
  assert is_inactive(must_get_named(driver.run_state(abort_closed), n_name))
  assert table_of_named(driver.run_state(land_closed), n_name) == dict.new()
  assert table_of_named(driver.run_state(abort_closed), n_name) == dict.new()

  let land_entries = model.replay_entries(driver.run_ctx(land_closed).replay)
  let abort_entries = model.replay_entries(driver.run_ctx(abort_closed).replay)
  let land_replayed = model.replay_tables(dict.new(), land_entries)
  let abort_replayed = model.replay_tables(dict.new(), abort_entries)
  assert table_for_named(land_replayed, n_name) == table([#("ns/out", "v2")])
  assert table_for_named(abort_replayed, n_name) == table([#("ns/out", "v1")])

  let land_g = unload_accumulator_named(driver.run_unloads(land_closed), n_name)
  let abort_g =
    unload_accumulator_named(driver.run_unloads(abort_closed), n_name)
  assert land_g == [Restore(key("ns/out"), val("v1")), Withdraw(key("ns/out"))]
  assert abort_g == [Withdraw(key("ns/out"))]
  assert derivation.apply_undos(table_for_named(land_replayed, n_name), land_g)
    == dict.new()
  assert derivation.apply_undos(
      table_for_named(abort_replayed, n_name),
      abort_g,
    )
    == dict.new()
}

pub fn cor69_terminal_recovery_test() {
  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(good_name, good) =
    build_component("n", [], ["ns/k"], [generator.Put("ns/k", "v")])
  let #(s1, _a1, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(good_name, good), Land), ctx0)
  assert is_active(must_get_named(s1, good_name))
  let #(s2, a2, ctx2) = step_checked(s1, ByEvent(Retire(good_name), Land), ctx1)
  assert_no_reject(a2, "retire witness component")
  let n2 = must_get_named(s2, good_name)
  assert is_inactive(n2)
  assert n2.retired
  assert n2.outcome == None
  assert bindings.table(n2.bindings) == dict.new()
  assert lifecycle_view_of_named(s2, good_name) == equiv.ViewInactive
  assert invariant.violations(s2) == []
  let #(s3, a3, _ctx3) = step_checked(s2, ByRule(RRemove(good_name)), ctx2)
  assert a3 == []
  assert !has_instance(s3, good_name)

  let bad_name = name("bad")
  let bad_update = update_for(["ns/k"], [#("ns/k", "v")])
  let bad_effect =
    iterator.from_fn(fn(_ctx) {
      Some(Yield(bad_update, Custom("noop"), iterator.done()))
    })
  let bad_component =
    ComponentCtor(deps: [], provides: keys(["ns/k"]), effect: bad_effect)
  let bad_ctx0 = ctx_for(state.empty(), 8, 8)
  let #(b1, ab1, bad_ctx1) =
    step_checked(
      state.empty(),
      ByEvent(Insert(bad_name, bad_component), Land),
      bad_ctx0,
    )
  assert_no_reject(ab1, "insert bad witness component")
  assert is_active(must_get_named(b1, bad_name))
  assert table_of_named(b1, bad_name) == table([#("ns/k", "v")])
  let #(b2, ab2, bad_ctx2) =
    step_checked(b1, ByEvent(Retire(bad_name), Land), bad_ctx1)
  assert_no_reject(ab2, "retire bad witness component")
  assert is_inactive(must_get_named(b2, bad_name))
  assert table_of_named(b2, bad_name) == table([#("ns/k", "v")])
  let #(b3, ab3, _bad_ctx3) =
    step_checked(b2, ByEvent(Remove(bad_name), Land), bad_ctx2)
  assert ab3 == [Reject(kernel_error.BindingsNotEmpty(bad_name))]
  assert equiv.state_view(b3) == equiv.state_view(b2)
  assert invariant.violations(b3) == []
}

pub fn thm70_consumer_blocks_provider_unload_test() {
  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(p_name, p_comp) =
    build_component("p", [], ["ns/k"], [generator.Put("ns/k", "pv")])
  let #(c_name, c_comp) =
    build_component("c", ["ns/k"], ["ns/out"], [generator.Put("ns/out", "cv")])
  let #(s1, _a1, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(p_name, p_comp), Land), ctx0)
  let #(s2, _a2, ctx2) =
    step_checked(s1, ByEvent(Insert(c_name, c_comp), Land), ctx1)
  assert is_active(must_get_named(s2, p_name))
  assert is_active(must_get_named(s2, c_name))

  let #(s3, a3, ctx3) = step_checked(s2, ByRule(RRetire(p_name)), ctx2)
  assert a3 == []
  assert is_active(must_get_named(s3, p_name))
  assert is_active(must_get_named(s3, c_name))
  assert active_resolution_named(s3, c_name)
    == dict.from_list([#(key("ns/k"), p_name)])

  let #(s4, a4, ctx4) = step_checked(s3, ByRule(RLeave(p_name)), ctx3)
  assert a4 == [UnexposeService(key("ns/k"), p_name)]
  assert is_unloading(must_get_named(s4, p_name))
  assert is_active(must_get_named(s4, c_name))
  assert derivation.is_relied_on(s4, p_name)

  let #(s5, a5, ctx5) = step_checked(s4, ByRule(RLeave(c_name)), ctx4)
  assert a5 == [UnexposeService(key("ns/out"), c_name)]
  assert is_unloading(must_get_named(s5, p_name))
  assert is_unloading(must_get_named(s5, c_name))
  assert derivation.is_relied_on(s5, p_name)

  let probe_run = driver_run(s5, generator.KernelOrder, Land, 1)
  case driver.next_lifecycle_move(probe_run) {
    Some(ByRule(RUnload(target))) ->
      ensure(target == c_name, "unexpected target")
    _ -> panic as "provider must remain Unloading while relied on"
  }

  let #(s6, a6, ctx6) = step_checked(s5, ByRule(RUnload(c_name)), ctx5)
  assert a6
    == [
      RunUndo(c_name, Withdraw(key("ns/out"))),
      StopComponent(c_name),
    ]
  assert is_inactive(must_get_named(s6, c_name))
  assert is_unloading(must_get_named(s6, p_name))
  assert !derivation.is_relied_on(s6, p_name)

  let #(s7, a7, _ctx7) = step_checked(s6, ByRule(RUnload(p_name)), ctx6)
  assert a7 == [RunUndo(p_name, Withdraw(key("ns/k"))), StopComponent(p_name)]
  assert is_inactive(must_get_named(s7, p_name))
  assert is_inactive(must_get_named(s7, c_name))
  assert invariant.violations(s7) == []
}

pub fn thm71_landing_withdrawn_test() {
  let #(p_name, p_comp) =
    build_component("p", [], ["ns/k"], [generator.Put("ns/k", "pv")])
  let #(n_name, n_comp) =
    build_component("n", ["ns/k"], ["ns/out"], [generator.Put("ns/out", "v1")])
  let run0 = driver_run(state.empty(), generator.KernelOrder, Land, 1)
  let run1 = driver.run_apply(run0, ByRule(RInsert(p_name, p_comp)))
  let run2 = driver.settle(run1)
  let run3 = driver.run_apply(run2, ByRule(RInsert(n_name, n_comp)))
  let begin_move = expect_next_move(run3)
  case begin_move {
    ByRule(RBegin(target)) -> ensure(target == n_name, "unexpected target")
    _ -> panic as "expected RBegin for n"
  }
  let run4 = driver.run_apply(run3, begin_move)
  let run5 = driver.run_apply(run4, ByRule(RRetire(p_name)))
  let leave_move = expect_next_move(run5)
  case leave_move {
    ByRule(RLeave(target)) -> ensure(target == p_name, "unexpected target")
    _ -> panic as "expected RLeave for p"
  }
  let run6 = driver.run_apply(run5, leave_move)
  let landing_before = table_of_named(driver.run_state(run6), n_name)
  assert landing_before == dict.new()

  let divert_move = expect_next_move(run6)
  case divert_move {
    ByRule(RDivert(target, Some(_))) ->
      ensure(target == n_name, "unexpected target")
    _ -> panic as "expected landing RDivert for n"
  }
  let landed = driver.run_apply(run6, divert_move)
  let landed_n = must_get_named(driver.run_state(landed), n_name)
  assert landed_n.outcome == None
  case landed_n.state {
    Unloading(accumulator, omega) -> {
      assert bindings.table(landed_n.bindings) == table([#("ns/out", "v1")])
      assert accumulator == [Withdraw(key("ns/out"))]
      assert omega == dict.from_list([#(key("ns/k"), p_name)])
    }
    _ -> panic as "landing divert must move n to Unloading"
  }

  let unload_move = expect_next_move(landed)
  case unload_move {
    ByRule(RUnload(target)) -> ensure(target == n_name, "unexpected target")
    _ -> panic as "expected RUnload for n after landing"
  }
  let unloaded = driver.run_apply(landed, unload_move)
  let unloaded_n = must_get_named(driver.run_state(unloaded), n_name)
  assert is_inactive(unloaded_n)
  assert bindings.table(unloaded_n.bindings) == landing_before
  let landed_table = table([#("ns/out", "v1")])
  let g_u = unload_accumulator_named(driver.run_unloads(unloaded), n_name)
  assert derivation.apply_undos(landed_table, g_u) == landing_before

  let closed = driver.settle(unloaded)
  let final_state = driver.run_state(closed)
  assert derivation.is_settled(final_state)
  let entries = model.replay_entries(driver.run_ctx(closed).replay)
  let replayed = model.replay_tables(dict.new(), entries)
  assert dict.get(replayed, n_name) == Ok(landed_table)
  assert derivation.apply_undos(landed_table, g_u) == landing_before
  assert table_of_named(final_state, n_name) == landing_before
  case model.episodes_of(driver.run_ctx(closed).episodes, n_name) {
    [episode] -> ensure(episode.end_step != None, "episode must be closed")
    _ -> panic as "expected one closed episode for n"
  }
}

pub fn thm73_cycle_stays_inactive_test() {
  // 归因 §6.5 p74（L-Begin 前提 γ⊧d 与 σ_γ 只并 Active），不是 Thm 73 的结论。
  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(a_name, a_comp) =
    build_component("a", ["ns/b"], ["ns/a"], [generator.Put("ns/a", "av")])
  let #(b_name, b_comp) =
    build_component("b", ["ns/a"], ["ns/b"], [generator.Put("ns/b", "bv")])
  let #(s_name_comp, s_comp) =
    build_component("s", ["ns/s"], ["ns/s"], [generator.Put("ns/s", "sv")])
  let #(s1, a1, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(a_name, a_comp), Land), ctx0)
  assert a1 == []
  let #(s2, a2, ctx2) =
    step_checked(s1, ByEvent(Insert(b_name, b_comp), Land), ctx1)
  assert a2 == []
  let #(s3, a3, _ctx3) =
    step_checked(s2, ByEvent(Insert(s_name_comp, s_comp), Land), ctx2)
  assert a3 == []
  assert !has_expose(a1)
  assert !has_expose(a2)
  assert !has_expose(a3)
  assert active_names(s3) == []
  list.each([a_name, b_name, s_name_comp], fn(target) {
    let instance = must_get_named(s3, target)
    assert is_inactive(instance)
    assert !derivation.deps_satisfied(s3, instance.deps)
    assert expected_of_named(s3, target) == None
  })
  assert derivation.is_settled(s3)
  assert invariant.violations(s3) == []
  let final_run = driver_run(s3, generator.KernelOrder, Land, 1)
  case driver.next_lifecycle_move(final_run) {
    None -> Nil
    Some(_) -> panic as "no lifecycle rule should apply to the cycle"
  }
}

pub fn thm80_diverge_branch_and_schedule_test() {
  let #(p_name, p_comp) =
    build_component("p", [], ["ns/k"], [generator.Put("ns/k", "v1")])
  let #(c_name, c_comp) =
    build_component("c", ["ns/k"], ["ns/out"], [
      generator.Put("ns/out", "a"),
      generator.Put("ns/out", "b"),
      generator.Put("ns/out", "c"),
    ])
  let #(q_name, q_comp) =
    build_component("q", [], ["ns/k"], [generator.Put("ns/k", "v2")])
  let #(land_before, land_final, land_diverts) =
    run_thm80_micro(
      generator.KernelOrder,
      Land,
      "run_land",
      p_name,
      p_comp,
      c_name,
      c_comp,
      q_name,
      q_comp,
    )
  let #(abort_before, abort_final, abort_diverts) =
    run_thm80_micro(
      generator.ReverseOrder,
      Abort,
      "run_abort",
      p_name,
      p_comp,
      c_name,
      c_comp,
      q_name,
      q_comp,
    )
  let #(step_before, step_final) =
    run_thm80_step(p_name, p_comp, c_name, c_comp, q_name, q_comp)

  let land_br = driver.run_state(land_before)
  let abort_br = driver.run_state(abort_before)
  let step_br = driver.run_state(step_before)
  assert derivation.is_settled(land_br)
  assert derivation.is_settled(abort_br)
  assert derivation.is_settled(step_br)
  assert equiv.states_equiv(land_br, abort_br, iterator.next, 8)
  assert equiv.states_equiv(land_br, step_br, iterator.next, 8)
  assert equiv.states_equiv(abort_br, step_br, iterator.next, 8)

  let land_state = driver.run_state(land_final)
  let abort_state = driver.run_state(abort_final)
  let step_state = driver.run_state(step_final)
  assert derivation.is_settled(land_state)
  assert derivation.is_settled(abort_state)
  assert derivation.is_settled(step_state)
  assert equiv.states_equiv(land_state, abort_state, iterator.next, 8)
  assert equiv.states_equiv(land_state, step_state, iterator.next, 8)
  assert equiv.states_equiv(abort_state, step_state, iterator.next, 8)

  let all_diverts = list.append(land_diverts, abort_diverts)
  case all_diverts {
    [] -> panic as "no L-Divert occurred in any run"
    _ -> Nil
  }
  ensure(
    list.any(land_diverts, fn(found) {
      found.run_label == "run_land"
      && found.step == 10
      && found.move == "RDivertWithStep(c)"
    }),
    "run_land must divert with a landed Update at step 10",
  )
  ensure(
    list.any(abort_diverts, fn(found) {
      found.run_label == "run_abort"
      && found.step == 10
      && found.move == "RDivertWithoutStep(c)"
    }),
    "run_abort must divert without a step at step 10",
  )

  list.each([land_state, abort_state, step_state], fn(s) {
    assert active_names(s) == [c_name, q_name]
    assert model.support_set(s) == [c_name, q_name]
    assert !has_instance(s, p_name)
    assert active_resolution_named(s, c_name)
      == dict.from_list([#(key("ns/k"), q_name)])
    assert table_of_named(s, c_name) == table([#("ns/out", "c")])
    assert table_of_named(s, q_name) == table([#("ns/k", "v2")])
  })
}

pub fn is_settled_failed_theta_test() {
  let p_inst =
    make_instance(
      [],
      ["ns/k"],
      table([#("ns/k", "v")]),
      Root,
      False,
      None,
      Active([], dict.new()),
    )
  let q_inst =
    make_instance(
      [],
      ["ns/q"],
      table([#("ns/q", "qv")]),
      Root,
      False,
      None,
      Active([], dict.new()),
    )
  let d_inst =
    make_instance(
      ["ns/k"],
      ["ns/d"],
      table([#("ns/d", "dv")]),
      Root,
      False,
      None,
      Active([], resolution([#("ns/k", "p")])),
    )
  let base = [#("p", p_inst), #("q", q_inst), #("d", d_inst)]
  let settled_with = fn(n_inst: Instance) -> Bool {
    let built = make_state(list.append(base, [#("n", n_inst)]))
    assert invariant.violations(built) == []
    derivation.is_settled(built)
  }

  let failed_inactive_ready =
    make_instance(
      ["ns/k"],
      ["ns/n"],
      dict.new(),
      Root,
      False,
      Some("err"),
      Inactive,
    )
  assert settled_with(failed_inactive_ready)
  let healthy_inactive_ready =
    make_instance(["ns/k"], ["ns/n"], dict.new(), Root, False, None, Inactive)
  assert !settled_with(healthy_inactive_ready)
  let failed_inactive_none =
    make_instance(
      ["ns/missing"],
      ["ns/n"],
      dict.new(),
      Root,
      False,
      Some("err"),
      Inactive,
    )
  assert settled_with(failed_inactive_none)
  let healthy_inactive_none =
    make_instance(
      ["ns/missing"],
      ["ns/n"],
      dict.new(),
      Root,
      False,
      None,
      Inactive,
    )
  assert settled_with(healthy_inactive_none)

  let failed_active_mismatch =
    make_instance(
      ["ns/k"],
      ["ns/n"],
      dict.new(),
      Root,
      False,
      Some("err"),
      Active([], resolution([#("ns/k", "q")])),
    )
  assert settled_with(failed_active_mismatch)
  let healthy_active_mismatch =
    make_instance(
      ["ns/k"],
      ["ns/n"],
      dict.new(),
      Root,
      False,
      None,
      Active([], resolution([#("ns/k", "q")])),
    )
  assert !settled_with(healthy_active_mismatch)
  let failed_active_match =
    make_instance(
      ["ns/k"],
      ["ns/n"],
      dict.new(),
      Root,
      False,
      Some("err"),
      Active([], resolution([#("ns/k", "p")])),
    )
  assert settled_with(failed_active_match)
  let healthy_active_match =
    make_instance(
      ["ns/k"],
      ["ns/n"],
      dict.new(),
      Root,
      False,
      None,
      Active([], resolution([#("ns/k", "p")])),
    )
  assert settled_with(healthy_active_match)

  let failed_reloading_match =
    make_instance(
      ["ns/k"],
      ["ns/n"],
      dict.new(),
      Root,
      False,
      Some("err"),
      Reloading(iterator.done(), [], resolution([#("ns/k", "p")])),
    )
  assert !settled_with(failed_reloading_match)
  let failed_reloading_mismatch =
    make_instance(
      ["ns/k"],
      ["ns/n"],
      dict.new(),
      Root,
      False,
      Some("err"),
      Reloading(iterator.done(), [], resolution([#("ns/k", "q")])),
    )
  assert !settled_with(failed_reloading_mismatch)
  let healthy_reloading =
    make_instance(
      ["ns/k"],
      ["ns/n"],
      dict.new(),
      Root,
      False,
      None,
      Reloading(iterator.done(), [], resolution([#("ns/k", "p")])),
    )
  assert !settled_with(healthy_reloading)
  let failed_unloading =
    make_instance(
      ["ns/k"],
      ["ns/n"],
      dict.new(),
      Root,
      False,
      Some("err"),
      Unloading([], resolution([#("ns/k", "p")])),
    )
  assert !settled_with(failed_unloading)
  let healthy_unloading =
    make_instance(
      ["ns/k"],
      ["ns/n"],
      dict.new(),
      Root,
      False,
      None,
      Unloading([], resolution([#("ns/k", "p")])),
    )
  assert !settled_with(healthy_unloading)
}

pub fn identity_not_value_reresolves_test() {
  let #(p1_name, p1_comp) =
    build_component("p1", [], ["ns/k"], [generator.Put("ns/k", "same")])
  let #(c_name, c_comp) = build_component("c", ["ns/k"], [], [])
  let #(p2_name, p2_comp) =
    build_component("p2", [], ["ns/k"], [generator.Put("ns/k", "same")])
  let #(p1_fail_name, p1_fail) =
    build_component_with_script(
      "p1",
      [],
      ["ns/k"],
      generator.Script(edits: [], raise_at: Some(0), reason: "boom"),
    )

  let ctx0 = ctx_for(state.empty(), 8, 10)
  let #(s1, a1, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(p1_name, p1_comp), Land), ctx0)
  assert a1 == [ExposeService(key("ns/k"), p1_name)]
  let #(s2, a2, ctx2) =
    step_checked(s1, ByEvent(Insert(c_name, c_comp), Land), ctx1)
  assert a2 == []
  assert is_active(must_get_named(s2, c_name))
  assert active_resolution_named(s2, c_name)
    == dict.from_list([#(key("ns/k"), p1_name)])
  assert invariant.violations(s2) == []

  let #(s3, a3, ctx3) = step_checked(s2, ByEvent(Retire(p1_name), Land), ctx2)
  assert_no_reject(a3, "retire p1")
  assert is_inactive(must_get_named(s3, p1_name))
  assert is_inactive(must_get_named(s3, c_name))
  assert expected_of_named(s3, c_name) == None
  assert !list.any(installed_resolutions(s3), fn(omega) {
    resolution_points_to(omega, p1_name)
  })

  let #(s4, a4, ctx4) = step_checked(s3, ByEvent(Remove(p1_name), Land), ctx3)
  assert a4 == []
  assert !has_instance(s4, p1_name)
  assert is_inactive(must_get_named(s4, c_name))
  assert expected_of_named(s4, c_name) == None

  let #(s5, a5, ctx5) =
    step_checked(s4, ByEvent(Insert(p2_name, p2_comp), Land), ctx4)
  assert_no_reject(a5, "insert p2")
  assert is_active(must_get_named(s5, p2_name))
  assert is_active(must_get_named(s5, c_name))
  assert active_resolution_named(s5, c_name)
    == dict.from_list([#(key("ns/k"), p2_name)])
  assert expected_of_named(s5, c_name)
    == Some(dict.from_list([#(key("ns/k"), p2_name)]))
  assert !list.any(installed_resolutions(s5), fn(omega) {
    resolution_points_to(omega, p1_name)
  })

  let #(s6, a6, ctx6) = step_checked(s5, ByEvent(Retire(p2_name), Land), ctx5)
  assert_no_reject(a6, "retire p2")
  let #(s7, a7, ctx7) = step_checked(s6, ByEvent(Remove(p2_name), Land), ctx6)
  assert a7 == []
  assert is_inactive(must_get_named(s7, c_name))
  assert expected_of_named(s7, c_name) == None

  let #(s8a, a8a, ctx8a) =
    step_checked(s7, ByRule(RInsert(p1_fail_name, p1_fail)), ctx7)
  assert a8a == []
  let #(s8b, a8b, ctx8b) =
    step_checked(s8a, ByRule(RBegin(p1_fail_name)), ctx8a)
  assert a8b == []
  let #(s8c, a8c, ctx8c) =
    step_checked(s8b, ByRule(RFail(p1_fail_name, "boom")), ctx8b)
  assert a8c == []
  let #(s8, a8, ctx8) = step_checked(s8c, ByRule(RUnload(p1_fail_name)), ctx8c)
  assert a8 == [StopComponent(p1_fail_name)]
  assert_no_reject(a8, "unload failing p1")
  let p1_reused = must_get_named(s8, p1_fail_name)
  assert p1_reused.outcome == Some("boom")
  assert is_inactive(p1_reused)
  assert is_inactive(must_get_named(s8, c_name))
  assert expected_of_named(s8, c_name) == None
  assert !list.any(installed_resolutions(s8), fn(omega) {
    resolution_points_to(omega, p1_fail_name)
  })

  let #(s9, _a9, ctx9) =
    step_checked(s8, ByEvent(Retire(p1_fail_name), Land), ctx8)
  let #(s10, a10, ctx10) =
    step_checked(s9, ByEvent(Remove(p1_fail_name), Land), ctx9)
  assert a10 == []
  assert !has_instance(s10, p1_fail_name)

  let #(p1_good_name, p1_good_again) =
    build_component("p1", [], ["ns/k"], [generator.Put("ns/k", "same")])
  let #(s11, a11, ctx11) =
    step_checked(s10, ByEvent(Insert(p1_good_name, p1_good_again), Land), ctx10)
  assert_no_reject(a11, "reinsert good p1")
  assert is_active(must_get_named(s11, c_name))
  assert active_resolution_named(s11, c_name)
    == dict.from_list([#(key("ns/k"), p1_good_name)])

  let episodes = model.episodes_of(ctx11.episodes, c_name)
  case episodes {
    [first, second, third] -> {
      assert first.end_step != None
      assert second.end_step != None
      assert third.end_step == None
      assert third.begin_step > 0
    }
    _ -> panic as "expected three consumer episodes"
  }
}

pub fn inplace_overwrite_not_observed_test() {
  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(p_name, p_comp) =
    build_component("p", [], ["ns/k"], [generator.Put("ns/k", "old")])
  let #(c_name, c_comp) = build_component("c", ["ns/k"], [], [])
  let #(s1, _a1, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(p_name, p_comp), Land), ctx0)
  let #(s2, a2, _ctx2) =
    step_checked(s1, ByEvent(Insert(c_name, c_comp), Land), ctx1)
  assert a2 == []
  assert is_active(must_get_named(s2, c_name))
  assert active_resolution_named(s2, c_name)
    == dict.from_list([#(key("ns/k"), p_name)])
  assert derivation.is_settled(s2)

  let over =
    overwrite_bindings(
      s2,
      p_name,
      bindings_for(["ns/k"], table([#("ns/k", "new")])),
    )
  assert equiv.state_view(over) != equiv.state_view(s2)
  assert bindings.table(must_get_named(over, p_name).bindings)
    == table([#("ns/k", "new")])
  assert derivation.visible_bindings(over) == table([#("ns/k", "new")])
  assert derivation.expected_resolution(over, c_name)
    == Ok(Some(dict.from_list([#(key("ns/k"), p_name)])))
  assert active_resolution_named(over, c_name)
    == dict.from_list([#(key("ns/k"), p_name)])
  assert bindings.table(must_get_named(over, c_name).bindings) == dict.new()
  assert is_active(must_get_named(over, p_name))
  assert derivation.is_settled(over)

  let run0 = driver_run(over, generator.KernelOrder, Land, 1)
  case driver.next_lifecycle_move(run0) {
    None -> Nil
    Some(_) ->
      panic as "consumer must not be re-resolved on provider value change"
  }
  let settled = driver.settle(run0)
  assert driver.run_table_history(settled) == []
  assert driver.run_acted_on(settled) == []
  assert equiv.state_view(driver.run_state(settled)) == equiv.state_view(over)
}

pub fn access_undeclared_update_all_or_nothing_test() {
  let bad_table = table([#("ns/k", "v"), #("ns/extra", "x")])
  case update.new(keys(["ns/k"]), bad_table) {
    Ok(_) -> panic as "update.new must reject a key outside provides"
    Error(update.UndeclaredKey(found)) ->
      ensure(found == key("ns/extra"), "unexpected undeclared key")
  }

  let #(n_name, n_comp) = build_component("n", [], ["ns/k"], [])
  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(s1, _a1, ctx1) =
    step_checked(state.empty(), ByRule(RInsert(n_name, n_comp)), ctx0)
  let #(s2, a2, ctx2) = step_checked(s1, ByRule(RBegin(n_name)), ctx1)
  assert a2 == []
  assert is_reloading(must_get_named(s2, n_name))

  let bad_update = case update.new(keys(["ns/k", "ns/extra"]), bad_table) {
    Ok(built) -> built
    Error(_) -> panic as "bad update construction should pass update.new"
  }
  let #(s3, a3, _ctx3) =
    step_checked(
      s2,
      ByRule(RAdvance(n_name, bad_update, Custom("sentinel"), iterator.done())),
      ctx2,
    )
  assert a3
    == [
      Reject(kernel_error.UndeclaredKey(
        n_name,
        update.UndeclaredKey(key: key("ns/extra")),
      )),
    ]
  assert equiv.state_view(s3) == equiv.state_view(s2)
  assert bindings.table(must_get_named(s3, n_name).bindings) == dict.new()
  case must_get_named(s3, n_name).state {
    Reloading(_, accumulator, _) ->
      ensure(accumulator == [], "rejected advance must not touch accumulator")
    _ -> panic as "rejected advance must leave n Reloading"
  }
  assert invariant.violations(s3) == []

  let bad_name = name("bad")
  let bad_script =
    generator.Script(
      edits: [generator.Put("ns/extra", "x")],
      raise_at: None,
      reason: "",
    )
  let bad_effect = case
    generator.iterator_from_script(bad_script, keys(["ns/k", "ns/extra"]))
  {
    Ok(effect) -> effect
    Error(error) ->
      panic as { "bad iterator build failed: " <> describe_build_error(error) }
  }
  let bad_component =
    ComponentCtor(deps: [], provides: keys(["ns/k"]), effect: bad_effect)
  let empty_ctx = ctx_for(state.empty(), 8, 8)
  let #(e1, ae1, _empty_ctx1) =
    step_checked(
      state.empty(),
      ByEvent(Insert(bad_name, bad_component), Land),
      empty_ctx,
    )
  assert ae1
    == [
      Reject(kernel_error.UndeclaredKey(
        bad_name,
        update.UndeclaredKey(key: key("ns/extra")),
      )),
    ]
  assert equiv.state_view(e1) == equiv.state_view(state.empty())
  assert !has_instance(e1, bad_name)
}

pub fn remove_four_premises_test() {
  let not_retired =
    make_state([
      #(
        "n",
        make_instance([], ["ns/k"], dict.new(), Root, False, None, Inactive),
      ),
    ])
  let #(nr_after, nr_actions) = remove_attempt(not_retired, "n")
  assert nr_actions == [Reject(kernel_error.NotRetired(name("n")))]
  assert equiv.state_view(nr_after) == equiv.state_view(not_retired)

  let non_inactive = [
    Active([], dict.new()),
    Reloading(iterator.done(), [], dict.new()),
    Unloading([], dict.new()),
  ]
  list.each(non_inactive, fn(lifecycle) {
    let built =
      make_state([
        #(
          "n",
          make_instance([], ["ns/k"], dict.new(), Root, True, None, lifecycle),
        ),
      ])
    let #(after, actions) = remove_attempt(built, "n")
    assert actions == [Reject(kernel_error.NotInactive(name("n")))]
    assert equiv.state_view(after) == equiv.state_view(built)
  })

  let nonempty =
    make_state([
      #(
        "n",
        make_instance(
          [],
          ["ns/k"],
          table([#("ns/k", "v")]),
          Root,
          True,
          None,
          Inactive,
        ),
      ),
    ])
  let #(ne_after, ne_actions) = remove_attempt(nonempty, "n")
  assert ne_actions == [Reject(kernel_error.BindingsNotEmpty(name("n")))]
  assert equiv.state_view(ne_after) == equiv.state_view(nonempty)

  let with_child =
    make_state([
      #(
        "n",
        make_instance([], ["ns/n"], dict.new(), Root, True, None, Inactive),
      ),
      #(
        "child",
        make_instance(
          [],
          ["ns/c"],
          dict.new(),
          Child(name("n")),
          False,
          None,
          Inactive,
        ),
      ),
    ])
  let #(wc_after, wc_actions) = remove_attempt(with_child, "n")
  assert wc_actions == [Reject(kernel_error.RemovingWithChildren(name("n")))]
  assert equiv.state_view(wc_after) == equiv.state_view(with_child)

  let ready =
    make_state([
      #(
        "n",
        make_instance([], ["ns/k"], dict.new(), Root, True, None, Inactive),
      ),
    ])
  assert invariant.violations(ready) == []
  let #(removed, rm_actions) = remove_attempt(ready, "n")
  assert rm_actions == []
  assert !has_instance(removed, name("n"))
  assert invariant.violations(removed) == []

  let ctx_reuse = ctx_for(removed, 4, 4)
  let #(reused_name, reused) = build_component("n", [], ["ns/k"], [])
  let #(after_reinsert, reinsert_actions, _ctx_reuse1) =
    step_checked(removed, ByRule(RInsert(reused_name, reused)), ctx_reuse)
  assert reinsert_actions == []
  let reinserted = must_get_named(after_reinsert, reused_name)
  assert reinserted.parent == Root
  assert !reinserted.retired
  assert is_inactive(reinserted)
  assert invariant.violations(after_reinsert) == []
}

pub fn raise_injection_test() {
  list.each([0, 1, 2], fn(raise_at) {
    let script_value =
      generator.Script(
        edits: [generator.Put("ns/out", "a"), generator.Put("ns/out", "b")],
        raise_at: Some(raise_at),
        reason: "boom",
      )
    let #(n_name, comp) =
      build_component_with_script("n", [], ["ns/out"], script_value)
    let run0 = driver_run(state.empty(), generator.KernelOrder, Land, 2)
    let run1 = driver.run_apply(run0, ByRule(RInsert(n_name, comp)))
    let begin_move = expect_next_move(run1)
    case begin_move {
      ByRule(RBegin(target)) -> ensure(target == n_name, "unexpected target")
      _ -> panic as "expected RBegin for raise component"
    }
    let run2 = driver.run_apply(run1, begin_move)
    let failed_run = drive_until_failed(run2, n_name)
    let failed_state = driver.run_state(failed_run)
    let failed_n = must_get_named(failed_state, n_name)
    assert failed_n.outcome == Some("boom")
    let expected_table: Table = case raise_at {
      0 -> dict.new()
      1 -> table([#("ns/out", "a")])
      _ -> table([#("ns/out", "b")])
    }
    let expected_undo: List(Undo) = case raise_at {
      0 -> []
      1 -> [Withdraw(key("ns/out"))]
      _ -> [Restore(key("ns/out"), val("a")), Withdraw(key("ns/out"))]
    }
    case failed_n.state {
      Unloading(accumulator, omega) -> {
        assert bindings.table(failed_n.bindings) == expected_table
        assert accumulator == expected_undo
        assert omega == dict.new()
      }
      _ -> panic as "raise must move n to Unloading"
    }
    assert invariant.violations(failed_state) == []

    let unload_move = expect_next_move(failed_run)
    case unload_move {
      ByRule(RUnload(target)) -> ensure(target == n_name, "unexpected target")
      _ -> panic as "expected RUnload after raise"
    }
    let closed = driver.run_apply(failed_run, unload_move)
    let closed_state = driver.run_state(closed)
    let closed_n = must_get_named(closed_state, n_name)
    assert is_inactive(closed_n)
    assert closed_n.outcome == Some("boom")
    assert bindings.table(closed_n.bindings) == dict.new()
    assert derivation.is_settled(closed_state)
    let g_u = unload_accumulator_named(driver.run_unloads(closed), n_name)
    assert g_u == expected_undo
    let entries = model.replay_entries(driver.run_ctx(closed).replay)
    let replayed = model.replay_tables(dict.new(), entries)
    assert table_for_named(replayed, n_name) == expected_table
    assert derivation.apply_undos(table_for_named(replayed, n_name), g_u)
      == dict.new()
    case model.episodes_of(driver.run_ctx(closed).episodes, n_name) {
      [episode] -> ensure(episode.end_step != None, "episode must be closed")
      _ -> panic as "expected one closed episode for raise component"
    }
  })
}

pub fn anonymous_names_test() {
  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(_, a1) = build_component("anon1", [], ["ns/a"], [generator.NoChange])
  let #(s1, act1, ctx1) =
    step_checked(state.empty(), ByRule(RInsertAnonymous(a1)), ctx0)
  assert act1 == []
  assert s1.next_generated == 1
  let g0 = instance_name.generated(0)
  assert has_instance(s1, g0)
  assert string.starts_with(instance_name.to_string(g0), "$")

  let #(user_name, user) =
    build_component("user", [], ["ns/u"], [generator.NoChange])
  let #(s2, act2, ctx2) =
    step_checked(s1, ByRule(RInsert(user_name, user)), ctx1)
  assert act2 == []
  assert s2.next_generated == 1
  assert has_instance(s2, user_name)

  let #(_, a2) = build_component("anon2", [], ["ns/b"], [generator.NoChange])
  let #(s3, act3, ctx3) = step_checked(s2, ByRule(RInsertAnonymous(a2)), ctx2)
  assert act3 == []
  assert s3.next_generated == 2
  let g1 = instance_name.generated(1)
  assert has_instance(s3, g1)

  let #(s4, act4, ctx4) = step_checked(s3, ByRule(RRetire(g0)), ctx3)
  assert act4 == []
  assert s4.next_generated == 2
  let #(s5, act5, ctx5) = step_checked(s4, ByRule(RRemove(g0)), ctx4)
  assert act5 == []
  assert !has_instance(s5, g0)
  assert s5.next_generated == 2

  let #(_, a3) = build_component("anon3", [], ["ns/c"], [generator.NoChange])
  let #(s6, act6, _ctx6) = step_checked(s5, ByRule(RInsertAnonymous(a3)), ctx5)
  assert act6 == []
  assert s6.next_generated == 3
  let g2 = instance_name.generated(2)
  assert has_instance(s6, g2)
  assert g2 != g0
  assert g1 != g0
  assert g2 != g1
  let generated_raw = list.map([g0, g1, g2], instance_name.to_string)
  assert generated_raw == ["$0", "$1", "$2"]
  assert list.all(generated_raw, fn(raw) { string.starts_with(raw, "$") })

  assert instance_name.new("") == Error(instance_name.InvalidName(""))
  assert instance_name.new("$") == Error(instance_name.InvalidName("$"))
  assert instance_name.new("$0") == Error(instance_name.InvalidName("$0"))
  assert instance_name.new("$99") == Error(instance_name.InvalidName("$99"))
  case instance_name.new("plain") {
    Ok(_) -> Nil
    Error(_) -> panic as "plain must be an accepted name"
  }
}

fn reading_iterator_for(read_key: ServiceKey, out_key: ServiceKey) -> Iterator {
  let provides = [out_key]
  iterator.from_fn(fn(ctx) {
    let observed = case context.dep_value(ctx, read_key) {
      Some(value) -> value
      None -> val("absent")
    }
    let assert Ok(built) =
      update.new(provides, dict.from_list([#(out_key, observed)]))
    Some(Yield(built, Custom("read"), iterator.done()))
  })
}

fn reading_consumer(
  deps: List(ServiceKey),
  out_key: ServiceKey,
  read_key: ServiceKey,
) -> Component {
  ComponentCtor(
    deps: deps,
    provides: [out_key],
    effect: reading_iterator_for(read_key, out_key),
  )
}

pub fn dep_values_reads_through_committed_view_test() {
  let dep_key = key("ns/k")
  let out_key = key("ns/out")
  let p_name = name("p")
  let c_name = name("c")
  let #(p_built, p_comp) =
    build_component("p", [], ["ns/k"], [generator.Put("ns/k", "v1")])
  assert p_built == p_name
  let c_comp = reading_consumer([dep_key], out_key, dep_key)

  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(s1, a1, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(p_name, p_comp), Land), ctx0)
  assert a1 == [ExposeService(key("ns/k"), p_name)]
  let #(s2, a2, ctx2) =
    step_checked(s1, ByEvent(Insert(c_name, c_comp), Land), ctx1)
  assert a2 == [ExposeService(out_key, c_name)]
  assert is_active(must_get_named(s2, c_name))
  assert table_of_named(s2, c_name) == table([#("ns/out", "v1")])
  let omega_c = active_resolution_named(s2, c_name)
  assert omega_c == resolution([#("ns/k", "p")])

  let #(s3, a3, ctx3) = step_checked(s2, ByRule(RRetire(p_name)), ctx2)
  assert a3 == []
  let #(s4, a4, ctx4) = step_checked(s3, ByRule(RLeave(p_name)), ctx3)
  assert_no_reject(a4, "leave provider")
  case must_get_named(s4, p_name).state {
    Unloading(_, _) -> Nil
    _ -> panic as "provider must be Unloading after L-Leave"
  }
  assert is_active(must_get_named(s4, c_name))
  assert table_of_named(s4, p_name) == table([#("ns/k", "v1")])
  assert active_resolution_named(s4, c_name) == omega_c
  assert derivation.expected_resolution(s4, c_name) == Ok(None)

  let assert Ok(ctx_after_leave) = derivation.context_for(s4, c_name, omega_c)
  assert context.dep_values(ctx_after_leave) == table([#("ns/k", "v1")])
  assert context.dep_value(ctx_after_leave, dep_key) == Some(val("v1"))
  let c_effect = must_get_named(s4, c_name).effect
  case iterator.next(c_effect, ctx_after_leave) {
    Some(Yield(update, undo, _next)) -> {
      assert update.table(update) == table([#("ns/out", "v1")])
      assert undo == Custom("read")
    }
    _ -> panic as "consumer read step missing after provider L-Leave"
  }

  let #(s5, a5, ctx5) = step_checked(s4, ByRule(RLeave(c_name)), ctx4)
  assert_no_reject(a5, "leave consumer")
  assert is_unloading(must_get_named(s5, c_name))
  let #(s6, a6, ctx6) = step_checked(s5, ByRule(RUnload(c_name)), ctx5)
  assert_no_reject(a6, "unload consumer")
  assert is_inactive(must_get_named(s6, c_name))
  let #(s7, a7, _ctx7) = step_checked(s6, ByRule(RUnload(p_name)), ctx6)
  assert_no_reject(a7, "unload provider")
  assert is_inactive(must_get_named(s7, p_name))
  assert table_of_named(s7, p_name) == dict.new()
  let assert Ok(ctx_after_unload) = derivation.context_for(s7, c_name, omega_c)
  assert context.dep_values(ctx_after_unload) == dict.new()
  assert context.dep_value(ctx_after_unload, dep_key) == None
}

pub fn dep_values_restricted_to_declared_deps_test() {
  let dep_key = key("ns/k")
  let extra_key = key("ns/extra")
  let out_key = key("ns/out")
  let p_name = name("p")
  let c_name = name("c")
  let #(_, p_comp) =
    build_component("p", [], ["ns/k", "ns/extra"], [
      generator.Put("ns/k", "v1"),
      generator.Put("ns/extra", "secret"),
    ])
  let c_comp = reading_consumer([dep_key], out_key, extra_key)
  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(s1, _, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(p_name, p_comp), Land), ctx0)
  let #(s2, _, _ctx2) =
    step_checked(s1, ByEvent(Insert(c_name, c_comp), Land), ctx1)
  assert table_of_named(s2, p_name)
    == table([#("ns/k", "v1"), #("ns/extra", "secret")])
  let omega = active_resolution_named(s2, c_name)
  let assert Ok(ctx) = derivation.context_for(s2, c_name, omega)
  assert context.dep_values(ctx) == table([#("ns/k", "v1")])
  assert context.dep_value(ctx, dep_key) == Some(val("v1"))
  assert context.dep_value(ctx, extra_key) == None
  assert context.dep_value(ctx, out_key) == None
  let projection_keys = context.dep_values(ctx) |> dict.keys
  assert projection_keys == [dep_key]
  assert table_of_named(s2, c_name) == table([#("ns/out", "absent")])
  let ghost_name = name("ghost")
  case derivation.context_for(s2, ghost_name, omega) {
    Error(state.UnknownInstance(found)) ->
      ensure(found == ghost_name, "unexpected unknown instance name")
    Ok(_) -> panic as "context_for must reject unknown instance name"
  }
}

pub fn dep_values_absent_is_not_error_test() {
  let dep_key = key("ns/k")
  let c_name = name("c")
  let omega = resolution([#("ns/k", "p")])
  let provider_missing_key =
    make_instance(
      [],
      ["ns/k"],
      dict.new(),
      Root,
      False,
      None,
      Active([], dict.new()),
    )
  let consumer =
    make_instance(
      ["ns/k"],
      ["ns/out"],
      dict.new(),
      Root,
      False,
      None,
      Active([], omega),
    )
  let s = make_state([#("p", provider_missing_key), #("c", consumer)])
  assert invariant.violations(s) == []
  let before = equiv.state_view(s)

  let assert Ok(ctx) = derivation.context_for(s, c_name, omega)
  assert context.dep_values(ctx) == dict.new()
  assert context.dep_value(ctx, dep_key) == None

  let assert Ok(ctx_missing_omega) =
    derivation.context_for(s, c_name, dict.new())
  assert context.dep_values(ctx_missing_omega) == dict.new()
  assert context.dep_value(ctx_missing_omega, dep_key) == None

  let ghost_omega = resolution([#("ns/k", "ghost")])
  let assert Ok(ctx_missing_provider) =
    derivation.context_for(s, c_name, ghost_omega)
  assert context.dep_values(ctx_missing_provider) == dict.new()
  assert context.dep_value(ctx_missing_provider, dep_key) == None

  assert equiv.state_view(s) == before
}

pub fn dep_values_tracks_inplace_overwrite_test() {
  let dep_key = key("ns/k")
  let out_key = key("ns/out")
  let p_name = name("p")
  let c_name = name("c")
  let #(_, p_comp) =
    build_component("p", [], ["ns/k"], [generator.Put("ns/k", "old")])
  let c_comp = reading_consumer([dep_key], out_key, dep_key)
  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(s1, _, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(p_name, p_comp), Land), ctx0)
  let #(s2, _, _ctx2) =
    step_checked(s1, ByEvent(Insert(c_name, c_comp), Land), ctx1)
  let omega = active_resolution_named(s2, c_name)
  let assert Ok(ctx_before) = derivation.context_for(s2, c_name, omega)
  assert context.dep_value(ctx_before, dep_key) == Some(val("old"))

  let over =
    overwrite_bindings(
      s2,
      p_name,
      bindings_for(["ns/k"], table([#("ns/k", "new")])),
    )
  assert active_resolution_named(over, c_name) == omega
  assert equiv.state_view(over) != equiv.state_view(s2)
  let assert Ok(ctx_after) = derivation.context_for(over, c_name, omega)
  assert context.dep_value(ctx_after, dep_key) == Some(val("new"))
  let effect = must_get_named(over, c_name).effect
  case iterator.next(effect, ctx_after) {
    Some(Yield(update, _, _next)) ->
      ensure(
        update.table(update) == table([#("ns/out", "new")]),
        "expected read step table after in-place overwrite",
      )
    _ -> panic as "expected read step after in-place overwrite"
  }
}

pub fn dep_values_no_write_to_provider_test() {
  let dep_key = key("ns/k")
  let out_key = key("ns/out")
  let p_name = name("p")
  let c_name = name("c")
  let c_comp = reading_consumer([dep_key], out_key, dep_key)
  let #(_, p_comp) =
    build_component("p", [], ["ns/k"], [generator.Put("ns/k", "v1")])

  let hacked = table([#("ns/out", "x"), #("ns/k", "hacked")])
  case update.new([out_key], hacked) {
    Ok(_) -> panic as "update.new must reject a dependency key outside provides"
    Error(update.UndeclaredKey(found)) ->
      ensure(found == dep_key, "unexpected undeclared key")
  }

  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(s1, _, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(p_name, p_comp), Land), ctx0)
  let #(s2, _, ctx2) = step_checked(s1, ByRule(RInsert(c_name, c_comp)), ctx1)
  assert is_inactive(must_get_named(s2, c_name))
  let #(s3, a3, ctx3) = step_checked(s2, ByRule(RBegin(c_name)), ctx2)
  assert a3 == []
  case must_get_named(s3, c_name).state {
    Reloading(_, accumulator, omega) -> {
      assert accumulator == []
      assert omega == resolution([#("ns/k", "p")])
    }
    _ -> panic as "consumer must be Reloading after L-Begin"
  }

  let assert Ok(bad_update) = update.new([out_key, dep_key], hacked)
  let before = equiv.state_view(s3)
  let #(s4, a4, _ctx4) =
    step_checked(
      s3,
      ByRule(RAdvance(c_name, bad_update, Custom("attempt"), iterator.done())),
      ctx3,
    )
  assert a4
    == [
      Reject(kernel_error.UndeclaredKey(
        c_name,
        update.UndeclaredKey(key: dep_key),
      )),
    ]
  assert equiv.state_view(s4) == before
  assert table_of_named(s4, c_name) == dict.new()
  assert table_of_named(s4, p_name) == table([#("ns/k", "v1")])
  assert derivation.is_settled(s1)
}

pub fn dep_values_equiv_probe_agreement_test() {
  let dep_key = key("ns/k")
  let out_key = key("ns/out")
  let p_name = name("p")
  let c_name = name("c")
  let d_name = name("d")
  let #(_, p_comp) =
    build_component("p", [], ["ns/k"], [generator.Put("ns/k", "v1")])
  let c_comp = reading_consumer([dep_key], out_key, dep_key)
  let #(_, d_comp) = build_component("d", [], ["ns/d"], [])

  let ctx0 = ctx_for(state.empty(), 8, 8)
  let #(s1, _, ctx1) =
    step_checked(state.empty(), ByEvent(Insert(p_name, p_comp), Land), ctx0)
  let #(s2, _, ctx2) = step_checked(s1, ByRule(RInsert(c_name, c_comp)), ctx1)
  let #(s3, _, ctx3) = step_checked(s2, ByRule(RBegin(c_name)), ctx2)
  let omega = resolution([#("ns/k", "p")])
  case must_get_named(s3, c_name).state {
    Reloading(_, _, committed) ->
      ensure(committed == omega, "unexpected committed resolution")
    _ -> panic as "consumer must be Reloading with committed resolution"
  }

  let assert Ok(ctx) = derivation.context_for(s3, c_name, omega)
  let effect = must_get_named(s3, c_name).effect
  let expected = case iterator.next(effect, ctx) {
    Some(Yield(update, undo, _next)) -> #(update.table(update), undo)
    _ -> panic as "context_for probe must yield a read step"
  }
  let #(expected_table, expected_undo) = expected
  assert expected_table == table([#("ns/out", "v1")])
  assert expected_undo == Custom("read")

  let #(s4, a4, _ctx4) =
    step_checked(s3, ByEvent(Insert(d_name, d_comp), Land), ctx3)
  assert_no_reject(a4, "insert unrelated component")
  let c_after = must_get_named(s4, c_name)
  assert is_active(c_after)
  assert table_of_named(s4, c_name) == expected_table
  case c_after.state {
    Active(accumulator, _) ->
      ensure(accumulator == [expected_undo], "unexpected consumer accumulator")
    _ -> panic as "consumer must be Active after kernel probe"
  }
  assert is_active(must_get_named(s4, d_name))
  let observed = model.state_obs(s4, iterator.next, 1)
  assert observed.view == equiv.state_view(s4)
}
