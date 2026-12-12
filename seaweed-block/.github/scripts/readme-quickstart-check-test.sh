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

# The device of v1: the namespace head, not a hidden path node, and not
# another subsystem's namespace.
mkdir -p "$t/sys/block/nvme0n1/device" "$t/sys/block/nvme1c1n1/device" "$t/sys/block/nvme1n1/device"
echo nqn.other >"$t/sys/block/nvme0n1/device/subsysnqn"
echo nqn.v1 >"$t/sys/block/nvme1c1n1/device/subsysnqn"
echo nqn.v1 >"$t/sys/block/nvme1n1/device/subsysnqn"
check "device is the namespace head" "$(device_for_nqn "$t/sys" nqn.v1)" "/dev/nvme1n1"
rm -r "$t/sys/block/nvme1n1"
check "a path node alone is no device" "$(device_for_nqn "$t/sys" nqn.v1 || echo none)" "none"

# The tag's commit: the peeled line of an annotated tag, else its own.
printf '8c7295073662f85f2f04771c46bb099f36833c15\trefs/tags/seaweed-block/v1.1.2\n2b1204e4a1ddc891604d50fbc4205e5cd0c47ad0\trefs/tags/seaweed-block/v1.1.2^{}\n' >"$t/lsr"
check "annotated tag: the peeled commit" "$(tag_commit <"$t/lsr")" "2b1204e4a1ddc891604d50fbc4205e5cd0c47ad0"
check "lightweight tag: its own" "$(head -1 "$t/lsr" | tag_commit)" "8c7295073662f85f2f04771c46bb099f36833c15"

# The check refuses to start while one of its ports listens, before it
# creates anything but the report directory.
if command -v ss >/dev/null && command -v python3 >/dev/null; then
	python3 -c 'import socket,sys,time; s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(); print(s.getsockname()[1], flush=True); time.sleep(30)' >"$t/port" &
	lp=$!
	for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$t/port" ] && break; sleep 0.2; done
	port=$(cat "$t/port")
	QS_PORTS="$port" bash "$here/readme-quickstart-check.sh" --tag v1 --readme "$readme" --out "$t/out" --weed /bin/true >/dev/null 2>"$t/refused"
	check "busy port refused (exit 3)" "$?" "3"
	check "refusal names the port" "$(grep -c "ports listening: \[$port \]" "$t/refused")" "1"
	check "no report on a refusal" "$([ -e "$t/out/REPORT.md" ] && echo report || echo none)" "none"
	kill "$lp" 2>/dev/null
else
	printf 'skip busy-port refusal: needs ss and python3\n'
fi

# Missing arguments: usage, exit 2.
bash "$here/readme-quickstart-check.sh" --tag v1 >/dev/null 2>&1
check "usage on missing arguments (exit 2)" "$?" "2"

[ "$fails" = 0 ] && printf 'PASS\n' || { printf 'FAIL: %d\n' "$fails"; exit 1; }
