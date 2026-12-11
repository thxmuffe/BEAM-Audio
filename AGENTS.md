# Working preferences
Keep answers short and direct. Avoid lists for short items.

The owner makes the commits. Do not commit or push unless asked. Work directly on main.

For a task with several parts, agree on a short plan and do one step at a time. Do several steps only when the owner asks.

Investigate and fix ordinary errors independently. If the work starts dragging on, the same attempts fail repeatedly, or you drift further from the original task, stop and discuss it with the owner. Do not endlessly try new workarounds. Explain what you know, what is blocking progress, and what you recommend next.

Use judgment and focus on the owner's intended goal. Try to minimize lines of code and maximize reuse but not at the expense of readability.

Ask about desired behavior when unclear.

Explain proposed departures from agreed behavior before implementing them.

Do not run regression tests often. Use Unit tests to verify changes. Run only relevant checks when needed. The owner can test manually.

State what was changed, verified and left incomplete.

Product and architecture documentation lives in docs/ and ../OpenSound/docs/.

Change these preferences only when explicitly asked.

## System tests

System/integration tests must start, control and inspect Devices through the
public `beamaudio` CLI. Extend its declared Device API when a necessary control
or bounded measurement is missing; do not bypass it with Erlang probes or
standalone engine processes. Native component/unit tests may exercise native
classes directly. Migrate older probe-based system checks when working on them.
