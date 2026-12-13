#!/usr/bin/env bash
# fm-fleet-snapshot-state-lib.sh - pinned-state walk, regular-meta staging, and --backlog-only helpers for fm-fleet-snapshot.sh.
# Sourced by bin/fm-fleet-snapshot.sh; relies on SCRIPT_DIR, FM_HOME, STATE, SNAPSHOT_TASK_DIR, SNAPSHOT_STATE_IDENTITY, SNAPSHOT_TASK_METAS, SNAPSHOT_TASK_META_COUNT, and fm_posix_python.

snapshot_perl_meta_op() {
  perl -MFcntl=:DEFAULT,:mode -MCwd=getcwd -MFile::Spec - "$1" "${@:2}" <<'PERL'
use strict;
use warnings;
my ($op, @args) = @ARGV;
my $dflags = O_RDONLY | (eval { O_DIRECTORY() } || 0) | (eval { O_NOFOLLOW() } || 0);
my $fflags = O_RDONLY | (eval { O_NOFOLLOW() } || 0) | (eval { O_NONBLOCK() } || 0);
my $e_noent = eval { require Errno; Errno::ENOENT() } || 2;
my $ret_invalid = 1 + 1;

sub valid_id {
  my ($id) = @_;
  return defined($id) && length($id) > 0 && $id ne '.' && $id ne '..'
    && substr($id, 0, 1) ne '.' && index($id, '/') < 0 && index($id, '\\') < 0 && index($id, "\0") < 0;
}

sub walk_dir_nofollow {
  my ($raw, $allow_missing) = @_;
  return (undef, 0, 0, "empty or invalid path") if !defined($raw) || $raw eq '' || index($raw, "\0") >= 0 || index($raw, '\\') >= 0;
  for my $p (split /\//, $raw, -1) {
    return (undef, 0, 0, "traversal not allowed") if $p eq '..';
  }
  my $abs = substr($raw, 0, 1) eq '/' ? $raw : (getcwd() . '/' . $raw);
  for my $p (split /\//, $abs, -1) {
    return (undef, 0, 0, "traversal not allowed") if $p eq '..';
  }
  my @segs = grep { $_ ne '' && $_ ne '.' } split /\//, $abs;
  sysopen(my $cur, '/', $dflags) or return (undef, 0, 0, "open root failed: $!");
  chdir($cur) or do { close($cur); return (undef, 0, 0, "chdir root failed: $!"); };
  my @st0 = stat($cur) or do { close($cur); return (undef, 0, 0, "stat root failed: $!"); };
  my @pairs = ([$st0[0], $st0[1]]);
  my @phys = ();
  my $missing_leaf = 0;
  for (my $i = 0; $i < scalar(@segs); $i++) {
    my $seg = $segs[$i];
    if ($i == 0 && $^O eq 'darwin' && ($seg eq 'etc' || $seg eq 'tmp' || $seg eq 'var') && -l $seg) {
      my $lt = readlink($seg);
      if (defined($lt) && ($lt eq "private/$seg" || $lt eq "/private/$seg")) {
        for my $sub ('private', $seg) {
          sysopen(my $nxt, $sub, $dflags) or do { close($cur); return (undef, 0, 0, "open $sub failed: $!"); };
          chdir($nxt) or do { close($nxt); close($cur); return (undef, 0, 0, "chdir $sub failed: $!"); };
          close($cur);
          $cur = $nxt;
          my @st = stat($cur) or do { close($cur); return (undef, 0, 0, "stat $sub failed: $!"); };
          push @pairs, [$st[0], $st[1]];
          push @phys, $sub;
        }
        next;
      }
    }
    my $nxt;
    if (!sysopen($nxt, $seg, $dflags)) {
      my $errn = int($!);
      close($cur);
      if ($allow_missing && $i == scalar(@segs) - 1 && $errn == $e_noent) {
        $missing_leaf = 1;
        last;
      }
      return (undef, 0, 0, "open $seg failed: $!");
    }
    chdir($nxt) or do { close($nxt); close($cur); return (undef, 0, 0, "chdir $seg failed: $!"); };
    close($cur);
    $cur = $nxt;
    my @st = stat($cur) or do { close($cur); return (undef, 0, 0, "stat $seg failed: $!"); };
    push @pairs, [$st[0], $st[1]];
    push @phys, $seg;
  }
  close($cur) unless $missing_leaf;
  sysopen(my $w2, '/', $dflags) or return (undef, 0, 0, "verify root failed: $!");
  chdir($w2) or do { close($w2); return (undef, 0, 0, "verify chdir failed: $!"); };
  my @wst0 = stat($w2) or do { close($w2); return (undef, 0, 0, "verify stat failed: $!"); };
  if ($wst0[0] != $pairs[0][0] || $wst0[1] != $pairs[0][1]) {
    close($w2);
    return (undef, 0, 0, "root mismatch during verification");
  }
  for (my $j = 0; $j < scalar(@phys); $j++) {
    my $seg = $phys[$j];
    sysopen(my $nxt, $seg, $dflags) or do { close($w2); return (undef, 0, 0, "verify open $seg failed: $!"); };
    chdir($nxt) or do { close($nxt); close($w2); return (undef, 0, 0, "verify chdir $seg failed: $!"); };
    close($w2);
    $w2 = $nxt;
    my @st = stat($w2) or do { close($w2); return (undef, 0, 0, "verify stat $seg failed: $!"); };
    if ($st[0] != $pairs[$j + 1][0] || $st[1] != $pairs[$j + 1][1]) {
      close($w2);
      return (undef, 0, 0, "concurrent reparent detected at $seg");
    }
  }
  if ($missing_leaf) {
    close($w2);
    return ('MISSING', 0, 0, '');
  }
  my @fst = stat($w2) or do { close($w2); return (undef, 0, 0, "stat leaf failed: $!"); };
  return ($w2, $fst[0], $fst[1], '');
}

sub read_fh_exact {
  my ($fn) = @_;
  sysopen(my $fh, $fn, $fflags) or return (undef, "open $fn: $!");
  my @st = stat($fh) or do { close($fh); return (undef, "stat $fn: $!"); };
  if (!S_ISREG($st[2])) {
    close($fh);
    return (undef, "non-regular $fn");
  }
  local $/;
  my $data = <$fh>;
  close($fh);
  return (defined($data) ? $data : '', '');
}

sub last_gen {
  my ($txt) = @_;
  my $val = '';
  for my $line (split /\r?\n/, $txt) {
    if ($line =~ /^spawn_gen=(.*)$/) {
      $val = $1;
    }
  }
  return $val;
}

if ($op eq 'stage-metas') {
  my ($state_dir, $stage_dir, $home_dir) = @args;
  $stage_dir = File::Spec->rel2abs($stage_dir);
  if (defined($home_dir) && $home_dir ne '') {
    my ($hfh, $hd, $hi, $herr) = walk_dir_nofollow($home_dir, 0);
    if (!defined($hfh)) { print STDERR "fm-fleet-snapshot: $herr\n"; exit 1; }
    close($hfh);
  }
  my ($sfh, $dev, $ino, $err) = walk_dir_nofollow($state_dir, 1);
  if (!defined($sfh)) { print STDERR "fm-fleet-snapshot: $err\n"; exit 1; }
  if ($sfh eq 'MISSING') { print "missing\n"; exit 0; }
  opendir(my $dh, '.') or do { close($sfh); exit 1; };
  my @names = sort grep { !/^\./ && /\.meta$/ } readdir($dh);
  closedir($dh);
  for my $fn (@names) {
    my $id = substr($fn, 0, length($fn) - 5);
    next unless valid_id($id);
    my ($data, $rerr) = read_fh_exact($fn);
    next unless defined($data);
    open(my $out, '>', "$stage_dir/$fn") or next;
    print {$out} $data;
    close($out);
  }
  close($sfh);
  print "$dev:$ino\n";
  exit 0;
} elsif ($op eq 'validate-meta') {
  my ($state_dir, $exp_ident, $cap_meta, $id) = @args;
  $cap_meta = File::Spec->rel2abs($cap_meta);
  exit($ret_invalid) unless valid_id($id) && defined($exp_ident) && $exp_ident =~ /^(\d+):(\d+)$/;
  my ($edev, $eino) = ($1, $2);
  open(my $cfh, '<', $cap_meta) or exit(1);
  local $/;
  my $cap_txt = <$cfh>;
  close($cfh);
  $cap_txt = '' unless defined($cap_txt);
  my ($sfh, $dev, $ino, $err) = walk_dir_nofollow($state_dir, 0);
  if (!defined($sfh) || $dev != $edev || $ino != $eino) {
    close($sfh) if defined($sfh);
    exit($ret_invalid);
  }
  my ($cur_txt, $rerr) = read_fh_exact("$id.meta");
  close($sfh);
  exit($ret_invalid) unless defined($cur_txt);
  my $cap_gen = last_gen($cap_txt);
  if ($cap_gen ne '') {
    exit(last_gen($cur_txt) eq $cap_gen ? 0 : 1);
  }
  exit($cur_txt eq $cap_txt ? 0 : 1);
} elsif ($op eq 'read-backlog') {
  my ($home_dir, $data_dir, $out_file) = @args;
  $out_file = File::Spec->rel2abs($out_file);
  if (defined($home_dir) && $home_dir ne '') {
    my ($hfh, $hd, $hi, $herr) = walk_dir_nofollow($home_dir, 0);
    if (!defined($hfh)) { print STDERR "fm-fleet-snapshot: $herr\n"; exit 1; }
    close($hfh);
  }
  my ($dfh, $dev, $ino, $err) = walk_dir_nofollow($data_dir, 1);
  if (!defined($dfh)) { print STDERR "fm-fleet-snapshot: $err\n"; exit 1; }
  exit(3) if $dfh eq 'MISSING';
  my $bk;
  if (!sysopen($bk, 'backlog.md', $fflags)) {
    my $errn = int($!);
    close($dfh);
    exit(3) if $errn == $e_noent;
    exit(1);
  }
  my @st = stat($bk) or do { close($bk); close($dfh); exit 1; };
  if (!S_ISREG($st[2])) { close($bk); close($dfh); exit 1; };
  local $/;
  my $txt = <$bk>;
  close($bk);
  close($dfh);
  open(my $ofh, '>', $out_file) or exit(1);
  print {$ofh} (defined($txt) ? $txt : '');
  close($ofh);
  exit 0;
}
exit($ret_invalid);
PERL
}

snapshot_stage_regular_metas() {  # <stage-dir>
  if [ -f "$SCRIPT_DIR/fm_open_loops_meta.py" ] && fm_posix_python; then
    SNAPSHOT_STATE_IDENTITY=$(python3 "$SCRIPT_DIR/fm_open_loops_meta.py" stage-metas "$STATE" "$1" "$FM_HOME")
  else
    SNAPSHOT_STATE_IDENTITY=$(snapshot_perl_meta_op stage-metas "$STATE" "$1" "$FM_HOME")
  fi
}

snapshot_read_confined_backlog() {  # <home-dir> <data-dir> <out-file>
  if [ -f "$SCRIPT_DIR/fm_open_loops_meta.py" ] && fm_posix_python; then
    python3 "$SCRIPT_DIR/fm_open_loops_meta.py" read-backlog "$1" "$2" "$3"
  else
    snapshot_perl_meta_op read-backlog "$1" "$2" "$3"
  fi
}

snapshot_confined_backlog_tmp() {  # <backlog-path> <out-var>
  local _scbt_backlog=$1 _scbt_out_var=$2 _scbt_dir _scbt_home _scbt_fm _scbt_tmp _scbt_rc=0
  case "$_scbt_backlog" in
    */*) _scbt_dir=${_scbt_backlog%/*}; [ -n "$_scbt_dir" ] || _scbt_dir=/ ;;
    *) _scbt_dir=. ;;
  esac
  _scbt_fm=${FM_HOME%/}
  if [ -n "$_scbt_fm" ] && [ "${_scbt_backlog#"${_scbt_fm}/"}" != "$_scbt_backlog" ]; then
    _scbt_home=$FM_HOME
  elif [ "${_scbt_dir##*/}" = data ] && [ "$_scbt_dir" != /data ] && [ "$_scbt_dir" != data ]; then
    _scbt_home=${_scbt_dir%/data}
  else
    _scbt_home=''
  fi
  _scbt_tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-fleet-backlog.XXXXXX") || return 1
  snapshot_read_confined_backlog "$_scbt_home" "$_scbt_dir" "$_scbt_tmp" || _scbt_rc=$?
  if [ "$_scbt_rc" -eq 0 ]; then
    printf -v "$_scbt_out_var" '%s' "$_scbt_tmp"
    return 0
  fi
  rm -f -- "$_scbt_tmp"
  return "$_scbt_rc"
}

snapshot_validate_meta_current() {  # <captured-meta> <id>
  local captured_meta=$1 id=$2
  if [ -f "$SCRIPT_DIR/fm_open_loops_meta.py" ] && fm_posix_python; then
    python3 "$SCRIPT_DIR/fm_open_loops_meta.py" validate-meta "$STATE" "$SNAPSHOT_STATE_IDENTITY" "$captured_meta" "$id"
  else
    snapshot_perl_meta_op validate-meta "$STATE" "$SNAPSHOT_STATE_IDENTITY" "$captured_meta" "$id"
  fi
}

snapshot_prefetch_stage_metas() {
  local meta staged_dir captured_meta id
  staged_dir="$SNAPSHOT_TASK_DIR/.stage"
  (umask 077; mkdir "$staged_dir") || return 1
  if ! snapshot_stage_regular_metas "$staged_dir"; then
    rm -rf -- "$staged_dir"
    return 1
  fi
  for meta in "$staged_dir"/*.meta; do
    [ -e "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    captured_meta="$SNAPSHOT_TASK_DIR/$id.meta"
    if ! cp -- "$meta" "$captured_meta" 2>"$captured_meta.copy-error"; then
      cat "$captured_meta.copy-error" >&2
      rm -rf -- "$staged_dir"
      return 1
    fi
    rm -f -- "$captured_meta.copy-error"
    # shellcheck disable=SC2034  # Read by caller bin/fm-fleet-snapshot.sh
    SNAPSHOT_TASK_METAS[SNAPSHOT_TASK_META_COUNT]=$captured_meta
    SNAPSHOT_TASK_META_COUNT=$((SNAPSHOT_TASK_META_COUNT + 1))
  done
  rm -rf -- "$staged_dir"
}

snapshot_emit_backlog_only() (  # <backlog-json>
  local backlog_only_dir
  backlog_only_dir=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-fleet-snapshot.backlog.XXXXXX") || { echo "fm-fleet-snapshot: backlog temp dir failed" >&2; return 1; }
  trap 'rm -rf -- "$backlog_only_dir"' EXIT
  printf '%s\n' "$1" > "$backlog_only_dir/backlog.json" || { echo "fm-fleet-snapshot: backlog staging failed" >&2; return 1; }
  jq -n --arg home "$FM_HOME" --slurpfile backlog "$backlog_only_dir/backlog.json" \
    '{schema:"fm-fleet-backlog.v1",fm_home:$home,backlog:$backlog[0]}'
)

snapshot_stage_contrib_dir() {  # <out-var>
  local _sscd_var=$1 _sscd_dir
  _sscd_dir=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-snap-contrib.XXXXXX") || return 1
  if ! snapshot_stage_regular_metas "$_sscd_dir"; then
    rm -rf -- "$_sscd_dir"
    return 1
  fi
  printf -v "$_sscd_var" '%s' "$_sscd_dir"
}
