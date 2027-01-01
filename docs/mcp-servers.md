# MCP servers

Use an MCP (Model Context Protocol) server to give agents abilities PostgreSQL cannot provide: research, equipment control, power monitoring, and so on. The server runs outside PostgreSQL. Allgres keeps the connection, the list of tools, how risky each tool is, who may use it, and every call.

Open **Connections → MCP servers** (admin).

## Connect a server

1. Enter a name and the server's address. Add a key if it needs one (sent as `Authorization: Bearer` or `x-api-key`). Tick "on this machine or a private network" only for a server you run yourself.
2. **Connect and look for tools.** The runtime worker asks the server for its tools. The server shows *connected*, *needs a login or key*, or *cannot be reached*, with the server's own error underneath.
3. For each tool, choose what it can do:
   - **Reads only**: approval is not needed by default (you may still ask a person).
   - **Changes data** or **Moves equipment**: a person always approves each call. This cannot be turned off.
4. **Register**. The tool becomes a function and a procedure with the same name. Give an agent that procedure from the Canvas or the Agents page, as you would any other ability.

A tool cannot be registered until you have chosen its level. The page shows a suggestion based on the tool's name and any hints the server sent, but a server's own description of itself is never trusted: the suggestion is only a starting point for your decision.

## Tools that take long

A request to a server is given up after 45 seconds, or after what you set under **Edit** on the server (**Give up after**, 5 seconds to 1 hour). Until then it holds one of the places for tools (**Calls at once** under [Models & prices](chat-and-models.md)). A tool that takes longer can answer at once with the number of a job and work on ([MCP Tasks](https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/tasks)). Allgres then asks the server from time to time whether the job is done, and the agent or the procedure goes on with the result as if the tool had just answered. There is nothing to set: it is used when the server offers it.

- **How often it asks**: as often as the server says (1 second to 1 hour), else after 2 seconds and then less and less often, up to once a minute.
- **Other work goes on.** A waiting job holds no connection, so there can be many. The task's page under **Activity** shows which tool is at work, since when, and what the server says about it.
- **A restart** of the worker or of PostgreSQL does not lose the job, and the tool is not called again.
- **Stopping the task** tells the server to stop. A server may not be able to.
- **A job that ends without a result** (the server no longer knows it, it was cancelled there, it asks for more input, or it is not done within 24 hours): for a tool that only reads, an error. For any other tool nobody knows what was done, so it is never sent again by itself and a person is asked to look.
- An agent with a limit on the length of its turns (`max_turn_seconds`) is held to it while it waits too.

A server that does not offer this has to answer within the time set for it.

## When a server changes

**Check again** asks the server for its tools again. If a registered tool's description or inputs changed, its function is switched off and marked *changed* until you click **Approve change**. If the server stops listing a tool, its function is switched off too. This stops a server from quietly changing what an approved tool does.

## Sign in with OAuth

Choose **Sign in with OAuth** when you connect a server that asks you to log in, leave the key empty, then press **Sign in** on the server.

1. Allgres asks the server how it signs people in (the protected resource metadata, then the authorization server's metadata). It needs an authorization server that supports PKCE with S256.
2. It gets a client id: the one you typed, else a Client ID Metadata Document (Allgres serves it at `/oauth/client.json`, and this works only when you reach Allgres over https and the authorization server supports it), else Dynamic Client Registration. If none is possible the page asks for a client id.
3. Your browser goes to the authorization server and comes back to `/oauth/callback`. Allgres checks the one-time `state` and the `iss` the server returns, swaps the code for a token (sending the PKCE verifier and the `resource`), then looks for tools.
4. The token is stored encrypted like every other secret. Allgres renews it a few minutes before it runs out. If the server refuses a renewal, the server shows *needs a login or key* and tools stop until you sign in again. **Sign out** deletes the tokens.

The scopes asked for are the ones the server lists. Sign in from an https address, or from `localhost`; Allgres will not use any other return address.

## Local (stdio) servers

Allgres does not start programs. A server that speaks over stdin and stdout runs outside PostgreSQL behind an HTTP relay (for example a container that exposes the server over Streamable HTTP). Paste the relay's address here and tick the private-network box.

## Protocol support

Allgres asks a server first which revisions it speaks (`server/discover`), and again every ten minutes. One that speaks 2026-07-28 gets each request without a handshake, with the protocol version, client identity and capabilities in `_meta` and the `MCP-Protocol-Version` / `Mcp-Method` / `Mcp-Name` headers. Any other gets the 2025 handshake (`initialize`, then the request with the session id). Replies may be JSON or an event stream.

Jobs are supported in both forms: `params.task` with `tasks/get` and `tasks/result` in 2025-11-25, for tools that list `execution.taskSupport`, and the `io.modelcontextprotocol/tasks` extension in 2026-07-28, where the server decides. Not supported: a job that asks for input while it runs (`input_required`), which is cancelled, and notifications about jobs; Allgres asks instead.

## What is stored

`api_connections` (kind `mcp`, with `health`), `mcp_tools` (tools, the suggestion, the level a person chose, approval, status, and the registered function and procedure), `mcp_probes` (the discovery queue), `mcp_jobs` (the jobs of tools that take long: the server's number, when to ask next, and what it last said), `mcp_oauth_config`, `mcp_oauth_flows`, `mcp_oauth_tokens`, `mcp_oauth_jobs` (sign-in), `mcp_risk_rules` (the name patterns behind a suggestion; edit them with SQL). Dashboard actions: `mcp.servers`, `mcp.connect`, `mcp.discover`, `mcp.tools`, `mcp.tool_risk`, `mcp.tool_register`, `mcp.oauth_start`, `mcp.oauth_forget`, and `oauth.callback` (the browser's return, authorized by its one-time state). The design is in [stage3-design.md](stage3-design.md).
