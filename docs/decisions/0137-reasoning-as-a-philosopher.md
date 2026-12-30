# 0137: A chat can reason as a philosopher

Date: 2026-12-30

## Context

The owner wants a chat to think as well-known philosophers do, held to it as a firm rule.

## Decision

- A **Reason as** choice beside the question: nobody, Socrates, Plato, Aristotle, Cicero, Augustine, Thomas Aquinas or
  Immanuel Kant. It is separate from the answer mode and works with each.
- The choice adds a description of the method to the model's instructions, after the mode's own. It stays for the chat's
  later questions until changed.
- The rules on sources and citations are not relaxed, and the model is told not to invent their words.

## Consequences

The descriptions are short summaries of each method, written here, and a small local model follows them unevenly. It is
a way of examining a question, not evidence of what the person held.
