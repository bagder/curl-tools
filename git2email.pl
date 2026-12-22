#!/usr/bin/env perl
#***************************************************************************
#                                  _   _ ____  _
#  Project                     ___| | | |  _ \| |
#                             / __| | | | |_) | |
#                            | (__| |_| |  _ <| |___
#                             \___|\___/|_| \_\_____|
#
# Copyright (C) Daniel Stenberg, <daniel@haxx.se>, et al.
#
# This software is licensed as described in the file COPYING, which
# you should have received as part of this distribution. The terms
# are also available at https://curl.se/docs/copyright.html.
#
# You may opt to use, copy, modify, merge, publish, distribute and/or sell
# copies of the Software, and permit persons to whom the Software is
# furnished to do so, under the terms of the COPYING file.
#
# This software is distributed on an "AS IS" basis, WITHOUT WARRANTY OF ANY
# KIND, either express or implied.
#
# SPDX-License-Identifier: curl
#
###########################################################################
#
# git2email.pl - cronjob script that converts all commits pushed to a git ref
# since the last invocation into an email and sends it with sendmail.
#
# Usage:
#   git2email.pl [options]
#
# Options (also configurable via GIT2EMAIL_* environment variables):
#   --repo PATH            Path to git repository (bare or non-bare; default: .)
#   --ref REF              Git ref to track (default: refs/heads/master)
#   --fetch                Run 'git fetch --quiet' before checking the ref
#   --remote NAME          Remote name for --fetch (default: origin)
#   --state FILE           State file storing last seen commit SHA
#                          (default: <repo>/.git2email.state)
#   --to ADDR              Recipient email address
#   --from ADDR            Sender email address
#   --repo-name NAME       Repository label for Subject/body (default: curl/curl)
#   --commit-url PREFIX    Optional URL prefix for commit links
#                          (e.g. https://github.com/curl/curl/commit/)
#   --sendmail PATH        Path to sendmail binary (default: /usr/sbin/sendmail)
#   --max-commits N        Max commits to include per run (default: 100)
#   --max-diff-bytes N     Max diff bytes per commit; 0 disables diffs
#                          (default: 65536)
#   --per-commit           Send one email per commit instead of one combined email
#   --init                 Initialize state file to current ref tip and exit
#   --dry-run              Print email(s) to stdout instead of calling sendmail
#                          (does not update the state file)
#   --verbose              Print status messages to stderr
#   --help                 Show this help text

use strict;
use warnings;
use Encode qw(decode encode);
use Fcntl qw(:flock);
use File::Basename qw(dirname);
use Getopt::Long qw(GetOptions);
use MIME::Base64 qw(encode_base64);

my $repo           = $ENV{GIT2EMAIL_REPO}           // '.';
my $ref            = $ENV{GIT2EMAIL_REF}            // 'refs/heads/master';
my $do_fetch       = $ENV{GIT2EMAIL_FETCH}          // 0;
my $remote         = $ENV{GIT2EMAIL_REMOTE}         // 'origin';
my $state_file     = $ENV{GIT2EMAIL_STATE}          // '';
my $mail_to        = $ENV{GIT2EMAIL_TO}             // 'curl-commits@lists.haxx.se';
my $mail_from      = $ENV{GIT2EMAIL_FROM}           // 'noreply@curl.se';
my $repo_name      = $ENV{GIT2EMAIL_REPO_NAME}      // 'curl/curl';
my $commit_url     = $ENV{GIT2EMAIL_COMMIT_URL}     // '';
my $sendmail       = $ENV{GIT2EMAIL_SENDMAIL}       // '/usr/sbin/sendmail';
my $max_commits    = $ENV{GIT2EMAIL_MAX_COMMITS}    // 100;
my $max_diff_bytes = $ENV{GIT2EMAIL_MAX_DIFF_BYTES} // 65536;
my $per_commit     = 0;
my $init_only      = 0;
my $dry_run        = 0;
my $verbose        = 0;
my $help           = 0;

GetOptions(
    'repo=s'           => \$repo,
    'ref=s'            => \$ref,
    'fetch!'           => \$do_fetch,
    'remote=s'         => \$remote,
    'state=s'          => \$state_file,
    'to=s'             => \$mail_to,
    'from=s'           => \$mail_from,
    'repo-name=s'      => \$repo_name,
    'commit-url=s'     => \$commit_url,
    'sendmail=s'       => \$sendmail,
    'max-commits=i'    => \$max_commits,
    'max-diff-bytes=i' => \$max_diff_bytes,
    'per-commit'       => \$per_commit,
    'init'             => \$init_only,
    'dry-run'          => \$dry_run,
    'verbose'          => \$verbose,
    'help'             => \$help,
) or die "Use --help for usage.\n";

if($help) {
    print <<'USAGE';
Usage: git2email.pl [options]
  --repo PATH            Git repository path (default: .)
  --ref REF              Git ref to track (default: refs/heads/master)
  --fetch                Run 'git fetch --quiet' first
  --remote NAME          Remote to fetch (default: origin)
  --state FILE           State file path (default: <repo>/.git2email.state)
  --to ADDR              Recipient address
  --from ADDR            Sender address
  --repo-name NAME       Repository label (default: curl/curl)
  --commit-url PREFIX    Commit URL prefix (optional)
  --sendmail PATH        Sendmail binary (default: /usr/sbin/sendmail)
  --max-commits N        Max commits per run (default: 100)
  --max-diff-bytes N     Max diff bytes per commit, 0 = none (default: 65536)
  --per-commit           Send one email per commit instead of a single email
  --init                 Record current ref tip into state file without mailing
  --dry-run              Print email(s) to stdout; do not send or update state
  --verbose              Log status messages to stderr
USAGE
    exit 0;
}

$state_file = "$repo/.git2email.state" if !length($state_file);

sub log_info {
    my ($msg) = @_;
    warn "git2email.pl: $msg\n" if $verbose;
}

sub run_git {
    my (@args) = @_;
    open(my $fh, '-|', 'git', '-C', $repo, @args)
        or die "git2email.pl: failed to run git @args: $!\n";
    binmode($fh, ':raw');
    local $/;
    my $out = <$fh>;
    $out //= '';
    my $ok = close($fh);
    return ($ok ? 1 : 0, $out);
}

sub sanitize_header {
    my ($val) = @_;
    $val //= '';
    $val =~ s/[\r\n\0]+/ /g;
    $val =~ s/^\s+|\s+$//g;
    if($val =~ /[^\x20-\x7e]/) {
        my $b64 = encode_base64(encode('UTF-8', $val), '');
        return "=?UTF-8?B?$b64?=";
    }
    return $val;
}

sub read_state {
    my ($path) = @_;
    return undef if !-e $path;
    open(my $fh, '<', $path)
        or die "git2email.pl: cannot read state file $path: $!\n";
    my $line = <$fh>;
    close($fh);
    return undef if !defined($line);
    $line =~ s/^\s+|\s+$//g;
    return ($line =~ /^[0-9a-f]{40,64}$/i) ? lc($line) : undef;
}

sub write_state {
    my ($path, $sha) = @_;
    my $tmp = "$path.tmp.$$";
    open(my $fh, '>', $tmp)
        or die "git2email.pl: cannot write $tmp: $!\n";
    print {$fh} "$sha\n";
    close($fh)
        or die "git2email.pl: cannot close $tmp: $!\n";
    rename($tmp, $path)
        or die "git2email.pl: cannot rename $tmp to $path: $!\n";
}

sub get_commit_info {
    my ($sha) = @_;
    # Use NUL-separated fields so multi-line messages and special chars stay intact
    my $fmt = '%H%x00%an%x00%ae%x00%ai%x00%cn%x00%ce%x00%ci%x00%s%x00%B';
    my ($ok, $raw) = run_git('show', '-s', "--format=$fmt", $sha);
    die "git2email.pl: git show failed for $sha\n" if !$ok;

    my $decoded = decode('UTF-8', $raw, Encode::FB_DEFAULT);
    my ($id, $an, $ae, $ad, $cn, $ce, $cd, $subject, $body) =
        split(/\0/, $decoded, 9);

    my ($stat_ok, $stat_raw) =
        run_git('diff-tree', '--no-commit-id', '--stat', '-r', '-m', '--root', $sha);
    my $stat = $stat_ok ? decode('UTF-8', $stat_raw, Encode::FB_DEFAULT) : '';

    my $diff = '';
    if($max_diff_bytes > 0) {
        my ($diff_ok, $diff_raw) =
            run_git('diff-tree', '--no-commit-id', '-p', '-m', '--root', $sha);
        if($diff_ok && length($diff_raw)) {
            if(length($diff_raw) > $max_diff_bytes) {
                $diff_raw = substr($diff_raw, 0, $max_diff_bytes);
                $diff = decode('UTF-8', $diff_raw, Encode::FB_DEFAULT)
                    . "\n[... diff truncated at $max_diff_bytes bytes ...]\n";
            }
            else {
                $diff = decode('UTF-8', $diff_raw, Encode::FB_DEFAULT);
            }
        }
    }

    $body =~ s/\s+\z/\n/ if defined($body);
    return {
        id      => $id      // $sha,
        short   => substr($id // $sha, 0, 10),
        author  => "$an <$ae>",
        adate   => $ad      // '',
        committer => "$cn <$ce>",
        cdate   => $cd      // '',
        subject => $subject // '(no commit message)',
        body    => $body    // '',
        stat    => $stat,
        diff    => $diff,
    };
}

sub format_commit_block {
    my ($c) = @_;
    my $out = "";
    $out .= "Commit:     $c->{id}\n";
    $out .= "Author:     $c->{author}\n";
    $out .= "AuthorDate: $c->{adate}\n" if length($c->{adate});
    if($c->{committer} ne $c->{author}) {
        $out .= "Committer:  $c->{committer}\n";
        $out .= "CommitDate: $c->{cdate}\n" if length($c->{cdate});
    }
    $out .= "URL:        $commit_url$c->{id}\n" if length($commit_url);
    $out .= "\n$c->{body}";
    $out .= "\n$c->{stat}" if length($c->{stat});
    $out .= "\n$c->{diff}" if length($c->{diff});
    return $out;
}

sub build_email {
    my ($subject, $body_text, $extra_headers) = @_;
    my $h_from = sanitize_header($mail_from);
    my $h_to   = sanitize_header($mail_to);
    my $h_subj = sanitize_header($subject);

    my $headers = "";
    $headers .= "From: $h_from\n";
    $headers .= "To: $h_to\n";
    $headers .= "Subject: $h_subj\n";
    $headers .= "MIME-Version: 1.0\n";
    $headers .= "Content-Type: text/plain; charset=UTF-8\n";
    $headers .= "Content-Transfer-Encoding: 8bit\n";
    $headers .= "Auto-Submitted: auto-generated\n";
    $headers .= "X-Git-Repo: " . sanitize_header($repo_name) . "\n";
    $headers .= "X-Git-Ref: " . sanitize_header($ref) . "\n";
    if(ref($extra_headers) eq 'ARRAY') {
        for my $h (@$extra_headers) {
            $headers .= "$h\n";
        }
    }
    return $headers . "\n" . encode('UTF-8', $body_text);
}

sub send_email {
    my ($raw_msg) = @_;
    if($dry_run) {
        print "--- EMAIL ---\n";
        binmode(STDOUT, ':raw');
        print $raw_msg;
        print "\n" if $raw_msg !~ /\n\z/;
        return 1;
    }
    open(my $mh, '|-', $sendmail, '-t', '-i', '-f', $mail_from)
        or die "git2email.pl: failed to execute $sendmail: $!\n";
    binmode($mh, ':raw');
    print {$mh} $raw_msg;
    close($mh)
        or die "git2email.pl: $sendmail failed with status $? ($!)\n";
    return 1;
}

# Acquire exclusive lock so overlapping cron runs do not race
my $lock_path = "$state_file.lock";
my $lock_dir  = dirname($lock_path);
if(!-d $lock_dir) {
    die "git2email.pl: state directory does not exist: $lock_dir\n";
}
open(my $lock_fh, '>', $lock_path)
    or die "git2email.pl: cannot open lockfile $lock_path: $!\n";
if(!flock($lock_fh, LOCK_EX | LOCK_NB)) {
    log_info("another instance is already running, exiting");
    exit 0;
}

# Optionally fetch updates from remote
if($do_fetch) {
    my ($ok, $out) = run_git('fetch', '--quiet', $remote);
    die "git2email.pl: git fetch $remote failed: $out\n" if !$ok;
}

# Resolve current tip of tracked ref
my ($rev_ok, $new_sha) = run_git('rev-parse', '--verify', "$ref^{commit}");
die "git2email.pl: cannot resolve ref '$ref' in '$repo'\n" if !$rev_ok;
$new_sha =~ s/^\s+|\s+$//g;
$new_sha = lc($new_sha);

# Read previous state (initialize safely on first run or --init)
my $old_sha = read_state($state_file);
if($init_only || !defined($old_sha)) {
    if(!$dry_run) {
        write_state($state_file, $new_sha);
    }
    log_info("initialized state for $ref at $new_sha (no email sent)");
    exit 0;
}

if($old_sha eq $new_sha) {
    log_info("no new commits on $ref ($new_sha)");
    exit 0;
}

# Check if old_sha is an ancestor of new_sha (normal push vs force-push)
my ($anc_ok) = run_git('merge-base', '--is-ancestor', $old_sha, $new_sha);
my $forced = !$anc_ok;

my @rev_args = ('rev-list', '--reverse');
push(@rev_args, '--max-count', $max_commits) if $max_commits > 0;
push(@rev_args, "$old_sha..$new_sha");

my ($list_ok, $list_out) = run_git(@rev_args);
if(!$list_ok) {
    # old_sha may have been garbage-collected after a force push; report tip only
    $forced = 1;
    @rev_args = ('rev-list', '--reverse', '--max-count', 1, $new_sha);
    ($list_ok, $list_out) = run_git(@rev_args);
    die "git2email.pl: git rev-list failed\n" if !$list_ok;
}

my @shas = grep { /^[0-9a-f]{40,64}$/i } split(/\r?\n/, $list_out);
if(!@shas) {
    # e.g. branch was rewound to an earlier commit
    if($forced) {
        my $short_old = substr($old_sha, 0, 10);
        my $short_new = substr($new_sha, 0, 10);
        my $subject = "[$repo_name] $ref rewound ($short_old -> $short_new)";
        my $body = "Repository: $repo_name\n"
                 . "Ref:        $ref (forced update / rewind)\n"
                 . "Previous:   $old_sha\n"
                 . "Current:    $new_sha\n";
        send_email(build_email($subject, $body));
    }
    write_state($state_file, $new_sha) if !$dry_run;
    exit 0;
}

my $total_commits = scalar(@shas);
my ($cnt_ok, $cnt_out) = run_git('rev-list', '--count', "$old_sha..$new_sha");
my $actual_total = ($cnt_ok && $cnt_out =~ /^(\d+)/) ? int($1) : $total_commits;
my $truncated_commits = ($actual_total > $total_commits)
    ? ($actual_total - $total_commits) : 0;

my @commits = map { get_commit_info($_) } @shas;
my $short_ref = $ref;
$short_ref =~ s{^refs/(?:heads|remotes/[^/]+)/}{};

if($per_commit) {
    for my $c (@commits) {
        my $subject = "[$repo_name] $c->{short}: $c->{subject}";
        my $body = "Repository: $repo_name\n"
                 . "Branch:     $short_ref" . ($forced ? " (forced update)" : "") . "\n"
                 . format_commit_block($c);
        my $msg = build_email($subject, $body,
                              ["X-Git-Commit: " . sanitize_header($c->{id})]);
        send_email($msg);
    }
    log_info("sent " . scalar(@commits) . " commit email(s)");
}
else {
    my $subject;
    if(@commits == 1 && !$truncated_commits) {
        $subject = "[$repo_name] $commits[0]->{short}: $commits[0]->{subject}";
    }
    else {
        my $first = $commits[0]->{short};
        my $last  = $commits[-1]->{short};
        $subject = "[$repo_name] $actual_total new commits on $short_ref ($first..$last)";
    }

    my $body = "Repository: $repo_name\n";
    $body .= "Branch:     $short_ref" . ($forced ? " (forced update)" : "") . "\n";
    $body .= "Range:      " . substr($old_sha, 0, 10) . ".." . substr($new_sha, 0, 10) . "\n";
    $body .= "Commits:    $actual_total\n";
    if($truncated_commits) {
        $body .= "Note:       Showing $total_commits of $actual_total commits "
               . "(--max-commits=$max_commits)\n";
    }

    if(@commits > 1) {
        $body .= "\nSummary:\n";
        for my $c (@commits) {
            $body .= "  $c->{short}  $c->{subject}\n";
        }
    }

    for my $c (@commits) {
        $body .= "\n" . ('=' x 72) . "\n";
        $body .= format_commit_block($c);
    }

    my $msg = build_email($subject, $body, [
        "X-Git-Oldrev: " . sanitize_header($old_sha),
        "X-Git-Newrev: " . sanitize_header($new_sha),
    ]);
    send_email($msg);
    log_info("sent digest email with $total_commits commit(s)");
}

# Only advance state after sendmail succeeds
if(!$dry_run) {
    write_state($state_file, $new_sha);
}
exit 0;
