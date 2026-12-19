#!/bin/bash
# CI only: set each tracked file's mtime to its last commit time, so a .build restored from the cache stays
# incremental. A fresh checkout stamps every file "now", and the Swift driver then recompiles every module even
# though the cache holds their objects; with commit times, only files changed since the cached build differ.
# Needs the full history (actions/checkout with fetch-depth: 0).
set -euo pipefail
cd "$(dirname "$0")/.."

git log --pretty=format:'@%ct' --name-only --no-renames HEAD | perl -e '
    my %seen; my $t;
    while (<STDIN>) {
        chomp;
        if (/^@(\d+)$/) { $t = $1; next; }
        next if $_ eq "" || $seen{$_}++;
        utime($t, $t, $_) if -f $_;
    }
'
