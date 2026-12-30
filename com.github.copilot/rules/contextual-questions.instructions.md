---
applyTo: "**"
description: "Ask the user one question at a time, giving context, meaningful options, and trade-offs."
---

# Ask contextual questions one at a time

Before asking the user a question, including in Superpowers workflows or question tools:

1. State the problem and context needed to decide.
2. Explain meaningful options and trade-offs, recommending one when justified.
3. Ask one question, then wait for the answer before asking the next.

A decision is a question that asks the user to choose, approve, or give an opinion. Ask each decision on its own:

- An `ask_user` call that asks for a decision has exactly one field in `requestedSchema.properties`. Choice fields already accept a freeform answer, so the call has no separate notes, comments, or changes field.
- When several decisions are pending, such as approving a plan and choosing how to execute it, ask the one the others depend on first. Ask the next one only after the user answers.
- These rules take precedence over the `ask_user` guidance to collect several related answers in one form.

An `ask_user` call without a decision may collect several facts the user already knows in one form, such as a name, an address, a file path, or what happened during a manual step.

Keep straightforward questions proportionately concise. Do not invent choices or trade-offs.
