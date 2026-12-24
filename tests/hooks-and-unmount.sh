#!/bin/bash
# Verify that a backup hook can wait for its background jobs, and that the
# device is unmounted, also if the output is a broken pipe.
set -euo pipefail

test_dir=$(cd -- "$(dirname -- "$0")" && pwd)
if [[ "${1-}" != --inside-mount-namespace ]]; then
    exec timeout 60s unshare -Ur -m --propagation private \
        bash "$test_dir/hooks-and-unmount.sh" --inside-mount-namespace "$@"
fi
shift
program="${1:-"$test_dir/../backup2l"}"
fixture=$(mktemp -d)
device="$fixture/device"
failures=0

cleanup () {
    if mountpoint -q "$device"; then /usr/bin/umount "$device"; fi
    rm -rf -- "$fixture"
}
trap cleanup EXIT

fail () {
    printf 'FAILED: %s\n' "$1" >&2
    if [[ -f "$fixture/log" ]]; then sed 's/^/    /' "$fixture/log" >&2; fi
    if mountpoint -q "$device"; then /usr/bin/umount "$device"; fi
    failures=$((failures + 1))
}

export BACKUP2L_FIXTURE="$fixture"
export PATH="$fixture/bin:$PATH"
mkdir -p "$fixture/bin" "$fixture/source" "$device"
printf 'backup content\n' > "$fixture/source/file"

# If there is a reader, stop it as soon as the device is mounted.
cat > "$fixture/bin/mount" <<'MOUNT'
#!/bin/bash
set -e
/usr/bin/mount -t tmpfs -o size=1m tmpfs "$1"
mkdir "$1/backup"
touch "$BACKUP2L_FIXTURE/mounted"
if [[ -n "${READER-}" ]]; then
    kill -KILL "$READER"
    while [[ "$(ps -o stat= -p "$READER")" == [!Z]* ]]; do sleep 0.02; done
fi
MOUNT
chmod +x "$fixture/bin/mount"

cat > "$fixture/backup2l.conf" <<'CONFIG'
FOR_VERSION=1.5
VOLNAME=test
SRCLIST=("$BACKUP2L_FIXTURE/source")
SKIPCOND=(-name '*.nobackup')
BACKUP_DIR="$BACKUP2L_FIXTURE/device/backup"
BACKUP_DEV="$BACKUP2L_FIXTURE/device"
MAX_LEVEL=2
MAX_PER_LEVEL=8
MAX_FULL=2
GENERATIONS=1
CREATE_CHECK_FILE=0
CREATE_DRIVER=DRIVER_TAR_GZ
PRE_BACKUP () { sleep 0.1 & wait; echo "pre-backup done"; }
POST_BACKUP () { sleep 0.1 & wait; echo "post-backup done"; }
AUTORUN=0
TIME_ZONE="UTC"
CONFIG

# Repeat the run, because a pin that is released too late is a race.
for _ in 1 2 3 4 5; do
    status=0
    timeout --foreground -k 1s 8s bash "$program" -c "$fixture/backup2l.conf" --backup \
        > "$fixture/log" 2>&1 < /dev/null || status=$?
    if [[ $status -ne 0 ]]; then fail "backup with waiting hooks: exit status $status"; break; fi
    grep -Fq "post-backup done" "$fixture/log" || fail "POST_BACKUP has not finished"
    if mountpoint -q "$device"; then fail "device is still mounted after a backup"; break; fi
done

rm -f "$fixture/mounted"
exec {output}> >(exec sleep 60)
export READER=$!
status=0
bash "$program" -c "$fixture/backup2l.conf" --get-summary >&"$output" 2> "$fixture/log" || status=$?
exec {output}>&-
unset READER
[[ -e "$fixture/mounted" ]] || fail "device has not been mounted"
[[ $status -eq 141 ]] || fail "exit status with a broken pipe is $status instead of 141"
if mountpoint -q "$device"; then fail "device is still mounted after a broken pipe"; fi

if [[ $failures -ne 0 ]]; then exit 1; fi
echo "Hooks can wait, and the device is always unmounted."
