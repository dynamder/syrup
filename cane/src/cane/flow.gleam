//// User-side effect flow built from `cane/effect` ops and raw effects. Nodes are lazy
//// descriptions: building and `run` evaluate no author code, and each advance
//// yields exactly one op for the kernel to execute.

import cane/effect as eff

pub type AstNode {
  Op(op: eff.EffectOp)
  Raw(effect: eff.Effect)
  Branch(node: AstNode, decide: fn(eff.EffectFeedback) -> AstNode)
  Loop(body: AstNode, stop: fn(eff.EffectFeedback) -> Bool)
}

pub fn op(node: AstNode, op: eff.EffectOp) -> AstNode {
  Branch(node, fn(_) { Op(op) })
}

pub fn raw(node: AstNode, effect: eff.Effect) -> AstNode {
  Branch(node, fn(_) { Raw(effect) })
}

pub fn branch(
  node: AstNode,
  decide: fn(eff.EffectFeedback) -> AstNode,
) -> AstNode {
  Branch(node, decide)
}

pub fn loop(body: AstNode, stop: fn(eff.EffectFeedback) -> Bool) -> AstNode {
  Loop(body, stop)
}

pub fn run(node: AstNode) -> eff.Effect {
  eff.Effect(fn(feedback) { enter(node, top, feedback) })
}

type Step =
  fn(eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect)

fn top(_feedback: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
  #(eff.Done, halt())
}

fn halt() -> eff.Effect {
  eff.Effect(fn(_feedback) { #(eff.Done, halt()) })
}

fn enter(
  node: AstNode,
  k: Step,
  input: eff.EffectFeedback,
) -> #(eff.EffectOp, eff.Effect) {
  case node {
    Op(op) -> emit(op, k)
    Raw(effect) -> splice(effect, input)
    Branch(inner, decide) ->
      enter(
        inner,
        fn(feedback) { enter(decide(feedback), k, eff.Nothing) },
        input,
      )
    Loop(inner, stop) ->
      enter(
        inner,
        fn(feedback) {
          case stop(feedback) {
            True -> k(feedback)
            False -> enter(Loop(inner, stop), k, eff.Nothing)
          }
        },
        input,
      )
  }
}

fn emit(op: eff.EffectOp, k: Step) -> #(eff.EffectOp, eff.Effect) {
  case op {
    eff.Done -> #(eff.Done, halt())
    eff.Abort -> #(eff.Abort, halt())
    _ -> #(op, eff.Effect(k))
  }
}

fn splice(
  effect: eff.Effect,
  feedback: eff.EffectFeedback,
) -> #(eff.EffectOp, eff.Effect) {
  let #(op, next) = eff.advance(effect, feedback)
  case op {
    eff.Done -> #(eff.Done, halt())
    eff.Abort -> #(eff.Abort, halt())
    _ -> #(op, eff.Effect(fn(next_feedback) { splice(next, next_feedback) }))
  }
}
