# Private capped status writer invoked by fm-status-cap-lib.sh.
use strict;
use warnings;
use Fcntl qw(:DEFAULT :flock);
use Time::HiRes qw(time sleep);

my ($path, $cap, $reserve, $reserve_verbs, @lines) = @ARGV;
if (!@lines) { @lines = map { chomp; $_ } <STDIN>; }
my %reserve_verb = map { $_ => 1 } split / /, $reserve_verbs;

sub line_verb {
    my ($line) = @_;
    my ($head) = $line =~ /^([^:\[]*)/;
    $head =~ s/^\s+//;
    $head =~ s/\s+$//;
    return $head if index($head, 'corr=') < 0;
    my ($first, @rest) = split /\s+/, $head;
    return join ' ', $first, grep { !/^corr=[0-9A-Fa-f]{16}$/ } @rest;
}

sub ends_with_newline {
    my ($handle, $size) = @_;
    my $last = '';
    sysseek($handle, $size - 1, 0);
    sysread($handle, $last, 1);
    return $last eq "\n";
}

sysopen(my $fh, $path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW, 0644)
    or do { print STDERR "fm-status-append: cannot open $path: $!\n"; exit 1 };
# measured: value=10 date=2026-10-28 host=Mac-Studio.local margin=7.8 (longest lock hold was 1.28 s, one call filling the whole cap with 100-byte lines; 8 concurrent 1000-line batches waited at most 0.07 s)
my $lock_secs = 10;
my $lock_deadline = time + $lock_secs;
until (flock($fh, LOCK_EX | LOCK_NB)) {
    ($!{EWOULDBLOCK} || $!{EAGAIN}) or do { print STDERR "fm-status-append: cannot lock $path: $!\n"; exit 1 };
    if (time >= $lock_deadline) {
        print STDERR "fm-status-append: refused: $path stayed locked by another writer for $lock_secs s; nothing was written\n";
        exit 75;
    }
    sleep 0.01;
}

my $rc = 0;
for my $line (@lines) {
    my $size = (stat($fh))[7];
    my $frame = ($size > 0 && !ends_with_newline($fh, $size)) ? "\n" : '';
    my $out = $frame . $line . "\n";
    my $limit = $reserve_verb{line_verb($line)} ? $cap + $reserve : $cap;
    if ($size + length($out) > $limit) {
        print STDERR "fm-status-append: refused: $path is $size bytes and this line would pass the limit of $limit bytes (cap $cap, reserve $reserve for decision and terminal lines)\n";
        $rc = 75;
        next;
    }
    my $written = syswrite($fh, $out);
    (defined $written && $written == length($out))
        or do { print STDERR "fm-status-append: short write to $path: $!\n"; exit 1 };
}
close($fh);
exit $rc;
