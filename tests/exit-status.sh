#!/bin/bash
# Regression test for the exit status of a backup: 0 only if the archive set is
# complete, 1 if a step in creating or moving it has failed. The case with a full
# disk uses a small tmpfs in a private mount namespace.
set -euo pipefail

test_dir=$(cd -- "$(dirname -- "$0")" && pwd)
if [[ "${1-}" != --inside-mount-namespace ]]; then
    exec timeout 120s unshare -Ur -m --propagation private \
        bash "$test_dir/exit-status.sh" --inside-mount-namespace "$@"
fi
shift
program="${1:-"$test_dir/../backup2l"}"
fixture=$(mktemp -d)
failures=0
cleanup () {
    if mountpoint -q "$fixture/full-disk/volume"; then umount "$fixture/full-disk/volume"; fi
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
}

run () {
    cat > "$work/backup2l.conf" <<CONFIG
FOR_VERSION=1.5
VOLNAME=test
SRCLIST=("$source_dir")
SKIPCOND=(-name '*.nobackup')
BACKUP_DIR="$volume"
MAX_LEVEL=2
MAX_PER_LEVEL=8
MAX_FULL=1
GENERATIONS=1
CREATE_CHECK_FILE=1
CREATE_DRIVER=${driver:-DRIVER_TAR_GZ}
USER_DRIVER_LIST="DRIVER_NO_FILE"
DRIVER_NO_FILE () {
    case \$1 in
        -test) echo ok;;
        -suffix) ;;
        -create) echo "driver message"; return ${driver_status:-0};;
    esac
}
PRE_BACKUP () { :; }
POST_BACKUP () { :; }
AUTORUN=0
TIME_ZONE="UTC"
CONFIG
    status=0
    PATH="$work/bin:$PATH" bash "$program" -c "$work/backup2l.conf" "$@" < /dev/null > "$work/log" 2>&1 || status=$?
}

expect_status () {
    if [[ $status -ne $1 ]]; then
        fail "exit status is $status instead of $1"
        sed 's/^/    /' "$work/log" >&2
    fi
}

# Replace a tool by a script that fails if its arguments start with a string.
break_tool () {
    cat > "$work/bin/$1" <<TOOL
#!/bin/bash
if [[ "\$*" == "$2"* ]]; then echo "$1: simulated failure" >&2; exit 2; fi
exec $(type -P "$1") "\$@"
TOOL
    chmod +x "$work/bin/$1"
}


# Complete backups.
new_case complete
run --backup 0
expect_status 0
printf 'new\n' > "$source_dir/new.txt"
run --backup 1
expect_status 0
run --backup 1      # no new files
expect_status 0

# tar prints special characters as escape sequences.
new_case special-names
for name in $'tab\there' $'Icon\r' $'bell\a\b\f\v' $'octal\001\177' 'back\slash' $'back\\\ttab' \
            'end\' 'question?' 'bl ank' $'\303\246\303\270'; do
    printf 'x\n' > "$source_dir/$name"
done
run --backup 0
expect_status 0
LC_ALL=C run --backup 0
expect_status 0

# tar does not archive sockets.
make_socket () {
    python3 -c 'import os, socket, sys; os.chdir(sys.argv[1]); socket.socket(socket.AF_UNIX).bind(sys.argv[2])' \
        "$source_dir" "$1"
}
new_case socket
make_socket 'my socket'
make_socket $'tab\tsocket'
run --backup 0
expect_status 0

# The socket disappears after tar has skipped it.
new_case vanishing-socket
make_socket socket
cat > "$work/bin/tar" <<TOOL
#!/bin/bash
$(type -P tar) "\$@"
status=\$?
rm -f "$source_dir/socket"
exit \$status
TOOL
chmod +x "$work/bin/tar"
run --backup 0
expect_status 0
[[ ! -e "$source_dir/socket" ]] || fail "the socket still exists"

# If it disappears earlier, tar fails to read it like any other vanished file.
new_case vanished-socket
make_socket socket
cat > "$work/bin/tar" <<TOOL
#!/bin/bash
rm -f "$source_dir/socket"
exec $(type -P tar) "\$@"
TOOL
chmod +x "$work/bin/tar"
run --backup 0
expect_status 1
grep -q 'socket: Cannot stat' "$work/log" || fail "tar has not reported the socket"


# Failed steps.
new_case full-disk
mount -t tmpfs -o size=2m tmpfs "$volume"
run --backup 0
expect_status 0
head -c 4000000 /dev/urandom > "$source_dir/large"
run --backup 0
expect_status 1

# No space at all, not even for the file lists.
rm "$source_dir/large"
rm -f "$volume"/*
head -c 4000000 /dev/zero > "$volume/filler" 2>/dev/null || :
run --backup 0
[[ $status -ne 0 ]] || fail "exit status is 0 without any space"
umount "$volume"

# The last file is truncated, but its name is still listed.
new_case truncated-archive
head -c 100000 /dev/urandom > "$source_dir/z-last"
cat > "$work/bin/tar" <<TOOL
#!/bin/bash
if [[ "\$1" != czf ]]; then exec $(type -P tar) "\$@"; fi
$(type -P tar) "\$@" && truncate -s 50000 "\$2"
TOOL
chmod +x "$work/bin/tar"
run --backup 0
expect_status 1

new_case archive-tool-fails
break_tool tar 'tzf '
run --backup 0
expect_status 1

new_case driver-without-file
driver=DRIVER_NO_FILE
run --backup 0
expect_status 0
driver_status=1 run --backup 0      # "grep -v" without any output
expect_status 0
driver_status=2 run --backup 0
expect_status 1
driver=

new_case missing-file
cat > "$work/bin/tar" <<TOOL
#!/bin/bash
if [[ "\$1" == tzf ]]; then exec $(type -P tar) "\$@" --exclude=control.txt; fi
exec $(type -P tar) "\$@"
TOOL
chmod +x "$work/bin/tar"
run --backup 0
expect_status 1

# A socket must not hide a missing file, even if both names look the same in the TOC check.
new_case missing-file-and-socket
make_socket $'control\ttxt'
printf 'x\n' > "$source_dir/control"$'\r'"txt"
cat > "$work/bin/tar" <<TOOL
#!/bin/bash
if [[ "\$1" == tzf ]]; then $(type -P tar) "\$@" | grep -v 'control.rtxt'; exit; fi
exec $(type -P tar) "\$@"
TOOL
chmod +x "$work/bin/tar"
run --backup 0
expect_status 1

# A socket takes the place of a file while the archive is created.
new_case file-becomes-socket
cat > "$work/bin/tar" <<TOOL
#!/bin/bash
if [[ "\$1" == czf ]]; then
    rm "$source_dir/control.txt"
    python3 -c 'import os, socket; os.chdir("$source_dir"); socket.socket(socket.AF_UNIX).bind("control.txt")'
fi
exec $(type -P tar) "\$@"
TOOL
chmod +x "$work/bin/tar"
run --backup 0
expect_status 1

for suffix in skipped.gz new.gz obsolete.gz error.gz tar.gz list.gz check; do
    new_case "move-$suffix"
    break_tool mv "TMP.test.$suffix "
    run --backup 0
    expect_status 1
done

new_case compress-lists
break_tool gzip '-9 '
run --backup 0
expect_status 1

new_case checksums
break_tool md5sum ''
run --backup 0
expect_status 1

if [[ $failures -ne 0 ]]; then exit 1; fi
echo "All exit status cases passed."
