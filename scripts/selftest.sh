#!/bin/sh
# Proves the repo's shell tooling fails when it is supposed to.
#
# checkdocs.sh only earns trust if it is shown to REJECT violations, not merely
# to pass on a clean tree — an earlier version reported violations and still
# exited 0 (see .ai/MISTAKES.md M3). The same applies to the gofmt hook, whose
# branches (bad JSON, empty input, non-Go paths) are otherwise never exercised.
#
# Both are checked here by injecting faults into a throwaway copy of the repo,
# and this runs as part of `make check`.
set -u

cd "$(dirname "$0")/.." || exit 1
ROOT=$(pwd)

fail=0
err() {
	printf '  ✗ %s\n' "$*"
	fail=1
}
ok() { printf '  ✓ %s\n' "$*"; }

TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT INT TERM

REPO=$TMP/repo
cp -R "$ROOT" "$REPO" || exit 1
rm -rf "$REPO/.git" "$REPO/dist" "$REPO/ondolith"

# detected <name> <expected-substring>: the checker must REPORT the violation,
# EXIT non-zero, and report it through THE CHECK WE MEANT TO EXERCISE.
#
# The first two together guard .ai/MISTAKES.md M3, where the checker printed
# violations from inside a piped `while` loop but still exited 0 because the
# loop body ran in a subshell. Output alone, or exit code alone, would each
# have missed that.
#
# The third guards M10: an injection satisfied by a DIFFERENT check leaves the
# intended one unproven. Two injections passed that way — one for a check whose
# `comm` had four arguments and died on every run (docs/90-conventions.md 9절).
detected() {
	name=$1
	want=$2
	out=$(sh "$REPO/scripts/checkdocs.sh" 2>&1)
	code=$?

	reported=no
	case "$out" in *✗*) reported=yes ;; esac

	hit=no
	case "$out" in *"$want"*) hit=yes ;; esac

	if [ "$reported" = yes ] && [ "$code" -ne 0 ] && [ "$hit" = yes ]; then
		ok "탐지: $name"
	elif [ "$reported" = yes ] && [ "$code" -eq 0 ]; then
		err "M3 재발 — 위반을 출력했는데 exit 0: $name"
	elif [ "$hit" = no ] && [ "$reported" = yes ]; then
		err "M10 — 다른 검사가 대신 잡았다. '$want' 가 출력에 없다: $name"
	elif [ "$code" -ne 0 ]; then
		err "exit $code 인데 위반 내용을 출력하지 않았다: $name"
	else
		err "위반을 탐지하지 못함: $name"
	fi
}

# inject <name> <file-to-restore> <shell-command> <expected-substring>
# 둘째 인자는 **공백으로 구분한 파일 목록**이다 — 두 파일을 함께 건드려야
# 재현되는 위반이 있다 (예: 다른 패키지에 동명 헬퍼를 만들고 문서 행을 그 코드로
# 바꾸는 것). 한 파일만 되돌리면 다음 주입이 오염된 트리에서 돈다.
inject() {
	in_i=0
	for in_f in $2; do
		in_i=$((in_i + 1))
		cp "$REPO/$in_f" "$TMP/in-$in_i"
	done
	(cd "$REPO" && eval "$3")
	detected "$1" "$4"
	in_i=0
	for in_f in $2; do
		in_i=$((in_i + 1))
		cp "$TMP/in-$in_i" "$REPO/$in_f"
	done
}

# inject_new <name> <file-to-delete> <shell-command> <expected-substring>
inject_new() {
	(cd "$REPO" && eval "$3")
	detected "$1" "$4"
	rm -f "$REPO/$2"
}

# ignored <name> <files-to-restore> <shell-command>: the inverse of inject —
# the checker must STAY GREEN. Written exceptions rot the other way: the
# exception is dropped, everything still passes on a clean tree, and nobody
# learns until the excluded file suddenly breaks the build. Only a case that
# fails when the exception disappears keeps it honest.
# $2 는 **공백으로 나눈 목록**이다. 한 파일만 적으면 예전과 같이 동작한다 —
# 두 곳을 함께 고쳐야 통과하는 경우(마이그레이션에서 컬럼을 지우고 D30 에서도
# 지우기)가 생겼고, 하나만 복원하면 그다음 케이스가 오염된 트리에서 돈다.
ignored() {
	ig_name=$1
	ig_files=$2
	ig_cmd=$3
	ig_i=0
	for ig_f in $ig_files; do
		ig_i=$((ig_i + 1))
		cp "$REPO/$ig_f" "$TMP/ig-$ig_i"
	done
	(cd "$REPO" && eval "$ig_cmd")
	out=$(sh "$REPO/scripts/checkdocs.sh" 2>&1)
	code=$?
	if [ "$code" -eq 0 ]; then
		ok "예외: $ig_name"
	else
		err "예외가 사라졌다 — 통과해야 하는데 exit $code: $ig_name"
		printf '%s\n' "$out" | grep '✗' | sed 's/^/      /'
	fi
	ig_i=0
	for ig_f in $ig_files; do
		ig_i=$((ig_i + 1))
		cp "$TMP/ig-$ig_i" "$REPO/$ig_f"
	done
}

echo "selftest: checkdocs 실패 주입"

if sh "$REPO/scripts/checkdocs.sh" >/dev/null 2>&1; then
	ok "기준선: 위반 없는 사본은 통과"
else
	err "기준선 실패 — 사본이 이미 규칙을 어기고 있다"
fi

inject "깨진 링크" docs/00-overview.md \
	'printf "\n[없는문서](99-nope.md)\n" >> docs/00-overview.md' \
	'깨진 링크: ./docs/00-overview.md'
inject "미정의 FR 인용" docs/20-architecture.md \
	'printf "\nFR-999 참조\n" >> docs/20-architecture.md' \
	'정의되지 않은 요구사항 인용: FR-999'
inject "FR 중복 정의" docs/10-requirements.md \
	'printf "| FR-101 | 중복 | 필수 | 0 | x |\n" >> docs/10-requirements.md' \
	'요구사항 중복 정의: FR-101'
inject "완료 기준이 빈 요구사항" docs/10-requirements.md \
	'perl -pi -e "s/^(\| NFR-204 \|[^|]*\|[^|]*\|)[^|]*\|/\$1 |/" docs/10-requirements.md' \
	'완료 기준이 비어 있다'
# A full cell can still be worthless: "…인지 결론" is an open decision, not a
# criterion, and the empty-cell check above passes it (old FR-206).
inject "완료 기준이 심의 형태" docs/10-requirements.md \
	'perl -pi -e "s/^(\| NFR-204 \|[^|]*\|[^|]*\|)[^|]*\|/\${1} 도입할지 검토 |/" docs/10-requirements.md' \
	'완료 기준이 심의 형태다'
# The gap that let 카테고리 관리·송장 입력 go missing: a mandatory feature with a
# public screen consuming its data but nothing creating it.
inject "필수 FR 인데 실현하는 화면이 없음" docs/10-requirements.md \
	'printf "| FR-899 | 화면 없는 신규 기능 | 필수 | 3 | 검증 가능한 기준 |\n" >> docs/10-requirements.md' \
	'필수 요구사항을 실현하는 화면이 없다: FR-899'
# FR-616 is cited by exactly one screen (A-510), so removing it leaves the
# requirement with no screen at all — which is what this check detects.
inject "화면이 유일하게 인용하던 필수 FR 을 제거" docs/11-screens.md \
	'perl -pi -e "s/^(\| A-510 \|.*)\| FR-616 \|/\$1| FR-604 |/" docs/11-screens.md' \
	'필수 요구사항을 실현하는 화면이 없다: FR-616'
inject "미정의 DEC 인용" docs/30-data-model.md \
	'printf "\nDEC-9.9 참조\n" >> docs/30-data-model.md' \
	'정의되지 않은 결정 인용: DEC-9.9'
inject "미정의 M# 인용" docs/60-security.md \
	'printf "\nM77 참조\n" >> docs/60-security.md' \
	'정의되지 않은 실수 인용: M77'
inject "H1 ID 불일치" docs/30-data-model.md \
	'perl -pi -e "s/^# D30\./# D31./ if \$.==1" docs/30-data-model.md' \
	'H1이 '\''# D30. '\''로 시작하지 않음'
inject "옛 결정 ID 부활" docs/40-theme.md \
	'printf "\n(D3.1 참조)\n" >> docs/40-theme.md' \
	'옛 결정 ID 형식 (DEC- 를 쓸 것): ./docs/40-theme.md'
inject "인덱스가 없는 파일을 지목" docs/README.md \
	'perl -pi -e "s/\(80-roadmap\.md\)/(81-ghost.md)/g" docs/README.md' \
	'인덱스가 없는 파일을 가리킴: docs/81-ghost.md'
inject_new "인덱스 미등록 문서" docs/15-orphan.md \
	'printf "# D15. 고아 문서\n" > docs/15-orphan.md' \
	'인덱스 미등록: 15-orphan.md'
inject_new "파일명 규칙 위반" docs/Bad_Name.md \
	'printf "# D15. 잘못된 이름\n" > docs/Bad_Name.md' \
	'파일명 규칙 위반 (NN-kebab-case.md): Bad_Name.md'

# Several violations inside a single check, and a violation that only trips the
# LAST check: both are the shapes M3 made disappear.
inject "한 검사 안에서 위반 여러 건" docs/20-architecture.md \
	'printf "\nFR-991 FR-992 FR-993 참조\n" >> docs/20-architecture.md' \
	'정의되지 않은 요구사항 인용: FR-993'
inject "마지막 검사에서만 위반" docs/50-commerce.md \
	'printf "\n(D2.9 참조)\n" >> docs/50-commerce.md' \
	'옛 결정 ID 형식 (DEC- 를 쓸 것): ./docs/50-commerce.md'

# Screen inventory rules (docs/90-conventions.md 6-1절).
inject "미정의 화면 인용" docs/20-architecture.md \
	'printf "\nP-998 참조\n" >> docs/20-architecture.md' \
	'정의되지 않은 화면 인용: P-998'
inject "화면 중복 정의" docs/11-screens.md \
	'perl -nle "if (/^\\|\\s*P-\\d{3}\\s*\\|/) { print; exit }" docs/11-screens.md >> docs/11-screens.md' \
	'화면 중복 정의: P-001'
inject "접근 값이 허용 목록 밖" docs/11-screens.md \
	'printf "| P-997 | 나쁜접근 | \`/x\` | GET | 아무나 | 없음 | SC-1 | FR-510 |\n" >> docs/11-screens.md' \
	'접근 값이 허용 목록에 없다 (P-997)'
inject "접근이 역할로 표기됨 (권한이어야 함)" docs/11-screens.md \
	'printf "| P-994 | 역할표기 | \`/w\` | GET | 역할:operator | 없음 | SC-1 | FR-510 |\n" >> docs/11-screens.md' \
	'접근 값이 허용 목록에 없다 (P-994)'
inject "상태변경 값이 허용 목록 밖" docs/11-screens.md \
	'printf "| P-996 | 나쁜상태 | \`/y\` | GET | 공개 | 어쩌면 | SC-1 | FR-510 |\n" >> docs/11-screens.md' \
	'상태변경 값이 허용 목록에 없다 (P-996)'
inject "화면 유형이 SC-1..SC-9 밖" docs/11-screens.md \
	'printf "| P-993 | 미분류 | \`/v\` | GET | 공개 | 없음 | SC-10 | FR-510 |\n" >> docs/11-screens.md' \
	'화면 유형이 SC-1..SC-9 이 아니다 (P-993)'
inject "관리자 화면이 권한 없이 접근 가능" docs/11-screens.md \
	'printf "| A-999 | 무방비 관리자 | \`/admin/x\` | GET | 공개 | 없음 | SC-4 | FR-701 |\n" >> docs/11-screens.md' \
	'관리자 화면인데 접근이 권한이 아니다 (A-999)'
inject "상태변경 화면인데 상세 절 없음" docs/11-screens.md \
	'printf "| P-995 | 상세없는 폼 | \`/z\` | POST | 공개 | 있음 | SC-2 | FR-510 |\n" >> docs/11-screens.md' \
	'상태변경 화면인데 상세 절이 없다: P-995'

# Tech stack (D21): a dependency table that drifts from go.mod is a wrong
# answer presented as a verified one.
inject "의존성 표에서 모듈 한 줄 누락" docs/21-tech-stack.md \
	'perl -ni -e "print unless /^\| \`golang\.org\/x\/crypto\` \|/" docs/21-tech-stack.md' \
	'없거나 버전이 다른 의존성: golang.org/x/crypto'
inject "의존성 표의 버전이 go.mod 와 다름" docs/21-tech-stack.md \
	'perl -pi -e "s/^(\| \`golang\.org\/x\/crypto\` \| \`)v[0-9.]+(\`)/\${1}v0.0.1\${2}/" docs/21-tech-stack.md' \
	'go.mod 에 없는 의존성을 적었다: golang.org/x/crypto v0.0.1'
inject "go.mod 최소 버전 표기 누락" docs/21-tech-stack.md \
	'perl -pi -e "s/\x60[0-9]+\.[0-9]+\.[0-9]+\x60/(미기재)/g" docs/21-tech-stack.md' \
	'go.mod 의 최소 버전'

# Open-decision ledger (M9): per-document tables let decided items linger.
inject "다른 문서에 미결 표가 다시 생김" docs/50-commerce.md \
	'printf "\n## 아직 정하지 않은 것\n\n| 항목 | 결정 시점 |\n|---|---|\n| 흩어진 미결 | Phase 3 |\n" >> docs/50-commerce.md' \
	'docs/50-commerce.md 에 미결 표가 있다'
# Duplicate an ID that is actually in the ledger — appending a resolved ID
# would create no duplicate and the case would pass without testing anything.
inject "미결 ID 중복" docs/18-open-decisions.md \
	'perl -nle "print; print if /^\| OPEN-\d\d \|/ && !\$done++" docs/18-open-decisions.md > /tmp/led && cp /tmp/led docs/18-open-decisions.md' \
	'미결 ID 중복: OPEN-'
# M11: six inline `- **미결**:` notes kept saying "not decided" after the ledger
# rows were deleted. The link is what makes the two fall together.
inject "인라인 미결이 대장을 인용하지 않음" docs/13-screens-admin.md \
	'printf "\n- **미결**: 대장에 없는 무언가\n" >> docs/13-screens-admin.md' \
	'인라인 미결이 대장 항목을 인용하지 않았다'
inject "인라인 미결이 닫힌 항목을 인용" docs/13-screens-admin.md \
	'printf "\n- **미결**: 이미 결정된 것 (OPEN-99)\n" >> docs/13-screens-admin.md' \
	'대장에 없는 항목을 인용한다 (이미 결정된 것 아닌가): OPEN-99'
inject "인라인이 아닌 인용이 대장에 없는 번호를 가리킴" docs/19-screen-io.md \
	'printf "\n| 어떤 화면 | 무언가 (OPEN-97) |\n" >> docs/19-screen-io.md' \
	'대장에 없는 미결 번호를 인용한다'
inject "미결 대장이 비어 읽히지 않음" docs/18-open-decisions.md \
	'perl -pi -e "s/^\| OPEN-/| XPEN-/" docs/18-open-decisions.md' \
	'OPEN- 항목을 하나도 읽지 못했다'

# 결함·미검증 대장 (D85). 닫힌 항목을 가리키는 인용이 가장 위험하다 — 그 문서는
# 이미 메운 구멍을 열린 것으로 말한다. 미결 대장에서 두 번 일어났다 (M9, M11).
inject "대장에 없는 GAP 번호를 인용" docs/80-roadmap.md \
	'printf "\n무언가 (GAP-97) 를 참고.\n" >> docs/80-roadmap.md' \
	'대장에 없는 결함·공백 번호를 인용한다'
inject "대장에 없는 BUG 번호를 인용" docs/80-roadmap.md \
	'printf "\n무언가 (BUG-97) 를 참고.\n" >> docs/80-roadmap.md' \
	'대장에 없는 결함·공백 번호를 인용한다'
# **코드에서의 인용이 진짜 위험한 자리다.** BUG-01 이 설명하는 곳은 나중에 고칠
# 코드이고, 그 옆에 `// BUG-01` 을 남기는 것이 이 ID 의 쓰임새다 — 위의 두 주입은
# .md 만 건드리므로 코드 경로가 열려 있어도 전부 통과한다. 실제로 그랬다.
inject "코드 주석이 대장에 없는 번호를 인용" internal/app/tree.go \
	'printf "\n// 나중에 여기서 고친다 (BUG-97).\n" >> internal/app/tree.go' \
	'대장에 없는 결함·공백 번호를 인용한다'
inject "마이그레이션이 대장에 없는 번호를 인용" internal/migrations/00012_order.sql \
	'printf "\n-- GAP-97 참고\n" >> internal/migrations/00012_order.sql' \
	'대장에 없는 결함·공백 번호를 인용한다'
# **기록은 대조 대상이 아니다.** docs/learnings/ 는 그날의 리뷰를 굳힌 것이라
# 고치지 않는다. 대장과 맞추려 들면 GAP 을 닫고 행을 지우는 순간 그 번호를
# 언급한 기록이 영구히 빌드를 깨고, 고칠 방법이 없다.
ignored "기록(docs/learnings/)의 인용은 대장과 대조하지 않는다" docs/learnings/INDEX.md \
	'printf "\n대장에 없는 GAP-97 · BUG-97 을 언급한다.\n" >> docs/learnings/INDEX.md'
# .ai/ 의 파일과 D90 1절 표 — 「네 파일로 고정」 이라 적은 채 일곱이 됐다 (M3).
inject_new ".ai/ 에 표에 없는 파일" .ai/NOTES.md \
	'printf "# NOTES\n" > .ai/NOTES.md' \
	'1절 표에 없는 .ai/ 파일: NOTES.md'
inject "D90 .ai/ 표에 파일이 없는 행" docs/90-conventions.md \
	'perl -pi -e "s/^(\| \`PATTERNS.md\` \|.*)$/\$1\n| \`GHOST.md\` | 없는 파일 |/" docs/90-conventions.md' \
	'파일이 없는 docs/90-conventions.md 1절 .ai/ 표 행: GHOST.md'
# MISTAKES 의 항목과 맨 위 색인 표 — 「항목을 더하면 표에도」 를 글로만 적으면 갈라진다 (M3).
inject "MISTAKES 항목이 색인 표에 없음" .ai/MISTAKES.md \
	'printf "\n## M99. 시험용 항목\n\n본문.\n" >> .ai/MISTAKES.md' \
	'맨 위 색인 표에 없는 실수 항목: M99'
inject "MISTAKES 색인 표가 읽히지 않음" .ai/MISTAKES.md \
	'perl -pi -e "s/^## 이런 변경이면 다시 볼 항목/## 색인/" .ai/MISTAKES.md' \
	'색인 표를 읽지 못했다'
# **외부 스킬 사본은 문서 규칙 대상이 아니다** (.claude/skills/, checkdocs 의 md_files·id_files).
ignored "외부 스킬 사본(.claude/skills/)은 문서 규칙 대상이 아니다" .claude/skills/karpathy-diff/SKILL.md \
	'printf "\n(D3.1 참조, 대장에 없는 GAP-97, [깨진](없는파일.md))\n" >> .claude/skills/karpathy-diff/SKILL.md'
inject "결함 대장이 비어 읽히지 않음" docs/85-gaps.md \
	'perl -pi -e "s/^\| GAP-/| XAP-/; s/^\| BUG-/| XUG-/" docs/85-gaps.md' \
	'GAP-/BUG- 항목을 하나도 읽지 못했다'
inject "결함·공백 ID 중복" docs/85-gaps.md \
	'perl -ne "print; print if /^\| GAP-01 \|/" -i docs/85-gaps.md' \
	'결함·공백 ID 중복'
# D19 오류표의 상태코드는 0.3 규약 안에 있어야 한다. 규약이 문서 안에서만 살아
# 있으면 표가 하나씩 어긋난다 — 재고 네 행이 400 으로 적힌 채 구현은 전부 422 였다.
inject "오류표가 규약에 없는 상태코드를 쓴다" docs/19-screen-io.md \
	'printf "\n| 상황 | HTTP | 사용자에게 | 로그 |\n| 어떤 실패 | 418 | 안내 | 남기지 않음 |\n" >> docs/19-screen-io.md' \
	'0.3 에 없는 상태코드를 쓴다: 418'
# **규약 표가 비면 무엇과도 어긋나지 않는다** — 읽지 못한 것을 통과로 읽는 것이
# 이 저장소가 두 번 당한 모양이다 (BRE 의 `\(`, BSD sort).
# 오류 식별자를 인용한 행은 구현과 대조된다 (checkdocs 30-2). 재고 네 행이
# 400 으로 적힌 채 구현이 422 였던 것을 사람이 읽고서야 찾았다 — 그 부류를
# 기계가 잡는 자리다.
inject "표의 코드가 구현과 다름" docs/19-screen-io.md \
	'perl -pi -e "s/\| 재고 초과 \(.ErrOutOfStock.\) \| 422 \|/| 재고 초과 (\x60ErrOutOfStock\x60) | 400 |/" docs/19-screen-io.md' \
	'ErrOutOfStock 는 표에 400 인데 구현은 422 를 낸다'
# **그 화면이 낼 수 없는 오류를 인용하면 실패한다.** 앞선 판은 저장소 전체에서
# (오류 → 코드) 를 한 표로 모아 「어딘가에 그 조합이 있으면 통과」였다 — A-507
# 행에 ErrTransitionNotAllowed 를 잘못 달았는데 같은 파일의 다른 함수(A-506·
# A-511)가 그 조합을 쓴다는 이유로 초록이었다. 화면까지 봐야 잡힌다.
inject "그 화면이 낼 수 없는 오류를 인용" docs/19-screen-io.md \
	'perl -pi -e "s/\| 요청 키 중복 \(재전송\) \| 200 \|/| 요청 키 중복 (재전송) (\x60ErrOutOfStock\x60) | 200 |/" docs/19-screen-io.md' \
	'의 핸들러는 ErrOutOfStock 를 내지 않는다'
# **상태코드를 헬퍼가 들고 있으면 「맞다」가 아니라 「못 읽는다」고 말한다.**
# `d.checkoutError(...)` 처럼 분기 본문에 `http.Status...` 가 없는 자리가 실제로
# 있다 — 그 행을 통과시키면 대조하지 않은 것을 대조했다고 말하는 셈이다.
# 주입은 **한 행만** 건드린다. 「남의 주문 / 없는 주문」처럼 다섯 화면에
# 되풀이되는 문구를 쓰면 `perl -p` 가 다섯 곳을 한꺼번에 바꾸고, detected() 는
# 부분 문자열만 보므로 **다섯 중 하나가 우연히 걸려도 통과**한다 — 주석이
# 말하는 그 분기를 검증한 것이 아니게 된다.
#
# **헬퍼가 든 코드를 실제로 풀었는지 본다.** P-406 의 `ErrTermsRequired` 는
# 분기 본문에 코드가 없고 `d.checkoutError` 안에 422 가 있다 — 아래 문구는
# 그 헬퍼를 따라가 422 를 읽어야만 나온다. 안 풀면 「대조할 수 없다」가 나오고
# 이 주입은 실패한다.
inject "헬퍼가 든 상태코드로 대조" docs/19-screen-io.md \
	'perl -pi -e "s/^\\| 필수 약관 미동의 \\| /| 필수 약관 미동의 (\\x60ErrTermsRequired\\x60) | /" docs/19-screen-io.md' \
	'P-406 의 ErrTermsRequired 는 표에 400 인데 구현은 422 를 낸다'
# **헬퍼의 조기 반환 코드를 그 오류의 것으로 세지 않는다.** `refundError` 는
# 「주문이 안 보이면」 `d.notFound` 로 조기 반환하는데, 함수 전체를 훑던 판은
# 그 404 를 오류 분기의 결과와 뭉뚱그려 `{404, 422}` 로 읽었다 — 그러면 이 행이
# 표에 404 를 잘못 적어도 통과한다. 최상위(탭 하나)만 보게 고쳐 422 하나로
# 좁혔고, 아래 주입이 그 좁힘을 지킨다.
inject "헬퍼의 조기 반환 코드로 통과" docs/19-screen-io.md \
	'perl -pi -e "s/^(\\| \\*\\*중복 제출\\*\\* \\(이미 .구매확정.\\) \\(.ErrTransitionNotAllowed.\\) \\|) 422 \\|/\\1 404 |/" docs/19-screen-io.md' \
	'P-510 의 ErrTransitionNotAllowed 는 표에 404 인데 구현은 422 를 낸다'
# **다른 패키지의 동명 헬퍼와 합쳐지지 않는다.** 이름만으로 키를 잡던 판은
# `refundError` 를 `{422, 500}` 으로 모아, 표에 500 을 적어도 통과시켰다
# (직접 재현: 이름 키로는 두 코드가 한 버킷, 타입 키로는 `shopDeps.refundError`
# 와 `Deps.refundError` 로 갈린다). 아래 주입은 그 분리를 지킨다 — 되돌리면
# 이 위반이 통과해 「탐지하지 못함」으로 실패한다.
inject "다른 패키지의 동명 헬퍼와 합쳐짐" "internal/admin/handlers.go docs/19-screen-io.md" \
	'printf "\nfunc (d *Deps) refundError(w http.ResponseWriter, r *http.Request, a, b string) {\n\thttp.Error(w, \"x\", http.StatusInternalServerError)\n}\n" >> internal/admin/handlers.go;
	 perl -pi -e "s/\\| 422 \\| .이미 구매확정된 주문입니다./| 500 | \\x22이미 구매확정된 주문입니다\\x22/" docs/19-screen-io.md' \
	'P-510 의 ErrTransitionNotAllowed 는 표에 500 인데 구현은 422 를 낸다'
# **못 푸는 헬퍼는 여전히 실패시킨다.** P-110 은 지역 클로저(`bad(...)`)가 코드를
# 들고 있어 따라갈 수 없다 — 추정으로 통과시키지 않는다.
inject "상태코드를 못 푸는 분기" docs/19-screen-io.md \
	'perl -pi -e "s/^\\| \\*\\*마지막 superuser 본인\\*\\* \\| /| **마지막 superuser 본인** (\\x60ErrLastSuperuser\\x60) | /" docs/19-screen-io.md' \
	'P-110 의 ErrLastSuperuser 는 상태코드가 헬퍼 안에 있어 대조할 수 없다'
# **코드 칸을 못 읽는 행은 건너뛰지 않고 실패한다.** 건너뛰던 판에서
# `ErrCartEmpty` 행(코드 칸 `302 → P-402`)이 대조된 적도, 안 이어졌다고
# 알려진 적도 없이 사라졌다.
inject "코드 칸에서 상태코드를 못 읽음" docs/19-screen-io.md \
	'perl -pi -e "s/^\\| 장바구니가 비었음 (.*?) \\| 303 → P-402 \\|/| 장바구니가 비었음 \\1 | — |/" docs/19-screen-io.md' \
	'에서 상태코드를 읽을 수 없어 대조되지 않는다'
# **화면 절 밖의 행은 어느 핸들러와도 이을 수 없다.** 조용히 건너뛰면 그 행은
# 이어진 것으로 세어지지도, 안 이어진 것으로 알려지지도 않는다.
inject "화면 절 밖에서 오류를 인용" docs/19-screen-io.md \
	'perl -pi -e "print \"| 상황 | HTTP | 사용자에게 | 로그 |\\n| 절 밖 (\\x60ErrNotFound\\x60) | 404 | — | — |\\n\" if \$. == 1" docs/19-screen-io.md' \
	'화면 절 밖에서 오류를 인용한다'
inject "없는 오류 식별자를 인용" docs/19-screen-io.md \
	'perl -pi -e "s/^\\| 재고 음수 \\(CHECK 위반\\) \\(.ErrOutOfStock.\\)/| 재고 음수 (CHECK 위반) (\x60ErrNoSuchThing\x60)/" docs/19-screen-io.md' \
	'핸들러는 ErrNoSuchThing 를 내지 않는다'
# **준비 판정을 소켓으로 되돌리면 실패한다.** 초기화 중 임시 서버
# (`listen_addresses=''`)가 ready 라고 답해 그 창에서 통과하고, 그 뒤 실제
# 접속이 깨진다 — CI `ui` 잡이 이것으로 죽었다.
inject "DB 준비 판정을 소켓으로 되돌림" scripts/testdb.sh \
	'perl -pi -e "s/pg_isready -h 127\\.0\\.0\\.1 /pg_isready /" scripts/testdb.sh' \
	'준비 판정이 TCP 가 아니다'
inject "0.3 규약 표를 읽지 못함" docs/19-screen-io.md \
	'perl -pi -e "s/^### 0\.3 HTTP 코드 규약/### 0.3 HTTP 코드/" docs/19-screen-io.md' \
	'0.3 절에서 코드 규약을 하나도 읽지 못했다'
inject "닫는 방법이 없는 GAP 행" docs/85-gaps.md \
	'perl -ni -e "if (/^\| GAP-01 \|/) { s/[^|]*\|[ \t]*\$/ |/ } print" docs/85-gaps.md' \
	'닫는 방법이 없다'

# Phase 표시 (D80 ↔ D81). 네 Phase 가 끝난 뒤에도 D80 은 「Phase 0 진행 중」이었고
# 게이트는 초록이었다. 진입점이 세 단계 낡으면 그걸 읽고 시작하는 사람은 이미
# 있는 것을 다시 만든다. 양쪽 방향을 다 주입한다 — 표시가 앞서는 것도 뒤처지는
# 것도 같은 거짓말이다.
inject "Phase 표시가 실제보다 뒤처짐" docs/80-roadmap.md \
	'perl -pi -e "s/^## Phase 1 — 코어 ✅ 완료/## Phase 1 — 코어 ⏳ 대기/" docs/80-roadmap.md' \
	'Phase 1 표시가 docs/81-work-breakdown.md 와 다르다'
# **표시를 건드리지 않고 현실을 바꾼다.** 앞선 판은 「🔄 인 Phase 를 ✅ 로 고친다」
# 였는데, 그 Phase 가 실제로 완료되면 치환 대상이 사라져 주입이 조용히 아무것도
# 하지 않는다 — W2-01 이 끝나 Phase 2 가 ✅ 가 되자 그대로 일어났다. 대신
# **✅ 인 Phase 에 미완료 작업을 하나 더한다**: 표시는 그대로 ✅ 인데 현실이
# 🔄 가 되므로, 어느 Phase 가 어느 상태이든 「표시가 앞선다」가 성립한다.
# **번호를 적어 두지 않는다.** 0~4 를 고정한 판은 Phase 5·6 을 대조하지 않았다 — 마지막 Phase 를 바꿔 본다.
# 표시도 하나로 못 박지 않는다: ✅ 만 바꾸던 판은 Phase 6 에 작업 행이 더해져 🔄 가 되자
# 아무것도 바꾸지 않았다. 지금 표시가 무엇이든 다른 표시로 돌린다.
inject "Phase 6 표시도 대조한다" docs/80-roadmap.md \
	'perl -pi -e "s/^(## Phase 6 — .*) (✅ 완료|🔄 진행 중|⏳ 대기)\$/\$1 . q( ) . (\$2 eq q(✅ 완료) ? q(⏳ 대기) : q(✅ 완료))/e" docs/80-roadmap.md' \
	'Phase 6 표시가 docs/81-work-breakdown.md 와 다르다'
inject "Phase 표시가 실제보다 앞섬" docs/81-work-breakdown.md \
	'printf "| W1-99 | 아직 안 한 작업 | — | — | 검증 가능한 기준 |\n" >> docs/81-work-breakdown.md' \
	'Phase 1 표시가 docs/81-work-breakdown.md 와 다르다'
# **표시를 통째로 지우는 것이 가장 흔한 회피다.** 위 두 케이스는 다른 표시로
# 바꾸는 것만 잡는다 — 아무 표시도 없으면 무엇과도 「다르지 않다」로 통과할 소지가
# 있어 따로 넣는다.
inject "Phase 표시가 아예 없음" docs/80-roadmap.md \
	'perl -pi -e "s/^## Phase 1 — 코어 ✅ 완료/## Phase 1 — 코어/" docs/80-roadmap.md' \
	'Phase 1 표시가 docs/81-work-breakdown.md 와 다르다'
# **「미완료」가 완료로 집계되면 안 된다.** 세는 쪽을 부분 문자열로 두면 한 작업을
# 미완료로 되돌려도 숫자가 그대로라 표시가 계속 ✅ 다 — 검사가 도는데 아무것도
# 보지 않는 상태다. 이 주입은 세는 쪽이 마커를 보는지를 가른다.
inject "완료를 부분 문자열로 세면 미완료가 완료가 된다" docs/81-work-breakdown.md \
	'perl -pi -e "s/\*\*\(완료/**(미완료/ if /^\| W1-04 \|/" docs/81-work-breakdown.md' \
	'Phase 1 표시가 docs/81-work-breakdown.md 와 다르다'

# P5 예외 (안전 메서드가 상태를 바꾸는 라우트). 아무도 검토하지 않은 예외는
# 규칙이 없는 것과 같다 — 목록이 D15 에 있고 코드와 대조된다.
inject "코드에만 있는 P5 예외" docs/15-access-control.md \
	'perl -ni -e "print unless /^\| .GET \/checkout\/success. \(P-408\)/" docs/15-access-control.md' \
	'「P5 예외」에 없다: P-408'
inject "문서에만 있는 P5 예외" docs/15-access-control.md \
	'perl -pi -e "s/^\| .GET \/checkout\/success. \(P-408\)/| \`GET \/nowhere\` (P-999)/" docs/15-access-control.md' \
	'코드에 없다: P-999'

# 문서가 자기 자신의 낡은 사본을 품는 것. D50 이 153줄짜리 중간 블록을 3벌
# 갖고 있었고, 그 사본들은 W3-02 가 닫은 결정을 "아직 정하지 않은 것" 이라고
# 적고 있었다 — 링크도 ID도 제목도 멀쩡해서 다른 검사는 전부 통과했다.
inject "문서 안에 낡은 사본이 남음" docs/50-commerce.md \
	'sed -n "1,40p" docs/50-commerce.md >> docs/50-commerce.md' \
	'그대로 복제돼 있다'

# Theme contract (FR-308): a screen with no template silently falls through to
# whatever the core happens to render.
inject "템플릿도 예외도 없는 공개 화면" docs/17-theme-contract.md \
	'perl -ni -e "print unless /^\| \`auth\/login\.html\` \| P-101 \|/" docs/17-theme-contract.md' \
	'템플릿도 예외도 없는 화면: P-101'
inject "D17 이 존재하지 않는 화면에 템플릿 배정" docs/17-theme-contract.md \
	'printf "| \`ghost.html\` | P-207 | 폴백 |\n" >> docs/17-theme-contract.md' \
	'화면에 템플릿을 배정했다: P-207'
inject "템플릿 표 형식이 깨져 이름을 못 읽음" docs/17-theme-contract.md \
	'perl -pi -e "s/^\| \`([a-z][a-z0-9\/._-]*\.(html|xml|txt))\` \|/| \$1 |/" docs/17-theme-contract.md' \
	'템플릿 이름을 하나도 읽지 못했다'
# The contract must cover what the core actually renders, and the fallback
# theme must hold every name it promises. D17 said `auth/verify.html` while the
# code rendered verify-done.html — the checks above compare screen IDs and
# never look at a file name.
inject "코어가 그리는 템플릿이 D17 에 없음" docs/17-theme-contract.md \
	'perl -ni -e "print unless /^\| \`auth\/verify\.html\` \|/" docs/17-theme-contract.md' \
	'docs/17-theme-contract.md 에 없다: auth/verify.html'
inject_new "D17 이 약속한 템플릿이 폴백 테마에 없음" internal/theme/builtin/auth/verify.html \
	'mv internal/theme/builtin/auth/verify.html "$TMP/verify.html"' \
	'폴백 테마에 없다: internal/theme/builtin/auth/verify.html'
cp "$TMP/verify.html" "$REPO/internal/theme/builtin/auth/verify.html"

# 주문 상태머신 (FR-604): D14 5절 다이어그램과 Go 표가 어긋나면, 문서에만 있는
# 전이는 관리자가 못 하는 조작이고 코드에만 있는 전이는 아무도 합의하지 않은
# 조작이다. 양쪽 방향을 다 주입한다.
inject "다이어그램에 있는 전이가 코드에 없음" internal/commerce/state.go \
	'perl -ni -e "print unless /재배송 도착/" internal/commerce/state.go' \
	'internal/commerce/state.go 에 없는 전이: 교환발송 배송완료'
inject "코드에만 있는 전이" internal/commerce/state.go \
	'perl -pi -e "s/^\tStatusReturnOpen: \{$/\tStatusReturnOpen: {\n\t\tStatusRefunded: {\"A-511\"},/" internal/commerce/state.go' \
	'다이어그램에 없는 전이: 반품접수 환불'
inject "5절 다이어그램이 사라짐" docs/14-screen-flows.md \
	'perl -pi -e "s/^## 5\. 주문 상태머신 \(FR-604\)/## 5. 주문 상태/" docs/14-screen-flows.md' \
	'전이를 하나도 읽지 못했다'

# Module gating (FR-710): a plain site must not register commerce routes, which
# only holds if D11 actually declares the split.
inject "모듈 구성 절이 사라짐" docs/11-screens.md \
	'perl -pi -e "s/^## 모듈 구성 \(FR-710\)/## 기타/" docs/11-screens.md' \
	''\''## 모듈 구성'\'' 절이 없다'
inject "P-905 모듈 예외 표기가 사라짐" docs/11-screens.md \
	'perl -pi -e "s/P-905/P-9xx-웹훅/g" docs/11-screens.md' \
	'P-905 의 모듈 예외를 적지 않았다'

# Data coverage: the check that would have caught the six missing admin screens
# (.ai/MISTAKES.md M8) — a table with a consumer but no producer.
inject "D30 테이블이 커버리지 표에 없음" docs/16-data-coverage.md \
	'perl -ni -e "print unless /^\| \`shipments\` \|/" docs/16-data-coverage.md' \
	'에 없는 테이블: shipments'
inject "만드는 화면 칸이 비어 있음" docs/16-data-coverage.md \
	'perl -pi -e "s/^(\| \`shipments\` \|)[^|]*\|/\$1 |/" docs/16-data-coverage.md' \
	'만드는 화면이 비어 있다: shipments'
inject "보여주는 화면 칸이 비어 있음" docs/16-data-coverage.md \
	'perl -pi -e "s/^(\| \`shipments\` \|[^|]*\|)[^|]*\|/\$1 |/" docs/16-data-coverage.md' \
	'보여주는 화면이 비어 있다: shipments'
inject "커버리지 표에 D30 에 없는 테이블" docs/16-data-coverage.md \
	'printf "| \`ghost_table\` | A-101 | P-201 | |\n" >> docs/16-data-coverage.md' \
	'D30 에 없는 테이블을 적었다: ghost_table'

# Connection integrity: D11 and D15 hold the same screen↔permission map in two
# hand-written places. The bidirectional case (마지막) is where M3 came back a
# third time — a `while` on the right of a pipe swallowed every failure.
# A screen with no work item never gets built — the WBS is what someone reads
# to decide what to do next. Ranges are expanded, so this must survive them.
# A document that lies about the code is the hardest drift to notice: both
# sides look right on their own. A Phase 1 column really did get written into
# the shipped-schema section.
#
# The regexes match the backtick with `.` on purpose — a literal backtick here
# is command-substituted by the shell when selftest evals the injection, which
# silently turns the whole command into a no-op.
inject "D30 이 마이그레이션에 없는 컬럼을 적음" docs/30-data-model.md \
	'perl -pi -e "s/display_name/ghost_col/ if /^. .display_name. ./" docs/30-data-model.md' \
	'이 마이그레이션에 없는 컬럼을 적었다: users.ghost_col'
inject "마이그레이션에 있는 컬럼이 D30 에서 빠짐" docs/30-data-model.md \
	'perl -ni -e "print unless /^. .display_name. ./" docs/30-data-model.md' \
	'에 없는 컬럼: users.display_name'
# Phase 1 turned ten documented tables into real SQL. The check now follows
# every CREATE TABLE, so drift in a table that is not `users` must fail too —
# the old version only ever compared users against 00001.
inject "Phase 1 테이블의 컬럼이 D30 과 어긋남" internal/migrations/00004_content.sql \
	'perl -pi -e "s/^(\\s+template   text.*)\$/\$1\\n    author_id  uuid,/" internal/migrations/00004_content.sql' \
	'에 없는 컬럼: pages.author_id'
inject "마이그레이션이 만드는 테이블에 D30 정의가 없음" docs/30-data-model.md \
	'perl -pi -e "s/^..(.)menus(.)../**\${1}menus_renamed\${2}**/" docs/30-data-model.md' \
	'만드는 테이블인데 docs/30-data-model.md 에 정의가 없다: menus'
# **DROP COLUMN 을 따라가는지 본다.** 앞선 판의 파서는 CREATE/ADD 만 모아
# sort -u 했다 — 지운 컬럼을 뺄 자리가 없어 한 번 만들어진 컬럼은 영원히
# 「있어야 하는 컬럼」이었다. 00020(이 저장소 최초의 DROP COLUMN)이 그것을
# 처음 건드렸고, 맹점의 모양이 특히 나빴다: **틀린 문서를 통과시키고 옳은
# 문서를 막는다.** 아래 두 주입이 양쪽 방향을 각각 잡는다.
#
# ① 컬럼을 지웠는데 문서가 그대로면 실패해야 한다.
inject "컬럼을 지웠는데 D30 이 그대로" internal/migrations/00019_user_fields.sql \
	'printf "\n-- +goose Up\nALTER TABLE users DROP COLUMN display_name;\n" >> internal/migrations/00019_user_fields.sql' \
	'이 마이그레이션에 없는 컬럼을 적었다: users.display_name'
# ①' `DROP COLUMN IF EXISTS` 도 같아야 한다. 번호를 옮긴 마이그레이션은
#     이 형태를 쓰는데(00020), 파서가 `IF` 를 컬럼 이름으로 읽으면 삭제를
#     놓치고 ① 이 잡던 것을 그대로 통과시킨다.
inject "IF EXISTS 로 지웠는데 D30 이 그대로" internal/migrations/00019_user_fields.sql \
	'printf "\n-- +goose Up\nALTER TABLE users DROP COLUMN IF EXISTS display_name;\n" >> internal/migrations/00019_user_fields.sql' \
	'이 마이그레이션에 없는 컬럼을 적었다: users.display_name'
# ② 지운 뒤 문서도 고치면 통과해야 한다 — 파서가 삭제를 따라간다는 증거다.
#    ①만 두면 「전부 실패로 만드는」 파서도 통과하므로 짝으로 둔다.
ignored "컬럼을 지우고 D30 도 고치면 통과한다" "internal/migrations/00019_user_fields.sql docs/30-data-model.md" \
	'printf "\n-- +goose Up\nALTER TABLE users DROP COLUMN display_name;\n" >> internal/migrations/00019_user_fields.sql &&
	 perl -ni -e "print unless /^. .display_name. ./" docs/30-data-model.md'
# D82 runs D81 as a loop: next-task.sh picks the task whose prerequisites are
# all done. A dangling prerequisite makes it wait on nothing, a cycle deadlocks
# it with no explanation, and a row marked done without its deliverable makes
# the remaining count a lie.
inject "선행이 표에 없는 작업을 가리킴" docs/81-work-breakdown.md \
	'perl -pi -e "s/^(\\| W1-07 \\| 권한 판정 순수 함수[^|]*\\|)[^|]*\\|/\$1 W1-99 |/" docs/81-work-breakdown.md' \
	'선행 W1-99 가 표에 없다'
inject "선행 관계에 순환이 생김" docs/81-work-breakdown.md \
	'perl -pi -e "s/^(\\| W1-03 \\| RBAC 스키마[^|]*\\|)[^|]*\\|/\$1 W1-13 |/" docs/81-work-breakdown.md' \
	'선행 관계에 순환이 있다'
inject "완료로 표시했는데 산출물이 없음" docs/81-work-breakdown.md \
	'perl -pi -e "s{^(\\| W1-03 \\|[^|]*\\|[^|]*\\|) .00002_rbac[.]sql. \\|}{\$1 \x60 00002_ghost.sql\x60 |}" docs/81-work-breakdown.md' \
	'산출물이 없다'
inject "요약표 합계가 실제 작업 수와 다름" docs/81-work-breakdown.md \
	'perl -pi -e "s/\\| \\*\\*합계\\*\\* \\| \\*\\*(\\d+)\\*\\*/qq(| **합계** | **) . (\$1-1) . qq(**)/e" docs/81-work-breakdown.md' \
	'요약표 합계'
inject "요약표 Phase 작업 수가 실제와 다름" docs/81-work-breakdown.md \
	'perl -pi -e "s/^(\\| Phase 3 — 커머스 \\| )(\\d+)( \\|)/qq(\$1) . (\$2-1) . qq(\$3)/e" docs/81-work-breakdown.md' \
	'요약표 W3 작업 수'
# D20's package list is where someone reads to decide where new code goes.
# W1-02 asked for a one-time re-check; a one-time look is worth nothing the next
# time a package appears, so both directions run every build.
inject "D20 이 없는 패키지를 현재 구조로 적음" docs/20-architecture.md \
	'perl -pi -e "s|^(  migrations/)|  ghostpkg/           없는 패키지\\n\$1|" docs/20-architecture.md' \
	'없는 패키지를 현재 구조로 적었다: internal/ghostpkg'
inject_new "새 패키지가 D20 에 없음" internal/ghostpkg/x.go \
	'mkdir -p internal/ghostpkg && printf "package ghostpkg\\n" > internal/ghostpkg/x.go' \
	'internal/ghostpkg 가 docs/20-architecture.md 「패키지 구조」에 없다'
# The boot self-check trusts screens.go to say what D11 declares. A copy that
# drifts makes that check confidently wrong in both directions, so both are
# injected: an entry the doc does not have, and a doc screen the map lost.
inject "인벤토리 유형이 D11 과 다름" internal/app/screens.go \
	'perl -pi -e "s/^(\\t\"P-101\": SC)2,/\${1}5,/" internal/app/screens.go' \
	'internal/app/screens.go 의 항목이 docs/11-screens.md 과 다르다: P-101'
inject "D11 화면이 인벤토리에 없음" internal/app/screens.go \
	'perl -ni -e "print unless /^\\t\"A-601\":/" internal/app/screens.go' \
	'docs/11-screens.md 의 화면이 internal/app/screens.go 에 없다: A-601'
# Phase 마다 시드 파일이 하나씩 는다. 검사가 첫 파일만 읽으면 뒤의 시드는
# D15 와 대조되지 않은 채 지나간다 — perl 에 여러 파일을 넘기고 <> 로 슬러프
# 하면 첫 `-- +goose Down` 에서 잘려 정확히 그렇게 된다.
inject "Phase 2 시드의 부여가 D15 와 다름" internal/migrations/00009_board_seed.sql \
	"perl -0777 -pi -e \"s/^\\s*\\('operator', 'board\\.view'\\),\\n//m\" internal/migrations/00009_board_seed.sql" \
	'심지 않았다: grant/operator/board.view'
inject "Phase 2 시드가 스코프 권한을 전역 부여" internal/migrations/00009_board_seed.sql \
	"perl -0777 -pi -e \"s/(\\('operator', 'board\\.view'\\),)/('member',   'post.read'),\\n    \\1/\" internal/migrations/00009_board_seed.sql" \
	'없는 것을 심는다: grant/member/post.read'
inject "화면에 작업 항목이 없음" docs/81-work-breakdown.md \
	'perl -pi -e "s/\\(P-511~P-513\\)/(P-511~P-512)/" docs/81-work-breakdown.md' \
	'작업 항목이 없는 화면: P-513'
inject "고아 화면 (상세 문서에 언급 없음)" docs/13-screens-admin.md \
	'perl -pi -e "s/A-601/A-6zz/g" docs/13-screens-admin.md' \
	'고아 화면 — docs/13-screens-admin.md 에 언급이 없다: A-601'

# Input spec (D19): a state-changing screen without one is a form whose
# validation gets invented while it is being written.
inject "상태변경 화면인데 입력 명세가 없음" docs/19-screen-io.md \
	'perl -pi -e "s/^### P-101\b/### P-1zz/" docs/19-screen-io.md' \
	"상태변경 화면인데 입력 명세가 없다: P-101"
inject "D19 가 존재하지 않는 화면을 명세" docs/19-screen-io.md \
	'printf "\n### P-992 유령 화면\n\n본문\n" >> docs/19-screen-io.md' \
	'없는 화면을 docs/19-screen-io.md 가 명세한다: P-992'
inject "D19 절 제목 형식이 깨져 하나도 못 읽음" docs/19-screen-io.md \
	'perl -pi -e "s/^### ([PA]-\d{3})/### \[\$1\]/" docs/19-screen-io.md' \
	'화면 절을 하나도 찾지 못했다'
# D19 restates its own scope three ways. Two screens were added to the sections
# and to every other document while D19's headline count and 대상 table stayed
# behind — 15-1 compares D19 against D11 and never notices.
inject "D19 대상 표가 자기가 명세한 화면을 빠뜨림" docs/19-screen-io.md \
	'perl -pi -e "s{^(\\| A-5xx )\\((\\d+)\\)( \\|.*) A-\\d{3} \\|\$}{sprintf(qq[%s(%d)%s |], \$1, \$2-1, \$3)}e" docs/19-screen-io.md' \
	'대상 표에 올리지 않은 화면: A-'
inject "D19 대역 행의 선언 개수가 실제와 다름" docs/19-screen-io.md \
	'perl -pi -e "s{^(\\| A-5xx )\\((\\d+)\\)}{sprintf(qq[%s(%d)], \$1, \$2+1)}e" docs/19-screen-io.md' \
	'대역 A-5xx 의 선언 개수가 실제와 다르다'
inject "D19 머리말의 화면 개수가 절 수와 다름" docs/19-screen-io.md \
	'perl -pi -e "s{^## 공개 화면 \\((\\d+)\\)}{sprintf(qq[## 공개 화면 (%d)], \$1-1)}e" docs/19-screen-io.md' \
	'가 그 구간의 실제 값'
# A wrong number that is itself a real count: the whole-document total, written
# over the public figure. Set membership passed this — the check now binds each
# figure to the region it appears in. **관리자 개수를 쓰지 않는다**: 두 구간이 같은
# 수(36·36, 2026-10-21 A-210)가 되자 바꿔 써도 그대로라 아무것도 심지 못했다. 합은
# 관리자 화면이 하나라도 있는 한 공개 개수와 다르다.
inject "D19 개수가 다른 구간의 실제 값으로 바뀜" docs/19-screen-io.md \
	'perl -0777 -pi -e "my (\$p) = /^## 공개 화면 \\((\\d+)\\)/m; my (\$a) = /^## 관리자 화면 \\((\\d+)\\)/m; my \$t = \$p + \$a; s/^## 공개 화면 \\(\\d+\\)/## 공개 화면 (\$t)/m" docs/19-screen-io.md' \
	'가 그 구간의 실제 값'
inject "D19 개수 진술이 하나도 남지 않음" docs/19-screen-io.md \
	'perl -pi -e "s/화면|대상/스크린/g" docs/19-screen-io.md' \
	'화면 개수 진술을 하나도 읽지 못했다'
# The class and the permission are written twice, in D11 and again in D19.
# Two hand-written copies drift (M9), and this pair drifting means the
# validation spec defends a screen that is locked differently.
inject "D19 의 보안 유형이 D11 과 다름" docs/19-screen-io.md \
	'perl -pi -e "s/SC-5/SC-4/ if /^### A-201 /" docs/19-screen-io.md' \
	'A-201 머리줄이 docs/11-screens.md 과 다르다'
inject "D19 의 요구 권한이 D11 과 다름" docs/19-screen-io.md \
	'perl -pi -e "s/settings\.update/theme.activate/ if /^### A-201 /" docs/19-screen-io.md' \
	'A-201 머리줄이 docs/11-screens.md 과 다르다'
# D80's 기획 완결성 table answers "얼마나 됐나" with numbers copied by hand from
# other documents. Five of them were stale for two days while `make check` was
# green (.ai/MISTAKES.md M12).
inject "D80 기획 완결성 표의 숫자가 낡음" docs/80-roadmap.md \
	'perl -pi -e "s{화면 인벤토리 \\((\\d+)개\\)}{sprintf(qq[화면 인벤토리 (%d개)], \$1-1)}e" docs/80-roadmap.md' \
	'11-screens.md 행의 숫자가 문서에서 센 값과 다르다'
inject "D80 기획 완결성 표에서 숫자가 통째로 사라짐" docs/80-roadmap.md \
	'perl -pi -e "s{\\(FR \\d+ / NFR \\d+\\)}{}" docs/80-roadmap.md' \
	'10-requirements.md 행의 숫자가 문서에서 센 값과 다르다: [없음]'
# Same two numbers, wrong order. Set membership called this correct.
inject "D80 표의 두 숫자가 자리만 뒤바뀜" docs/80-roadmap.md \
	'perl -pi -e "s{\\(FR (\\d+) / NFR (\\d+)\\)}{(FR \$2 / NFR \$1)}" docs/80-roadmap.md' \
	'10-requirements.md 행의 숫자가 문서에서 센 값과 다르다'
inject "D80 기획 완결성 표를 찾지 못함" docs/80-roadmap.md \
	'perl -pi -e "s/^## 기획 완결성.*/## 진행 상황/" docs/80-roadmap.md' \
	'기획 완결성 표에서 숫자를 가진 행을 하나도 읽지 못했다'
# The RBAC seed is D15 §2.2/§2.5 copied into INSERTs. D81's own risk table says
# the mitigation is to parse the document and compare — a second hand-written
# copy is the M9/M11/M12 failure, and here it would silently lock a role out of
# a screen, because permissions carry no implication (D15 §2.1).
inject "시드가 D15 의 부여를 빠뜨림" internal/migrations/00003_rbac_seed.sql \
	'perl -ni -e "print unless /.operator., .role\\.view./" internal/migrations/00003_rbac_seed.sql' \
	'있는 것을 심지 않았다: grant/operator/role.view'
inject "시드가 D15 에 없는 부여를 심음" internal/migrations/00003_rbac_seed.sql \
	'perl -pi -e "s{^(    \\(.editor.,   .page\\.view.\\),)\$}{\$1\\n    (\x27member\x27,   \x27page.view\x27),}" internal/migrations/00003_rbac_seed.sql' \
	'없는 것을 심는다: grant/member/page.view'
# 시드가 밝힌 Phase 는 1·2·3·6 이다 (00031 이 6). 9 로 옮기면 그 권한은 아직 심지 않아야 한다.
#
# 예전에는 3, 그다음 4 로 옮겼다. 그 Phase 의 시드가 생길 때마다 이동이 더 이상 위반이
# 아니게 되어 이 주입이 잡히지 않았다 — 두 번 다 selftest 가 그것을 잡아 줬다. 그래서
# 이제는 어떤 Phase 도 쓰지 않는 번호로 옮긴다.
inject "D15 가 권한을 아직 시드 없는 Phase 로 옮김" docs/15-access-control.md \
	'perl -pi -e "s{^(\\| .menu\\.manage. \\|[^|]*\\|[^|]*\\|)\\s*1\\s*(\\|)}{\${1} 9 \$2}" docs/15-access-control.md' \
	'없는 것을 심는다: grant/operator/menu.manage'
# 시드가 스스로 밝힌 Phase 표시가 사라지면 대조 범위를 정할 수 없다.
inject "시드에 Phase 표시가 없음" internal/migrations/00015_commerce_seed.sql \
	'perl -pi -e "s/^-- Phase 3 권한.*/-- 권한./" internal/migrations/00015_commerce_seed.sql' \
	'표시가 없다 (대조 범위를 정할 수 없다)'
inject "D15 매트릭스에서 부여가 사라졌는데 시드가 그대로" docs/15-access-control.md \
	'perl -pi -e "if (/^### 2\\.5 /) { \$i = 1 } elsif (\$i && /^### /) { \$i = 0 } s/●/ / if \$i && /^\\| .menu\\.manage. \\|/" docs/15-access-control.md' \
	'없는 것을 심는다: grant/operator/menu.manage'
inject "정의되지 않은 권한을 화면이 요구" docs/11-screens.md \
	'perl -pi -e "s/\| 권한:log\.view \|/| 권한:nosuch.perm |/" docs/11-screens.md' \
	'정의되지 않은 권한을 화면이 요구한다: nosuch.perm'
inject "권한이 존재하지 않는 화면을 지목" docs/15-access-control.md \
	'perl -pi -e "s/\| A-601 \|/| A-999 |/" docs/15-access-control.md' \
	'권한 log.view 가 존재하지 않는 화면을 가리킨다: A-999'
inject "권한↔화면 대응이 한쪽에만 있음" docs/15-access-control.md \
	'perl -pi -e "s/\| P-203, P-204, P-211 \|/| P-203, P-211 |/" docs/15-access-control.md' \
	'post.read 행이 P-204 를 사용 화면으로 적지 않았다'
# Delete the row from the §2.5 seed matrix only (its cells are empty or ●),
# leaving the §2.2 definition intact — otherwise a different check fires and
# this case would never exercise the drift detector it is written for.
inject "시드 매트릭스에서만 권한 한 줄 누락" docs/15-access-control.md \
	'perl -ni -e "print unless /^\| \`log\.view\` \|(\s*\|)+\s*\$/ || /^\| \`log\.view\` \|[ ●|]*\$/" docs/15-access-control.md' \
	'권한이 2.5 시드 매트릭스에 없다: log.view'

# handlerJudged 는 부팅 경고를 끄는 목록이다. 판정하지 않는 권한을 여기 적으면
# 죽은 권한이 조용히 숨으므로, 적기만 한 것이 걸려야 한다.
inject "판정하지 않는 권한을 handlerJudged 에 적음" internal/app/screens.go \
	'perl -0pi -e "s/\\t.comment\\.moderate.: true,/\\t\\x22comment.moderate\\x22: true,\\n\\t\\x22nosuch.perm\\x22:  true,/" internal/app/screens.go' \
	'handlerJudged 에 적혔는데 핸들러가 판정하지 않는다: nosuch.perm'

# 목록 자체를 못 읽으면 「전부 판정된다」가 아니라 실패여야 한다.
inject "handlerJudged 를 못 읽음" internal/app/screens.go \
	'perl -0pi -e "s/var handlerJudged = map/var handlerJudgedRenamed = map/" internal/app/screens.go' \
	'handlerJudged 를 읽지 못했다'

# docs/schema.sql 이 마이그레이션보다 뒤처지면 잡아야 한다. 이 파일은 손으로
# 유지하는 사본이고, 사본이 조용히 어긋나는 것이 바로 이 검사를 만든 이유다.
inject "재생성 안 된 schema.sql" docs/schema.sql \
	'perl -0ni -e "s/^CREATE TABLE public\\.settings/CREATE TABLE public.settings_renamed/m; print" docs/schema.sql' \
	'docs/schema.sql 에 없는 테이블: settings'

# 검사가 헛도는 경우 — 파일이 통째로 없으면 「전부 담고 있다」가 아니라 실패다.
cp "$REPO/docs/schema.sql" "$TMP/schema-backup"
rm -f "$REPO/docs/schema.sql"
detected "schema.sql 없음" "docs/schema.sql 이 없다"
cp "$TMP/schema-backup" "$REPO/docs/schema.sql"

# The legacy-id marker must exempt exactly the line it is on — no more.
cp "$REPO/docs/40-theme.md" "$TMP/backup"
printf '\n옛 형식 D3.1 인용 <!-- checkdocs:allow-legacy-id -->\n' >>"$REPO/docs/40-theme.md"
if sh "$REPO/scripts/checkdocs.sh" >/dev/null 2>&1; then
	ok "마커가 붙은 줄은 통과"
else
	err "마커가 붙은 줄을 여전히 위반으로 본다"
fi
cp "$TMP/backup" "$REPO/docs/40-theme.md"

echo "selftest: 테스트 실행 검사기 (check-testrun.sh)"

CTR=$ROOT/scripts/check-testrun.sh

# expect_ctr <expected-exit> <name> <canned go test -v output>
expect_ctr() {
	printf '%s' "$3" | sh "$CTR" >/dev/null 2>&1
	code=$?
	if [ "$code" -eq "$1" ]; then
		ok "$2 → exit $code"
	else
		err "$2 → exit $code, want $1"
	fi
}

# `go test` exits 0 for all of these, which is exactly why they are checked.
expect_ctr 1 "이름 필터가 아무것도 못 고름" \
	'ok  	pkg	0.1s [no tests to run]
'
expect_ctr 1 "전부 SKIP" \
	'=== RUN TestA
--- SKIP: TestA (0.00s)
ok  	pkg	0.1s
'
expect_ctr 1 "하위 테스트만 SKIP" \
	'=== RUN TestA
--- PASS: TestA (0.00s)
    --- SKIP: TestA/sub (0.00s)
ok  	pkg	0.1s
'
expect_ctr 1 "PASS/FAIL 한 건도 없음" \
	'ok  	pkg	0.1s
'
expect_ctr 0 "정상 실행" \
	'=== RUN TestA
--- PASS: TestA (0.00s)
--- PASS: TestB (0.00s)
ok  	pkg	0.1s
'
# `[no test files]` and `[no tests to run]` look alike and mean opposite things:
# the first is a package with nothing to test, the second is a filter that
# selected nothing. Conflating them makes the checker either useless or noisy.
expect_ctr 0 "테스트 없는 패키지가 섞여도 오탐 없음" \
	'=== RUN TestA
--- PASS: TestA (0.00s)
ok  	github.com/x/a	0.1s
?   	github.com/x/b	[no test files]
'
expect_ctr 1 "전부 테스트 없는 패키지" \
	'?   	github.com/x/a	[no test files]
?   	github.com/x/b	[no test files]
'
expect_ctr 1 "FAIL 만 있어도 실행은 인정, SKIP 이 있으면 거부" \
	'=== RUN TestA
--- FAIL: TestA (0.00s)
--- SKIP: TestB (0.00s)
FAIL	github.com/x/a	0.1s
'
expect_ctr 0 "FAIL 만 있으면 검사기는 통과 (실패 판정은 go test 몫)" \
	'=== RUN TestA
--- FAIL: TestA (0.00s)
FAIL	github.com/x/a	0.1s
'

echo "selftest: CHANGELOG 마이그레이션 검사 (checkdocs)"

# 새 마이그레이션이 CHANGELOG 없이 들어오는 것을 잡는가. 목록을 하드코딩하면
# 이 주입이 통과해 버리므로, 그 사실을 여기서 고정한다.
# **`detected` 를 쓴다.** 파이프로 grep 하면 파이프라인의 종료 코드가 grep 의
# 것이 되어, checkdocs 가 위반을 출력하고도 exit 0 을 내는 M3 재발을 놓친다.
# `detected` 는 출력·종료 코드·**어느 검사가 잡았는지**를 함께 본다.
cp "$REPO/CHANGELOG.md" "$TMP/cl.bak"
touch "$REPO/internal/migrations/09999_selftest_probe.sql"
detected "CHANGELOG 에 없는 마이그레이션" "없는 마이그레이션: 09999_selftest_probe.sql"
rm -f "$REPO/internal/migrations/09999_selftest_probe.sql"

sed 's/백업 복원/되돌리기/g' "$TMP/cl.bak" > "$REPO/CHANGELOG.md"
detected "다운그레이드 경로 누락" "다운그레이드 경로"
cp "$TMP/cl.bak" "$REPO/CHANGELOG.md"

echo "selftest: 릴리즈 검증기 (verify-release.sh)"

# 이 검사기는 **없는 것을 통과시키지 않는다** 가 전부다. 실제 docker 실행은
# `make release` 가 하고, 여기서는 그 앞의 거부들이 실제로 거부하는지 본다.
VR_DIR=$TMP/vr
mkdir -p "$VR_DIR/scripts" "$VR_DIR/dist"
cp "$ROOT/scripts/verify-release.sh" "$VR_DIR/scripts/"

run_vr() {  # $1=PATH 오버라이드("-" 면 그대로)
	if [ "$1" = "-" ]; then
		vr_out=$(cd "$VR_DIR" && VERSION=v9.9.9 sh scripts/verify-release.sh 2>&1) && vr_code=0 || vr_code=$?
	else
		vr_out=$(cd "$VR_DIR" && PATH="$1" VERSION=v9.9.9 sh scripts/verify-release.sh 2>&1) && vr_code=0 || vr_code=$?
	fi
}

# 산출물이 없으면 실패한다. "빌드를 안 했다" 가 조용한 성공이 되면 안 된다.
# **어느 이유로 거부했는지 본다** (M10). exit 코드만 보면 docker 가 없는
# 기계에서 docker 가드가 대신 잡고, 산출물 검사는 증명되지 않은 채 남는다 —
# `make check` 는 오프라인에서도 돌아야 하므로 그 환경이 정상 경로다.
run_vr -
if [ "$vr_code" -ne 0 ] && printf '%s' "$vr_out" | grep -q "가 없다"; then
	ok "산출물이 없으면 거부한다 → exit $vr_code"
elif [ "$vr_code" -ne 0 ]; then
	err "M10 — 다른 이유로 거부했다 (산출물 검사가 증명되지 않았다): $vr_out"
else
	err "산출물이 없는데 통과했다"
fi

# docker 가 없으면 **건너뛰지 않고 실패한다** — "검증했다" 와 "검증할 수
# 없었다" 를 같은 exit 0 으로 두면 게이트가 아니다.
#
# **docker 만 없는 PATH 를 실제로 만든다.** 앞선 두 판이 모두 환경을 가정해
# CI 에서만 틀렸다:
#   · `PATH=/usr/bin:/bin` — macOS 는 docker 가 /usr/local/bin 이라 통했지만
#     Ubuntu 는 /usr/bin/docker 라 그대로 보인다.
#   · 앞자리에 실행 불가 shim — `command -v` 는 실행 불가 항목을 **건너뛰고
#     PATH 를 계속 훑어** 진짜 docker 를 찾는다.
# 그래서 가리는 대신 없앤다: 실행 가능한 것만 심링크로 모으고 docker 만 뺀다.
NO_DOCKER=$TMP/no-docker
mkdir -p "$NO_DOCKER"
nd_ifs=$IFS
IFS=:
for nd_dir in $PATH; do
	IFS=$nd_ifs
	[ -d "$nd_dir" ] || continue
	for nd_f in "$nd_dir"/*; do
		nd_b=${nd_f##*/}
		[ "$nd_b" = docker ] && continue
		# **`-x` 는 디렉터리에도 참이다** (탐색 가능). 파일만 건다 — 아니면
		# PATH 항목 안의 하위 디렉터리가 명령 이름으로 심링크된다.
		[ -f "$nd_f" ] || continue
		[ -x "$nd_f" ] || continue
		[ -e "$NO_DOCKER/$nd_b" ] && continue
		ln -s "$nd_f" "$NO_DOCKER/$nd_b" 2>/dev/null
	done
	IFS=:
done
IFS=$nd_ifs
# **만든 것이 의도대로인지 먼저 확인하고, 아니면 아래를 돌리지 않는다.**
# 깨진 PATH 로 돌린 검사는 자기만의 ok/err 를 찍는데 그 판정은 무의미하다 —
# 의도한 검사가 다른 이유로 통과·실패하는 M10 이고, 이 파일이 `run_vr -` 와
# `detected()` 에서 이미 경계하는 바로 그 모양이다. 전체는 fail=1 로 빨간불이
# 되지만, 그 옆에 무관한 ✓ 가 함께 찍히면 다음 사람이 무엇이 증명됐는지 읽지
# 못한다. 실패를 세는 것과 무엇이 증명됐는지 말하는 것은 다른 일이다.
no_docker_ok=yes
if PATH=$NO_DOCKER command -v docker >/dev/null 2>&1; then
	err "docker 없는 PATH 를 만들지 못했다 (docker 가 여전히 보인다)"
	no_docker_ok=no
elif ! PATH=$NO_DOCKER command -v sh >/dev/null 2>&1; then
	err "docker 없는 PATH 에 sh 조차 없다 — 스크립트가 docker 검사에 닿지 못한다"
	no_docker_ok=no
else
	ok "docker 만 없는 PATH 를 만들었다 (sh 는 있다)"
fi

if [ "$no_docker_ok" = no ]; then
	err "docker 부재 검사 2 건을 돌리지 않았다 — 깨진 PATH 위의 판정은 무의미하다"
else
	run_vr "$NO_DOCKER"
	if [ "$vr_code" -ne 0 ] && printf '%s' "$vr_out" | grep -q "docker"; then
		ok "docker 가 없으면 건너뛰지 않고 거부한다"
	else
		err "docker 없이 통과했다 (exit $vr_code)"
	fi
fi

echo "selftest: DB 단언 미실행 경고 (report-skips.sh)"

# report-skips.sh 는 게이트가 아니라 알림이다. 그래서 두 가지를 확인한다:
# 경고가 실제로 나오는가, 그리고 **go test 의 판정을 가리지 않는가**.
#
# go test 를 가짜로 세워 둔다 — 진짜를 돌리면 selftest 가 몇 분짜리가 된다.
RS_BIN=$TMP/rs-bin
mkdir -p "$RS_BIN"
cat > "$RS_BIN/go" <<'FAKEGO'
#!/bin/sh
echo "ok  	pkg	0.1s"
exit ${FAKE_GO_EXIT:-0}
FAKEGO
chmod +x "$RS_BIN/go"

# run_rs <dsn-value|-> ; prints output, sets rs_code
run_rs() {
	if [ "$1" = "-" ]; then
		rs_out=$(PATH="$RS_BIN:$PATH" env -u ONDOLITH_TEST_DSN sh "$ROOT/scripts/report-skips.sh" 2>&1) && rs_code=0 || rs_code=$?
	else
		rs_out=$(PATH="$RS_BIN:$PATH" ONDOLITH_TEST_DSN="$1" sh "$ROOT/scripts/report-skips.sh" 2>&1) && rs_code=0 || rs_code=$?
	fi
}

run_rs -
if printf '%s' "$rs_out" | grep -q "ONDOLITH_TEST_DSN 없음"; then
	ok "DSN 이 없으면 경고한다"
else
	err "DSN 이 없는데 경고가 없다 — 게이트가 전부 돌았다고 읽힌다"
fi

run_rs "postgres://x/y"
if printf '%s' "$rs_out" | grep -q "ONDOLITH_TEST_DSN 없음"; then
	err "DSN 이 있는데 경고했다"
else
	ok "DSN 이 있으면 조용하다"
fi

# 경고는 알림이지 판정이 아니다. go test 가 실패하면 그대로 실패해야 한다.
FAKE_GO_EXIT=1
export FAKE_GO_EXIT
run_rs -
if [ "$rs_code" -eq 1 ]; then
	ok "go test 실패를 그대로 전달한다"
else
	err "go test 가 실패했는데 exit $rs_code — 경고 스크립트가 판정을 삼켰다"
fi
unset FAKE_GO_EXIT

# integration.sh must never exit 0 without having actually run the DB tests.
#
# It used to guarantee that by refusing whenever ONDOLITH_TEST_DSN was unset. It
# now starts a local container instead, so the guarantee moves: with no DSN and
# no docker there is no database to be had, and it must fail rather than report
# success. The path WITH docker is exercised by `make test-integration` itself.
#
# $NO_DOCKER 는 docker 만 빠진 PATH 다 (위에서 만들고, 실제로 그런지 확인했다).
# `/usr/bin:/bin` 으로 지우려던 앞선 판은 macOS 에서만 통했다 — Ubuntu 는
# /usr/bin/docker 라 그대로 보였고, CI 에서 이 검사가 계속 빨간불이었다.
# PATH 를 통째로 비우면 안 된다: 스크립트가 docker 검사에 닿기 전에 `dirname`
# 이 없어 죽고, 그러면 엉뚱한 이유로 통과한다 (M10). 아래에서 어느 분기가
# 돌았는지를 출력으로 확인하는 것이 그 대비다.
#
# 위 사전조건이 깨졌으면 여기도 돌리지 않는다 — 깨진 PATH 위에서 나온 ok/err 는
# 무엇도 증명하지 않는다.
if [ "$no_docker_ok" = no ]; then
	err "integration.sh 의 DB 부재 검사를 돌리지 않았다 (docker 없는 PATH 를 만들지 못했다)"
else
	out=$(unset ONDOLITH_TEST_DSN; PATH=$NO_DOCKER; export PATH;
		/bin/sh "$ROOT/scripts/integration.sh" 2>&1)
	code=$?
	case "$out" in
	*"docker 가 없다"*) reason=docker ;;
	*) reason=other ;;
	esac
	if [ "$code" -eq 0 ]; then
		err "integration.sh 가 DB 없이 통과했다"
	elif [ "$reason" != docker ]; then
		err "integration.sh 가 실패하긴 했으나 docker 부재 때문이 아니다: $out"
	else
		ok "integration.sh 는 DB 를 얻지 못하면 거부한다"
	fi
fi

echo "selftest: 작업 선택기 (next-task.sh)"

# next-task.sh drives the loop in D82, so its exit code is the signal that says
# "keep going", "stop, done", or "stop, broken". If all three were 0 an
# automated loop could not tell finished from deadlocked — the same shape of
# silent success as M3.
#
# Fixtures rather than mutations of the real 123-task table: a deadlock needs
# EVERY remaining task blocked, which a one-line edit to the real document
# cannot produce, and an injection that fails to inject proves nothing (M10).
NT=$ROOT/scripts/next-task.sh

# expect_nt <expected-exit> <name> <docs/81 body>
expect_nt() {
	fix=$TMP/nt
	rm -rf "$fix"
	mkdir -p "$fix/docs" "$fix/scripts"
	printf '# D81. 작업 분해\n\n| ID | 작업 | 선행 | 산출물 | 완료 기준 |\n|---|---|---|---|---|\n%s' "$3" \
		>"$fix/docs/81-work-breakdown.md"
	cp "$NT" "$fix/scripts/next-task.sh"
	sh "$fix/scripts/next-task.sh" >/dev/null 2>&1
	code=$?
	if [ "$code" -eq "$1" ]; then
		ok "$2 → exit $code"
	else
		err "$2 → exit $code, want $1"
	fi
}

expect_nt 0 "착수 가능한 작업이 있다" \
	'| W1-01 | 첫 작업 | — | `a.sql` | 기준 |
'
expect_nt 0 "선행이 완료된 작업을 고른다" \
	'| W1-01 | 첫 작업 **(완료 — x)** | — | `a.sql` | 기준 |
| W1-02 | 둘째 작업 | W1-01 | `b.sql` | 기준 |
'
expect_nt 2 "남은 작업이 없다" \
	'| W1-01 | 첫 작업 **(완료 — x)** | — | `a.sql` | 기준 |
'
expect_nt 3 "남았는데 전부 서로를 기다린다 (교착)" \
	'| W1-01 | 첫 작업 | W1-02 | `a.sql` | 기준 |
| W1-02 | 둘째 작업 | W1-01 | `b.sql` | 기준 |
'
expect_nt 1 "표를 하나도 읽지 못한다" \
	'| W1-01 : 첫 작업 : — : `a.sql` : 기준 |
'
# A prerequisite outside the table must not block forever: D81 has rows whose
# 선행 names a release, not a task ("Phase 1 릴리즈").
expect_nt 0 "표 밖 선행은 착수를 막지 않는다" \
	'| W2-01 | 첫 작업 | Phase 1 릴리즈 | `a.sql` | 기준 |
'

echo "selftest: 테스트 DB 관리 (testdb.sh)"

# testdb.sh hands the DB-backed tests their DSN, and those tests open with
# DROP SCHEMA public CASCADE. The branches checked here are the ones that must
# not silently do nothing: an unknown subcommand, and a machine with no docker.
#
# The docker-dependent paths (create / reuse / refuse a port someone else holds)
# need a daemon, so they are exercised by `make test-integration` itself rather
# than here — `make check` has to run offline.
TDB=$ROOT/scripts/testdb.sh

# expect_tdb <expected-exit> <name> <args> [PATH override]
expect_tdb() {
	if [ $# -ge 4 ]; then
		# /bin/sh by absolute path: with PATH emptied the shell itself would not
		# be found and the run would exit 127 before reaching the script.
		( PATH=$4 && export PATH && /bin/sh "$TDB" $3 ) >/dev/null 2>&1
	else
		sh "$TDB" $3 >/dev/null 2>&1
	fi
	code=$?
	if [ "$code" -eq "$1" ]; then
		ok "$2 → exit $code"
	else
		err "$2 → exit $code, want $1"
	fi
}

expect_tdb 0 "dsn 은 띄우지 않고 출력만 한다" dsn
expect_tdb 2 "모르는 하위 명령은 거부한다" bogus
# An empty PATH removes docker. Without the guard the script would run
# `docker inspect`, get "command not found", and wait 60 seconds on a container
# that can never exist — the failure this branch replaces.
expect_tdb 1 "docker 가 없으면 즉시 중단한다" up /nonexistent-bin

# The DSN it prints must be the one it starts: if these drifted apart the tests
# would connect somewhere the script never created.
if [ "$(sh "$TDB" dsn)" = "postgres://ondolith:ondolith@127.0.0.1:55432/ondolith?sslmode=disable" ]; then
	ok "dsn 출력이 스크립트가 띄우는 컨테이너와 일치"
else
	err "dsn 출력이 기대와 다르다: $(sh "$TDB" dsn)"
fi

echo "selftest: gofmt 훅"

HOOK=$ROOT/.claude/hooks/gofmt-on-write.sh

hook_exit() {
	printf '%s' "$1" | sh "$HOOK" >/dev/null 2>&1
	echo $?
}

for case_name in '깨진 JSON:not json' '빈 입력:' '빈 객체:{}' \
	'file_path 없음:{"tool_input":{}}' \
	'없는 파일:{"tool_input":{"file_path":"/nonexistent/x.go"}}'; do
	label=${case_name%%:*}
	payload=${case_name#*:}
	code=$(hook_exit "$payload")
	if [ "$code" -eq 0 ]; then
		ok "훅이 조용히 통과: $label"
	else
		err "훅이 exit $code — 훅 오류 알림을 유발한다: $label"
	fi
done

UGLY=$TMP/ugly.go
printf 'package x\n\nfunc  F( )  {\nvar a  int\n_ = a\n}\n' >"$UGLY"
code=$(hook_exit "{\"tool_input\":{\"file_path\":\"$UGLY\"}}")
if [ "$code" -ne 0 ]; then
	err "훅이 Go 파일에서 exit $code"
elif [ -n "$(gofmt -l "$UGLY")" ]; then
	err "훅이 Go 파일을 포맷하지 않았다"
else
	ok "훅이 Go 파일을 포맷했다"
fi

NOTGO=$TMP/keep.md
printf 'package x\nfunc  F( ){}\n' >"$NOTGO"
before=$(cat "$NOTGO")
code=$(hook_exit "{\"tool_input\":{\"file_path\":\"$NOTGO\"}}")
if [ "$code" -ne 0 ]; then
	err "훅이 비-Go 파일에서 exit $code"
elif [ "$(cat "$NOTGO")" != "$before" ]; then
	err "훅이 비-Go 파일을 건드렸다"
else
	ok "훅이 비-Go 파일을 건드리지 않았다"
fi

# ---- 커밋 게이트가 make check 를 거치지 않은 커밋을 실제로 막는가 ---------------
# 따로 만든 git 저장소에 실제 훅(core.hooksPath)을 걸고 진짜 `git commit` 을 돌린다 — 스크립트만
# 부르면 훅 파일의 실행 비트나 연결이 빠져도 초록이다 (.ai/MISTAKES.md M13). 막힘은 stderr 의 그 이유
# 문구로, 기록은 로그 줄로 판정한다 — 종료 코드만 보면 다른 이유로 막혀도 통과로 읽는다 (M10).
# CLAUDECODE 는 케이스마다 넣고 뺀다 — 로컬 셸에는 있고 CI 에는 없다 (M4).
echo "selftest: 커밋 게이트"

GATE=$ROOT/scripts/commit-gate.sh
GR=$TMP/gate
GLOG=$GR/.git/ondolith-commit-gate.log
mkdir -p "$GR" && (cd "$GR" && git init -q && git config user.email selftest@example.invalid &&
	git config user.name selftest && git config commit.gpgsign false && echo a >f && echo a >h &&
	git add f h && git commit -qm init && git config core.hooksPath "$ROOT/.githooks") ||
	err "게이트 시험 저장소를 못 만들었다"

gate_commit() { # <claude 0|1> <git commit 인자…> → 종료 코드. stderr 는 $TMP/gate.err
	gc_claude=$1
	shift
	if [ "$gc_claude" = 1 ]; then
		(cd "$GR" && CLAUDECODE=1 git commit -q "$@") >/dev/null 2>"$TMP/gate.err"
	else
		(cd "$GR" && env -u CLAUDECODE git commit -q "$@") >/dev/null 2>"$TMP/gate.err"
	fi
	echo $?
}
gate_stamp() { (cd "$GR" && sh "$GATE" stamp "$(sh "$GATE" begin)") 2>"$TMP/gate.err"; }
gate_lines() { if [ -f "$GLOG" ]; then wc -l <"$GLOG" | tr -d ' '; else echo 0; fi; }
gate_head() { git -C "$GR" rev-parse HEAD; }
gate_refuses() { # <label> <expected-substring> <git commit 인자…> — Claude 의 커밋, enforce
	gr_label=$1 gr_want=$2
	shift 2
	before=$(gate_head)
	code=$(gate_commit 1 "$@")
	if [ "$code" -ne 0 ] && grep -q "$gr_want" "$TMP/gate.err" && [ "$(gate_head)" = "$before" ]; then
		ok "게이트가 막았다: $gr_label"
	else
		err "게이트가 막지 않았다: $gr_label (exit $code, $(cat "$TMP/gate.err"))"
	fi
}
gate_logged() { # <label> <이전 줄 수> <로그 끝줄에 있어야 할 것>
	if [ "$(gate_lines)" -gt "$2" ] && tail -1 "$GLOG" | grep -q "$3"; then
		ok "게이트가 기록했다: $1"
	else
		err "게이트가 기록하지 않았다: $1 ($(tail -1 "$GLOG" 2>/dev/null))"
	fi
}

git -C "$GR" config ondolith.commitgate enforce
echo b >>"$GR/f" && git -C "$GR" add f
gate_refuses '도장 없음' '통과한 기록이 없다' -m x

gate_stamp
n=$(gate_lines)
code=$(gate_commit 1 -m x)
if [ "$code" -eq 0 ] && [ "$(gate_lines)" -eq "$n" ]; then ok "게이트가 통과시켰다: make check 직후의 커밋"; else err "make check 직후의 커밋이 막혔거나 기록됐다 (exit $code, $(cat "$TMP/gate.err"))"; fi

echo c >>"$GR/f"
gate_refuses '도장 뒤 고친 파일' '통과한 뒤 파일이 바뀌었다' -am x
gate_stamp
echo new >"$GR/g"
gate_refuses '도장 뒤 생긴 새 파일' '통과한 뒤 파일이 바뀌었다' -am x
rm -f "$GR/g"

# 통과한 트리를 두 커밋으로 나눠도 둘 다 검증된 커밋이다 — 비교 대상은 커밋이 아니라 작업 트리다.
echo d >>"$GR/f" && echo d >>"$GR/h"
gate_stamp
n=$(gate_lines)
c1=$(gate_commit 1 -m x1 f)
c2=$(gate_commit 1 -m x2 h)
if [ "$c1" -eq 0 ] && [ "$c2" -eq 0 ] && [ "$(gate_lines)" -eq "$n" ]; then ok "게이트가 통과시켰다: 나눠 한 커밋"; else err "나눠 한 커밋이 막혔거나 기록됐다 (exit $c1/$c2)"; fi

echo e >>"$GR/f"
n=$(gate_lines)
code=$(gate_commit 1 --no-verify -am "x — 검증 안 함: 시험")
[ "$code" -eq 0 ] || err "--no-verify 커밋이 실패했다 (exit $code)"
gate_logged '--no-verify 로 넘긴 커밋(해시와 함께)' "$n" "$(git -C "$GR" rev-parse --short HEAD) .*claude=1"

echo f >>"$GR/f"
n=$(gate_lines)
code=$(gate_commit 0 -am x)
[ "$code" -eq 0 ] || err "enforce 가 사람의 커밋을 막았다 (exit $code)"
gate_logged '사람의 커밋은 막지 않고 적는다' "$n" 'claude=0'

git -C "$GR" config ondolith.commitgate observe
echo g >>"$GR/f"
n=$(gate_lines)
code=$(gate_commit 1 -am x)
[ "$code" -eq 0 ] || err "observe 가 커밋을 막았다 (exit $code)"
gate_logged 'observe 는 막지 않고 적는다' "$n" '통과한 뒤 파일이 바뀌었다'

git -C "$GR" config ondolith.commitgate enfroce
echo h >>"$GR/f"
code=$(gate_commit 1 -am x)
if [ "$code" -eq 0 ] && grep -q "모르는 모드 'enfroce'" "$TMP/gate.err"; then ok "게이트가 모드 오타를 알리고 observe 로 봤다"; else err "모드 오타를 알리지 않았다 (exit $code)"; fi

git -C "$GR" config ondolith.commitgate off
echo i >>"$GR/f"
n=$(gate_lines)
code=$(gate_commit 1 -am x)
if [ "$code" -eq 0 ] && [ "$(gate_lines)" -eq "$n" ]; then ok "게이트가 통과시켰다: off"; else err "off 인데 막았거나 적었다 (exit $code)"; fi

git -C "$GR" config ondolith.commitgate enforce

# 병합 커밋은 pre-commit 을 부르지 않는다 — pre-merge-commit 이 같은 판정을 해야 한다.
gm_cur=$(git -C "$GR" symbolic-ref --short HEAD)
(cd "$GR" && git checkout -q -b side && echo s >s && git add s && env -u CLAUDECODE git commit -qm side &&
	git checkout -q "$gm_cur") 2>/dev/null || err "병합 시험 가지를 못 만들었다"
rm -f "$GR/.git/ondolith-check-ok"
before=$(gate_head)
(cd "$GR" && CLAUDECODE=1 git merge -q --no-ff --no-edit side) >/dev/null 2>"$TMP/gate.err"
code=$?
if [ "$code" -ne 0 ] && grep -q '통과한 기록이 없다' "$TMP/gate.err" && [ "$(gate_head)" = "$before" ]; then
	ok "게이트가 막았다: 병합 커밋"
else
	err "게이트가 병합 커밋을 막지 않았다 (exit $code, $(cat "$TMP/gate.err"))"
fi
# 병합의 안내문은 따로다 — `git merge --no-verify` 는 pre-merge-commit 을 건너뛰고 post-commit 도 안 불러 기록이 없다.
if grep -q 'git merge --no-verify 는 기록도 남지 않는다' "$TMP/gate.err" && ! grep -q '그래도 기록은 남는다' "$TMP/gate.err"; then
	ok "게이트가 병합의 우회 길을 바로 알렸다"
else
	err "병합이 막힌 안내문이 틀렸다 ($(cat "$TMP/gate.err"))"
fi
# 안내대로 하면 끝난다: 멈춘 병합을 두고 make check(도장) 뒤 git commit.
gate_stamp
n=$(gate_lines)
code=$(gate_commit 1 --no-edit)
if [ "$code" -eq 0 ] && git -C "$GR" rev-parse -q --verify 'HEAD^2' >/dev/null && [ "$(gate_lines)" -eq "$n" ]; then
	ok "게이트가 통과시켰다: 멈춘 병합을 make check 뒤 git commit 으로 끝냄"
else
	err "멈춘 병합을 끝내지 못했다 (exit $code, $(cat "$TMP/gate.err"))"
	git -C "$GR" merge --abort 2>/dev/null
fi

# worktree 의 커밋도 본 저장소의 로그에 남는다 — worktree 의 git 폴더는 `worktree remove` 로 사라진다.
n=$(gate_lines)
(cd "$GR" && git worktree add -q "$TMP/gate-wt" -b wt && cd "$TMP/gate-wt" && echo w >>f &&
	CLAUDECODE=1 git commit -q --no-verify -am wt) >/dev/null 2>&1
wt_head=$(git -C "$TMP/gate-wt" rev-parse --short HEAD 2>/dev/null)
git -C "$GR" worktree remove --force "$TMP/gate-wt" 2>/dev/null
if [ -n "$wt_head" ] && [ "$wt_head" != "$(gate_head | cut -c1-${#wt_head})" ]; then
	gate_logged 'worktree 의 커밋(본 저장소 로그에, worktree 를 지운 뒤에도)' "$n" "$wt_head "
else
	err "worktree 시험 커밋을 만들지 못했다 — 기록 판정이 헛돈다"
fi

# 경로를 준 커밋에서 git 은 HEAD 로 만든 임시 index 를 넘긴다. 그것으로 재면 강제로 더한 무시 파일이 빠져
# pre-commit 은 막고 post-commit 은 통과로 보는 — 같은 상태에 두 판정이 생긴다.
(cd "$GR" && echo '*.ign' >.gitignore && git add .gitignore && env -u CLAUDECODE git commit -qm ign &&
	echo y >b.ign && git add -f b.ign && echo k >>f) >/dev/null 2>&1
gate_stamp
n=$(gate_lines)
code=$(gate_commit 1 -m m f)
if [ "$code" -eq 0 ] && [ "$(gate_lines)" -eq "$n" ]; then
	ok "게이트가 통과시켰다: 강제로 더한 무시 파일 옆의 경로 커밋 (pre·post 판정이 같다)"
else
	err "경로 커밋이 막혔거나 기록됐다 (exit $code, $(cat "$TMP/gate.err"))"
fi

# 지문은 이 체크아웃의 index 에서 출발한다 — 빈 index 에서 시작하면 강제로 더한 무시 파일이 빠져, 도장 뒤에
# 고쳐도 통과한다.
gate_stamp
echo z >>"$GR/b.ign"
gate_refuses '도장 뒤 고친 강제로 더한 무시 파일' '통과한 뒤 파일이 바뀌었다' -am x
(cd "$GR" && git checkout -q -- b.ign)

# worktree 의 index 도 그 worktree 의 것이다.
(cd "$GR" && git worktree add -q "$TMP/gate-wt3" -b wt3 && cd "$TMP/gate-wt3" && echo y >w.ign && git add -f w.ign &&
	sh "$GATE" stamp "$(sh "$GATE" begin)" && echo z >>w.ign) >/dev/null 2>&1
before=$(git -C "$TMP/gate-wt3" rev-parse HEAD 2>/dev/null)
code=$(cd "$TMP/gate-wt3" && CLAUDECODE=1 git commit -qam x >/dev/null 2>"$TMP/gate.err"; echo $?)
if [ "$code" -ne 0 ] && grep -q '통과한 뒤 파일이 바뀌었다' "$TMP/gate.err" && [ "$(git -C "$TMP/gate-wt3" rev-parse HEAD)" = "$before" ]; then
	ok "게이트가 막았다: worktree 에서 도장 뒤 고친 강제로 더한 무시 파일"
else
	err "게이트가 막지 않았다: worktree 의 강제로 더한 무시 파일 (exit $code, $(cat "$TMP/gate.err"))"
fi
git -C "$GR" worktree remove --force "$TMP/gate-wt3" 2>/dev/null

# 도장은 worktree 마다 따로다 — 다른 worktree 의 make check 가 시작해도 본 체크아웃의 도장은 남는다.
echo p >>"$GR/f"
gate_stamp
(cd "$GR" && git worktree add -q "$TMP/gate-wt2" -b wt2 && cd "$TMP/gate-wt2" && sh "$GATE" begin) >/dev/null 2>&1
n=$(gate_lines)
code=$(gate_commit 1 -am x)
if [ -d "$TMP/gate-wt2" ] && [ "$code" -eq 0 ] && [ "$(gate_lines)" -eq "$n" ]; then
	ok "게이트가 통과시켰다: 다른 worktree 의 begin 뒤 본 체크아웃 커밋"
else
	err "다른 worktree 의 begin 이 본 체크아웃 도장을 지웠다 (exit $code, $(cat "$TMP/gate.err"))"
fi
git -C "$GR" worktree remove --force "$TMP/gate-wt2" 2>/dev/null

# Makefile 연결: check 는 해석할 때 잰 지문을 도장 단계에 넘기고, -i 면 빈 값을 넘긴다 — 스크립트만 시험하면
# 이 배선이 끊겨도 초록이다 (M13).
GM=$TMP/gatemk
mkdir -p "$GM/scripts" && cp "$ROOT/Makefile" "$GM/" && cp "$GATE" "$GM/scripts/" && (cd "$GM" && git init -q)
if (cd "$GM" && make -n check 2>/dev/null) | grep -Eq 'commit-gate\.sh stamp "[0-9a-f]{40}"'; then
	ok "make check 가 시작 지문을 도장 단계에 넘긴다"
else
	err "make check 가 시작 지문을 도장 단계에 넘기지 않는다"
fi
if (cd "$GM" && make -n -i check 2>/dev/null) | grep -q 'commit-gate\.sh stamp ""'; then
	ok "make -i check 는 지문을 넘기지 않는다"
else
	err "make -i check 가 지문을 넘겨 도장이 찍힐 수 있다"
fi

# 도장: 시작 지문이 없거나(make -i·git 실패) 도중에 트리가 바뀌면 찍지 않고 이유를 나눠 말한다.
# 앞 케이스의 도장은 지우고 본다 — 남은 옛 도장은 그때 통과한 트리의 것이라 그대로 둬도 맞다.
rm -f "$GR/.git/ondolith-check-ok"
(cd "$GR" && sh "$GATE" stamp "") 2>"$TMP/gate.err"
if [ ! -f "$GR/.git/ondolith-check-ok" ] && grep -q '시작할 때의 트리를 재지 못해' "$TMP/gate.err"; then
	ok "시작 지문이 없으면 도장을 찍지 않았다"
else
	err "시작 지문 없이 도장을 찍었다"
fi
(cd "$GR" && w=$(sh "$GATE" begin) && echo j >>f && sh "$GATE" stamp "$w") 2>"$TMP/gate.err"
if [ ! -f "$GR/.git/ondolith-check-ok" ] && grep -q '도중 파일이 바뀌어' "$TMP/gate.err"; then
	ok "make check 도중 바뀐 트리에는 도장을 찍지 않았다"
else
	err "make check 도중 바뀐 트리에 도장을 찍었다"
fi

# ---- sqlc-check 가 질의와 생성 코드의 어긋남을 실제로 잡는가 ------------------
# 질의 이름 하나를 바꾸면 생성 코드의 함수 이름이 달라져야 한다. 그걸 못 잡으면
# `make sqlc` 를 잊은 커밋이 그대로 들어간다.
# 복사본($REPO)에서 한다 — 실제 트리의 질의 파일을 건드리면 그 사이 다른
# 검사가 어긋난 파일을 본다.
SQLQ=$REPO/internal/content/queries/oplog.sql
sed -i.bak 's/-- name: CountOpLog :one/-- name: CountOpLogDrift :one/' "$SQLQ" && rm -f "$SQLQ.bak"
if (cd "$REPO" && make -s sqlc-check >/dev/null 2>&1); then
	err "sqlc-check 가 질의와 생성 코드의 어긋남을 통과시켰다"
else
	ok "탐지: sqlc 생성 코드 어긋남"
fi

if [ "$fail" -ne 0 ]; then
	printf '\nselftest 실패\n'
	exit 1
fi
echo "selftest ok"
