#!/usr/bin/env perl
# serencp.pl - MCP 2026-07-28 server for a QEMU VM serial console over TCP.
# No PTY/Telnet; socket client only. One VM per instance, async loop.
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
our $VERSION           = "0.2.0";
our $PROTOCOL_VERSION  = "2026-07-28";
our $MAX_BUFFER_LINES  = 5000;
our $MAX_BUFFER_BYTES  = 256 * 1024;
our $AUTO_PORT_TRIES   = 10;    # 4555, 4556, ... when --vmport not given
our $MAX_HTTP_BODY     = 1024 * 1024;
our $NOTIFY_COALESCE_S = 0.02;  # coalesce serial drips into push chunks
our %options;
Getopt::Long::Configure('no_auto_abbrev');
GetOptions(\%options,
    'vmport=i',      # VM serial TCP port (single source of truth)
    'vm-host=s',     # VM serial TCP host, default 127.0.0.1
    'host=s',        # HTTP bind host, default 127.0.0.1
    'listenport=i',  # MCP HTTP listen port, default 8080 (NOT a VM port)
    'help',
) or exit 1;
if ($options{help}) {
    print "Usage: $0 [--vmport=4555] [--listenport=8080]  (one VM per instance)\n";
    print "Without --vmport, ports 4555..4564 are probed in order on (re)connect.\n";
    exit 0;
}
our $VM_PORT_EXPLICIT = exists $options{vmport} ? $options{vmport} : undef;
our $VM_HOST          = $options{'vm-host'} // '127.0.0.1';
our $HTTP_HOST        = $options{host}      // '127.0.0.1';
our $HTTP_PORT        = $options{listenport} // 8080;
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
# $vm: { name, host, port (undef=auto-probe), sock,
#   buffer, truncated, outbuf, next_try, last_fail_log,
#   notify_buf, notify_at }  -- exactly one VM per instance.
our $vm = {
    name => 'serial', host => $VM_HOST, port => $VM_PORT_EXPLICIT,
    sock => undef,
    buffer => '', truncated => '', outbuf => '',
    next_try => 0, last_fail_log => 0,
    notify_buf => '', notify_at => 0,
};
our %pending;          # http fd => pending tool request state machine
our $pending_seq = 0;
our %http_conns;       # fd => {sock, read_buf, outbuf, ...}
our $main_select = IO::Select->new();
our $running     = 1;
sub vm_uri { return "vm://$_[0]{name}/output"; }
sub debug { print STDERR "[serencp $$] $_[0]\n"; }
sub set_nonblocking {
    my ($fh) = @_;
    my $flags = fcntl($fh, F_GETFL, 0);
    return unless defined $flags;
    fcntl($fh, F_SETFL, $flags | O_NONBLOCK);
}
sub http_date { strftime("%a, %d %b %Y %H:%M:%S GMT", gmtime(time())) }
# --- text / per-VM buffer ---------------------------------------------------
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
    my ($vm, $bytes) = @_;
    return unless defined $bytes && length $bytes;
    $vm->{buffer} .= $bytes;
    if (length($vm->{buffer}) > $MAX_BUFFER_BYTES) {
        substr($vm->{buffer}, 0,
               length($vm->{buffer}) - $MAX_BUFFER_BYTES, '');
        $vm->{truncated} = "only the last $MAX_BUFFER_BYTES bytes are shown";
    }
    my $lines = () = $vm->{buffer} =~ /\n/g;
    if ($lines > $MAX_BUFFER_LINES) {
        my $drop = $lines - $MAX_BUFFER_LINES;
        while ($drop-- > 0) {
            my $i = index($vm->{buffer}, "\n");
            last if $i < 0;
            substr($vm->{buffer}, 0, $i + 1, '');
        }
        $vm->{truncated} = "only the last $MAX_BUFFER_LINES lines are shown";
    }
}
# Consume-and-flush: return buffered output, then clear everything.
# With $tail > 0 return only the last $tail lines (still clearing all).
sub buffer_drain {
    my ($vm, $tail) = @_;
    $tail //= 0;
    my $raw       = $vm->{buffer};
    my $truncated = $vm->{truncated};
    $vm->{buffer}    = '';
    $vm->{truncated} = '';
    my $text = safe_text($raw);
    if ($tail > 0) {
        my @lines = split(/(?<=\n)/, $text);
        $text = join('', @lines > $tail ? @lines[-$tail .. -1] : @lines)
          if @lines > $tail;
    }
    $text = "[⚠️ Buffer full: $truncated]\n" . $text if length $truncated;
    return $text;
}
sub buffer_discard {
    my ($vm) = @_;
    $vm->{buffer} = '';
    $vm->{truncated} = '';
    return;
}
# --- VM serial TCP sockets --------------------------------------------------
sub vm_candidates {
    my ($vm) = @_;
    return ($vm->{port}) if defined $vm->{port};
    return (4555 .. 4555 + $AUTO_PORT_TRIES - 1);
}
sub try_connect_vm {
    my ($vm) = @_;
    return 1 if $vm->{sock};
    for my $port (vm_candidates($vm)) {
        my $sock = IO::Socket::INET->new(
            PeerAddr => $vm->{host}, PeerPort => $port,
            Proto => 'tcp', Timeout => 2,
        );
        if ($sock) {
            set_nonblocking($sock);
            $vm->{sock} = $sock;
            $main_select->add($sock);
            debug("connected to VM serial at $vm->{host}:$port"
                  . (defined $vm->{port} ? " (explicit port)"
                     : " (auto-probed)"));
            return 1;
        }
    }
    my $now = time();
    if ($now - $vm->{last_fail_log} >= 5) {
        $vm->{last_fail_log} = $now;
        debug("no VM serial listener at $vm->{host}:"
              . join(',', vm_candidates($vm)) . " yet; retrying");
    }
    $vm->{next_try} = $now + 1;
    return 0;
}
sub close_vm {
    my ($vm, $fail_pendings) = @_;
    $fail_pendings //= 1;
    return unless $vm->{sock};
    eval { $main_select->remove($vm->{sock}) };
    eval { close($vm->{sock}) };
    $vm->{sock}   = undef;
    $vm->{outbuf} = '';
    $vm->{next_try}       = time() + 0.5;
    debug("VM serial connection closed; will reconnect");
    fail_vm_pendings($vm) if $fail_pendings;
}
# Read available bytes (non-blocking, bounded), queue a coalesced
# subscription notification, and run pending-request checks.
sub pump_vm_ready {
    my ($vm) = @_;
    return 0 unless $vm->{sock};
    my $total = 0;
    while ($total < 65536) {
        my $buf;
        my $n = sysread($vm->{sock}, $buf, 16384);
        if (!defined $n) {
            last if $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR};
            close_vm($vm);
            return -1;
        }
        if ($n == 0) { close_vm($vm); return -1; }
        buffer_append($vm, $buf);
        if (!length($vm->{notify_buf})) {
            $vm->{notify_at} = time() + $NOTIFY_COALESCE_S;
        }
        $vm->{notify_buf} .= $buf;
        $total += $n;
    }
    on_vm_data($vm) if $total > 0;
    return $total;
}
sub flush_vm_write {
    my ($vm) = @_;
    return 0 unless $vm->{sock};
    while (length($vm->{outbuf})) {
        my $w = syswrite($vm->{sock}, $vm->{outbuf});
        if (defined $w) {
            substr($vm->{outbuf}, 0, $w, '') if $w > 0;
            last if $w == 0;
            next;
        }
        last if $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR};
        close_vm($vm);
        return 0;
    }
    process_write_completions($vm);
    return 1;
}
sub queue_vm_bytes {
    my ($vm, $bytes) = @_;
    my $baseline = length($vm->{outbuf});
    $vm->{outbuf} .= $bytes;
    return $baseline;
}
# --- pending-request state machines ------------------------------------------
sub pendings_for_vm {
    my ($vm) = @_;
    return sort { $a->{seq} <=> $b->{seq} }
           grep { $_->{vm} == $vm } values %pending;
}
sub has_exec_pending {
    my ($vm) = @_;
    return grep { $_->{kind} eq 'exec' } pendings_for_vm($vm);
}
sub complete_pending {
    my ($p, $toolres) = @_;
    my $fd = $p->{fd};
    delete $pending{$fd};
    return unless exists $http_conns{$fd};
    my $obj = { jsonrpc => "2.0", id => $p->{id}, result => $toolres };
    queue_json_response($fd, 200, $obj, 1);
}
sub complete_pending_default {
    my ($p) = @_;
    my $vm   = $p->{vm};
    my $kind = $p->{kind};
    if ($kind eq 'exec') {
        my $out = buffer_drain($vm, 0);
        complete_pending($p, tool_result($out, 0,
            { timed_out => ($p->{timed_out} ? JSON::PP::true : JSON::PP::false) }));
    } elsif ($kind eq 'read') {
        complete_pending($p, tool_result(buffer_drain($vm, $p->{tail}), 0));
    } elsif ($kind eq 'write') {
        complete_pending($p, tool_result($p->{result_text}, $p->{result_is_error}));
    }
    return;
}
sub fail_vm_pendings {
    my ($vm) = @_;
    for my $p (pendings_for_vm($vm)) {
        if ($p->{kind} eq 'write') {
            $p->{result_text}     = "write: VM serial connection lost while sending";
            $p->{result_is_error} = 1;
        } elsif ($p->{kind} eq 'exec') {
            $p->{timed_out} = 1;
        }
        complete_pending_default($p);
    }
}
sub process_write_completions {
    my ($vm) = @_;
    my $len = length($vm->{outbuf});
    for my $p (pendings_for_vm($vm)) {
        next unless exists $pending{$p->{fd}};
        next if $len > $p->{baseline};
        if ($p->{kind} eq 'write') {
            complete_pending_default($p);
        } elsif ($p->{kind} eq 'exec' && ($p->{phase} // '') eq 'sending') {
            $p->{phase} = 'active';
            buffer_discard($vm);   # drop anything that arrived while queued
        }
    }
}
sub on_vm_data {
    my ($vm) = @_;
    for my $p (pendings_for_vm($vm)) {
        next unless exists $pending{$p->{fd}};
        next unless $vm->{sock} || $p->{kind} ne 'write';
        if ($p->{kind} eq 'read') {
            complete_pending_default($p) if length($vm->{buffer});
        } elsif ($p->{kind} eq 'exec') {
            next if ($p->{phase} // '') ne 'active';
            if (length($vm->{buffer})
                && safe_text($vm->{buffer}) =~ $p->{re}) {
                $p->{timed_out} = 0;
                complete_pending_default($p);
            }
        }
    }
}
sub expire_pendings {
    my $now = time();
    for my $p (sort { $a->{seq} <=> $b->{seq} } values %pending) {
        next unless exists $pending{$p->{fd}};
        next if $now < $p->{deadline};
        if ($p->{kind} eq 'write') {
            $p->{result_text}     = "write: timed out sending to VM serial";
            $p->{result_is_error} = 1;
        } elsif ($p->{kind} eq 'exec') {
            $p->{timed_out} = 1;
        }
        complete_pending_default($p);
    }
}
sub register_pending {
    my ($fd, $id, $vm, $kind, %extra) = @_;
    my $p = {
        fd => $fd, id => $id, vm => $vm, kind => $kind,
        seq => ++$pending_seq, phase => 'sending',
        deadline => $extra{deadline} // (time() + 30),
        re => $extra{re}, tail => $extra{tail} // 0,
        baseline => $extra{baseline} // 0,
        timed_out => $extra{timed_out} // 1,
        result_text => $extra{result_text},
        result_is_error => $extra{result_is_error} // 0,
    };
    $pending{$fd} = $p;
    return $p;
}
sub drain_stale {
    my ($vm) = @_;
    pump_vm_ready($vm);    # capture wire bytes, then drain stale
    buffer_discard($vm) unless has_exec_pending($vm);
}
# --- JSON-RPC helpers ---------------------------------------------------------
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
# --- tools (exactly three) -----------------------------------------------------
# Handlers return a tool_result (complete now) or {__pending=>1} (response
# is queued later by complete_pending as data/timers advance the loop).
sub tool_exec {
    my ($args, $fd, $id) = @_;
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
    # Prompt matches at end of output; trailing whitespace/ANSI allowed
    # (BusyBox emits ESC[6n after its prompt). Drop the pattern's own
    # trailing '$'/'\z' anchor first; the wrapper enforces end-of-output.
    my $p = $prompt;
    $p =~ s/\\z\z//s;
    $p =~ s/(?<!\\)\$\z//s;
    my $re = eval { qr/(?:$p)(?:[ \t\r\n]|\x1b\[[0-9;]*[A-Za-z])*\z/s };
    return tool_result("exec: invalid prompt_regex: $@", 1) if $@ || !$re;
    return tool_result("exec: VM serial socket not connected "
                       . "($vm->{host}:" . join(',', vm_candidates($vm)) . ")", 1)
      unless try_connect_vm($vm);
    drain_stale($vm);
    my $baseline = queue_vm_bytes($vm, encode_utf8("$command\n"));
    register_pending($fd, $id, $vm, 'exec',
        re => $re, baseline => $baseline,
        deadline => time() + $timeout_ms / 1000);
    flush_vm_write($vm);
    return { __pending => 1 };
}
sub tool_write {
    my ($args, $fd, $id) = @_;
    my $input = $args->{input};
    $input = $args->{text} if !defined $input && defined $args->{text};
    return tool_result("write: 'input' (string) is required", 1)
      unless defined $input && !ref($input);
    my $append = $args->{append_newline} ? 1 : 0;
    return tool_result("write: VM serial socket not connected "
                       . "($vm->{host}:" . join(',', vm_candidates($vm)) . ")", 1)
      unless try_connect_vm($vm);
    drain_stale($vm);      # every write drains unread data first
    my $bytes = encode_utf8($append ? "$input\n" : $input);
    my $baseline = queue_vm_bytes($vm, $bytes);
    register_pending($fd, $id, $vm, 'write',
        baseline => $baseline, deadline => time() + 10,
        result_text => sprintf("written %d byte(s)", length($bytes)),
        result_is_error => 0);
    flush_vm_write($vm);
    return { __pending => 1 };
}
sub tool_read {
    my ($args, $fd, $id) = @_;
    my $wait_ms = defined $args->{wait_ms} ? $args->{wait_ms} : 1000;
    my $tail    = defined $args->{tail}    ? $args->{tail}    : 0;
    return tool_result("read: 'wait_ms' must be a non-negative integer", 1)
      unless "$wait_ms" =~ /^\d+$/;
    return tool_result("read: 'tail' must be a non-negative integer", 1)
      unless "$tail" =~ /^\d+$/;
    pump_vm_ready($vm);
    if (length($vm->{buffer}) || !exists $pending{$fd} && $wait_ms == 0) {
        return tool_result(buffer_drain($vm, $tail + 0), 0);
    }
    if (!exists $pending{$fd}) {
        register_pending($fd, $id, $vm, 'read',
            tail => $tail + 0,
            deadline => time() + $wait_ms / 1000);
        return { __pending => 1 };
    }
    return { __pending => 1 };
}
my %TOOLS = (
    exec => {
        title => "Execute a command on a VM serial console",
        description =>
          "Send a command to the VM serial shell, wait until prompt_regex "
          . "reappears at the end of the output or timeout_ms expires, and "
          . "return only the post-command output (stale unread output is "
          . "drained first). Default prompt_regex is '[\$#>] \$'. "
          . "Other requests are not blocked while this waits.",
        inputSchema => { type => "object", properties => {
            command      => { type => "string", description => "Command to run" },
            prompt_regex => { type => "string", description => "Perl regex, matched at end of output (default: [\$#>] \$)" },
            timeout_ms   => { type => "integer", description => "Max wait in ms (default: 5000)" },
        }, required => ["command"] },
        handler => \&tool_exec,
    },
    write => {
        title => "Write raw input to a VM serial console",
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
# --- MCP 2026-07-28 request handling -------------------------------------------
sub handle_request {
    my ($req, $fd) = @_;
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
              "QEMU VM serial console over TCP (one VM per serencp "
              . "instance). exec runs a shell command and returns "
              . "post-command output; write sends raw interactive "
              . "input; read consumes new unread output (each read/write "
              . "drains the buffer, so '' means no new bytes arrived). "
              . "Resource vm://serial/output behaves exactly like the "
              . "read tool, and subscriptions/listen notifications for "
              . "it carry the newly arrived output in params.text, so "
              . "subscribers need not poll.",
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
        my $res = $tool->{handler}->($args, $fd, $id);
        return $res if $res->{__pending};
        return { jsonrpc => "2.0", id => $id, result => $res };
    }
    if ($method eq 'resources/list') {
        return result_obj($id, {
            resources => [{
                uri => vm_uri($vm), name => "VM serial console output",
                description => "Unread QEMU serial console output. "
                             . "Reading it consumes and clears the buffer, "
                             . "exactly like the read tool.",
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
          unless $uri eq vm_uri($vm);
        # Same consume-and-flush semantics as the read tool (shared drain).
        pump_vm_ready($vm);
        my $text = buffer_drain($vm, 0);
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
# --- HTTP layer -----------------------------------------------------------------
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
    return 400;
}
sub queue_sse_payload {
    my ($fd, $payload) = @_;
    return unless exists $http_conns{$fd};
    $http_conns{$fd}{outbuf} .= sprintf("%X\r\n%s\r\n", length($payload), $payload);
}
sub notify_vm_updated {
    my ($vm, $chunk_bytes) = @_;
    # Push new bytes in params.text so subscribers need no polling;
    # this does not consume the buffer ('read' still owns that).
    my $chunk_text = safe_text($chunk_bytes // '');
    my $uri = vm_uri($vm);
    for my $fd (keys %http_conns) {
        my $conn = $http_conns{$fd};
        next unless $conn->{sse};
        my $subs = $conn->{resource_subscriptions} or next;
        next unless grep { $_ eq $uri } @$subs;
        my $msg = {
            jsonrpc => "2.0",
            method  => "notifications/resources/updated",
            params  => {
                _meta => { 'io.modelcontextprotocol/subscriptionId' => $conn->{sub_id} },
                uri   => $uri,
                text  => $chunk_text,
            },
        };
        queue_sse_payload($fd, "event: message\ndata: " . encode_json($msg) . "\n\n");
    }
}
sub flush_notifications {
    return unless length($vm->{notify_buf});
    return if time() < $vm->{notify_at};
    my $chunk = $vm->{notify_buf};
    $vm->{notify_buf} = '';
    $vm->{notify_at}  = 0;
    notify_vm_updated($vm, $chunk);
}
sub close_http_conn {
    my ($fd) = @_;
    delete $pending{$fd};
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
    my $response = eval { handle_request($payload, $fd) };
    if ($@) {
        delete $pending{$fd};
        queue_json_response($fd, 400,
            jsonrpc_error(ref($payload) eq 'HASH' ? $payload->{id} : undef,
                          MCP_INTERNAL_ERROR, "Internal error", "$@"), 1);
        return;
    }
    return if $response && $response->{__pending};   # completed by the loop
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
sub loop_timeout {
    my $timeout = 0.05;
    my $now = time();
    my $consider = sub {
        my ($at) = @_;
        return unless defined $at;
        my $left = $at - $now;
        $timeout = $left if $left >= 0 && $left < $timeout;
    };
    $consider->($_->{deadline}) for values %pending;
    $consider->($vm->{notify_at}) if length($vm->{notify_buf});
    $consider->($vm->{next_try})  unless $vm->{sock};
    $timeout = 0.001 if $timeout < 0.001;
    return $timeout;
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
          . " (VM serial: $vm->{host}:"
          . (defined $vm->{port} ? $vm->{port} : 'auto4555+') . ")");
    try_connect_vm($vm);
    while ($running) {
        for my $fh ($main_select->can_read(loop_timeout())) {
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
            if ($vm->{sock} && $fd == fileno($vm->{sock})) {
                pump_vm_ready($vm);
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
        flush_vm_write($vm);
        expire_pendings();
        flush_notifications();
        flush_http_writes();
        try_connect_vm($vm)
          if !$vm->{sock} && time() >= $vm->{next_try};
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
    close_vm($vm, 0);
    debug("shutdown complete");
}
start_http_mcp_server() unless caller;
