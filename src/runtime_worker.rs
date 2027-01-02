//! The `allgres runtime` background worker: SPI thread + a pool of HTTP
//! threads (see the crate-level doc comment in lib.rs for the two-worker
//! split). The SPI thread here only ever runs short transactions (pump,
//! RPC); every blocking network call happens on a pool thread in
//! `crate::outbound`, and sandboxed agent SQL runs in `crate::sandbox`,
//! on this same SPI thread since it needs SPI directly, with no enclosing
//! SECURITY DEFINER frame.

use crate::config::{bind_rpc_socket, configured_database, rpc_socket_path, socket_dir};
use crate::outbound::{HttpPool, Line, OutboundJob, OutboundQueue, OutboundResult, OUTBOUND_CANCEL_FLAGS};
use crate::rpc::{handle_rpc_stream, valid_uuid};
use crate::function_exec::{pump_function_builds, pump_function_calls, pump_work_checks};
use crate::procedure_exec::{pump_procedure_builds, pump_procedure_calls};
use crate::sandbox::pump_sql;
use crate::truncate_utf8;
use crate::{HTTP_TIMEOUT, MAX_RESPONSE_BYTES, PUMP_BUSY, PUMP_IDLE_MAX, PUMP_IDLE_MIN, VERSION};
use pgrx::bgworkers::{BackgroundWorker, SignalWakeFlags};
use pgrx::prelude::*;
use pgrx::JsonB;
use serde_json::{json, Value};
use std::fs;
use std::sync::atomic::Ordering;
use std::sync::mpsc::TryRecvError;
use std::time::{Duration, Instant};

/// Why the worker may not touch the control plane now; None when it may. A
/// library of one version must not run the SQL of another: between installing a
/// new package and `ALTER EXTENSION allgres UPDATE` (docs/upgrading.md) it waits.
pub(crate) fn not_ready() -> Option<String> {
    let installed = BackgroundWorker::transaction(|| {
        Spi::get_one::<String>("SELECT max(extversion) FROM pg_extension WHERE extname = 'allgres'").ok().flatten()
    });
    match installed {
        None => Some("extension_not_installed".to_string()),
        Some(v) if v != VERSION => Some(format!(
            "this database has allgres {v} and PostgreSQL runs the library of {VERSION}: \
             run ALTER EXTENSION allgres UPDATE, or restart PostgreSQL if that is done"
        )),
        Some(_) => None,
    }
}

/// Privilege drop, run at the top of every runtime transaction. The worker
/// connects as the bootstrap superuser so a not-yet-created role can never
/// crash-loop it at startup; this puts ordinary work back on `allgres_worker`.
/// Returns whether the drop actually landed. Every call site below checks
/// this and skips its own SPI calls when it is false, rather than
/// proceeding with `current_user` still the bootstrap superuser: this used
/// to only log a warning and continue regardless (silent before that, and
/// silently fail-open even after -- an external review caught the second
/// half). Most of what these call sites invoke is SECURITY DEFINER control-
/// plane functions, so which role called them does not change what runs
/// inside (SECURITY DEFINER always executes as the function's *owner*,
/// which "12. Grants"' ownership-transfer block makes allgres_owner, not
/// whoever is connected) -- but `run_sandboxed_sql` is the one path where
/// current_user is the actual, primary trust boundary (agent-generated SQL
/// runs as a top-level statement specifically so it *can* SET ROLE, see
/// "The SQL sandbox" in README), and treating every call site the same way
/// is what keeps that boundary from silently depending on which code path
/// happens to reach it, now or after some future change.
pub(crate) fn drop_privileges() -> bool {
    if std::env::var("ALLGRES_DROP_PRIVILEGES").as_deref() == Ok("0") {
        return true;
    }
    match Spi::get_one::<bool>("SELECT allgres.assume_worker_role()") {
        Ok(Some(true)) => true,
        Ok(Some(false)) => {
            pgrx::warning!("Allgres: assume_worker_role() reports the worker role is not ready");
            false
        }
        Ok(None) => {
            pgrx::warning!("Allgres: assume_worker_role() returned no result");
            false
        }
        Err(e) => {
            pgrx::warning!("Allgres: assume_worker_role() failed: {}", e);
            false
        }
    }
}

/// The SPI-thread half of real-time HTTP/LLM cancellation: for every
/// outbound call an HTTP thread is *currently* running (present in
/// `OUTBOUND_CANCEL_FLAGS`), check whether fn_cancel_session has since
/// marked its `outbound_calls` row 'lost' -- and if so, flip that call's
/// flag so `CancellableTransport` notices within one `CANCEL_POLL_INTERVAL`
/// instead of only when the request would otherwise time out on its own.
/// An HTTP thread must never touch Postgres itself (this module's own
/// header comment), which is exactly why this lives here instead of in
/// `perform_http`. A no-op query (empty id list) when nothing is in
/// flight, so this costs nothing on an idle worker.
fn propagate_outbound_cancellations() {
    let ids: Vec<String> = match OUTBOUND_CANCEL_FLAGS.lock() {
        Ok(map) => map.keys().cloned().collect(),
        Err(_) => return,
    };
    if ids.is_empty() {
        return;
    }
    let lost: Vec<String> = BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            return Vec::new();
        }
        match Spi::get_one_with_args::<JsonB>(
            "SELECT to_jsonb(allgres_public.fn_check_lost_outbound($1::text[]::uuid[]))",
            &[ids.into()],
        ) {
            Ok(Some(JsonB(v))) => v
                .as_array()
                .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect())
                .unwrap_or_default(),
            _ => Vec::new(),
        }
    });
    if lost.is_empty() {
        return;
    }
    if let Ok(map) = OUTBOUND_CANCEL_FLAGS.lock() {
        for call_id in &lost {
            if let Some(flag) = map.get(call_id) {
                flag.store(true, Ordering::Relaxed);
            }
        }
    }
}

/// Removes a little of what is past the time an admin set (sql/retention.sql;
/// nothing by default). True when there is more.
fn prune() -> bool {
    BackgroundWorker::transaction(|| {
        drop_privileges()
            && Spi::get_one::<bool>("SELECT (allgres_public.fn_prune()->>'more')::boolean")
                .unwrap_or_else(|e| {
                    pgrx::warning!("Allgres fn_prune: {}", e);
                    None
                })
                .unwrap_or(false)
    })
}

/// The calls on their way, and the threads they are on.
struct Calls {
    models: HttpPool,
    tools: HttpPool,
}

impl Calls {
    fn line(&mut self, line: Line) -> &mut HttpPool {
        match line {
            Line::Models => &mut self.models,
            Line::Tools => &mut self.tools,
        }
    }

    /// Takes over what the dashboard was told. A failed read changes nothing.
    fn resize(&mut self) {
        let Some(set) = BackgroundWorker::transaction(|| {
            if !drop_privileges() {
                return None;
            }
            Spi::get_one::<JsonB>("SELECT allgres_public.fn_calls_at_once()").ok().flatten()
        }) else {
            return;
        };
        for (pool, key) in [(&mut self.models, "models"), (&mut self.tools, "tools")] {
            if let Some(n) = set.0.get(key).and_then(Value::as_u64) {
                pool.resize(n as usize);
            }
        }
    }

    /// Free places. No more than that is claimed: a claimed call's time runs.
    fn room(&mut self, line: Line) -> i32 {
        let pool = self.line(line);
        pool.size().saturating_sub(pool.busy) as i32
    }

    fn done(&mut self, line: Line) {
        let busy = &mut self.line(line).busy;
        *busy = busy.saturating_sub(1);
    }

    /// Sends what was claimed to the threads; how many went. `kind` is for
    /// queues whose calls do not say which request they are.
    fn start(&mut self, claimed: &Value, queue: OutboundQueue, line: Option<Line>, kind: Option<&str>) -> usize {
        let mut n = 0;
        for call in claimed.get("calls").and_then(Value::as_array).into_iter().flatten() {
            let Some(id) = call.get("call_id").and_then(Value::as_str) else { continue };
            if !valid_uuid(id) {
                continue;
            }
            let mut call = call.clone();
            if let (Some(kind), Some(obj)) = (kind, call.as_object_mut()) {
                obj.entry("kind").or_insert_with(|| json!(kind));
            }
            let line = line.unwrap_or(match call.get("kind").and_then(Value::as_str) {
                Some("mcp" | "function") => Line::Tools,
                _ => Line::Models,
            });
            let pool = self.line(line);
            if pool.jobs.send(OutboundJob { call_id: id.to_string(), queue, call }).is_err() {
                break;
            }
            pool.busy += 1;
            n += 1;
        }
        n
    }
}

fn dispatch_and_claim(models: i32, tools: i32) -> Value {
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            return json!({ "count": 0, "calls": [] });
        }
        if let Err(e) = Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_watchdog($1)",
            &[(HTTP_TIMEOUT.as_secs() as i32 * 2).into()],
        ) {
            pgrx::warning!("Allgres: fn_watchdog failed: {}", e);
        }
        // Before dispatch, so a task a schedule creates now starts in this tick.
        if let Err(e) = Spi::get_one::<JsonB>("SELECT allgres_public.fn_run_schedules()") {
            pgrx::warning!("Allgres: fn_run_schedules failed: {}", e);
        }
        if let Err(e) = Spi::get_one::<JsonB>("SELECT allgres_public.fn_dispatch_tasks()") {
            pgrx::warning!("Allgres: fn_dispatch_tasks failed: {}", e);
        }
        Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_claim_outbound($1, NULL, $2)",
            &[models.into(), tools.into()],
        )
        .ok()
        .flatten()
        .map(|j| j.0)
        .unwrap_or_else(|| json!({ "count": 0, "calls": [] }))
    })
}

/// Claims queued OAuth token-exchange rows for the HTTP pool -- the client
/// secret is already resolved and merged into each call's body by
/// fn_claim_oauth itself (claim-time credential injection, the same shape as
/// dispatch_and_claim's fn_claim_outbound), so this is a plain claim with no
/// separate secret-fetch step here.
fn claim_oauth_jobs(limit: i32) -> Value {
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            return json!({ "count": 0, "calls": [] });
        }
        Spi::get_one_with_args::<JsonB>("SELECT allgres_public.fn_claim_oauth($1)", &[limit.into()])
            .ok()
            .flatten()
            .map(|j| j.0)
            .unwrap_or_else(|| json!({ "count": 0, "calls": [] }))
    })
}

/// Claims queued agent-identity embedding regeneration rows -- same claim
/// shape as claim_oauth_jobs, a different table (embedding_calls) with no
/// task_id, feeding the same HTTP pool. See allgres_private.
/// queue_agent_embedding's own comment for what this is regenerating and why
/// it never blocks an agent create/update on failure.
fn claim_agent_embedding_jobs(limit: i32) -> Value {
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            return json!({ "count": 0, "calls": [] });
        }
        Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_claim_agent_embedding($1)",
            &[limit.into()],
        )
        .ok()
        .flatten()
        .map(|j| j.0)
        .unwrap_or_else(|| json!({ "count": 0, "calls": [] }))
    })
}

/// Claims queued provider connectivity/model-listing probes -- same claim
/// shape as claim_agent_embedding_jobs, a different table (provider_probes)
/// with no task_id, feeding the same HTTP pool. See allgres_private.
/// fn_provider_probe_start's own comment for what queues these (Settings'
/// "Test connection" button) and why.
fn claim_provider_probe_jobs(limit: i32) -> Value {
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            return json!({ "count": 0, "calls": [] });
        }
        Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_claim_provider_probe($1)",
            &[limit.into()],
        )
        .ok()
        .flatten()
        .map(|j| j.0)
        .unwrap_or_else(|| json!({ "count": 0, "calls": [] }))
    })
}

/// Same claim shape for MCP discovery/health probes (mcp_probes): the
/// request body is a JSON-RPC tools/list, sent through the same "mcp"
/// handshake path an mcp_call Function uses.
fn claim_mcp_probe_jobs(limit: i32) -> Value {
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            return json!({ "count": 0, "calls": [] });
        }
        Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_claim_mcp_probe($1)",
            &[limit.into()],
        )
        .ok()
        .flatten()
        .map(|j| j.0)
        .unwrap_or_else(|| json!({ "count": 0, "calls": [] }))
    })
}

/// Questions put to a decision model (decision_asks): one POST each, no task.
fn claim_decision_ask_jobs(limit: i32) -> Value {
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            return json!({ "count": 0, "calls": [] });
        }
        Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_claim_decision_asks($1)",
            &[limit.into()],
        )
        .ok()
        .flatten()
        .map(|j| j.0)
        .unwrap_or_else(|| json!({ "count": 0, "calls": [] }))
    })
}

/// Completion for a question to the decision model. A failed privilege drop
/// leaves the row in flight; the next claim marks it lost, and the decision
/// stays with the person.
fn submit_decision_ask_result(call_id: &str, status: i32, body: &str) {
    let body = truncate_utf8(&body.replace('\0', ""), MAX_RESPONSE_BYTES).to_string();
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            pgrx::warning!(
                "Allgres: skipping fn_complete_decision_ask for call {} -- privilege drop failed",
                call_id
            );
            return;
        }
        if let Err(e) = Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_complete_decision_ask($1::uuid, $2, $3)",
            &[call_id.into(), status.into(), body.as_str().into()],
        ) {
            pgrx::warning!("Allgres: fn_complete_decision_ask failed for call {}: {}", call_id, e);
        }
    });
}

/// Questions of a trial of models for a procedure's step (sql/step_trials.sql).
fn claim_step_trial_jobs() -> Value {
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            return json!({ "count": 0, "calls": [] });
        }
        Spi::get_one::<JsonB>("SELECT allgres_public.fn_claim_step_trials()")
            .ok()
            .flatten()
            .map(|j| j.0)
            .unwrap_or_else(|| json!({ "count": 0, "calls": [] }))
    })
}

/// A failed privilege drop leaves the row in flight; a later claim asks again.
fn submit_step_trial_result(call_id: &str, status: i32, body: &str) {
    let body = truncate_utf8(&body.replace('\0', ""), MAX_RESPONSE_BYTES).to_string();
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            pgrx::warning!("Allgres: skipping fn_complete_step_trial for {} -- privilege drop failed", call_id);
            return;
        }
        if let Err(e) = Spi::run_with_args(
            "SELECT allgres_public.fn_complete_step_trial($1::uuid, $2, $3)",
            &[call_id.into(), status.into(), body.as_str().into()],
        ) {
            pgrx::warning!("Allgres: fn_complete_step_trial failed for {}: {}", call_id, e);
        }
    });
}

fn submit_http_result(call_id: &str, status: i32, body: &str) {
    // Postgres text cannot hold NUL; this is sanitisation, not escaping.
    let body = truncate_utf8(&body.replace('\0', ""), MAX_RESPONSE_BYTES).to_string();
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            // Not fn_complete_outbound's fault, and not a lost result: the
            // call stays 'in_flight' and fn_watchdog reclaims it as 'lost'
            // on the same timeout it already uses for a worker that died
            // mid-call -- the same recovery path, not a new failure mode.
            pgrx::warning!(
                "Allgres: skipping fn_complete_outbound for call {} -- privilege drop failed",
                call_id
            );
            return;
        }
        if let Err(e) = Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_complete_outbound($1::uuid, $2, $3)",
            &[call_id.into(), status.into(), body.as_str().into()],
        ) {
            pgrx::warning!("Allgres: fn_complete_outbound failed for call {}: {}", call_id, e);
        }
    });
}

/// Same completion shape as submit_http_result, for an OAuth token-exchange
/// call instead. fn_complete_oauth has no task_id to fall back on if the
/// privilege drop fails, so the same reasoning applies: leave the row
/// 'in_flight' and let fn_watchdog reclaim it as 'lost' rather than
/// recording under the bootstrap superuser.
fn submit_oauth_result(call_id: &str, status: i32, body: &str) {
    let body = truncate_utf8(&body.replace('\0', ""), MAX_RESPONSE_BYTES).to_string();
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            pgrx::warning!(
                "Allgres: skipping fn_complete_oauth for call {} -- privilege drop failed",
                call_id
            );
            return;
        }
        if let Err(e) = Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_complete_oauth($1::uuid, $2, $3)",
            &[call_id.into(), status.into(), body.as_str().into()],
        ) {
            pgrx::warning!("Allgres: fn_complete_oauth failed for call {}: {}", call_id, e);
        }
    });
}

/// Same completion shape again, for an agent-identity embedding call.
/// fn_complete_agent_embedding has no task_id to fall back on either, so the
/// same "leave it in_flight, let fn_watchdog reclaim it as lost" reasoning
/// applies on a privilege-drop failure.
fn submit_agent_embedding_result(call_id: &str, status: i32, body: &str) {
    let body = truncate_utf8(&body.replace('\0', ""), MAX_RESPONSE_BYTES).to_string();
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            pgrx::warning!(
                "Allgres: skipping fn_complete_agent_embedding for call {} -- privilege drop failed",
                call_id
            );
            return;
        }
        if let Err(e) = Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_complete_agent_embedding($1::uuid, $2, $3)",
            &[call_id.into(), status.into(), body.as_str().into()],
        ) {
            pgrx::warning!("Allgres: fn_complete_agent_embedding failed for call {}: {}", call_id, e);
        }
    });
}

/// Same completion shape again, for a provider connectivity/model-listing
/// probe. fn_complete_provider_probe has no task_id to fall back on either,
/// so the same "leave it in_flight, let fn_watchdog reclaim it as lost"
/// reasoning applies on a privilege-drop failure.
fn submit_provider_probe_result(call_id: &str, status: i32, body: &str) {
    let body = truncate_utf8(&body.replace('\0', ""), MAX_RESPONSE_BYTES).to_string();
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            pgrx::warning!(
                "Allgres: skipping fn_complete_provider_probe for call {} -- privilege drop failed",
                call_id
            );
            return;
        }
        if let Err(e) = Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_complete_provider_probe($1::uuid, $2, $3)",
            &[call_id.into(), status.into(), body.as_str().into()],
        ) {
            pgrx::warning!("Allgres: fn_complete_provider_probe failed for call {}: {}", call_id, e);
        }
    });
}

fn claim_mcp_oauth_jobs(limit: i32) -> Value {
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            return json!({ "count": 0, "calls": [] });
        }
        Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_claim_mcp_oauth($1)",
            &[limit.into()],
        )
        .ok()
        .flatten()
        .map(|j| j.0)
        .unwrap_or_else(|| json!({ "count": 0, "calls": [] }))
    })
}

/// Completion for an MCP sign-in request (finding the sign-in, registering a
/// client, exchanging a code, refreshing). No task_id; a failed privilege
/// drop leaves the row in_flight for fn_watchdog to reclaim.
fn submit_mcp_oauth_result(call_id: &str, status: i32, body: &str) {
    let body = truncate_utf8(&body.replace('\0', ""), MAX_RESPONSE_BYTES).to_string();
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            pgrx::warning!(
                "Allgres: skipping fn_complete_mcp_oauth for call {} -- privilege drop failed",
                call_id
            );
            return;
        }
        if let Err(e) = Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_complete_mcp_oauth($1::uuid, $2, $3)",
            &[call_id.into(), status.into(), body.as_str().into()],
        ) {
            pgrx::warning!("Allgres: fn_complete_mcp_oauth failed for call {}: {}", call_id, e);
        }
    });
}

/// Completion for an MCP discovery/health probe. No task_id, so a failed
/// privilege drop leaves the row 'in_flight' for fn_watchdog to reclaim.
fn submit_mcp_probe_result(call_id: &str, status: i32, body: &str) {
    let body = truncate_utf8(&body.replace('\0', ""), MAX_RESPONSE_BYTES).to_string();
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            pgrx::warning!(
                "Allgres: skipping fn_complete_mcp_probe for call {} -- privilege drop failed",
                call_id
            );
            return;
        }
        if let Err(e) = Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_complete_mcp_probe($1::uuid, $2, $3)",
            &[call_id.into(), status.into(), body.as_str().into()],
        ) {
            pgrx::warning!("Allgres: fn_complete_mcp_probe failed for call {}: {}", call_id, e);
        }
    });
}

pub(crate) fn dashboard_rpc(request: &str) -> String {
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            return json!({"ok": false, "error": "privilege_drop_failed"}).to_string();
        }
        Spi::get_one_with_args::<JsonB>(
            "SELECT allgres.dashboard_rpc($1::jsonb)",
            &[request.into()],
        )
        .ok()
        .flatten()
        .map(|j| j.0.to_string())
        .unwrap_or_else(|| json!({"ok": false, "error": "empty_rpc_result"}).to_string())
    })
}

#[unsafe(no_mangle)]
#[pg_guard]
pub extern "C-unwind" fn allgres_runtime_main(_arg: pg_sys::Datum) {
    BackgroundWorker::attach_signal_handlers(SignalWakeFlags::SIGHUP | SignalWakeFlags::SIGTERM);
    BackgroundWorker::connect_worker_to_spi(Some(&configured_database()), None);

    let rpc = match bind_rpc_socket() {
        Ok(l) => l,
        Err(e) => {
            pgrx::warning!("Allgres RPC bind failed ({}): {}", socket_dir().display(), e);
            return;
        }
    };
    if let Err(e) = rpc.set_nonblocking(true) {
        pgrx::warning!("Allgres RPC nonblocking failed: {}", e);
        return;
    }

    let (finished, results) = std::sync::mpsc::channel::<OutboundResult>();
    let mut calls =
        Calls { models: HttpPool::new(Line::Models, &finished), tools: HttpPool::new(Line::Tools, &finished) };
    let mut waiting = Some("extension_not_installed".to_string());
    let mut next_pump = Instant::now();
    let mut idle_delay = PUMP_IDLE_MIN;

    // How often the worker looks up from waiting to accept a dashboard request. A request
    // waits at most this long, so it is short; the work that touches the database every
    // round (cancel checks) has its own, slower, schedule below.
    const RPC_TICK: Duration = Duration::from_millis(20);
    const CANCEL_CHECK: Duration = Duration::from_millis(100);
    let mut next_cancel_check = Instant::now();
    const PRUNE_PAUSE: Duration = Duration::from_secs(10);
    const PRUNE_MORE: Duration = Duration::from_millis(250);
    let mut next_prune = Instant::now() + PRUNE_MORE;
    let mut pruning = false;
    while BackgroundWorker::wait_latch(Some(RPC_TICK)) {
        // 1. Dashboard RPC first: it must never queue behind network I/O.
        loop {
            match rpc.accept() {
                Ok((s, _)) => handle_rpc_stream(s, waiting.as_deref()),
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                Err(e) => {
                    pgrx::warning!("Allgres RPC accept: {}", e);
                    break;
                }
            }
        }

        // 2. Harvest whatever the HTTP threads finished since the last tick.
        loop {
            match results.try_recv() {
                Ok(r) => {
                    calls.done(r.line);
                    // A thread is free, and an answer may have given work.
                    idle_delay = PUMP_IDLE_MIN;
                    next_pump = next_pump.min(Instant::now() + PUMP_BUSY);
                    match r.queue {
                        OutboundQueue::Outbound => submit_http_result(&r.call_id, r.status, &r.body),
                        OutboundQueue::Oauth => submit_oauth_result(&r.call_id, r.status, &r.body),
                        OutboundQueue::AgentEmbedding => {
                            submit_agent_embedding_result(&r.call_id, r.status, &r.body)
                        }
                        OutboundQueue::ProviderProbe => {
                            submit_provider_probe_result(&r.call_id, r.status, &r.body)
                        }
                        OutboundQueue::McpProbe => submit_mcp_probe_result(&r.call_id, r.status, &r.body),
                        OutboundQueue::McpOauth => submit_mcp_oauth_result(&r.call_id, r.status, &r.body),
                        OutboundQueue::DecisionAsk => submit_decision_ask_result(&r.call_id, r.status, &r.body),
                        OutboundQueue::StepTrial => submit_step_trial_result(&r.call_id, r.status, &r.body),
                    }
                }
                Err(TryRecvError::Empty) | Err(TryRecvError::Disconnected) => break,
            }
        }

        // 2b. Real-time cancel: notice any in-flight outbound call an
        // operator just cancelled, every 100 ms (not gated by next_pump's
        // slower idle backoff below) so "stop" stays fast.
        if Instant::now() >= next_cancel_check {
            propagate_outbound_cancellations();
            next_cancel_check = Instant::now() + CANCEL_CHECK;
        }

        // 3. Pump, on its own schedule. Overdue calls and schedules are seen to
        // even when every thread is busy.
        if Instant::now() < next_pump {
            continue;
        }

        let was = std::mem::replace(&mut waiting, not_ready());
        if let Some(why) = waiting.as_ref().filter(|why| was.as_ref() != Some(*why)) {
            pgrx::warning!("Allgres worker is waiting: {}", why);
        }
        let ready = waiting.is_none();
        let mut queued = 0usize;

        if ready {
            calls.resize();
            let claimed = dispatch_and_claim(calls.room(Line::Models), calls.room(Line::Tools));
            queued += calls.start(&claimed, OutboundQueue::Outbound, None, None);
        }

        // 3b. OAuth token exchanges, on the same pool: an operator-initiated
        // dashboard action rather than an agent turn, so it is claimed
        // separately from dispatch_and_claim (fn_claim_oauth, not
        // fn_claim_outbound) but shares the threads for tools.
        if ready && calls.room(Line::Tools) > 0 {
            let claimed = claim_oauth_jobs(calls.room(Line::Tools));
            queued += calls.start(&claimed, OutboundQueue::Oauth, Some(Line::Tools), Some("oauth"));
        }

        // 3c. Agent-identity embedding regeneration -- an admin editing an
        // agent's system_prompt from the dashboard, not an agent turn, so
        // it is claimed separately (fn_claim_agent_embedding, not
        // fn_claim_outbound) but shares the same HTTP threads and capacity
        // budget as everything else here. Optional feature: if no
        // purpose='embedding' provider is configured, this claims nothing
        // every tick, which costs one cheap empty SELECT.
        if ready && calls.room(Line::Models) > 0 {
            let claimed = claim_agent_embedding_jobs(calls.room(Line::Models));
            queued += calls.start(&claimed, OutboundQueue::AgentEmbedding, Some(Line::Models), Some("embedding"));
        }

        // 3d. Provider connectivity/model-listing probes ("Test connection"
        // in Settings) -- same shape as 3c, a different table with no
        // task_id (fn_claim_provider_probe, not fn_claim_outbound), sharing
        // the same HTTP threads and capacity budget. kind is forced to
        // "function" here (not left to perform_http's "llm" default) because
        // this is a plain GET with no body -- the default POST-JSON branch
        // perform_http takes for "llm"/anything-not-"function"/"oauth" would
        // send this GET request a body it neither needs nor should have.
        if ready && calls.room(Line::Models) > 0 {
            let claimed = claim_provider_probe_jobs(calls.room(Line::Models));
            queued += calls.start(&claimed, OutboundQueue::ProviderProbe, Some(Line::Models), Some("function"));
        }

        // 3e. MCP discovery/health probes (mcp_probes): a tools/list over the
        // same "mcp" handshake an mcp_call Function uses, no task_id.
        if ready && calls.room(Line::Tools) > 0 {
            let claimed = claim_mcp_probe_jobs(calls.room(Line::Tools));
            queued += calls.start(&claimed, OutboundQueue::McpProbe, Some(Line::Tools), Some("mcp"));
        }

        // 3f. MCP sign-in requests; each claimed call carries its own kind.
        if ready && calls.room(Line::Tools) > 0 {
            let claimed = claim_mcp_oauth_jobs(calls.room(Line::Tools));
            queued += calls.start(&claimed, OutboundQueue::McpOauth, Some(Line::Tools), None);
        }

        // 3g. Questions to the decision model (decision_asks). The claimed
        // call is a plain JSON POST with its own headers.
        if ready && calls.room(Line::Models) > 0 {
            let claimed = claim_decision_ask_jobs(calls.room(Line::Models));
            queued += calls.start(&claimed, OutboundQueue::DecisionAsk, Some(Line::Models), None);
        }

        // 3h. Trials of models for a step. Last, and only when at least half of
        // the pool is free: a trial must not hold up real work.
        if ready && calls.models.busy < calls.models.size().div_ceil(2) {
            let claimed = claim_step_trial_jobs();
            queued += calls.start(&claimed, OutboundQueue::StepTrial, Some(Line::Models), None);
        }

        // 4. Sandboxed SQL.  This has to run right here on the SPI thread (see
        // the module doc comment), so it is claimed and executed one call at a
        // time rather than handed to the HTTP pool.
        let sql_ran = if ready { pump_sql() } else { 0 };

        // 5. Real PL/pgSQL Functions (src/function_exec.rs's own module
        // comment): a build (CREATE OR REPLACE FUNCTION as
        // allgres_function_admin) or a call (as the invoking agent's own
        // role) needs the exact same top-level SPI access sandboxed SQL
        // does, for the exact same reason, so both also run right here
        // rather than on the HTTP pool.
        let functions_ran = if ready { pump_function_builds() + pump_function_calls() + pump_work_checks() } else { 0 };

        // 6. Real PL/pgSQL Procedures (src/procedure_exec.rs) -- same tier,
        // same reasoning, just CALL instead of SELECT.
        let procedures_ran = if ready { pump_procedure_builds() + pump_procedure_calls() } else { 0 };

        // 7. Old records, in small rounds so that nobody waits for them.
        if ready && Instant::now() >= next_prune {
            pruning = prune();
            next_prune = Instant::now() + if pruning { PRUNE_MORE } else { PRUNE_PAUSE };
        }

        if queued > 0 || sql_ran > 0 || functions_ran > 0 || procedures_ran > 0 {
            idle_delay = PUMP_IDLE_MIN;
            next_pump = Instant::now() + PUMP_BUSY;
        } else {
            next_pump = Instant::now() + if pruning { PRUNE_MORE } else { idle_delay };
            idle_delay = (idle_delay * 2).min(PUMP_IDLE_MAX);
        }
    }

    // Dropping the sender releases the pool threads; the process is exiting, so
    // there is nothing to gain from joining a thread parked in a socket read.
    drop(calls);
    let _ = fs::remove_file(rpc_socket_path());
}
