#!/bin/sh
# Commit gate: a commit Claude makes must come from a working tree that `make check`
# passed exactly as it is (docs/82-execution-loop.md 2절).
#
#   commit-gate.sh begin          작업 트리 지문을 출력하고 옛 도장을 지운다 — make 가 check 를 해석할 때 한 번
#   commit-gate.sh stamp <지문>    check 가 끝까지 통과했을 때 — 트리가 그 지문 그대로면 도장을 찍는다
#   commit-gate.sh pre-commit     .githooks/pre-commit·pre-merge-commit — enforce 이고 Claude 의 커밋이면 도장과 다를 때 막는다
#   commit-gate.sh post-commit    .githooks/post-commit — 도장과 다른 트리에서 한 커밋을 해시와 함께 적는다
#
# The stamp is written by the `check:` recipe, which make runs only after every
# prerequisite succeeded — so how the gate's output was piped cannot fake a pass
# (.ai/MISTAKES.md M18). The comparison runs in git's hooks, not on the command text, so how
# the command was spelled does not matter — but which hooks git calls does: a clean merge calls
# only pre-merge-commit, rebase and cherry-pick only post-commit (docs/82-execution-loop.md 2절).
#
# Mode: `git config ondolith.commitgate off|observe|enforce`; observe when unset.
# observe never refuses; post-commit records in every mode but off. `--no-verify`
# skips pre-commit but not post-commit, so a bypass is still recorded.
set -u

STAMP=ondolith-check-ok
LOG=ondolith-commit-gate.log

# The tree a commit of every file would have now: ignored files out, new untracked files in.
# A throwaway index, so the real one (what is staged) is never touched.
fingerprint() {
	idx=$(mktemp) || return 1
	# 이 체크아웃의 index 를 출발점으로 — `--git-path index` 는 훅 안에서 git 이 넣은 GIT_INDEX_FILE(HEAD 로
	# 만든 임시 index)을 가리켜, 강제로 더한 무시 파일이 빠지고 pre·post 의 판정이 갈린다.
	cp "$(git rev-parse --git-dir)/index" "$idx" 2>/dev/null || rm -f "$idx"
	GIT_INDEX_FILE=$idx git add -A >/dev/null 2>&1 && GIT_INDEX_FILE=$idx git write-tree
	rc=$?
	rm -f "$idx"
	return "$rc"
}

top=$(git rev-parse --show-toplevel 2>/dev/null) && cd "$top" || exit 0
stamp_file=$(git rev-parse --git-path $STAMP)

mode() {
	m=$(git config --get ondolith.commitgate 2>/dev/null) || m=observe
	case $m in
	off | observe | enforce) echo "$m" ;;
	*)
		echo "커밋 게이트: 모르는 모드 '$m' — observe 로 본다 (off·observe·enforce)" >&2
		echo observe
		;;
	esac
}

# Why the tree differs from the stamp, or nothing when it matches. $1 is the tree to judge.
mismatch() {
	stamped=$(cat "$stamp_file" 2>/dev/null)
	if [ -z "$stamped" ]; then
		echo "make check 가 통과한 기록이 없다"
	elif [ "$1" != "$stamped" ]; then
		echo "make check 가 통과한 뒤 파일이 바뀌었다"
	fi
}

case ${1:-} in
begin)
	rm -f "$stamp_file"
	fingerprint 2>/dev/null
	exit 0
	;;
stamp)
	want=${2:-}
	if [ -z "$want" ]; then
		echo "커밋 게이트: 시작할 때의 트리를 재지 못해 도장을 찍지 않았다 (make -i 이거나 git 이 실패했다)" >&2
	elif ! now=$(fingerprint); then
		echo "커밋 게이트: 지금 트리를 재지 못해 도장을 찍지 않았다 (git add -A 실패 — 읽을 수 없는 파일?)" >&2
	elif [ "$now" != "$want" ]; then
		echo "커밋 게이트: make check 도중 파일이 바뀌어 도장을 찍지 않았다 — 커밋 전에 다시 돌린다" >&2
	else
		echo "$now" >"$stamp_file"
	fi
	# 훅이 꺼져 있으면 게이트는 조용히 없다 — 한 줄 알린다 (docs/82-execution-loop.md 2절).
	[ -n "${CI:-}" ] || [ "$(git config --get core.hooksPath 2>/dev/null)" = .githooks ] ||
		echo "커밋 게이트: 이 클론에서 꺼져 있다 — 켜려면 git config core.hooksPath .githooks" >&2
	exit 0
	;;
pre-commit | pre-merge-commit) # 병합 커밋은 pre-commit 을 부르지 않는다
	[ "${CLAUDECODE:-}" = 1 ] || exit 0 # 사람의 커밋은 막지 않는다. post-commit 은 적는다
	[ "$(mode)" = enforce ] || exit 0
	if ! now=$(fingerprint); then
		echo "커밋 게이트: 작업 트리를 재지 못해 막지 않는다 (git add -A 실패)" >&2
		exit 0
	fi
	why=$(mismatch "$now")
	[ -n "$why" ] || exit 0
	echo "커밋 게이트: $why. make check 를 돌려 통과한 뒤 커밋한다 (docs/82-execution-loop.md 2절)." >&2
	if [ "$1" = pre-merge-commit ]; then
		cat >&2 <<EOF
병합은 멈춘 채(MERGE_HEAD) 남는다 — make check 뒤 git commit 으로 끝낸다. 검증하지 않고 끝내야 하면
git commit --no-verify 로 끝내고 이유를 메시지에 적는다(기록된다). git merge --no-verify 는 기록도 남지 않는다.
EOF
	else
		echo "검증하지 않고 커밋해야 하면 --no-verify 를 붙이고 이유를 커밋 메시지에 적는다 — 그래도 기록은 남는다." >&2
	fi
	exit 1
	;;
post-commit)
	[ "$(mode)" != off ] || exit 0
	# 커밋된 트리가 아니라 작업 트리를 본다 — 통과한 트리를 여러 커밋으로 나누면 앞의 커밋은 그 트리의
	# 일부라 늘 다르다. 묻는 것은 「마지막 통과 뒤 아무것도 안 바뀌었나」다. 부분 커밋에서 빠진 새 파일은
	# 이 비교가 못 본다 — CI 가 그 커밋을 다시 돌린다.
	if ! now=$(fingerprint); then
		why="작업 트리를 재지 못했다 (git add -A 실패)"
	else
		why=$(mismatch "$now")
	fi
	[ -n "$why" ] || exit 0
	printf '%s %s %s claude=%s — %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$(git rev-parse --short HEAD)" \
		"$(git log -1 --format=%s | cut -c1-80)" "${CLAUDECODE:-0}" "$why" >>"$(git rev-parse --git-common-dir)/$LOG"
	exit 0
	;;
*)
	echo "usage: commit-gate.sh begin|stamp <tree>|pre-commit|pre-merge-commit|post-commit" >&2
	exit 64
	;;
esac
