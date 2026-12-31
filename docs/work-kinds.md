# Kinds of work

A kind of work is something that repeats: **one schedule**, or **one agent that
does one thing**. Register it (**Kinds of work** in the menu, or **Analyze**
beside a schedule) and Allgres shows whether its results are right, what a right
one costs, and which of its steps could be code. Registering it does not change
how the work runs, and calls no model.

This is the first part of [adaptive execution](adaptive-execution.md): trying
cheaper models and turning steps into code both need to know what "right" is.

## What counts as a run

- A schedule: the first task of each session it started.
- An agent: every other task it finished, also those another agent delegated to
  it. What people say to it in a chat or a room is left out. A schedule that is
  registered itself keeps its own runs.

The last 50 finished runs are taken in when the kind is made, and each new one as
it finishes.

## Is it right?

| | |
|---|---|
| The run failed | wrong |
| Answer format | An answer that does not fit is wrong. One that fits is still not proven right. Same shape as a [model step's](procedures.md) format. |
| Check function | Its word counts, for runs that finish after it was chosen |
| A person | **Right** or **Wrong**. This stands above everything else |

A run that none of these decided is *not judged*, and one whose check broke is
*cannot tell*. Neither counts in the rate.

### The check function

An ordinary PL/pgSQL [function](procedures.md). `p_args` holds `goal`, `answer`
(text), `result` (what a procedure returned, if one did the work) and
`finished_at`. It returns `{"pass": true, "reason": "..."}`.

```sql
DECLARE v_total numeric;
BEGIN
  SELECT sum(amount) INTO v_total FROM public.sales WHERE day = (p_args->>'finished_at')::date - 1;
  RETURN jsonb_build_object('pass', position(v_total::text IN p_args->>'answer') > 0,
                            'reason', 'the total is ' || v_total);
END;
```

It runs as the agent that did the work, so it sees the data that agent may see,
in a read-only transaction and with the usual 5 second limit. The agent does not
need a permission for it. An error, a timeout or any other answer is *cannot
tell*, never *wrong*.

### A person's word

**Wrong** can take the right answer with it. Right answers are kept as cases to
try models on later. Each word is a [decision record](decision-records.md) of the
point `work_result`.

## What it looks like

From the last 30 runs that were not wrong (at least 5):

| | |
|---|---|
| Different every time | Under 90% take the same steps in the same order. Left to the agent, perhaps on a [cheaper model](#a-cheaper-model-for-the-agent) |
| Could be all code | Every step follows a rule |
| Part code, part model | Some steps read, judge or write |
| Needs an agent for now | A step delegates, or calls an address of the agent's own choosing (`http_request`) |
| Already a procedure | A [scheduled procedure](procedures.md#run-from-a-schedule) does it. Its model steps are listed, each with a way to a [cheaper model](procedures.md#a-cheaper-model-for-a-step) |

A query that is always the same but for its values, arguments that were in the
goal or an earlier result, and an answer that was in an earlier result are
guessed to be code. These are guesses from the log. Nothing is decided by them.

## Turn it into a procedure

For a schedule's work that could be all or part code, an administrator can have
the [creator](creator.md) write the procedure: open the kind of work and press
**Start** under **Turn it into a procedure**. Nothing is asked before that.

1. **Written.** The creator is sent the goal, the description and what the agent
   did in up to five past runs. Those runs go to the provider of the model picked
   there. The other past runs are kept from it. A body that breaks a rule or does
   not compile goes back to it with the reason.
2. **Tried.** The draft does the past runs again, and each new run right after
   the agent. It runs as the schedule's agent in a **read-only transaction**: a
   draft that writes fails. A function outside the database that may write (an
   MCP tool not confirmed as `read`) is **not called**: what the draft would send
   is compared with what the agent sent in that run, and it gets the answer the
   agent got. A draft that would send something else, or leaves a write out, is
   wrong. A read the agent also made gets the same recorded answer; any other
   read is made. The draft's answer has to pass the answer format and the
   check function; without a check function it has to be the agent's answer (or
   the right one a person gave), spaces aside. The agent goes on doing the work,
   and nothing of a trial counts in its results, success rate or schedule budget.
3. **Judged.** An answer in other words is for a person: **Right**, **Wrong** or
   **Leave out**. So is a past run that the check function refuses, because the
   data may have changed since.
4. **Written again.** Once by itself if the trial found something broken or wrong
   and no person has judged a run yet; otherwise only when a person asks, with a
   note if they like. All runs are tried again.
5. **Approved.** Possible once enough runs the creator had not seen are right (30
   by default, 3 to 100) and none is wrong or open. From the next run on the
   schedule runs the procedure; a run it cannot do goes to the agent
   ([handing over](procedures.md#handing-over-fallback-true)).

After the approval an outside write goes out once in each run, and asks for a
person's approval as it did when the agent made it
([outside functions](procedures.md#outside-functions-fn_call)).

A past run is given its own time as `p_args->>'scheduled_at'`. A body that uses
it finds the data of that day.

Model steps are asked for real while trying, on the agent's model. That and the
writing are paid from the draft's budget (1 dollar by default). Nothing more is
started once it is spent; a call already on its way can go a little over. Calls
of a model without a price cannot be counted.

### After the approval

- **Something it was proven under changes**: the schedule's goal or agent, the
  agent's instructions or permissions, or the kind's answer format or check
  function. From the next run on the agent does the work again; Home and the kind
  of work say what changed. **Try it again** starts a new proof with its own
  budget: only runs under today's goal, agent and instructions count, and a
  person approves the procedure once more. Changing it back also ends it.
  The permissions for procedures approved this way are not counted as a change.
- **One run in 20 is done by the agent**, as before the approval, and the
  procedure does the same work beside it, only reading. This finds answers that
  are wrong without an error. A difference is for a person to judge. The work
  itself is done once: an outside write of the procedure is compared, not sent.
  A procedure that may write to the database is not compared.
- **It leaves 3 or more of its last 20 runs to the agent**: Home says so, and the
  kind of work lists the reasons. This goes for any procedure of a schedule that
  is a kind of work. The count starts again when the procedure is changed.

If the schedule's goal or agent is changed while a draft is open, it cannot be
approved until it is written again. An approved procedure stays read-only until an administrator
clears **Read only** in its editor. To go back, choose the agent under **Do it
with** in the schedule.

## A cheaper model for the agent

For work that stays with an agent: it takes other steps each time, only an agent
can do it, or the kind of work is an agent and not a schedule. Open the kind of
work, choose models under **Find a cheaper model** and press **Start**. That is
the approval: these models, this many runs (30 by default, 5 to 200), this budget
(1 dollar by default), and that the one that passes is put to work. **No other
model is asked before it.** From then on the goals of new runs, and what is read
for them, go to the providers of these models.

1. **Side by side.** The agent does the real work on its own model, also if
   another was assigned before. When a run is done, the cheapest model left does
   the same work again, as the same agent, with the goal word for word.
2. **Only reading.** The run of a model that is tried may answer, query the
   sandbox, search, recall, read a URL, call an MCP tool marked as *read* that
   needs no approval, run a read-only procedure, and call a PL/pgSQL function,
   which runs in a read-only transaction. Anything else is refused when it asks
   for it and once more right before it would run: handing work over, remembering,
   asking a person, creating, sending. A GET request counts as reading; if a URL
   you allow changes something on GET, do not try models on that work.
   - A model that wants to write where the agent did not is out.
   - A run in which the agent itself did one of these things is left out of the
     trial. The page says how many were left out because of a write that only
     showed while trying. If every run writes, no trial can start.
3. **Compared.** The answer has to pass the answer format and the check function.
   Without a check function it has to be the agent's answer, spaces aside; other
   words are for a person: **Right** or **Wrong**. After five open answers the
   trial waits for them.
4. **One wrong run ends a model's turn**, and the next cheapest goes on. The first
   to get all runs right is assigned. A model that cannot be reached is passed by.
   The trial ends when the agent's own model is wrong, when the next run could go
   over the budget, when something the trial holds for changes, or on **Stop**.

Models that are not cheaper for a usual run, that have no price, or that the
agent may not use cannot be tried. The runs of a trial are sessions named "Trying
…"; they do not count in the results, the agent's success rate, its failures or
its limit of tasks at once. Their cost is the trial's.

### The assigned model at work

A person's choice wins: the model of the agent, then the assigned one, then *My
model* and a model picked for the task. A task that had begun keeps its model.

- **Its answer is checked before the task is done**: by the answer format, then
  the check function. The task stays *running* meanwhile. If the check breaks or
  takes over 90 seconds, the answer is let through, as for any other run.
- **When it is wrong, or cannot go on, the agent's own model goes on in the same
  task.** It sees what was done, so nothing has to be done twice.
- **Three wrong in its last 20 answers** (or in the last 20 a person judged) take
  it off. The models above it from the same approval are tried on the money left;
  without any, the agent's own model stays. A model out of reach is not wrong.
- **Something it was proven under changes**: the goal, the agent, its model,
  instructions or permissions, the answer format or the check function. The
  agent's own model does the work until the models are tried again or the change
  is undone.
- **Without a check function one answer in 10 is put to a person.** Between those,
  nothing notices a wrong answer: give the work a check function if a wrong one
  costs much.

Home says when a trial ended, answers wait for you, a model was taken off or is
not used, or a cheaper model came along. Actions: `work.trial_start`,
`work.trial_stop`, `work.trial_judge`, `work.unassign`, `work.dismiss_models`.

## Cost

The model calls of the run and of everything it delegated. The cost per right
result is shown only when every call has a known price; otherwise it is unknown,
not zero.
