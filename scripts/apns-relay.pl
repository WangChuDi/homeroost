#!/usr/bin/perl
use strict;
use warnings;
use IO::Socket::INET;
use IO::Select;
use POSIX qw(setuid setgid WNOHANG _exit);
use Socket qw(IPPROTO_TCP TCP_NODELAY SOL_SOCKET SO_KEEPALIVE);
use Errno qw(EAGAIN EWOULDBLOCK EINTR);

# Darwin TCP socket options, in seconds except for the retry count.
use constant TCP_KEEPALIVE => 0x10;
use constant TCP_KEEPINTVL => 0x101;
use constant TCP_KEEPCNT   => 0x102;
use constant PORT => 15223;

sub configure {
    my ($socket, $idle) = @_;
    for my $setting (
        [SOL_SOCKET, SO_KEEPALIVE, 1],
        [IPPROTO_TCP, TCP_NODELAY, 1],
        [IPPROTO_TCP, TCP_KEEPALIVE, $idle],
        [IPPROTO_TCP, TCP_KEEPINTVL, 10],
        [IPPROTO_TCP, TCP_KEEPCNT, 3],
    ) {
        my ($level, $key, $value) = @$setting;
        setsockopt($socket, $level, $key, pack('i', $value)) or die "setsockopt: $!";
        my $actual = getsockopt($socket, $level, $key);
        die "Unsupported TCP option $key" unless defined $actual;
        # Darwin returns bit masks for boolean options.
        my $current = unpack('i', $actual);
        my $boolean = $level == SOL_SOCKET || $key == TCP_NODELAY;
        die "TCP option $key did not stick" unless $boolean ? $current : $current == $value;
    }
}

# Match both endpoints of a live loopback redirect. Never accept a destination
# from client data, a direct connection to the listener, or a stale PF state.
sub find_target {
    my ($states, $peer) = @_;
    my $target;
    my $matches = 0;
    while (<$states>) {
        next unless /^\S+\s+tcp 127\.0\.0\.1:15223 <- (17\.\d+\.\d+\.\d+):5223 <- \Q$peer\E\s+ESTABLISHED:ESTABLISHED\s*$/;
        ++$matches;
        $target = $1;
    }
    return $matches == 1 ? $target : undef;
}

sub original_target {
    my ($client) = @_;
    my $peer = $client->peerhost . ':' . $client->peerport;
    open my $states, '-|', '/sbin/pfctl', '-ss' or die "pfctl: $!";
    my $target = find_target($states, $peer);
    close $states or die "Cannot query PF states";
    return $target;
}

sub retry_io {
    return $! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR;
}

# Bound each direction to one buffer. An upstream stall must not prevent
# responses travelling in the opposite direction.
sub pump {
    my ($left, $right) = @_;
    my @ends = ($left, $right);
    my @buffers = ('', '');
    my @finished = (0, 0);
    $_->blocking(0) for @ends;
    my $deadline;
    until ($finished[0] && $finished[1]) {
        my $read = IO::Select->new;
        my $write = IO::Select->new;
        for my $i (0, 1) {
            next if $finished[$i];
            if (length $buffers[$i]) {
                $write->add($ends[1 - $i]);
            } else {
                $read->add($ends[$i]);
            }
        }
        my $timeout = defined $deadline ? $deadline - time : undef;
        return if defined $timeout && $timeout <= 0;
        my ($readable, $writable) = IO::Select->select($read, $write, undef, $timeout);
        if (!$readable) {
            next if $! == EINTR;
            return;
        }
        for my $src (@$readable) {
            my $i = $src == $left ? 0 : 1;
            my $n = sysread($src, $buffers[$i], 32768);
            if (!defined $n) {
                next if retry_io();
                die "read: $!";
            }
            if ($n == 0) {
                shutdown($ends[1 - $i], 1);
                $finished[$i] = 1;
                $deadline //= time + 5;
            }
        }
        for my $dst (@$writable) {
            my $i = $dst == $left ? 1 : 0;
            my $n = syswrite($dst, $buffers[$i]);
            if (!defined $n) {
                next if retry_io();
                die "write: $!";
            }
            die "short write" unless $n;
            substr($buffers[$i], 0, $n, '');
        }
    }
}

sub relay {
    my ($client, $ip, $idle, $notify) = @_;
    # Outbound PF matches UID 0 only. Drop privileges before opening the
    # upstream socket so it cannot be diverted back to our listener.
    my ($uid, $gid) = (getpwnam('nobody'))[2, 3];
    die "Missing nobody account" unless $uid && $gid;
    $) = "$gid $gid";
    setgid($gid) == 0 && setuid($uid) == 0 && $> == $uid && $< == $uid
        or die "Could not drop privileges";
    $SIG{PIPE} = 'IGNORE';
    my $upstream = IO::Socket::INET->new(
        PeerAddr => $ip, PeerPort => 5223, Proto => 'tcp', Timeout => 6,
    ) or die "APNs connection failed";
    configure($client, $idle);
    configure($upstream, $idle);
    syswrite($notify, "1") or die "Parent unavailable";
    close $notify;
    pump($client, $upstream);
}

sub status {
    my ($idle, $active) = @_;
    open my $out, '>', 'status.new' or die "status: $!";
    print $out "APNs keepalive ready | idle ${idle}s | active connections $active\n";
    close $out or die "status: $!";
    rename 'status.new', 'status' or die "status: $!";
}

sub serve {
    my ($idle) = @_;
    die "Invalid interval" unless defined $idle && $idle =~ /^(?:[3-5]\d|60)$/;
    my $listener = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1', LocalPort => PORT, Proto => 'tcp',
        Listen => 8, ReuseAddr => 1,
    ) or die "Cannot bind loopback listener: $!";
    configure($listener, $idle);
    my $watch = IO::Select->new($listener);
    my %children;
    my $stop;
    $SIG{TERM} = $SIG{INT} = sub { $stop = 1 };
    status($idle, 0);
    my $last = 0;
    my $misses = 0;
    while (!$stop && !-e '/tmp/homeroost.disable') {
        for my $fh ($watch->can_read(1)) {
            if ($fh != $listener) {
                my $n = sysread($fh, my $ack, 1);
                $watch->remove($fh);
                for my $pid (keys %children) {
                    next unless defined $children{$pid} && $children{$pid} == $fh;
                    $children{$pid} = undef if $n;
                }
                next;
            }
            my $client = $listener->accept or next;
            next if keys(%children) >= 8 || $client->peerhost eq '127.0.0.1';
            my $target = original_target($client);
            # A client may close before the state snapshot. Repeated misses
            # indicate an incompatible PF format, so revert to direct routing.
            if (!$target) {
                die "Missing APNs redirect states" if ++$misses >= 3;
                next;
            }
            $misses = 0;
            pipe(my $rx, my $tx) or die "pipe: $!";
            my $pid = fork();
            die "fork: $!" unless defined $pid;
            if (!$pid) {
                $SIG{TERM} = $SIG{INT} = 'DEFAULT';
                close $rx;
                close $listener;
                eval { relay($client, $target, $idle, $tx) };
                _exit($@ ? 1 : 0);
            }
            close $client;
            close $tx;
            $children{$pid} = $rx;
            $watch->add($rx);
        }
        for my $pid (keys %children) {
            next unless waitpid($pid, WNOHANG) > 0;
            my $failed = $?;
            my $pending = delete $children{$pid};
            if (defined $pending) {
                $watch->remove($pending);
                # A short-lived worker can exit before we read its ready byte.
                die "Relay startup failed, reverting to direct connections" if $failed;
            }
        }
        my $active = grep { !defined $_ } values %children;
        if ($last != $active) {
            status($idle, $active);
            $last = $active;
        }
    }
    if (%children) {
        kill 'TERM', keys %children;
        waitpid($_, 0) for keys %children;
    }
}

serve(@ARGV) unless caller;
1;
