# HTTP requests, sessions, and routing

Connect to `http://localhost:8765/mcp` over Streamable HTTP. To change the
address, see [Configuration](configuration.md). The Swift client's
`.server()` transport reads `~/Library/Caches/XcodeMCPServer/endpoint.json`
by default. A saved URL can outlive the server. Complete the MCP handshake
before using the connection.

## Request routing

`XcodeListWorkspaces` lists workspaces loaded by headless Xcode hosts.
Use the `workspaceIdentifier` returned by `XcodeOpenWorkspace` for
subsequent operations. Choose the Xcode installation when opening the
workspace. Existing workspace and device session handles keep using their
original installation.

Each installation shares a headless host across MCP sessions. The server
tracks the scheme, run destination, and test plan for each session.
Standard crash tools and `XcodeMessageSend` use native tab IDs from a running GUI Xcode through
Apple's bridge. See [Workspace and tool usage](usage.md) for details.

## Recover from a disconnection

A timeout affects only the request that timed out. If the host exits,
in-flight requests fail with `host unavailable` and its handles expire.
Reopen the workspace and create new device sessions. Check the result of
any interrupted write before retrying it. The server does not replay writes.

Closing an MCP session releases its handles. A non-default Xcode installation's
host stops after five minutes without references or requests.

## Streamable HTTP contract

### Connect to the listener

The server checks `Host` and `Origin` on every route, including `/health`.
A rejected header returns `403`.

- If present, `Host` must name one IP address, `localhost`, or the configured listen host. The port can differ when you forward a connection.
- A non-browser client can omit `Origin`. If present, use a single `http` origin with the listener's port, such as `http://localhost:8765`. HTTPS origins, paths, and `null` are rejected. A wildcard or loopback listener accepts only loopback origins. Other listeners require the configured host.
- `/debug/hosts` and `/debug/reset` return `404` unless you enable `--debug-endpoints` and listen on loopback.

### Start a session

1. Send `initialize` to `POST /mcp` with `Content-Type: application/json` and `Accept: application/json, text/event-stream`. Check the HTTP status before decoding the body. A successful response contains JSON and a new `MCP-Session-Id` header. During shutdown, the server can return `503` with a plain-text body.
2. Send that ID on every subsequent `POST`, `GET`, and `DELETE`. A missing ID returns `400`. An unknown or terminated session returns `404` before processing begins.
3. Send a `notifications/initialized` notification to `POST /mcp` before calling tools. Include the session ID and set `MCP-Protocol-Version` to the negotiated version.

The server checks the version on subsequent requests. If you omit it, the server uses the version negotiated for the session. Without a negotiated version, it falls back to `2025-03-26` and returns `400` if that version is unsupported.

### Send requests and receive progress

Send one JSON-RPC message per POST with `Content-Type: application/json`. Arrays return `400`, even if they contain one message. Use a separate connection for each concurrent request. Pipelining requests closes the connection and disconnecting cancels a pending request.

A notification or client response receives `202`. A request receives one JSON-RPC response. If the host returns an invalid response, the client receives `-32603` (`invalid host response`).

To receive progress, include `text/event-stream` in `Accept` and set `params._meta.progressToken` to a unique string or integer for each request. Without event stream support, replies use JSON and omit progress. After initialization, a POST switches to an event stream when the request reports progress or takes more than 15 seconds. The stream carries keepalive comments every 15 seconds and ends with the response.

Progress notifications appear only on the POST stream for their request token. They can be dropped if the client falls behind.

To receive other notifications, open `GET /mcp` with the session ID and `Accept: text/event-stream`. Without this media type the server returns `406`. The stream sends a keepalive every 15 seconds. When the session buffer fills up, the oldest notification is dropped. The `dropped_notifications` count covers the entire session.

### End or resume a session

Send `DELETE /mcp` to end the session. Running requests receive `-32800` (`request cancelled`). Later requests with that ID receive `404`.

When there are no in-flight requests or open event streams, you can reconnect for five minutes after the last client activity. Server notifications do not extend that window. The server checks for expired sessions once a minute and discards their buffered notifications.
