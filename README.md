# serencp — QEMU serial console MCP server

`serencp.pl` is a Perl (core modules only) MCP server that gives an LLM
fast, paginated-free access to multiple QEMU VM serial consoles. One
server process multiplexes independent VM sessions over plain TCP sockets
(`IO::Socket::INET`) and exposes tools over HTTP `POST /mcp`.

It implements the stateless MCP protocol with a minimum supported
version of **2026-07-28**. Requests using that version or a later
`YYYY-MM-DD` version are accepted; earlier or malformed versions are
rejected. There is no `initialize` or `Mcp-Session-Id` session flow.

## Architecture: TCP socket only, no PTY, no Telnet

- The server connects **only** to QEMU VMs via TCP sockets
  (`<vm-host>:<port>`, default host `127.0.0.1`) using
  `IO::Socket::INET` (core Perl). Each named session has its own socket,
  buffers and pending operations; all sockets share one event loop.
- QEMU manages its own virtual UART and exposes a raw byte stream via `-serial tcp::<port>,server,nowait`.
- **No Telnet anywhere in the QEMU command line.** Do not pass any
  Telnet serial/monitor option (e.g. `-serial telnet:...`,
  `-monitor telnet:...`, `-nographic` telnet/monitor redirection) to
  QEMU. The QEMU side is only `-serial tcp::4555,server,nowait`
  (adapt the port, see below).
- The server never launches or manages the QEMU process. It is a
  socket client of an already-running QEMU (or of `mockvm.pl`), and it
  reconnects automatically if that connection drops.

## QEMU launch

```sh
qemu-system-x86_64 \
  -m 512 -display none \
  -kernel <kernel> -initrd <initramfs> -append "console=ttyS0" \
  -serial tcp::4555,server,nowait
```

`-serial tcp::4555,server,nowait` must use the port passed to `start`
(or the default set by `--vm-port`). For a disk-based Alpine image, use
`-drive ...` and boot from disk; the serial option stays the same, and
explicitly **no Telnet** option is added anywhere. Multiple QEMU VMs use
different serial ports but share one serencp process and HTTP listen port.

```sh
qemu-system-x86_64 -m 512 -display none \
  -kernel vmlinuz-virt -initrd initramfs-virt \
  -append "console=ttyS0 modules=loop,squashfs,sd-mod,usb-storage" \
  -cdrom alpine-virt-<version>-x86_64.iso \
  -serial tcp::4555,server,nowait -enable-kvm   # drop -enable-kvm if unavailable
```

## Port configuration

- **VM serial port** — supply the optional `[port]` argument to
  `start <vm_name> [port]`. If `[port]` is omitted, the server uses
  optional `--vm-port` as the default; otherwise it probes available
  ports from `4555` through `60000` on connect/reconnect.
- **MCP HTTP listen port** — `--listen=8080` (default `8080`), where
  clients `POST /mcp`. The port is explicit and fixed: serencp binds
  exactly the requested port and **does not automatically fall back to
  8081 or any other port** if `8080` is already in use. A bind failure
  exits the process with `Cannot listen on <host>:<port>: ...`; under
  systemd `Restart=on-failure` restarts it on the same port (subject to
  systemd's start-rate limit), and the unit will not become healthy
  until the port is free or the unit is reconfigured.
- VM host is configured once with `--vm-host=127.0.0.1`; `start` does
  not accept arbitrary hosts. The HTTP bind address is `--host`.

### Changing the HTTP listen port

Pick any free TCP port explicitly via `--listen=<port>`, e.g. `8081`:

```sh
perl serencp.pl --listen=8081
```

For a systemd user service, change the `ExecStart` line in the unit
(`~/.config/systemd/user/serencp.service`, or use `systemctl --user
edit serencp` / a drop-in override) to pass `--listen=8081`:

```ini
[Service]
ExecStart=
ExecStart=/usr/bin/perl /path/to/serencp/serencp.pl --listen=8081
```

Then reload and restart:

```sh
systemctl --user daemon-reload
systemctl --user restart serencp
systemctl --user status serencp
```

For dinit, update `command` in `/etc/dinit.d/serencp` to
`/usr/bin/perl /path/to/serencp/serencp.pl --listen=8081` and run
`dinitctl restart serencp` (or `stop` then `start`). Clients must then
POST to the new URL (e.g. `http://127.0.0.1:8081/mcp`); the actual bound
address:port is also reported in `vm://_all_/status` under
`server.listen`. Check whether a port is already occupied with
`ss -ltnp 'sport = :8080'` before choosing it.

## Buffer and tool semantics: consume-on-read, always flush

The buffer holds only unread bytes, and consumption
is destructive:

- `read` returns what is buffered, then **clears** the buffer. The
  next read only sees data that arrived after the previous one.
- `write` and `exec` likewise **drain unread data first**, so their
  results contain only post-command output.
- An empty return (`""`) reliably means "no new byte arrived".
- Output bytes are decoded as UTF-8 with Perl's default replacement
  behaviour (`safe_text`): malformed bytes become `U+FFFD` instead of
  raising errors or leaking raw bytes.
- Trade-off (accepted): output drained by a `read`/`write` without
  being looked at is gone. A normal boot (400–1,500 lines) fits
  comfortably in a single read.
- Safety ceiling (mandatory): the unread buffer is capped at
  **5,000 lines or 256 KiB (262,144 bytes)**, whichever comes first,
  so a spam loop in the VM (`yes`, …) can neither exhaust RAM nor
  blow up the LLM context. When data was dropped, the returned
  output is prefixed with e.g.
  `[⚠️ Buffer full: only the last 5000 lines are shown]`.

### Tools

All tools except `start` require an existing `<vm_name>`; `start` creates the
session. A `<vm_name>` must be 1–64 safe ASCII characters matching
`[A-Za-z0-9][A-Za-z0-9_.-]{0,63}` (a duplicate name on `start` or an
unknown name on any other tool is reported in-band with `isError: true`).
Calling `read`/`write`/`exec` for a VM that was never started returns
`Bridge not started for VM <name>, use start tool to start it`.

Argument notation used here and in the tool descriptions: `<required>`
for required arguments, `[optional]` for optional arguments, and
`[--flag=value]` for optional flags with an explicit value.

| Tool | Usage | Behaviour |
|---|---|---|
| `start` | `start <vm_name> [port]` | Creates an isolated session and starts a non-blocking connect/reconnect to the configured VM host and selected serial port. `port` is 1–65535; omitting it uses `--vm-port`, else probes 4555…60000. Returns `structuredContent` `{vm_name, connected, connecting, port}`; a started but not-yet-connected session is not an error (`connected: false`, `connecting: true` while the connect is in flight, automatic reconnect continues). No synchronous connect wait is done. |
| `stop` | `stop <vm_name>` | Closes the socket, cancels any in-flight connect, completes pending operations (a pending `write` fails, a pending `exec` completes with `timed_out: true`), and removes the session and its buffers. |
| `exec` | `exec <vm_name> <command> [timeout_ms]` | `timeout_ms` is an integer ≥ 0 (default `5000`). If the session is still connecting or reconnecting, the request stays pending and is sent as soon as the connection succeeds (or completes with `timed_out: true` at the deadline). Once connected it drains stale output, sends `command\n`, waits until the fixed shell prompt (`[$#>] ` at the end of output) or timeout. Returns output with echoed command and prompt stripped, plus `structuredContent` `{timed_out}`. |
| `write` | `write <vm_name> <input\|text> [--append_newline=true\|false]` | `text` is an accepted alias for `<input>`. If the session is still connecting or reconnecting, the request stays pending and is sent as soon as the connection succeeds (10 s internal deadline; timeout is an `isError` result). Once connected it drains unread output, then sends raw characters without waiting for a prompt. `--append_newline` defaults to `false`. Returns `written N byte(s)`. |
| `read` | `read <vm_name> [wait_ms] [tail] [until] [idle_gap_ms]` | `wait_ms` is an integer ≥ 0 (default `1000`), `tail` an integer ≥ 0 (default `0`), `until` a literal string, `idle_gap_ms` an integer ≥ 0 (default `0`). By default returns immediately if the buffer already has data or `wait_ms` is `0`, otherwise waits for the first byte up to `wait_ms`. With `until`, completes as soon as buffered output contains that literal substring. With `idle_gap_ms`, completes once buffered output is non-empty and no new bytes arrive for that many ms (quiet-period coalescing). If both are given, the earliest stop condition wins; `wait_ms` is always the hard ceiling and a timeout returns whatever accumulated. Returns and clears the whole session buffer; `tail` only trims what is returned to the last N lines. |

For boot/login prompt waits, e.g.
`read <vm_name> [wait_ms=60000] [until="login:"]` returns the whole
banner in one call instead of one call per arriving chunk.

Argument validation failures (`<vm_name>`, `[port]`, `[timeout_ms]`,
`[wait_ms]`, `[tail]`, `[until]`, `[idle_gap_ms]`, missing `<command>`/`<input>`,
unknown session) are reported in-band as `isError: true` so the LLM can
self-correct; unknown tools still return JSON-RPC `-32602`. `exec`/`write`
while disconnected wait as pending requests instead of failing immediately.

Command input is terminated with `\n` (both by `exec <vm_name> <command>`
and by `write <vm_name> <input> [--append_newline=true]`); use raw `write`
with `\r` if a guest specifically wants CR.

The ceiling notice above is exact, e.g.
`[⚠️ Buffer full: only the last 5000 lines are shown]`
(or `…only the last 262144 bytes are shown` for the byte cap).

### `resources/read` (two URI families, one consumption path)

`resources/list` exposes two resource families:

| URI | mimeType | Semantics |
|---|---|---|
| `vm://<vm_name>/output` (one per active session) | `text/plain` | Unread serial console output. `resources/read` drains exactly the same per-session buffer as `read` — **reading consumes it**. |
| `vm://<vm_name>/status` (one per active session) and `vm://_all_/status` (always available) | `application/json` | **Non-destructive** status snapshot: connection state (`connected`, `connecting`, `connecting_port`, `configured_port`, `connected_port`), buffer size (`bytes`/`lines`/`truncated`), pending operations (`exec`/`read`/`write` counts, next deadline), SSE subscriptions, and for `_all_` the server version/listen address/buffer caps plus all sessions. Reading consumes nothing. |

Both return `ttlMs: 0` / `cacheScope: "private"` (per-request refetch).
Unknown URIs (e.g. `vm://ghost/status` for a session that was never
started) return JSON-RPC `-32601` `Resource not found`. The sentinel name
`_all_` is reserved and cannot be used as a `vm_name`. Status resources are
**not subscribable**: a `subscriptions/listen` filter containing a
`/status` URI is rejected with HTTP 400.

## Communication diagram: Client MCP ↔ serencp bridge ↔ VM serial

```mermaid
sequenceDiagram
  autonumber
  actor C as "Client (MCP)"
  participant S as "serencp.pl (MCP HTTP + event loop)"
  participant V as "VM serial (TCP socket)"

  Note over C,S: One VM session = one TCP connection + one output buffer

  C->>S: POST /mcp tools/call: start{vm_name, port}
  S->>V: TCP connect to ‹vm-host›:‹port›
  V-->>S: serial bytes
  S->>S: buffer_append(bytes)
  S-->>C: (future) tool responses or SSE notifications

  C->>S: POST /mcp tools/call: exec{vm_name, command}
  S->>S: drain_stale() then queue command + '\n'
  S->>V: syswrite(command\n) on VM socket
  V-->>S: echoed command + output + shell prompt
  S->>S: detect prompt regex, strip_exec_noise
  S-->>C: HTTP JSON-RPC response with result content

  C->>S: POST /mcp subscriptions/listen{resourceSubscriptions:[vm://alpine-a/output]}
  S-->>C: SSE stream starts

  V-->>S: new serial bytes arrive
  S->>S: buffer_append + queue notification
  S-->>C: SSE event: notifications/resources/updated (uri only)

  C->>S: POST /mcp resources/read{uri:"vm://alpine-a/output"}
  S->>S: buffer_drain()
  S-->>C: HTTP response with consumed output text
```

## Protocol: MCP 2026-07-28 and later

Every `POST /mcp` request is autonomous (stateless) and carries its
metadata in `params._meta`. Mandatory headers on every POST:

| Header | Value |
|---|---|
| `MCP-Protocol-Version` | `2026-07-28` or later (must match `params._meta["io.modelcontextprotocol/protocolVersion"]`) |
| `Mcp-Method` | the JSON-RPC `method` |
| `Mcp-Name` | `params.name` for `tools/call`/`prompts/get`, `params.uri` for `resources/read` (Base64 sentinel `=?base64?…?=` is decoded before comparison) |

Validation failures:

- Header/body mismatch (method, name, or `_meta` protocol version) →
  HTTP **400** with JSON-RPC error **`-32020` (`HeaderMismatch`)**.
- Matching but unsupported protocol version (malformed or earlier than
  `2026-07-28`) → HTTP **400** with **`-32022`** and data containing
  `minimumSupported: "2026-07-28"` and the requested version. Later
  zero-padded `YYYY-MM-DD` versions are accepted.
- Unknown method (including legacy `initialize` and removed `ping`)
  → HTTP **404**, code `-32601`. Unknown tool → `-32602`.
- Tool argument/execution problems are reported in-band with
  `isError: true`, so the LLM can self-correct.

Discovery replaces `initialize`: **`server/discover`** announces
`resultType: "complete"`, `supportedVersions: ["2026-07-28"]` (minimum
supported protocol version),
capabilities (`tools`, and `resources` with `subscribe: true`),
server info, and instructions. All result objects carry
`resultType: "complete"` plus the spec's cache hints where
applicable. Responding to legacy `initialize` is an error.

Long-lived SSE replaces the old `GET /mcp` stream: send
`POST /mcp` with `Mcp-Method: subscriptions/listen`,
`Accept: text/event-stream`, and e.g.
`params.notifications.resourceSubscriptions: ["vm://<vm_name>/output"].`
The server replies with a chunked `text/event-stream` and pushes
`notifications/resources/updated` (with
`io.modelcontextprotocol/subscriptionId` and `uri` only) as a change
notification whenever bytes arrive on the VM serial port. It carries
no resource content: use `read` or `resources/read` to fetch (and
consume) the output. The tools remain pure request/response.
On shutdown the stream ends with a graceful `subscriptions/listen`
completion result.

## Running

```sh
perl serencp.pl --listen=8080

# Call start twice against the same server to create independent VM sessions:
# start <vm_name> [port]  ->  start alpine-a 4555, then start alpine-b 4556
```

Example `server/discover` exchange:

```http
POST /mcp HTTP/1.1
Host: 127.0.0.1:8080
Content-Type: application/json
Accept: application/json, text/event-stream
MCP-Protocol-Version: 2026-07-28
Mcp-Method: server/discover

{"jsonrpc":"2.0","id":1,"method":"server/discover",
 "params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
```

## OpenCode MCP client configuration

Add the `serencp` entry to the `mcp.servers` section of
`~/.config/opencode/opencode.json` (shown here with only the serencp
part):

```json
{
  "mcp": {
    "servers": {
      "serencp": {
        "type": "remote",
        "url": "http://127.0.0.1:8080/mcp"
      }
    }
  }
}
```

The remote MCP endpoint is the same `POST /mcp` URL serencp serves on
`--listen`; if you run serencp on another port (see [Changing the HTTP
listen port](#changing-the-http-listen-port)), update the URL to match
(e.g. `http://127.0.0.1:8081/mcp`). Restart/reload OpenCode after
changing the config.

## as a systemd user service

```ini
[Unit]
Description=QEMU Serial Console MCP Server
After=network.target

[Service]
Type=simple
WorkingDirectory=/path/to/serencp
ExecStart=/usr/bin/perl /path/to/serencp/serencp.pl
Restart=on-failure
RestartSec=1

[Install]
WantedBy=default.target
```

```sh
systemctl --user daemon-reload
systemctl --user enable --now serencp
```

By default the single service listens on port 8080; to use another
port add `--listen=<port>` to `ExecStart` (see [Changing the HTTP listen
port](#changing-the-http-listen-port)). There is no automatic fallback
to 8081 if 8080 is busy. Create and remove VM sessions through `start`
and `stop` tool calls. `--vm-port` may optionally set the default port
used when `start <vm_name>` omits `[port]`.

## as a dinit / dinitctl service

Dinit (`dinit` + `dinitctl`) is a portable service supervisor usable as
system init. Service descriptions are named files in `/etc/dinit.d/`.

Create `/etc/dinit.d/serencp` (as root):

```ini
type = process
command = /usr/bin/perl /path/to/serencp/serencp.pl --listen=8080
working-dir = /path/to/serencp
restart = on-failure
```

No network dependency is needed (serencp binds loopback by default); add
`depends-on: network.target` only on setups that provide that target
(e.g. Artix/Chimera dinit).

```sh
dinitctl enable serencp    # start now and add it to the boot service
dinitctl start serencp     # start without enabling it at boot
dinitctl status serencp
dinitctl stop serencp      # stops it and inhibits automatic restart
dinitctl release serencp   # clears the active mark, stops if nothing depends on it
dinitctl list              # shows serencp as {+} running or {-} stopped
```

`restart = on-failure` applies to `process`/`bgprocess` services and
restarts the process on failure (non-zero exit or failure signal); a
`dinitctl stop` request inhibits automatic restart.

As with the systemd unit, the single service listens on port 8080 by
default and has no automatic fallback if that port is busy; change
`--listen=<port>` in the `command` line to use another port (see
[Changing the HTTP listen port](#changing-the-http-listen-port)). Create
and remove VM sessions through `start` and `stop` tool calls. `--vm-port`
may optionally set the default port used when `start <vm_name>` omits `[port]`.

## Testing with `mockvm.pl`

`mockvm.pl` is a fake VM serial console on TCP (GRUB menu, kernel
lines, login prompt, periodic hellos) — no QEMU needed:

```sh
perl mockvm.pl --port 4555 &
perl serencp.pl --listen=8080
curl -s localhost:8080/mcp -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: tools/list' -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}'
```

For several VMs, run one mock per serial port and a single serencp
server, then call `start` for each VM name/port.

## Limitations

- No limit on the number of VMs/sessions (each adds one TCP socket and
  its own buffer; bounded in practice by distinct serial ports, OS file
  descriptors, and RAM). All sessions share one async event-loop
  process: concurrent HTTP clients are multiplexed (an `exec` wait is a
  per-request state machine completed by data/timer events, so it does
  not block other requests), but there is no multi-process CPU
  parallelism within one instance — fine for I/O-bound serial consoles.
- Concurrent `exec`/`read` calls on the same VM share its output
  stream (the earlier registrant wins complete drains).
- `exec`'s prompt must appear at the end of the output (it usually
does: a shell prompt doesn't end with a newline).
- Microsoft Windows platform was not tested but could be supported.
