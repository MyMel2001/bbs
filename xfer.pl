#!/usr/bin/env perl
# xfer.pl - telnet-aware line input and XMODEM / YMODEM file transfer for bbs.sh.
# Talks to the caller on stdin/stdout. Uses core Perl only.
#
#   xfer.pl line TIMEOUT SKIP_LF PENDING ECHO   prints <skip_lf><saw_telnet><pending:3><text>
#   xfer.pl petscii                         stdin ASCII -> stdout PETSCII (NUL escapes a raw byte)
#   xfer.pl keys SKIP_LF CMD...             runs CMD, feeding it the caller's keys
#   xfer.pl send TELNET x|k|y FILE
#   xfer.pl recv TELNET x|y DIR MAX_BYTES    x saves DIR/xmodem, y saves DIR/<sent name>
#
# Exit status: 0 ok, 1 failed or cancelled, 2 file too large.
use strict;
use warnings;

use constant { SOH => 1, STX => 2, EOT => 4, ACK => 6, NAK => 21, CAN => 24, SUB => 26 };
use constant { SE => 240, SB => 250, WILL => 251, WONT => 252, DO => 253, DONT => 254, IAC => 255 };

binmode STDIN;
binmode STDOUT;
$SIG{PIPE} = 'IGNORE';

my $telnet = 0;                  # the caller speaks telnet, so IAC must be escaped
my ($cr_in, $cr_out) = (0, 0);   # peer refused BINARY, so CR travels as CR NUL
my $last_cr = 0;
my ($iac, $verb) = (0, 0);       # telnet command parser state

# ---------------------------------------------------------------- input
# One byte straight off the wire. No buffering, so nothing is lost when we exit.
sub raw_byte {
  my ($timeout) = @_;
  my $bits = '';
  vec($bits, fileno(STDIN), 1) = 1;
  return undef unless select($bits, undef, undef, $timeout) > 0;
  my $n = sysread(STDIN, my $c, 1);
  exit 1 unless $n;              # caller hung up
  return ord $c;
}

# One data byte with telnet commands removed, or undef after $timeout quiet seconds.
sub get_byte {
  my ($timeout, $parse) = @_;
  $parse = $telnet unless defined $parse;
  while (defined(my $b = raw_byte($timeout))) {
    if ($iac == 0) {
      if ($parse && $b == IAC) { $iac = 1; next }
      if ($cr_in && $last_cr && $b == 0) { $last_cr = 0; next }
      $last_cr = ($b == 13);
      return $b;
    }
    elsif ($iac == 1) {
      $telnet = 1;
      if    ($b == IAC)                { $iac = 0; return IAC }
      elsif ($b >= WILL && $b <= DONT) { $verb = $b; $iac = 2 }
      elsif ($b == SB)                 { $iac = 3 }
      else                             { $iac = 0 }
    }
    elsif ($iac == 2) {
      if ($b == 0) {             # BINARY
        $cr_in  = 1 if $verb == WONT;
        $cr_out = 1 if $verb == DONT;
      }
      $iac = 0;
    }
    elsif ($iac == 3) { $iac = 4 if $b == IAC }
    else              { $iac = ($b == SE) ? 0 : 3 }
  }
  return undef;
}

sub drain {
  my ($quiet) = @_;
  my $end = time + 15;
  while (time < $end && defined get_byte($quiet)) { }
}

# ---------------------------------------------------------------- output
sub put_raw {
  my ($s) = @_;
  my $off = 0;
  while ($off < length $s) {
    my $n = syswrite(STDOUT, $s, length($s) - $off, $off);
    exit 1 unless $n;
    $off += $n;
  }
}

sub put {
  my ($s) = @_;
  if ($telnet) {
    $s =~ s/\r/\r\0/g if $cr_out;
    $s =~ s/\xff/\xff\xff/g;
  }
  put_raw($s);
}

sub put_byte { put(chr $_[0]) }

sub binary_on  { put_raw(pack('C*', IAC, WILL, 0, IAC, DO, 0)) if $telnet }
sub binary_off { put_raw(pack('C*', IAC, WONT, 0, IAC, DONT, 0)) if $telnet }

sub finish {
  my ($status) = @_;
  put(chr(CAN) x 5 . "\b" x 5) if $status;
  drain(1);
  ($cr_in, $cr_out) = (0, 0);
  binary_off();
  drain(0.3);
  exit $status;
}

# ---------------------------------------------------------------- blocks
sub crc16 {
  my $crc = 0;
  for my $b (unpack 'C*', $_[0]) {
    $crc ^= $b << 8;
    for (1 .. 8) { $crc = ($crc & 0x8000) ? (($crc << 1) ^ 0x1021) & 0xFFFF : ($crc << 1) & 0xFFFF }
  }
  return $crc;
}

sub sum8 { return unpack('%32C*', $_[0]) & 0xFF }

# Waits for one of the wanted bytes, ignoring anything else. Two CANs abort.
sub expect {
  my ($timeout, %want) = @_;
  my $cans = 0;
  my $end = time + $timeout;
  while (time < $end) {
    my $b = get_byte(1);
    next unless defined $b;
    if ($b == CAN) { finish(1) if ++$cans >= 2; next }
    $cans = 0;
    return $b if $want{$b};
  }
  return undef;
}

sub send_block {
  my ($num, $data, $crc) = @_;
  my $head = length($data) == 1024 ? STX : SOH;
  my $block = pack('CCC', $head, $num & 0xFF, 255 - ($num & 0xFF)) . $data
            . ($crc ? pack('n', crc16($data)) : pack('C', sum8($data)));
  for (1 .. 10) {
    put($block);
    my $r = expect(10, ACK, 1, NAK, 1);
    return if defined $r && $r == ACK;
  }
  finish(1);
}

sub send_eot {
  for (1 .. 10) {
    put_byte(EOT);
    my $r = expect(10, ACK, 1, NAK, 1);
    return if defined $r && $r == ACK;
  }
  finish(1);
}

# The receiver starts the transfer: 'C' asks for CRC, NAK for checksum.
sub wait_start {
  my $r = expect(90, ord('C'), 1, NAK, 1);
  finish(1) unless defined $r;
  return $r == ord('C');
}

sub send_file {
  my ($proto, $path) = @_;
  open my $fh, '<:raw', $path or finish(1);
  my $left = -s $fh;
  my $crc = wait_start();

  if ($proto eq 'y') {
    (my $name = $path) =~ s{.*/}{};
    my $hdr = sprintf("%s\0%d %o", $name, $left, (stat $fh)[9]);
    send_block(0, $hdr . "\0" x (128 - length $hdr), $crc);
    $crc = wait_start();
  }

  my $num = 1;
  while ($left > 0) {
    my $size = ($proto ne 'x' && $crc && $left > 128) ? 1024 : 128;
    my $got = read($fh, my $data, $size);
    finish(1) unless $got;
    $left -= $got;
    send_block($num++, $data . chr(SUB) x ($size - $got), $crc);
  }
  send_eot();

  if ($proto eq 'y') {           # an all-zero header ends the batch
    send_block(0, "\0" x 128, wait_start());
  }
  finish(0);
}

# Reads the rest of a block after SOH/STX. Returns (number, data) or nothing.
sub read_block {
  my ($size, $crc) = @_;
  my @in;
  for (1 .. $size + 3 + ($crc ? 1 : 0)) {
    my $b = get_byte(10);
    return unless defined $b;
    push @in, $b;
  }
  my ($num, $inv) = splice @in, 0, 2;
  my $check = $crc ? (($in[-2] << 8) | $in[-1]) : $in[-1];
  splice @in, $crc ? -2 : -1;
  my $data = pack 'C*', @in;
  return unless $num + $inv == 255 && $check == ($crc ? crc16($data) : sum8($data));
  return ($num, $data);
}

# Receives blocks until EOT. $first is the number of the first block expected.
# Calls $sink->(number, data) once per new block, then returns.
sub recv_blocks {
  my ($first, $start, $sink) = @_;
  my ($next, $started, $errors, $tries, $cans, $eots) = ($first, 0, 0, 0, 0, 0);
  my $crc = 1;
  put_byte($start);
  while (1) {
    my $b = get_byte($started ? 10 : ($crc ? 3 : 10));
    if (!defined $b) {
      if (!$started) {           # try CRC mode first, then fall back to checksum
        finish(1) if ++$tries >= 16;
        $crc = 0 if $first == 1 && $start == ord('C') && $tries >= 8;
        put_byte($crc ? ord('C') : NAK);
      } else {
        finish(1) if ++$errors > 10;
        put_byte(NAK);
      }
      next;
    }
    if ($b == CAN) { finish(1) if ++$cans >= 2; next }
    $cans = 0;
    if ($b == EOT) {             # NAK the first EOT in case it was line noise
      if (++$eots < 2) { put_byte(NAK); next }
      put_byte(ACK);
      return;
    }
    next unless $b == SOH || $b == STX;
    my ($num, $data) = read_block($b == STX ? 1024 : 128, $crc);
    if (!defined $num) {
      finish(1) if ++$errors > 10;
      drain(0.5);
      put_byte(NAK);
      next;
    }
    if ($num == ($next & 0xFF)) {
      ($started, $errors, $eots) = (1, 0, 0);
      $next++;
      my $done = $sink->($num, $data);
      put_byte(ACK);
      return if $done;
    }
    elsif ($started && $num == (($next - 1) & 0xFF)) { put_byte(ACK) }   # repeat
    else { finish(1) }
  }
}

sub recv_xmodem {
  my ($dir, $max) = @_;
  my $path = "$dir/xmodem";
  open my $fh, '+>:raw', $path or finish(1);
  my $total = 0;
  recv_blocks(1, ord('C'), sub {
    my (undef, $data) = @_;
    $total += length $data;
    finish(2) if $total > $max + 1023;
    print {$fh} $data or finish(1);
    return 0;
  });
  # XMODEM sends no length, so strip the ^Z padding from the end.
  $fh->flush;
  my $size = $total;
  while ($size > 0) {
    seek $fh, $size - 1, 0;
    read $fh, my $c, 1;
    last unless ord($c) == SUB;
    $size--;
  }
  truncate $fh, $size;
  close $fh;
  finish(2) if $size > $max;
  finish(0);
}

sub safe_name {
  my ($name) = @_;
  $name =~ s{.*[/\\]}{};
  $name =~ s/[^A-Za-z0-9._-]/_/g;
  $name =~ s/\.\.+/./g;
  $name =~ s/^[^A-Za-z0-9]+//;
  return substr($name, 0, 64) || 'upload';
}

sub recv_ymodem {
  my ($dir, $max) = @_;
  my $total = 0;
  for my $count (1 .. 20) {
    my ($name, $size) = ('', undef);
    recv_blocks(0, ord('C'), sub {
      my (undef, $data) = @_;
      my ($n, $meta) = split /\0/, $data, 3;
      $name = defined $n ? $n : '';
      $size = $1 if defined $meta && $meta =~ /^(\d+)/;
      return 1;
    });
    finish(0) if $name eq '';    # end of batch

    finish(2) if defined $size && $total + $size > $max;
    open my $fh, '>:raw', "$dir/" . safe_name($name) or finish(1);
    my $got = 0;
    recv_blocks(1, ord('C'), sub {
      my (undef, $data) = @_;
      $data = substr($data, 0, $size - $got) if defined $size && $got + length($data) > $size;
      $got += length $data;
      finish(2) if $total + $got > $max + (defined $size ? 0 : 1023);
      print {$fh} $data or finish(1);
      return 0;
    });
    close $fh;
    $total += $got;
  }
  finish(1);
}

# ---------------------------------------------------------------- line input
# Echoes to fd 3 (stdout is captured by bbs.sh) unless ECHO is 0, for passwords.
# A line ends at CR or LF. Telnet clients send CR LF or CR NUL; C64 terminals
# often send CR alone. The LF or NUL after a CR is consumed right away, so that
# doors (which read stdin themselves) don't see it. If it has not arrived yet,
# SKIP_LF=1 drops it next time. Any other byte read while looking is handed back
# as PENDING so it starts the next line.
sub read_line {
  my ($timeout, $skip, $pending, $echo) = @_;
  open my $tty, '>&', 3 or exit 1;
  my $say = sub { syswrite($tty, $_[0]) };
  my $line = '';
  my ($skip_next, $next) = (0, 0);
  while (1) {
    my $b = $pending || get_byte($timeout, 1);
    $pending = 0;
    exit 1 unless defined $b;
    if ($skip) { $skip = 0; next if $b == 10 || $b == 0 }
    if ($b == 13) {
      my $n = get_byte(0.2, 1);
      if (!defined $n) { $skip_next = 1 }
      elsif ($n != 10 && $n != 0) { $next = $n }
      last;
    }
    last if $b == 10;
    if ($b == 8 || $b == 127 || $b == 20) {                 # 20 is the C64 DEL key
      if (length $line) { chop $line; $say->("\b \b") if $echo }
    }
    elsif ($ENV{PETSCII} && $b >= 65  && $b <= 90)  { $b += 32; $line .= chr $b; $say->(chr $b) if $echo }
    elsif ($ENV{PETSCII} && $b >= 193 && $b <= 218) { $b -= 128; $line .= chr $b; $say->(chr $b) if $echo }
    elsif ($b >= 32 && $b <= 126 && length $line < 2048) {
      $line .= chr $b;
      $say->(chr $b) if $echo;
    }
  }
  $say->("\r\n");
  printf '%d%d%03d%s', $skip_next, $telnet, $next, $line;
  exit 0;
}

# ---------------------------------------------------------------- full screen
# For programs that read single keys (w3m). Enter arrives as CR LF or CR NUL,
# but the program must see only the CR, or the extra byte acts as a second key.
sub run_keys {
  my ($skip, @cmd) = @_;
  local $SIG{PIPE} = 'DEFAULT';
  my $pid = open(my $in, '|-', @cmd) or exit 1;
  $SIG{PIPE} = 'IGNORE';
  my $after_cr = $skip;
  until (waitpid($pid, 1) == $pid) {           # 1 = WNOHANG
    my $b = get_byte(0.1, 1);
    next unless defined $b;
    my $extra = $after_cr && ($b == 10 || $b == 0);
    $after_cr = ($b == 13);
    next if $extra;
    if ($ENV{PETSCII}) {                       # PETSCII keys -> what w3m expects
      my %k = (0x11 => "\e[B", 0x91 => "\e[A", 0x1d => "\e[C", 0x9d => "\e[D", 0x14 => "\x08");
      if (exists $k{$b})                { syswrite($in, $k{$b}); next }
      if ($b >= 65  && $b <= 90)        { $b += 32 }
      elsif ($b >= 193 && $b <= 218)    { $b -= 128 }
      elsif ($b >= 128)                 { next }
    }
    syswrite($in, chr $b);
  }
  exit 0;
}

# ---------------------------------------------------------------- petscii
# Converts the BBS's ASCII / VT100 output to PETSCII for a 40x25 terminal.
#  - Letters: in the upper/graphics charset (needed for most PETSCII art) either
#    case is 0x41-0x5A, so text is all capitals. With PETSCII_CASE=mixed, lowercase
#    is 0x41-0x5A and uppercase 0xC1-0xDA (and a clear also selects that charset).
#  - A NUL byte means the next byte is already PETSCII (.seq screens): passed as is.
#  - VT100 (w3m): cursor addressing becomes home + cursor keys, erase becomes
#    spaces, reverse video maps to RVS on/off, other sequences are dropped. The
#    cursor position is tracked so absolute moves and erases work.
sub run_petscii {
  my $mixed = (($ENV{PETSCII_CASE} || '') eq 'mixed');
  my ($W, $H) = (40, 25);
  my ($row, $col) = (0, 0);
  my ($st, $seq, $raw) = (0, '', 0);     # st: 0 text, 1 after ESC, 2 CSI, 3 ESC ( x, 4 OSC
  my $out;
  my $goto = sub {                       # absolute move, 0-based
    my ($r, $c) = @_;
    $r = 0 if $r < 0; $r = $H - 1 if $r > $H - 1;
    $c = 0 if $c < 0; $c = $W - 1 if $c > $W - 1;
    ($row, $col) = ($r, $c);
    $out .= "\x13" . ("\x11" x $r) . ("\x1d" x $c);
  };
  my $spaces = sub { $out .= ' ' x $_[0] };
  my $csi = sub {
    my ($p, $f) = @_;                    # parameter string, final byte
    my @n = map { $_ eq '' ? 0 : $_ } split /;/, $p, -1;
    my $a = $n[0] || 0;
    my $one = $a || 1;
    if    ($f eq 'H' || $f eq 'f') { $goto->(($n[0] || 1) - 1, (($n[1] // 0) || 1) - 1) }
    elsif ($f eq 'A') { $goto->($row - $one, $col) }
    elsif ($f eq 'B') { $goto->($row + $one, $col) }
    elsif ($f eq 'C') { $goto->($row, $col + $one) }
    elsif ($f eq 'D') { $goto->($row, $col - $one) }
    elsif ($f eq 'G') { $goto->($row, $one - 1) }
    elsif ($f eq 'd') { $goto->($one - 1, $col) }
    elsif ($f eq 'J') {
      if ($a == 2) { $out .= "\x93" . ($mixed ? "\x0e" : ''); ($row, $col) = (0, 0) }
      elsif ($a == 0) {
        my ($r, $c) = ($row, $col);
        $spaces->($W - $c); $spaces->($W) for $r + 1 .. $H - 2;
        $goto->($r, $c);
      }
    }
    elsif ($f eq 'K') {
      my ($r, $c) = ($row, $col);
      if ($a == 0) { $spaces->($W - $c - 1); $out .= ' ' if $c < $W - 1 || $r < $H - 1 }
      elsif ($a == 2) { $goto->($r, 0); $spaces->($W - 1) }
      $goto->($r, $c);
    }
    elsif ($f eq 'X') { my ($r, $c) = ($row, $col); $spaces->($one); $goto->($r, $c) }
    elsif ($f eq 'm') {
      my $rev;
      for my $v (@n ? @n : (0)) { $rev = 1 if $v == 7; $rev = 0 if $v == 0 || $v == 27 }
      $out .= defined $rev ? ($rev ? "\x12" : "\x92") : '';
    }
    # everything else (modes, scroll regions, insert/delete line, ...) is dropped
  };
  while (1) {
    my $n = sysread(STDIN, my $in, 4096);
    last unless $n;
    $out = '';
    for my $c (split //, $in) {
      my $b = ord $c;
      if ($raw) { $out .= $c eq "\xff" ? "\xff\xff" : $c; $raw = 0; next }
      if ($st == 1) {
        if    ($c eq '[') { $st = 2; $seq = '' }
        elsif ($c eq '(' || $c eq ')') { $st = 3 }
        elsif ($c eq ']') { $st = 4 }
        else  { $st = 0 }                # ESC 7, ESC 8, ESC =, ...: ignored
        next;
      }
      if ($st == 2) {
        if ($b >= 0x40 && $b <= 0x7e) { $csi->($seq =~ s/^[?>]//r, $c); $st = 0 }
        elsif ($b == 0x1b) { $st = 1 }
        else { $seq .= $c }
        next;
      }
      if ($st == 3) { $st = 0; next }
      if ($st == 4) { $st = 0 if $b == 7; next }
      if    ($b == 0)    { $raw = 1 }
      elsif ($b == 0x1b) { $st = 1 }
      elsif ($b == 0x0e || $b == 0x0f) { }       # SO / SI (line drawing): ignore
      elsif ($b == 13)   { $out .= "\r"; ($row, $col) = (($row < $H - 1 ? $row + 1 : $row), 0) }
      elsif ($b == 10)   { }                     # CR alone is a new line
      elsif ($b == 0x93) { $out .= $c; ($row, $col) = (0, 0) }
      elsif ($b == 8)    { $out .= "\x14"; $col-- if $col > 0 }
      elsif ($b == 9)    { my $t = 8 - $col % 8; $spaces->($t); $col += $t }
      elsif ($b >= 32 && $b < 127) {
        if    ($b >= 65 && $b <= 90)  { $out .= $mixed ? chr($b + 128) : $c }
        elsif ($b >= 97 && $b <= 122) { $out .= chr($b - 32) }
        elsif ($b == 95)              { $out .= "\xa4" }
        else                          { $out .= $c }
        if (++$col >= $W) { $col = 0; $row++ if $row < $H - 1 }
      }
      elsif ($b < 32 || $b == 127) { }           # other control bytes
    }
    my $off = 0;
    while ($off < length $out) {
      my $w = syswrite(STDOUT, $out, length($out) - $off, $off);
      if (!defined $w) {
        if ($!{EAGAIN} || $!{EINTR}) {           # socket was set non-blocking: wait
          my $bits = ''; vec($bits, fileno(STDOUT), 1) = 1;
          select(undef, $bits, undef, 1);
          next;
        }
        if (open my $log, '>>', ($ENV{BBS_DIR} || '.') . '/logs/petscii.log') {
          print $log scalar(localtime), " write failed: $!\n";
        }
        exit 1;
      }
      exit 1 unless $w;
      $off += $w;
    }
  }
  exit 0;
}

# ---------------------------------------------------------------- main
my $mode = shift @ARGV || '';
if ($mode eq 'petscii') { run_petscii() }
if ($mode eq 'line') { read_line(@ARGV) }
if ($mode eq 'keys') { run_keys(@ARGV) }

$telnet = shift @ARGV;
my $proto = shift @ARGV;
$SIG{ALRM} = sub { finish(1) };
alarm 3600;
binary_on();
if ($mode eq 'send') { send_file($proto, @ARGV) }
elsif ($mode eq 'recv') { $proto eq 'y' ? recv_ymodem(@ARGV) : recv_xmodem(@ARGV) }
exit 1;
