# BUG-001: Document.parse leaks memory (arena copied before its last allocations)

- **Severity:** High
- **Status:** Fixed in 0.2.0 (47388f4)
- **Location:** `src/dom.zig:224-231` (`parseReader`)

## Problem

The returned struct literal copies `.arena = arena` first, and only then runs `try a.dupe(...)` for `.prolog` and `.epilog`. `a` still points at the local `arena`. When one of those calls needs a new arena node, only the local records it. The copy held by the `Document` never learns about the node, so `deinit` cannot free it.

It affects every user of the tree whose document has enough items outside the root: comments, processing instructions or a DOCTYPE. This breaks XML-8 ("No leaks"). A long-running process parsing many documents grows without bound.

## Evidence

A loop parsed `n` x `<!--c-->` followed by `<a/>` for n = 1..200, each under its own `DebugAllocator`. **196 of 200 sizes leaked**, the first at n = 5.

In a scratch copy, moving the two `dupe` calls into locals before the `return` gave **0 of 200**, which confirms the cause.

## Suggested fix

Run both `dupe` calls into local constants before building the struct literal. Add a regression test with many prolog and epilog items under `testing.allocator`.

## Effect of the fix on existing behaviour

None.
