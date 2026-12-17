#!/usr/bin/env perl
# serencp.pl - MCP (2026-07-28) server giving an LLM access to a QEMU VM
# serial console over a plain TCP socket. No PTY, no Telnet, it never
# launches/manages QEMU: it is a socket client of an already-running
# QEMU (-serial tcp::<port>,server,nowait) or of mockvm.pl.
use strict;
use warnings;
use utf8;
use Encode qw(encode_utf8 decode_utf8 FB_CROAK);
use JSON::PP qw(decode_json encode_json);
use MIME::Base64 qw(decode_base64);
use IO::Socket::INET;
use IO::Select;
use POSIX qw(strftime);
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
use Errno qw(EAGAIN EWOULDBLOCK EINTR);
use Getopt::Long;
use Time::HiRes qw(sleep time);
our $VERSION           = "0.1";
our $PROTOCOL_VERSION  = "2026-07-28";
our $RESOURCE_URI      = "vm://serial/output";
our $MAX_BUFFER_LINES  = 5000;
our $MAX_BUFFER_BYTES  = 256 * 1024;
our $AUTO_PORT_TRIES   = 10;    # 4555, 4556, ... when --port not given
our $MAX_HTTP_BODY     = 1024 * 1024;
our %options;
GetOptions(\%options,
    'port=i',        # VM serial TCP port (explicit: single source of truth)
    'vm-host=s',     # VM serial TCP host, default 127.0.0.1
    'host=s',        # HTTP bind host, default 127.0.0.1
    'http-port=i',   # MCP HTTP listen port, default 8080 (NOT the VM port)
    'help',
) or exit 1;
if ($options{help}) {
    print "Usage: $0 [--port=4555] [--vm-host=127.0.0.1] [--host=127.0.0.1] [--http-port=8080]\n";
    print "Without --port, ports 4555..4564 are probed in order on (re)connect.\n";
    exit 0;
}
our $VM_PORT_EXPLICIT = exists $options{port} ? $options{port} : undef;
our $VM_HOST          = $options{'vm-host'} // '127.0.0.1';
our $HTTP_HOST        = $options{host}      // '127.0.0.1';
our $HTTP_PORT        = $options{'http-port'} // 8080;
our $MCP_PATH         = '/mcp';
use constant {
    MCP_PARSE_ERROR           => -32700,
    MCP_INVALID_REQUEST       => -32600,
    MCP_METHOD_NOT_FOUND      => -32601,
    MCP_INVALID_PARAMS        => -32602,
    MCP_INTERNAL_ERROR        => -32603,
    MCP_HEADER_MISMATCH       => -32020,
    MCP_UNSUPPORTED_VERSION   => -32022,
};
our $running            = 1;
our $vm_sock;                       # connected VM serial socket (or undef)
our $vm_port_connected;             # port we actually connected to
our $vm_next_try         = 0;       # earliest time to (re)try connecting
our $vm_last_fail_log    = 0;
our $buffer              = '';      # unread bytes only; every read drains it
our $buffer_truncated    = '';      # '' or notice fragment when cap dropped data
our %http_conns;                    # fd => {sock, read_buf, outbuf, ...}
our $main_select         = IO::Select->new();
our $vm_select           = IO::Select->new();
sub debug { print STDERR "[serencp $$] $_[0]\n"; }
sub set_nonblocking {
    my ($fh) = @_;
    my $flags = fcntl($fh, F_GETFL, 0);
    return unless defined $flags;
    fcntl($fh, F_SETFL, $flags | O_NONBLOCK);
}
sub http_date { strftime("%a, %d %b %Y %H:%M:%S GMT", gmtime(time())) }
# --- text / buffer -------------------------------------------------------
sub safe_text {
    my ($raw) = @_;
    return "" unless defined $raw && length $raw;
    my $text;
    eval { $text = decode_utf8($raw, FB_CROAK); 1 } or do {
        $text = $raw;
        $text =~ s/([^\x20-\x7E\r\n\t])/sprintf("\\x{%02X}", ord($1))/ge;
    };
    return $text;
}
sub buffer_append {
    my ($bytes) = @_;
    return unless defined $bytes && length $bytes;
    $buffer .= $bytes;
    if (length($buffer) > $MAX_BUFFER_BYTES) {
        substr($buffer, 0, length($buffer) - $MAX_BUFFER_BYTES, '');
        $buffer_truncated = "only the last $MAX_BUFFER_BYTES bytes are shown";
    }
    my $lines = () = $buffer =~ /\n/g;
    if ($lines > $MAX_BUFFER_LINES) {
        my $drop = $lines - $MAX_BUFFER_LINES;
        while ($drop-- > 0) {
            my $i = index($buffer, "\n");
            last if $i < 0;
            substr($buffer, 0, $i + 1, '');
        }
        $buffer_truncated = "only the last $MAX_BUFFER_LINES lines are shown";
    }
}
# Consume-and-flush: return buffered output, then clear everything.
# With $tail > 0 return only the last $tail lines (still clearing all).
sub buffer_drain {
    my ($tail) = @_;
    $tail //= 0;
    my $raw       = $buffer;
    my $truncated = $buffer_truncated;
    $buffer            = '';
    $buffer_truncated  = '';
    my $text = safe_text($raw);
    if ($tail > 0) {
        my @lines = split(/(?<=\n)/, $text);
        $text = join('', @lines > $tail ? @lines[-$tail .. -1] : @lines)
          if @lines > $tail;
    }
    $text = "[⚠️ Buffer full: $truncated]\n" . $text if length $truncated;
    return $text;
}
sub buffer_discard { $buffer = ''; $buffer_truncated = ''; return; }
# --- VM serial TCP socket -------------------------------------------------
sub vm_candidates {
    return ($VM_PORT_EXPLICIT) if defined $VM_PORT_EXPLICIT;
    return (4555 .. 4555 + $AUTO_PORT_TRIES - 1);
}
sub try_connect_vm {
    return 1 if $vm_sock;
    for my $port (vm_candidates()) {
        my $sock = IO::Socket::INET->new(
            PeerAddr => $VM_HOST, PeerPort => $port,
            Proto => 'tcp', Timeout => 2,
        );
        if ($sock) {
            set_nonblocking($sock);
            $vm_sock            = $sock;
            $vm_port_connected = $port;
            $main_select->add($sock);
            $vm_select->add($sock);
            debug("connected to VM serial at $VM_HOST:$port"
                  . (defined $VM_PORT_EXPLICIT ? " (explicit --port)"
                     : " (auto-probed, --port not given)"));
            return 1;
        }
    }
    my $now = time();
    if ($now - $vm_last_fail_log >= 5) {
        $vm_last_fail_log = $now;
        my @c = vm_candidates();
        debug("no VM serial listener at $VM_HOST:" . join(',', @c)
              . " yet; retrying");
    }
    $vm_next_try = $now + 1;
    return 0;
}
sub close_vm {
    return unless $vm_sock;
    eval { $main_select->remove($vm_sock) };
    eval { $vm_select->remove($vm_sock) };
    eval { close($vm_sock) };
    $vm_sock            = undef;
    $vm_port_connected  = undef;
    $vm_next_try        = time() + 0.5;
    debug("VM serial connection closed; will reconnect");
}
# Read available bytes into the unread buffer. Blocks up to $timeout
# waiting for the first chunk. Returns bytes read (0 = none / -1 = closed).
sub pump_vm {
    my ($timeout) = @_;
    $timeout //= 0;
    return 0 unless $vm_sock;
    if ($timeout > 0) {
        my @r = $vm_select->can_read($timeout);
        return 0 unless @r;
    }
    my $total = 0;
    my $chunk = '';
    my $first = 1;
    while (1) {
        # After the first chunk, keep collecting until the guest goes
        # quiet for 20ms (serial output drips in a few bytes at a time):
        # subscription notifications then carry readable chunks instead
        # of one event per handful of bytes.
        if (!$first) {
            my @r = $vm_select->can_read(0.02);
            last unless @r;
        }
        $first = 0;
        my $buf;
        my $n = sysread($vm_sock, $buf, 16384);
        if (!defined $n) {
            last if $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR};
            close_vm();
            return -1;
        }
        if ($n == 0) { close_vm(); return -1; }
        buffer_append($buf);
        $chunk .= $buf;
        $total += $n;
        last if $total >= 65536;
    }
    notify_vm_updated($chunk) if $total > 0;
    return $total;
}
sub send_vm {
    my ($bytes) = @_;
    return 0 unless try_connect_vm();
    my $sel   = IO::Select->new($vm_sock);
    my $off   = 0;
    my $start = time();
    while ($off < length($bytes)) {
        my $w = syswrite($vm_sock, $bytes, length($bytes) - $off, $off);
        if (defined $w) { $off += $w; next; }
        if ($!{EINTR} || $!{EAGAIN} || $!{EWOULDBLOCK}) {
            return 0 if time() - $start >= 5;
            $sel->can_write(0.05);
            next;
        }
        close_vm();
        return 0;
    }
    return 1;
}
# Pump until the buffer is non-empty or the deadline passes.
# Also flushes pending HTTP/SSE output while waiting.
sub wait_for_buffer {
    my ($deadline) = @_;
    while (!length($buffer) && time() < $deadline) {
        if (!$vm_sock) {
            try_connect_vm();
            unless ($vm_sock) {
                flush_http_writes();
                sleep(0.05);
                next;
            }
        }
        my $left = $deadline - time();
        last if $left <= 0;
        pump_vm($left);
        flush_http_writes();
    }
    return length($buffer) ? 1 : 0;
}
# --- JSON-RPC helpers -----------------------------------------------------
sub jsonrpc_error {
    my ($id, $code, $message, $data) = @_;
    my $obj = { jsonrpc => "2.0", id => $id,
                error => { code => $code + 0, message => $message } };
    $obj->{error}{data} = $data if defined $data;
    return $obj;
}
sub result_obj {
    my ($id, $result) = @_;
    $result->{resultType} = "complete";
    return { jsonrpc => "2.0", id => $id, result => $result };
}
sub tool_result {
    my ($text, $is_error, $structured) = @_;
    my $r = {
        resultType => "complete",
        content    => [{ type => "text", text => $text }],
        isError    => $is_error ? JSON::PP::true : JSON::PP::false,
    };
    $r->{structuredContent} = $structured if defined $structured;
    return $r;
}
# --- tools (exactly three) -------------------------------------------------
sub tool_exec {
    my ($args) = @_;
    my $command = $args->{command};
    return tool_result("exec: 'command' (string) is required", 1)
      unless defined $command && !ref($command);
    my $prompt = defined $args->{prompt_regex} ? $args->{prompt_regex}
               : '[$#>] $';
    return tool_result("exec: 'prompt_regex' must be a string", 1)
      if ref($prompt);
    my $timeout_ms = defined $args->{timeout_ms} ? $args->{timeout_ms} : 5000;
    return tool_result("exec: 'timeout_ms' must be a non-negative integer", 1)
      unless "$timeout_ms" =~ /^\d+$/;
    # Match at the end of the output, allowing trailing whitespace and
    # ANSI escape sequences after the prompt (e.g. BusyBox ash on Alpine
    # emits ESC[6n, a cursor-position query, right after the prompt).
    # A trailing '$'/'\z' anchor inside the caller's pattern is dropped
    # first (the wrapper enforces end-of-output itself); otherwise the
    # pattern's own '$' would fail before the trailing escapes.
    my $p = $prompt;
    $p =~ s/\\z\z//s;
    $p =~ s/(?<!\\)\$\z//s;
    my $re = eval { qr/(?:$p)(?:[ \t\r\n]|\x1b\[[0-9;]*[A-Za-z])*\z/s };
    return tool_result("exec: invalid prompt_regex: $@", 1) if $@ || !$re;
    return tool_result("exec: VM serial socket not connected "
                       . "($VM_HOST:" . join(',', vm_candidates()) . ")", 1)
      unless try_connect_vm();
    pump_vm(0);            # capture anything already on the wire...
    buffer_discard();      # ...then drain stale unread output
    unless (send_vm(encode_utf8("$command\n"))) {
        return tool_result("exec: failed to write command to VM serial", 1);
    }
    my $deadline  = time() + $timeout_ms / 1000;
    my $timed_out = 1;
    while (time() < $deadline) {
        my $left = $deadline - time();
        my $n = pump_vm($left);
        flush_http_writes();
        last if $n == -1 && !$vm_sock;
        if (length($buffer) && safe_text($buffer) =~ $re) {
            $timed_out = 0;
            last;
        }
    }
    my $out = buffer_drain(0);
    return tool_result($out, 0,
        { timed_out => $timed_out ? JSON::PP::true : JSON::PP::false });
}
sub tool_write {
    my ($args) = @_;
    my $input = $args->{input};
    $input = $args->{text} if !defined $input && defined $args->{text};
    return tool_result("write: 'input' (string) is required", 1)
      unless defined $input && !ref($input);
    my $append = $args->{append_newline} ? 1 : 0;
    return tool_result("write: VM serial socket not connected "
                       . "($VM_HOST:" . join(',', vm_candidates()) . ")", 1)
      unless try_connect_vm();
    pump_vm(0);
    buffer_discard();      # every write drains unread data first
    my $bytes = encode_utf8($append ? "$input\n" : $input);
    return tool_result(sprintf("write: failed to send %d byte(s)", length($bytes)), 1)
      unless send_vm($bytes);
    return tool_result(sprintf("written %d byte(s)", length($bytes)), 0);
}
sub tool_read {
    my ($args) = @_;
    my $wait_ms = defined $args->{wait_ms} ? $args->{wait_ms} : 1000;
    my $tail    = defined $args->{tail}    ? $args->{tail}    : 0;
    return tool_result("read: 'wait_ms' must be a non-negative integer", 1)
      unless "$wait_ms" =~ /^\d+$/;
    return tool_result("read: 'tail' must be a non-negative integer", 1)
      unless "$tail" =~ /^\d+$/;
    if (!length($buffer) && $wait_ms > 0) {
        wait_for_buffer(time() + $wait_ms / 1000);
    }
    my $out = buffer_drain($tail + 0);
    return tool_result($out, 0);
}
my %TOOLS = (
    exec => {
        title => "Execute a command on the VM serial console",
        description =>
          "Send a command to the VM serial shell, wait until prompt_regex "
          . "reappears at the end of the output or timeout_ms expires, and "
          . "return only the post-command output (stale unread output is "
          . "drained first). Default prompt_regex is '[\$#>] \$'.",
        inputSchema => { type => "object", properties => {
            command      => { type => "string", description => "Command to run" },
            prompt_regex => { type => "string", description => "Perl regex, matched at end of output (default: [\$#>] \$)" },
            timeout_ms   => { type => "integer", description => "Max wait in ms (default: 5000)" },
        }, required => ["command"] },
        handler => \&tool_exec,
    },
    write => {
        title => "Write raw input to the VM serial console",
        description =>
          "Send raw characters (Ctrl+C, Enter, password, GRUB keys, ...) "
          . "without waiting for a prompt. Drains unread output first. "
          . "append_newline=true appends a newline.",
        inputSchema => { type => "object", properties => {
            input           => { type => "string", description => "Raw input to send" },
            append_newline  => { type => "boolean", description => "Append '\\n' after input (default: false)" },
        }, required => ["input"] },
        handler => \&tool_write,
    },
    read => {
        title => "Read new VM serial console output",
        description =>
          "Wait up to wait_ms for new output, return the unread output and "
          . "clear the buffer (empty string means nothing new arrived). "
          . "tail>0 returns only the last tail lines, still clearing all.",
        inputSchema => { type => "object", properties => {
            wait_ms => { type => "integer", description => "Max wait in ms (default: 1000)" },
            tail    => { type => "integer", description => "Return only last N lines (default: 0 = all)" },
        } },
        handler => \&tool_read,
    },
);
# --- MCP 2026-07-28 request handling ---------------------------------------
sub handle_request {
    my ($req) = @_;
    return jsonrpc_error(undef, MCP_INVALID_REQUEST, "Invalid Request: body must be an object")
      if !$req || ref($req) ne 'HASH';
    my $id     = $req->{id};
    my $method = $req->{method};
    my $params = $req->{params};
    $params = {} if !defined $params;
    return jsonrpc_error($id, MCP_INVALID_REQUEST, "Invalid Request: jsonrpc must be '2.0'")
      if !defined $req->{jsonrpc} || $req->{jsonrpc} ne '2.0';
    return jsonrpc_error($id, MCP_INVALID_REQUEST, "Invalid Request: method must be a non-empty string")
      if !defined $method || ref($method) || $method eq '';
    return undef if !defined $id;    # notification: no response (HTTP 202)
    if ($method eq 'initialize') {
        return jsonrpc_error($id, MCP_METHOD_NOT_FOUND,
            "Method not found: initialize is not supported in $PROTOCOL_VERSION; use server/discover");
    }
    if ($method eq 'server/discover') {
        return result_obj($id, {
            supportedVersions => [$PROTOCOL_VERSION],
            capabilities => {
                tools     => {},
                resources => { subscribe => JSON::PP::true },
            },
            _meta => { 'io.modelcontextprotocol/serverInfo' =>
                       { name => "serencp", version => $VERSION } },
            instructions =>
              "QEMU VM serial console over TCP. exec runs a shell command and "
              . "returns post-command output; write sends raw interactive "
              . "input; read consumes new unread output (each read/write "
              . "drains the buffer, so '' means no new bytes arrived). "
              . "Resource $RESOURCE_URI behaves exactly like the read tool; "
              . "subscriptions/listen notifications for it carry the newly "
              . "arrived output in params.text, so subscribers need not poll.",
            ttlMs => 60000, cacheScope => "public",
        });
    }
    if ($method eq 'tools/list') {
        my @tools = map {
            { name => $_, title => $TOOLS{$_}{title},
              description => $TOOLS{$_}{description},
              inputSchema => $TOOLS{$_}{inputSchema} }
        } sort keys %TOOLS;
        return result_obj($id, { tools => \@tools,
                                 ttlMs => 300000, cacheScope => "public" });
    }
    if ($method eq 'tools/call') {
        return jsonrpc_error($id, MCP_INVALID_PARAMS, "Invalid params: params must be an object")
          if ref($params) ne 'HASH';
        my $name = $params->{name};
        return jsonrpc_error($id, MCP_INVALID_PARAMS, "Invalid params: tool name required")
          unless defined $name && length($name);
        my $tool = $TOOLS{$name}
          or return jsonrpc_error($id, MCP_INVALID_PARAMS, "Unknown tool: $name");
        my $args = $params->{arguments} // {};
        return jsonrpc_error($id, MCP_INVALID_PARAMS, "Invalid params: arguments must be an object")
          if ref($args) ne 'HASH';
        my $res = $tool->{handler}->($args);
        return { jsonrpc => "2.0", id => $id, result => $res };
    }
    if ($method eq 'resources/list') {
        return result_obj($id, {
            resources => [{
                uri => $RESOURCE_URI, name => "VM serial console output",
                description => "Unread QEMU serial console output. Reading it "
                             . "consumes and clears the buffer, exactly like "
                             . "the read tool.",
                mimeType => "text/plain",
            }],
            ttlMs => 0, cacheScope => "private",
        });
    }
    if ($method eq 'resources/read') {
        return jsonrpc_error($id, MCP_INVALID_PARAMS, "Invalid params: params must be an object")
          if ref($params) ne 'HASH';
        my $uri = $params->{uri};
        return jsonrpc_error($id, MCP_INVALID_PARAMS, "Invalid params: uri required")
          unless defined $uri && length($uri);
        return jsonrpc_error($id, MCP_METHOD_NOT_FOUND, "Resource not found: $uri")
          if $uri ne $RESOURCE_URI;
        # Same consume-and-flush semantics as the read tool (shared drain).
        pump_vm(0);
        my $text = buffer_drain(0);
        return result_obj($id, {
            contents => [{ uri => $uri, mimeType => "text/plain", text => $text }],
            ttlMs => 0, cacheScope => "private",
        });
    }
    if ($method eq 'subscriptions/listen') {
        # Handled at the HTTP layer (long-lived SSE stream); not a
        # one-shot JSON-RPC response.
        return jsonrpc_error($id, MCP_INVALID_REQUEST,
            "subscriptions/listen must be sent with Accept: text/event-stream");
    }
    return jsonrpc_error($id, MCP_METHOD_NOT_FOUND, "Method not found: $method");
}
sub decode_header_value {
    my ($v) = @_;
    return $v unless defined $v;
    if ($v =~ /^=\?base64\?(.*)\?=$/s) {
        my $bytes = decode_base64($1);
        my $text = eval { decode_utf8($bytes, FB_CROAK) };
        return defined $text ? $text : $bytes;
    }
    return $v;
}
# Validate mandatory 2026-07-28 headers against the body.
# Returns (http_status, error_obj) or (0, undef) when valid.
sub validate_headers {
    my ($headers, $payload) = @_;
    my $id     = ref($payload) eq 'HASH' ? $payload->{id} : undef;
    my $method = ref($payload) eq 'HASH' ? $payload->{method} : undef;
    my $params = ref($payload) eq 'HASH' ? $payload->{params} : undef;
    $params = {} if ref($params) ne 'HASH';
    my $meta = ref($params->{_meta}) eq 'HASH' ? $params->{_meta} : {};
    my $mismatch = sub {
        my ($msg) = @_;
        return (400, jsonrpc_error($id, MCP_HEADER_MISMATCH,
                                   "HeaderMismatch: $msg"));
    };
    my $ver = $headers->{'mcp-protocol-version'};
    return $mismatch->("missing MCP-Protocol-Version header") unless defined $ver;
    my $body_ver = $meta->{'io.modelcontextprotocol/protocolVersion'};
    return $mismatch->("missing io.modelcontextprotocol/protocolVersion in params._meta")
      unless defined $body_ver;
    return $mismatch->("MCP-Protocol-Version header '$ver' does not match "
                       . "_meta protocolVersion '$body_ver'")
      if $body_ver ne $ver;
    if ($ver ne $PROTOCOL_VERSION) {
        return (400, jsonrpc_error($id, MCP_UNSUPPORTED_VERSION,
            "Unsupported protocol version",
            { supported => [$PROTOCOL_VERSION], requested => "$ver" }));
    }
    my $mcp_method = $headers->{'mcp-method'};
    return $mismatch->("missing Mcp-Method header") unless defined $mcp_method;
    return $mismatch->("Mcp-Method header '$mcp_method' does not match "
                       . "body method '" . (defined $method ? $method : '') . "'")
      if !defined $method || $mcp_method ne $method;
    if ($method eq 'tools/call' || $method eq 'prompts/get') {
        my $expected = $params->{name};
        my $hdr = $headers->{'mcp-name'};
        return $mismatch->("missing Mcp-Name header (required for $method)")
          unless defined $hdr;
        return $mismatch->("Mcp-Name header does not match params.name")
          if !defined $expected || decode_header_value($hdr) ne $expected;
    } elsif ($method eq 'resources/read') {
        my $expected = $params->{uri};
        my $hdr = $headers->{'mcp-name'};
        return $mismatch->("missing Mcp-Name header (required for resources/read)")
          unless defined $hdr;
        return $mismatch->("Mcp-Name header does not match params.uri")
          if !defined $expected || decode_header_value($hdr) ne $expected;
    }
    return (0, undef);
}
# --- HTTP layer -------------------------------------------------------------
sub queue_http_response {
    my ($fd, $status, $reason, $headers, $body, $close) = @_;
    return unless exists $http_conns{$fd};
    my %h = (
        'Date'                        => http_date(),
        'Server'                      => "serencp/$VERSION",
        'Access-Control-Allow-Origin' => '*',
        'Access-Control-Allow-Headers' =>
          'Content-Type, Accept, MCP-Protocol-Version, Mcp-Method, Mcp-Name',
        'Access-Control-Allow-Methods' => 'POST, OPTIONS',
        %{ $headers || {} },
    );
    $body //= '';
    $h{'Content-Length'} = length($body) unless exists $h{'Content-Length'};
    my $resp = "HTTP/1.1 $status $reason\r\n";
    $resp .= "$_: $h{$_}\r\n" for sort keys %h;
    $resp .= "\r\n" . $body;
    $http_conns{$fd}{outbuf} .= $resp;
    $http_conns{$fd}{close_after_write} = $close ? 1 : 0;
}
sub queue_json_response {
    my ($fd, $status, $obj, $close) = @_;
    queue_http_response($fd, $status,
        $status == 200 ? 'OK' : $status == 400 ? 'Bad Request'
        : $status == 404 ? 'Not Found' : $status == 405 ? 'Method Not Allowed'
        : 'Error',
        { 'Content-Type' => 'application/json; charset=utf-8',
          'Connection'   => 'close' },
        encode_json($obj), $close);
}
sub http_status_for {
    my ($obj) = @_;
    return 200 unless $obj && $obj->{error};
    my $code = $obj->{error}{code} // 0;
    return 404 if $code == MCP_METHOD_NOT_FOUND;
    return 400 if $code == MCP_HEADER_MISMATCH || $code == MCP_UNSUPPORTED_VERSION
               || $code == MCP_PARSE_ERROR  || $code == MCP_INVALID_REQUEST
               || $code == MCP_INVALID_PARAMS;
    return 400;
}
sub queue_sse_payload {
    my ($fd, $payload) = @_;
    return unless exists $http_conns{$fd};
    $http_conns{$fd}{outbuf} .= sprintf("%X\r\n%s\r\n", length($payload), $payload);
}
sub notify_vm_updated {
    my ($chunk_bytes) = @_;
    # Push the newly arrived bytes themselves in the notification, so a
    # subscriber gets each answer as it arrives and never has to poll
    # 'read'. This does NOT consume the unread buffer: 'read' /
    # 'resources/read' still own consumption (consume-and-flush).
    my $chunk_text = safe_text($chunk_bytes // '');
    for my $fd (keys %http_conns) {
        my $conn = $http_conns{$fd};
        next unless $conn->{sse};
        my $subs = $conn->{resource_subscriptions} or next;
        next unless grep { $_ eq $RESOURCE_URI } @$subs;
        my $msg = {
            jsonrpc => "2.0",
            method  => "notifications/resources/updated",
            params  => {
                _meta => { 'io.modelcontextprotocol/subscriptionId' => $conn->{sub_id} },
                uri   => $RESOURCE_URI,
                text  => $chunk_text,
            },
        };
        queue_sse_payload($fd, "event: message\ndata: " . encode_json($msg) . "\n\n");
    }
}
sub close_http_conn {
    my ($fd) = @_;
    my $conn = delete $http_conns{$fd} or return;
    eval { $main_select->remove($conn->{sock}) } if $conn->{sock};
    eval { close($conn->{sock}) } if $conn->{sock};
}
sub flush_http_writes {
    for my $fd (keys %http_conns) {
        my $conn = $http_conns{$fd};
        next unless length($conn->{outbuf} // '');
        my $written = syswrite($conn->{sock}, $conn->{outbuf});
        if (defined $written) {
            substr($conn->{outbuf}, 0, $written, '');
        } elsif (!($!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR})) {
            debug("HTTP write error on fd $fd: $!");
            close_http_conn($fd);
            next;
        }
        if (($conn->{close_after_write} || 0) && length($conn->{outbuf}) == 0) {
            close_http_conn($fd);
        }
    }
}
sub start_sse_subscription {
    my ($fd, $payload) = @_;
    my $params = ref($payload->{params}) eq 'HASH' ? $payload->{params} : {};
    my $filter = ref($params->{notifications}) eq 'HASH' ? $params->{notifications} : {};
    my $subs   = ref($filter->{resourceSubscriptions}) eq 'ARRAY'
                 ? $filter->{resourceSubscriptions} : [];
    my $conn = $http_conns{$fd};
    $conn->{sse}                      = 1;
    $conn->{sub_id}                   = $payload->{id};
    $conn->{resource_subscriptions}   = $subs;
    $conn->{close_after_write}        = 0;
    my $head = "HTTP/1.1 200 OK\r\n"
      . "Date: " . http_date() . "\r\n"
      . "Server: serencp/$VERSION\r\n"
      . "Content-Type: text/event-stream\r\n"
      . "Cache-Control: no-cache\r\n"
      . "Connection: keep-alive\r\n"
      . "Transfer-Encoding: chunked\r\n"
      . "Access-Control-Allow-Origin: *\r\n\r\n";
    $conn->{outbuf} .= $head;
    queue_sse_payload($fd, ": serencp subscription open\n\n");
    return;
}
sub handle_http_request {
    my ($fd, $req) = @_;
    my ($path) = split /\?/, ($req->{target} // ''), 2;
    if ($path ne $MCP_PATH) {
        queue_json_response($fd, 404,
            jsonrpc_error(undef, MCP_METHOD_NOT_FOUND, "Not Found"), 1);
        return;
    }
    if ($req->{method} eq 'OPTIONS') {
        queue_http_response($fd, 204, 'No Content',
            { 'Content-Length' => 0, 'Connection' => 'close' }, '', 1);
        return;
    }
    if ($req->{method} ne 'POST') {
        queue_json_response($fd, 405,
            jsonrpc_error(undef, MCP_METHOD_NOT_FOUND,
                "Only POST /mcp is supported; use POST subscriptions/listen for SSE"), 1);
        return;
    }
    my $payload;
    eval { $payload = decode_json($req->{body}); 1 } or do {
        queue_json_response($fd, 400,
            jsonrpc_error(undef, MCP_PARSE_ERROR, "Parse error", "$@"), 1);
        return;
    };
    if (ref($payload) eq 'ARRAY') {
        queue_json_response($fd, 400,
            jsonrpc_error(undef, MCP_INVALID_REQUEST,
                "Invalid Request: batch requests are not supported"), 1);
        return;
    }
    my ($status, $err) = validate_headers($req->{headers}, $payload);
    if ($err) {
        queue_json_response($fd, $status, $err, 1);
        return;
    }
    my $method = ref($payload) eq 'HASH' ? $payload->{method} : undef;
    if (defined $method && $method eq 'subscriptions/listen' && defined $payload->{id}) {
        start_sse_subscription($fd, $payload);
        return;
    }
    my $response = eval { handle_request($payload) };
    if ($@) {
        queue_json_response($fd, 400,
            jsonrpc_error(ref($payload) eq 'HASH' ? $payload->{id} : undef,
                          MCP_INTERNAL_ERROR, "Internal error", "$@"), 1);
        return;
    }
    if ($response) {
        queue_json_response($fd, http_status_for($response), $response, 1);
    } else {
        queue_http_response($fd, 202, 'Accepted',
            { 'Content-Length' => 0, 'Connection' => 'close' }, '', 1);
    }
}
sub extract_http_request {
    my ($conn) = @_;
    unless ($conn->{headers_parsed}) {
        my $pos = index($conn->{read_buf}, "\r\n\r\n");
        my $sep = 4;
        if ($pos < 0) { $pos = index($conn->{read_buf}, "\n\n"); $sep = 2; }
        return unless $pos >= 0;
        my $head = substr($conn->{read_buf}, 0, $pos, '');
        substr($conn->{read_buf}, 0, $sep, '');
        my @lines = split /\r?\n/, $head;
        my $start = shift @lines;
        return unless defined $start && length $start;
        my ($method, $target) = split /\s+/, $start, 3;
        my %headers;
        for my $line (@lines) {
            next unless $line =~ /^([^:]+):\s*(.*)$/;
            $headers{lc $1} = $2;
        }
        $conn->{headers_parsed} = 1;
        $conn->{method}         = $method;
        $conn->{target}         = $target;
        $conn->{headers}        = \%headers;
        $conn->{content_length} = int($headers{'content-length'} || 0);
        if (($method eq 'GET' || $method eq 'OPTIONS') && $conn->{content_length} == 0) {
            return { method => $method, target => $target,
                     headers => \%headers, body => '' };
        }
    }
    return unless $conn->{headers_parsed};
    if (($conn->{content_length} || 0) > $MAX_HTTP_BODY) {
        return { method => $conn->{method}, target => $conn->{target},
                 headers => $conn->{headers}, body => '',
                 too_large => 1 };
    }
    return unless length($conn->{read_buf}) >= ($conn->{content_length} || 0);
    my $body = substr($conn->{read_buf}, 0, $conn->{content_length}, '');
    return { method => $conn->{method}, target => $conn->{target},
             headers => $conn->{headers}, body => $body };
}
sub start_http_mcp_server {
    $SIG{INT}  = sub { $running = 0 };
    $SIG{TERM} = sub { $running = 0 };
    $SIG{PIPE} = 'IGNORE';
    my $server = IO::Socket::INET->new(
        LocalAddr  => $HTTP_HOST, LocalPort => $HTTP_PORT,
        Proto => 'tcp', Listen => 100, ReuseAddr => 1, Blocking => 0,
    ) or die "Cannot listen on $HTTP_HOST:$HTTP_PORT: $!";
    set_nonblocking($server);
    $main_select->add($server);
    my $server_fd = fileno($server);
    debug("MCP $PROTOCOL_VERSION server on http://$HTTP_HOST:$HTTP_PORT$MCP_PATH"
          . " (VM serial: $VM_HOST:"
          . (defined $VM_PORT_EXPLICIT ? $VM_PORT_EXPLICIT
             : "auto 4555-$AUTO_PORT_TRIES") . ")");
    try_connect_vm();
    while ($running) {
        if (!$vm_sock && time() >= $vm_next_try) { try_connect_vm(); }
        for my $fh ($main_select->can_read(0.05)) {
            my $fd = fileno($fh);
            next unless defined $fd;
            if ($fd == $server_fd) {
                while (my $client = $server->accept()) {
                    set_nonblocking($client);
                    my $cfd = fileno($client);
                    $http_conns{$cfd} = {
                        sock => $client, read_buf => '', outbuf => '',
                        headers_parsed => 0, close_after_write => 0,
                    };
                    $main_select->add($client);
                }
                next;
            }
            if ($vm_sock && $fd == fileno($vm_sock)) {
                pump_vm(0);
                next;
            }
            if (exists $http_conns{$fd}) {
                my $conn = $http_conns{$fd};
                my $buf = '';
                my $n = sysread($conn->{sock}, $buf, 8192);
                if (!defined $n) {
                    next if $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR};
                    close_http_conn($fd);
                    next;
                }
                if ($n == 0) { close_http_conn($fd); next; }
                $conn->{read_buf} .= $buf;
                if (my $req = extract_http_request($conn)) {
                    if ($req->{too_large}) {
                        queue_json_response($fd, 400,
                            jsonrpc_error(undef, MCP_INVALID_REQUEST,
                                "Invalid Request: body too large"), 1);
                    } else {
                        handle_http_request($fd, $req);
                    }
                }
                next;
            }
        }
        flush_http_writes();
    }
    # Graceful SSE closure, then shutdown.
    for my $fd (keys %http_conns) {
        my $conn = $http_conns{$fd};
        next unless $conn->{sse};
        my $msg = { jsonrpc => "2.0", id => $conn->{sub_id},
                    result => { resultType => "complete",
                        _meta => { 'io.modelcontextprotocol/subscriptionId'
                                   => $conn->{sub_id} } } };
        queue_sse_payload($fd, "event: message\ndata: " . encode_json($msg) . "\n\n");
        $conn->{outbuf} .= "0\r\n\r\n";
        $conn->{close_after_write} = 1;
    }
    for (1 .. 20) {
        flush_http_writes();
        last unless keys %http_conns;
        sleep(0.05);
    }
    close_vm();
    debug("shutdown complete");
}
start_http_mcp_server() unless caller;
