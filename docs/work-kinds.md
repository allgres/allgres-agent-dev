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
| Different every time | Under 90% take the same steps in the same order. Left to the agent |
| Could be all code | Every step follows a rule |
| Part code, part model | Some steps read, judge or write |
| Needs an agent for now | A step delegates, or calls something outside the database |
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
   draft that writes fails. Its answer has to pass the answer format and the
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
  itself is done once. A procedure that may write is not compared.
- **It leaves 3 or more of its last 20 runs to the agent**: Home says so, and the
  kind of work lists the reasons. This goes for any procedure of a schedule that
  is a kind of work. The count starts again when the procedure is changed.

If the schedule's goal or agent is changed while a draft is open, it cannot be
approved until it is written again. An approved procedure stays read-only until an administrator
clears **Read only** in its editor. To go back, choose the agent under **Do it
with** in the schedule.

## Cost

The model calls of the run and of everything it delegated. The cost per right
result is shown only when every call has a known price; otherwise it is unknown,
not zero.
