# Knowledge registry

What one demand decided that is worth knowing in the next demand about the same object. Copy this
file to `knowledge.md` at the hub root. On the first message of a session, the inject hook appends up
to 5 `active` entries whose object appears in that demand's `CONTEXT.md`, newest first.

| Column | Content |
|---|---|
| ID | `K-NNN`, the highest existing number + 1. Parallel sessions can mint the same number: `scripts\knowledge.ps1 check` fails on a duplicate id |
| Type | `decision`, `lesson`, `pitfall` or `source defect` |
| Object | technical name in backticks (table, model, field, endpoint), several separated by commas. It is the injection's search key, so a generic name matches everything |
| Area | domain |
| Rule | one line. The long version stays where it already is |
| Origin | `<TICKET>/CONTEXT.md:<line>` (or `:<from>-<to>`), several separated by `;` |
| State | `active` (injected), `in conflict` (demands decided differently and nobody chose; the Origin holds both sides), `superseded by K-NNN`, `promoted` (became documentation, a test or a permanent instruction; move the row to History) |
| Destination | where the rule now lives, if promoted, or what is still pending |

A rule is never deleted, only moved to another state. A conflict leaves that state when someone
decides: the chosen rule becomes `active` and the other becomes `superseded by`. Decisions that only
matter inside one demand (scope, branch, hours) stay in its `CONTEXT.md`.

Example row (inside a code block, so it is not read as an entry):

```
| K-004 | decision | `fact_sales` | Sales | A return reduces the month of the original sale | PROJ-130/CONTEXT.md:12 | active | |
```

| ID | Type | Object | Area | Rule | Origin | State | Destination |
|---|---|---|---|---|---|---|---|

## History

| ID | Type | Object | Area | Rule | Origin | State | Destination |
|---|---|---|---|---|---|---|---|
