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

## Cost

The model calls of the run and of everything it delegated. The cost per right
result is shown only when every call has a known price; otherwise it is unknown,
not zero.
