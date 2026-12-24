#!/bin/bash
# Regression test for errors while the source inventory is collected: ordinary
# errors must not prevent a backup, an unusable list must stop it before old
# backups are removed. Run as an ordinary user, root can read every directory.
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "This test has to be run as an ordinary user." >&2
    exit 1
fi

test_dir=$(cd -- "$(dirname -- "$0")" && pwd)
program="${1:-"$test_dir/../backup2l"}"
fixture=$(mktemp -d)
failures=0
cleanup () {
    chmod -R u+rwx -- "$fixture"
    rm -rf -- "$fixture"
}
trap cleanup EXIT

fail () {
    printf 'FAILED: %s: %s\n' "$case_name" "$1" >&2
    failures=$((failures + 1))
}

new_case () {
    case_name=$1
    work="$fixture/$case_name"
    source_dir="$work/source"
    volume="$work/volume"
    mkdir -p "$source_dir" "$volume" "$work/bin"
    printf 'control\n' > "$source_dir/control.txt"
    sources="\"$source_dir\""
    skip="-name '*.nobackup'"
}

run () {
    cat > "$work/backup2l.conf" <<CONFIG
FOR_VERSION=1.5
VOLNAME=test
SRCLIST=($sources)
SKIPCOND=($skip)
BACKUP_DIR="$volume"
MAX_LEVEL=2
MAX_PER_LEVEL=8
MAX_FULL=1
GENERATIONS=1
CREATE_CHECK_FILE=0
CREATE_DRIVER=DRIVER_TAR_GZ
PRE_BACKUP () { :; }
POST_BACKUP () { echo "post-backup hook"; }
AUTORUN=0
TIME_ZONE="UTC"
CONFIG
    status=0
    PATH="$work/bin:$PATH" bash "$program" -c "$work/backup2l.conf" "$@" > "$work/log" 2>&1 || status=$?
}

expect_status () { [[ $status -eq $1 ]] || fail "exit status is $status instead of $1"; }
expect_log () { grep -Fq -- "$1" "$work/log" || fail "no message '$1'"; }
expect_no_log () { ! grep -Fq -- "$1" "$work/log" || fail "unexpected message '$1'"; }
expect_members () {
    if [[ ! -f "$volume/test.1.tar.gz" ]]; then fail "no archive"; return; fi
    tar -tzf "$volume/test.1.tar.gz" | sed "s#^${source_dir#/}/##" | sort > "$work/members"
    printf '%s\n' "$@" | sort | diff - "$work/members" >&2 || fail "wrong archive members"
}


# Ordinary errors: make the backup, warn and return 1.
new_case unreadable-directory
mkdir "$source_dir/private"
chmod 000 "$source_dir/private"
run --backup 0
expect_status 1
expect_log "$source_dir/private"
expect_log "WARNING:"
expect_members control.txt
run --estimate 0
expect_status 1
expect_log "Estimating"

new_case missing-source
sources="\"$source_dir\" \"$work/missing\""
run --backup 0
expect_status 1
expect_log "$work/missing"
expect_members control.txt

# The directory disappears after its parent has been read.
new_case vanished-directory
mkdir "$source_dir/vanishing"
skip="-name vanishing -exec rmdir {} ';' -a -false"
run --backup 0
expect_status 1
expect_log "$source_dir/vanishing"
expect_members control.txt


# Paths with a newline: leave out only these.
new_case newline-path
printf 'x\n' > "$source_dir/bad"$'\n'"file"
mkdir "$source_dir/bad"$'\n'"dir"
printf 'x\n' > "$source_dir/bad"$'\n'"dir/below"
printf 'x\n' > "$source_dir/z.txt"
run --backup 0
expect_status 1
expect_log "bad\\nfile"
expect_log "bad\\ndir"
expect_members control.txt z.txt

new_case skipped-newline-path
printf 'x\n' > "$source_dir/bad"$'\n'"file.nobackup"
printf 'x\n' > "$source_dir/good.nobackup"
run --backup 0
expect_status 0
expect_members control.txt
[[ $(gzip -dc "$volume/test.1.skipped.gz" | wc -l) -eq 1 ]] || fail "wrong list of skipped files"


# Unusable list: keep the old backup, return 1 and run POST_BACKUP.
expect_abort () {
    expect_status 1
    expect_log "ERROR:"
    expect_log "post-backup hook"
    expect_no_log "removing <"
    [[ ! -e "$volume/test.2.list.gz" ]] || fail "a second backup exists"
    expect_members control.txt
}

new_case empty-list
run --backup 0
expect_status 0
sources="\"$work/missing\""
run --backup 0
expect_abort

new_case sort-failure
run --backup 0
expect_status 0
printf '#!/bin/bash\n/usr/bin/sort "$@" | head -n 1\nexit 2\n' > "$work/bin/sort"
chmod +x "$work/bin/sort"
run --backup 0
expect_abort

# The inventory is complete, but find was killed.
new_case find-killed
run --backup 0
expect_status 0
printf '#!/bin/bash\n/usr/bin/find "$@"\nkill -KILL $$\n' > "$work/bin/find"
chmod +x "$work/bin/find"
run --backup 0
expect_abort

if [[ $failures -ne 0 ]]; then exit 1; fi
echo "All inventory error cases passed."
