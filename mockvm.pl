#!/usr/bin/env perl
# mockvm.pl - tiny fake VM serial console for testing serencp.pl over TCP.
# Fake GRUB menu + timeout, multilingual kernel lines, login prompt.
# Speaks proper UTF-8 on the wire (encode_utf8 on every emit).
use strict;
use warnings;
use utf8;
use Encode qw(encode_utf8 decode_utf8 FB_CROAK);
use Errno qw(EAGAIN EWOULDBLOCK EINTR);
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
use Getopt::Long;
use IO::Select;
use IO::Socket::INET;
use Time::HiRes qw(time);

my %opt = (port => 4555, host => '127.0.0.1', 'grub-timeout' => 5, 'hello-interval' => 2);
GetOptions(\%opt, 'port=i', 'host=s', 'grub-timeout=i', 'hello-interval=f', 'help')
  or exit 2;
if ($opt{help}) {
	print "Usage: $0 [--host 127.0.0.1] [--port 4555] [--grub-timeout 5] [--hello-interval 2]\n";
	exit 0;
}
$opt{'grub-timeout'}   = 0 if $opt{'grub-timeout'} < 0;
$opt{'hello-interval'} = 2 if $opt{'hello-interval'} <= 0;
$SIG{PIPE} = 'IGNORE';
$SIG{INT}  = sub { exit 0 };
$SIG{TERM} = sub { exit 0 };

# [timestamp] fake kernel lines: each tests a different script / combining marks.
my @kernel_lines = (
	"[    0.000000] Linux version 6.9.0-mockvm (mock\@serencp) (gcc 13.2) #1 SMP",
	"[    0.000000] Command line: root=/dev/ttyS0 console=ttyS0,115200 LANG=C.UTF-8",
	"[    0.014203] BIOS-e820: [mem 0x0000000000000000-0x000000000009fbff] usable",
	"[    0.104857] Memory: 2048M available ✓",
	"[    0.212345] UTF-8 symbols: é è ê à ç ñ ü ß ← ↑ → ↓ ✓ ⚠ 🚀 🌍",
	"[    0.301001] français: démarrage du noyau — bonjour le monde",
	"[    0.312002] العربية: بدء تشغيل النواة — مرحبا بالعالم",
	"[    0.323003] עברית: מפעיל את הליבה — שלום עולם",
	"[    0.334004] 日本語: カーネルを起動しています — こんにちは世界",
	"[    0.345005] 한국어: 커널을 부팅 중입니다 — 안녕하세요 세계",
	"[    0.356006] 中文: 正在启动内核 — 世界你好",
	"[    0.367007] हिन्दी: कर्नेल शुरू हो रहा है — नमस्ते दुनिया",
	"[    0.378008] русский: запуск ядра — привет мир",
	"[    0.389009] Kiswahili: inaanzisha kernel — habari dunia",
	"[    0.390010] Yorùbá: bẹ̀rẹ̀ kernel — káàbọ̀ sí ayé",
	"[    0.391011] Hausa: ana fara kernel — Ɓarka da duniya",
	"[    0.392012] አማርኛ: ኮርነሉን በማስጀመር ላይ — ሰላም አለም",
	"[    0.393013] Afrikaans: begin om die kern te laai — groete wêreld",
	"[    0.394014] isiZulu: iqala i-kernel — sawubona mhlaba",
	"[    0.512000] VFS: Mounted root filesystem (ext4) readonly",
	"[    0.612000] Reached target multi-user.target — démarrage terminé ✓",
);

# Rotating greetings for the periodic "hello world #N" resource updates.
my @greetings = (
	"bonjour le monde",
	"مرحبا بالعالم",
	"こんにちは世界",
	"नमस्ते दुनिया",
	"habari dunia",
	"barka da duniya",
	"ሰላም አለም",
	"groete wêreld",
	"שלום עולם",
);

my ($sock, $sel);
my $inbuf   = '';
my @pending;          # decoded input lines queued while we were "booting"
my $eof     = 0;
my $hello_n = 0;

sub emit {
	my ($text) = @_;
	my $bytes = encode_utf8($text);
	my $off   = 0;
	while ($off < length $bytes) {
		my $n = syswrite($sock, $bytes, length($bytes) - $off, $off);
		if (defined $n) { $off += $n; next }
		return 0 unless $!{EINTR} || $!{EAGAIN} || $!{EWOULDBLOCK};
		$sel->can_write(0.1);
	}
	return 1;
}
sub out_line { emit($_[0] . "\r\n") or die "client disconnected\n" }
sub prompt   { emit("mock login: # ") or die "client disconnected\n" }

sub drain_input {
	while (!$eof) {
		my $buf;
		my $n = sysread($sock, $buf, 4096);
		if (!defined $n) {
			last if $!{EAGAIN} || $!{EWOULDBLOCK} || $!{EINTR};
			$eof = 1; last;
		}
		if ($n == 0) { $eof = 1; last }
		$inbuf .= $buf;
		while ((my $i = index($inbuf, "\n")) >= 0) {
			my $raw = substr($inbuf, 0, $i, '');
			substr($inbuf, 0, 1, '');
			$raw =~ s/\r\z//;
			my $text;
			eval { $text = decode_utf8($raw, FB_CROAK); 1 } or do {
				$text = $raw;
				$text =~ s/(.)/sprintf("\\x{%02X}", ord($1))/ges;
			};
			push @pending, $text;
		}
	}
}

# Sleep $sec while draining input, so early keystrokes are not lost.
sub wait_for {
	my ($sec) = @_;
	my $end = time() + $sec;
	while (!$eof) {
		drain_input();
		last if $eof;
		my $left = $end - time();
		last if $left <= 0;
		$sel->can_read($left);
	}
	die "client disconnected\n" if $eof;
}

sub boot_sequence {
	out_line("");
	out_line("GNU GRUB  version 2.12 (mockvm)");
	my $w = 58;
	out_line("┌" . ("─" x $w) . "┐");
	for my $entry (
		"* MockOS Linux — multilingual UTF-8 test",
		"  Advanced options for MockOS Linux",
		"  Memory test (memtest86+)",
	  ) {
		out_line("│" . sprintf(" %-*s", $w - 1, $entry) . "│");
	}
	out_line("└" . ("─" x $w) . "┘");
	out_line("Use the ↑ and ↓ keys to select an entry.  Press Enter to boot.");
	wait_for(0.3);
	for (my $s = $opt{'grub-timeout'}; $s >= 0; $s--) {
		out_line("The highlighted entry will be executed automatically in ${s}s");
		wait_for(1) if $s > 0;
	}
	out_line("");
	for my $line (@kernel_lines) {
		out_line($line);
		wait_for(0.12);
	}
	out_line("");
	out_line("MockOS 1.0 (ttyS0)");
	prompt();
}

sub session {
	$inbuf = ''; @pending = (); $eof = 0; $hello_n = 0;
	$sel = IO::Select->new($sock);
	boot_sequence();
	my $next_hello = time() + $opt{'hello-interval'};
	while (!$eof) {
		drain_input();
		while (@pending) {
			my $text = shift @pending;
			out_line("you entered: $text") if length $text;
			wait_for(2) if $text =~ /^\s*slowcmd\b/;
			prompt();
		}
		last if $eof;
		my $left = $next_hello - time();
		if ($left <= 0) {
			$hello_n++;
			my $greeting = $greetings[($hello_n - 1) % @greetings];
			emit("\r\n");
			out_line("hello world #$hello_n — $greeting");
			prompt();
			$next_hello = time() + $opt{'hello-interval'};
		} else {
			$sel->can_read($left);
		}
	}
}

my $server = IO::Socket::INET->new(
	LocalAddr => $opt{host},
	LocalPort => $opt{port},
	Proto     => 'tcp',
	Listen    => 5,
	ReuseAddr => 1,
  ) or die "Cannot listen on $opt{host}:$opt{port}: $!";
printf STDERR "[mockvm] listening on %s:%d (grub-timeout=%ds, hello every %gs)\n",
  $opt{host}, $opt{port}, $opt{'grub-timeout'}, $opt{'hello-interval'};

while (1) {
	my $client = $server->accept() or next;
	$sock = $client;
	my $flags = fcntl($sock, F_GETFL, 0);
	fcntl($sock, F_SETFL, $flags | O_NONBLOCK) if defined $flags;
	print STDERR "[mockvm] client connected\n";
	eval { session() };
	if ($@) {
		my $err = $@;
		$err =~ s/\s+\z//;
		print STDERR "[mockvm] session ended: $err\n";
	}
	close $sock;
	$sock = undef;
}
