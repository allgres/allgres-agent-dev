//! Real PL/pgSQL Procedures -- the `run_procedure` action's other half
//! (see sql/control_plane.sql's `allgres_private.procedures` and this
//! module's close mirror, src/function_exec.rs, whose `dollar_quote`/
//! `valid_sql_ident` helpers this module reuses). Builds a Procedure's
//! real Postgres object as `allgres_function_admin`, and later calls it
//! as the invoking agent's own role -- identical reasoning to
//! src/function_exec.rs's own module comment, just `CALL` instead of
//! `SELECT` and an `INOUT` result parameter instead of a return value,
//! since PL/pgSQL procedures have no `RETURNS` clause of their own.
//! A procedure's own body calling a bound Function is an ordinary nested
//! statement in this same already-role-switched session -- no second
//! queue round trip, since the SET ROLE dance only exists to get *into*
//! this session in the first place, not for every call made once inside
//! it.

use crate::function_exec::{run_guarded_build, valid_sql_ident, with_fixed_role};
use crate::rpc::valid_uuid;
use crate::runtime_worker::drop_privileges;
use crate::sandbox::{PG_STATEMENT_TIMEOUT_ID, run_in_subtransaction_or, valid_pg_role};
use crate::{PROCEDURE_CALL_TIMEOUT_MS, SQL_CLAIM_LIMIT};
use pgrx::JsonB;
use pgrx::bgworkers::BackgroundWorker;
use pgrx::prelude::*;
use serde_json::{Value, json};

unsafe extern "C" {
    fn enable_timeout_after(id: std::ffi::c_int, delay_ms: std::ffi::c_int);
    fn disable_timeout(id: std::ffi::c_int, keep_indicator: bool);
}

pub(crate) fn claim_procedure_build_jobs(limit: i32) -> Value {
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            return json!({ "count": 0, "builds": [] });
        }
        Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_claim_procedure_builds($1)",
            &[limit.into()],
        )
        .ok()
        .flatten()
        .map(|j| j.0)
        .unwrap_or_else(|| json!({ "count": 0, "builds": [] }))
    })
}

/// Builds one Procedure's real Postgres object. `SECURITY INVOKER` is
/// fixed here, in the statement this function itself constructs, not
/// something the author's `body` can override -- same reasoning as
/// function_exec.rs's `run_function_build`. `INOUT p_result jsonb` is
/// the only way a PL/pgSQL procedure hands anything back to its caller
/// (procedures have no `RETURNS` clause); the body is expected to end by
/// assigning it, the same convention a plpgsql Function's body ending in
/// `RETURN` already establishes.
fn run_procedure_build(sql_ident: &str, body: &str) -> Result<(), String> {
    run_guarded_build(sql_ident, body, true)
}

fn submit_procedure_build_result(procedure_id: &str, outcome: Result<(), String>) {
    let (ok, error) = match outcome {
        Ok(()) => (true, None),
        Err(e) => (false, Some(e)),
    };
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            pgrx::warning!(
                "Allgres: skipping fn_complete_procedure_build for {} -- privilege drop failed",
                procedure_id
            );
            return;
        }
        if let Err(e) = Spi::run_with_args(
            "SELECT allgres_public.fn_complete_procedure_build($1::uuid, $2, $3)",
            &[procedure_id.into(), ok.into(), error.into()],
        ) {
            pgrx::warning!(
                "Allgres: fn_complete_procedure_build failed for {}: {}",
                procedure_id,
                e
            );
        }
    });
}

/// Claims and builds up to `SQL_CLAIM_LIMIT` pending Procedures. Same
/// tier and reasoning as pump_function_builds: SPI thread, one claim per
/// tick, `SQL_STATEMENT_TIMEOUT_MS`-bounded.
pub(crate) fn pump_procedure_builds() -> usize {
    let claimed = claim_procedure_build_jobs(SQL_CLAIM_LIMIT);
    let mut n = 0usize;
    let Some(builds) = claimed.get("builds").and_then(Value::as_array) else {
        return 0;
    };
    for b in builds {
        let (Some(procedure_id), Some(sql_ident), Some(body)) = (
            b.get("procedure_id").and_then(Value::as_str),
            b.get("sql_ident").and_then(Value::as_str),
            b.get("body").and_then(Value::as_str),
        ) else {
            continue;
        };
        if !valid_uuid(procedure_id) {
            continue;
        }
        let outcome = run_procedure_build(sql_ident, body);
        submit_procedure_build_result(procedure_id, outcome);
        n += 1;
    }
    n
}

pub(crate) fn claim_procedure_call_jobs(limit: i32) -> Value {
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            return json!({ "count": 0, "calls": [] });
        }
        Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_claim_procedure_calls($1)",
            &[limit.into()],
        )
        .ok()
        .flatten()
        .map(|j| j.0)
        .unwrap_or_else(|| json!({ "count": 0, "calls": [] }))
    })
}

/// Runs one already-built Procedure as the calling agent's own role, same
/// fallback-to-`allgres_sandbox` shape as run_function_call. `CALL proc(args,
/// result)` returns a one-row result exactly like `SELECT fn(args)`
/// does when the procedure has an OUT/INOUT parameter (documented
/// Postgres behavior since procedures were introduced in PG11) -- so the
/// same `Spi::get_one_with_args::<JsonB>` read that works for a Function
/// call also works here, just against a `CALL` statement instead of a
/// `SELECT`. The second argument is the INOUT parameter's initial value,
/// required syntactically even though the body always overwrites it.
/// Bounded by `PROCEDURE_CALL_TIMEOUT_MS`, not the shorter
/// `SQL_STATEMENT_TIMEOUT_MS` a plain Function call uses: unlike a
/// Function, a Procedure's body may call `allgres_private.fn_llm_complete`
/// (Phase 3e), a real synchronous HTTP round trip on this same thread.
///
/// A body that reaches a model step without a stored answer stops with
/// `Stopped::Waiting`: its writes are rolled back with the subtransaction, and
/// the model is asked by an HTTP thread (sql/procedure_infer.sql). The 60
/// seconds therefore cover only the time its own code runs.
fn run_procedure_call(
    call_id: &str,
    sql_ident: &str,
    args: &Value,
    pg_role: Option<&str>,
    read_only: bool,
) -> Result<Value, Stopped> {
    if !valid_sql_ident(sql_ident, "proc_") {
        return Err(Stopped::Failed("invalid sql_ident".to_string()));
    }
    let role = pg_role.filter(|r| valid_pg_role(r)).unwrap_or("allgres_sandbox");
    let sql = format!("CALL allgres_functions.{sql_ident}($1::jsonb, '{{}}'::jsonb)");
    let args = args.clone();
    BackgroundWorker::transaction(|| {
        run_in_subtransaction_or(|| {
            let dropped = drop_privileges()
                && Spi::run_with_args(
                    "SELECT allgres_private.begin_local_execution('procedure_calls', $1::uuid)",
                    &[call_id.into()],
                )
                .is_ok()
                // PostgreSQL lets no code inside turn this off again.
                && (!read_only || Spi::run("SET LOCAL transaction_read_only = on").is_ok())
                && Spi::run(&format!("SET LOCAL ROLE {role}")).is_ok()
                && Spi::run("SET LOCAL search_path = pg_temp").is_ok()
                && Spi::run(&format!(
                    "SET LOCAL statement_timeout = '{PROCEDURE_CALL_TIMEOUT_MS}ms'"
                ))
                .is_ok();
            if !dropped {
                return Err(Stopped::Failed("procedure role unavailable".to_string()));
            }
            unsafe {
                enable_timeout_after(PG_STATEMENT_TIMEOUT_ID, PROCEDURE_CALL_TIMEOUT_MS);
            }
            let r = with_fixed_role(|| {
                match Spi::get_one_with_args::<JsonB>(&sql, &[JsonB(args).into()]) {
                    Ok(Some(JsonB(v))) => Ok(v),
                    Ok(None) => Ok(Value::Null),
                    Err(e) => Err(Stopped::Failed(e.to_string())),
                }
            });
            unsafe {
                disable_timeout(PG_STATEMENT_TIMEOUT_ID, false);
            }
            match r {
                Ok(v) if v.get("fallback") == Some(&Value::Bool(true)) => Err(Stopped::Fallback(v)),
                r => r,
            }
        }, Stopped::from_error)
    })
}

/// Why a run ended without a result.
enum Stopped {
    /// At a model step that has no answer yet: `{"step": ..., "input": ...}`.
    Waiting(Value),
    /// The body returned `{"fallback": true, "reason": ...}`: it met something it
    /// was not written for. Its writes are rolled back, and the agent goes on.
    Fallback(Value),
    Failed(String),
}

impl Stopped {
    /// allgres_private.fn_infer's own exception. The body's code could raise the
    /// same one, which gains it nothing: the request is only a step name and an
    /// input, and fn_suspend_procedure_call checks both again.
    fn from_error(e: &pg_sys::panic::ErrorReportWithLevel) -> Self {
        if e.sql_error_code() == PgSqlErrorCode::ERRCODE_ASSERT_FAILURE
            && e.message() == "allgres: procedure is waiting for an answer"
            && let Some(request) = e.detail().and_then(|d| serde_json::from_str(d).ok())
        {
            return Stopped::Waiting(request);
        }
        Stopped::Failed(crate::sandbox::error_text(e))
    }
}

fn suspend_procedure_call(call_id: &str, request: Value) {
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            // The row stays 'in_flight' for fn_watchdog, as below.
            pgrx::warning!(
                "Allgres: skipping fn_suspend_procedure_call for call {} -- privilege drop failed",
                call_id
            );
            return;
        }
        if let Err(e) = Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_suspend_procedure_call($1::uuid, $2)",
            &[call_id.into(), JsonB(request).into()],
        ) {
            pgrx::warning!(
                "Allgres: fn_suspend_procedure_call failed for call {}: {}",
                call_id,
                e
            );
        }
    });
}

fn submit_procedure_call_result(call_id: &str, outcome: Result<Value, String>) {
    let (ok, result, error) = match outcome {
        Ok(v) => (true, Some(v), None),
        Err(e) => (false, None, Some(e)),
    };
    BackgroundWorker::transaction(|| {
        if !drop_privileges() {
            pgrx::warning!(
                "Allgres: skipping fn_complete_procedure_call for call {} -- privilege drop failed",
                call_id
            );
            return;
        }
        if let Err(e) = Spi::get_one_with_args::<JsonB>(
            "SELECT allgres_public.fn_complete_procedure_call($1::uuid, $2, $3, $4)",
            &[
                call_id.into(),
                ok.into(),
                result.map(JsonB).into(),
                error.into(),
            ],
        ) {
            pgrx::warning!(
                "Allgres: fn_complete_procedure_call failed for call {}: {}",
                call_id,
                e
            );
        }
    });
}

/// Claims up to `SQL_CLAIM_LIMIT` queued procedure calls and runs each to
/// completion. Same idle-backoff contract as pump_function_calls.
pub(crate) fn pump_procedure_calls() -> usize {
    let claimed = claim_procedure_call_jobs(SQL_CLAIM_LIMIT);
    let mut n = 0usize;
    let Some(calls) = claimed.get("calls").and_then(Value::as_array) else {
        return 0;
    };
    for call in calls {
        let (Some(call_id), Some(sql_ident)) = (
            call.get("call_id").and_then(Value::as_str),
            call.get("sql_ident").and_then(Value::as_str),
        ) else {
            continue;
        };
        if !valid_uuid(call_id) {
            continue;
        }
        let args = call.get("args").cloned().unwrap_or_else(|| json!({}));
        let pg_role = call.get("pg_role").and_then(Value::as_str);
        // Missing means the claim is older than this code: take the safe side.
        let read_only = call.get("read_only").and_then(Value::as_bool).unwrap_or(true);
        match run_procedure_call(call_id, sql_ident, &args, pg_role, read_only) {
            Ok(v) | Err(Stopped::Fallback(v)) => submit_procedure_call_result(call_id, Ok(v)),
            Err(Stopped::Failed(e)) => submit_procedure_call_result(call_id, Err(e)),
            Err(Stopped::Waiting(request)) => suspend_procedure_call(call_id, request),
        }
        n += 1;
    }
    n
}
