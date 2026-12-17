# serencp — QEMU serial console MCP server

`serencp.pl` is a Perl (core modules only) MCP server that gives an LLM
fast, paginated-free access to a QEMU VM's serial console. One instance
serves exactly one VM: to drive several VMs, run one serencp instance
per VM (e.g. each sub-agent launches its own with its VM's `--vmport`
and a unique `--listenport`). It connects to QEMU over a plain TCP
socket (`IO::Socket::INET`) and exposes a small request/response tool
surface over HTTP `POST /mcp`.

It implements **only** MCP protocol version **2026-07-28** (stateless):
no `initialize`, no `Mcp-Session-Id`, no legacy compatibility shims.

## Architecture: TCP socket only, no PTY, no Telnet

- The server connects **only** to its one QEMU via a TCP socket
  (`<vm-host>:<port>`, default `127.0.0.1:4555`) using
  `IO::Socket::INET` (core Perl). That is all it needs.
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

`-serial tcp::4555,server,nowait` must use the same port given to
`serencp.pl` with `--vmport` (next section). For a disk-based Alpine
image instead of `-kernel/-initrd`, pass `-drive ...` and boot from
disk; the serial option stays the same, and explicitly **no Telnet**
option is added anywhere. For multiple VMs, run one QEMU process and
one serencp instance per VM, each pair with matching serial port
(`-serial tcp::<port>,server,nowait` ↔ `--vmport=<port>`) and a distinct
MCP `--listenport` per serencp instance.


```sh
qemu-system-x86_64 -m 512 -display none \
  -kernel vmlinuz-virt -initrd initramfs-virt \
  -append "console=ttyS0 modules=loop,squashfs,sd-mod,usb-storage" \
  -cdrom alpine-virt-<version>-x86_64.iso \
  -serial tcp::4555,server,nowait -enable-kvm   # drop -enable-kvm if unavailable
```

## Port configuration

There are two different ports; do not confuse them:

- **VM serial port** — `--vmport=4555`, parsed with `GetOptions` when
  the MCP client launches the server. This launch argument is the
  single source of truth for VM serial port selection. One instance
  serves one VM; there is no multi-VM mode and no `vm_name` tool
  argument.
- **MCP HTTP listen port** — `--listenport=8080` (default `8080`),
  where clients `POST /mcp`.

- `--vmport` **given**: only that exact VM port is ever used. There
  is **no automatic port switching** — if nothing listens there, tools
  report "not connected" (and `read` returns `""` after its wait)
  instead of silently talking to a different VM.
- `--vmport` **omitted**: on (re)connect the server probes
  `4555, 4556, …, 4564` in order and uses the first port that accepts
  a TCP connection. This covers the common case where QEMU itself
  fell back to `4556` because `4555` was already occupied.

Other options: `--vm-host=127.0.0.1` (VM serial TCP host),
`--host=127.0.0.1` (HTTP bind host), `--help`.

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

### Tools (exactly three)

| Tool | Arguments | Behaviour |
|---|---|---|
| `exec` | `command` (required), `timeout_ms` (default `5000`) | Drains stale output, sends `command\n`, waits until the fixed shell prompt (`[$#>] ` at the end of output; trailing whitespace/ANSI escapes such as BusyBox `ESC[6n` are allowed) or `timeout_ms` expires. Returns the output with the echoed command and trailing prompt stripped. `structuredContent.timed_out` says whether the prompt was seen. The fast path for `ls`, `cat`, `systemctl status`, … |
| `write` | `input` (required), `append_newline` (default `false`) | Sends raw characters without waiting for a prompt (Ctrl+C `\x03`, Ctrl+D `\x04`, Enter `\r`, GRUB keys, passwords, `yes/no`). Drains unread output first. `append_newline=true` appends `\n`. |
| `read` | `wait_ms` (default `1000`), `tail` (default `0`) | Waits up to `wait_ms` for new output, returns the unread output and clears the buffer. `tail>0` returns only the last `tail` lines (still clearing everything). `""` = nothing new. Indispensable for boots and long-running commands. |

Command input is terminated with `\n` (both by `exec` and by
`write(append_newline=true)`); use raw `write` with `\r` if a guest
specifically wants CR.

The ceiling notice above is exact, e.g.
`[⚠️ Buffer full: only the last 5000 lines are shown]`
(or `…only the last 262144 bytes are shown` for the byte cap).

### `resources/read` (kept, single consumption path)

`resources/read` for the single resource `vm://serial/output` is
kept (so `subscriptions/listen` notifications have something to
point at), but it is **not** a divergent second path: it calls the
exact same consume-and-flush drain as the `read` tool. Reading the
resource returns the unread output and clears the buffer, with
`ttlMs: 0` / `cacheScope: "private"` because the content is consumed.

## Protocol: MCP 2026-07-28 only

Every `POST /mcp` request is autonomous (stateless) and carries its
metadata in `params._meta`. Mandatory headers on every POST:

| Header | Value |
|---|---|
| `MCP-Protocol-Version` | `2026-07-28` (must match `params._meta["io.modelcontextprotocol/protocolVersion"]`) |
| `Mcp-Method` | the JSON-RPC `method` |
| `Mcp-Name` | `params.name` for `tools/call`/`prompts/get`, `params.uri` for `resources/read` (Base64 sentinel `=?base64?…?=` is decoded before comparison) |

Validation failures:

- Header/body mismatch (method, name, or `_meta` protocol version) →
  HTTP **400** with JSON-RPC error **`-32020` (`HeaderMismatch`)**.
- Matching but unsupported protocol version → HTTP **400** with
  **`-32022`** and `data: {supported: ["2026-07-28"], requested: …}`.
- Unknown method (including legacy `initialize` and removed `ping`)
  → HTTP **404**, code `-32601`. Unknown tool → `-32602`.
- Tool argument/execution problems are reported in-band with
  `isError: true`, so the LLM can self-correct.

Discovery replaces `initialize`: **`server/discover`** announces
`resultType: "complete"`, `supportedVersions: ["2026-07-28"]`,
capabilities (`tools`, and `resources` with `subscribe: true`),
server info, and instructions. All result objects carry
`resultType: "complete"` plus the spec's cache hints where
applicable. Responding to legacy `initialize` is an error.

Long-lived SSE replaces the old `GET /mcp` stream: send
`POST /mcp` with `Mcp-Method: subscriptions/listen`,
`Accept: text/event-stream`, and e.g.
`params.notifications.resourceSubscriptions: ["vm://serial/output"]`.
The server replies with a chunked `text/event-stream` and pushes
`notifications/resources/updated` (with
`io.modelcontextprotocol/subscriptionId` and `uri` only) as a change
notification whenever bytes arrive on the VM serial port. It carries
no resource content: use `read` or `resources/read` to fetch (and
consume) the output. The three tools remain pure request/response.
On shutdown the stream ends with a graceful `subscriptions/listen`
completion result.

## Running

```sh
perl serencp.pl --vmport=4555            # MCP HTTP on 127.0.0.1:8080
perl serencp.pl --vmport=4555 --listenport=18080
perl serencp.pl                        # auto-probe VM ports 4555..4564

# Two VMs = two independent instances (one VM per instance):
perl serencp.pl --vmport=4555 --listenport=18081 &
perl serencp.pl --vmport=4556 --listenport=18082 &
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

## systemd user service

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

(With the unit exactly as above, `--vmport` is omitted and the VM
serial port is auto-probed from 4555 upward. To pin it, change
`ExecStart` to `ExecStart=/usr/bin/perl /path/to/serencp/serencp.pl --vmport=4555`.
For several VMs, run one service instance per VM with its own
`--vmport` and `--listenport`.)

## Testing with `mockvm.pl`

`mockvm.pl` is a fake VM serial console on TCP (GRUB menu, kernel
lines, login prompt, periodic hellos) — no QEMU needed:

```sh
perl mockvm.pl --port 4555 &
perl serencp.pl --vmport=4555 --listenport=8080
curl -s localhost:8080/mcp -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: tools/list' -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}'
```

For several VMs, run one mock + one serencp per VM (the deployment
model used by sub-agents):

```sh
perl mockvm.pl --port 4555 & perl serencp.pl --vmport=4555 --listenport=18081 &
perl mockvm.pl --port 4556 & perl serencp.pl --vmport=4556 --listenport=18082 &
```


## Limitations

- One async event-loop process per VM: concurrent HTTP clients on
  the same VM are multiplexed (an `exec` wait is a per-request state
  machine completed by data/timer events, so it does not block other
  requests on that VM), but there is no multi-process CPU parallelism
  within one instance — fine for I/O-bound serial consoles.
- Concurrent `exec`/`read` calls on the same VM share its output
  stream (the earlier registrant wins complete drains).
- `exec`'s prompt must appear at the end of the output (it usually
  does: a shell prompt doesn't end with a newline).
