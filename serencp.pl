#!/usr/bin/env perl
# serencp.pl - MCP 2026-07-28 multi-VM serial console server over TCP.
# No PTY/Telnet; one HTTP event loop multiplexes all VM sockets.
use strict;
use warnings;
use utf8;
use Encode qw(encode_utf8 decode_utf8);
use JSON::PP qw(decode_json encode_json);
use MIME::Base64 qw(decode_base64);
use IO::Socket::INET;
use IO::Select;
use POSIX qw(strftime);
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
use Errno qw(EAGAIN EWOULDBLOCK EINTR);
use Getopt::Long;
use Time::HiRes qw(sleep time);
our $VERSION           = "0.4.1";
our $PROTOCOL_VERSION  = "2026-07-28";
our $PROMPT_END_RE     = qr/(?:[\$#>] )(?:[ \t\r\n]|\x1b\[[0-9;]*[A-Za-z])*\z/s;
our $MAX_BUFFER_LINES  = 5000;
our $MAX_BUFFER_BYTES  = 256 * 1024;
our $AUTO_PORT_END     = 60000;
our $MAX_HTTP_BODY     = 1024 * 1024;
our $NOTIFY_COALESCE_S = 0.02;
our %options;
Getopt::Long::Configure('no_auto_abbrev');
GetOptions(\%options,
    'vm-port=i',     # default serial port for start when port is omitted
    'vm-host=s',     # configured VM serial host, default loopback
    'host=s',        # HTTP bind host, default loopback
    'listen=i',      # MCP HTTP listen port, default 8080
    'help',
) or exit 1;
if ($options{help}) {
    print "Usage: $0 [--host=127.0.0.1] [--listen=8080] [--vm-host=127.0.0.1] [--vm-port=4555]\n";
    print "start(vm_name, port?) creates sessions; omitted port probes available ports from 4555 upward unless --vm-port is set.\n";
    exit 0;
}
our $VM_PORT_EXPLICIT = exists $options{'vm-port'} ? $options{'vm-port'} : undef;
our $VM_HOST          = $options{'vm-host'} // '127.0.0.1';
our $HTTP_HOST        = $options{host}      // '127.0.0.1';
our $HTTP_PORT        = $options{listen}    // 8080;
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
# Session state is independent per VM; all sockets share the event loop.
our %sessions;         # vm_name => { name, host, port, sock, buffers, timers... }
our %pending;          # http fd => pending tool request state machine
our $pending_seq = 0;
our %http_conns;       # fd => {sock, read_buf, outbuf, ...}
our $main_select = IO::Select->new();
our $running     = 1;
sub vm_uri { return "vm://$_[0]{name}/output"; }
sub valid_vm_name {
    my ($name) = @_;
    return defined($name) && !ref($name) && $name ne '_all_'
      && $name =~ /^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/;
}
sub session_for_args {
    my ($args, $tool) = @_;
    my $name = $args->{vm_name};
    return (undef, "$tool: 'vm_name' (string) is required")
      unless valid_vm_name($name);
    return (undef, "Bridge not started for VM $name, use start tool to start it")
      unless exists $sessions{$name};
    return ($sessions{$name}, undef);
}
sub create_session {
    my ($name, $host, $port) = @_;
    my $vm = {
        name => $name, host => $host, port => $port, sock => undef,
        buffer => '', truncated => '', outbuf => '',
        next_try => 0, last_fail_log => 0, notify_buf => '', notify_at => 0,
    };
    $sessions{$name} = $vm;
    return $vm;
}
sub debug {
    my $ts = strftime("%Y-%m-%d %H:%M:%S", localtime(int(time())));
    print STDERR "[$ts serencp $$] $_[0]\n";
}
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
    return decode_utf8($raw);    # FB_DEFAULT: malformed bytes -> U+FFFD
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
    return (4555 .. $AUTO_PORT_END);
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
            $vm->{connected_port} = $port;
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
              . (defined $vm->{port} ? $vm->{port} : "4555..$AUTO_PORT_END")
              . " yet; retrying");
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
    $vm->{connected_port} = undef;
    $vm->{outbuf} = '';
    $vm->{next_try}       = time() + 0.5;
    debug("VM serial connection closed; will reconnect");
    fail_vm_pendings($vm) if $fail_pendings;
}
# --- non-destructive status snapshot (read-only: no connect, no drain) -------
# Reads only in-memory state (%sessions, %pending, %http_conns); never calls
# try_connect_vm() (blocking, 2s timeout per probed port) nor buffer_drain()
# (destructive).
sub vm_status_obj {
    my ($vm) = @_;
    my %by_kind = (exec => 0, read => 0, write => 0);
    my $count   = 0;
    my $deadline;
    for my $p (pendings_for_vm($vm)) {
        next unless exists $pending{$p->{fd}};
        $count++;
        $by_kind{ $p->{kind} }++;
        $deadline = $p->{deadline} if !defined $deadline
                                   || $p->{deadline} < $deadline;
    }
    my $subs = grep {
        $_->{sse} && grep { $_ eq vm_uri($vm) } @{ $_->{resource_subscriptions} // [] }
    } values %http_conns;
    my $buf = $vm->{buffer} // '';
    my $lines = () = $buf =~ /\n/g;
    $lines++ if length $buf && substr($buf, -1) ne "\n";
    return {
        name            => $vm->{name},
        host            => $vm->{host},
        configured_port => $vm->{port},
        connected_port  => $vm->{connected_port},
        connected       => $vm->{sock} ? JSON::PP::true : JSON::PP::false,
        buffer          => { bytes => length($buf), lines => $lines,
                             truncated => length($vm->{truncated} // '')
                                          ? $vm->{truncated} : undef },
        outbuf_pending_bytes => length($vm->{outbuf} // ''),
        pending         => { count => $count, by_kind => \%by_kind,
                             next_deadline_ms =>
                               defined $deadline
                                 ? int(($deadline - time()) * 1000) : undef },
        subscriptions   => $subs,
    };
}
sub all_status_obj {
    return {
        server => {
            version     => $VERSION,
            protocol    => $PROTOCOL_VERSION,
            listen      => "$HTTP_HOST:$HTTP_PORT",
            vm_host     => $VM_HOST,
            buffer_caps => { max_lines => $MAX_BUFFER_LINES,
                             max_bytes => $MAX_BUFFER_BYTES },
        },
        sessions      => scalar(keys %sessions),
        connected     => scalar(grep { $_->{sock} } values %sessions),
        pending_total => scalar(values %pending),
        vms           => [ map { vm_status_obj($_) }
                           sort { $a->{name} cmp $b->{name} } values %sessions ],
    };
}
sub encode_status_json {
    my ($obj) = @_;
    my $j = JSON::PP->new->canonical(1)->allow_nonref;
    return $j->encode($obj);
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
    if ($total > 0) {
        for my $p (pendings_for_vm($vm)) {
            next unless exists $pending{$p->{fd}};
            next unless $vm->{sock} || $p->{kind} ne 'write';
            if ($p->{kind} eq 'read') {
                next unless length($vm->{buffer});
                $p->{last_data_at} = time();
                if (defined $p->{until} && length $p->{until}) {
                    complete_pending_default($p)
                      if index(safe_text($vm->{buffer}), $p->{until}) >= 0;
                } elsif (($p->{idle_gap_ms} // 0) == 0) {
                    complete_pending_default($p);
                }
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
# Strip the echo of the exact bytes sent over the wire, plus the trailing
# shell prompt line. Robustness rule: if the buffer does not start with the
# echoed payload (wrapped terminal, ONLCR insertion...), leave it untouched.
# Stripping half an echo can silently corrupt real output; including the
# echo is benign.
sub strip_exec_noise {
    my ($text, $command) = @_;
    # Drop the trailing shell prompt line (with whitespace/ANSI tail).
    $text =~ s/(?:^|\r?\n)[^\r\n]*[\$#>] (?:[ \t\r\n]|\x1b\[[0-9;]*[A-Za-z])*\z//s;
    # Drop the echoed payload (command + "\n") at the start, allowing a CR
    # inserted immediately before each LF (ONLCR/echo output processing).
    if (defined $command && length $text && !ref($command)) {
        my $p     = 0;
        my $len   = length $text;
        my $clen  = length $command;
        my $ok    = 1;
        my $ci    = 0;
        while ($ci < $clen) {
            my $c = substr($command, $ci, 1);
            if ($c eq "\n" && $p < $len && substr($text, $p, 1) eq "\r") {
                $p++;    # ONLCR: echo inserts \r before \n
            }
            last if $p >= $len;
            my $t = substr($text, $p, 1);
            if ($t eq $c) {
                $p++;
                $ci++;
            } else {
                $ok = 0;
                last;
            }
        }
        # Payload consumed entirely: expect the echo's terminating newline.
        if ($ok) {
            $p++ if $p < $len && substr($text, $p, 1) eq "\r";
            if ($p < $len && substr($text, $p, 1) eq "\n") {
                $text = substr($text, $p + 1);
            } else {
                # No trailing newline: echo incomplete/wrapped -> leave alone.
                return $text;
            }
        }
    }
    return $text;
}
sub complete_pending_default {
    my ($p) = @_;
    my $vm   = $p->{vm};
    my $kind = $p->{kind};
    if ($kind eq 'exec') {
        my $out = buffer_drain($vm, 0);
        $out = strip_exec_noise($out, $p->{command});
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
sub expire_pendings {
    my $now = time();
    for my $p (sort { $a->{seq} <=> $b->{seq} } values %pending) {
        next unless exists $pending{$p->{fd}};
        if ($now < $p->{deadline}) {
            if ($p->{kind} eq 'read' && ($p->{idle_gap_ms} // 0) > 0) {
                my $vm = $p->{vm};
                my $last = $p->{last_data_at} // $now;
                complete_pending_default($p)
                  if length($vm->{buffer})
                     && ($now - $last) >= $p->{idle_gap_ms} / 1000;
            }
            next;
        }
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
        command => $extra{command},
        until => $extra{until},
        idle_gap_ms => $extra{idle_gap_ms} // 0,
        last_data_at => $extra{last_data_at} // time(),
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
# --- tools ---------------------------------------------------------------------
# Handlers return a tool_result (complete now) or {__pending=>1} (response
# is queued later by complete_pending as data/timers advance the loop).
sub tool_start {
    my ($args) = @_;
    my $name = $args->{vm_name};
    return tool_result("start: 'vm_name' must be 1-64 safe ASCII characters", 1)
      unless valid_vm_name($name);
    return tool_result("start: session '$name' already exists", 1)
      if exists $sessions{$name};
    my $port = defined $args->{port} ? $args->{port} : $VM_PORT_EXPLICIT;
    return tool_result("start: 'port' must be an integer from 1 to 65535", 1)
      if defined($port) && "$port" !~ /^\d+$/;
    return tool_result("start: 'port' must be between 1 and 65535", 1)
      if defined($port) && ($port < 1 || $port > 65535);
    my $vm = create_session($name, $VM_HOST, $port);
    try_connect_vm($vm);
    my $target = $vm->{sock} ? $vm->{connected_port}
                : defined $vm->{port} ? $vm->{port} : "auto-probe 4555..$AUTO_PORT_END";
    return tool_result("session '$name' started; serial target $vm->{host}:$target", 0,
        { vm_name => $name,
          connected => $vm->{sock} ? JSON::PP::true : JSON::PP::false,
          port => $vm->{sock} ? $vm->{connected_port} : $vm->{port} });
}
sub tool_stop {
    my ($args) = @_;
    my $name = $args->{vm_name};
    return tool_result("stop: 'vm_name' must be 1-64 safe ASCII characters", 1)
      unless valid_vm_name($name);
    my $vm = delete $sessions{$name};
    return tool_result("stop: unknown VM session '$name'", 1) unless $vm;
    # Complete outstanding operations before destroying their session state.
    for my $p (pendings_for_vm($vm)) {
        if ($p->{kind} eq 'write') {
            $p->{result_text} = "write: session '$name' stopped";
            $p->{result_is_error} = 1;
        } elsif ($p->{kind} eq 'exec') {
            $p->{timed_out} = 1;
        }
        complete_pending_default($p);
    }
    close_vm($vm, 0);
    $vm->{buffer} = $vm->{truncated} = $vm->{notify_buf} = '';
    return tool_result("session '$name' stopped and removed", 0,
                       { vm_name => $name, stopped => JSON::PP::true });
}
sub tool_exec {
    my ($args, $fd, $id) = @_;
    my ($vm, $err) = session_for_args($args, 'exec');
    return tool_result($err, 1) if $err;
    my $command = $args->{command};
    return tool_result("exec: 'command' (string) is required", 1)
      unless defined $command && !ref($command);
    my $timeout_ms = defined $args->{timeout_ms} ? $args->{timeout_ms} : 5000;
    return tool_result("exec: 'timeout_ms' must be a non-negative integer", 1)
      unless "$timeout_ms" =~ /^\d+$/;
    return tool_result("exec: VM serial socket not connected "
                       . "($vm->{host}:" . join(',', vm_candidates($vm)) . ")", 1)
      unless try_connect_vm($vm);
    drain_stale($vm);
    my $baseline = queue_vm_bytes($vm, encode_utf8("$command\n"));
    register_pending($fd, $id, $vm, 'exec', re => $PROMPT_END_RE,
        baseline => $baseline, command => $command,
        deadline => time() + $timeout_ms / 1000);
    flush_vm_write($vm);
    return { __pending => 1 };
}
sub tool_write {
    my ($args, $fd, $id) = @_;
    my ($vm, $err) = session_for_args($args, 'write');
    return tool_result($err, 1) if $err;
    my $input = $args->{input};
    $input = $args->{text} if !defined $input && defined $args->{text};
    return tool_result("write: 'input' (string) is required", 1)
      unless defined $input && !ref($input);
    my $append = $args->{append_newline} ? 1 : 0;
    return tool_result("write: VM serial socket not connected "
                       . "($vm->{host}:" . join(',', vm_candidates($vm)) . ")", 1)
      unless try_connect_vm($vm);
    drain_stale($vm);
    my $bytes = encode_utf8($append ? "$input\n" : $input);
    my $baseline = queue_vm_bytes($vm, $bytes);
    register_pending($fd, $id, $vm, 'write', baseline => $baseline,
        deadline => time() + 10,
        result_text => sprintf("written %d byte(s)", length($bytes)),
        result_is_error => 0);
    flush_vm_write($vm);
    return { __pending => 1 };
}
sub tool_read {
    my ($args, $fd, $id) = @_;
    my ($vm, $err) = session_for_args($args, 'read');
    return tool_result($err, 1) if $err;
    my $wait_ms = defined $args->{wait_ms} ? $args->{wait_ms} : 1000;
    my $tail    = defined $args->{tail}    ? $args->{tail}    : 0;
    my $until   = defined $args->{until}   ? $args->{until}   : undef;
    my $idle_gap_ms = defined $args->{idle_gap_ms} ? $args->{idle_gap_ms} : 0;
    return tool_result("read: 'wait_ms' must be a non-negative integer", 1)
      unless "$wait_ms" =~ /^\d+$/;
    return tool_result("read: 'tail' must be a non-negative integer", 1)
      unless "$tail" =~ /^\d+$/;
    return tool_result("read: 'until' must be a string", 1)
      if defined $until && ref($until);
    $until = undef if defined $until && $until eq '';
    return tool_result("read: 'idle_gap_ms' must be a non-negative integer", 1)
      unless "$idle_gap_ms" =~ /^\d+$/;
    pump_vm_ready($vm);
    if ($wait_ms == 0) {
        return tool_result(buffer_drain($vm, $tail + 0), 0);
    }
    if (!defined $until && $idle_gap_ms == 0 && length $vm->{buffer}) {
        return tool_result(buffer_drain($vm, $tail + 0), 0);
    }
    if (defined $until && length $vm->{buffer}
        && index(safe_text($vm->{buffer}), $until) >= 0) {
        return tool_result(buffer_drain($vm, $tail + 0), 0);
    }
    register_pending($fd, $id, $vm, 'read', tail => $tail + 0,
        until => $until, idle_gap_ms => $idle_gap_ms + 0,
        deadline => time() + $wait_ms / 1000);
    return { __pending => 1 };
}
sub vm_name_property {
    return { vm_name => { type => "string", description => "Name of a session created by start (required: <vm_name>)" } };
}
my %TOOLS = (
    start => {
        title => "Start a VM serial session",
        description => "Usage: start <vm_name> [port]\n\nCreate an isolated session and connect to the configured VM host and selected serial port. Reconnection is automatic.",
        inputSchema => { type => "object", properties => {
            vm_name => { type => "string", description => "Unique session name (required: <vm_name>)" },
            port => { type => "integer", description => "VM serial port (optional: [port]); omitted uses --vm-port or probes available ports from 4555 upward" },
        }, required => ["vm_name"] }, handler => \&tool_start,
    },
    stop => {
        title => "Stop and remove a VM serial session",
        description => "Usage: stop <vm_name>\n\nClose the session, complete its pending operations, and erase its buffers.",
        inputSchema => { type => "object", properties => vm_name_property(), required => ["vm_name"] },
        handler => \&tool_stop,
    },
    exec => {
        title => "Execute a command on a VM serial console",
        description => "Usage: exec <vm_name> <command> [timeout_ms]\n\nExecute command on vm_name and return output through the next shell prompt or timeout.",
        inputSchema => { type => "object", properties => {
            %{ vm_name_property() },
            command => { type => "string", description => "Command to run (required: <command>)" },
            timeout_ms => { type => "integer", description => "Max wait in ms (optional: [timeout_ms], default 5000)" },
        }, required => ["vm_name", "command"] }, handler => \&tool_exec,
    },
    write => {
        title => "Write raw input to a VM serial console",
        description => "Usage: write <vm_name> <input|text> [--append_newline=true|false]\n\nSend raw characters to vm_name without waiting for a prompt; unread output is drained first. 'text' is an accepted alias for <input>.",
        inputSchema => { type => "object", properties => {
            %{ vm_name_property() },
            input => { type => "string", description => "Raw input to send (required: <input>; 'text' accepted as alias)" },
            append_newline => { type => "boolean", description => "Append newline after input (optional flag: [--append_newline=true|false], default false)" },
        }, required => ["vm_name", "input"] }, handler => \&tool_write,
    },
    read => {
        title => "Read new VM serial console output",
        description => "Usage: read <vm_name> [wait_ms] [tail] [until] [idle_gap_ms]\n\nWait for output from vm_name (first byte by default, or until a literal substring / idle quiet gap); returned bytes are consumed from that session's buffer.",
        inputSchema => { type => "object", properties => {
            %{ vm_name_property() },
            wait_ms => { type => "integer", description => "Max wait in ms (optional: [wait_ms], default 1000); hard ceiling even with until/idle_gap_ms" },
            tail => { type => "integer", description => "Return only last N lines (optional: [tail], default 0 = all)" },
            until => { type => "string", description => "Complete as soon as this literal substring appears in buffered output (optional: [until])" },
            idle_gap_ms => { type => "integer", description => "Complete once buffered output is non-empty and no new bytes arrive for this many ms (optional: [idle_gap_ms], default 0)" },
        }, required => ["vm_name"] }, handler => \&tool_read,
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
              "One serencp server multiplexes independent VM serial sessions. "
              . "Call start <vm_name> [port] before exec <vm_name> <command> [timeout_ms], "
              . "read <vm_name> [wait_ms] [tail] [until] [idle_gap_ms], or "
              . "write <vm_name> <input> [--append_newline=true|false]; "
              . "call stop <vm_name> to remove a session. Resources come in two families: "
              . "vm://<vm_name>/output (unconsumed serial console output; reading "
              . "CONSUMES it) and vm://<vm_name>/status plus vm://_all_/status "
              . "(non-destructive status snapshots as application/json: connection "
              . "state, buffer size, pending operations; reading consumes nothing "
              . "and status resources are not subscribable). Subscription "
              . "notifications contain the resource URI only.",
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
        my @resources = map {
            { uri => vm_uri($sessions{$_}), name => "VM $_ serial console output",
              description => "Unread QEMU serial console output for session $_. Reading consumes it.",
              mimeType => "text/plain" },
            { uri => "vm://$_/status", name => "VM $_ status",
              description => "Non-destructive status snapshot for session $_ (connection, buffer size, pending ops). Reading does not consume anything.",
              mimeType => "application/json" }
        } sort keys %sessions;
        push @resources, {
            uri        => "vm://_all_/status",
            name       => "All VMs status",
            description => "Non-destructive status snapshot of the server and every session. Reading does not consume anything.",
            mimeType   => "application/json",
        };
        return result_obj($id, { resources => \@resources,
                                  ttlMs => 0, cacheScope => "private" });
    }
    if ($method eq 'resources/read') {
        return jsonrpc_error($id, MCP_INVALID_PARAMS, "Invalid params: params must be an object")
          if ref($params) ne 'HASH';
        my $uri = $params->{uri};
        return jsonrpc_error($id, MCP_INVALID_PARAMS, "Invalid params: uri required")
          unless defined $uri && length($uri);
        # Non-destructive status resources: read-only snapshot, no pump, no drain.
        if ($uri eq 'vm://_all_/status') {
            return result_obj($id, {
                contents => [{ uri => $uri, mimeType => "application/json",
                               text => encode_status_json(all_status_obj()) }],
                ttlMs => 0, cacheScope => "private",
            });
        }
        if ($uri =~ m{^vm://([A-Za-z0-9][A-Za-z0-9_.-]{0,63})/status$}) {
            return jsonrpc_error($id, MCP_METHOD_NOT_FOUND, "Resource not found: $uri")
              unless exists $sessions{$1};
            return result_obj($id, {
                contents => [{ uri => $uri, mimeType => "application/json",
                               text => encode_status_json(vm_status_obj($sessions{$1})) }],
                ttlMs => 0, cacheScope => "private",
            });
        }
        return jsonrpc_error($id, MCP_METHOD_NOT_FOUND, "Resource not found: $uri")
          unless $uri =~ m{^vm://([A-Za-z0-9][A-Za-z0-9_.-]{0,63})/output$}
              && exists $sessions{$1};
        my $vm = $sessions{$1};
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
            "subscriptions/listen requires a streaming SSE transport (Accept: text/event-stream)");
    }
    return jsonrpc_error($id, MCP_METHOD_NOT_FOUND, "Method not found: $method");
}
sub decode_header_value {
    my ($v) = @_;
    return $v unless defined $v;
    if ($v =~ /^=\?base64\?(.*)\?=$/s) {
        return safe_text(decode_base64($1));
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
    # Version identifiers are zero-padded YYYY-MM-DD strings, so lexical
    # ordering is chronological. Support this protocol revision and newer ones.
    if ($ver !~ /^\d{4}-\d{2}-\d{2}$/ || $ver lt $PROTOCOL_VERSION) {
        return (400, jsonrpc_error($id, MCP_UNSUPPORTED_VERSION,
            "Unsupported protocol version; minimum supported version is $PROTOCOL_VERSION",
            { minimumSupported => $PROTOCOL_VERSION, requested => "$ver" }));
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
    my ($vm) = @_;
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
            },
        };
        queue_sse_payload($fd, "event: message\ndata: " . encode_json($msg) . "\n\n");
    }
}
sub flush_notifications {
    for my $vm (values %sessions) {
        next unless length($vm->{notify_buf});
        next if time() < $vm->{notify_at};
        $vm->{notify_buf} = '';
        $vm->{notify_at}  = 0;
        notify_vm_updated($vm);
    }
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
    # Status resources change constantly (buffer size, pending ops) and are
    # never pushed: explicitly reject status URIs with a plain 400 response.
    if (grep { m{/status$} || $_ eq 'vm://_all_/status' } @$subs) {
        queue_json_response($fd, 400, jsonrpc_error(
            $payload->{id}, MCP_INVALID_REQUEST,
            "Invalid Request: status resources are not subscribable "
            . "(use resources/read vm://<vm_name>/status or vm://_all_/status)"), 1);
        return;
    }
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
    debug("MCP $PROTOCOL_VERSION server on http://$HTTP_HOST:$HTTP_PORT$MCP_PATH");
    while ($running) {
        my $timeout = 0.05;
        my $now = time();
        my $consider = sub {
            my ($at) = @_;
            return unless defined $at;
            my $left = $at - $now;
            $timeout = $left if $left >= 0 && $left < $timeout;
        };
        for my $p (values %pending) {
            $consider->($p->{deadline});
            if (($p->{kind} // '') eq 'read'
                && ($p->{idle_gap_ms} // 0) > 0
                && length($p->{vm}{buffer})) {
                $consider->(($p->{last_data_at} // $now) + $p->{idle_gap_ms} / 1000);
            }
        }
        for my $vm (values %sessions) {
            $consider->($vm->{notify_at}) if length($vm->{notify_buf});
            $consider->($vm->{next_try}) unless $vm->{sock};
        }
        $timeout = 0.01 if $timeout < 0.01;
        for my $fh ($main_select->can_read($timeout)) {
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
            my $handled_vm = 0;
            for my $vm (values %sessions) {
                next unless $vm->{sock} && $fd == fileno($vm->{sock});
                pump_vm_ready($vm);
                $handled_vm = 1;
                last;
            }
            next if $handled_vm;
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
        for my $vm (values %sessions) {
            flush_vm_write($vm) if ($vm->{outbuf} // '');
        }
        expire_pendings();
        flush_notifications();
        flush_http_writes();
        for my $vm (values %sessions) {
            try_connect_vm($vm) if !$vm->{sock} && time() >= $vm->{next_try};
        }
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
    close_vm($_, 0) for values %sessions;
    debug("shutdown complete");
}
start_http_mcp_server() unless caller;
