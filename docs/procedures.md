# Procedures

Part of the [documentation index](../README.md).

Roadmap item 4: a **procedure** (`allgres_private.procedures`) is a named,
versioned, reusable "how to do X" an operator curates once from the
**Abilities → Functions & procedures → Procedures** panel. It has two independent halves: `content`,
free text an agent reads in its own prompt (a checklist, background, when
to use this — whatever shape is useful), and `body`, real PL/pgSQL code
the agent can actually *run* (see "Running a procedure" below). A
procedure with only `content` and no `body` works exactly as it always
did — read-only guidance the agent acts on turn by turn. It is distinct
from a memory in every way that matters here: shared rather than private
to one agent, explicitly granted rather than automatically written, and
versioned — `fn_set_procedure` snapshots the previous `content`/`body`
into `procedure_history` only on an actual change (the same "only a real
change bumps generation" rule `fn_set_policy` already applies to an
agent's own policy), and `fn_rollback_procedure` restores a past version
(both halves) by creating a *new* one that happens to match it, the same
non-destructive shape `fn_rollback_policy` uses — nothing is ever
overwritten in place, and restoring an old `body` re-queues its build the
same way any other edit does.

An agent sees a procedure's current `content` in its own prompt, on every
turn, only once granted the matching permission — `resource_type =
'procedure'`, `resource_ref = '<name>'` — through the exact same
`agent_has_permission`/`agent_permission_refs` machinery (inheritance
through a system agent's parent chain included) that already gates a view
or a function. A disabled procedure (`is_active = false`) never shows even
to an agent holding the grant, the same way a disabled `llm_providers` row
stops being reachable without losing its history. Running a `body` with
`run_procedure` requires that exact same grant — there is no separate
permission to run one versus merely read its description.

An agent cannot change a procedure by itself. The creator can propose a
content-only one ([creator](creator.md)), and it writes the body for a schedule's
work when an administrator asks for it, which is tried before a person approves
it ([Turn it into a procedure](work-kinds.md#turn-it-into-a-procedure)).

**Read only** in the editor (`read_only` in `procedures.update`) runs the body in
a read-only transaction. It is off for a procedure a person writes and on for one
the creator wrote.

## Functions

A procedure may also bind one or more named **Functions**
(`allgres_private.functions`, `procedure_function_bindings`). A Function is
the callable half of a procedure: its name and description (and, for the
`plpgsql` handler, its `param_schema`) are shown with the procedure in the
agent's `functions` bounds (the `call_function` action).

Three handlers exist:

- **`http_get`** — deliberately narrow: one fixed, operator-reviewed HTTPS
  URL. An agent calls the function name (for example, `seoul_weather`) with
  an empty argument object; `fn_submit_result` replaces any returned
  arguments with the saved `args_template` before queuing the request, then
  still runs the usual outbound URL validation. A procedure grant therefore
  authorizes precisely the reviewed operation without also granting
  arbitrary `http_get` access or an open-ended host permission.
- **`plpgsql`** — a real PL/pgSQL function body. Authoring it (`body`, a
  `param_schema` documenting the expected `args` shape) queues an
  asynchronous build: the runtime worker itself issues
  `CREATE OR REPLACE FUNCTION allgres_functions.<generated ident>(p_args
  jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER AS $$<body>$$` as a
  top-level SPI statement under `SET LOCAL ROLE allgres_function_admin` —
  the same "SET ROLE is illegal inside a SECURITY DEFINER function" split
  `execute_sql`'s own sandbox already uses (see
  [The SQL sandbox](sql-sandbox.md)), applied to DDL instead of a validated
  `SELECT`. Once built (`functions.build_status = 'built'`), a `call_function`
  against it is queued into `allgres_private.function_calls` and run the
  same way: `SET LOCAL ROLE <the calling agent's own Postgres role>` before
  calling it, so the body can only ever do what that specific agent's own
  grants already allow. This is the real security boundary — not a
  procedural check re-derived on every call, but the engine's own privilege
  system, confirmed live: a body that tries to read a table no ordinary
  agent role has access to fails with a genuine `permission denied`, the
  same error any other role-scoped query would raise (see
  KNOWN_ISSUES.md's Phase 3b entry for the exact reproduction).
  `validate_function_body` rejects a body that tries to declare
  `SECURITY DEFINER` or change role before it ever reaches `CREATE
  FUNCTION`, as defense in depth — the real boundary is still the role
  switch above, not this check.
- **`mcp_call`** — calls one remote tool on a registered MCP server over
  HTTP, via a JSON-RPC `tools/call` request. Reuses
  `allgres_private.api_connections` for the server registration rather
  than a second connection registry — an MCP server is just another named
  HTTP endpoint with an optional credential, the same shape
  `http_request`'s own connection already is. `args_template` holds only
  `{"tool":"<remote tool name>"}`, fixed at creation like `http_get`'s own
  single field; the agent's own `call_function` args become the JSON-RPC
  request's `arguments` object, never fixed — closer to `http_request`'s
  "operator fixes the destination, the agent supplies the request
  content" split than to `http_get`'s fully-fixed shape. No build step:
  unlike `plpgsql`, there is no dynamically-compiled Postgres object here,
  just a JSON-RPC envelope built at call time. A JSON-RPC-level `error`
  and the MCP-specific `result.isError` tool failure are both reported
  back as a plain error, never mistaken for a successful `function_result`
  — confirmed live against a real HTTP endpoint (see KNOWN_ISSUES.md's
  Phase 3d entry). Deliberately narrow, the same way `http_get` was at
  first: a direct `tools/call` request with no prior MCP session
  handshake (`initialize`), so it works against a stateless MCP-over-HTTP
  server but not one that requires establishing a session first — a real
  interoperability gap for some servers, not yet addressed.

Create or edit a Function via the `functions.create` / `functions.update` /
`functions.bind` dashboard_rpc actions, or the Functions panel on Functions & procedures
(name, description, handler-specific fields, and — for `plpgsql` only,
the one handler `functions.update` can edit after creation — body and
param_schema, alongside its build status). **Any agent** may also author
or edit one itself, through
`create_function` / `update_function` actions gated by that agent's own
`autonomy_level` (`admin_approval` queues a `change_proposals` row for an
operator to decide; `self_approve`/`auto` apply immediately) — unlike
`create_agent`, this is not restricted to one named system agent, since a
Function's real security boundary (SECURITY INVOKER plus the calling
agent's own role) holds regardless of who authored the body.

The seeded `seoul-weather` procedure demonstrates the `http_get` pattern: it
binds `seoul_weather` to `https://wttr.in/Seoul?format=j1` and grants the
procedure to the General agent. To make a new Function usable via
`call_function`, bind it to a procedure, then grant that procedure to the
intended agent in the usual permission UI — binding is advisory for this
purpose only (which Functions to show alongside a procedure's `content`),
never an enforcement gate: a procedure's own `body` (below) may call any
Function it likes, bound or not, since the real enforcement is the
Postgres role the call actually runs under, not this table.

## Running a procedure

A procedure's `body` is real PL/pgSQL, built the identical way a plpgsql
Function's `body` is (queued, then `CREATE OR REPLACE PROCEDURE
allgres_functions.<generated ident>(p_args jsonb, INOUT p_result jsonb)
LANGUAGE plpgsql SECURITY INVOKER AS $$<body>$$` issued by the runtime
worker as a top-level SPI statement under `SET LOCAL ROLE
allgres_function_admin`) — a procedure has no `RETURNS` clause of its
own, so the body is expected to assign `p_result` before it ends, the way
a Function's body ends in `RETURN`.

An agent runs one with `run_procedure` (`{"action":"run_procedure",
"procedure":"<name>","args":{...}}`), queued into
`allgres_private.procedure_calls` and executed the same way a
`call_function` is: `SET LOCAL ROLE <the calling agent's own Postgres
role>` before the `CALL`. The crucial difference from `call_function` is
what happens *inside* that one role-scoped session: the procedure's own
body calls whichever Functions it needs directly, as ordinary nested
statements, in order, with real `IF`/`LOOP` branching — not one LLM turn
per Function call the way an agent following a procedure's `content` by
hand would. There is no second queue round trip for a Function called
this way: the queue and `SET ROLE` only exist to get *into* the
role-scoped session in the first place, not for every statement run once
inside it. This also means the body can only call something synchronous
directly as a nested statement: another plpgsql Function or ordinary SQL. For
what takes a trip over the network it stops and is run again: a model step with
`allgres_private.fn_infer`, or an `http_get`/`mcp_call` Function with
`allgres_private.fn_call` (both below). The built-in `http_request`, whose
address the caller picks, stays an agent's. The result comes back once, as a `procedure_result`
(its own `execution_logs` role, distinct from a Function's
`function_result`) — confirmed live: a procedure whose body called a
Function and branched on its result returned the correctly-branched
value, and a procedure whose body tried to read a table its calling
agent's role has no grant on failed with the identical genuine
`permission denied` a plpgsql Function would (see KNOWN_ISSUES.md's Phase
3c entry).

### Model steps: `fn_infer`

A body asks a model for one thing at a time, by the name of a **step**:

```sql
DECLARE v_kind jsonb; v_title jsonb;
BEGIN
  v_kind := allgres_private.fn_infer('classify', p_args->'text');
  v_title := allgres_private.fn_infer('title', jsonb_build_object('text', p_args->'text', 'kind', v_kind));
  INSERT INTO public.tickets (kind, title) VALUES (v_kind->>'category', v_title #>> '{}');
  p_result := jsonb_build_object('ok', true);
END
```

What a step asks is kept outside the body, under **Model steps** in the
procedure's editor (or `procedures.steps.save` / `fn_set_procedure_step`):

| | |
|---|---|
| Instructions | What to do with the input. The input itself is passed as data, not as instructions. |
| Answer format | Blank for any text; `{"type":"text","one_of":["yes","no"],"max_length":80}`; or `{"type":"object","fields":{"category":{"type":"string","one_of":["bug","question"]},"note":{"type":"string","optional":true}}}`. Field types: string, number, boolean, array, object. |
| Check function | Optional: a PL/pgSQL function that judges each answer before the run goes on. See below. |
| Different inputs in one run | 4 unless changed: the first, and three more if the data changed while the run waited. Raise it for a step inside a loop. One run asks models at most 100 times. |
| Model | The cheaper model a trial found, if any (below); else its own provider and model, if set; else the procedure's model override; else the model the task runs on. |

`fn_infer` always returns `jsonb`; a text answer is a JSON string, so read it
with `v #>> '{}'`. An answer that does not fit the format is asked again with
the reason, as is a failed or lost request, three attempts in all. After that
(or at once for something asking again cannot fix, such as a refused key or no
model set) `fn_infer` raises an ordinary error the body may catch.

**The body runs more than once.** At a step without an answer the body stops,
everything it wrote is rolled back, and the model is asked in the background
like any other model call. When the answer is stored the body runs again from
the top and passes that step at once. So:

- while a model thinks, the worker does other work, and the 60-second limit
  counts only the body's own time;
- writes to the database are there once, from the last run;
- a value that differs on every run (the current time, a random number) must
  not be part of a step's input: pass it in `p_args` instead;
- `EXCEPTION WHEN OTHERS` does not catch the stop, and a body that names
  `assert_failure` in a handler is refused, because it would;
- after a database restart the stored answers are used again.

Tokens and cost are on each call's `outbound_calls` row (`kind = 'infer'`,
with the step's name), count toward the budget of the schedule that started the
work, and are added up per step in the editor. A person's approval of a run
covers its steps as they were: changing one asks again. Steps belong to the
procedure the agent runs; a procedure called from inside it uses that one's.

#### Checking a step's answer

The check function gets `{"step", "input", "answer", "expected"}` in `p_args`
and returns `{"pass": true, "reason": "..."}`. `expected` is the right answer
when a person gave one (in a trial), else null. It runs as the agent that runs
the procedure, read-only, for at most 5 seconds. A refused answer is asked again
with the reason, within the same three attempts. A check that breaks or cannot
tell stops nothing: the run goes on with the answer.

#### A cheaper model for a step

**Cheaper model** beside a step (in the procedure's editor, or in the
[kind of work](work-kinds.md) of a schedule that runs the procedure) opens its
page.

1. **Cases.** Each answered step leaves its input and answer there. Mark them
   right or wrong, with the right answer, or add your own. A case can be used
   when its right answer is known, or when the step has a check function. The
   newest 200 unjudged ones are kept; deleting a run deletes its cases.
2. **Start.** Choose the models, the number of cases (30 unless changed, at
   least 5) and the budget ($1 unless changed). **No other model is asked before
   this.** The inputs of the cases then go to the providers of these models. A
   model needs a price, must be allowed for the agent, and must be cheaper than
   the original one for this step's usual number of tokens.
3. **The trial.** The original model answers first. If it gets a case wrong, the
   trial ends: the right answers or the instructions are in doubt. Then the others
   follow, from the cheapest up. One wrong answer ends a model's turn, and the first
   to get every case right is assigned to the step. Home says when it is over.

An answer is right when it fits the format and the check function passes it;
without one, when it equals the right answer (every field of the format, for an
object). Free text is never written the same way twice, so such a step needs a
check function.

At work, an assigned model gets one answer. If it does not fit or does not pass,
the **original** model answers that step; the steps before it are not asked
again. Models between the two were never proven, so they do not answer it. An agent
that may not use the assigned model, or a model that is switched off, also means
the original one.

**Go back to the original model** undoes the assignment. So does any change of
the step's instructions, format, check function or model, which also stops a
running trial. Trial calls are at most two at a time, are not part of any run,
schedule budget or statistic, and go on after a restart.

**When an assigned model keeps being wrong.** Three wrong answers in its last
20, or in the last 20 a person judged, take it off the step at once. A model
that cannot be reached is not wrong. The original model does the step, and the
models above it that were approved in the same trial are tried on what that
trial left of its budget; the first to get every case right takes over. If there
is no such model or no money left, the original one stays. Home and the step's
page say what happened.

**Answers for a person.** Of a step without a check function, one answer in 10
is put first on its page, and Home counts them: nothing else would notice an
answer that fits the format and is wrong.

**Hints.** The step's page says when a model that is new, or whose price changed
since the last trial, is cheaper than the one in use (**Not now** puts that
away). No model is asked because of it. It also says when the last answers, at
least 20, all follow a simple rule: always the same, a field of the input as it
is, or decided by the value of one field. Then code can do the step.

30 right out of 30 means a model is right at least 9 times in 10 (95%
confidence); 5 out of 5 only says at least 55%.

### Outside functions: `fn_call`

A body calls an `http_get` or `mcp_call` Function **bound to the procedure**
(`functions.bind`) by its name:

```sql
DECLARE v_level jsonb;
BEGIN
  v_level := allgres_private.fn_call('read_level', '{"line": 3}');
  IF (v_level->>'level')::int > 80 THEN
    PERFORM allgres_private.fn_call('open_valve', '{"line": 3}');
  END IF;
  p_result := jsonb_build_object('answer', 'line 3 is at ' || (v_level->>'level'));
END
```

It waits as `fn_infer` does: the body stops, the call is made in the background,
and the body runs again from the top with the answer stored. It returns what the
tool returned (`structuredContent`, or its one text, as JSON when it is JSON), or
`{"status", "body"}` for an `http_get` Function, which takes no arguments.

A database write is undone when the body stops; what happened outside is not. So
a Function that **may write** is held to more. That is every `mcp_call` Function
except one whose tool a person confirmed as risk `read`:

| | |
|---|---|
| Sent once | The answer is stored under the call's name in the run, and later passes of the body use it. |
| Something else under the same name | The body ran again and would now send other arguments than it already sent: a person is asked first. Work arguments out from `p_args` and the data, not from the current time or a random number. |
| Twice on purpose | Give each call a name: `fn_call('open_valve', '{"line": 3}', p_name => 'second')`. |
| Approval | As when the agent calls it: a write or physical tool asks each time. The run waits meanwhile and other work goes on. |
| Outcome unknown (no answer, a server error, an unreadable answer, a killed worker) | Never sent again by itself. The run ends, a person is asked to look, and the agent goes on with the task after that. |
| Refused by the server (4xx, a JSON-RPC error, a tool error) | An ordinary error the body may catch. |

A tool that takes longer than one request may, if its server offers jobs, answer
hours later: the run waits and other work goes on (docs/mcp-servers.md, "Tools
that take long").

A call that only reads is made up to three times when the connection or the
server fails; then it raises an ordinary error. When a run breaks or hands over
after a write went out, the agent that takes over is told what was already done.
Steps and calls together are limited to 100 in one run. **Read only** is about
the database: it does not stop an outside write, which binding and approval do.
The third parameter, `p_environment`, is not used and must stay NULL.

### Handing over: `{"fallback": true}`

A body that meets something it was not written for should not guess. It ends
with

```sql
p_result := jsonb_build_object('fallback', true, 'reason', 'unknown region: ' || v_region);
RETURN;
```

and everything it wrote is rolled back, exactly as after an error. When an
agent ran the procedure, the agent gets the reason and goes on another way.
When a schedule ran it (next), the schedule's agent takes the work over.

### Run from a schedule

A schedule can do its work with a procedure instead of its agent (**Do it with**
in the schedule's form, or `procedure_id` and `procedure_args` in
`schedules.create`/`schedules.update`). No agent turn is spent; only model steps
call a model. The run is still a session of the schedule's agent, so its
permissions, execution rules, approvals and `max_concurrent_tasks` apply, and it
is seen in Activity like any other. The agent must have the permission for the
procedure when the schedule is saved.

- `p_args` is the schedule's arguments plus `scheduled_at`, the time the run was
  due. Use that instead of `now()` in a model step's input.
- The answer of the run is `p_result->>'answer'`, or the whole result as text.
- **If the procedure cannot do it** (it falls back, raises an error, or never
  finishes) its writes are undone and the agent goes on in the same task: it
  gets the schedule's goal, the reason, and the answers the model steps already
  gave. So keep the goal written for the agent. The Schedules page shows the
  reason of the last run that was handed over.
- The agent also does the work when the procedure is switched off, failed to
  build, or may no longer be run by the agent. While an edited procedure is
  being built, the run waits.
- A rule that denies the procedure, or a person who rejects its approval, ends
  the run: it is not handed over.

### A Procedure body's own `call_llm`-style helper: `fn_llm_complete`

**Use `fn_infer` in new procedures.** This older helper keeps the whole worker
waiting for the model (other tasks and the dashboard included) and records no
cost. It stays for procedures that already use it.

A Procedure body can ask an LLM something mid-pipeline, synchronously,
with `p_result := allgres_private.fn_llm_complete(p_messages, p_llm_config)`
— `p_messages` the same `[{"role":"user","content":"..."}]` shape
`fn_next_step`'s own turn loop builds, `p_llm_config` a required
`{"provider":"...","model":"..."}` naming a real, enabled provider (no
default from the calling agent's own policy: a Procedure body has no
readily available "which agent is this" once `SET LOCAL ROLE` has
already erased that from the role system for this session, so the
provider/model is fixed at authoring time, the same way `http_get`'s URL
or `mcp_call`'s tool name is). Named `fn_llm_complete`, not `call_llm` —
that string is already `fn_next_step`'s own `"action"` value for a
completely different thing (the main turn loop's own next-step verb),
and reusing it here would make every future mention ambiguous. Returns
`{"ok": true, "content": "...", "parsed": <jsonb-or-null>}` on success or
`{"ok": false, "error": "..."}` on a network-level failure (bad status,
timeout, unparsable body) — a plain value the body branches on with an
`IF`, not an exception; a misconfigured `p_llm_config` (no such provider,
disabled, no model) still raises, since that is an authoring bug to fix,
not a runtime condition. Unlike a Function or Procedure call, this is not
logged into `execution_logs` or `outbound_calls` — it is the Procedure's
own internal utility call, not a step in the visible agent/LLM
conversation, and (a known gap) its cost is not yet attributed to any
schedule's `spent_cost_usd` budget. Confirmed live: a real Procedure body
called `fn_llm_complete` against a real local HTTP endpoint and returned
its actual response, unwrapped, in the `procedure_result` log (see
KNOWN_ISSUES.md's Phase 3e entry).

This keeps the naming model clear: **Procedure** is the reusable
capability, now real code as well as a description; a **Function** is one
operation inside it — fixed for `http_get`, a real role-scoped PL/pgSQL
body for `plpgsql`, one remote tool call for `mcp_call`. A Procedure body
may only call something synchronous this way (another `plpgsql` Function,
ordinary SQL, or `fn_llm_complete`) or a model step — an `http_get`/`http_request`/
`mcp_call` Function needs a real outbound HTTP round trip, which a single
blocking `CALL` cannot wait on; that remains future work (see the v2
redesign notes in KNOWN_ISSUES.md).
