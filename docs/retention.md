# How long records are kept

Allgres keeps every record forever unless an admin says otherwise. Under
**Settings → How long to keep records** an admin can give a number of days for
each of three kinds; an empty box means forever.

| Kind | What is removed when its days have passed |
|---|---|
| Finished work | Work that is not part of a chat (started by a person, a schedule, a team, an event or from a room), from its start to its result: the tasks, their steps, their calls to models and tools, the approvals in them, what was measured about them. Inbound events that were handled. Searches for a capability. |
| Chats and room messages | Conversations in which nothing was written for that long, with everything the agents did in them. Messages in rooms and channels. The room itself stays. |
| Audit log and decision records | Entries of the audit log; decision records with their labels. |

The days count from the last time something happened, not from the start.

## What always stays

- Work that is still going on or waits for a person, whatever its age: an
  unfinished task, an open approval, a proposal nobody has decided.
- Work that a running model trial or an open procedure draft is using.
- Agents, abilities, schedules, people, memories, notes, rooms, and the models
  chosen by earlier trials. The examples and measurements that came from removed
  work go with it, so a kind of work that runs rarely needs enough days to
  gather what a later trial compares against.

## How it works

The worker looks at 100 pieces of work at a time, removes what may go and then
sees to its other work. While there is a backlog it does so four times a second;
when it has been through everything it starts over ten minutes later. A change
of the setting is taken up within seconds.
Before saving, the page says how much the new numbers would remove at once.
**Removed records cannot be brought back** except from a backup
([backup-and-restore.md](backup-and-restore.md)).

The step log, the audit log and the decision records still refuse every other
change: nobody can delete or edit an entry that is within its time, whatever
role they use, short of the owner of the database changing the schema.
Changing the number of days is itself written to the audit log.

PostgreSQL reuses the space of removed rows for new ones, so the files stop
growing but do not become smaller by themselves. To give the space back to the
system after removing a lot, run `VACUUM FULL` or `pg_repack` on the large
tables (`allgres_private.execution_logs`, `allgres_private.outbound_calls`) at
a quiet time.

From SQL, as a superuser:

```sql
SELECT allgres_public.fn_set_retention(90, NULL, 365);  -- work, chats, audit; NULL = forever
SELECT allgres_public.fn_retention(90, NULL, 365);      -- the setting, and what these days would remove
```
