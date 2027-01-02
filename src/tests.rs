//! Unit tests for the pure request/auth/parsing logic across the split
//! modules -- no database needed. Run with `cargo pgrx test --features pg17`.

use crate::http_protocol::{parse_http_request, HttpRequest};
use crate::rpc::valid_uuid;
use crate::sql_parser::{analyze_dump, node_body, paren_body, quoted_strings, read_token};
use crate::truncate_utf8;
use crate::web::{
    auth_failures_exceeded, authorized, check_exposure, consume_sse_ticket, constant_time_eq,
    allowed_hosts, csrf_ok, host_allowed, mint_sse_ticket, percent_decode, rate_limited, record_auth_failure, WebConfig,
    RATE_AUTH_FAIL_LIMIT, RATE_GENERAL_LIMIT, RATE_GENERAL_WINDOW, RATE_LIMIT, SSE_TICKETS,
};
use crate::{CANVAS_HTML, DASHBOARD_HTML, I18N_PACKS, SSE_TICKET_TTL};
use std::net::IpAddr;
use std::path::PathBuf;
use std::time::{Duration, Instant};

#[test]
fn mcp_server_that_hangs_up_on_an_unknown_question_is_still_greeted() {
    use std::io::{Read, Write};
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("test listener");
    let port = listener.local_addr().expect("address").port();
    let server = std::thread::spawn(move || loop {
        let (mut stream, _) = listener.accept().expect("MCP request");
        stream.set_read_timeout(Some(Duration::from_secs(5))).expect("timeout");
        let mut seen = String::new();
        let mut buf = [0u8; 4096];
        while !seen.contains("server/discover") && !seen.contains("\"initialize\"") {
            let n = stream.read(&mut buf).expect("read");
            assert!(n > 0, "{seen}");
            seen.push_str(&String::from_utf8_lossy(&buf[..n]));
        }
        if seen.contains("\"initialize\"") {
            write!(stream, "HTTP/1.1 403 Forbidden\r\nContent-Length: 2\r\nConnection: close\r\n\r\nno").expect("answer");
            return;
        }
    });
    let call = serde_json::json!({
        "kind": "mcp", "url": format!("http://127.0.0.1:{port}/mcp"), "allow_private": true,
        "body": {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"ping","arguments":{}}}
    });
    assert_eq!(crate::outbound::perform_http("mcp-hangup", &call), (403, "no".to_string()));
    server.join().expect("MCP fixture");
}

#[test]
fn mcp_streamable_http_negotiates_and_carries_session() {
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;

    let listener = TcpListener::bind("127.0.0.1:0").expect("test listener");
    let port = listener.local_addr().expect("address").port();
    let server = std::thread::spawn(move || {
        for step in 0..8 {
            let (mut stream, _) = listener.accept().expect("MCP request");
            stream.set_read_timeout(Some(Duration::from_secs(5))).expect("timeout");
            let mut reader = BufReader::new(stream.try_clone().expect("clone stream"));
            let mut line = String::new();
            reader.read_line(&mut line).expect("request line");
            assert!(line.starts_with("POST /mcp HTTP/1.1"));
            let mut content_length = 0;
            let mut session = None;
            loop {
                line.clear();
                reader.read_line(&mut line).expect("header");
                if line == "\r\n" { break; }
                let lower = line.to_ascii_lowercase();
                if let Some(value) = lower.strip_prefix("content-length:") {
                    content_length = value.trim().parse::<usize>().expect("length");
                }
                if let Some(value) = lower.strip_prefix("mcp-session-id:") {
                    session = Some(value.trim().to_string());
                }
            }
            let mut body = vec![0; content_length];
            reader.read_exact(&mut body).expect("body");
            let message: serde_json::Value = serde_json::from_slice(&body).expect("JSON-RPC");
            assert_eq!(session.as_deref(), [None, None, Some("s1"), Some("s1"), Some("old"), None, Some("s1"), Some("s1")][step]);
            let method = message["method"].as_str().unwrap_or("");
            assert_eq!(method, ["server/discover", "initialize", "notifications/initialized", "tools/call",
                "tasks/get", "initialize", "notifications/initialized", "tasks/get"][step]);
            let (status, response) = match (step, method) {
                (0, _) => ("400 Bad Request", ""),
                (4, _) => ("404 Not Found", ""),
                (_, "initialize") => ("200 OK", r#"{"jsonrpc":"2.0","id":"allgres-initialize","result":{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"fixture","version":"1"}}}"#),
                (_, "notifications/initialized") => ("202 Accepted", ""),
                (_, "tools/call") => {
                    // This server does not say it takes tasks, whatever the tool said.
                    assert_eq!(message["params"], serde_json::json!({"name":"ping","arguments":{}}));
                    ("200 OK", r#"{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"ok"}]}}"#)
                }
                _ => ("200 OK", r#"{"jsonrpc":"2.0","id":"allgres-get","result":{"taskId":"n","status":"working"}}"#),
            };
            let headers = format!("HTTP/1.1 {status}\r\nContent-Type: application/json\r\nMcp-Session-Id: s1\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", response.len());
            stream.write_all(headers.as_bytes()).expect("response headers");
            stream.write_all(response.as_bytes()).expect("response body");
        }
    });
    let call = serde_json::json!({
        "kind": "mcp", "url": format!("http://127.0.0.1:{port}/mcp"),
        "allow_private": true,
        "body": {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"ping","arguments":{},"task":{"ttl":1}}}
    });
    let (status, body) = crate::outbound::perform_http("mcp-test", &call);
    assert_eq!(status, 200, "{body}");
    assert!(body.contains("\"text\":\"ok\""));
    // A question on a session that is over: a new one is made, and told.
    let ask = serde_json::json!({
        "kind": "mcp", "url": format!("http://127.0.0.1:{port}/mcp"), "allow_private": true,
        "wire": {"version": "2025-06-18", "session": "old"},
        "body": {"jsonrpc":"2.0","id":"allgres-get","method":"tasks/get","params":{"taskId":"n"}}
    });
    let (status, body) = crate::outbound::perform_http("mcp-test", &ask);
    assert_eq!(status, 200, "{body}");
    let answer: serde_json::Value = serde_json::from_str(&body).expect("JSON");
    assert_eq!(answer["allgres_wire"], serde_json::json!({"version": "2025-06-18", "session": "s1"}));
    server.join().expect("fixture server");
}


fn req(raw: &str) -> HttpRequest {
    parse_http_request(raw.as_bytes()).expect("parses")
}

#[test]
fn parses_method_path_headers_and_body() {
    let r = req("POST /api/v1/run?x=1 HTTP/1.1\r\nHost: a:8088\r\nContent-Length: 2\r\n\r\n{}");
    assert_eq!(r.method, "POST");
    assert_eq!(r.route(), "/api/v1/run");
    assert_eq!(r.query(), "x=1");
    assert_eq!(r.header("host"), Some("a:8088"));
    assert_eq!(r.body, "{}");
}

#[test]
fn header_lookup_is_case_insensitive() {
    let r = req("GET / HTTP/1.1\r\nX-Allgres-Client: dashboard\r\n\r\n");
    assert_eq!(r.header("x-allgres-client"), Some("dashboard"));
    assert_eq!(r.header("X-ALLGRES-CLIENT"), Some("dashboard"));
}

#[test]
fn truncated_request_is_rejected() {
    assert!(parse_http_request(b"GET / HTTP/1.1\r\nHost: a").is_none());
}

#[test]
fn constant_time_eq_matches_semantics_of_eq() {
    assert!(constant_time_eq(b"secret", b"secret"));
    assert!(!constant_time_eq(b"secret", b"secreT"));
    assert!(!constant_time_eq(b"secret", b"secret1"));
    assert!(constant_time_eq(b"", b""));
}

#[test]
fn csrf_requires_custom_header_on_api_calls() {
    assert!(!csrf_ok(&req("GET /api/v1/tasks HTTP/1.1\r\nHost: a\r\n\r\n")));
    assert!(csrf_ok(&req(
        "GET /api/v1/tasks HTTP/1.1\r\nHost: a\r\nX-Allgres-Client: dashboard\r\n\r\n"
    )));
}

#[test]
fn csrf_rejects_foreign_origin_and_opaque_origin() {
    assert!(!csrf_ok(&req(
        "POST /api/v1/run HTTP/1.1\r\nHost: a\r\nOrigin: http://evil.test\r\nX-Allgres-Client: d\r\n\r\n"
    )));
    assert!(!csrf_ok(&req(
        "POST /api/v1/run HTTP/1.1\r\nHost: a\r\nOrigin: null\r\nX-Allgres-Client: d\r\n\r\n"
    )));
    assert!(csrf_ok(&req(
        "POST /api/v1/run HTTP/1.1\r\nHost: a\r\nOrigin: http://a\r\nX-Allgres-Client: d\r\n\r\n"
    )));
}

// The DNS-rebinding case csrf_ok alone lets through: a page served from the
// attacker's own name, rebound to this listener, sends matching Origin and
// Host headers.
#[test]
fn rebinding_host_is_rejected_by_default() {
    let r = req(
        "POST /api/v1/rpc HTTP/1.1\r\nHost: evil.example:8088\r\nOrigin: http://evil.example:8088\r\nX-Allgres-Client: d\r\n\r\n",
    );
    assert!(csrf_ok(&r), "Origin == Host, so csrf_ok alone passes it");
    let allowed = allowed_hosts("127.0.0.1:8088", "", None);
    assert!(!host_allowed(&r, &allowed));
    // Same with a wildcard bind (the container default).
    assert!(!host_allowed(&r, &allowed_hosts("0.0.0.0:8088", "", None)));
}

#[test]
fn loopback_and_ip_literal_hosts_are_allowed_by_default() {
    let allowed = allowed_hosts("127.0.0.1:8088", "", None);
    for host in [
        "127.0.0.1:8088", "localhost:8088", "LOCALHOST", "localhost.", "[::1]:8088",
        "192.168.10.5:8088", "127.0.0.2",
    ] {
        let r = req(&format!("GET /api/v1/status HTTP/1.1\r\nHost: {host}\r\n\r\n"));
        assert!(host_allowed(&r, &allowed), "{host} should be allowed");
    }
    // No Host header at all, or an empty one, is refused while enforcing.
    assert!(!host_allowed(&req("GET /api/v1/status HTTP/1.1\r\n\r\n"), &allowed));
    assert!(!host_allowed(&req("GET /api/v1/status HTTP/1.1\r\nHost: :8088\r\n\r\n"), &allowed));
    // A name that merely starts like localhost is not localhost.
    assert!(!host_allowed(&req("GET / HTTP/1.1\r\nHost: localhost.evil.example\r\n\r\n"), &allowed));
}

#[test]
fn configured_and_bind_host_names_extend_the_allowlist() {
    let allowed = allowed_hosts("allgres.internal:8088", "", Some(" Dash.Example.com , other.example:9000 "));
    let ok = |h: &str| host_allowed(&req(&format!("GET / HTTP/1.1\r\nHost: {h}\r\n\r\n")), &allowed);
    assert!(ok("allgres.internal:8088"));
    assert!(ok("dash.example.com"));
    assert!(ok("DASH.example.com:443"));
    assert!(ok("other.example:9000"));
    assert!(!ok("other.example:9001"), "a name listed with a port only matches that port");
    assert!(!ok("evil.example"));
}

#[test]
fn host_check_mode_follows_token_and_wildcard() {
    // A configured token keeps the check off unless names are configured.
    assert_eq!(allowed_hosts("0.0.0.0:8088", "s3cr3t", None), None);
    assert!(allowed_hosts("0.0.0.0:8088", "s3cr3t", Some("dash.example.com")).is_some());
    // `*` turns it off even with no token.
    assert_eq!(allowed_hosts("127.0.0.1:8088", "", Some("*")), None);
    let r = req("GET / HTTP/1.1\r\nHost: evil.example\r\n\r\n");
    assert!(host_allowed(&r, &None));
    // Wildcard bind addresses never become allowlist entries.
    assert_eq!(allowed_hosts("[::]:8088", "", None), Some(vec!["localhost".to_string()]));
    assert_eq!(allowed_hosts("0.0.0.0:8088", "", None), Some(vec!["localhost".to_string()]));
}

#[test]
fn event_stream_is_exempt_from_the_custom_header() {
    assert!(csrf_ok(&req("GET /api/v1/events HTTP/1.1\r\nHost: a\r\n\r\n")));
}

#[test]
fn token_is_required_when_configured() {
    let cfg = WebConfig {
        token: "s3cr3t".into(),
        socket: PathBuf::from("/dev/null"),
        mock_enabled: false,
        allowed_hosts: None,
    };
    assert!(!authorized(&req("GET /api/v1/tasks HTTP/1.1\r\n\r\n"), &cfg));
    assert!(!authorized(
        &req("GET /api/v1/tasks HTTP/1.1\r\nAuthorization: Bearer nope\r\n\r\n"),
        &cfg
    ));
    assert!(authorized(
        &req("GET /api/v1/tasks HTTP/1.1\r\nAuthorization: Bearer s3cr3t\r\n\r\n"),
        &cfg
    ));
}

#[test]
fn query_ticket_is_accepted_only_for_the_event_stream_and_only_once() {
    let cfg = WebConfig {
        token: "s3cr3t".into(),
        socket: PathBuf::from("/dev/null"),
        mock_enabled: false,
        allowed_hosts: None,
    };
    // The durable token itself, presented as a query param, must never
    // authorize -- only a minted ticket does, and only for /api/v1/events.
    assert!(!authorized(&req("GET /api/v1/events?token=s3cr3t HTTP/1.1\r\n\r\n"), &cfg));

    let ticket = mint_sse_ticket("session-a");
    assert!(authorized(
        &req(&format!("GET /api/v1/events?ticket={ticket} HTTP/1.1\r\n\r\n")),
        &cfg
    ));
    assert_eq!(consume_sse_ticket(&ticket), Some("session-a".into()));
    // Single-use: once the stream consumes it, the same ticket cannot
    // authorize a second connection.
    assert!(!authorized(
        &req(&format!("GET /api/v1/events?ticket={ticket} HTTP/1.1\r\n\r\n")),
        &cfg
    ));
    // Not accepted on any other route, even freshly minted.
    let ticket2 = mint_sse_ticket("session-b");
    assert!(!authorized(
        &req(&format!("GET /api/v1/tasks?ticket={ticket2} HTTP/1.1\r\n\r\n")),
        &cfg
    ));
}

#[test]
fn sse_ticket_expires() {
    let ticket = mint_sse_ticket("session-a");
    {
        let mut tickets = SSE_TICKETS.lock().unwrap();
        let stale = Instant::now() - SSE_TICKET_TTL - Duration::from_secs(1);
        tickets.insert(ticket.clone(), (stale, "session-a".into()));
    }
    assert_eq!(consume_sse_ticket(&ticket), None);
}

#[test]
fn rate_limit_trips_after_the_general_cap_and_recovers_outside_the_window() {
    let ip: IpAddr = "203.0.113.7".parse().unwrap();
    for _ in 0..RATE_GENERAL_LIMIT {
        assert!(!rate_limited(ip));
    }
    assert!(rate_limited(ip));

    // A hit recorded outside the window does not count against the cap.
    {
        let mut w = RATE_LIMIT.lock().unwrap();
        let old = Instant::now() - RATE_GENERAL_WINDOW - Duration::from_secs(1);
        w.general.insert(ip, vec![old; RATE_GENERAL_LIMIT]);
    }
    assert!(!rate_limited(ip));
}

#[test]
fn auth_failure_lockout_is_independent_of_the_general_rate_limit() {
    let ip: IpAddr = "203.0.113.8".parse().unwrap();
    assert!(!auth_failures_exceeded(ip));
    for _ in 0..RATE_AUTH_FAIL_LIMIT {
        record_auth_failure(ip);
    }
    assert!(auth_failures_exceeded(ip));
    // A different IP is unaffected.
    let other: IpAddr = "203.0.113.9".parse().unwrap();
    assert!(!auth_failures_exceeded(other));
}

#[test]
fn percent_decoding_handles_escapes_and_plus() {
    assert_eq!(percent_decode("a%20b+c"), "a b c");
    assert_eq!(percent_decode("%2F"), "/");
    assert_eq!(percent_decode("100%"), "100%");
}

#[test]
fn exposure_check_blocks_public_bind_without_token() {
    assert!(check_exposure("127.0.0.1:8088", "").is_ok());
    assert!(check_exposure("0.0.0.0:8088", "token").is_ok());
    assert!(check_exposure("0.0.0.0:8088", "").is_err());
}

#[test]
fn uuid_shape_is_validated_before_it_reaches_a_cast() {
    assert!(valid_uuid("0f6f1b7c-3c2e-4f5a-9a1b-2c3d4e5f6a7b"));
    assert!(!valid_uuid("0f6f1b7c-3c2e-4f5a-9a1b-2c3d4e5f6a7"));
    assert!(!valid_uuid("'; DROP TABLE agents; --"));
}

#[test]
fn truncation_keeps_utf8_boundaries() {
    assert_eq!(truncate_utf8("héllo", 2), "h");
    assert_eq!(truncate_utf8("hello", 99), "hello");
}

#[test]
fn dashboard_html_carries_the_csp_nonce_placeholder() {
    assert_eq!(DASHBOARD_HTML.matches("__CSP_NONCE__").count(), 3);
}

#[test]
fn translation_packs_are_valid_and_named_after_their_language() {
    assert!(I18N_PACKS.iter().any(|(c, _)| *c == "en"));
    for (code, raw) in I18N_PACKS {
        let v: serde_json::Value = serde_json::from_str(raw).unwrap_or_else(|e| panic!("{code}.json: {e}"));
        assert_eq!(v["meta"]["code"], *code, "{code}.json: meta.code must match the file name");
        for (_, items) in v["sections"].as_object().expect("sections") {
            for (k, t) in items.as_object().expect("a section is an object") {
                assert!(t.is_string(), "{code}.json: {k} must map to a string");
            }
        }
    }
}

#[test]
fn canvas_html_is_self_contained_behind_the_csp_nonce() {
    // web/canvas/scripts/emit.mjs stamps the bundle's one module script and
    // one stylesheet; anything loaded by URL would be blocked by the CSP.
    assert!(CANVAS_HTML.contains("<script nonce=\"__CSP_NONCE__\" type=\"module\""));
    assert!(CANVAS_HTML.contains("<style nonce=\"__CSP_NONCE__\""));
    assert!(!CANVAS_HTML.contains("<script src="));
    assert!(!CANVAS_HTML.contains("<link "));
}

// --- node-dump reader -------------------------------------------------
//
// These exercise `analyze_dump` against the shape `nodeToString` produces.
// The end-to-end path (real parser -> real dump) is covered by
// allgres_public.fn_selftest, which runs inside the database.

fn rangevar(schema: &str, rel: &str) -> String {
    format!("{{RANGEVAR :schemaname {schema} :relname {rel} :inh true :relpersistence p :alias <> :location 14}}")
}

fn select_dump(inner: &str) -> String {
    format!("({{RAWSTMT :stmt {{SELECTSTMT :distinctClause <> :intoClause <> :targetList <> :fromClause ({inner}) }} :stmt_location 0 :stmt_len 40}})")
}

#[test]
fn reads_a_schema_qualified_relation() {
    let d = analyze_dump(&select_dump(&rangevar("allgres_public", "v_sales")));
    assert_eq!(d["kind"], "select");
    assert_eq!(d["statements"], 1);
    assert_eq!(d["writes"], false);
    assert_eq!(d["relations"][0]["schema"], "allgres_public");
    assert_eq!(d["relations"][0]["name"], "v_sales");
}

#[test]
fn reads_every_relation_in_a_comma_join() {
    let inner = format!("{} {}", rangevar("allgres_public", "v_sales"), rangevar("allgres_private", "sessions"));
    let d = analyze_dump(&select_dump(&inner));
    let rels = d["relations"].as_array().unwrap();
    assert_eq!(rels.len(), 2);
    assert_eq!(rels[1]["schema"], "allgres_private");
}

#[test]
fn unqualified_relation_reports_a_null_schema() {
    let d = analyze_dump(&select_dump(&rangevar("<>", "sessions")));
    assert!(d["relations"][0]["schema"].is_null());
    assert_eq!(d["relations"][0]["name"], "sessions");
}

#[test]
fn non_ascii_relation_name_is_read_correctly_end_to_end() {
    // KNOWN_ISSUES.md item 9, at the level fn_validate_sql actually
    // depends on: a relation name survives the full dump -> analyze_dump
    // round trip intact, not mangled into something no allowlist entry
    // or pg_class row could ever match.
    let d = analyze_dump(&select_dump(&rangevar("allgres_public", "매출")));
    assert_eq!(d["relations"][0]["schema"], "allgres_public");
    assert_eq!(d["relations"][0]["name"], "매출");
}

#[test]
fn collects_cte_names() {
    let dump = select_dump(&format!(
        "{{COMMONTABLEEXPR :ctename x :aliascolnames <> :ctequery <> :location 5}} {}",
        rangevar("<>", "x")
    ));
    let d = analyze_dump(&dump);
    assert_eq!(d["ctes"][0], "x");
}

#[test]
fn flags_select_into_and_data_modifying_ctes() {
    let into = "({RAWSTMT :stmt {SELECTSTMT :intoClause {INTOCLAUSE :rel <>} }})";
    assert_eq!(analyze_dump(into)["writes"], true);
    let dml = "({RAWSTMT :stmt {SELECTSTMT :intoClause <> :withClause {INSERTSTMT :relation <>} }})";
    assert_eq!(analyze_dump(dml)["writes"], true);
}

#[test]
fn counts_statements_and_rejects_non_select_kinds() {
    let two = format!("({} {})",
        "{RAWSTMT :stmt {SELECTSTMT :intoClause <>}}",
        "{RAWSTMT :stmt {SELECTSTMT :intoClause <>}}");
    assert_eq!(analyze_dump(&two)["statements"], 2);
    assert_eq!(analyze_dump(&two)["kind"], "other");

    let update = "({RAWSTMT :stmt {UPDATESTMT :relation <>}})";
    assert_eq!(analyze_dump(update)["kind"], "other");
}

#[test]
fn token_reader_handles_escapes_null_and_empty() {
    assert_eq!(read_token("<> :relname x").0, None);
    assert_eq!(read_token("\"\" :x").0, Some(String::new()));
    assert_eq!(read_token("plain rest").0, Some("plain".into()));
    // outToken escapes embedded delimiters and prefixes a leading digit.
    assert_eq!(read_token("odd\\ name rest").0, Some("odd name".into()));
    assert_eq!(read_token("\\2fast rest").0, Some("2fast".into()));
    assert_eq!(read_token("last}").0, Some("last".into()));
}

#[test]
fn token_reader_decodes_multibyte_utf8_instead_of_mangling_it() {
    // KNOWN_ISSUES.md item 9: this used to read byte-by-byte and cast each
    // raw byte straight to a char, turning one 3-byte Korean character into
    // three garbled ones. "가나다" is a real, valid relation-name-shaped
    // identifier a Postgres RangeVar's :relname could actually carry.
    assert_eq!(read_token("가나다 :x").0, Some("가나다".into()));
    // Mixed ASCII/non-ASCII, and a non-ASCII byte immediately followed by an
    // escaped delimiter -- both byte-index bookkeeping paths exercised in
    // the same token.
    assert_eq!(read_token("café\\}bar}").0, Some("café}bar".into()));
}

#[test]
fn collects_function_names_from_a_funcname_list() {
    // Verified against real PG18 nodeToString output: String nodes inside a
    // List serialise as "name", not as {STRING :sval name}.
    let dump = "({RAWSTMT :stmt {SELECTSTMT :intoClause <> :targetList ({RESTARGET :val \
                {FUNCCALL :funcname (\"pg_sleep\") :args ({A_CONST :val 30})}})}})";
    let d = analyze_dump(dump);
    assert_eq!(d["functions"][0]["name"], "pg_sleep");
    assert!(d["functions"][0]["schema"].is_null());
}

#[test]
fn keeps_the_schema_of_a_qualified_function() {
    let dump = "({RAWSTMT :stmt {SELECTSTMT :intoClause <> \
                :fromClause ({FUNCCALL :funcname (\"pg_catalog\" \"generate_series\") :args <>})}})";
    let d = analyze_dump(dump);
    assert_eq!(d["functions"][0]["schema"], "pg_catalog");
    assert_eq!(d["functions"][0]["name"], "generate_series");
}

#[test]
fn paren_body_stops_at_its_own_closing_paren() {
    assert_eq!(paren_body("\"a\" \"b\") :args (x)"), "\"a\" \"b\"");
    assert_eq!(paren_body("(nested) tail) rest"), "(nested) tail");
}

#[test]
fn quoted_strings_unescapes() {
    assert_eq!(quoted_strings("\"a\" \"b\""), vec!["a", "b"]);
    assert_eq!(quoted_strings("\"od\\\"d\""), vec!["od\"d"]);
    assert!(quoted_strings("no quotes here").is_empty());
}

#[test]
fn node_body_stops_at_its_own_closing_brace() {
    let s = " :alias {ALIAS :aliasname a} :location 3} :trailing";
    assert!(node_body(s).contains(":aliasname a"));
    assert!(!node_body(s).contains(":trailing"));
}

#[test]
fn unparseable_input_is_reported_rather_than_silently_empty() {
    assert_eq!(analyze_dump("")["ok"], false);
}

/// The worker waits while the two differ (runtime_worker::not_ready).
#[test]
fn library_and_control_file_have_one_version() {
    let control = include_str!("../allgres.control");
    assert!(control.contains(&format!("default_version = '{}'", crate::VERSION)), "{control}");
}
