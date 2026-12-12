#!/usr/bin/env bash
# readme-quickstart-check.sh runs the README's "Quick start, explained" on
# this host as a user would, from the download to the cleanup, and writes a
# report: date, host, release, commit, every command with its output and a
# verdict. Any mismatch between what the README says and what happens is red.
#
# The bash block is read from the README at run time and run line by line;
# only the TAG value and /path/to/weed are substituted. mini runs in the
# background; the script then runs what mini printed (nvme connect, status,
# checks, snapshot) and stops in the README's order: disconnect, then Ctrl-C.
#
# usage: readme-quickstart-check.sh --tag vX.Y.Z --readme PATH --out DIR
#            (--weed PATH | --weed-url URL --weed-sha256 HEX)
#            [--expect-commit SHA] [--keep]
#
# mini uses its default ports, as the README runs it (no --port-shift). The
# check refuses to start if any of them listens or a CI runner job is active
# on the host, and is red if any listens at its end.
#
# Needs nvme-cli, curl, ss, sha256sum, passwordless sudo (connect,
# disconnect, nvme list, the device's read and write), Linux.
# Exit 0 only if every step is green.
set -uo pipefail

TAG="" README="" OUT="" WEED="" WEED_URL="" WEED_SHA="" EXPECT_COMMIT="" KEEP=0
QS_REPO_URL="${QS_REPO_URL:-https://github.com/seaweedfs/seaweedfs}"
QS_START_WAIT="${QS_START_WAIT:-180}"
QS_STOP_WAIT="${QS_STOP_WAIT:-60}"
# mini's default ports (cmd/sw-block/mini.go defaultMiniPorts).
QS_PORTS="${QS_PORTS:-4420 8888 18888 9180 9201 9202 9203 9333 19333 9340 19340 12535 22535}"

RED=0 MINI_PID="" CONNECTED_NQN="" V1_NQN="" WORK=""

# --- report ---------------------------------------------------------------

note() { printf '%s\n' "$*" >>"$OUT/REPORT.md"; }
green() { note "- GREEN $*"; }
red() { RED=1; note "- **RED** $*"; printf 'RED: %s\n' "$*" >&2; }

# step NAME CMD...: runs CMD, keeps its output in steps/NAME.out, records the
# command, its exit code and the time it ran.
step() {
	local name=$1
	shift
	local f="$OUT/steps/$name.out"
	note ""
	note "### $name ($(date -u +%H:%M:%SZ))"
	note '```'
	note "\$ $*"
	"$@" >"$f" 2>&1
	local rc=$?
	sed -e 's/^/  /' "$f" | head -c 4000 >>"$OUT/REPORT.md"
	note '```'
	note "exit $rc"
	return $rc
}

# --- README extraction ----------------------------------------------------

# quickstart_block README prints the first ```bash block after the
# "## Quick start, explained" heading, without its fences.
quickstart_block() {
	awk '
		{ sub(/\r$/, "") }
		/^## / { insec = ($0 == "## Quick start, explained") }
		insec && !inblk && /^```bash[ \t]*$/ { inblk = 1; next }
		inblk && /^```[ \t]*$/ { exit }
		inblk { print }
	' "$1"
}

# readme_tag BLOCK_FILE prints the TAG= value the README sets.
readme_tag() {
	sed -n 's/^TAG=\([^ #]*\).*$/\1/p' "$1" | head -1
}

# substitute BLOCK_FILE TAG WEED prints the block with the README's tag
# replaced by TAG and /path/to/weed by WEED. It fails if another /path/to
# placeholder is left.
substitute() {
	local out
	out=$(sed -e "s|^TAG=[^ #]*|TAG=$2|" -e "s|/path/to/weed|$3|g" "$1") || return 1
	if grep -q '/path/to' <<<"$out"; then
		printf 'unsubstituted placeholder: %s\n' "$(grep '/path/to' <<<"$out")" >&2
		return 1
	fi
	printf '%s\n' "$out"
}

# printed_after FILE HEADER prints the first indented line after the line
# that starts with HEADER in mini's output, unindented.
printed_after() {
	awk -v h="$2" 'found && /^  / { sub(/^  /, ""); print; exit } index($0, h) == 1 { found = 1 }' "$1"
}

# printed_section FILE HEADER prints every indented line of the block that
# starts with HEADER, unindented.
printed_section() {
	awk -v h="$2" 'found && /^  / { sub(/^  /, ""); print; next } found { exit } index($0, h) == 1 { found = 1 }' "$1"
}

# --- the host ---

# listening PORTS... prints each of PORTS some socket listens on (TCP).
listening() {
	local p
	for p in "$@"; do
		ss -Hltn "sport = :$p" 2>/dev/null | grep -q . && printf '%s ' "$p"
	done
}

# runner_jobs prints the pids of active CI runner jobs (Runner.Worker).
runner_jobs() {
	local p
	for p in /proc/[0-9]*; do
		case "$(tr '\0' ' ' <"$p/cmdline" 2>/dev/null)" in *Runner.Worker*) printf '%s ' "${p#/proc/}" ;; esac
	done
}

# device_for_nqn SYSROOT NQN prints /dev/nvmeXnY, the block device of the
# namespace whose subsystem is NQN: the multipath head when the kernel
# has one, never a hidden per-path node (nvmeXcYnZ).
device_for_nqn() {
	local b name
	for b in "$1"/block/nvme*; do
		name=${b##*/}
		[[ $name =~ ^nvme[0-9]+n[0-9]+$ ]] || continue
		[ "$(cat "$b/device/subsysnqn" 2>/dev/null)" = "$2" ] || continue
		printf '/dev/%s\n' "$name"
		return 0
	done
	return 1
}

# tag_commit prints the commit a tag names from git ls-remote output on
# stdin: the peeled line (^{}) of an annotated tag, else the tag's own.
tag_commit() {
	awk '$2 ~ /\^\{\}$/ { peeled = $1 } { first = first ? first : $1 } END { print peeled ? peeled : first }'
}

# --- cleanup --------------------------------------------------------------

cleanup() {
	if [ -n "$CONNECTED_NQN" ]; then
		note "- cleanup: disconnecting $CONNECTED_NQN (the run stopped before its own disconnect)"
		sudo nvme disconnect -n "$CONNECTED_NQN" >>"$OUT/steps/cleanup.out" 2>&1
		RED=1
	fi
	if [ -n "$MINI_PID" ] && kill -0 "$MINI_PID" 2>/dev/null; then
		note "- cleanup: mini still running, sending SIGINT then SIGKILL"
		kill -INT "$MINI_PID" 2>/dev/null
		sleep 10
		kill -KILL "$MINI_PID" 2>/dev/null
		RED=1
	fi
}

# children_left DIR prints the pids whose command line names DIR (mini's
# children run with --dir DIR or paths under it). It reads /proc, so it
# never matches itself through a pattern.
children_left() {
	local p cmd
	for p in /proc/[0-9]*; do
		[ "${p#/proc/}" = "$$" ] && continue
		cmd=$(tr '\0' ' ' <"$p/cmdline" 2>/dev/null) || continue
		case "$cmd" in *"$1"*) case "$cmd" in *readme-quickstart-check*) ;; *) printf '%s %s\n' "${p#/proc/}" "$cmd" ;; esac ;; esac
	done
}

# --- the run --------------------------------------------------------------

run() {
	mkdir -p "$OUT/steps"
	: >"$OUT/REPORT.md"
	note "# README quick start check"
	note ""
	note "- date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	note "- host: $(hostname) ($(uname -sr))"
	note "- release under test: $TAG"
	note "- README: $README (sha256 $(sha256sum "$README" | cut -c1-64))"
	note "- mini's default ports: $QS_PORTS"
	note ""
	note "## Steps"

	local block="$OUT/readme-block.sh"
	quickstart_block "$README" >"$block"
	if [ ! -s "$block" ]; then
		red "README has no bash block under '## Quick start, explained'"
		return
	fi
	local rtag
	rtag=$(readme_tag "$block")
	if [ "$rtag" = "$TAG" ]; then green "README names the release under test ($TAG)"; else red "README names TAG=$rtag, the release under test is $TAG"; fi

	WORK="$OUT/work"
	mkdir -p "$WORK"
	if [ -z "$WEED" ]; then
		step weed-download curl -fsSL -o "$WORK/weed.tar.gz" "$WEED_URL" || { red "weed download failed"; return; }
		if [ "$(sha256sum "$WORK/weed.tar.gz" | cut -c1-64)" != "$WEED_SHA" ]; then red "weed archive sha256 is not the pinned $WEED_SHA"; return; fi
		step weed-unpack tar -xzf "$WORK/weed.tar.gz" -C "$WORK" weed || { red "weed archive has no weed binary"; return; }
		WEED="$WORK/weed"
		green "weed $WEED_URL, sha256 $WEED_SHA"
	fi
	note "- weed: $WEED (sha256 $(sha256sum "$WEED" | cut -c1-64))"

	local subst="$OUT/run-block.sh"
	substitute "$block" "$TAG" "$WEED" >"$subst" 2>"$OUT/steps/substitute.err" || { red "$(cat "$OUT/steps/substitute.err")"; return; }
	note ""
	note "README block as run (TAG and /path/to/weed substituted):"
	note '```bash'
	cat "$subst" >>"$OUT/REPORT.md"
	note '```'

	# Every line but the last runs in order in one shell, as pasted; the
	# last (mini) runs in the background.
	local n
	n=$(grep -c . "$subst")
	if ! tail -1 "$subst" | grep -q 'sw-block mini'; then red "the README block does not end with sw-block mini"; return; fi
	(cd "$WORK" && head -n $((n - 1)) "$subst" | grep . >"$OUT/head-block.sh")
	step readme-lines bash -c "cd '$WORK' && set -e -x && source '$OUT/head-block.sh'" || { red "a README line failed (see steps/readme-lines.out)"; return; }
	green "download, checksum, unpack and --version ran as written"

	local commit
	commit=$EXPECT_COMMIT
	if [ -z "$commit" ]; then
		commit=$(git ls-remote "$QS_REPO_URL" "refs/tags/seaweed-block/$TAG" "refs/tags/seaweed-block/$TAG^{}" 2>/dev/null | tag_commit)
	fi
	note "- tag commit: ${commit:-unknown}"
	if [ -z "$commit" ]; then
		red "could not resolve the commit of seaweed-block/$TAG"
	elif grep -q "${commit:0:9}" "$OUT/steps/readme-lines.out"; then
		green "blockvolume --version prints the tag's commit (${commit:0:9})"
	else
		red "blockvolume --version does not print the tag's commit ${commit:0:9}"
	fi

	local mini_line mini_out="$OUT/steps/mini.out"
	mini_line=$(tail -1 "$subst")
	note ""
	note "### mini ($(date -u +%H:%M:%SZ), background)"
	note '```'
	note "\$ $mini_line"
	note '```'
	(cd "$WORK" && exec setsid bash -c "exec $mini_line") >"$mini_out" 2>&1 &
	MINI_PID=$!

	local waited=0
	while ! grep -q '^sw-block mini: running' "$mini_out"; do
		if ! kill -0 "$MINI_PID" 2>/dev/null; then red "mini exited before it was running (see steps/mini.out)"; return; fi
		if [ $waited -ge "$QS_START_WAIT" ]; then red "mini not running within ${QS_START_WAIT}s"; return; fi
		sleep 2
		waited=$((waited + 2))
	done
	sleep 1
	if grep -q '^sw-block mini: running (walstore-chunk on weed mini)' "$mini_out"; then
		green "mini running as walstore-chunk on weed mini after ${waited}s"
	else
		red "mini is not running on weed: $(grep '^sw-block mini: running' "$mini_out")"
	fi
	if grep -q '^sudo ' "$mini_out" || grep -qi 'password' "$mini_out"; then red "mini ran or asked for sudo"; fi

	local connect disconnect status checks snap
	connect=$(printed_after "$mini_out" "Attach v1")
	disconnect=$(printed_after "$mini_out" "Before stopping mini")
	status=$(printed_after "$mini_out" "Status:")
	checks=$(printed_section "$mini_out" "Check the volume:")
	snap=$(printed_after "$mini_out" "Snapshot (mini takes no scheduled snapshot)")
	for what in connect disconnect status checks snap; do
		if [ -n "${!what}" ]; then green "mini printed the $what command"; else red "mini did not print the $what command"; fi
	done
	[ -n "$connect" ] && [ -n "$disconnect" ] || return

	step nvme-connect bash -c "$connect" || { red "the printed nvme connect failed"; return; }
	V1_NQN=$(sed -n "s/^sudo nvme disconnect -n '\{0,1\}\([^']*\)'\{0,1\}$/\1/p" <<<"$disconnect")
	[ -n "$V1_NQN" ] || { red "cannot read the NQN from the printed disconnect: $disconnect"; return; }
	CONNECTED_NQN=$V1_NQN
	local dev="" i
	for i in $(seq 1 30); do
		dev=$(device_for_nqn /sys "$V1_NQN") && [ -b "$dev" ] && break
		dev=""
		sleep 1
	done
	step nvme-list sudo nvme list
	if [ -n "$dev" ] && grep -q "$dev" "$OUT/steps/nvme-list.out"; then
		green "sudo nvme list shows the disk ($dev)"
	else
		red "sudo nvme list does not show a device for $CONNECTED_NQN"
	fi

	# Never write to a path that is not a block device: dd would create a
	# file there.
	if [ -n "$dev" ] && [ -b "$dev" ]; then
		head -c $((4 << 20)) /dev/urandom >"$OUT/pattern.bin"
		if step write sudo dd if="$OUT/pattern.bin" of="$dev" bs=1M oflag=direct conv=fsync status=none &&
			step read sudo dd if="$dev" of="$OUT/readback.bin" bs=1M count=4 iflag=direct status=none &&
			cmp -s "$OUT/pattern.bin" "$OUT/readback.bin"; then
			green "4 MiB written to $dev and read back equal (beyond the README: proves the disk)"
		else
			red "the 4 MiB written to $dev did not read back equal"
		fi
		rm -f "$OUT/pattern.bin" "$OUT/readback.bin"
	fi

	if [ -n "$status" ]; then step status bash -c "$status" && [ -s "$OUT/steps/status.out" ] && green "status answers" || red "the printed status command failed or answered nothing"; fi
	local c k=0
	while IFS= read -r c; do
		[ -n "$c" ] || continue
		k=$((k + 1))
		step "check-$k" bash -c "$c" && green "check $k ran as printed" || red "check $k failed as printed"
	done <<<"$checks"
	if [ -n "$snap" ]; then
		if step snapshot bash -c "$snap"; then green "the printed snapshot ran"; else red "the printed snapshot failed"; fi
		local list
		list=$(sed -n 2p <<<"$checks")
		if [ -n "$list" ] && step snapshots-after bash -c "$list" && grep -q 'first' "$OUT/steps/snapshots-after.out"; then
			green "the snapshot 'first' is listed"
		else
			red "the snapshot 'first' is not listed after the snapshot command"
		fi
	fi

	# Stop, in the README's order: unmount v1 (nothing is mounted here),
	# the printed disconnect, then Ctrl-C.
	note "- nothing is mounted on $dev: the README's unmount step has nothing to do"
	if step nvme-disconnect bash -c "$disconnect"; then CONNECTED_NQN=""; green "the printed disconnect ran"; else red "the printed disconnect failed"; fi
	kill -INT -- "-$MINI_PID" 2>/dev/null || kill -INT "$MINI_PID"
	waited=0
	while kill -0 "$MINI_PID" 2>/dev/null && [ $waited -lt "$QS_STOP_WAIT" ]; do
		sleep 1
		waited=$((waited + 1))
	done
	if kill -0 "$MINI_PID" 2>/dev/null; then
		red "mini still running ${QS_STOP_WAIT}s after Ctrl-C"
	else
		wait "$MINI_PID"
		note "- mini exit code after Ctrl-C: $?"
		MINI_PID=""
		grep -q '^sw-block mini: stopped' "$mini_out" && green "mini stopped after Ctrl-C in ${waited}s and said so" || red "mini exited without its stopped line"
	fi
	sed -e 's/^/  /' "$mini_out" | tail -40 >"$OUT/steps/mini.tail"
	local left
	left=$(children_left "$WORK")
	if [ -z "$left" ]; then green "no process of the run is left"; else red "processes left: $left"; fi
	left=$(listening $QS_PORTS)
	if [ -z "$left" ]; then green "none of mini's ports listens at the end"; else red "ports still listening at the end: $left"; fi
	if ls /sys/class/nvme/ 2>/dev/null | while read -r s; do [ "$(cat /sys/class/nvme/$s/subsysnqn 2>/dev/null)" = "$V1_NQN" ] && echo x; done | grep -q x; then
		red "an nvme controller for v1 is still present"
	else
		green "no nvme controller for v1 is left"
	fi
}

finish() {
	cleanup
	note ""
	if [ "$RED" = 0 ]; then note "## Verdict: GREEN"; else note "## Verdict: RED"; fi
	if [ "$KEEP" = 0 ] && [ -n "$WORK" ] && [ -d "$WORK" ]; then
		cp "$WORK"/swb-mini/*.log "$OUT/steps/" 2>/dev/null
		rm -rf "$WORK"
	fi
	(cd "$OUT" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum >SHA256SUMS)
	printf 'report: %s/REPORT.md (%s)\n' "$OUT" "$([ "$RED" = 0 ] && echo GREEN || echo RED)"
}

main() {
	while [ $# -gt 0 ]; do
		case "$1" in
		--tag) TAG=$2; shift 2 ;;
		--readme) README=$2; shift 2 ;;
		--out) OUT=$2; shift 2 ;;
		--weed) WEED=$2; shift 2 ;;
		--weed-url) WEED_URL=$2; shift 2 ;;
		--weed-sha256) WEED_SHA=$2; shift 2 ;;
		--expect-commit) EXPECT_COMMIT=$2; shift 2 ;;
		--keep) KEEP=1; shift ;;
		*) printf 'unknown argument %s\n' "$1" >&2; exit 2 ;;
		esac
	done
	if [ -z "$TAG" ] || [ -z "$README" ] || [ -z "$OUT" ] || { [ -z "$WEED" ] && { [ -z "$WEED_URL" ] || [ -z "$WEED_SHA" ]; }; }; then
		sed -n '12,13p' "$0" >&2
		exit 2
	fi
	README=$(readlink -f "$README")
	OUT=$(readlink -f "$OUT")
	[ -n "$WEED" ] && WEED=$(readlink -f "$WEED")
	if [ -e "$OUT/REPORT.md" ]; then printf '%s already holds a report\n' "$OUT" >&2; exit 2; fi
	mkdir -p "$OUT"

	# Refuse before anything starts: the host must be quiet on mini's ports
	# and run no CI job.
	local busy jobs
	busy=$(listening $QS_PORTS)
	jobs=$(runner_jobs)
	if [ -n "$busy" ] || [ -n "$jobs" ]; then
		printf 'refused: ports listening: [%s] runner jobs: [%s]\n' "$busy" "$jobs" >&2
		exit 3
	fi

	trap finish EXIT
	trap 'red "interrupted"; exit 1' INT TERM
	run
	[ "$RED" = 0 ]
}

if [ "${READMEQS_LIB:-0}" != 1 ]; then
	main "$@"
fi
