import cane/action.{type Action, Reject}
import cane/bindings
import cane/component.{type Component, Component as ComponentCtor}
import cane/context
import cane/derivation
import cane/equiv
import cane/event.{Insert, InsertAnonymous, Remove, Retire}
import cane/instance.{
  type Instance, type Lifecycle, Active, Child, Inactive,
  Instance as InstanceCtor, Reloading, Root, Unloading,
}
import cane/instance_name.{type InstanceName}
import cane/invariant
import cane/iterator.{type Iterator, type Step, Yield}
import cane/kernel_error
import cane/service_key.{type ServiceKey}
import cane/service_value.{type ServiceValue}
import cane/state
import cane/step.{type DivertBranch, Abort, Land}
import cane/table.{type Resolution, type Table}
import cane/undo.{type Undo, Custom, Withdraw}
import cane/update
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck
import support/driver
import support/generator
import support/harness.{
  type Move, ByEvent, ByRule, RAdvance, RBegin, RDivert, RDivertWithoutStep,
  RFail, RFinish, RInsert, RInsertAnonymous, RLeave, RRemove, RRetire, fuel_for,
  step_checked,
}
import support/model

const prop64 = "prop_thm64_well_formed_every_step"

const prop68 = "prop_thm68_recovery_exact"

const prop68_raise = "prop_thm68_raise_at_k"

const prop69 = "prop_cor69_close"

const prop70 = "prop_thm70_ordering"

const prop71 = "prop_thm71_resolution_coherence"

const prop73 = "prop_thm73_progress_termination"

const prop80 = "prop_thm80_confluence"

const prop_anon = "prop_anonymous_names"

const prop_access = "prop_access_and_legality"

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

fn max_int(a: Int, b: Int) -> Int {
  case a >= b {
    True -> a
    False -> b
  }
}

fn for_seeds(
  _property_name: String,
  gen: qcheck.Generator(a),
  body: fn(Int, a) -> Nil,
) -> Nil {
  list.each([1, 42, 20_261_223], fn(seed) {
    let config =
      qcheck.default_config()
      |> qcheck.with_seed(qcheck.seed(seed))
      |> qcheck.with_test_count(300)
    qcheck.run(config, gen, fn(value) { body(seed, value) })
  })
}

fn each_index(from: Int, to: Int, f: fn(Int) -> Nil) -> Nil {
  case from > to {
    True -> Nil
    False -> {
      f(from)
      each_index(from + 1, to, f)
    }
  }
}

fn fail(
  property_name: String,
  seed: Int,
  scenario_text: String,
  trace: List(String),
  detail: String,
) -> a {
  panic as {
    property_name
    <> " seed="
    <> int.to_string(seed)
    <> " | detail="
    <> detail
    <> " | scenario="
    <> scenario_text
    <> " | trace=["
    <> string.join(trace, " -> ")
    <> "]"
  }
}

fn ensure(
  condition: Bool,
  property_name: String,
  seed: Int,
  scenario_text: String,
  trace: List(String),
  detail: String,
) -> Nil {
  case condition {
    True -> Nil
    False -> fail(property_name, seed, scenario_text, trace, detail)
  }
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

fn describe_edit(edit: generator.Edit) -> String {
  case edit {
    generator.Put(k, v) -> "Put(" <> k <> "," <> v <> ")"
    generator.Drop(k) -> "Drop(" <> k <> ")"
    generator.NoChange -> "NoChange"
  }
}

fn describe_edits(edits: List(generator.Edit)) -> String {
  "[" <> string.join(list.map(edits, describe_edit), ",") <> "]"
}

fn describe_script(script: generator.Script) -> String {
  let generator.Script(edits, raise_at, reason) = script
  let raise_text = case raise_at {
    Some(index) -> "Some(" <> int.to_string(index) <> ")"
    None -> "None"
  }
  "Script(edits="
  <> describe_edits(edits)
  <> ",raise_at="
  <> raise_text
  <> ",reason="
  <> reason
  <> ")"
}

fn describe_component(spec: generator.ComponentSpec) -> String {
  let generator.ComponentSpec(comp_name, deps, provides, script) = spec
  "ComponentSpec(name="
  <> comp_name
  <> ",deps=["
  <> string.join(deps, ",")
  <> "],provides=["
  <> string.join(provides, ",")
  <> "],script="
  <> describe_script(script)
  <> ")"
}

fn describe_ref(ref: generator.Ref) -> String {
  case ref {
    generator.Named(raw) -> "Named(" <> raw <> ")"
    generator.Anon(slot) -> "Anon(" <> int.to_string(slot) <> ")"
  }
}

fn describe_orchestration(step: generator.Orchestration) -> String {
  case step {
    generator.InsertSpec(spec) -> "InsertSpec(" <> spec <> ")"
    generator.InsertAnon(spec) -> "InsertAnon(" <> spec <> ")"
    generator.RetireSpec(ref) -> "RetireSpec(" <> describe_ref(ref) <> ")"
    generator.RemoveSpec(ref) -> "RemoveSpec(" <> describe_ref(ref) <> ")"
  }
}

fn describe_scenario(scenario: generator.Scenario) -> String {
  let generator.Scenario(components, orchestration, max_len) = scenario
  "Scenario(components=["
  <> string.join(list.map(components, describe_component), ";")
  <> "],orchestration=["
  <> string.join(list.map(orchestration, describe_orchestration), ",")
  <> "],max_script_len="
  <> int.to_string(max_len)
  <> ")"
}

fn describe_illegal_case(illegal: generator.IllegalCase) -> String {
  case illegal {
    generator.IllegalUndeclaredUpdate(value) ->
      "IllegalUndeclaredUpdate(" <> value <> ")"
    generator.IllegalDuplicateName -> "IllegalDuplicateName"
    generator.IllegalProviderConflictCase(retired) ->
      "IllegalProviderConflictCase(retired=" <> bool_string(retired) <> ")"
    generator.IllegalRemoveNotRetired -> "IllegalRemoveNotRetired"
    generator.IllegalRemoveNotInactive -> "IllegalRemoveNotInactive"
    generator.IllegalRemoveNonEmptyBindings -> "IllegalRemoveNonEmptyBindings"
    generator.IllegalRemoveWithChild -> "IllegalRemoveWithChild"
    generator.IllegalRetireAgain -> "IllegalRetireAgain"
    generator.IllegalUnknownRetireCase -> "IllegalUnknownRetireCase"
    generator.IllegalUnknownRemoveCase -> "IllegalUnknownRemoveCase"
    generator.IllegalNonReloadingAdvance -> "IllegalNonReloadingAdvance"
    generator.IllegalNonReloadingFinish -> "IllegalNonReloadingFinish"
    generator.IllegalNonReloadingDivert -> "IllegalNonReloadingDivert"
    generator.IllegalNonReloadingDivertWithoutStep ->
      "IllegalNonReloadingDivertWithoutStep"
    generator.IllegalInvalidKey(index) ->
      "IllegalInvalidKey(" <> int.to_string(index) <> ")"
    generator.IllegalInvalidName(index) ->
      "IllegalInvalidName(" <> int.to_string(index) <> ")"
  }
}

fn bool_string(value: Bool) -> String {
  case value {
    True -> "True"
    False -> "False"
  }
}

fn describe_kernel_error(error: kernel_error.KernelError) -> String {
  case error {
    kernel_error.DuplicateName(target) ->
      "DuplicateName(" <> instance_name.to_string(target) <> ")"
    kernel_error.DuplicateKeyInComponent(k) ->
      "DuplicateKeyInComponent(" <> service_key.to_string(k) <> ")"
    kernel_error.DuplicateProvider(k, provider) ->
      "DuplicateProvider("
      <> service_key.to_string(k)
      <> ","
      <> instance_name.to_string(provider)
      <> ")"
    kernel_error.UnknownInstance(state.UnknownInstance(target)) ->
      "UnknownInstance(" <> instance_name.to_string(target) <> ")"
    kernel_error.NotRetired(target) ->
      "NotRetired(" <> instance_name.to_string(target) <> ")"
    kernel_error.NotInactive(target) ->
      "NotInactive(" <> instance_name.to_string(target) <> ")"
    kernel_error.BindingsNotEmpty(target) ->
      "BindingsNotEmpty(" <> instance_name.to_string(target) <> ")"
    kernel_error.RemovingWithChildren(target) ->
      "RemovingWithChildren(" <> instance_name.to_string(target) <> ")"
    kernel_error.NotReloading(target) ->
      "NotReloading(" <> instance_name.to_string(target) <> ")"
    kernel_error.UndeclaredKey(target, update.UndeclaredKey(k)) ->
      "UndeclaredKey("
      <> instance_name.to_string(target)
      <> ","
      <> service_key.to_string(k)
      <> ")"
    kernel_error.UndeclaredUndoKey(target, k) ->
      "UndeclaredUndoKey("
      <> instance_name.to_string(target)
      <> ","
      <> service_key.to_string(k)
      <> ")"
    kernel_error.StepLimitExceeded -> "StepLimitExceeded"
    kernel_error.NotActive(target) ->
      "NotActive(" <> instance_name.to_string(target) <> ")"
    kernel_error.NotUnloading(target) ->
      "NotUnloading(" <> instance_name.to_string(target) <> ")"
    kernel_error.TargetUnavailable(target) ->
      "TargetUnavailable(" <> instance_name.to_string(target) <> ")"
    kernel_error.TargetDrifted(target) ->
      "TargetDrifted(" <> instance_name.to_string(target) <> ")"
    kernel_error.TargetUnchanged(target) ->
      "TargetUnchanged(" <> instance_name.to_string(target) <> ")"
    kernel_error.Failed(target) ->
      "Failed(" <> instance_name.to_string(target) <> ")"
    kernel_error.ReliedOn(target) ->
      "ReliedOn(" <> instance_name.to_string(target) <> ")"
  }
}

fn describe_actions(actions: List(Action)) -> String {
  case actions {
    [] -> "[]"
    [Reject(error), ..rest] ->
      "[" <> describe_kernel_error(error) <> describe_more_actions(rest) <> "]"
    [_, ..rest] -> "[...," <> describe_more_actions(rest) <> "]"
  }
}

fn describe_more_actions(actions: List(Action)) -> String {
  case actions {
    [] -> ""
    [Reject(error), ..rest] ->
      ",Reject("
      <> describe_kernel_error(error)
      <> ")"
      <> describe_more_actions(rest)
    [_, ..rest] -> ",nonreject" <> describe_more_actions(rest)
  }
}

fn component_of_spec(
  spec: generator.ComponentSpec,
  property_name: String,
  seed: Int,
  scenario_text: String,
  trace: List(String),
) -> #(InstanceName, Component) {
  case generator.component_of(spec) {
    Ok(built) -> built
    Error(error) ->
      fail(
        property_name,
        seed,
        scenario_text,
        trace,
        "component_of failed: " <> describe_build_error(error),
      )
  }
}

type PoolEntry {
  PoolEntry(raw: String, name: InstanceName, component: Component)
}

fn build_pool(
  scenario: generator.Scenario,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> List(PoolEntry) {
  let generator.Scenario(components, _, _) = scenario
  list.map(components, fn(spec) {
    let #(instance_name_value, component) =
      component_of_spec(spec, property_name, seed, scenario_text, [])
    let generator.ComponentSpec(raw, _, _, _) = spec
    PoolEntry(raw: raw, name: instance_name_value, component: component)
  })
}

fn pool_entry(
  pool: List(PoolEntry),
  spec: String,
  property_name: String,
  seed: Int,
  scenario_text: String,
  trace: List(String),
) -> PoolEntry {
  case list.find(pool, fn(entry) { entry.raw == spec }) {
    Ok(entry) -> entry
    Error(Nil) ->
      fail(
        property_name,
        seed,
        scenario_text,
        trace,
        "missing pool component " <> spec,
      )
  }
}

fn instance_bound(scenario: generator.Scenario) -> Int {
  let generator.Scenario(_, orchestration, _) = scenario
  let inserts =
    list.fold(orchestration, 0, fn(acc, step) {
      case step {
        generator.InsertSpec(_) | generator.InsertAnon(_) -> acc + 1
        _ -> acc
      }
    })
  max_int(3, max_int(1, inserts))
}

fn ctx_for(
  initial: state.State,
  bound: Int,
  max_script_len: Int,
  seed: Int,
) -> model.ModelCtx {
  model.model_ctx_new(
    initial,
    iterator.next,
    8,
    fuel_for(bound, max_script_len),
    Some(seed),
  )
}

fn driver_run(
  initial: state.State,
  bound: Int,
  max_script_len: Int,
  schedule: generator.Schedule,
  branch: DivertBranch,
  seed: Int,
) -> driver.Run {
  let ctx = ctx_for(initial, bound, max_script_len, seed)
  driver.run_new(initial, ctx, schedule, branch, max_script_len)
}

fn must_get(
  s: state.State,
  target: InstanceName,
  property_name: String,
  seed: Int,
  scenario_text: String,
  trace: List(String),
) -> Instance {
  case state.lookup(s, target) {
    Ok(instance) -> instance
    Error(_) ->
      fail(
        property_name,
        seed,
        scenario_text,
        trace,
        "missing instance " <> instance_name.to_string(target),
      )
  }
}

fn has_instance(s: state.State, target: InstanceName) -> Bool {
  case state.lookup(s, target) {
    Ok(_) -> True
    Error(_) -> False
  }
}

fn instance_names(s: state.State) -> List(InstanceName) {
  equiv.state_view(s).instances |> list.map(fn(entry) { entry.0 })
}

fn sorted_instance_names(s: state.State) -> List(InstanceName) {
  s.instances
  |> dict.keys
  |> list.sort(fn(a, b) {
    string.compare(instance_name.to_string(a), instance_name.to_string(b))
  })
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

fn table_in(tables: Dict(InstanceName, Table), target: InstanceName) -> Table {
  case dict.get(tables, target) {
    Ok(found) -> found
    Error(Nil) -> dict.new()
  }
}

fn no_reject(
  actions: List(Action),
  property_name: String,
  seed: Int,
  scenario_text: String,
  trace: List(String),
  label: String,
) -> Nil {
  case first_reject(actions) {
    None -> Nil
    Some(error) ->
      fail(
        property_name,
        seed,
        scenario_text,
        trace,
        label <> " rejected: " <> describe_kernel_error(error),
      )
  }
}

fn first_reject(actions: List(Action)) -> Option(kernel_error.KernelError) {
  case actions {
    [] -> None
    [Reject(error), ..] -> Some(error)
    [_, ..rest] -> first_reject(rest)
  }
}

fn is_single_reject(actions: List(Action)) -> Bool {
  case actions {
    [Reject(_)] -> True
    _ -> False
  }
}

type RefState {
  RefState(anon_names: List(InstanceName))
}

fn resolve_ref(
  refs: RefState,
  ref: generator.Ref,
  property_name: String,
  seed: Int,
  scenario_text: String,
  trace: List(String),
) -> InstanceName {
  case ref {
    generator.Named(raw) -> name(raw)
    generator.Anon(slot) -> {
      case list_at(refs.anon_names, slot) {
        Ok(target) -> target
        Error(Nil) ->
          fail(
            property_name,
            seed,
            scenario_text,
            trace,
            "unresolved Anon(" <> int.to_string(slot) <> ")",
          )
      }
    }
  }
}

fn list_at(items: List(a), index: Int) -> Result(a, Nil) {
  case items, index {
    [], _ -> Error(Nil)
    [first, ..], 0 -> Ok(first)
    [_, ..rest], n -> list_at(rest, n - 1)
  }
}

fn append_anon(refs: RefState, target: InstanceName) -> RefState {
  let RefState(names) = refs
  RefState(anon_names: list.append(names, [target]))
}

fn apply_orch_rule(
  run: driver.Run,
  pool: List(PoolEntry),
  refs: RefState,
  step: generator.Orchestration,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> #(driver.Run, RefState) {
  let before = driver.run_state(run)
  let trace = driver.run_ctx(run).trace
  case step {
    generator.InsertSpec(spec) -> {
      let entry =
        pool_entry(pool, spec, property_name, seed, scenario_text, trace)
      let next =
        driver.run_apply(run, ByRule(RInsert(entry.name, entry.component)))
      let after = driver.run_state(next)
      ensure(
        has_instance(after, entry.name),
        property_name,
        seed,
        scenario_text,
        trace,
        "InsertSpec observable effect missing",
      )
      ensure(
        after.next_generated == before.next_generated,
        property_name,
        seed,
        scenario_text,
        trace,
        "InsertSpec changed next_generated",
      )
      #(next, refs)
    }
    generator.InsertAnon(spec) -> {
      let entry =
        pool_entry(pool, spec, property_name, seed, scenario_text, trace)
      let expected = instance_name.generated(before.next_generated)
      let next =
        driver.run_apply(run, ByRule(RInsertAnonymous(entry.component)))
      let after = driver.run_state(next)
      ensure(
        has_instance(after, expected),
        property_name,
        seed,
        scenario_text,
        trace,
        "InsertAnon generated name missing",
      )
      ensure(
        after.next_generated == before.next_generated + 1,
        property_name,
        seed,
        scenario_text,
        trace,
        "InsertAnon did not bump next_generated by one",
      )
      #(next, append_anon(refs, expected))
    }
    generator.RetireSpec(ref) -> {
      let target =
        resolve_ref(refs, ref, property_name, seed, scenario_text, trace)
      let next = driver.run_apply(run, ByRule(RRetire(target)))
      let instance =
        must_get(
          driver.run_state(next),
          target,
          property_name,
          seed,
          scenario_text,
          trace,
        )
      ensure(
        instance.retired,
        property_name,
        seed,
        scenario_text,
        trace,
        "RetireSpec observable effect missing",
      )
      #(next, refs)
    }
    generator.RemoveSpec(ref) -> {
      let target =
        resolve_ref(refs, ref, property_name, seed, scenario_text, trace)
      let next = driver.run_apply(run, ByRule(RRemove(target)))
      ensure(
        !has_instance(driver.run_state(next), target),
        property_name,
        seed,
        scenario_text,
        trace,
        "RemoveSpec observable effect missing",
      )
      #(next, refs)
    }
  }
}

fn apply_orch_event(
  run: driver.Run,
  pool: List(PoolEntry),
  refs: RefState,
  step: generator.Orchestration,
  branch: DivertBranch,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> #(driver.Run, RefState) {
  let before = driver.run_state(run)
  let trace = driver.run_ctx(run).trace
  case step {
    generator.InsertSpec(spec) -> {
      let entry =
        pool_entry(pool, spec, property_name, seed, scenario_text, trace)
      let next =
        driver.run_apply(
          run,
          ByEvent(Insert(entry.name, entry.component), branch),
        )
      let after = driver.run_state(next)
      ensure(
        has_instance(after, entry.name),
        property_name,
        seed,
        scenario_text,
        trace,
        "InsertSpec event effect missing",
      )
      #(next, refs)
    }
    generator.InsertAnon(spec) -> {
      let entry =
        pool_entry(pool, spec, property_name, seed, scenario_text, trace)
      let expected = instance_name.generated(before.next_generated)
      let next =
        driver.run_apply(run, ByEvent(InsertAnonymous(entry.component), branch))
      let after = driver.run_state(next)
      ensure(
        has_instance(after, expected),
        property_name,
        seed,
        scenario_text,
        trace,
        "InsertAnon event generated name missing",
      )
      ensure(
        after.next_generated == before.next_generated + 1,
        property_name,
        seed,
        scenario_text,
        trace,
        "InsertAnon event did not bump next_generated by one",
      )
      #(next, append_anon(refs, expected))
    }
    generator.RetireSpec(ref) -> {
      let target =
        resolve_ref(refs, ref, property_name, seed, scenario_text, trace)
      let next = driver.run_apply(run, ByEvent(Retire(target), branch))
      let instance =
        must_get(
          driver.run_state(next),
          target,
          property_name,
          seed,
          scenario_text,
          trace,
        )
      ensure(
        instance.retired,
        property_name,
        seed,
        scenario_text,
        trace,
        "RetireSpec event effect missing",
      )
      #(next, refs)
    }
    generator.RemoveSpec(ref) -> {
      let target =
        resolve_ref(refs, ref, property_name, seed, scenario_text, trace)
      let next = driver.run_apply(run, ByEvent(Remove(target), branch))
      ensure(
        !has_instance(driver.run_state(next), target),
        property_name,
        seed,
        scenario_text,
        trace,
        "RemoveSpec event effect missing",
      )
      #(next, refs)
    }
  }
}

fn tables_at(
  run: driver.Run,
  step: Int,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> Dict(InstanceName, Table) {
  case list.find(driver.run_table_history(run), fn(entry) { entry.0 == step }) {
    Ok(entry) -> entry.1
    Error(Nil) ->
      fail(
        property_name,
        seed,
        scenario_text,
        driver.run_ctx(run).trace,
        "missing table snapshot at step " <> int.to_string(step),
      )
  }
}

fn sorted_union_names(
  a: List(InstanceName),
  b: List(InstanceName),
) -> List(InstanceName) {
  list.append(a, b)
  |> list.sort(fn(x, y) {
    string.compare(instance_name.to_string(x), instance_name.to_string(y))
  })
  |> dedup_names
}

fn dedup_names(names: List(InstanceName)) -> List(InstanceName) {
  case names {
    [] -> []
    [first, ..rest] -> [
      first,
      ..dedup_names(list.filter(rest, fn(candidate) { candidate != first }))
    ]
  }
}

type TableEvent {
  TableUpdate(target: InstanceName, table: Table)
  TableUnload(target: InstanceName, accumulator: List(Undo))
}

fn collect_table_events_between(
  entries: List(model.ReplayEntry),
  unloads: List(driver.UnloadRecord),
  start: Int,
  finish: Int,
) -> List(#(Int, TableEvent)) {
  let replay_events =
    list.filter_map(entries, fn(entry) {
      let model.ReplayEntry(step, target, recorded) = entry
      case step >= start && step < finish {
        True -> Ok(#(step, TableUpdate(target, update.table(recorded))))
        False -> Error(Nil)
      }
    })
  let unload_events =
    list.filter_map(unloads, fn(record) {
      let driver.UnloadRecord(step, target, accumulator) = record
      case step >= start && step < finish {
        True -> Ok(#(step, TableUnload(target, accumulator)))
        False -> Error(Nil)
      }
    })
  list.append(replay_events, unload_events)
  |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
}

fn replay_event_table(
  start: Table,
  target: InstanceName,
  events: List(#(Int, TableEvent)),
) -> Table {
  list.fold(events, start, fn(current, item) {
    let #(_, event) = item
    case event {
      TableUpdate(name, next_table) ->
        case name == target {
          True -> next_table
          False -> current
        }
      TableUnload(name, accumulator) ->
        case name == target {
          True -> derivation.apply_undos(current, accumulator)
          False -> current
        }
    }
  })
}

fn omega_at_step(
  observations: List(model.StepObservation),
  target: InstanceName,
  step: Int,
) -> Result(Option(Resolution), Nil) {
  case
    list.find(observations, fn(obs) {
      let model.StepObservation(obs_step, obs_name, _, _) = obs
      obs_step == step && obs_name == target
    })
  {
    Ok(obs) -> {
      let model.StepObservation(_, _, _, omega) = obs
      Ok(omega)
    }
    Error(Nil) -> Error(Nil)
  }
}

fn check_begin_precondition(
  before: state.State,
  move: Move,
  property_name: String,
  seed: Int,
  scenario_text: String,
  trace: List(String),
) -> Nil {
  case move {
    ByRule(RBegin(target)) ->
      case state.lookup(before, target) {
        Ok(instance) ->
          ensure(
            derivation.deps_satisfied(before, instance.deps),
            property_name,
            seed,
            scenario_text,
            trace,
            "L-Begin without deps_satisfied for "
              <> instance_name.to_string(target),
          )
        Error(_) -> Nil
      }
    _ -> Nil
  }
}

fn drive_lifecycle_to_settled(
  run: driver.Run,
  remaining: Int,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> driver.Run {
  case derivation.is_settled(driver.run_state(run)) {
    True -> run
    False ->
      case remaining <= 0 {
        True ->
          fail(
            property_name,
            seed,
            scenario_text,
            driver.run_ctx(run).trace,
            "settle step limit exceeded",
          )
        False -> {
          ensure(
            driver.lifecycle_rule_applies(run),
            property_name,
            seed,
            scenario_text,
            driver.run_ctx(run).trace,
            "not settled but lifecycle_rule_applies is False",
          )
          case driver.next_lifecycle_move(run) {
            None ->
              fail(
                property_name,
                seed,
                scenario_text,
                driver.run_ctx(run).trace,
                "state not settled but no lifecycle rule applies",
              )
            Some(move) -> {
              let before = driver.run_state(run)
              check_begin_precondition(
                before,
                move,
                property_name,
                seed,
                scenario_text,
                driver.run_ctx(run).trace,
              )
              drive_lifecycle_to_settled(
                driver.run_apply(run, move),
                remaining - 1,
                property_name,
                seed,
                scenario_text,
              )
            }
          }
        }
      }
  }
}

fn drive_lifecycle_one(
  run: driver.Run,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> driver.Run {
  case driver.next_lifecycle_move(run) {
    None -> run
    Some(move) -> {
      let before = driver.run_state(run)
      check_begin_precondition(
        before,
        move,
        property_name,
        seed,
        scenario_text,
        driver.run_ctx(run).trace,
      )
      driver.run_apply(run, move)
    }
  }
}

fn retire_all(
  run: driver.Run,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> driver.Run {
  let names = sorted_instance_names(driver.run_state(run))
  let next =
    list.fold(names, run, fn(current, target) {
      driver.run_apply(current, ByRule(RRetire(target)))
    })
  ensure(
    invariant.violations(driver.run_state(next)) == [],
    property_name,
    seed,
    scenario_text,
    driver.run_ctx(next).trace,
    "retire_all broke well-formedness",
  )
  next
}

// ---- Property 1: Thm 64 well-formed every step ----

fn materialize_illegal(
  illegal: generator.IllegalEvent,
  s: state.State,
  pool: List(PoolEntry),
  property_name: String,
  seed: Int,
  scenario_text: String,
  trace: List(String),
) -> Move {
  let existing = sorted_instance_names(s)
  case illegal {
    generator.IllegalDuplicateInsert(spec) ->
      case existing {
        [] -> ByEvent(Remove(name("ghost")), Land)
        [target, ..] -> {
          let entry =
            pool_entry(pool, spec, property_name, seed, scenario_text, trace)
          ByEvent(Insert(target, entry.component), Land)
        }
      }
    generator.IllegalProviderConflict(spec) -> {
      let _ = spec
      case existing {
        [] -> ByEvent(Retire(name("ghost")), Land)
        [target, ..] -> {
          let instance =
            must_get(s, target, property_name, seed, scenario_text, trace)
          case instance.provides {
            [] -> ByEvent(Remove(name("ghost")), Land)
            [provided_key, ..] -> {
              let raw_key = service_key.to_string(provided_key)
              let conflict_spec =
                generator.ComponentSpec(
                  name: "conflict",
                  deps: [],
                  provides: [raw_key],
                  script: generator.Script(
                    edits: [],
                    raise_at: None,
                    reason: "",
                  ),
                )
              let #(conflict_name, component) =
                component_of_spec(
                  conflict_spec,
                  property_name,
                  seed,
                  scenario_text,
                  trace,
                )
              ByEvent(Insert(conflict_name, component), Land)
            }
          }
        }
      }
    }
    generator.IllegalUnknownRetire(raw) -> ByEvent(Retire(name(raw)), Land)
    generator.IllegalUnknownRemove(raw) -> ByEvent(Remove(name(raw)), Land)
  }
}

fn check_illegal_move(
  s: state.State,
  ctx: model.ModelCtx,
  move: Move,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> #(state.State, model.ModelCtx) {
  let before_view = equiv.state_view(s)
  let #(after, actions, next_ctx) = step_checked(s, move, ctx)
  ensure(
    invariant.violations(after) == [],
    property_name,
    seed,
    scenario_text,
    next_ctx.trace,
    "illegal move broke well-formedness",
  )
  ensure(
    is_single_reject(actions),
    property_name,
    seed,
    scenario_text,
    next_ctx.trace,
    "illegal move did not reject only: actions=" <> describe_actions(actions),
  )
  ensure(
    equiv.state_view(after) == before_view,
    property_name,
    seed,
    scenario_text,
    next_ctx.trace,
    "illegal move changed state_view",
  )
  #(after, next_ctx)
}

pub fn prop_thm64_well_formed_every_step_test() {
  for_seeds(prop64, generator.scenario_with_illegals_gen(), fn(seed, input) {
    let #(scenario, illegals) = input
    let scenario_text = describe_scenario(scenario)
    let pool = build_pool(scenario, prop64, seed, scenario_text)
    let generator.Scenario(_, orchestration, max_len) = scenario
    let bound = instance_bound(scenario)
    let ctx0 = ctx_for(state.empty(), bound, max_len, seed)
    ensure(
      invariant.violations(state.empty()) == [],
      prop64,
      seed,
      scenario_text,
      [],
      "empty state must be well-formed",
    )
    let #(_, _, _) =
      run_thm64_loop(
        state.empty(),
        ctx0,
        pool,
        orchestration,
        illegals,
        RefState(anon_names: []),
        max_len,
        seed,
        scenario_text,
      )
    Nil
  })
}

fn microstep_checked(
  s: state.State,
  ctx: model.ModelCtx,
  max_len: Int,
  remaining: Int,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> #(state.State, model.ModelCtx) {
  case remaining <= 0 {
    True -> #(s, ctx)
    False -> {
      let view = driver.run_new(s, ctx, generator.KernelOrder, Land, max_len)
      case driver.next_lifecycle_move(view) {
        None -> #(s, ctx)
        Some(move) -> {
          let #(after, actions, next_ctx) = step_checked(s, move, ctx)
          ensure(
            invariant.violations(after) == [],
            property_name,
            seed,
            scenario_text,
            next_ctx.trace,
            "microstep broke well-formedness",
          )
          no_reject(
            actions,
            property_name,
            seed,
            scenario_text,
            next_ctx.trace,
            "microstep",
          )
          microstep_checked(
            after,
            next_ctx,
            max_len,
            remaining - 1,
            property_name,
            seed,
            scenario_text,
          )
        }
      }
    }
  }
}

fn run_thm64_loop(
  s: state.State,
  ctx: model.ModelCtx,
  pool: List(PoolEntry),
  orchestration: List(generator.Orchestration),
  illegals: List(generator.IllegalEvent),
  refs: RefState,
  max_len: Int,
  seed: Int,
  scenario_text: String,
) -> #(state.State, model.ModelCtx, RefState) {
  case orchestration {
    [] -> {
      let #(s1, ctx1) =
        drive_thm64_illegals(s, ctx, pool, illegals, seed, scenario_text)
      let #(s1b, ctx1b) =
        maybe_retire_event_checked(s1, ctx1, seed, scenario_text)
      let #(s2, ctx2) =
        microstep_checked_many(s1b, ctx1b, max_len, seed, scenario_text)
      let #(_, _, _) = #(s2, ctx2, refs)
      #(s2, ctx2, refs)
    }
    [step, ..rest] -> {
      let #(s1, ctx1, refs1, illegals1) =
        thm64_inject_one(s, ctx, pool, illegals, refs, seed, scenario_text)
      let refs2 = refs1
      let refs3 = refs2
      case step {
        generator.InsertSpec(spec) -> {
          let entry =
            pool_entry(pool, spec, prop64, seed, scenario_text, ctx1.trace)
          let #(s2, actions, ctx2) =
            step_checked(s1, ByRule(RInsert(entry.name, entry.component)), ctx1)
          ensure(
            invariant.violations(s2) == [],
            prop64,
            seed,
            scenario_text,
            ctx2.trace,
            "RInsert broke well-formedness",
          )
          no_reject(actions, prop64, seed, scenario_text, ctx2.trace, "RInsert")
          ensure(
            has_instance(s2, entry.name),
            prop64,
            seed,
            scenario_text,
            ctx2.trace,
            "RInsert did not insert instance",
          )
          let #(s3, ctx3) =
            microstep_checked(s2, ctx2, max_len, 1, prop64, seed, scenario_text)
          run_thm64_loop(
            s3,
            ctx3,
            pool,
            rest,
            illegals1,
            refs3,
            max_len,
            seed,
            scenario_text,
          )
        }
        generator.InsertAnon(spec) -> {
          let entry =
            pool_entry(pool, spec, prop64, seed, scenario_text, ctx1.trace)
          let expected = instance_name.generated(s1.next_generated)
          let #(s2, actions, ctx2) =
            step_checked(s1, ByRule(RInsertAnonymous(entry.component)), ctx1)
          ensure(
            invariant.violations(s2) == [],
            prop64,
            seed,
            scenario_text,
            ctx2.trace,
            "RInsertAnonymous broke well-formedness",
          )
          no_reject(
            actions,
            prop64,
            seed,
            scenario_text,
            ctx2.trace,
            "RInsertAnonymous",
          )
          ensure(
            has_instance(s2, expected),
            prop64,
            seed,
            scenario_text,
            ctx2.trace,
            "RInsertAnonymous name missing",
          )
          ensure(
            s2.next_generated == s1.next_generated + 1,
            prop64,
            seed,
            scenario_text,
            ctx2.trace,
            "RInsertAnonymous counter mismatch",
          )
          let refs_next = append_anon(refs, expected)
          let #(s3, ctx3) =
            microstep_checked(s2, ctx2, max_len, 1, prop64, seed, scenario_text)
          run_thm64_loop(
            s3,
            ctx3,
            pool,
            rest,
            illegals1,
            refs_next,
            max_len,
            seed,
            scenario_text,
          )
        }
        generator.RetireSpec(ref) -> {
          let target =
            resolve_ref(refs, ref, prop64, seed, scenario_text, ctx1.trace)
          let #(s2, actions, ctx2) =
            step_checked(s1, ByRule(RRetire(target)), ctx1)
          ensure(
            invariant.violations(s2) == [],
            prop64,
            seed,
            scenario_text,
            ctx2.trace,
            "RRetire broke well-formedness",
          )
          no_reject(actions, prop64, seed, scenario_text, ctx2.trace, "RRetire")
          ensure(
            must_get(s2, target, prop64, seed, scenario_text, ctx2.trace).retired,
            prop64,
            seed,
            scenario_text,
            ctx2.trace,
            "RRetire did not set retired",
          )
          let #(s3, ctx3) =
            microstep_checked(s2, ctx2, max_len, 1, prop64, seed, scenario_text)
          run_thm64_loop(
            s3,
            ctx3,
            pool,
            rest,
            illegals1,
            refs_next_for(refs, ref, target),
            max_len,
            seed,
            scenario_text,
          )
        }
        generator.RemoveSpec(ref) -> {
          let target =
            resolve_ref(refs, ref, prop64, seed, scenario_text, ctx1.trace)
          let #(s2, ctx2) =
            microstep_checked_many(s1, ctx1, max_len, seed, scenario_text)
          ensure(
            derivation.is_settled(s2),
            prop64,
            seed,
            scenario_text,
            ctx2.trace,
            "state not settled before Remove",
          )
          let #(s3, actions, ctx3) =
            step_checked(s2, ByRule(RRemove(target)), ctx2)
          ensure(
            invariant.violations(s3) == [],
            prop64,
            seed,
            scenario_text,
            ctx3.trace,
            "RRemove broke well-formedness",
          )
          no_reject(actions, prop64, seed, scenario_text, ctx3.trace, "RRemove")
          ensure(
            !has_instance(s3, target),
            prop64,
            seed,
            scenario_text,
            ctx3.trace,
            "RRemove did not remove instance",
          )
          run_thm64_loop(
            s3,
            ctx3,
            pool,
            rest,
            illegals1,
            refs_next_for(refs, ref, target),
            max_len,
            seed,
            scenario_text,
          )
        }
      }
    }
  }
}

fn refs_next_for(
  refs: RefState,
  ref: generator.Ref,
  target: InstanceName,
) -> RefState {
  let _ = ref
  let _ = target
  refs
}

fn thm64_inject_one(
  s: state.State,
  ctx: model.ModelCtx,
  pool: List(PoolEntry),
  illegals: List(generator.IllegalEvent),
  refs: RefState,
  seed: Int,
  scenario_text: String,
) -> #(state.State, model.ModelCtx, RefState, List(generator.IllegalEvent)) {
  case illegals {
    [] -> #(s, ctx, refs, [])
    [illegal, ..rest] -> {
      let move =
        materialize_illegal(
          illegal,
          s,
          pool,
          prop64,
          seed,
          scenario_text,
          ctx.trace,
        )
      let #(s1, ctx1) =
        check_illegal_move(s, ctx, move, prop64, seed, scenario_text)
      #(s1, ctx1, refs, rest)
    }
  }
}

fn maybe_retire_event_checked(
  s: state.State,
  ctx: model.ModelCtx,
  seed: Int,
  scenario_text: String,
) -> #(state.State, model.ModelCtx) {
  case sorted_instance_names(s) {
    [] -> #(s, ctx)
    [target, ..] -> {
      let #(after, actions, next_ctx) =
        step_checked(s, ByEvent(Retire(target), Land), ctx)
      ensure(
        invariant.violations(after) == [],
        prop64,
        seed,
        scenario_text,
        next_ctx.trace,
        "ByEvent retire broke well-formedness",
      )
      no_reject(
        actions,
        prop64,
        seed,
        scenario_text,
        next_ctx.trace,
        "ByEvent retire",
      )
      #(after, next_ctx)
    }
  }
}

fn drive_thm64_illegals(
  s: state.State,
  ctx: model.ModelCtx,
  pool: List(PoolEntry),
  illegals: List(generator.IllegalEvent),
  seed: Int,
  scenario_text: String,
) -> #(state.State, model.ModelCtx) {
  case illegals {
    [] -> #(s, ctx)
    [illegal, ..rest] -> {
      let move =
        materialize_illegal(
          illegal,
          s,
          pool,
          prop64,
          seed,
          scenario_text,
          ctx.trace,
        )
      let #(s1, ctx1) =
        check_illegal_move(s, ctx, move, prop64, seed, scenario_text)
      drive_thm64_illegals(s1, ctx1, pool, rest, seed, scenario_text)
    }
  }
}

fn microstep_checked_many(
  s: state.State,
  ctx: model.ModelCtx,
  max_len: Int,
  seed: Int,
  scenario_text: String,
) -> #(state.State, model.ModelCtx) {
  let limit = max_int(8, fuel_for(8, max_len))
  microstep_checked(s, ctx, max_len, limit, prop64, seed, scenario_text)
}

// ---- Property 9: anonymous names ----

pub fn prop_anonymous_names_test() {
  for_seeds(prop_anon, generator.scenario_gen(), fn(seed, scenario) {
    let scenario_text = describe_scenario(scenario)
    let pool = build_pool(scenario, prop_anon, seed, scenario_text)
    let generator.Scenario(_, orchestration, max_len) = scenario
    let ctx0 = ctx_for(state.empty(), instance_bound(scenario), max_len, seed)
    let #(_, _, _) =
      run_anonymous(
        state.empty(),
        ctx0,
        pool,
        orchestration,
        RefState(anon_names: []),
        [],
        seed,
        scenario_text,
      )
    Nil
  })
}

fn run_anonymous(
  s: state.State,
  ctx: model.ModelCtx,
  pool: List(PoolEntry),
  orchestration: List(generator.Orchestration),
  refs: RefState,
  generated: List(InstanceName),
  seed: Int,
  scenario_text: String,
) -> #(state.State, model.ModelCtx, List(InstanceName)) {
  case orchestration {
    [] -> {
      let raw_names = list.map(generated, instance_name.to_string)
      let expected = expected_generated_names(list.length(generated), 0)
      ensure(
        raw_names == expected,
        prop_anon,
        seed,
        scenario_text,
        ctx.trace,
        "generated names not monotone: got "
          <> string.join(raw_names, ",")
          <> " expected "
          <> string.join(expected, ","),
      )
      ensure(
        list.all(raw_names, fn(raw) { string.starts_with(raw, "$") }),
        prop_anon,
        seed,
        scenario_text,
        ctx.trace,
        "generated name lacks dollar prefix",
      )
      let RefState(anon_names) = refs
      ensure(
        anon_names == generated,
        prop_anon,
        seed,
        scenario_text,
        ctx.trace,
        "generated name tracking mismatch",
      )
      ensure(
        s.next_generated == list.length(generated),
        prop_anon,
        seed,
        scenario_text,
        ctx.trace,
        "next_generated does not equal anonymous insertion count",
      )
      assert_rejected_user_names(prop_anon, seed, scenario_text)
      #(s, ctx, generated)
    }
    [step, ..rest] -> {
      let prev_next = s.next_generated
      let prev_names = instance_names(s)
      case step {
        generator.InsertSpec(spec) -> {
          let entry =
            pool_entry(pool, spec, prop_anon, seed, scenario_text, ctx.trace)
          let #(s1, actions, ctx1) =
            step_checked(
              s,
              ByEvent(Insert(entry.name, entry.component), Land),
              ctx,
            )
          no_reject(
            actions,
            prop_anon,
            seed,
            scenario_text,
            ctx1.trace,
            "Insert",
          )
          ensure(
            has_instance(s1, entry.name),
            prop_anon,
            seed,
            scenario_text,
            ctx1.trace,
            "Insert missing instance",
          )
          ensure(
            s1.next_generated == prev_next,
            prop_anon,
            seed,
            scenario_text,
            ctx1.trace,
            "named Insert changed next_generated",
          )
          run_anonymous(
            s1,
            ctx1,
            pool,
            rest,
            refs,
            generated,
            seed,
            scenario_text,
          )
        }
        generator.InsertAnon(spec) -> {
          let entry =
            pool_entry(pool, spec, prop_anon, seed, scenario_text, ctx.trace)
          let expected = instance_name.generated(prev_next)
          let #(s1, actions, ctx1) =
            step_checked(
              s,
              ByEvent(InsertAnonymous(entry.component), Land),
              ctx,
            )
          no_reject(
            actions,
            prop_anon,
            seed,
            scenario_text,
            ctx1.trace,
            "InsertAnonymous",
          )
          ensure(
            has_instance(s1, expected),
            prop_anon,
            seed,
            scenario_text,
            ctx1.trace,
            "InsertAnonymous missing generated instance",
          )
          ensure(
            s1.next_generated == prev_next + 1,
            prop_anon,
            seed,
            scenario_text,
            ctx1.trace,
            "InsertAnonymous did not increment next_generated",
          )
          ensure(
            !list.contains(prev_names, expected),
            prop_anon,
            seed,
            scenario_text,
            ctx1.trace,
            "generated name not unique",
          )
          let next_refs = append_anon(refs, expected)
          let next_generated = list.append(generated, [expected])
          run_anonymous(
            s1,
            ctx1,
            pool,
            rest,
            next_refs,
            next_generated,
            seed,
            scenario_text,
          )
        }
        generator.RetireSpec(ref) -> {
          let target =
            resolve_ref(refs, ref, prop_anon, seed, scenario_text, ctx.trace)
          let #(s1, actions, ctx1) =
            step_checked(s, ByEvent(Retire(target), Land), ctx)
          no_reject(
            actions,
            prop_anon,
            seed,
            scenario_text,
            ctx1.trace,
            "Retire",
          )
          ensure(
            s1.next_generated == prev_next,
            prop_anon,
            seed,
            scenario_text,
            ctx1.trace,
            "Retire changed next_generated",
          )
          run_anonymous(
            s1,
            ctx1,
            pool,
            rest,
            refs,
            generated,
            seed,
            scenario_text,
          )
        }
        generator.RemoveSpec(ref) -> {
          let target =
            resolve_ref(refs, ref, prop_anon, seed, scenario_text, ctx.trace)
          let #(s1, actions, ctx1) =
            step_checked(s, ByEvent(Remove(target), Land), ctx)
          no_reject(
            actions,
            prop_anon,
            seed,
            scenario_text,
            ctx1.trace,
            "Remove",
          )
          ensure(
            !has_instance(s1, target),
            prop_anon,
            seed,
            scenario_text,
            ctx1.trace,
            "Remove left instance",
          )
          ensure(
            s1.next_generated == prev_next,
            prop_anon,
            seed,
            scenario_text,
            ctx1.trace,
            "Remove reclaimed generated counter",
          )
          run_anonymous(
            s1,
            ctx1,
            pool,
            rest,
            refs,
            generated,
            seed,
            scenario_text,
          )
        }
      }
    }
  }
}

fn expected_generated_names(count: Int, index: Int) -> List(String) {
  case index >= count {
    True -> []
    False -> [
      "$" <> int.to_string(index),
      ..expected_generated_names(count, index + 1)
    ]
  }
}

fn assert_rejected_user_names(
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> Nil {
  list.each(["", "$", "$0", "$99"], fn(raw) {
    case instance_name.new(raw) {
      Error(_) -> Nil
      Ok(_) ->
        fail(
          property_name,
          seed,
          scenario_text,
          [],
          "instance_name.new accepted reserved name " <> raw,
        )
    }
  })
  case instance_name.new("plain") {
    Ok(_) -> Nil
    Error(_) ->
      fail(property_name, seed, scenario_text, [], "plain name rejected")
  }
}

// ---- Property 10: access and legality ----

fn step_once(
  before: state.State,
  move: Move,
  seed: Int,
) -> #(state.State, List(Action), List(String)) {
  let ctx = ctx_for(before, 8, 8, seed)
  let #(after, actions, next_ctx) = step_checked(before, move, ctx)
  ensure(
    invariant.violations(after) == [],
    prop_access,
    seed,
    "",
    next_ctx.trace,
    "step_once broke well-formedness",
  )
  #(after, actions, next_ctx.trace)
}

fn fresh_component(
  raw_name: String,
  deps: List(String),
  provides: List(String),
  edits: List(generator.Edit),
) -> #(InstanceName, Component) {
  let spec =
    generator.ComponentSpec(
      name: raw_name,
      deps: deps,
      provides: provides,
      script: generator.Script(edits: edits, raise_at: None, reason: ""),
    )
  component_of_spec(spec, prop_access, 0, raw_name, [])
}

fn inserted_state(
  raw_name: String,
  component: Component,
  seed: Int,
) -> #(state.State, List(String)) {
  let target_raw = raw_name
  let #(after, actions, trace) = {
    let ctx = ctx_for(state.empty(), 8, 8, seed)
    let #(next, actions, next_ctx) =
      step_checked(
        state.empty(),
        ByRule(RInsert(name(target_raw), component)),
        ctx,
      )
    #(next, actions, next_ctx.trace)
  }
  case actions {
    [] -> #(after, trace)
    _ ->
      panic as {
        "fixture RInsert rejected: actions=" <> describe_actions(actions)
      }
  }
}

fn expect_reject_and_unchanged(
  before: state.State,
  move: Move,
  expected: kernel_error.KernelError,
  seed: Int,
  detail: String,
) -> Nil {
  let before_view = equiv.state_view(before)
  let #(after, actions, trace) = step_once(before, move, seed)
  case actions {
    [Reject(error)] ->
      ensure(
        error == expected,
        prop_access,
        seed,
        "",
        trace,
        detail
          <> ": wrong error got="
          <> describe_kernel_error(error)
          <> " expected="
          <> describe_kernel_error(expected),
      )
    _ ->
      fail(
        prop_access,
        seed,
        "",
        trace,
        detail <> ": expected single Reject, got " <> describe_actions(actions),
      )
  }
  ensure(
    equiv.state_view(after) == before_view,
    prop_access,
    seed,
    "",
    trace,
    detail <> ": rejected move changed state_view",
  )
}

fn manual_state(entries: List(#(String, Instance))) -> state.State {
  state.State(
    instances: dict.from_list(
      list.map(entries, fn(entry) { #(name(entry.0), entry.1) }),
    ),
    unowned: dict.new(),
    next_generated: 0,
  )
}

fn bindings_with(provides: List(String), bound: Table) -> bindings.Bindings {
  let assert Ok(accepted) = update.new(keys(provides), bound)
  bindings.from_update(accepted)
}

pub fn prop_access_and_legality_test() {
  for_seeds(prop_access, generator.illegal_case_gen(), fn(seed, illegal) {
    let detail = describe_illegal_case(illegal)
    case illegal {
      generator.IllegalUndeclaredUpdate(value) -> {
        let extra = key("ns/extra")
        let base_table = table([#("ns/k0", value)])
        let with_extra = table([#("ns/k0", value), #("ns/extra", "x")])
        case update.new(keys(["ns/k0"]), with_extra) {
          Error(update.UndeclaredKey(found)) ->
            ensure(
              found == extra,
              prop_access,
              seed,
              detail,
              [],
              "update.new reported wrong undeclared key",
            )
          Ok(_) ->
            fail(prop_access, seed, detail, [], "update.new accepted extra key")
        }
        let oversized = case
          update.new(keys(["ns/k0", "ns/extra"]), base_table)
        {
          Ok(created) -> created
          Error(_) ->
            fail(prop_access, seed, detail, [], "oversized update.new failed")
        }
        let effect =
          iterator.from_fn(fn(_ctx) {
            Some(Yield(oversized, Custom("noop"), iterator.done()))
          })
        let bad =
          ComponentCtor(deps: [], provides: keys(["ns/k0"]), effect: effect)
        let bad_name = name("bad")
        let #(after_insert, _, _) =
          step_once(state.empty(), ByRule(RInsert(bad_name, bad)), seed)
        let #(after_begin, actions_begin, trace_begin) =
          step_once(after_insert, ByRule(RBegin(bad_name)), seed)
        ensure(
          actions_begin == [],
          prop_access,
          seed,
          detail,
          trace_begin,
          "RBegin fixture rejected",
        )
        expect_reject_and_unchanged(
          after_begin,
          ByRule(RAdvance(bad_name, oversized, Custom("noop"), iterator.done())),
          kernel_error.UndeclaredKey(bad_name, update.UndeclaredKey(extra)),
          seed,
          detail,
        )
      }
      generator.IllegalDuplicateName -> {
        let comp_name = "dup"
        let #(target, component) =
          fresh_component(comp_name, [], ["ns/k0"], [
            generator.Put("ns/k0", "v"),
          ])
        let #(base, _trace) = inserted_state(comp_name, component, seed)
        expect_reject_and_unchanged(
          base,
          ByRule(RInsert(target, component)),
          kernel_error.DuplicateName(target),
          seed,
          detail,
        )
      }
      generator.IllegalProviderConflictCase(retired) -> {
        let #(p_name, p_comp) =
          fresh_component("prov", [], ["ns/k0"], [generator.Put("ns/k0", "v")])
        let #(base0, _trace0) = inserted_state("prov", p_comp, seed)
        let base = case retired {
          True -> {
            let #(after_retire, actions, trace1) =
              step_once(base0, ByRule(RRetire(p_name)), seed)
            ensure(
              actions == [],
              prop_access,
              seed,
              detail,
              trace1,
              "retire fixture rejected",
            )
            after_retire
          }
          False -> base0
        }
        let #(conflict_name, conflict_comp) =
          fresh_component("conflict", [], ["ns/k0"], [
            generator.Put("ns/k0", "w"),
          ])
        expect_reject_and_unchanged(
          base,
          ByRule(RInsert(conflict_name, conflict_comp)),
          kernel_error.DuplicateProvider(key("ns/k0"), p_name),
          seed,
          detail,
        )
      }
      generator.IllegalRemoveNotRetired -> {
        let #(target, component) =
          fresh_component("n", [], ["ns/k0"], [generator.Put("ns/k0", "v")])
        let #(base, _trace) = inserted_state("n", component, seed)
        expect_reject_and_unchanged(
          base,
          ByRule(RRemove(target)),
          kernel_error.NotRetired(target),
          seed,
          detail,
        )
      }
      generator.IllegalRemoveNotInactive -> {
        let #(target, component) =
          fresh_component("n", [], ["ns/k0"], [generator.Put("ns/k0", "v")])
        let #(base0, _trace0) = inserted_state("n", component, seed)
        let #(base1, actions1, trace1) =
          step_once(base0, ByRule(RBegin(target)), seed)
        ensure(
          actions1 == [],
          prop_access,
          seed,
          detail,
          trace1,
          "begin failed",
        )
        let #(base2, actions2, trace2) =
          step_once(base1, ByRule(RRetire(target)), seed)
        ensure(
          actions2 == [],
          prop_access,
          seed,
          detail,
          trace2,
          "retire failed",
        )
        expect_reject_and_unchanged(
          base2,
          ByRule(RRemove(target)),
          kernel_error.NotInactive(target),
          seed,
          detail,
        )
      }
      generator.IllegalRemoveNonEmptyBindings -> {
        let target = name("n")
        let instance =
          InstanceCtor(
            deps: [],
            provides: keys(["ns/k0"]),
            effect: iterator.done(),
            parent: Root,
            bindings: bindings_with(["ns/k0"], table([#("ns/k0", "v")])),
            retired: True,
            outcome: None,
            state: Inactive,
          )
        let base = manual_state([#("n", instance)])
        expect_reject_and_unchanged(
          base,
          ByRule(RRemove(target)),
          kernel_error.BindingsNotEmpty(target),
          seed,
          detail,
        )
      }
      generator.IllegalRemoveWithChild -> {
        let parent_name = name("n")
        let child_name = name("c")
        let parent =
          InstanceCtor(
            deps: [],
            provides: keys(["ns/kp"]),
            effect: iterator.done(),
            parent: Root,
            bindings: bindings_with(["ns/kp"], dict.new()),
            retired: True,
            outcome: None,
            state: Inactive,
          )
        let child =
          InstanceCtor(
            deps: [],
            provides: keys(["ns/kc"]),
            effect: iterator.done(),
            parent: Child(parent_name),
            bindings: bindings_with(["ns/kc"], dict.new()),
            retired: False,
            outcome: None,
            state: Inactive,
          )
        let base = manual_state([#("n", parent), #("c", child)])
        let _ = child_name
        expect_reject_and_unchanged(
          base,
          ByRule(RRemove(parent_name)),
          kernel_error.RemovingWithChildren(parent_name),
          seed,
          detail,
        )
      }
      generator.IllegalRetireAgain -> {
        let #(target, component) =
          fresh_component("n", [], ["ns/k0"], [generator.Put("ns/k0", "v")])
        let #(base0, _trace0) = inserted_state("n", component, seed)
        let #(base1, actions1, trace1) =
          step_once(base0, ByRule(RRetire(target)), seed)
        ensure(
          actions1 == [],
          prop_access,
          seed,
          detail,
          trace1,
          "retire failed",
        )
        let view1 = equiv.state_view(base1)
        let #(base2, actions2, trace2) =
          step_once(base1, ByRule(RRetire(target)), seed)
        ensure(
          actions2 == [],
          prop_access,
          seed,
          detail,
          trace2,
          "second retire must be accepted with no actions",
        )
        ensure(
          equiv.state_view(base2) == view1,
          prop_access,
          seed,
          detail,
          trace2,
          "idempotent retire changed state",
        )
        ensure(
          must_get(base2, target, prop_access, seed, detail, trace2).retired,
          prop_access,
          seed,
          detail,
          trace2,
          "retired flag missing after idempotent retire",
        )
      }
      generator.IllegalUnknownRetireCase -> {
        let ghost = name("ghost")
        expect_reject_and_unchanged(
          state.empty(),
          ByRule(RRetire(ghost)),
          kernel_error.UnknownInstance(state.UnknownInstance(name: ghost)),
          seed,
          detail,
        )
      }
      generator.IllegalUnknownRemoveCase -> {
        let ghost = name("ghost")
        expect_reject_and_unchanged(
          state.empty(),
          ByRule(RRemove(ghost)),
          kernel_error.UnknownInstance(state.UnknownInstance(name: ghost)),
          seed,
          detail,
        )
      }
      generator.IllegalNonReloadingAdvance -> {
        let #(target, component) =
          fresh_component("n", [], ["ns/k0"], [generator.Put("ns/k0", "v")])
        let #(base, _trace) = inserted_state("n", component, seed)
        let good_update = case
          update.new(keys(["ns/k0"]), table([#("ns/k0", "v")]))
        {
          Ok(created) -> created
          Error(_) -> panic as "fixture update failed"
        }
        expect_reject_and_unchanged(
          base,
          ByRule(RAdvance(
            target,
            good_update,
            Withdraw(key("ns/k0")),
            iterator.done(),
          )),
          kernel_error.NotReloading(target),
          seed,
          detail,
        )
      }
      generator.IllegalNonReloadingFinish -> {
        let #(target, component) =
          fresh_component("n", [], ["ns/k0"], [generator.Put("ns/k0", "v")])
        let #(base, _trace) = inserted_state("n", component, seed)
        expect_reject_and_unchanged(
          base,
          ByRule(RFinish(target)),
          kernel_error.NotReloading(target),
          seed,
          detail,
        )
      }
      generator.IllegalNonReloadingDivert -> {
        let #(target, component) =
          fresh_component("n", [], ["ns/k0"], [generator.Put("ns/k0", "v")])
        let #(base, _trace) = inserted_state("n", component, seed)
        expect_reject_and_unchanged(
          base,
          ByRule(RDivert(target, None)),
          kernel_error.NotReloading(target),
          seed,
          detail,
        )
      }
      generator.IllegalNonReloadingDivertWithoutStep -> {
        let #(target, component) =
          fresh_component("n", [], ["ns/k0"], [generator.Put("ns/k0", "v")])
        let #(base, _trace) = inserted_state("n", component, seed)
        expect_reject_and_unchanged(
          base,
          ByRule(RDivertWithoutStep(target)),
          kernel_error.NotReloading(target),
          seed,
          detail,
        )
      }
      generator.IllegalInvalidKey(index) -> {
        let raws = ["", "noslash", "/leading", "trailing/", "a b/c", "a/b c"]
        let raw = case list_at(raws, index) {
          Ok(found) -> found
          Error(Nil) -> ""
        }
        case service_key.new(raw) {
          Error(_) -> Nil
          Ok(_) ->
            fail(
              prop_access,
              seed,
              detail,
              [],
              "service_key.new accepted invalid key " <> raw,
            )
        }
        let script = generator.Script(edits: [], raise_at: None, reason: "")
        let bad_provides =
          generator.ComponentSpec(
            name: "badkey",
            deps: [],
            provides: [raw],
            script: script,
          )
        case generator.component_of(bad_provides) {
          Error(generator.InvalidProvidedKey(found)) ->
            ensure(
              found == raw,
              prop_access,
              seed,
              detail,
              [],
              "invalid provided key reported wrong raw value",
            )
          _ ->
            fail(
              prop_access,
              seed,
              detail,
              [],
              "component_of accepted invalid provided key " <> raw,
            )
        }
        let bad_dep =
          generator.ComponentSpec(
            name: "badkey",
            deps: [raw],
            provides: [],
            script: script,
          )
        case generator.component_of(bad_dep) {
          Error(generator.InvalidDependencyKey(found)) ->
            ensure(
              found == raw,
              prop_access,
              seed,
              detail,
              [],
              "invalid dependency key reported wrong raw value",
            )
          _ ->
            fail(
              prop_access,
              seed,
              detail,
              [],
              "component_of accepted invalid dependency key " <> raw,
            )
        }
      }
      generator.IllegalInvalidName(index) -> {
        let raws = ["", "$", "$0", "$99"]
        let raw = case list_at(raws, index) {
          Ok(found) -> found
          Error(Nil) -> ""
        }
        case instance_name.new(raw) {
          Error(_) -> Nil
          Ok(_) ->
            fail(
              prop_access,
              seed,
              detail,
              [],
              "instance_name.new accepted invalid name " <> raw,
            )
        }
      }
    }
  })
}

// ---- Property 2 and 4: Thm 68 / Cor 69 ----

fn settle_budget(max_len: Int) -> Int {
  max_int(32, fuel_for(8, max_len))
}

fn run_scenario_driver(
  scenario: generator.Scenario,
  pool: List(PoolEntry),
  schedule: generator.Schedule,
  branch: DivertBranch,
  seed: Int,
  property_name: String,
) -> driver.Run {
  let scenario_text = describe_scenario(scenario)
  let generator.Scenario(_, orchestration, max_len) = scenario
  let bound = instance_bound(scenario)
  let run0 = driver_run(state.empty(), bound, max_len, schedule, branch, seed)
  let #(run1, _refs) =
    run_orch_settled(
      run0,
      pool,
      RefState(anon_names: []),
      orchestration,
      max_len,
      seed,
      property_name,
      scenario_text,
    )
  retires_and_settle(run1, max_len, seed, property_name, scenario_text)
}

fn run_orch_settled(
  run: driver.Run,
  pool: List(PoolEntry),
  refs: RefState,
  steps: List(generator.Orchestration),
  max_len: Int,
  seed: Int,
  property_name: String,
  scenario_text: String,
) -> #(driver.Run, RefState) {
  case steps {
    [] -> #(run, refs)
    [step, ..rest] -> {
      let before_step =
        drive_lifecycle_to_settled(
          run,
          settle_budget(max_len),
          property_name,
          seed,
          scenario_text,
        )
      let #(after_step, refs1) =
        apply_orch_rule(
          before_step,
          pool,
          refs,
          step,
          property_name,
          seed,
          scenario_text,
        )
      let after_settle =
        drive_lifecycle_to_settled(
          after_step,
          settle_budget(max_len),
          property_name,
          seed,
          scenario_text,
        )
      run_orch_settled(
        after_settle,
        pool,
        refs1,
        rest,
        max_len,
        seed,
        property_name,
        scenario_text,
      )
    }
  }
}

fn retire_roots_then_settle(
  run: driver.Run,
  scenario: generator.Scenario,
  max_len: Int,
  seed: Int,
  property_name: String,
  scenario_text: String,
) -> driver.Run {
  let names = sorted_instance_names(driver.run_state(run))
  let retired =
    list.fold(names, run, fn(current, target) {
      case deps_of_name(scenario, target) {
        [] -> {
          let next = driver.run_apply(current, ByRule(RRetire(target)))
          let instance =
            must_get(
              driver.run_state(next),
              target,
              property_name,
              seed,
              scenario_text,
              driver.run_ctx(next).trace,
            )
          ensure(
            instance.retired,
            property_name,
            seed,
            scenario_text,
            driver.run_ctx(next).trace,
            "root retire did not set retired",
          )
          next
        }
        _ -> current
      }
    })
  drive_lifecycle_to_settled(
    retired,
    settle_budget(max_len),
    property_name,
    seed,
    scenario_text,
  )
}

fn retires_and_settle(
  run: driver.Run,
  max_len: Int,
  seed: Int,
  property_name: String,
  scenario_text: String,
) -> driver.Run {
  let retired = retire_all(run, property_name, seed, scenario_text)
  drive_lifecycle_to_settled(
    retired,
    max_int(16, fuel_for(8, max_len)),
    property_name,
    seed,
    scenario_text,
  )
}

fn unload_record_for(
  unloads: List(driver.UnloadRecord),
  target: InstanceName,
  step: Int,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> List(Undo) {
  case
    list.find(unloads, fn(record) {
      let driver.UnloadRecord(record_step, record_name, _) = record
      record_step == step && record_name == target
    })
  {
    Ok(record) -> {
      let driver.UnloadRecord(_, _, accumulator) = record
      accumulator
    }
    Error(Nil) ->
      fail(
        property_name,
        seed,
        scenario_text,
        [],
        "missing unload record for "
          <> instance_name.to_string(target)
          <> " at step "
          <> int.to_string(step),
      )
  }
}

fn compare_recovery_tables(
  run: driver.Run,
  target: InstanceName,
  begin_step: Int,
  unload_step: Int,
  check_unload_applied: Bool,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> Nil {
  let ctx = driver.run_ctx(run)
  let entries = model.replay_entries(ctx.replay)
  let unloads = driver.run_unloads(run)
  let g_u =
    unload_record_for(
      unloads,
      target,
      unload_step,
      property_name,
      seed,
      scenario_text,
    )
  let tables_b = tables_at(run, begin_step, property_name, seed, scenario_text)
  let tables_u = case check_unload_applied {
    False -> tables_at(run, unload_step - 1, property_name, seed, scenario_text)
    True -> tables_at(run, unload_step, property_name, seed, scenario_text)
  }
  let events_end = unload_step
  let events =
    collect_table_events_between(entries, unloads, begin_step, events_end)
  let names =
    sorted_union_names(dict.keys(tables_b), dict.keys(tables_u))
    |> sorted_union_names([target])
  list.each(names, fn(instance_name_value) {
    let actual_u = table_in(tables_u, instance_name_value)
    let lhs_raw = case instance_name_value == target {
      True ->
        case check_unload_applied {
          True -> actual_u
          False -> derivation.apply_undos(actual_u, g_u)
        }
      False -> actual_u
    }
    let base_b = table_in(tables_b, instance_name_value)
    let rhs_raw = case instance_name_value == target {
      True -> base_b
      False -> replay_event_table(base_b, instance_name_value, events)
    }
    ensure(
      lhs_raw == rhs_raw,
      property_name,
      seed,
      scenario_text,
      ctx.trace,
      "table mismatch for "
        <> instance_name.to_string(instance_name_value)
        <> " at episode ["
        <> int.to_string(begin_step)
        <> ","
        <> int.to_string(unload_step)
        <> "]",
    )
  })
}

fn thm68_run(scenario: generator.Scenario, seed: Int) -> driver.Run {
  let scenario_text = describe_scenario(scenario)
  let pool = build_pool(scenario, prop68, seed, scenario_text)
  run_scenario_driver(scenario, pool, generator.KernelOrder, Land, seed, prop68)
}

fn thm68_check_case(scenario: generator.Scenario, seed: Int) -> Nil {
  let scenario_text = describe_scenario(scenario)
  let run = thm68_run(scenario, seed)
  let ctx = driver.run_ctx(run)
  let closed =
    list.filter(model.episode_tracker_episodes(ctx.episodes), fn(episode) {
      let model.Episode(_, _, end_step) = episode
      case end_step {
        Some(_) -> True
        None -> False
      }
    })
  list.each(closed, fn(episode) {
    let model.Episode(target, begin_step, end_step) = episode
    case end_step {
      Some(unload_step) ->
        compare_recovery_tables(
          run,
          target,
          begin_step,
          unload_step,
          False,
          prop68,
          seed,
          scenario_text,
        )
      None -> Nil
    }
  })
  ensure(
    derivation.is_settled(driver.run_state(run)),
    prop68,
    seed,
    scenario_text,
    ctx.trace,
    "final state must be settled",
  )
}

fn thm68_has_interleaving(run: driver.Run) -> Bool {
  let ctx = driver.run_ctx(run)
  let entries = model.replay_entries(ctx.replay)
  let unloads = driver.run_unloads(run)
  let closed =
    list.filter(model.episode_tracker_episodes(ctx.episodes), fn(episode) {
      let model.Episode(_, _, end_step) = episode
      case end_step {
        Some(_) -> True
        None -> False
      }
    })
  list.any(closed, fn(episode) {
    let model.Episode(target, begin_step, end_step) = episode
    case end_step {
      Some(unload_step) -> {
        let events =
          collect_table_events_between(
            entries,
            unloads,
            begin_step,
            unload_step,
          )
        list.any(events, fn(item) {
          let #(_, event) = item
          case event {
            TableUpdate(name, _) -> name != target
            TableUnload(name, _) -> name != target
          }
        })
      }
      None -> False
    }
  })
}

pub fn prop_thm68_recovery_exact_test() {
  let gen = generator.scenario_gen()
  list.each([1, 42, 20_261_223], fn(seed) {
    let config =
      qcheck.default_config()
      |> qcheck.with_seed(qcheck.seed(seed))
      |> qcheck.with_test_count(300)
    qcheck.run(config, gen, fn(scenario) { thm68_check_case(scenario, seed) })
    let #(values, _seed_after) = qcheck.generate(gen, 300, qcheck.seed(seed))
    let interleaved_cases =
      list.fold(values, 0, fn(acc, scenario) {
        let run = thm68_run(scenario, seed)
        case thm68_has_interleaving(run) {
          True -> acc + 1
          False -> acc
        }
      })
    ensure(
      interleaved_cases > 0,
      prop68,
      seed,
      "",
      [],
      "no target episode with another instance table event; interleaved_cases="
        <> int.to_string(interleaved_cases),
    )
  })
}

fn check_non_witness_close(seed: Int) -> Nil {
  let target = name("bad")
  let bad_update = case update.new(keys(["ns/k"]), table([#("ns/k", "v")])) {
    Ok(created) -> created
    Error(_) -> panic as "fixture update failed"
  }
  let effect =
    iterator.from_fn(fn(_ctx) {
      Some(Yield(bad_update, Custom("noop"), iterator.done()))
    })
  let bad_component =
    ComponentCtor(deps: [], provides: keys(["ns/k"]), effect: effect)
  let ctx0 = ctx_for(state.empty(), 8, 8, seed)
  let #(s1, a1, ctx1) =
    step_checked(
      state.empty(),
      ByEvent(Insert(target, bad_component), Land),
      ctx0,
    )
  no_reject(a1, prop69, seed, "non-witness", ctx1.trace, "insert bad")
  let #(s2, a2, ctx2) = step_checked(s1, ByEvent(Retire(target), Land), ctx1)
  no_reject(a2, prop69, seed, "non-witness", ctx2.trace, "retire bad")
  let closed = must_get(s2, target, prop69, seed, "non-witness", ctx2.trace)
  ensure(
    case closed.state {
      Inactive -> True
      _ -> False
    },
    prop69,
    seed,
    "non-witness",
    ctx2.trace,
    "non-witness instance must close Inactive",
  )
  ensure(
    bindings.table(closed.bindings) != dict.new(),
    prop69,
    seed,
    "non-witness",
    ctx2.trace,
    "non-witness instance unexpectedly has empty table",
  )
  let before_view = equiv.state_view(s2)
  let #(s3, actions3, ctx3) = step_checked(s2, ByRule(RRemove(target)), ctx2)
  ensure(
    actions3 == [Reject(kernel_error.BindingsNotEmpty(target))],
    prop69,
    seed,
    "non-witness",
    ctx3.trace,
    "non-witness closed table must fail Remove bindings premise",
  )
  ensure(
    equiv.state_view(s3) == before_view,
    prop69,
    seed,
    "non-witness",
    ctx3.trace,
    "failed Remove changed state_view",
  )
}

pub fn prop_cor69_close_test() {
  check_non_witness_close(1)
  for_seeds(prop69, generator.scenario_gen(), fn(seed, scenario) {
    let scenario_text = describe_scenario(scenario)
    let pool = build_pool(scenario, prop69, seed, scenario_text)
    let run =
      run_scenario_driver(
        scenario,
        pool,
        generator.KernelOrder,
        Land,
        seed,
        prop69,
      )
    let ctx = driver.run_ctx(run)
    let observations = model.episode_tracker_observations(ctx.episodes)
    let closed =
      list.filter(model.episode_tracker_episodes(ctx.episodes), fn(episode) {
        let model.Episode(_, _, end_step) = episode
        case end_step {
          Some(_) -> True
          None -> False
        }
      })
    list.each(closed, fn(episode) {
      let model.Episode(target, begin_step, end_step) = episode
      case end_step {
        Some(unload_step) -> {
          case omega_at_step(observations, target, unload_step) {
            Ok(None) -> Nil
            Ok(Some(_)) ->
              fail(
                prop69,
                seed,
                scenario_text,
                ctx.trace,
                "closed episode target is not Inactive (omega not discarded)",
              )
            Error(Nil) ->
              fail(
                prop69,
                seed,
                scenario_text,
                ctx.trace,
                "missing observation for closed episode target",
              )
          }
          let closed_table =
            table_in(
              tables_at(run, unload_step, prop69, seed, scenario_text),
              target,
            )
          ensure(
            closed_table == dict.new(),
            prop69,
            seed,
            scenario_text,
            ctx.trace,
            "closed witness episode has non-empty bindings table",
          )
          compare_recovery_tables(
            run,
            target,
            begin_step,
            unload_step,
            True,
            prop69,
            seed,
            scenario_text,
          )
        }
        None -> Nil
      }
    })
    ensure(
      derivation.is_settled(driver.run_state(run)),
      prop69,
      seed,
      scenario_text,
      ctx.trace,
      "final state must be settled",
    )
  })
}

// ---- Property 3: Thm 68 raise at k ----

fn script_expected(
  script_value: generator.Script,
  provides: List(ServiceKey),
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> #(Table, List(Undo)) {
  case generator.script_steps(script_value, provides) {
    Ok(steps) -> {
      let expected_table =
        list.fold(steps, dict.new(), fn(_acc, pair) {
          let #(recorded, _) = pair
          update.table(recorded)
        })
      let undos =
        list.map(steps, fn(pair) {
          let #(_, undo) = pair
          undo
        })
      #(expected_table, list.reverse(undos))
    }
    Error(error) ->
      fail(
        property_name,
        seed,
        scenario_text,
        [],
        "script_steps failed: " <> describe_build_error(error),
      )
  }
}

pub fn prop_thm68_raise_at_k_test() {
  for_seeds(prop68_raise, generator.raise_script_gen(), fn(seed, script_base) {
    let generator.Script(edits, generated_raise_at, reason) = script_base
    let scenario_text = describe_script(script_base)
    ensure(
      case generated_raise_at {
        Some(at) -> at >= 0 && at <= list.length(edits)
        None -> False
      },
      prop68_raise,
      seed,
      scenario_text,
      [],
      "raise_script_gen produced invalid raise_at",
    )
    each_index(0, list.length(edits), fn(k) {
      let script_value =
        generator.Script(edits: edits, raise_at: Some(k), reason: reason)
      let spec =
        generator.ComponentSpec(
          name: "r",
          deps: [],
          provides: ["ns/k0"],
          script: script_value,
        )
      let #(r_name, r_comp) =
        component_of_spec(spec, prop68_raise, seed, scenario_text, [])
      let max_len = list.length(edits)
      let run0 =
        driver_run(state.empty(), 1, max_len, generator.KernelOrder, Land, seed)
      let run1 = driver.run_apply(run0, ByRule(RInsert(r_name, r_comp)))
      let failed_run =
        drive_until_failed(run1, r_name, max_len, seed, scenario_text)
      let failed_state = driver.run_state(failed_run)
      let failed =
        must_get(
          failed_state,
          r_name,
          prop68_raise,
          seed,
          scenario_text,
          driver.run_ctx(failed_run).trace,
        )
      ensure(
        failed.outcome == Some(reason),
        prop68_raise,
        seed,
        scenario_text,
        driver.run_ctx(failed_run).trace,
        "outcome mismatch after raise",
      )
      let #(expected_table, expected_undo_stack) =
        script_expected(
          script_value,
          [key("ns/k0")],
          prop68_raise,
          seed,
          scenario_text,
        )
      case failed.state {
        Unloading(accumulator, omega) -> {
          ensure(
            bindings.table(failed.bindings) == expected_table,
            prop68_raise,
            seed,
            scenario_text,
            driver.run_ctx(failed_run).trace,
            "failed iteration entered bindings (table mismatch)",
          )
          ensure(
            accumulator == expected_undo_stack,
            prop68_raise,
            seed,
            scenario_text,
            driver.run_ctx(failed_run).trace,
            "failed iteration entered accumulator",
          )
          ensure(
            omega == dict.new(),
            prop68_raise,
            seed,
            scenario_text,
            driver.run_ctx(failed_run).trace,
            "omega mismatch for empty deps resolution",
          )
        }
        _ ->
          fail(
            prop68_raise,
            seed,
            scenario_text,
            driver.run_ctx(failed_run).trace,
            "failed instance must be Unloading",
          )
      }
      ensure(
        invariant.violations(failed_state) == [],
        prop68_raise,
        seed,
        scenario_text,
        driver.run_ctx(failed_run).trace,
        "failed state not well-formed",
      )
      let unload_move = case driver.next_lifecycle_move(failed_run) {
        Some(move) -> move
        None ->
          fail(
            prop68_raise,
            seed,
            scenario_text,
            driver.run_ctx(failed_run).trace,
            "no unload move after failure",
          )
      }
      let closed = driver.run_apply(failed_run, unload_move)
      let closed_state = driver.run_state(closed)
      let closed_r =
        must_get(
          closed_state,
          r_name,
          prop68_raise,
          seed,
          scenario_text,
          driver.run_ctx(closed).trace,
        )
      ensure(
        case closed_r.state {
          Inactive -> True
          _ -> False
        },
        prop68_raise,
        seed,
        scenario_text,
        driver.run_ctx(closed).trace,
        "closed instance must be Inactive",
      )
      ensure(
        closed_r.outcome == Some(reason),
        prop68_raise,
        seed,
        scenario_text,
        driver.run_ctx(closed).trace,
        "closed outcome lost",
      )
      ensure(
        bindings.table(closed_r.bindings) == dict.new(),
        prop68_raise,
        seed,
        scenario_text,
        driver.run_ctx(closed).trace,
        "closed witness table not empty",
      )
      ensure(
        derivation.is_settled(closed_state),
        prop68_raise,
        seed,
        scenario_text,
        driver.run_ctx(closed).trace,
        "closed state not settled",
      )
      let unload_records = driver.run_unloads(closed)
      let g_from_unload = case unload_records {
        [driver.UnloadRecord(_, record_name, accumulator), ..] ->
          case record_name == r_name {
            True -> accumulator
            False -> []
          }
        _ -> []
      }
      ensure(
        g_from_unload == expected_undo_stack,
        prop68_raise,
        seed,
        scenario_text,
        driver.run_ctx(closed).trace,
        "unload accumulator mismatch",
      )
      let entries = model.replay_entries(driver.run_ctx(closed).replay)
      let replayed = model.replay_tables(dict.new(), entries)
      let replayed_table = table_in(replayed, r_name)
      ensure(
        replayed_table == expected_table,
        prop68_raise,
        seed,
        scenario_text,
        driver.run_ctx(closed).trace,
        "baseline replay table mismatch",
      )
      ensure(
        derivation.apply_undos(replayed_table, g_from_unload) == dict.new(),
        prop68_raise,
        seed,
        scenario_text,
        driver.run_ctx(closed).trace,
        "replay undo closure mismatch",
      )
      case model.episodes_of(driver.run_ctx(closed).episodes, r_name) {
        [episode] -> {
          let model.Episode(_, _, end_step) = episode
          ensure(
            end_step != None,
            prop68_raise,
            seed,
            scenario_text,
            driver.run_ctx(closed).trace,
            "episode not closed",
          )
        }
        _ ->
          fail(
            prop68_raise,
            seed,
            scenario_text,
            driver.run_ctx(closed).trace,
            "expected exactly one episode for raise target",
          )
      }
    })
  })
}

fn drive_until_failed(
  run: driver.Run,
  target: InstanceName,
  max_len: Int,
  seed: Int,
  scenario_text: String,
) -> driver.Run {
  let instance =
    must_get(
      driver.run_state(run),
      target,
      prop68_raise,
      seed,
      scenario_text,
      driver.run_ctx(run).trace,
    )
  case instance.outcome {
    Some(_) ->
      case instance.state {
        Unloading(_, _) -> run
        _ ->
          fail(
            prop68_raise,
            seed,
            scenario_text,
            driver.run_ctx(run).trace,
            "failed instance not Unloading",
          )
      }
    None -> {
      let limit = max_int(16, fuel_for(4, max_len))
      drive_until_failed_loop(run, target, limit, seed, scenario_text)
    }
  }
}

fn drive_until_failed_loop(
  run: driver.Run,
  target: InstanceName,
  remaining: Int,
  seed: Int,
  scenario_text: String,
) -> driver.Run {
  let instance =
    must_get(
      driver.run_state(run),
      target,
      prop68_raise,
      seed,
      scenario_text,
      driver.run_ctx(run).trace,
    )
  case instance.outcome {
    Some(_) ->
      case instance.state {
        Unloading(_, _) -> run
        _ ->
          fail(
            prop68_raise,
            seed,
            scenario_text,
            driver.run_ctx(run).trace,
            "failed instance not Unloading",
          )
      }
    None ->
      case remaining <= 0 {
        True ->
          fail(
            prop68_raise,
            seed,
            scenario_text,
            driver.run_ctx(run).trace,
            "failure not reached within limit",
          )
        False ->
          case driver.next_lifecycle_move(run) {
            None ->
              fail(
                prop68_raise,
                seed,
                scenario_text,
                driver.run_ctx(run).trace,
                "no lifecycle move while waiting for failure",
              )
            Some(move) ->
              drive_until_failed_loop(
                driver.run_apply(run, move),
                target,
                remaining - 1,
                seed,
                scenario_text,
              )
          }
      }
  }
}

// ---- Property 5: Thm 70 ordering ----

fn target_at_begin(
  observations: List(model.StepObservation),
  target: InstanceName,
  step: Int,
) -> Option(Resolution) {
  case
    list.find(observations, fn(obs) {
      let model.StepObservation(obs_step, obs_name, _, _) = obs
      obs_step == step && obs_name == target
    })
  {
    Ok(obs) -> {
      let model.StepObservation(_, _, _, omega) = obs
      omega
    }
    Error(Nil) -> None
  }
}

fn deps_of_name(
  scenario: generator.Scenario,
  target: InstanceName,
) -> List(ServiceKey) {
  let generator.Scenario(components, orchestration, _) = scenario
  let raw = instance_name.to_string(target)
  case string.starts_with(raw, "$") {
    False -> {
      let found =
        list.find(components, fn(spec) {
          let generator.ComponentSpec(spec_name, _, _, _) = spec
          spec_name == raw
        })
      case found {
        Ok(spec) -> {
          let generator.ComponentSpec(_, deps, _, _) = spec
          keys(deps)
        }
        Error(Nil) -> []
      }
    }
    True -> {
      let index_text = string.drop_start(raw, 1)
      let anon_specs =
        list.filter_map(orchestration, fn(step) {
          case step {
            generator.InsertAnon(spec) -> Ok(spec)
            _ -> Error(Nil)
          }
        })
      let index = case int.parse(index_text) {
        Ok(parsed) -> parsed
        Error(_) -> -1
      }
      case list_at(anon_specs, index) {
        Ok(spec) -> {
          let found =
            list.find(components, fn(item) {
              let generator.ComponentSpec(spec_name, _, _, _) = item
              spec_name == spec
            })
          case found {
            Ok(item) -> {
              let generator.ComponentSpec(_, deps, _, _) = item
              keys(deps)
            }
            Error(Nil) -> []
          }
        }
        Error(Nil) -> []
      }
    }
  }
}

fn observations_of_target(
  observations: List(model.StepObservation),
  target: InstanceName,
) -> List(model.StepObservation) {
  list.filter(observations, fn(obs) {
    let model.StepObservation(_, obs_name, _, _) = obs
    obs_name == target
  })
}

fn observation_steps_installed(
  observations: List(model.StepObservation),
  target: InstanceName,
  begin_step: Int,
  end_step: Option(Int),
) -> List(Int) {
  list.filter_map(observations_of_target(observations, target), fn(obs) {
    let model.StepObservation(step, _, _, omega) = obs
    let in_range = case end_step {
      Some(finish) -> step >= begin_step && step < finish
      None -> step >= begin_step
    }
    case in_range {
      True ->
        case omega {
          Some(_) -> Ok(step)
          None -> Error(Nil)
        }
      False -> Error(Nil)
    }
  })
}

fn find_provider_episode(
  episodes: List(model.Episode),
  provider: InstanceName,
  step: Int,
) -> Result(model.Episode, Nil) {
  list.find(episodes, fn(episode) {
    let model.Episode(ep_name, ep_begin, ep_end) = episode
    case ep_name == provider && ep_begin <= step {
      False -> False
      True ->
        case ep_end {
          Some(finish) -> step <= finish
          None -> True
        }
    }
  })
}

fn provider_episode_containing(
  episodes: List(model.Episode),
  provider: InstanceName,
  step: Int,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> model.Episode {
  case find_provider_episode(episodes, provider, step) {
    Ok(episode) -> episode
    Error(Nil) ->
      fail(
        property_name,
        seed,
        scenario_text,
        [],
        "no provider episode contains step "
          <> int.to_string(step)
          <> " for "
          <> instance_name.to_string(provider),
      )
  }
}

fn run_thm70_scenario(scenario: generator.Scenario, seed: Int) -> driver.Run {
  let scenario_text = describe_scenario(scenario)
  let pool = build_pool(scenario, prop70, seed, scenario_text)
  let generator.Scenario(_, orchestration, max_len) = scenario
  let bound = instance_bound(scenario)
  let run0 =
    driver_run(state.empty(), bound, max_len, generator.KernelOrder, Land, seed)
  let #(run1, _refs) =
    run_orch_settled(
      run0,
      pool,
      RefState(anon_names: []),
      orchestration,
      max_len,
      seed,
      prop70,
      scenario_text,
    )
  retire_roots_then_settle(run1, scenario, max_len, seed, prop70, scenario_text)
}

fn thm70_check_case(scenario: generator.Scenario, seed: Int) -> Nil {
  let scenario_text = describe_scenario(scenario)
  let run = run_thm70_scenario(scenario, seed)
  let ctx = driver.run_ctx(run)
  let episodes = model.episode_tracker_episodes(ctx.episodes)
  let observations = model.episode_tracker_observations(ctx.episodes)
  list.each(episodes, fn(consumer_episode) {
    let model.Episode(consumer, begin_step, end_step) = consumer_episode
    case deps_of_name(scenario, consumer) {
      [] -> Nil
      deps -> {
        let omega = case target_at_begin(observations, consumer, begin_step) {
          Some(omega) -> omega
          None ->
            fail(
              prop70,
              seed,
              scenario_text,
              ctx.trace,
              "consumer episode begin observation missing omega",
            )
        }
        let installed_steps =
          observation_steps_installed(
            observations,
            consumer,
            begin_step,
            end_step,
          )
        ensure(
          installed_steps != [],
          prop70,
          seed,
          scenario_text,
          ctx.trace,
          "consumer episode has no installed observations",
        )
        list.each(deps, fn(k) {
          let provider = case dict.get(omega, k) {
            Ok(provider) -> provider
            Error(Nil) ->
              fail(
                prop70,
                seed,
                scenario_text,
                ctx.trace,
                "consumer omega lacks dependency key "
                  <> service_key.to_string(k),
              )
          }
          ensure(
            provider != consumer,
            prop70,
            seed,
            scenario_text,
            ctx.trace,
            "consumer resolves dependency to itself",
          )
          let provider_episode =
            provider_episode_containing(
              episodes,
              provider,
              begin_step,
              prop70,
              seed,
              scenario_text,
            )
          let model.Episode(_, provider_begin, provider_end) = provider_episode
          ensure(
            provider_begin < begin_step,
            prop70,
            seed,
            scenario_text,
            ctx.trace,
            "provider episode does not begin before consumer episode",
          )
          case provider_end {
            Some(provider_finish) ->
              case end_step {
                Some(consumer_finish) ->
                  ensure(
                    consumer_finish < provider_finish,
                    prop70,
                    seed,
                    scenario_text,
                    ctx.trace,
                    "provider episode closes before consumer episode",
                  )
                None ->
                  fail(
                    prop70,
                    seed,
                    scenario_text,
                    ctx.trace,
                    "provider episode closed while consumer episode open",
                  )
              }
            None -> Nil
          }
          let provider_table_at_begin =
            table_in(
              tables_at(run, begin_step, prop70, seed, scenario_text),
              provider,
            )
          list.each(installed_steps, fn(t) {
            case target_at_begin(observations, consumer, t) {
              None ->
                fail(
                  prop70,
                  seed,
                  scenario_text,
                  ctx.trace,
                  "installed consumer observation missing omega",
                )
              Some(observed) ->
                ensure(
                  dict.get(observed, k) == Ok(provider),
                  prop70,
                  seed,
                  scenario_text,
                  ctx.trace,
                  "consumer omega changed within episode",
                )
            }
            let provider_table =
              table_in(tables_at(run, t, prop70, seed, scenario_text), provider)
            ensure(
              dict.has_key(provider_table, k),
              prop70,
              seed,
              scenario_text,
              ctx.trace,
              "provider table lacks dependency key during consumer episode",
            )
            ensure(
              provider_table == provider_table_at_begin,
              prop70,
              seed,
              scenario_text,
              ctx.trace,
              "provider table changed during consumer episode",
            )
          })
        })
      }
    }
  })
}

fn thm70_has_nesting(run: driver.Run, scenario: generator.Scenario) -> Bool {
  let ctx = driver.run_ctx(run)
  let episodes = model.episode_tracker_episodes(ctx.episodes)
  let observations = model.episode_tracker_observations(ctx.episodes)
  list.any(episodes, fn(consumer_episode) {
    let model.Episode(consumer, begin_step, end_step) = consumer_episode
    case end_step {
      Some(consumer_finish) ->
        case target_at_begin(observations, consumer, begin_step) {
          None -> False
          Some(omega) ->
            list.any(deps_of_name(scenario, consumer), fn(k) {
              case dict.get(omega, k) {
                Ok(provider) ->
                  provider != consumer
                  && case
                    find_provider_episode(episodes, provider, begin_step)
                  {
                    Ok(provider_episode) -> {
                      let model.Episode(_, provider_begin, provider_end) =
                        provider_episode
                      case provider_end {
                        Some(provider_finish) ->
                          provider_begin < begin_step
                          && consumer_finish < provider_finish
                        None -> False
                      }
                    }
                    Error(Nil) -> False
                  }
                Error(Nil) -> False
              }
            })
        }
      None -> False
    }
  })
}

pub fn prop_thm70_ordering_test() {
  let gen = generator.scenario_gen()
  list.each([1, 42, 20_261_223], fn(seed) {
    let config =
      qcheck.default_config()
      |> qcheck.with_seed(qcheck.seed(seed))
      |> qcheck.with_test_count(300)
    qcheck.run(config, gen, fn(scenario) { thm70_check_case(scenario, seed) })
    let #(values, _seed_after) = qcheck.generate(gen, 300, qcheck.seed(seed))
    let nested_cases =
      list.fold(values, 0, fn(acc, scenario) {
        let run = run_thm70_scenario(scenario, seed)
        case thm70_has_nesting(run, scenario) {
          True -> acc + 1
          False -> acc
        }
      })
    ensure(
      nested_cases > 0,
      prop70,
      seed,
      "",
      [],
      "no consumer episode nested in provider episode; nested_cases="
        <> int.to_string(nested_cases),
    )
  })
}

// ---- Property 6: Thm 71 resolution coherence ----

fn lifecycle_of(s: state.State, target: InstanceName) -> Option(Lifecycle) {
  case state.lookup(s, target) {
    Ok(instance) -> Some(instance.state)
    Error(_) -> None
  }
}

fn check_move_coherence(
  before: state.State,
  after: state.State,
  move: Move,
  branch: DivertBranch,
  property_name: String,
  seed: Int,
  scenario_text: String,
  trace: List(String),
) -> Nil {
  case move {
    ByRule(RAdvance(target, _, _, _)) ->
      case lifecycle_of(before, target) {
        Some(Reloading(_, _, omega)) -> {
          let expected = case derivation.expected_resolution(before, target) {
            Ok(Some(target_resolution)) -> Some(target_resolution)
            _ -> None
          }
          ensure(
            case expected {
              Some(target_resolution) ->
                derivation.same_resolution(target_resolution, omega)
              None -> False
            },
            property_name,
            seed,
            scenario_text,
            trace,
            "advance expected_resolution differs from omega",
          )
        }
        _ ->
          fail(
            property_name,
            seed,
            scenario_text,
            trace,
            "advance on non-Reloading instance",
          )
      }
    ByRule(RFinish(target)) ->
      case lifecycle_of(before, target) {
        Some(Reloading(_, _, omega)) -> {
          let expected = case derivation.expected_resolution(before, target) {
            Ok(Some(target_resolution)) -> Some(target_resolution)
            _ -> None
          }
          ensure(
            case expected {
              Some(target_resolution) ->
                derivation.same_resolution(target_resolution, omega)
              None -> False
            },
            property_name,
            seed,
            scenario_text,
            trace,
            "finish expected_resolution differs from omega",
          )
          case lifecycle_of(after, target) {
            Some(Active(_, after_omega)) ->
              ensure(
                derivation.same_resolution(after_omega, omega),
                property_name,
                seed,
                scenario_text,
                trace,
                "finish changed omega",
              )
            _ ->
              fail(
                property_name,
                seed,
                scenario_text,
                trace,
                "finish did not lead to Active",
              )
          }
        }
        _ ->
          fail(
            property_name,
            seed,
            scenario_text,
            trace,
            "finish on non-Reloading instance",
          )
      }
    ByRule(RDivert(target, landed)) -> {
      ensure(
        case branch {
          Land -> True
          Abort -> False
        },
        property_name,
        seed,
        scenario_text,
        trace,
        "RDivert emitted under Abort branch",
      )
      case lifecycle_of(before, target) {
        Some(Reloading(_, accumulator, omega)) -> {
          let differs = case derivation.expected_resolution(before, target) {
            Ok(Some(target_resolution)) ->
              !derivation.same_resolution(target_resolution, omega)
            _ -> True
          }
          ensure(
            differs,
            property_name,
            seed,
            scenario_text,
            trace,
            "divert while expected_resolution equals omega",
          )
          case lifecycle_of(after, target) {
            Some(Unloading(after_accumulator, after_omega)) -> {
              ensure(
                derivation.same_resolution(after_omega, omega),
                property_name,
                seed,
                scenario_text,
                trace,
                "divert changed omega",
              )
              case landed {
                None ->
                  ensure(
                    after_accumulator == accumulator,
                    property_name,
                    seed,
                    scenario_text,
                    trace,
                    "divert without step changed accumulator",
                  )
                Some(#(recorded, undo)) -> {
                  let instance =
                    must_get(
                      after,
                      target,
                      property_name,
                      seed,
                      scenario_text,
                      trace,
                    )
                  ensure(
                    bindings.table(instance.bindings) == update.table(recorded),
                    property_name,
                    seed,
                    scenario_text,
                    trace,
                    "landing divert did not apply update table",
                  )
                  ensure(
                    after_accumulator == [undo, ..accumulator],
                    property_name,
                    seed,
                    scenario_text,
                    trace,
                    "landing divert did not stack undo",
                  )
                }
              }
            }
            _ ->
              fail(
                property_name,
                seed,
                scenario_text,
                trace,
                "divert did not lead to Unloading",
              )
          }
        }
        _ ->
          fail(
            property_name,
            seed,
            scenario_text,
            trace,
            "divert on non-Reloading instance",
          )
      }
    }
    ByRule(RDivertWithoutStep(target)) -> {
      ensure(
        case branch {
          Abort -> True
          Land -> False
        },
        property_name,
        seed,
        scenario_text,
        trace,
        "RDivertWithoutStep emitted under Land branch",
      )
      case lifecycle_of(before, target) {
        Some(Reloading(_, accumulator, omega)) -> {
          let differs = case derivation.expected_resolution(before, target) {
            Ok(Some(target_resolution)) ->
              !derivation.same_resolution(target_resolution, omega)
            _ -> True
          }
          ensure(
            differs,
            property_name,
            seed,
            scenario_text,
            trace,
            "divert_without_step while expected_resolution equals omega",
          )
          case lifecycle_of(after, target) {
            Some(Unloading(after_accumulator, after_omega)) -> {
              ensure(
                derivation.same_resolution(after_omega, omega),
                property_name,
                seed,
                scenario_text,
                trace,
                "divert_without_step changed omega",
              )
              ensure(
                after_accumulator == accumulator,
                property_name,
                seed,
                scenario_text,
                trace,
                "divert_without_step changed accumulator",
              )
              let before_instance =
                must_get(
                  before,
                  target,
                  property_name,
                  seed,
                  scenario_text,
                  trace,
                )
              let after_instance =
                must_get(
                  after,
                  target,
                  property_name,
                  seed,
                  scenario_text,
                  trace,
                )
              ensure(
                bindings.table(after_instance.bindings)
                  == bindings.table(before_instance.bindings),
                property_name,
                seed,
                scenario_text,
                trace,
                "divert_without_step changed bindings",
              )
              ensure(
                after_instance.outcome == before_instance.outcome,
                property_name,
                seed,
                scenario_text,
                trace,
                "divert_without_step changed outcome",
              )
            }
            _ ->
              fail(
                property_name,
                seed,
                scenario_text,
                trace,
                "divert_without_step did not lead to Unloading",
              )
          }
        }
        _ ->
          fail(
            property_name,
            seed,
            scenario_text,
            trace,
            "divert_without_step on non-Reloading instance",
          )
      }
    }
    ByRule(RFail(target, _)) -> {
      let _ = target
      fail(
        property_name,
        seed,
        scenario_text,
        trace,
        "unexpected fail rule on non-raising scenario",
      )
    }
    ByRule(RBegin(target)) ->
      case lifecycle_of(after, target) {
        Some(Reloading(_, _, omega)) -> {
          let expected = case derivation.expected_resolution(before, target) {
            Ok(Some(target_resolution)) -> Some(target_resolution)
            _ -> None
          }
          ensure(
            case expected {
              Some(target_resolution) ->
                derivation.same_resolution(target_resolution, omega)
              None -> False
            },
            property_name,
            seed,
            scenario_text,
            trace,
            "begin omega differs from expected_resolution",
          )
        }
        _ ->
          fail(
            property_name,
            seed,
            scenario_text,
            trace,
            "begin did not enter Reloading",
          )
      }
    _ -> Nil
  }
  verify_reloading_exit(
    before,
    after,
    move,
    property_name,
    seed,
    scenario_text,
    trace,
  )
}

fn verify_reloading_exit(
  before: state.State,
  after: state.State,
  move: Move,
  property_name: String,
  seed: Int,
  scenario_text: String,
  trace: List(String),
) -> Nil {
  list.each(sorted_instance_names(before), fn(target) {
    case lifecycle_of(before, target), lifecycle_of(after, target) {
      Some(Reloading(_, _, _)), Some(Reloading(_, _, _)) -> Nil
      Some(Reloading(_, _, omega)), Some(Active(_, after_omega)) -> {
        ensure(
          case move {
            ByRule(RFinish(moved)) -> moved == target
            _ -> False
          },
          property_name,
          seed,
          scenario_text,
          trace,
          "Reloading left for Active by rule other than finish",
        )
        ensure(
          derivation.same_resolution(omega, after_omega),
          property_name,
          seed,
          scenario_text,
          trace,
          "Reloading exit to Active changed omega",
        )
      }
      Some(Reloading(_, _, _)), Some(Unloading(_, _)) ->
        ensure(
          case move {
            ByRule(RDivert(moved, _)) -> moved == target
            ByRule(RDivertWithoutStep(moved)) -> moved == target
            _ -> False
          },
          property_name,
          seed,
          scenario_text,
          trace,
          "Reloading left for Unloading by rule other than divert",
        )
      Some(Reloading(_, _, _)), _ ->
        fail(
          property_name,
          seed,
          scenario_text,
          trace,
          "Reloading left for an unexpected lifecycle",
        )
      _, _ -> Nil
    }
  })
}

fn drive_coherence(
  run: driver.Run,
  remaining: Int,
  branch: DivertBranch,
  seed: Int,
  scenario_text: String,
) -> driver.Run {
  case remaining <= 0 {
    True -> run
    False ->
      case driver.next_lifecycle_move(run) {
        None -> run
        Some(move) -> {
          let before = driver.run_state(run)
          let next_run = driver.run_apply(run, move)
          check_move_coherence(
            before,
            driver.run_state(next_run),
            move,
            branch,
            prop71,
            seed,
            scenario_text,
            driver.run_ctx(next_run).trace,
          )
          drive_coherence(next_run, remaining - 1, branch, seed, scenario_text)
        }
      }
  }
}

fn drive_coherence_to_settled(
  run: driver.Run,
  remaining: Int,
  branch: DivertBranch,
  seed: Int,
  scenario_text: String,
) -> driver.Run {
  case derivation.is_settled(driver.run_state(run)) {
    True -> run
    False ->
      case remaining <= 0 {
        True ->
          fail(
            prop71,
            seed,
            scenario_text,
            driver.run_ctx(run).trace,
            "coherence settle limit exceeded",
          )
        False ->
          case driver.next_lifecycle_move(run) {
            None ->
              fail(
                prop71,
                seed,
                scenario_text,
                driver.run_ctx(run).trace,
                "not settled but no lifecycle move",
              )
            Some(move) -> {
              let before = driver.run_state(run)
              let next_run = driver.run_apply(run, move)
              check_move_coherence(
                before,
                driver.run_state(next_run),
                move,
                branch,
                prop71,
                seed,
                scenario_text,
                driver.run_ctx(next_run).trace,
              )
              drive_coherence_to_settled(
                next_run,
                remaining - 1,
                branch,
                seed,
                scenario_text,
              )
            }
          }
      }
  }
}

fn run_coherence_scenario(
  scenario: generator.Scenario,
  pool: List(PoolEntry),
  branch: DivertBranch,
  seed: Int,
) -> driver.Run {
  let scenario_text = describe_scenario(scenario)
  let generator.Scenario(_, orchestration, max_len) = scenario
  let bound = instance_bound(scenario)
  let run0 =
    driver_run(
      state.empty(),
      bound,
      max_len,
      generator.KernelOrder,
      branch,
      seed,
    )
  let #(run1, _refs) =
    coherence_orch_loop(
      run0,
      pool,
      RefState(anon_names: []),
      orchestration,
      branch,
      max_len,
      seed,
      scenario_text,
    )
  let retired = retire_all(run1, prop71, seed, scenario_text)
  drive_coherence_to_settled(
    retired,
    max_int(16, fuel_for(8, max_len)),
    branch,
    seed,
    scenario_text,
  )
}

fn coherence_orch_loop(
  run: driver.Run,
  pool: List(PoolEntry),
  refs: RefState,
  steps: List(generator.Orchestration),
  branch: DivertBranch,
  max_len: Int,
  seed: Int,
  scenario_text: String,
) -> #(driver.Run, RefState) {
  case steps {
    [] -> #(run, refs)
    [step, ..rest] -> {
      let before_step = case step {
        generator.RemoveSpec(_) ->
          drive_coherence_to_settled(
            run,
            max_int(16, fuel_for(8, max_len)),
            branch,
            seed,
            scenario_text,
          )
        _ -> drive_coherence(run, 1, branch, seed, scenario_text)
      }
      let #(after_step, refs1) =
        apply_orch_rule(
          before_step,
          pool,
          refs,
          step,
          prop71,
          seed,
          scenario_text,
        )
      let after_one =
        drive_coherence(after_step, 1, branch, seed, scenario_text)
      coherence_orch_loop(
        after_one,
        pool,
        refs1,
        rest,
        branch,
        max_len,
        seed,
        scenario_text,
      )
    }
  }
}

fn sentinel_component(
  sentinel: generator.Sentinel,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> Component {
  case generator.sentinel_iterator(sentinel, ["ns/out"]) {
    Ok(effect) ->
      ComponentCtor(
        deps: keys(["ns/k0"]),
        provides: keys(["ns/out"]),
        effect: effect,
      )
    Error(error) ->
      fail(
        property_name,
        seed,
        scenario_text,
        [],
        "sentinel_iterator failed: " <> describe_build_error(error),
      )
  }
}

fn check_sentinel_divert(sentinel: generator.Sentinel, seed: Int) -> Nil {
  let scenario_text = "sentinel=" <> describe_sentinel(sentinel)
  let prov_spec =
    generator.ComponentSpec(
      name: "prov",
      deps: [],
      provides: ["ns/k0"],
      script: generator.Script(
        edits: [generator.Put("ns/k0", "pv")],
        raise_at: None,
        reason: "",
      ),
    )
  let #(prov_name, prov_comp) =
    component_of_spec(prov_spec, prop71, seed, scenario_text, [])
  let cons_name = name("cons")
  let cons_comp = sentinel_component(sentinel, prop71, seed, scenario_text)
  list.each([Land, Abort], fn(branch) {
    let branch_text = case branch {
      Land -> "Land"
      Abort -> "Abort"
    }
    let full_text = scenario_text <> " branch=" <> branch_text
    let run0 =
      driver_run(state.empty(), 2, 1, generator.KernelOrder, branch, seed)
    let run1 = driver.run_apply(run0, ByRule(RInsert(prov_name, prov_comp)))
    let run2 = drive_lifecycle_to_settled(run1, 16, prop71, seed, full_text)
    ensure(
      case
        must_get(
          driver.run_state(run2),
          prov_name,
          prop71,
          seed,
          full_text,
          driver.run_ctx(run2).trace,
        ).state
      {
        Active(_, _) -> True
        _ -> False
      },
      prop71,
      seed,
      full_text,
      driver.run_ctx(run2).trace,
      "provider not Active after settle",
    )
    let run3 = driver.run_apply(run2, ByRule(RInsert(cons_name, cons_comp)))
    let run4 = case driver.next_lifecycle_move(run3) {
      Some(ByRule(RBegin(target))) -> {
        ensure(
          target == cons_name,
          prop71,
          seed,
          full_text,
          driver.run_ctx(run3).trace,
          "expected begin for sentinel consumer",
        )
        driver.run_apply(run3, ByRule(RBegin(target)))
      }
      _ ->
        fail(
          prop71,
          seed,
          full_text,
          driver.run_ctx(run3).trace,
          "expected RBegin for sentinel consumer",
        )
    }
    let run5 = driver.run_apply(run4, ByRule(RRetire(prov_name)))
    let run6 = case driver.next_lifecycle_move(run5) {
      Some(ByRule(RLeave(target))) -> {
        ensure(
          target == prov_name,
          prop71,
          seed,
          full_text,
          driver.run_ctx(run5).trace,
          "expected leave for retired provider",
        )
        driver.run_apply(run5, ByRule(RLeave(target)))
      }
      _ ->
        fail(
          prop71,
          seed,
          full_text,
          driver.run_ctx(run5).trace,
          "expected RLeave for retired provider",
        )
    }
    let before_cons =
      must_get(
        driver.run_state(run6),
        cons_name,
        prop71,
        seed,
        full_text,
        driver.run_ctx(run6).trace,
      )
    let before_table = bindings.table(before_cons.bindings)
    let before_outcome = before_cons.outcome
    let before_accumulator = case before_cons.state {
      Reloading(_, accumulator, _) -> accumulator
      _ ->
        fail(
          prop71,
          seed,
          full_text,
          driver.run_ctx(run6).trace,
          "sentinel consumer not Reloading before divert",
        )
    }
    let omega_before = case before_cons.state {
      Reloading(_, _, omega) -> omega
      _ -> dict.new()
    }
    let divert_move = case driver.next_lifecycle_move(run6) {
      Some(move) -> move
      None ->
        fail(
          prop71,
          seed,
          full_text,
          driver.run_ctx(run6).trace,
          "expected divert move for sentinel consumer",
        )
    }
    case branch {
      Abort -> {
        case divert_move {
          ByRule(RDivertWithoutStep(target)) ->
            ensure(
              target == cons_name,
              prop71,
              seed,
              full_text,
              driver.run_ctx(run6).trace,
              "unexpected abort divert target",
            )
          _ ->
            fail(
              prop71,
              seed,
              full_text,
              driver.run_ctx(run6).trace,
              "Abort must yield RDivertWithoutStep",
            )
        }
        let disposed = driver.run_apply(run6, divert_move)
        let cons =
          must_get(
            driver.run_state(disposed),
            cons_name,
            prop71,
            seed,
            full_text,
            driver.run_ctx(disposed).trace,
          )
        ensure(
          cons.outcome == before_outcome,
          prop71,
          seed,
          full_text,
          driver.run_ctx(disposed).trace,
          "Abort called sentinel next (outcome changed)",
        )
        ensure(
          bindings.table(cons.bindings) == before_table,
          prop71,
          seed,
          full_text,
          driver.run_ctx(disposed).trace,
          "Abort applied sentinel update",
        )
        case cons.state {
          Unloading(accumulator, omega) -> {
            ensure(
              accumulator == before_accumulator,
              prop71,
              seed,
              full_text,
              driver.run_ctx(disposed).trace,
              "Abort changed accumulator",
            )
            ensure(
              derivation.same_resolution(omega, omega_before),
              prop71,
              seed,
              full_text,
              driver.run_ctx(disposed).trace,
              "Abort changed omega",
            )
          }
          _ ->
            fail(
              prop71,
              seed,
              full_text,
              driver.run_ctx(disposed).trace,
              "Abort divert did not lead to Unloading",
            )
        }
      }
      Land -> {
        let applied = driver.run_apply(run6, divert_move)
        let cons =
          must_get(
            driver.run_state(applied),
            cons_name,
            prop71,
            seed,
            full_text,
            driver.run_ctx(applied).trace,
          )
        case sentinel {
          generator.SentinelYield(raw_key, raw_value) -> {
            ensure(
              cons.outcome == before_outcome,
              prop71,
              seed,
              full_text,
              driver.run_ctx(applied).trace,
              "Land sentinel yield changed outcome",
            )
            ensure(
              bindings.table(cons.bindings) == table([#(raw_key, raw_value)]),
              prop71,
              seed,
              full_text,
              driver.run_ctx(applied).trace,
              "Land did not apply sentinel update",
            )
            case cons.state {
              Unloading(accumulator, omega) -> {
                ensure(
                  accumulator == [Withdraw(key(raw_key)), ..before_accumulator],
                  prop71,
                  seed,
                  full_text,
                  driver.run_ctx(applied).trace,
                  "Land did not stack sentinel undo",
                )
                ensure(
                  derivation.same_resolution(omega, omega_before),
                  prop71,
                  seed,
                  full_text,
                  driver.run_ctx(applied).trace,
                  "Land changed omega",
                )
              }
              _ ->
                fail(
                  prop71,
                  seed,
                  full_text,
                  driver.run_ctx(applied).trace,
                  "Land divert did not lead to Unloading",
                )
            }
          }
          generator.SentinelRaise(raw_reason) -> {
            ensure(
              cons.outcome == Some(raw_reason),
              prop71,
              seed,
              full_text,
              driver.run_ctx(applied).trace,
              "Land did not call sentinel next (raise outcome missing)",
            )
            ensure(
              bindings.table(cons.bindings) == before_table,
              prop71,
              seed,
              full_text,
              driver.run_ctx(applied).trace,
              "Land raise changed bindings",
            )
            case cons.state {
              Unloading(accumulator, _) ->
                ensure(
                  accumulator == before_accumulator,
                  prop71,
                  seed,
                  full_text,
                  driver.run_ctx(applied).trace,
                  "Land raise changed accumulator",
                )
              _ ->
                fail(
                  prop71,
                  seed,
                  full_text,
                  driver.run_ctx(applied).trace,
                  "Land raise did not lead to Unloading",
                )
            }
          }
        }
      }
    }
  })
}

fn describe_sentinel(sentinel: generator.Sentinel) -> String {
  case sentinel {
    generator.SentinelRaise(reason) -> "SentinelRaise(" <> reason <> ")"
    generator.SentinelYield(k, v) -> "SentinelYield(" <> k <> "," <> v <> ")"
  }
}

pub fn prop_thm71_resolution_coherence_test() {
  for_seeds(
    prop71,
    qcheck.tuple2(generator.scenario_gen(), generator.sentinel_gen()),
    fn(seed, input) {
      let #(scenario, sentinel) = input
      let scenario_text = describe_scenario(scenario)
      let pool = build_pool(scenario, prop71, seed, scenario_text)
      let land_run = run_coherence_scenario(scenario, pool, Land, seed)
      ensure(
        derivation.is_settled(driver.run_state(land_run)),
        prop71,
        seed,
        scenario_text,
        driver.run_ctx(land_run).trace,
        "Land run not settled",
      )
      let abort_run = run_coherence_scenario(scenario, pool, Abort, seed)
      ensure(
        derivation.is_settled(driver.run_state(abort_run)),
        prop71,
        seed,
        scenario_text,
        driver.run_ctx(abort_run).trace,
        "Abort run not settled",
      )
      check_sentinel_divert(sentinel, seed)
    },
  )
}

// ---- Property 7: Thm 73 progress and termination ----

fn precedence_acyclic(s: state.State) -> Bool {
  let names = sorted_instance_names(s)
  let edges =
    list.flat_map(names, fn(provider) {
      case state.lookup(s, provider) {
        Ok(provider_instance) ->
          list.filter_map(names, fn(consumer) {
            case state.lookup(s, consumer) {
              Ok(consumer_instance) -> {
                let related =
                  list.any(provider_instance.provides, fn(k) {
                    list.contains(consumer_instance.deps, k)
                  })
                case related {
                  True -> Ok(#(provider, consumer))
                  False -> Error(Nil)
                }
              }
              Error(_) -> Error(Nil)
            }
          })
        Error(_) -> []
      }
    })
  list.all(edges, fn(edge) {
    let #(from, to) = edge
    !reaches(edges, to, from, list.length(names) + 1)
  })
}

fn reaches(
  edges: List(#(InstanceName, InstanceName)),
  current: InstanceName,
  goal: InstanceName,
  remaining: Int,
) -> Bool {
  case remaining <= 0 {
    True -> False
    False ->
      case current == goal {
        True -> True
        False ->
          list.any(edges, fn(edge) {
            let #(from, to) = edge
            case from == current {
              True -> reaches(edges, to, goal, remaining - 1)
              False -> False
            }
          })
      }
  }
}

fn count_acted_on(
  acted_on: List(#(Int, InstanceName)),
  target: InstanceName,
) -> Int {
  list.fold(acted_on, 0, fn(acc, entry) {
    case entry.1 == target {
      True -> acc + 1
      False -> acc
    }
  })
}

fn target_turns(
  observations: List(model.StepObservation),
  target: InstanceName,
) -> Int {
  let obs_list = observations_of_target(observations, target)
  let targets =
    list.map(obs_list, fn(obs) {
      let model.StepObservation(_, _, target_value, _) = obs
      target_value
    })
  count_changes(targets)
}

fn count_changes(items: List(Option(Resolution))) -> Int {
  case items {
    [] -> 0
    [_] -> 0
    [first, second, ..rest] -> {
      let head = case first == second {
        True -> 0
        False -> 1
      }
      head + count_changes([second, ..rest])
    }
  }
}

pub fn prop_thm73_progress_termination_test() {
  let gen =
    qcheck.map2(
      generator.pool_scenario_gen(),
      qcheck.fixed_length_list_from(qcheck.bool(), 3),
      fn(scenario, retire_flags) { #(scenario, retire_flags) },
    )
  for_seeds(prop73, gen, fn(seed, input) {
    let #(scenario, retire_flags) = input
    let scenario_text =
      describe_scenario(scenario)
      <> " retire_flags="
      <> string.join(list.map(retire_flags, bool_string), ",")
    let pool = build_pool(scenario, prop73, seed, scenario_text)
    let generator.Scenario(components, _, max_len) = scenario
    ensure(
      scenario.max_script_len == max_len,
      prop73,
      seed,
      scenario_text,
      [],
      "max_script_len does not match pool maximum",
    )
    let expected_max =
      list.fold(components, 0, fn(acc, spec) {
        let generator.ComponentSpec(_, _, _, generator.Script(edits, _, _)) =
          spec
        max_int(acc, list.length(edits))
      })
    ensure(
      max_len == expected_max,
      prop73,
      seed,
      scenario_text,
      [],
      "max_script_len is not the pool maximum",
    )
    ensure(
      list.length(components) <= 4 && max_len <= 4,
      prop73,
      seed,
      scenario_text,
      [],
      "scenario size bounds exceeded",
    )
    let setup_run0 =
      driver_run(
        state.empty(),
        instance_bound(scenario),
        max_len,
        generator.KernelOrder,
        Land,
        seed,
      )
    let setup_run1 =
      list.fold(pool, setup_run0, fn(run, entry) {
        let next =
          driver.run_apply(run, ByRule(RInsert(entry.name, entry.component)))
        ensure(
          has_instance(driver.run_state(next), entry.name),
          prop73,
          seed,
          scenario_text,
          driver.run_ctx(next).trace,
          "setup RInsert effect missing",
        )
        next
      })
    let setup_run2 =
      list.fold(list.zip(pool, retire_flags), setup_run1, fn(run, pair) {
        let #(entry, retire) = pair
        case retire {
          True -> {
            let next = driver.run_apply(run, ByRule(RRetire(entry.name)))
            let instance =
              must_get(
                driver.run_state(next),
                entry.name,
                prop73,
                seed,
                scenario_text,
                driver.run_ctx(next).trace,
              )
            ensure(
              instance.retired,
              prop73,
              seed,
              scenario_text,
              driver.run_ctx(next).trace,
              "setup RRetire effect missing",
            )
            next
          }
          False -> run
        }
      })
    let setup_state = driver.run_state(setup_run2)
    ensure(
      precedence_acyclic(setup_state),
      prop73,
      seed,
      scenario_text,
      [],
      "precedence relation is cyclic",
    )
    let lifecycle_run0 =
      driver_run(setup_state, 3, max_len, generator.KernelOrder, Land, seed)
    let lifecycle_run1 =
      drive_lifecycle_to_settled(
        lifecycle_run0,
        max_int(32, fuel_for(3, max_len)),
        prop73,
        seed,
        scenario_text,
      )
    let final_state = driver.run_state(lifecycle_run1)
    ensure(
      derivation.is_settled(final_state),
      prop73,
      seed,
      scenario_text,
      driver.run_ctx(lifecycle_run1).trace,
      "lifecycle run did not settle",
    )
    let observations =
      model.episode_tracker_observations(
        driver.run_ctx(lifecycle_run1).episodes,
      )
    let acted_on = driver.run_acted_on(lifecycle_run1)
    list.each(sorted_instance_names(final_state), fn(target) {
      let s_count = count_acted_on(acted_on, target)
      let v_count = target_turns(observations, target)
      let bound = { max_len + 4 } * { v_count + 1 }
      ensure(
        s_count <= bound,
        prop73,
        seed,
        scenario_text,
        driver.run_ctx(lifecycle_run1).trace,
        "termination bound exceeded for "
          <> instance_name.to_string(target)
          <> ": S="
          <> int.to_string(s_count)
          <> " V="
          <> int.to_string(v_count)
          <> " K="
          <> int.to_string(max_len),
      )
    })
  })
}

// ---- Property 8: Thm 80 confluence ----

fn drive_until_settled_checked(
  run: driver.Run,
  remaining: Int,
  property_name: String,
  seed: Int,
  scenario_text: String,
) -> driver.Run {
  drive_lifecycle_to_settled(run, remaining, property_name, seed, scenario_text)
}

fn trace_occurrences(trace: List(String), needle: String) -> Int {
  let segments = list.flat_map(trace, fn(entry) { string.split(entry, needle) })
  case segments {
    [] -> 0
    _ -> list.length(segments) - 1
  }
}

fn thm80_check_case(scenario: generator.Scenario, seed: Int) -> #(Int, Int) {
  let scenario_text = describe_scenario(scenario)
  let pool = build_pool(scenario, prop80, seed, scenario_text)
  let generator.Scenario(_, orchestration, max_len) = scenario
  let bound = instance_bound(scenario)
  let run1_0 =
    driver_run(state.empty(), bound, max_len, generator.KernelOrder, Land, seed)
  let run2_0 =
    driver_run(
      state.empty(),
      bound,
      max_len,
      generator.ReversePhases,
      Abort,
      seed,
    )
  let run3_0 =
    driver_run(
      state.empty(),
      bound,
      max_len,
      generator.KernelOrder,
      Abort,
      seed,
    )
  let refs0 = RefState(anon_names: [])
  let #(run1, run2, run3, refs1, refs2, refs3) =
    thm80_orch_loop(
      run1_0,
      run2_0,
      run3_0,
      pool,
      refs0,
      refs0,
      refs0,
      orchestration,
      max_len,
      seed,
      scenario_text,
    )
  let refs1_names = case refs1 {
    RefState(names) -> names
  }
  let refs2_names = case refs2 {
    RefState(names) -> names
  }
  let refs3_names = case refs3 {
    RefState(names) -> names
  }
  ensure(
    refs1_names == refs2_names && refs2_names == refs3_names,
    prop80,
    seed,
    scenario_text,
    [],
    "anonymous names differ between runs",
  )
  let settled1 =
    drive_until_settled_checked(
      run1,
      max_int(16, fuel_for(8, max_len)),
      prop80,
      seed,
      scenario_text,
    )
  let settled2 =
    drive_until_settled_checked(
      run2,
      max_int(16, fuel_for(8, max_len)),
      prop80,
      seed,
      scenario_text,
    )
  let settled3 =
    drive_until_settled_checked(
      run3,
      max_int(16, fuel_for(8, max_len)),
      prop80,
      seed,
      scenario_text,
    )
  let s1 = driver.run_state(settled1)
  let s2 = driver.run_state(settled2)
  let s3 = driver.run_state(settled3)
  ensure(
    derivation.is_settled(s1)
      && derivation.is_settled(s2)
      && derivation.is_settled(s3),
    prop80,
    seed,
    scenario_text,
    driver.run_ctx(settled1).trace,
    "final states not settled",
  )
  let depth = max_len + 1
  ensure(
    equiv.states_equiv(s1, s2, iterator.next, depth),
    prop80,
    seed,
    scenario_text,
    driver.run_ctx(settled1).trace,
    "run1 and run2 final states differ",
  )
  ensure(
    equiv.states_equiv(s1, s3, iterator.next, depth),
    prop80,
    seed,
    scenario_text,
    driver.run_ctx(settled1).trace,
    "run1 and run3 final states differ",
  )
  ensure(
    equiv.states_equiv(s2, s3, iterator.next, depth),
    prop80,
    seed,
    scenario_text,
    driver.run_ctx(settled1).trace,
    "run2 and run3 final states differ",
  )
  list.each([s1, s2, s3], fn(final_state) {
    ensure(
      active_names(final_state) == model.support_set(final_state),
      prop80,
      seed,
      scenario_text,
      driver.run_ctx(settled1).trace,
      "Active set differs from support set",
    )
  })

  let land_diverts =
    trace_occurrences(driver.run_ctx(settled1).trace, "divert_land(")
  let abort_diverts =
    trace_occurrences(driver.run_ctx(settled2).trace, "divert_without_step(")
  #(land_diverts, abort_diverts)
}

pub fn prop_thm80_confluence_test() {
  let gen = generator.total_scenario_gen()
  list.each([1, 42, 20_261_223], fn(seed) {
    let config =
      qcheck.default_config()
      |> qcheck.with_seed(qcheck.seed(seed))
      |> qcheck.with_test_count(300)
    qcheck.run(config, gen, fn(scenario) {
      let _ = thm80_check_case(scenario, seed)
      Nil
    })
    let #(values, _seed_after) = qcheck.generate(gen, 300, qcheck.seed(seed))
    let #(land_total, abort_total) =
      list.fold(values, #(0, 0), fn(acc, scenario) {
        let #(land_diverts, abort_diverts) = thm80_check_case(scenario, seed)
        #(acc.0 + land_diverts, acc.1 + abort_diverts)
      })
    ensure(
      land_total > 0,
      prop80,
      seed,
      "",
      [],
      "no Land RDivert(_, Some(_)) observed; land_diverts="
        <> int.to_string(land_total),
    )
    ensure(
      abort_total > 0,
      prop80,
      seed,
      "",
      [],
      "no Abort RDivertWithoutStep(_) observed; abort_diverts="
        <> int.to_string(abort_total),
    )
  })
}

fn thm80_orch_loop(
  run1: driver.Run,
  run2: driver.Run,
  run3: driver.Run,
  pool: List(PoolEntry),
  refs1: RefState,
  refs2: RefState,
  refs3: RefState,
  steps: List(generator.Orchestration),
  max_len: Int,
  seed: Int,
  scenario_text: String,
) -> #(driver.Run, driver.Run, driver.Run, RefState, RefState, RefState) {
  case steps {
    [] -> #(run1, run2, run3, refs1, refs2, refs3)
    [step, ..rest] -> {
      let is_remove = case step {
        generator.RemoveSpec(_) -> True
        _ -> False
      }
      let pre1 = case is_remove {
        True ->
          drive_lifecycle_to_settled(
            run1,
            max_int(16, fuel_for(8, max_len)),
            prop80,
            seed,
            scenario_text,
          )
        False -> driver.run_lifecycle_steps(run1, 1)
      }
      let pre2 = case is_remove {
        True ->
          drive_lifecycle_to_settled(
            run2,
            max_int(16, fuel_for(8, max_len)),
            prop80,
            seed,
            scenario_text,
          )
        False -> driver.run_lifecycle_steps(run2, 1)
      }
      let pre3 = case is_remove {
        True ->
          drive_lifecycle_to_settled(
            run3,
            max_int(16, fuel_for(8, max_len)),
            prop80,
            seed,
            scenario_text,
          )
        False -> run3
      }
      let #(post1, refs1_next) =
        apply_orch_rule(pre1, pool, refs1, step, prop80, seed, scenario_text)
      let #(post2, refs2_next) =
        apply_orch_rule(pre2, pool, refs2, step, prop80, seed, scenario_text)
      let #(post3, refs3_next) =
        apply_orch_event(
          pre3,
          pool,
          refs3,
          step,
          Abort,
          prop80,
          seed,
          scenario_text,
        )
      let post1_next = drive_lifecycle_one(post1, prop80, seed, scenario_text)
      let post2_next = drive_lifecycle_one(post2, prop80, seed, scenario_text)
      ensure(
        derivation.is_settled(driver.run_state(post3)),
        prop80,
        seed,
        scenario_text,
        driver.run_ctx(post3).trace,
        "ByEvent run not settled after orchestration event",
      )
      thm80_orch_loop(
        post1_next,
        post2_next,
        post3,
        pool,
        refs1_next,
        refs2_next,
        refs3_next,
        rest,
        max_len,
        seed,
        scenario_text,
      )
    }
  }
}

const prop_reads = "prop_reads_confined_to_declared_deps_test"

const confine_dep_pool = ["ns/k0", "ns/k1", "ns/k2", "ns/k3"]

const confine_extra_pool = ["ns/x0", "ns/x1", "ns/x2", "ns/x3"]

const confine_out_pool = ["ns/o0", "ns/o1", "ns/o2", "ns/o3"]

type ConfineInput {
  ConfineInput(
    dep_flags: List(Bool),
    extra_flags: List(Bool),
    dep_levels: List(Int),
  )
}

fn confine_dep_keys(flags: List(Bool), raws: List(String)) -> List(ServiceKey) {
  list.zip(flags, raws)
  |> list.filter_map(fn(entry) {
    case entry.0 {
      True -> Ok(key(entry.1))
      False -> Error(Nil)
    }
  })
}

fn confine_dep_entries(
  flags: List(Bool),
  raws: List(String),
  levels: List(Int),
  prefix: String,
) -> List(#(ServiceKey, ServiceValue)) {
  list.zip(list.zip(flags, raws), levels)
  |> list.filter_map(fn(entry) {
    let #(#(flag, raw), level) = entry
    case flag {
      True -> Ok(#(key(raw), val(prefix <> int.to_string(level))))
      False -> Error(Nil)
    }
  })
}

fn confine_extra_entries(
  flags: List(Bool),
  raws: List(String),
  value_text: String,
) -> List(#(ServiceKey, ServiceValue)) {
  list.zip(flags, raws)
  |> list.filter_map(fn(entry) {
    case entry.0 {
      True -> Ok(#(key(entry.1), val(value_text)))
      False -> Error(Nil)
    }
  })
}

fn confine_effect(
  read_keys: List(ServiceKey),
  out_keys: List(ServiceKey),
) -> Iterator {
  iterator.from_fn(fn(ctx) {
    let entries =
      list.zip(read_keys, out_keys)
      |> list.map(fn(pair) {
        let observed = case context.dep_value(ctx, pair.0) {
          Some(value) -> value
          None -> val("__absent__")
        }
        #(pair.1, observed)
      })
    let assert Ok(built) = update.new(out_keys, dict.from_list(entries))
    Some(Yield(built, Custom("read"), iterator.done()))
  })
}

fn confine_bindings(
  provides: List(ServiceKey),
  entries: List(#(ServiceKey, ServiceValue)),
) -> bindings.Bindings {
  let assert Ok(built) = update.new(provides, dict.from_list(entries))
  bindings.from_update(built)
}

fn confine_state(
  provider_name: InstanceName,
  consumer_name: InstanceName,
  deps: List(ServiceKey),
  provider_entries: List(#(ServiceKey, ServiceValue)),
  effect: Iterator,
) -> state.State {
  let provider_provides = list.map(provider_entries, fn(entry) { entry.0 })
  let out_keys = keys(confine_out_pool)
  let omega =
    dict.from_list(list.map(deps, fn(dep_key) { #(dep_key, provider_name) }))
  let provider =
    InstanceCtor(
      deps: [],
      provides: provider_provides,
      effect: iterator.done(),
      parent: Root,
      bindings: confine_bindings(provider_provides, provider_entries),
      retired: False,
      outcome: None,
      state: Active([], dict.new()),
    )
  let consumer =
    InstanceCtor(
      deps: deps,
      provides: out_keys,
      effect: effect,
      parent: Root,
      bindings: bindings.empty(out_keys),
      retired: False,
      outcome: None,
      state: Active([], omega),
    )
  state.State(
    instances: dict.from_list([
      #(provider_name, provider),
      #(consumer_name, consumer),
    ]),
    unowned: dict.new(),
    next_generated: 0,
  )
}

type ConfineStep {
  ConfineNone
  ConfineRaise(String)
  ConfineYield(provides: List(ServiceKey), table: Table, undo: Undo)
}

fn confine_step(step: Option(Step)) -> ConfineStep {
  case step {
    None -> ConfineNone
    Some(Yield(recorded_update, undo, _next)) ->
      ConfineYield(
        provides: update.provides(recorded_update),
        table: update.table(recorded_update),
        undo: undo,
      )
    Some(iterator.Raise(reason)) -> ConfineRaise(reason)
  }
}

fn confine_probe(
  s: state.State,
  consumer_name: InstanceName,
  omega: Resolution,
  effect: Iterator,
) -> #(ConfineStep, Table) {
  let assert Ok(ctx) = derivation.context_for(s, consumer_name, omega)
  let projection = context.dep_values(ctx)
  let step =
    confine_step(iterator.next(iterator.owned_by(effect, consumer_name), ctx))
  #(step, projection)
}

fn confine_has_extra_keys(input: ConfineInput) -> Bool {
  !list.is_empty(confine_extra_entries(
    input.extra_flags,
    confine_extra_pool,
    "extra_base",
  ))
}

fn describe_confine_input(input: ConfineInput) -> String {
  "ConfineInput(dep_flags=["
  <> string.join(list.map(input.dep_flags, bool_string), ",")
  <> "],extra_flags=["
  <> string.join(list.map(input.extra_flags, bool_string), ",")
  <> "],dep_levels=["
  <> string.join(list.map(input.dep_levels, int.to_string), ",")
  <> "])"
}

fn confine_check_case(input: ConfineInput, seed: Int) -> Bool {
  let scenario_text = describe_confine_input(input)
  let dep_keys = confine_dep_keys(input.dep_flags, confine_dep_pool)
  let dep_entries =
    confine_dep_entries(
      input.dep_flags,
      confine_dep_pool,
      input.dep_levels,
      "v",
    )
  let extra_entries =
    confine_extra_entries(input.extra_flags, confine_extra_pool, "extra_base")
  let extra_alt_entries =
    confine_extra_entries(input.extra_flags, confine_extra_pool, "extra_alt")
  let changed_dep_entries =
    confine_dep_entries(
      input.dep_flags,
      confine_dep_pool,
      input.dep_levels,
      "alt_v",
    )
  let out_keys = keys(confine_out_pool)
  let all_dep_keys = keys(confine_dep_pool)
  let effect = confine_effect(all_dep_keys, out_keys)
  let provider_name = name("p")
  let consumer_name = name("c")
  let omega =
    dict.from_list(
      list.map(dep_keys, fn(dep_key) { #(dep_key, provider_name) }),
    )

  let base_state =
    confine_state(
      provider_name,
      consumer_name,
      dep_keys,
      list.append(dep_entries, extra_entries),
      effect,
    )
  let extra_variant_state =
    confine_state(
      provider_name,
      consumer_name,
      dep_keys,
      list.append(dep_entries, extra_alt_entries),
      effect,
    )
  let dep_variant_state =
    confine_state(
      provider_name,
      consumer_name,
      dep_keys,
      list.append(changed_dep_entries, extra_entries),
      effect,
    )
  let #(base_step, projection) =
    confine_probe(base_state, consumer_name, omega, effect)
  let #(extra_step, _) =
    confine_probe(extra_variant_state, consumer_name, omega, effect)
  let #(dep_step, _) =
    confine_probe(dep_variant_state, consumer_name, omega, effect)

  ensure(
    base_step == extra_step,
    prop_reads,
    seed,
    scenario_text,
    [],
    "iterator step changed when only non-dependency provider keys changed",
  )
  let has_deps = !list.is_empty(dep_keys)
  let read_value = dict.size(projection) > 0
  ensure(
    has_deps == read_value,
    prop_reads,
    seed,
    scenario_text,
    [],
    "projection presence disagrees with declared dependency set",
  )
  case has_deps {
    True ->
      ensure(
        base_step != dep_step,
        prop_reads,
        seed,
        scenario_text,
        [],
        "iterator step did not change when dependency values changed",
      )
    False ->
      ensure(
        base_step == dep_step,
        prop_reads,
        seed,
        scenario_text,
        [],
        "empty dependency set must not observe provider changes",
      )
  }
  read_value
}

pub fn prop_reads_confined_to_declared_deps_test() {
  let gen =
    qcheck.map2(
      qcheck.fixed_length_list_from(qcheck.bool(), 4),
      qcheck.map2(
        qcheck.fixed_length_list_from(qcheck.bool(), 4),
        qcheck.fixed_length_list_from(qcheck.bounded_int(0, 3), 4),
        fn(extra_flags, dep_levels) { #(extra_flags, dep_levels) },
      ),
      fn(dep_flags, rest) {
        ConfineInput(
          dep_flags: dep_flags,
          extra_flags: rest.0,
          dep_levels: rest.1,
        )
      },
    )
  list.each([1, 42, 20_261_223], fn(seed) {
    let config =
      qcheck.default_config()
      |> qcheck.with_seed(qcheck.seed(seed))
      |> qcheck.with_test_count(300)
    qcheck.run(config, gen, fn(input) {
      let _ = confine_check_case(input, seed)
      Nil
    })
    let #(cases, _seed_after) = qcheck.generate(gen, 300, qcheck.seed(seed))
    let read_cases =
      list.fold(cases, 0, fn(acc, input) {
        case
          confine_dep_keys(input.dep_flags, confine_dep_pool)
          |> list.is_empty
        {
          False -> acc + 1
          True -> acc
        }
      })
    let extra_cases =
      list.fold(cases, 0, fn(acc, input) {
        case confine_has_extra_keys(input) {
          True -> acc + 1
          False -> acc
        }
      })
    ensure(
      read_cases > 0,
      prop_reads,
      seed,
      "",
      [],
      "no generated case read a dependency value; read_cases=0",
    )
    ensure(
      extra_cases > 0,
      prop_reads,
      seed,
      "",
      [],
      "no generated case varied non-dependency keys; extra_cases=0",
    )
  })
}
