import cane/kernel/env.{type Env, ActiveEntry, InactiveEntry, LoadingEntry}
import cane/kernel/instance.{
  type Active, type Inactive, type Instance, type Loading,
}
import cane/kernel/query
import cane/kernel/step as kernel_step
import cane/model/changes
import cane/model/effect
import cane/model/identity
import cane/model/protocol
import cane/model/values
import cane/runtime/ffi
import cane/runtime/runner
import gleam/dict
import gleam/dynamic
import gleam/list
import gleam/option.{type Option, None, Some}
import support/consistency
import support/fixtures
import support/probe

fn options(effect_timeout_ms: Int, custom_timeout_ms: Int) -> runner.Options {
  options_full(effect_timeout_ms, custom_timeout_ms, 5000, 60_000)
}

fn options_full(
  effect_timeout_ms: Int,
  custom_timeout_ms: Int,
  transition_timeout_ms: Int,
  control_timeout_ms: Int,
) -> runner.Options {
  runner.Options(
    fuel: 64,
    effect_timeout_ms: effect_timeout_ms,
    custom_timeout_ms: custom_timeout_ms,
    transition_timeout_ms: transition_timeout_ms,
    control_timeout_ms: control_timeout_ms,
    branch: kernel_step.Land,
  )
}

fn options_with_branch(
  effect_timeout_ms: Int,
  custom_timeout_ms: Int,
  branch: kernel_step.InterruptBranch,
) -> runner.Options {
  runner.Options(
    fuel: 64,
    effect_timeout_ms: effect_timeout_ms,
    custom_timeout_ms: custom_timeout_ms,
    transition_timeout_ms: 5000,
    control_timeout_ms: 60_000,
    branch: branch,
  )
}

fn active_instance(
  env_state: Env,
  id: identity.InstanceId,
) -> Instance(Active) {
  let assert Some(ActiveEntry(instance)) = env.find(env_state, id)
  instance
}

fn inactive_instance(
  env_state: Env,
  id: identity.InstanceId,
) -> Instance(Inactive) {
  let assert Some(InactiveEntry(instance)) = env.find(env_state, id)
  instance
}

fn loading_instance(
  env_state: Env,
  id: identity.InstanceId,
) -> Instance(Loading) {
  let assert Some(LoadingEntry(instance)) = env.find(env_state, id)
  instance
}

fn pending_token(env_state: Env, id: identity.InstanceId) -> Int {
  let loading = loading_instance(env_state, id)
  let assert Some(instance.PendingStep(token, _, _, _, _)) =
    instance.loading_pending(loading)
  token
}

fn submit_event(rt: runner.Runtime, event: protocol.Event) -> Nil {
  let assert Ok(_) = runner.submit(rt, event)
  Nil
}

fn settle(rt: runner.Runtime) -> runner.Snapshot {
  let assert Ok(_) = runner.await_idle(rt)
  let assert Ok(snapshot) = runner.snapshot(rt)
  snapshot
}

fn take_snapshot(rt: runner.Runtime) -> runner.Snapshot {
  let assert Ok(snapshot) = runner.snapshot(rt)
  snapshot
}

fn stop_runtime(rt: runner.Runtime) -> Nil {
  let assert Ok(_) = runner.stop(rt)
  Nil
}

fn forever() -> dynamic.Dynamic {
  forever()
}

fn spin() -> Option(effect.IterationStep) {
  spin()
}

fn drain_mailbox() -> Nil {
  case ffi.receive_message(0) {
    None -> Nil
    Some(_) -> drain_mailbox()
  }
}

fn await_idle_until_ok(rt: runner.Runtime, attempts: Int) -> Bool {
  case attempts {
    0 -> False
    _ ->
      case runner.await_idle(rt) {
        Ok(_) -> True
        Error(_) -> await_idle_until_ok(rt, attempts - 1)
      }
  }
}

fn blocking_effect(
  probe: probe.Probe,
  label: String,
) -> fn() -> dynamic.Dynamic {
  fn() {
    probe.arrive(probe, label)
    dynamic.nil()
  }
}

fn blocking_component(
  probe: probe.Probe,
  label: String,
  key_raw: String,
  value_raw: String,
) -> effect.Component {
  let provides = [fixtures.key(key_raw)]
  let assert Ok(service_table) =
    values.verify(provides, fixtures.table([#(key_raw, value_raw)]))
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.table_only(service_table),
          blocking_effect(probe, label),
          fn(_) { effect.done() },
        ),
      )
    })
  fixtures.component_with_effect([], provides, iter)
}

pub fn side_effect_result_feeds_continuation_test() {
  let rt = runner.start(options(2000, 2000))
  let id = fixtures.id("C")
  let provides = [fixtures.key("ns/c")]
  let assert Ok(first) =
    values.verify(provides, fixtures.table([#("ns/c", "seed")]))
  let assert Ok(from_effect) =
    values.verify(provides, fixtures.table([#("ns/c", "from-effect")]))
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.table_only(first),
          fn() { dynamic.string("from-effect") },
          fn(value) {
            let next_table = case value == dynamic.string("from-effect") {
              True -> from_effect
              False -> first
            }
            effect.from_fn(fn() {
              Some(
                effect.Yield(
                  changes.table_only(next_table),
                  effect.no_effect(),
                  fn(_) { effect.done() },
                ),
              )
            })
          },
        ),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  let snapshot = settle(rt)
  let active = active_instance(snapshot.env, id)
  assert fixtures.read_table(values.to_raw(active.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/c", "from-effect")]))
  assert consistency.inconsistencies(snapshot.env) == []
  stop_runtime(rt)
}

pub fn effect_timeout_is_expected_failure_without_env_trace_test() {
  let rt = runner.start(options(50, 500))
  let id = fixtures.id("T")
  let provides = [fixtures.key("ns/t")]
  let assert Ok(step_one) =
    values.verify(provides, fixtures.table([#("ns/t", "t1")]))
  let assert Ok(step_two) =
    values.verify(provides, fixtures.table([#("ns/t", "t2")]))
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(changes.table_only(step_one), effect.no_effect(), fn(_) {
          effect.from_fn(fn() {
            Some(
              effect.Yield(
                changes.table_only(step_two),
                fn() { forever() },
                fn(_) { effect.done() },
              ),
            )
          })
        }),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  let snapshot = settle(rt)
  let failed = inactive_instance(snapshot.env, id)
  assert failed.data.outcome == Some("timeout")
  assert dict.is_empty(values.to_raw(failed.data.service_table))
  assert dict.is_empty(query.visible_services(snapshot.env, fixtures.global()))
  assert snapshot.report.rejects == []
  assert consistency.inconsistencies(snapshot.env) == []
  stop_runtime(rt)
}

pub fn effect_crash_runs_panic_path_with_registered_customs_test() {
  let probe = probe.start()
  let rt = runner.start(options(2000, 2000))
  let id = fixtures.id("P")
  let provides = [fixtures.key("ns/p")]
  let assert Ok(step_one) =
    values.verify(provides, fixtures.table([#("ns/p", "p1")]))
  let assert Ok(step_two) =
    values.verify(provides, fixtures.table([#("ns/p", "p2")]))
  let assert Ok(step_three) =
    values.verify(provides, fixtures.table([#("ns/p", "p3")]))
  let custom_ok = fn() { probe.record(probe, "custom-ok") }
  let custom_boom = fn() { panic as "custom boom" }
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.delta_with_custom(step_one, [], custom_ok),
          effect.no_effect(),
          fn(_) {
            effect.from_fn(fn() {
              Some(
                effect.Yield(
                  changes.delta_with_custom(step_two, [], custom_boom),
                  effect.no_effect(),
                  fn(_) {
                    effect.from_fn(fn() {
                      Some(
                        effect.Yield(
                          changes.table_only(step_three),
                          fn() { panic as "effect boom" },
                          fn(_) { effect.done() },
                        ),
                      )
                    })
                  },
                ),
              )
            })
          },
        ),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  let snapshot = settle(rt)
  assert !env.has_instance(snapshot.env, id)
  assert probe.records(probe) == ["custom-ok"]
  assert case snapshot.report.custom_failures {
    [runner.CustomFailure(failure_id, best_effort, runner.CustomCrashed(_))] ->
      failure_id == id && best_effort
    _ -> False
  }
  assert snapshot.report.stops == [id]
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn same_instance_steps_follow_continuation_order_test() {
  let probe = probe.start()
  let rt = runner.start(options(2000, 2000))
  let id = fixtures.id("S")
  let provides = [fixtures.key("ns/s")]
  let assert Ok(step_one) =
    values.verify(provides, fixtures.table([#("ns/s", "s1")]))
  let assert Ok(step_two) =
    values.verify(provides, fixtures.table([#("ns/s", "s2")]))
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.table_only(step_one),
          blocking_effect(probe, "step1"),
          fn(_) {
            effect.from_fn(fn() {
              Some(
                effect.Yield(
                  changes.table_only(step_two),
                  blocking_effect(probe, "step2"),
                  fn(_) { effect.done() },
                ),
              )
            })
          },
        ),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  probe.wait_arrived(probe, "step1")
  assert probe.arrivals(probe) == ["step1"]
  probe.release(probe, "step1")
  probe.wait_arrived(probe, "step2")
  assert probe.arrivals(probe) == ["step1", "step2"]
  probe.release(probe, "step2")
  let snapshot = settle(rt)
  let active = active_instance(snapshot.env, id)
  assert fixtures.read_table(values.to_raw(active.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/s", "s2")]))
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn independent_chains_progress_in_parallel_test() {
  let probe = probe.start()
  let rt = runner.start(options(2000, 2000))
  let component_a = blocking_component(probe, "A", "ns/a", "a-value")
  let component_b = blocking_component(probe, "B", "ns/b", "b-value")
  submit_event(rt, protocol.Insert(fixtures.id("A"), component_a))
  submit_event(rt, protocol.Insert(fixtures.id("B"), component_b))
  probe.wait_arrived(probe, "A")
  probe.wait_arrived(probe, "B")
  let arrivals = probe.arrivals(probe)
  assert list.contains(arrivals, "A") && list.contains(arrivals, "B")
  probe.release_all(probe)
  let snapshot = settle(rt)
  let active_a = active_instance(snapshot.env, fixtures.id("A"))
  let active_b = active_instance(snapshot.env, fixtures.id("B"))
  assert fixtures.read_table(values.to_raw(active_a.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/a", "a-value")]))
  assert fixtures.read_table(values.to_raw(active_b.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/b", "b-value")]))
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn same_chain_instances_are_serialized_test() {
  let probe = probe.start()
  let rt = runner.start(options(2000, 2000))
  submit_event(
    rt,
    protocol.Insert(
      fixtures.id("P"),
      fixtures.simple_component([], fixtures.key("ns/p"), "p-value"),
    ),
  )
  let _ = settle(rt)
  let dep = fixtures.key("ns/p")
  let component_b =
    blocking_component_with_deps(probe, "B", [dep], "ns/b", "b-value")
  let component_c =
    blocking_component_with_deps(probe, "C", [dep], "ns/c", "c-value")
  submit_event(rt, protocol.Insert(fixtures.id("B"), component_b))
  submit_event(rt, protocol.Insert(fixtures.id("C"), component_c))
  assert probe.wait_count(probe, 1, 2000)
  let assert [label] = probe.arrivals(probe)
  assert !probe.wait_count(probe, 2, 150)
  probe.release(probe, label)
  assert probe.wait_count(probe, 2, 2000)
  probe.release_all(probe)
  let snapshot = settle(rt)
  let active_b = active_instance(snapshot.env, fixtures.id("B"))
  let active_c = active_instance(snapshot.env, fixtures.id("C"))
  assert fixtures.read_table(values.to_raw(active_b.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/b", "b-value")]))
  assert fixtures.read_table(values.to_raw(active_c.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/c", "c-value")]))
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

fn blocking_component_with_deps(
  probe: probe.Probe,
  label: String,
  deps: List(identity.ServiceKey),
  key_raw: String,
  value_raw: String,
) -> effect.Component {
  let provides = [fixtures.key(key_raw)]
  let assert Ok(service_table) =
    values.verify(provides, fixtures.table([#(key_raw, value_raw)]))
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.table_only(service_table),
          blocking_effect(probe, label),
          fn(_) { effect.done() },
        ),
      )
    })
  fixtures.component_with_effect(deps, provides, iter)
}

pub fn target_flip_during_await_uses_ldivert_test() {
  let probe = probe.start()
  let rt = runner.start(options(2000, 2000))
  submit_event(
    rt,
    protocol.Insert(
      fixtures.id("D"),
      fixtures.simple_component([], fixtures.key("ns/d"), "d0"),
    ),
  )
  let _ = settle(rt)
  let provides = [fixtures.key("ns/c")]
  let assert Ok(c_table) =
    values.verify(provides, fixtures.table([#("ns/c", "c1")]))
  let custom = fn() { probe.record(probe, "custom-landed") }
  let delta =
    changes.delta_with_custom(
      c_table,
      [#(fixtures.key("ns/d"), fixtures.entry("d1"))],
      custom,
    )
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(delta, blocking_effect(probe, "consumer"), fn(_) {
          effect.done()
        }),
      )
    })
  let consumer =
    fixtures.component_with_effect([fixtures.key("ns/d")], provides, iter)
  submit_event(rt, protocol.Insert(fixtures.id("C"), consumer))
  probe.wait_arrived(probe, "consumer")
  submit_event(rt, protocol.Retire(fixtures.id("D")))
  let mid = take_snapshot(rt)
  let loading = loading_instance(mid.env, fixtures.id("C"))
  let assert Some(_) = instance.loading_pending(loading)
  probe.release(probe, "consumer")
  let snapshot = settle(rt)
  let consumer_inactive = inactive_instance(snapshot.env, fixtures.id("C"))
  assert !consumer_inactive.data.retired
  assert dict.is_empty(values.to_raw(consumer_inactive.data.service_table))
  let provider = inactive_instance(snapshot.env, fixtures.id("D"))
  assert provider.data.retired
  assert dict.is_empty(values.to_raw(provider.data.service_table))
  assert probe.records(probe) == ["custom-landed"]
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn target_flip_during_await_abort_branch_test() {
  let probe = probe.start()
  let rt = runner.start(options_with_branch(2000, 2000, kernel_step.Abort))
  submit_event(
    rt,
    protocol.Insert(
      fixtures.id("D"),
      fixtures.simple_component([], fixtures.key("ns/d"), "d0"),
    ),
  )
  let _ = settle(rt)
  let provides = [fixtures.key("ns/c")]
  let assert Ok(c_table) =
    values.verify(provides, fixtures.table([#("ns/c", "c1")]))
  let custom = fn() { probe.record(probe, "custom-aborted") }
  let delta = changes.delta_with_custom(c_table, [], custom)
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(delta, blocking_effect(probe, "consumer"), fn(_) {
          effect.done()
        }),
      )
    })
  let consumer =
    fixtures.component_with_effect([fixtures.key("ns/d")], provides, iter)
  submit_event(rt, protocol.Insert(fixtures.id("C"), consumer))
  probe.wait_arrived(probe, "consumer")
  submit_event(rt, protocol.Retire(fixtures.id("D")))
  probe.release(probe, "consumer")
  let snapshot = settle(rt)
  let consumer_inactive = inactive_instance(snapshot.env, fixtures.id("C"))
  assert !consumer_inactive.data.retired
  assert dict.is_empty(values.to_raw(consumer_inactive.data.service_table))
  let provider = inactive_instance(snapshot.env, fixtures.id("D"))
  assert provider.data.retired
  assert dict.is_empty(values.to_raw(provider.data.service_table))
  assert probe.records(probe) == ["custom-aborted"]
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn custom_undo_executes_in_lifo_order_test() {
  let probe = probe.start()
  let rt = runner.start(options(2000, 2000))
  let id = fixtures.id("U")
  let provides = [fixtures.key("ns/u")]
  let assert Ok(step_one) =
    values.verify(provides, fixtures.table([#("ns/u", "u1")]))
  let assert Ok(step_two) =
    values.verify(provides, fixtures.table([#("ns/u", "u2")]))
  let first = fn() { probe.record(probe, "first") }
  let second = fn() { probe.record(probe, "second") }
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.delta_with_custom(step_one, [], first),
          effect.no_effect(),
          fn(_) {
            effect.from_fn(fn() {
              Some(
                effect.Yield(
                  changes.delta_with_custom(step_two, [], second),
                  effect.no_effect(),
                  fn(_) { effect.done() },
                ),
              )
            })
          },
        ),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  let _ = settle(rt)
  assert probe.records(probe) == []
  submit_event(rt, protocol.Retire(id))
  let snapshot = settle(rt)
  assert probe.records(probe) == ["second", "first"]
  let inactive = inactive_instance(snapshot.env, id)
  assert inactive.data.retired
  assert dict.is_empty(values.to_raw(inactive.data.service_table))
  assert dict.is_empty(query.visible_services(snapshot.env, fixtures.global()))
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn effect_tokens_reject_duplicate_and_late_delivery_test() {
  let probe = probe.start()
  let rt = runner.start(options(3000, 3000))
  let id = fixtures.id("C")
  let provides = [fixtures.key("ns/c")]
  let assert Ok(step_one) =
    values.verify(provides, fixtures.table([#("ns/c", "c1")]))
  let assert Ok(step_two) =
    values.verify(provides, fixtures.table([#("ns/c", "c2")]))
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.table_only(step_one),
          blocking_effect(probe, "one"),
          fn(_) {
            effect.from_fn(fn() {
              Some(
                effect.Yield(
                  changes.table_only(step_two),
                  blocking_effect(probe, "two"),
                  fn(_) { effect.done() },
                ),
              )
            })
          },
        ),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  probe.wait_arrived(probe, "one")
  let first_snapshot = take_snapshot(rt)
  let token_one = pending_token(first_snapshot.env, id)
  let wrong = token_one + 100
  let assert Ok(_) =
    runner.deliver_effect(rt, id, wrong, Ok(dynamic.string("bad")))
  let after_wrong = take_snapshot(rt)
  assert list.contains(
    after_wrong.report.rejects,
    protocol.ResumeTokenMismatch(id, token_one, wrong),
  )
  let still_loading = loading_instance(after_wrong.env, id)
  assert dict.is_empty(values.to_raw(still_loading.data.service_table))
  probe.release(probe, "one")
  probe.wait_arrived(probe, "two")
  let second_snapshot = take_snapshot(rt)
  let token_two = pending_token(second_snapshot.env, id)
  assert token_two != token_one
  let assert Ok(_) =
    runner.deliver_effect(rt, id, token_one, Ok(dynamic.string("stale")))
  let after_stale = take_snapshot(rt)
  assert list.contains(
    after_stale.report.rejects,
    protocol.ResumeTokenMismatch(id, token_two, token_one),
  )
  probe.release(probe, "two")
  let done_snapshot = settle(rt)
  let active = active_instance(done_snapshot.env, id)
  assert fixtures.read_table(values.to_raw(active.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/c", "c2")]))
  let assert Ok(_) =
    runner.deliver_effect(rt, id, token_two, Ok(dynamic.string("late")))
  let late_snapshot = take_snapshot(rt)
  assert list.contains(late_snapshot.report.rejects, protocol.NotAwaiting(id))
  let still_active = active_instance(late_snapshot.env, id)
  assert fixtures.read_table(values.to_raw(still_active.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/c", "c2")]))
  assert consistency.inconsistencies(late_snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn iterator_raise_is_expected_failure_test() {
  let probe = probe.start()
  let rt = runner.start(options(2000, 2000))
  let id = fixtures.id("R")
  let provides = [fixtures.key("ns/r")]
  let assert Ok(step_one) =
    values.verify(provides, fixtures.table([#("ns/r", "r1")]))
  let custom = fn() { probe.record(probe, "custom-rollback") }
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.delta_with_custom(step_one, [], custom),
          effect.no_effect(),
          fn(_) { effect.from_fn(fn() { Some(effect.Raise("iterator boom")) }) },
        ),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  let snapshot = settle(rt)
  let failed = inactive_instance(snapshot.env, id)
  assert failed.data.outcome == Some("iterator boom")
  assert dict.is_empty(values.to_raw(failed.data.service_table))
  assert dict.is_empty(query.visible_services(snapshot.env, fixtures.global()))
  assert probe.records(probe) == ["custom-rollback"]
  assert snapshot.report.rejects == []
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn iterator_panic_runs_panic_path_test() {
  let rt = runner.start(options(2000, 2000))
  let id = fixtures.id("X")
  let iterator = effect.from_fn(fn() { panic as "iterator panic" })
  let component =
    fixtures.component_with_effect([], [fixtures.key("ns/x")], iterator)
  submit_event(rt, protocol.Insert(id, component))
  let snapshot = settle(rt)
  assert !env.has_instance(snapshot.env, id)
  assert consistency.inconsistencies(snapshot.env) == []
  stop_runtime(rt)
}

pub fn panic_cascade_cancels_queued_subtree_effect_test() {
  let probe = probe.start()
  let rt = runner.start(options(2000, 2000))
  let ns = fixtures.namespace("ns")
  submit_event(
    rt,
    protocol.Insert(
      fixtures.id_in("ns", "P"),
      fixtures.simple_component([], fixtures.key("ns/p"), "p-value"),
    ),
  )
  let _ = settle(rt)
  let child_provides = [fixtures.key("ns/j")]
  let assert Ok(child_table) =
    values.verify(child_provides, fixtures.table([#("ns/j", "j-value")]))
  let child_iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.table_only(child_table),
          blocking_effect(probe, "child"),
          fn(_) { effect.done() },
        ),
      )
    })
  let child_component =
    fixtures.component_with_effect(
      [fixtures.key("ns/p")],
      child_provides,
      child_iter,
    )
  let parent_provides = [fixtures.key("ns/a")]
  let assert Ok(parent_table) =
    values.verify(parent_provides, fixtures.table([#("ns/a", "a-value")]))
  let parent_iter =
    effect.from_fn(fn() {
      Some(
        effect.Instantiate(child_component, fn(_) {
          effect.from_fn(fn() {
            Some(
              effect.Yield(
                changes.table_only(parent_table),
                fn() { panic as "parent boom" },
                fn(_) { effect.done() },
              ),
            )
          })
        }),
      )
    })
  let parent_component =
    fixtures.component_with_effect(
      [fixtures.key("ns/p")],
      parent_provides,
      parent_iter,
    )
  submit_event(rt, protocol.InsertAnonymous(ns, parent_component))
  assert !probe.wait_count(probe, 1, 500)
  let snapshot = settle(rt)
  let parent_id = identity.instance_id(ns, identity.generated(0))
  let child_id = identity.instance_id(ns, identity.generated(1))
  assert !env.has_instance(snapshot.env, parent_id)
  assert !env.has_instance(snapshot.env, child_id)
  assert snapshot.report.rejects == []
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn panic_cascade_discards_running_subtree_task_test() {
  let probe = probe.start()
  let rt = runner.start(options(2000, 2000))
  let ns = fixtures.namespace("ns")
  let child_provides = [fixtures.key("ns/j")]
  let assert Ok(child_table) =
    values.verify(child_provides, fixtures.table([#("ns/j", "j-value")]))
  let child_iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.table_only(child_table),
          blocking_effect(probe, "child"),
          fn(_) { effect.done() },
        ),
      )
    })
  let child_component =
    fixtures.component_with_effect([], child_provides, child_iter)
  let parent_provides = [fixtures.key("ns/a")]
  let assert Ok(parent_table) =
    values.verify(parent_provides, fixtures.table([#("ns/a", "a-value")]))
  let parent_effect = fn() {
    probe.arrive(probe, "gate")
    panic as "parent boom"
  }
  let parent_iter =
    effect.from_fn(fn() {
      Some(
        effect.Instantiate(child_component, fn(_) {
          effect.from_fn(fn() {
            Some(
              effect.Yield(
                changes.table_only(parent_table),
                parent_effect,
                fn(_) { effect.done() },
              ),
            )
          })
        }),
      )
    })
  let parent_component =
    fixtures.component_with_effect([], parent_provides, parent_iter)
  submit_event(rt, protocol.InsertAnonymous(ns, parent_component))
  probe.wait_arrived(probe, "child")
  probe.wait_arrived(probe, "gate")
  let parent_id = identity.instance_id(ns, identity.generated(0))
  let child_id = identity.instance_id(ns, identity.generated(1))
  probe.release(probe, "gate")
  let snapshot = settle(rt)
  assert !env.has_instance(snapshot.env, parent_id)
  assert !env.has_instance(snapshot.env, child_id)
  assert !list.any(snapshot.report.rejects, fn(error) {
    case error {
      protocol.UnknownInstance(_) -> True
      _ -> False
    }
  })
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn custom_timeout_panics_on_normal_path_test() {
  let rt = runner.start(options(2000, 50))
  let id = fixtures.id("U")
  let provides = [fixtures.key("ns/u")]
  let assert Ok(step_one) =
    values.verify(provides, fixtures.table([#("ns/u", "u1")]))
  let custom = fn() {
    let _ = forever()
    Nil
  }
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.delta_with_custom(step_one, [], custom),
          effect.no_effect(),
          fn(_) { effect.done() },
        ),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  let _ = settle(rt)
  submit_event(rt, protocol.Retire(id))
  let snapshot = settle(rt)
  assert !env.has_instance(snapshot.env, id)
  assert case snapshot.report.custom_failures {
    [runner.CustomFailure(failure_id, False, runner.CustomTimedOut)] ->
      failure_id == id
    _ -> False
  }
  assert consistency.inconsistencies(snapshot.env) == []
  stop_runtime(rt)
}

pub fn custom_timeout_best_effort_continues_on_panic_path_test() {
  let rt = runner.start(options(2000, 50))
  let id = fixtures.id("B")
  let provides = [fixtures.key("ns/b")]
  let assert Ok(step_one) =
    values.verify(provides, fixtures.table([#("ns/b", "b1")]))
  let custom = fn() {
    let _ = forever()
    Nil
  }
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.delta_with_custom(step_one, [], custom),
          effect.no_effect(),
          fn(_) {
            effect.from_fn(fn() {
              Some(
                effect.Yield(
                  changes.table_only(step_one),
                  fn() { panic as "effect boom" },
                  fn(_) { effect.done() },
                ),
              )
            })
          },
        ),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  let snapshot = settle(rt)
  assert !env.has_instance(snapshot.env, id)
  assert case snapshot.report.custom_failures {
    [runner.CustomFailure(failure_id, True, runner.CustomTimedOut)] ->
      failure_id == id
    _ -> False
  }
  assert consistency.inconsistencies(snapshot.env) == []
  stop_runtime(rt)
}

pub fn transition_timeout_is_expected_failure_test() {
  let probe = probe.start()
  let rt = runner.start(options_full(2000, 2000, 100, 5000))
  let id = fixtures.id("K")
  let provides = [fixtures.key("ns/k")]
  let assert Ok(step_one) =
    values.verify(provides, fixtures.table([#("ns/k", "k1")]))
  let assert Ok(step_two) =
    values.verify(provides, fixtures.table([#("ns/k", "k2")]))
  let custom = fn() { probe.record(probe, "rolled-back") }
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.delta_with_custom(step_one, [], custom),
          effect.no_effect(),
          fn(_) {
            effect.from_fn(fn() {
              Some(
                effect.Yield(
                  changes.table_only(step_two),
                  effect.no_effect(),
                  fn(_) { effect.from_fn(spin) },
                ),
              )
            })
          },
        ),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  let snapshot = settle(rt)
  assert env.has_instance(snapshot.env, id)
  let failed = inactive_instance(snapshot.env, id)
  assert failed.data.outcome == Some("timeout")
  assert dict.is_empty(values.to_raw(failed.data.service_table))
  assert dict.is_empty(query.visible_services(snapshot.env, fixtures.global()))
  assert probe.records(probe) == ["rolled-back"]
  assert snapshot.report.rejects == []
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn await_idle_uses_configured_control_timeout_and_cleans_waiter_test() {
  drain_mailbox()
  let probe = probe.start()
  let rt = runner.start(options_full(20_000, 2000, 5000, 100))
  let id = fixtures.id("W")
  let provides = [fixtures.key("ns/w")]
  let assert Ok(step_one) =
    values.verify(provides, fixtures.table([#("ns/w", "w1")]))
  let slow = fn() {
    probe.block(probe, "slow")
    dynamic.nil()
  }
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(changes.table_only(step_one), slow, fn(_) { effect.done() }),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  probe.wait_arrived(probe, "slow")
  let first_timed_out = case runner.await_idle(rt) {
    Error(runner.RuntimeTimedOut) -> True
    _ -> False
  }
  probe.release(probe, "slow")
  let reached_idle = await_idle_until_ok(rt, 50)
  assert first_timed_out
  assert reached_idle
  assert ffi.receive_message(0) == None
  let snapshot = take_snapshot(rt)
  let active = active_instance(snapshot.env, id)
  assert fixtures.read_table(values.to_raw(active.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/w", "w1")]))
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn await_idle_default_options_tolerates_multiple_slow_steps_test() {
  let probe = probe.start()
  let rt = runner.start(runner.default_options())
  let id = fixtures.id("V")
  let provides = [fixtures.key("ns/v")]
  let assert Ok(step_one) =
    values.verify(provides, fixtures.table([#("ns/v", "v1")]))
  let assert Ok(step_two) =
    values.verify(provides, fixtures.table([#("ns/v", "v2")]))
  let assert Ok(step_three) =
    values.verify(provides, fixtures.table([#("ns/v", "v3")]))
  let slow = fn(label: String) {
    fn() {
      probe.arrive_after(probe, label, 3600)
      dynamic.nil()
    }
  }
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(changes.table_only(step_one), slow("d1"), fn(_) {
          effect.from_fn(fn() {
            Some(
              effect.Yield(changes.table_only(step_two), slow("d2"), fn(_) {
                effect.from_fn(fn() {
                  Some(
                    effect.Yield(
                      changes.table_only(step_three),
                      slow("d3"),
                      fn(_) { effect.done() },
                    ),
                  )
                })
              }),
            )
          })
        }),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  let snapshot = settle(rt)
  let active = active_instance(snapshot.env, id)
  assert fixtures.read_table(values.to_raw(active.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/v", "v3")]))
  assert probe.arrivals(probe) == ["d1", "d2", "d3"]
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn same_instance_queued_tasks_are_serialized_test() {
  let probe = probe.start()
  let rt = runner.start(options(2000, 2000))
  let id = fixtures.id("S2")
  let provides = [fixtures.key("ns/s2")]
  let assert Ok(step_one) =
    values.verify(provides, fixtures.table([#("ns/s2", "s1")]))
  let assert Ok(step_two) =
    values.verify(provides, fixtures.table([#("ns/s2", "s2")]))
  let first = fn() { probe.arrive(probe, "first") }
  let second = fn() { probe.arrive(probe, "second") }
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.delta_with_custom(step_one, [], first),
          effect.no_effect(),
          fn(_) {
            effect.from_fn(fn() {
              Some(
                effect.Yield(
                  changes.delta_with_custom(step_two, [], second),
                  effect.no_effect(),
                  fn(_) { effect.done() },
                ),
              )
            })
          },
        ),
      )
    })
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  let _ = settle(rt)
  assert probe.arrivals(probe) == []
  submit_event(rt, protocol.Retire(id))
  probe.wait_arrived(probe, "second")
  assert probe.arrivals(probe) == ["second"]
  assert !probe.wait_count(probe, 2, 150)
  probe.release(probe, "second")
  probe.wait_arrived(probe, "first")
  assert probe.arrivals(probe) == ["second", "first"]
  probe.release(probe, "first")
  let snapshot = settle(rt)
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

fn custom_undo_component(
  probe: probe.Probe,
  dep: identity.ServiceKey,
  provide_raw: String,
  label: String,
) -> effect.Component {
  let provides = [fixtures.key(provide_raw)]
  let assert Ok(service_table) =
    values.verify(provides, fixtures.table([#(provide_raw, label)]))
  let custom = fn() { probe.arrive(probe, label) }
  let iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.delta_with_custom(service_table, [], custom),
          effect.no_effect(),
          fn(_) { effect.done() },
        ),
      )
    })
  fixtures.component_with_effect([dep], provides, iter)
}

pub fn chain_merge_keeps_all_running_tasks_test() {
  let probe = probe.start()
  let rt = runner.start(options(2000, 2000))
  submit_event(
    rt,
    protocol.Insert(
      fixtures.id("P1"),
      fixtures.simple_component([], fixtures.key("ns/p1"), "p1"),
    ),
  )
  let _ = settle(rt)
  submit_event(
    rt,
    protocol.Insert(
      fixtures.id("P2"),
      fixtures.simple_component([], fixtures.key("ns/p2"), "p2"),
    ),
  )
  let _ = settle(rt)
  let p1 = fixtures.key("ns/p1")
  let p2 = fixtures.key("ns/p2")
  submit_event(
    rt,
    protocol.Insert(
      fixtures.id("A"),
      custom_undo_component(probe, p1, "ns/a", "task-a"),
    ),
  )
  let _ = settle(rt)
  submit_event(
    rt,
    protocol.Insert(
      fixtures.id("B"),
      custom_undo_component(probe, p2, "ns/b", "task-b"),
    ),
  )
  let _ = settle(rt)
  submit_event(rt, protocol.Retire(fixtures.id("A")))
  probe.wait_arrived(probe, "task-a")
  submit_event(rt, protocol.Retire(fixtures.id("B")))
  probe.wait_arrived(probe, "task-b")
  let c_provides = [fixtures.key("ns/c")]
  let assert Ok(c_table) =
    values.verify(c_provides, fixtures.table([#("ns/c", "c-value")]))
  let c_iter =
    effect.from_fn(fn() {
      Some(
        effect.Yield(
          changes.table_only(c_table),
          blocking_effect(probe, "task-c"),
          fn(_) { effect.done() },
        ),
      )
    })
  let c_component = fixtures.component_with_effect([p1, p2], c_provides, c_iter)
  submit_event(rt, protocol.Insert(fixtures.id("C"), c_component))
  assert !probe.wait_count(probe, 3, 150)
  probe.release(probe, "task-b")
  assert !probe.wait_count(probe, 3, 200)
  probe.release(probe, "task-a")
  probe.wait_arrived(probe, "task-c")
  probe.release(probe, "task-c")
  let snapshot = settle(rt)
  let active_c = active_instance(snapshot.env, fixtures.id("C"))
  assert fixtures.read_table(values.to_raw(active_c.data.service_table))
    == fixtures.read_table(fixtures.table([#("ns/c", "c-value")]))
  assert consistency.inconsistencies(snapshot.env) == []
  probe.stop(probe)
  stop_runtime(rt)
}

pub fn event_transition_timeout_is_expected_failure_test() {
  let rt = runner.start(options_full(2000, 2000, 100, 5000))
  let id = fixtures.id("K2")
  let provides = [fixtures.key("ns/k2")]
  let iter = effect.from_fn(spin)
  let component = fixtures.component_with_effect([], provides, iter)
  submit_event(rt, protocol.Insert(id, component))
  let snapshot = settle(rt)
  assert env.has_instance(snapshot.env, id)
  let failed = inactive_instance(snapshot.env, id)
  assert failed.data.outcome == Some("timeout")
  assert dict.is_empty(values.to_raw(failed.data.service_table))
  assert snapshot.report.rejects == []
  assert consistency.inconsistencies(snapshot.env) == []
  stop_runtime(rt)
}
