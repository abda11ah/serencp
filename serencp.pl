#!/usr/bin/env perl
use strict;
use warnings;
use utf8;
use Encode qw(encode_utf8 decode_utf8 FB_CROAK);
use JSON::PP qw(decode_json encode_json);
use IO::Socket::INET;
use IO::Pty;
use IO::Select;
use POSIX qw(:termios_h WNOHANG TCSANOW ECHO ECHOK ECHOE ICANON);
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
use Errno qw(EAGAIN EWOULDBLOCK EINTR);
use Getopt::Long;
use Time::HiRes qw(sleep time);

our %options;
GetOptions(\%options, 'host=s', 'http-port=i') or exit 1;

our $VERSION = "3.0";
our $PROTOCOL_VERSION = "2026-07-28";
our $DEFAULT_VM_PORT = 4555;
our $RING_BUFFER_SIZE = 1000;
our $MAX_BUFFER_BYTES = 10 * 1024 * 1024;
our $SIGTERM_TIMEOUT = 5;
our $SIGKILL_WAIT = 1;
our $HTTP_HOST = $options{'host'} // '127.0.0.1';
our $HTTP_PORT = $options{'http-port'} // 8080;
our $MCP_PATH = '/mcp';

use constant {
    MCP_PARSE_ERROR      => -32700,
    MCP_INVALID_REQUEST  => -32600,
    MCP_METHOD_NOT_FOUND => -32601,
    MCP_INVALID_PARAMS   => -32602,
    MCP_INTERNAL_ERROR   => -32603,
};

our $running = 1;
our $PARENT_PID = $$;
our $IS_PARENT = 1;

our %bridges;        # vm_name => { pty_in, pty_out, port, pid, buffer, buffer_bytes, ... }
our %http_conns;     # fd => { sock, read_buf, outbuf, close_after_write, ... }
our %pty_fd_to_vm;   # pty fd => vm_name
our $main_select = IO::Select->new();

my %TOOLS = (
    start => {
        description => "Start the bridge for VM serial console communication.",
        inputSchema => {
            type => "object",
            properties => {
                vm_name => { type => "string", description => "Name of the VM" },
                port    => { type => "integer", description => "Port number (default: 4555)" },
            },
            required => ["vm_name"],
        },
        handler => \&tool_start,
    },
    stop => {
        description => "Stop the bridge.",
        inputSchema => {
            type => "object",
            properties => { vm_name => { type => "string", description => "Name of the VM" } },
            required => ["vm_name"],
        },
        handler => \&tool_stop,
    },
    status => {
        description => "Check the status of the bridge.",
        inputSchema => {
            type => "object",
            properties => { vm_name => { type => "string", description => "Name of the VM" } },
            required => ["vm_name"],
        },
        handler => \&tool_status,
    },
    read => {
        description => "Read buffered output from VM serial console.",
        inputSchema => {
            type => "object",
            properties => { vm_name => { type => "string", description => "Name of the VM" } },
            required => ["vm_name"],
        },
        handler => \&tool_read,
    },
    write => {
        description => "Send a command to the VM serial console.",
        inputSchema => {
            type => "object",
            properties => {
                vm_name => { type => "string", description => "Name of the VM" },
                text    => { type => "string", description => "Command to send to the VM" },
            },
            required => ["vm_name", "text"],
        },
        handler => \&tool_write,
    },
);

start_http_mcp_server() unless caller;
END { return unless $IS_PARENT && $$ == $PARENT_PID; cleanup(); }

# ---------- 基础工具函数 ----------
sub debug { print STDERR "[DEBUG $$] $_[0]\n"; }

sub set_nonblocking {
    my $flags = fcntl($_[0], F_GETFL, 0);
    return unless defined $flags;
    fcntl($_[0], F_SETFL, $flags | O_NONBLOCK);
}

sub http_date { strftime("%a, %d %b %Y %H:%M:%S GMT", gmtime(time())) }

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

sub jsonrpc_error {
    my ($id, $code, $message, $data) = @_;
    my $obj = {
        jsonrpc => "2.0",
        id      => $id,
        error   => { code => $code, message => $message },
    };
    $obj->{error}{data} = $data if defined $data;
    return $obj;
}

sub tool_exec_error {
    my ($msg) = @_;
    return {
        content => [{ type => "text", text => $msg }],
        isError => JSON::PP::true,
    };
}

# ---------- HTTP 响应队列 ----------
sub queue_http_response {
    my ($fd, $status, $reason, $headers, $body, $close) = @_;
    return unless exists $http_conns{$fd};
    my %h = (
        'Date'                         => http_date(),
        'Server'                       => "serencp/$VERSION",
        'Access-Control-Allow-Origin'  => '*',
        'Access-Control-Allow-Headers' => 'Content-Type, Accept, MCP-Protocol-Version',
        'Access-Control-Allow-Methods' => 'POST, OPTIONS',
        %{ $headers || {} },
    );
    my $body_bytes = defined $body ? encode_utf8($body) : '';
    $h{'Content-Length'} = length($body_bytes) unless exists $h{'Content-Length'};
    my $resp = "HTTP/1.1 $status $reason\r\n";
    $resp .= "$_: $h{$_}\r\n" for sort keys %h;
    $resp .= "\r\n" . $body_bytes;
    $http_conns{$fd}{outbuf} .= $resp;
    $http_conns{$fd}{close_after_write} = $close ? 1 : 0;
}

sub queue_json_response {
    my ($fd, $status, $obj, $extra, $close) = @_;
    queue_http_response(
        $fd, $status,
        ($status == 200 ? 'OK' : $status == 400 ? 'Bad Request' : 'Error'),
        {
            'Content-Type' => 'application/json; charset=utf-8',
            'Connection'   => 'close',
            %{ $extra || {} },
        },
        encode_json($obj), $close,
    );
}

# ---------- 桥接进程管理（保留原有核心逻辑） ----------
sub bridge_exists {
    my ($vm) = @_;
    return exists $bridges{$vm}
        && $bridges{$vm}{pty_in}
        && $bridges{$vm}{pty_out}
        && (!$bridges{$vm}{pid} || kill(0, $bridges{$vm}{pid}));
}

sub write_all_nonblocking {
    my ($fh, $data, $timeout) = @_;
    $timeout //= 2.0;
    return 1 unless defined $fh && defined $data && length $data;
    my $sel = IO::Select->new($fh);
    my $offset = 0;
    my $start = time();
    while ($offset < length($data)) {
        my $written = syswrite($fh, $data, length($data) - $offset, $offset);
        if (defined $written) {
            return 0 if $written == 0 && (time() - $start) >= $timeout;
            $offset += $written if $written > 0;
            next;
        }
        if ($!{EINTR} || $!{EAGAIN} || $!{EWOULDBLOCK}) {
            return 0 if (time() - $start) >= $timeout;
            $sel->can_write(0.05);
            next;
        }
        return 0;
    }
    return 1;
}

sub terminate_process {
    my ($pid) = @_;
    return unless $pid && kill(0, $pid);
    kill('TERM', $pid);
    my $start = time();
    while (time() - $start < $SIGTERM_TIMEOUT) {
        my $w = waitpid($pid, WNOHANG);
        return 1 if $w == $pid || $w == -1;
        sleep(0.1);
    }
    kill('KILL', $pid) if kill(0, $pid);
    sleep($SIGKILL_WAIT);
    return 1;
}

sub stop_bridge {
    my ($vm) = @_;
    return unless exists $bridges{$vm};
    my $b = $bridges{$vm};
    if ($b->{pty_out}) {
        my $fd = fileno($b->{pty_out});
        delete $pty_fd_to_vm{$fd} if defined $fd;
        eval { $main_select->remove($b->{pty_out}) };
    }
    terminate_process($b->{pid}) if $b->{pid};
    $b->{pty_in}->close()  if $b->{pty_in};
    $b->{pty_out}->close() if $b->{pty_out};
    delete $bridges{$vm};
}

sub start_bridge {
    my ($vm_name, $port) = @_;
    my $pty_in  = IO::Pty->new();
    my $pty_out = IO::Pty->new();
    unless ($pty_in && $pty_out) {
        return tool_exec_error("Failed to create PTYs for VM: $vm_name");
    }
    $pty_in->set_raw();
    $pty_out->set_raw();
    my ($read_pipe, $write_pipe);
    unless (pipe($read_pipe, $write_pipe)) {
        $pty_in->close(); $pty_out->close();
        return tool_exec_error("Failed to create pipe: $!");
    }
    my $pid = fork();
    unless (defined $pid) {
        $pty_in->close(); $pty_out->close();
        close($read_pipe); close($write_pipe);
        return tool_exec_error("Failed to fork bridge process");
    }
    if ($pid == 0) {
        $IS_PARENT = 0;
        local $SIG{PIPE} = 'IGNORE';
        close($read_pipe);
        my $in_slave  = $pty_in->slave();
        my $out_slave = $pty_out->slave();
        $pty_in->close(); $pty_out->close();
        my $termios = POSIX::Termios->new();
        for my $slave ($in_slave, $out_slave) {
            my $fd = fileno($slave);
            next unless defined $fd;
            $termios->getattr($fd);
            $termios->setlflag($termios->getlflag() & ~(ECHO | ECHOK | ECHOE | ICANON));
            $termios->setattr($fd, TCSANOW);
        }
        my $vm_socket;
        my $retries = 0;
        while (!$vm_socket && $retries < 30) {
            $vm_socket = IO::Socket::INET->new(
                PeerAddr => '127.0.0.1', PeerPort => $port,
                Proto => 'tcp', Timeout => 2,
            );
            $retries++ and sleep(1) unless $vm_socket;
        }
        if ($vm_socket) {
            print {$write_pipe} "READY\n";
            close($write_pipe);
            set_nonblocking($vm_socket);
            set_nonblocking($in_slave);
            set_nonblocking($out_slave);
            $in_slave->set_raw();
            $out_slave->set_raw();
            my $sel = IO::Select->new();
            $sel->add($vm_socket);
            $sel->add($in_slave);
            while (1) {
                for my $fh ($sel->can_read(0.05)) {
                    if ($fh == $vm_socket) {
                        my $buf;
                        my $n = sysread($vm_socket, $buf, 4096);
                        goto CHILD_EXIT if !defined $n && !($!{EINTR} || $!{EAGAIN} || $!{EWOULDBLOCK});
                        goto CHILD_EXIT if $n == 0;
                        if ($n > 0) {
                            my $off = 0;
                            while ($off < length($buf)) {
                                my $w = syswrite($out_slave, $buf, length($buf) - $off, $off);
                                if (defined $w) { $off += $w }
                                elsif ($!{EINTR} || $!{EAGAIN} || $!{EWOULDBLOCK}) { select(undef, undef, undef, 0.01) }
                                else { goto CHILD_EXIT }
                            }
                        }
                    } elsif ($fh == $in_slave) {
                        my $buf;
                        my $n = sysread($in_slave, $buf, 4096);
                        next if !defined $n && ($!{EINTR} || $!{EAGAIN} || $!{EWOULDBLOCK});
                        if (!defined $n || $n == 0) { $sel->remove($in_slave); next }
                        goto CHILD_EXIT unless write_all_nonblocking($vm_socket, $buf, 2.0);
                    }
                }
            }
            CHILD_EXIT:
            close $vm_socket; close $in_slave; close $out_slave;
            exit(0);
        } else {
            print {$write_pipe} "FAILED\n";
            close($write_pipe);
            exit(1);
        }
    }
    close($write_pipe);
    my $sel = IO::Select->new($read_pipe);
    my $ready = 0;
    my $start = time();
    while (time() - $start < 10) {
        if ($sel->can_read(0.1)) {
            my $resp = '';
            my $n = sysread($read_pipe, $resp, 16);
            if ($n && $resp eq "READY\n") { $ready = 1; last }
            last;
        }
        my $st = waitpid($pid, WNOHANG);
        last if $st == $pid || $st == -1;
    }
    close($read_pipe);
    unless ($ready) {
        terminate_process($pid) if $pid;
        $pty_in->close(); $pty_out->close();
        return tool_exec_error("Failed to start bridge for VM: $vm_name — timeout");
    }
    set_nonblocking($pty_in);
    set_nonblocking($pty_out);
    $bridges{$vm_name} = {
        pty_in       => $pty_in,
        pty_out      => $pty_out,
        port         => $port,
        pid          => $pid,
        buffer       => [],
        buffer_bytes => 0,
    };
    $pty_fd_to_vm{fileno($pty_out)} = $vm_name;
    $main_select->add($pty_out);
    return {
        success  => JSON::PP::true,
        message  => "Bridge started for VM: $vm_name",
        port     => $port,
        resource => "vm://$vm_name/output",
    };
}

# ---------- 工具处理函数（无会话依赖） ----------
sub tool_start {
    my ($params) = @_;
    $params = {} unless ref($params) eq 'HASH';
    $params = { map { lc($_) => $params->{$_} } keys %$params };
    my $vm   = $params->{vm_name};
    my $port = $params->{port} // $DEFAULT_VM_PORT;
    return tool_exec_error("vm_name parameter is required") unless defined $vm && length $vm;
    return tool_exec_error("port must be numeric") unless $port =~ /^\d+$/ && $port >= 1 && $port <= 65535;
    stop_bridge($vm) if bridge_exists($vm);
    return start_bridge($vm, $port);
}

sub tool_stop {
    my ($params) = @_;
    $params = {} unless ref($params) eq 'HASH';
    $params = { map { lc($_) => $params->{$_} } keys %$params };
    my $vm = $params->{vm_name};
    return tool_exec_error("vm_name parameter is required") unless defined $vm && length $vm;
    return { success => 0, message => "No bridge running for VM: $vm" } unless bridge_exists($vm);
    stop_bridge($vm);
    return { success => 1, message => "Bridge stopped for VM: $vm" };
}

sub tool_status {
    my ($params) = @_;
    $params = {} unless ref($params) eq 'HASH';
    $params = { map { lc($_) => $params->{$_} } keys %$params };
    my $vm = $params->{vm_name};
    return tool_exec_error("vm_name parameter is required") unless defined $vm && length $vm;
    if (bridge_exists($vm)) {
        my $b = $bridges{$vm};
        return {
            running      => JSON::PP::true,
            vm_name      => $vm,
            port         => $b->{port},
            buffer_size  => scalar(@{ $b->{buffer} }),
            buffer_bytes => $b->{buffer_bytes} || 0,
        };
    }
    return {
        running      => JSON::PP::false,
        vm_name      => $vm,
        port         => undef,
        buffer_size  => 0,
        buffer_bytes => 0,
    };
}

sub tool_read {
    my ($params) = @_;
    $params = {} unless ref($params) eq 'HASH';
    $params = { map { lc($_) => $params->{$_} } keys %$params };
    my $vm = $params->{vm_name};
    return tool_exec_error("vm_name parameter is required") unless defined $vm && length $vm;
    return tool_exec_error("Bridge not running for VM: $vm") unless bridge_exists($vm);
    my $b = $bridges{$vm};
    my $raw = join('', map { $$_ } @{ $b->{buffer} });
    @{ $b->{buffer} } = ();
    $b->{buffer_bytes} = 0;
    return { success => JSON::PP::true, output => safe_text($raw) };
}

sub tool_write {
    my ($params) = @_;
    $params = {} unless ref($params) eq 'HASH';
    $params = { map { lc($_) => $params->{$_} } keys %$params };
    my $vm   = $params->{vm_name};
    my $text = $params->{text};
    return tool_exec_error("vm_name and text parameters are required")
        unless defined $vm && length($vm) && defined $text;
    return tool_exec_error("Bridge not running for VM: $vm") unless bridge_exists($vm);
    my $b = $bridges{$vm};
    return { success => JSON::PP::false, message => "PTY not available" } unless $b && $b->{pty_in};
    $text =~ s/\n+$//;
    $text .= "\n";
    my $ok = write_all_nonblocking($b->{pty_in}, encode_utf8($text), 2.0);
    return {
        success => $ok ? JSON::PP::true : JSON::PP::false,
        message => $ok ? "Command sent successfully" : "Failed to send command",
    };
}

# ---------- 请求处理（2026-07-28 无状态） ----------
sub handle_request {
    my ($req) = @_;

    # 验证 JSON-RPC 基本结构
    return jsonrpc_error(undef, MCP_INVALID_REQUEST, "Invalid Request", "Request must be an object")
        if !$req || ref($req) ne 'HASH';

    my $id     = $req->{id};
    my $method = $req->{method};
    my $params = $req->{params} // {};

    return jsonrpc_error(undef, MCP_INVALID_REQUEST, "jsonrpc must be '2.0'")
        if !defined $req->{jsonrpc} || $req->{jsonrpc} ne '2.0';
    return jsonrpc_error($id, MCP_INVALID_REQUEST, "method must be a non-empty string")
        if !defined $method || ref($method) || $method eq '';

    # 2026-07-28: 不再有 initialize 握手。任何请求都独立携带 _meta。
    # 如果客户端发来 initialize，直接返回不支持。
    if ($method eq 'initialize') {
        return jsonrpc_error($id, MCP_METHOD_NOT_FOUND, "Method not found: initialize is not supported in 2026-07-28");
    }

    if ($method eq 'tools/list') {
        my @tools = map {
            {
                name        => $_,
                description => $TOOLS{$_}{description},
                inputSchema => $TOOLS{$_}{inputSchema},
            }
        } sort keys %TOOLS;
        return { jsonrpc => "2.0", id => $id, result => { tools => \@tools } };
    }

    if ($method eq 'tools/call') {
        return jsonrpc_error($id, MCP_INVALID_PARAMS, "Invalid params") if ref($params) ne 'HASH';
        my $name = $params->{name};
        my $args = $params->{arguments} || {};
        return jsonrpc_error($id, MCP_INVALID_PARAMS, "Tool name is required")
            unless defined $name && length $name;
        my $tool = $TOOLS{$name}
            or return jsonrpc_error($id, MCP_METHOD_NOT_FOUND, "Tool not found: $name");
        my $res = $tool->{handler}->($args);
        return { jsonrpc => "2.0", id => $id, result => $res }
            if ref($res) eq 'HASH' && exists $res->{content} && exists $res->{isError};
        return {
            jsonrpc => "2.0", id => $id,
            result => {
                content => [{ type => "text", text => encode_json($res) }],
                isError => JSON::PP::false,
            },
        };
    }

    # 2026-07-28 移除了 resources/subscribe 等会话级订阅。
    # 保留 resources/list 和 resources/read 作为无状态查询。
    if ($method eq 'resources/list') {
        my @res = map {
            {
                uri         => "vm://$_/output",
                name        => "VM Output: $_",
                description => "Buffered serial console output for $_",
                mimeType    => "text/plain",
            }
        } sort keys %bridges;
        return { jsonrpc => "2.0", id => $id, result => { resources => \@res } };
    }

    if ($method eq 'resources/read') {
        return jsonrpc_error($id, MCP_INVALID_PARAMS, "Invalid params") if ref($params) ne 'HASH';
        my $uri = $params->{uri};
        if (defined $uri && $uri =~ m{^vm://([^/]+)/output$}) {
            my $bridge = $bridges{$1};
            if ($bridge) {
                my $raw = join('', map { $$_ } @{ $bridge->{buffer} });
                return {
                    jsonrpc => "2.0", id => $id,
                    result  => {
                        contents => [{
                            uri      => $uri,
                            mimeType => "text/plain",
                            text     => safe_text($raw),
                        }],
                    },
                };
            }
        }
        return jsonrpc_error($id, MCP_INVALID_REQUEST, "Resource not found or bridge not running");
    }

    return jsonrpc_error($id, MCP_METHOD_NOT_FOUND, "Method not found: $method");
}

# ---------- HTTP 请求入口 ----------
sub handle_http_request {
    my ($fd, $req) = @_;
    my ($path) = split /\?/, ($req->{target} // ''), 2;

    if ($path ne $MCP_PATH) {
        queue_json_response($fd, 404,
            jsonrpc_error(undef, MCP_METHOD_NOT_FOUND, "Not Found"), {}, 1);
        return;
    }

    if ($req->{method} eq 'OPTIONS') {
        queue_http_response($fd, 204, 'No Content',
            { 'Content-Length' => 0, 'Connection' => 'close' }, '', 1);
        return;
    }

    if ($req->{method} ne 'POST') {
        queue_json_response($fd, 405,
            jsonrpc_error(undef, MCP_METHOD_NOT_FOUND, "Only POST is supported"), {}, 1);
        return;
    }

    # 2026-07-28 强制要求 MCP-Protocol-Version 头
    my $ver = $req->{headers}{'mcp-protocol-version'};
    unless (defined $ver && $ver eq $PROTOCOL_VERSION) {
        queue_json_response($fd, 400,
            jsonrpc_error(undef, MCP_INVALID_REQUEST,
                "Missing or unsupported MCP-Protocol-Version header. Expected: $PROTOCOL_VERSION"),
            {}, 1);
        return;
    }

    # 解析 JSON 体
    my $payload;
    eval {
        $payload = decode_json(decode_utf8($req->{body}, FB_CROAK));
        1;
    } or do {
        queue_json_response($fd, 400,
            jsonrpc_error(undef, MCP_PARSE_ERROR, "Parse error", $@ || "invalid JSON"),
            {}, 1);
        return;
    };

    # 验证 _meta 中的协议版本是否与头一致（规范要求）
    my $meta = $payload->{params}{_meta} // {};
    my $body_ver = $meta->{'io.modelcontextprotocol/protocolVersion'};
    if (defined $body_ver && $body_ver ne $ver) {
        queue_json_response($fd, 400,
            jsonrpc_error($payload->{id}, MCP_INVALID_REQUEST,
                "HeaderMismatch: MCP-Protocol-Version header does not match _meta"),
            {}, 1);
        return;
    }

    # 无状态：每个请求独立处理，无会话状态
    my $response = eval { handle_request($payload) };
    if ($@) {
        queue_json_response($fd, 200,
            jsonrpc_error(ref($payload) eq 'HASH' ? $payload->{id} : undef,
                MCP_INTERNAL_ERROR, "Internal error", "$@"),
            {}, 1);
        return;
    }
    if ($response) {
        queue_json_response($fd, 200, $response, {}, 1);
    } else {
        # 通知类请求（无 id）返回 202
        queue_http_response($fd, 202, 'Accepted',
            { 'Content-Length' => 0, 'Connection' => 'close' }, '', 1);
    }
}

# ---------- HTTP 连接读取与解析 ----------
sub extract_http_request {
    my ($conn) = @_;
    unless ($conn->{headers_parsed}) {
        my $pos = index($conn->{read_buf}, "\r\n\r\n");
        my $sep = 4;
        if ($pos < 0) { $pos = index($conn->{read_buf}, "\n\n"); $sep = 2 }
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
        $conn->{headers_parsed}    = 1;
        $conn->{method}            = $method;
        $conn->{target}            = $target;
        $conn->{headers}           = \%headers;
        $conn->{content_length}    = int($headers{'content-length'} || 0);
        if (($method eq 'GET' || $method eq 'OPTIONS') && $conn->{content_length} == 0) {
            return { method => $method, target => $target, headers => \%headers, body => '' };
        }
    }
    return unless $conn->{headers_parsed};
    return unless length($conn->{read_buf}) >= ($conn->{content_length} || 0);
    my $body = substr($conn->{read_buf}, 0, $conn->{content_length}, '');
    return {
        method  => $conn->{method},
        target  => $conn->{target},
        headers => $conn->{headers},
        body    => $body,
    };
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
            _close_http_conn($fd);
            next;
        }
        if (($conn->{close_after_write} || 0) && length($conn->{outbuf}) == 0) {
            _close_http_conn($fd);
        }
    }
}

sub _close_http_conn {
    my ($fd) = @_;
    my $conn = delete $http_conns{$fd} or return;
    my $sock = $conn->{sock};
    eval { $main_select->remove($sock) };
    eval { close($sock) if $sock };
}

# ---------- PTY 监控（保留原有逻辑，去掉会话通知） ----------
sub monitor_bridge {
    my ($vm) = @_;
    my $b = $bridges{$vm} or return;
    my $buf;
    my $n = sysread($b->{pty_out}, $buf, 4096);
    if (defined $n && $n > 0) {
        push @{ $b->{buffer} }, \$buf;
        $b->{buffer_bytes} += length($buf);
        while (@{ $b->{buffer} } > $RING_BUFFER_SIZE || $b->{buffer_bytes} > $MAX_BUFFER_BYTES) {
            my $old = shift @{ $b->{buffer} };
            $b->{buffer_bytes} -= length($$old) if defined $old;
        }
    }
}

# ---------- 主服务器循环 ----------
sub start_http_mcp_server {
    local $SIG{INT}  = sub { $running = 0 };
    local $SIG{TERM} = sub { $running = 0 };
    local $SIG{PIPE} = 'IGNORE';
    local $SIG{CHLD} = sub { waitpid(-1, WNOHANG) while waitpid(-1, WNOHANG) > 0 };

    my $server = IO::Socket::INET->new(
        LocalAddr => $HTTP_HOST,
        LocalPort => $HTTP_PORT,
        Proto     => 'tcp',
        Listen    => 100,
        Reuse     => 1,
        Blocking  => 0,
    ) or die "Cannot listen on $HTTP_HOST:$HTTP_PORT: $!";
    set_nonblocking($server);
    $main_select->add($server);
    debug("MCP 2026-07-28 server listening on http://$HTTP_HOST:$HTTP_PORT$MCP_PATH");

    while ($running) {
        for my $fh ($main_select->can_read(0.05)) {
            my $fd = fileno($fh) // next;

            if ($fd == fileno($server)) {
                while (my $client = $server->accept()) {
                    set_nonblocking($client);
                    my $cfd = fileno($client);
                    $http_conns{$cfd} = {
                        sock           => $client,
                        read_buf       => '',
                        outbuf         => '',
                        headers_parsed => 0,
                        close_after_write => 0,
                    };
                    $main_select->add($client);
                }
                next;
            }

            if (exists $pty_fd_to_vm{$fd}) {
                monitor_bridge($pty_fd_to_vm{$fd});
                next;
            }

            if (exists $http_conns{$fd}) {
                my $conn = $http_conns{$fd};
                my $buf = '';
                my $n = sysread($conn->{sock}, $buf, 8192);
                if (!defined $n) {
                    next if $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR};
                    _close_http_conn($fd);
                    next;
                }
                if ($n == 0) { _close_http_conn($fd); next }
                $conn->{read_buf} .= $buf;
                if (my $req = extract_http_request($conn)) {
                    handle_http_request($fd, $req);
                }
                next;
            }
        }
        flush_http_writes();
        sleep(0.001);
    }
}

sub cleanup {
    $running = 0;
    stop_bridge($_) for keys %bridges;
    _close_http_conn($_) for keys %http_conns;
    debug("Cleanup completed");
}
