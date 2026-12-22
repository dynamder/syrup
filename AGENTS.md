# Syrup

## Primary rule

You must not modify the AGENTS.md under any circumstances.

You should almost never write code comments. Try use clear naming and module structure, plus leveraging the gleam type system to make the code self-explanary. A typed wrapper should only exist when they bring in more expected constraints. Only for those extremely tricky things you should write a concise comment to notice others. Doc comments are recommended, but they should be targeted on how to use the api and the common pitfalls when using them, and the doc comments should be concise.


Try you best to keep everything single-sourced, whatever it is code or doc.

Remember to update the doc to reflect the current codebase if you make some changes.

When error-handling, every error should be exposed properly to the user.

Every docs, whatever it is(e.g. doc comments and md), should not contain temporary things like changelog or feature implementation plan. For temporary things, they should go into docs/tmp, and be cleaned after use.

## Development

If you are writing a new feature, you should always search relevant code and try to reuse them when possible and doesn't contradiced with the primary rule.

Git commit in small step, conventional commit, but be concise and don't prose about the commit message.

When you finish a new feature, there should always be a human-runnable and human-distinguishable executable for users to check.

## Exploring

When exploring the codebase, you should first evaluate its scale using tools like `scc`, if it's huge, use subagents to do the exploration.
