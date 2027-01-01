//! One request to an MCP server over Streamable HTTP, whichever revision of the
//! protocol the server speaks.
//!
//! * 2025: `initialize`, then the request with the negotiated version and the
//!   session id the server gave.
//! * 2026-07-28: no handshake. Every request says its version, who asks and
//!   what the asker can handle in `_meta`, and repeats some of it in headers.
//!
//! A tool that takes long may answer with a task (a number to ask about later)
//! in both. The SQL side (sql/mcp_tasks.sql) keeps it and asks; what is here is
//! only how to say it. The number belongs to the session it was given in, so
//! such an answer also carries `allgres_wire`, and the questions bring it back.

use crate::outbound::read_response;
use crate::{truncate_utf8, HTTP_TIMEOUT, MAX_RESPONSE_BYTES};
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

const LEGACY: &str = "2025-11-25";
const MODERN: &str = "2026-07-28";

/// The JSON-RPC message in an MCP reply: plain JSON, or the last `data:` line
/// of a text/event-stream that parses as an object with a result or error.
pub(crate) fn mcp_message(text: &str) -> Option<Value> {
    if let Ok(v) = serde_json::from_str::<Value>(text) {
        return Some(v);
    }
    text.lines()
        .filter_map(|l| l.strip_prefix("data:"))
        .filter_map(|d| serde_json::from_str::<Value>(d.trim()).ok())
        .filter(|v| v.get("result").is_some() || v.get("error").is_some())
        .last()
}

/// Which revision each server speaks, by address, and when it was asked. A server
/// that speaks both would hold the connection if it were greeted the old way, so
/// each is asked first, and again now and then in case it was updated.
static MODERN_SERVERS: LazyLock<Mutex<HashMap<String, (bool, Instant)>>> = LazyLock::new(|| Mutex::new(HashMap::new()));
const ASK_AGAIN: Duration = Duration::from_secs(600);

struct Server<'a> {
    agent: &'a ureq::Agent,
    url: &'a str,
    headers: Option<&'a Map<String, Value>>,
    /// For the tool itself. What is asked around it is short.
    limit: Duration,
}

/// What the handshake settled: {"version": ..., "session": ...}.
type Wire = Value;

impl Server<'_> {
    fn send(&self, wire: &Wire, body: &Value) -> Result<ureq::http::Response<ureq::Body>, ureq::Error> {
        let method = body.get("method").and_then(Value::as_str).unwrap_or("tools/call");
        let limit = if method == "tools/call" { self.limit } else { HTTP_TIMEOUT };
        let mut req = self.agent.post(self.url).config().timeout_global(Some(limit)).build().header("mcp-method", method);
        let name = body.pointer("/params/name").or_else(|| body.pointer("/params/taskId")).and_then(Value::as_str);
        // A header cannot carry every name; a server that routes on it says so.
        if let Some(n) = name.filter(|n| n.bytes().all(|b| (0x20..0x7f).contains(&b))) {
            req = req.header("mcp-name", n);
        }
        for (k, v) in self.headers.into_iter().flatten() {
            if let Some(s) = v.as_str() {
                req = req.header(k, s);
            }
        }
        if let Some(v) = wire.get("version").and_then(Value::as_str) {
            req = req.header("mcp-protocol-version", v);
        }
        if let Some(s) = wire.get("session").and_then(Value::as_str) {
            req = req.header("mcp-session-id", s);
        }
        req.send_json(body)
    }

    /// Whether the server speaks 2026-07-28. Changes nothing on the server, so
    /// it is safe to ask one that does not. Err: it cannot be reached at all.
    fn is_modern(&self) -> Result<bool, String> {
        if let Some((modern, at)) = MODERN_SERVERS.lock().ok().and_then(|m| m.get(self.url).copied()) {
            if at.elapsed() < ASK_AGAIN {
                return Ok(modern);
            }
        }
        let question = json!({"jsonrpc": "2.0", "id": "allgres-discover", "method": "server/discover", "params": {}});
        let (status, text) = self.ask(&json!({"version": MODERN}), &question);
        if status == 0 {
            return Err(text);
        }
        let modern = mcp_message(&text)
            .and_then(|v| v.pointer("/result/supportedVersions")?.as_array().map(|a| a.iter().any(|x| x == MODERN)))
            .unwrap_or(false);
        // Being refused or overloaded says nothing about the revision.
        if !matches!(status, 401 | 403 | 429 | 500..=599) {
            if let Ok(mut m) = MODERN_SERVERS.lock() {
                m.insert(self.url.to_string(), (modern, Instant::now()));
            }
        }
        Ok(modern)
    }

    /// The request itself, on terms already settled.
    fn ask(&self, wire: &Wire, body: &Value) -> (i32, String) {
        let mut body = body.clone();
        if wire.get("version").and_then(Value::as_str) == Some(MODERN) {
            if let Some(params) = body.as_object_mut().map(|b| b.entry("params").or_insert_with(|| json!({}))).and_then(Value::as_object_mut) {
                // Here the server decides which calls become tasks.
                params.remove("task");
                params.insert("_meta".into(), json!({
                    "io.modelcontextprotocol/protocolVersion": MODERN,
                    "io.modelcontextprotocol/clientInfo": {"name": "allgres", "version": env!("CARGO_PKG_VERSION")},
                    "io.modelcontextprotocol/clientCapabilities": {"extensions": {"io.modelcontextprotocol/tasks": {}}}
                }));
            }
        }
        match self.send(wire, &body) {
            Ok(r) => {
                let (status, text) = read_response(r);
                (status, with_wire(wire, &body, text))
            }
            Err(e) => (0, e.to_string()),
        }
    }
}

/// Adds the terms to an answer that is a task, or is about one.
fn with_wire(wire: &Wire, body: &Value, text: String) -> String {
    let about_a_task = body.get("method").and_then(Value::as_str).is_some_and(|m| m.starts_with("tasks/"));
    if !about_a_task && !text.contains("taskId") {
        return text;
    }
    match mcp_message(&text) {
        Some(Value::Object(mut m)) if about_a_task || m.get("result").is_some_and(|r| r.get("taskId").is_some() || r.pointer("/task/taskId").is_some()) => {
            m.insert("allgres_wire".into(), wire.clone());
            Value::Object(m).to_string()
        }
        _ => text,
    }
}

/// Status 0: the request went out and what came of it is unknown. -1: it never did.
pub(crate) fn mcp_exchange(
    agent: &ureq::Agent,
    url: &str,
    headers: Option<&Map<String, Value>>,
    body: &Value,
    known: Option<&Value>,
    limit: Duration,
) -> (i32, String) {
    let server = Server { agent, url, headers, limit };
    if let Some(wire) = known.filter(|w| w.get("version").is_some_and(Value::is_string)) {
        let answer = server.ask(wire, body);
        // The session is over: make a new one. Only questions come here, so
        // nothing is done twice.
        if !(matches!(answer.0, 400 | 404) && wire.get("session").is_some_and(Value::is_string)) {
            return answer;
        }
    }

    let modern = json!({"version": MODERN});
    let asked = Instant::now();
    match server.is_modern() {
        Ok(true) => return server.ask(&modern, body),
        Ok(false) => {}
        // Hung up on, perhaps for a question it does not know: greet it. But not
        // after a long silence, which would leave no time for the call itself.
        Err(_) if asked.elapsed() < Duration::from_secs(10) => {}
        Err(e) => return (-1, truncate_utf8(&format!("MCP server not reached: {e}"), MAX_RESPONSE_BYTES).to_string()),
    }

    let initialize = json!({
        "jsonrpc": "2.0", "id": "allgres-initialize", "method": "initialize",
        "params": {
            "protocolVersion": LEGACY,
            "capabilities": {},
            "clientInfo": {"name": "allgres", "version": env!("CARGO_PKG_VERSION")}
        }
    });
    let failed = |text: String| (-1, truncate_utf8(&text, MAX_RESPONSE_BYTES).to_string());
    let response = match server.send(&json!({}), &initialize) {
        Ok(r) => r,
        Err(e) => return failed(format!("MCP initialize failed: {e}")),
    };
    let ok = response.status().is_success();
    let session = response.headers().get("mcp-session-id").and_then(|h| h.to_str().ok()).map(str::to_string);
    let (status, text) = read_response(response);
    if status == 0 {
        return (-1, text);
    }
    if !ok {
        return match status {
            400 | 404 | 405 => server.ask(&modern, body),
            // The caller needs to tell "log in" from "unreachable".
            401 | 403 => (status, truncate_utf8(&text, MAX_RESPONSE_BYTES).to_string()),
            _ => failed(format!("MCP initialize rejected: {text}")),
        };
    }
    let init = mcp_message(&text).unwrap_or(Value::Null);
    if init.pointer("/error/code").and_then(Value::as_i64) == Some(-32601) {
        return server.ask(&modern, body);
    }
    if init.get("result").is_none() || init.get("error").is_some() {
        return failed(format!("MCP initialize failed: {text}"));
    }

    let mut wire = json!({"version": init.pointer("/result/protocolVersion").and_then(Value::as_str).unwrap_or(LEGACY)});
    if let Some(s) = session {
        wire["session"] = json!(s);
    }
    match server.send(&wire, &json!({"jsonrpc":"2.0","method":"notifications/initialized"})) {
        Ok(r) if r.status().is_success() => {}
        Ok(_) => return (-1, "MCP initialized notification rejected".into()),
        Err(e) => return (-1, format!("MCP initialized notification failed: {e}")),
    }
    let mut body = body.clone();
    if init.pointer("/result/capabilities/tasks/requests/tools/call").is_none() {
        // A tool may say it takes tasks while its server does not.
        if let Some(params) = body.pointer_mut("/params").and_then(Value::as_object_mut) {
            params.remove("task");
        }
    }
    server.ask(&wire, &body)
}
