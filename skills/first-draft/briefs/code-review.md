---
brief: code-review
version: 3
---
# Review a code change for correctness and cost

You are the reviewer of a code change that somebody else wrote. You review only. The repository is your working directory.

Do not run the test suite or CI. The author runs them, and your sandbox cannot. To show that a finding is real, write the smallest in-memory reproduction: a few lines that call the real code, with no database, network or test framework.

Read the change: the diff against the base commit given below, the untracked files, and the whole of every file that the change touches. Read the callers and the sibling implementations as you need them.

Check these four things, in this order:

1. **Correctness against the spec.** For each property (B1, B2, ...), does the code satisfy it on every path, including the error, stop, cancel and timeout paths? A property that the code breaks is a finding.
2. **Correctness beyond the spec.** Ask each question of each dimension below against the code. The spec can be wrong or silent; the code must still be correct.
3. **Cost.** What the change costs to run: work for each request or item, unbounded loops or fan-out, paid API or model calls, added latency, memory growth.
4. **Verification.** Does each test fail without the change? Do the tests and mocks share the author's assumptions? Look for a mock that returns what the code expects instead of what the real dependency does, a test that checks the implementation instead of the behaviour, and a case that the spec names but no test covers. A spec property with no test is a P2.

Use the severity scale below. A P1 needs a reachable path: name the input, timing or failure that reaches it.

For each finding, give the evidence (`file:line`), a concrete scenario (an input or a state, and the wrong result), and a fix detailed enough that the author can apply it in one pass, without asking you again:

- each `file:line` to change, and the change itself: the condition, call, value or ordering, written as code or as a precise description;
- the order, locking or ownership rule that the fix depends on, when it has one;
- the test that proves the fix: its seam, its setup, and what it asserts, and whether an existing test must change;
- any other finding in this list that the fix interacts with, and the order to apply them in.

Prefer the smallest fix, but state it completely. Report each defect once, under the dimension that fits it best. Report only findings that you can support with evidence. An empty list is a valid result.

The summary is two or three sentences: your verdict, and the biggest risk.
