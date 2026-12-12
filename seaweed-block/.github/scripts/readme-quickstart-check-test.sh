#!/usr/bin/env bash
# Tests readme-quickstart-check.sh without a network, nvme or sudo: the
# README extraction and substitution, the parsing of what mini prints, and
# the refusal on a busy port.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
readme="$here/../../README.md"
READMEQS_LIB=1 source "$here/readme-quickstart-check.sh"

fails=0
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
check() { # check NAME GOT WANT
	if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: got [%s] want [%s]\n' "$1" "$2" "$3"; fails=$((fails + 1)); fi
}

# The README's block: starts with TAG=, ends with mini, names its weed path.
quickstart_block "$readme" >"$t/block"
check "block starts with TAG=" "$(head -1 "$t/block" | cut -c1-4)" "TAG="
check "block ends with mini" "$(tail -1 "$t/block" | grep -c 'sw-block mini --dir ./swb-mini --weed /path/to/weed')" "1"
check "readme tag looks like a release" "$(readme_tag "$t/block" | grep -cE '^v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?$')" "1"

# Substitution: only TAG and /path/to/weed change.
substitute "$t/block" v9.9.9 /opt/x/weed >"$t/run"
check "substituted tag" "$(readme_tag "$t/run")" "v9.9.9"
check "substituted weed" "$(grep -c -- '--weed /opt/x/weed$' "$t/run")" "1"
check "nothing else changed" "$(diff <(sed -e '1d' -e '$d' "$t/block") <(sed -e '1d' -e '$d' "$t/run") >/dev/null && echo same)" "same"
printf 'TAG=v1\n./sw-block mini --weed /path/to/weed --bin /path/to/bin\n' >"$t/extra"
check "another placeholder is refused" "$(substitute "$t/extra" v1 /w >/dev/null 2>&1 && echo ran || echo refused)" "refused"

# A README with CRLF line ends gives the same block, without CRs.
sed 's/$/\r/' "$readme" >"$t/crlf.md"
check "CRLF README, same block" "$(quickstart_block "$t/crlf.md" | cmp -s - "$t/block" && echo same)" "same"

# A README without the section gives no block.
printf '# x\n\n## Other\n\n```bash\necho no\n```\n' >"$t/noqs.md"
check "no section, no block" "$(quickstart_block "$t/noqs.md" | wc -c | tr -d ' ')" "0"
# Only the first bash block of the section, and not one from a later section.
printf '## Quick start, explained\n\ntext\n\n```bash\nTAG=v1\necho a\n```\n\n```bash\necho b\n```\n## Next\n```bash\necho c\n```\n' >"$t/two.md"
check "first block of the section only" "$(quickstart_block "$t/two.md" | tr '\n' ' ')" "TAG=v1 echo a "

# What mini prints (cmd/sw-block/mini.go miniNextSteps), with a quoted NQN.
cat >"$t/mini.out" <<'EOF'
+ /w/weed mini -dir /w/swb-mini/weed
sw-block mini: running (walstore-chunk on weed mini). Ctrl-C stops everything it started. Logs: /w/swb-mini/*.log
sw-block mini: trial setup: one host, loopback, no authentication.

Attach v1 (mini does not do this for you):
  sudo nvme connect -t tcp -a 127.0.0.1 -s 4420 -n 'nqn.2024-01.io.seaweedfs:v1 x' --ctrl-loss-tmo=180 --reconnect-delay=2
Before stopping mini: unmount anything on v1, then
  sudo nvme disconnect -n 'nqn.2024-01.io.seaweedfs:v1 x'
(else a mounted filesystem sits on a stopped target while the kernel retries for 3 minutes)

Status:
  curl -s 'http://127.0.0.1:9203/status?volume=v1'

Check the volume:
  /w/sw-block ops workspace show --master 127.0.0.1:9180 --volume v1
  /w/sw-block ops chunk snapshots --master 127.0.0.1:9180 --volume v1 --chunk-filer 127.0.0.1:18888

Snapshot (mini takes no scheduled snapshot):
  /w/sw-block ops chunk snapshot --volume v1 --name first --status-addr 127.0.0.1:9203

SeaweedFS itself: /w/weed shell -master=127.0.0.1:9333
EOF
check "connect" "$(printed_after "$t/mini.out" "Attach v1")" "sudo nvme connect -t tcp -a 127.0.0.1 -s 4420 -n 'nqn.2024-01.io.seaweedfs:v1 x' --ctrl-loss-tmo=180 --reconnect-delay=2"
check "disconnect" "$(printed_after "$t/mini.out" "Before stopping mini")" "sudo nvme disconnect -n 'nqn.2024-01.io.seaweedfs:v1 x'"
check "status" "$(printed_after "$t/mini.out" "Status:")" "curl -s 'http://127.0.0.1:9203/status?volume=v1'"
check "two checks" "$(printed_section "$t/mini.out" "Check the volume:" | wc -l | tr -d ' ')" "2"
check "snapshot" "$(printed_after "$t/mini.out" "Snapshot (mini takes no scheduled snapshot)")" "/w/sw-block ops chunk snapshot --volume v1 --name first --status-addr 127.0.0.1:9203"
check "a missing header prints nothing" "$(printed_after "$t/mini.out" "Restore:")" ""
nqn=$(sed -n "s/^sudo nvme disconnect -n '\{0,1\}\([^']*\)'\{0,1\}$/\1/p" <<<"$(printed_after "$t/mini.out" "Before stopping mini")")
check "nqn from the quoted disconnect" "$nqn" "nqn.2024-01.io.seaweedfs:v1 x"

# Controllers of an NQN, which of them is the loopback attachment, and its
# namespace: the multipath head, never a hidden path node or another
# subsystem's namespace.
sys=$t/sys
mkdir -p "$sys/class/nvme" "$sys/devices/subsys1" "$sys/devices/subsys0" "$sys/devices/ctl"
for c in nvme0 nvme1 nvme2; do mkdir -p "$sys/devices/ctl/$c"; ln -s "../../devices/ctl/$c" "$sys/class/nvme/$c"; done
echo nqn.other >"$sys/devices/ctl/nvme0/subsysnqn"
echo nqn.v1 >"$sys/devices/ctl/nvme1/subsysnqn"
echo tcp >"$sys/devices/ctl/nvme1/transport"
echo "traddr=127.0.0.1,trsvcid=4420,src_addr=127.0.0.1" >"$sys/devices/ctl/nvme1/address"
echo nqn.v1 >"$sys/devices/ctl/nvme2/subsysnqn"
echo tcp >"$sys/devices/ctl/nvme2/transport"
echo "traddr=10.0.0.5,trsvcid=4420" >"$sys/devices/ctl/nvme2/address"
check "controllers of the NQN" "$(controllers_for_nqn "$sys" nqn.v1 | tr '\n' ' ')" "nvme1 nvme2 "
check "loopback controller is ours" "$(ctrl_is_ours "$sys" nvme1 4420 && echo ours)" "ours"
check "another target is not ours" "$(ctrl_is_ours "$sys" nvme2 4420 || echo other)" "other"
check "another port is not ours" "$(ctrl_is_ours "$sys" nvme1 4421 || echo other)" "other"
ln -s ../ctl/nvme1 "$sys/devices/subsys1/nvme1"
mkdir -p "$sys/block/nvme0n1" "$sys/block/nvme1c1n1" "$sys/block/nvme1n1"
ln -s ../../devices/subsys0 "$sys/block/nvme0n1/device"
ln -s ../../devices/ctl/nvme1 "$sys/block/nvme1c1n1/device"
ln -s ../../devices/subsys1 "$sys/block/nvme1n1/device"
check "device is the head holding our controller" "$(device_for_ctrl "$sys" nvme1)" "/dev/nvme1n1"
check "no device through another controller" "$(device_for_ctrl "$sys" nvme2 || echo none)" "none"
rm "$sys/block/nvme1n1/device"
ln -s ../../devices/ctl/nvme1 "$sys/block/nvme1n1/device"
check "without multipath: the controller's own namespace" "$(device_for_ctrl "$sys" nvme1)" "/dev/nvme1n1"
rm -r "$sys/block/nvme1n1"
check "a path node alone is no device" "$(device_for_ctrl "$sys" nvme1 || echo none)" "none"

# The revision --version prints, whole; the snapshot list and the status,
# as JSON.
check "revision" "$(printf 'x\nblockvolume revision=2b1204e4a1ddc891604d50fbc4205e5cd0c47ad0 modified=false\n' | revision_of)" "2b1204e4a1ddc891604d50fbc4205e5cd0c47ad0"
check "short revision is none" "$(printf 'blockvolume revision=2b1204e4a\n' | revision_of)" ""
if command -v python3 >/dev/null; then
	check "snapshot listed by exact name" "$(echo '[{"name":"first","root":"ab"}]' | snapshot_listed first && echo yes)" "yes"
	check "a longer name is not it" "$(echo '[{"name":"first-2"}]' | snapshot_listed first || echo no)" "no"
	check "an error text is not a list" "$(echo 'error: first not found' | snapshot_listed first 2>/dev/null || echo no)" "no"
	check "status of v1" "$(echo '{"VolumeID":"v1","Healthy":true}' | status_names v1 && echo yes)" "yes"
	check "status of another volume" "$(echo '{"VolumeID":"v2"}' | status_names v1 || echo no)" "no"
	check "an error page is no status" "$(echo '404 page not found' | status_names v1 2>/dev/null || echo no)" "no"
else
	printf 'skip JSON checks: needs python3\n'
fi

# The tag's commit: the peeled line of an annotated tag, else its own.
printf '8c7295073662f85f2f04771c46bb099f36833c15\trefs/tags/seaweed-block/v1.1.2\n2b1204e4a1ddc891604d50fbc4205e5cd0c47ad0\trefs/tags/seaweed-block/v1.1.2^{}\n' >"$t/lsr"
check "annotated tag: the peeled commit" "$(tag_commit <"$t/lsr")" "2b1204e4a1ddc891604d50fbc4205e5cd0c47ad0"
check "lightweight tag: its own" "$(head -1 "$t/lsr" | tag_commit)" "8c7295073662f85f2f04771c46bb099f36833c15"

# The check refuses to start while one of its ports listens, before it
# creates anything but the report directory.
# READMEQS_TEST_NO_LISTENER=1 skips it where no listener may be opened.
if [ "${READMEQS_TEST_NO_LISTENER:-0}" != 1 ] && command -v ss >/dev/null && command -v python3 >/dev/null; then
	python3 -c 'import socket,sys,time; s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(); print(s.getsockname()[1], flush=True); time.sleep(30)' >"$t/port" &
	lp=$!
	trap 'kill "$lp" 2>/dev/null; wait "$lp" 2>/dev/null; rm -rf "$t"' EXIT
	for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$t/port" ] && break; sleep 0.2; done
	port=$(cat "$t/port")
	QS_PORTS="$port" bash "$here/readme-quickstart-check.sh" --tag v1 --readme "$readme" --out "$t/out" --weed /bin/true >/dev/null 2>"$t/refused"
	check "busy port refused (exit 3)" "$?" "3"
	check "refusal names the port" "$(grep -c "ports listening: \[$port \]" "$t/refused")" "1"
	check "no report on a refusal" "$([ -e "$t/out/REPORT.md" ] && echo report || echo none)" "none"
	kill "$lp" 2>/dev/null
	wait "$lp" 2>/dev/null
	trap 'rm -rf "$t"' EXIT
else
	printf 'skip busy-port refusal: needs ss and python3 (and a listener allowed)\n'
fi

# A listener table that cannot be read refuses the start: never an empty
# answer (an ss that fails, first in PATH).
mkdir -p "$t/badbin"
printf '#!/bin/sh\necho "ss: netlink failure" >&2\nexit 2\n' >"$t/badbin/ss"
chmod +x "$t/badbin/ss"
check "listening fails when ss fails" "$(PATH="$t/badbin:$PATH" listening 4420 >/dev/null; echo $?)" "2"
PATH="$t/badbin:$PATH" bash "$here/readme-quickstart-check.sh" --tag v1 --readme "$readme" --out "$t/out-ss" --weed /bin/true >/dev/null 2>"$t/ss-refused"
check "ss failure refused (exit 3)" "$?" "3"
check "refusal names ss" "$(grep -c 'cannot read the listener table' "$t/ss-refused")" "1"

# Missing arguments: usage, exit 2.
bash "$here/readme-quickstart-check.sh" --tag v1 >/dev/null 2>&1
check "usage on missing arguments (exit 2)" "$?" "2"

[ "$fails" = 0 ] && printf 'PASS\n' || { printf 'FAIL: %d\n' "$fails"; exit 1; }
