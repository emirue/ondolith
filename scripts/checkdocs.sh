#!/bin/sh
# Enforces the documentation rules in docs/90-conventions.md.
#
# Rules that live only in prose drift. Everything mechanically checkable is
# checked here and wired into `make check`, so breaking a rule breaks the build.
#
# No `set -e`: this script's job is to collect every violation and report them
# together, which is the opposite of aborting on the first non-zero status.
set -u

# **정렬·비교는 바이트로 한다.** 이 스크립트의 대조는 거의 전부 `sort -u` 로 모으고
# `comm` 으로 양쪽을 맞추는데, macOS 의 BSD sort 는 en_US.UTF-8 에서 한글을 같은
# 무게로 정렬해 **서로 다른 문자열을 같은 것으로 접는다.** 주문 상태 전이 24 건이
# 5 건으로 접힌 채 "5 건 일치" 라고 초록이 났고, 나머지 19 건은 한 번도 대조되지
# 않았다 — 검사가 도는 것과 검사가 보는 것은 다르다 (M4). comm 도 같은 collation 을
# 쓰므로 한글이 든 대조는 전부 이 영향을 받는다.
LC_ALL=C
export LC_ALL

cd "$(dirname "$0")/.." || exit 1

# 중간 산출물은 실행마다 새 디렉터리에 둔다. 고정된 /tmp 이름을 쓰면 이 스크립트를
# 두 번 동시에 돌릴 때 — selftest 가 배경에서 도는 동안 make check 를 돌리는 것이
# 그렇다 — 서로의 파일을 덮어쓰고, 고치려야 고칠 수 없는 위반이 보고된다.
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT INT TERM

fail=0
mark=0 # violations recorded by the check currently running

err() {
	printf '  ✗ %s\n' "$*"
	fail=1
	mark=1
}
begin() { mark=0; }
# done_ <ok-message>: print it only if the current check recorded nothing.
done_() { [ "$mark" -eq 0 ] && printf '  ✓ %s\n' "$*"; return 0; }

# **.claude/skills/ 는 외부 스킬의 MIT 사본이다** (.ai/ENGINEERING.md 6절). 이 저장소의 문서가 아니라
# 그 스킬 저자의 문서라, ID·링크 규칙을 맞추려고 고치면 원본과 갈라진다 — 그 스킬은 자기 검사
# 이름으로 「D1」·「D2」 를 쓴다.
md_files() { find . -name '*.md' -not -path './.git/*' -not -path './.claude/skills/*'; }

# IDs may be cited from docs, code and migrations alike.
id_files() { find . \( -name '*.md' -o -name '*.go' -o -name '*.sql' \) -not -path './.git/*' -not -path './.claude/skills/*'; }

# Collect every ID matching a pattern, across everything that may cite one.
used() { id_files | xargs cat 2>/dev/null | perl -nle "while (/$1/g) { print \$1 }" | sort -u; }

echo "checkdocs"

# --- 1. relative links resolve -----------------------------------------------
begin
n=0
for f in $(md_files); do
	d=$(dirname "$f")
	for link in $(perl -nle 'while (/\]\(([^)]+)\)/g) { print $1 }' "$f"); do
		case "$link" in http* | \#*) continue ;; esac
		target=${link%%#*}
		[ -z "$target" ] && continue
		[ -e "$d/$target" ] || err "깨진 링크: $f → $link"
		n=$((n + 1))
	done
done
done_ "상대 링크 $n 개 전부 해석됨"

# --- 2 & 3. FR/NFR defined exactly once, every citation resolves --------------
# A definition is an ID in the FIRST cell of a table row. References always
# embed the ID in prose, so a reference is never mistaken for a definition
# (docs/90-conventions.md 5절).
begin
REQ=docs/10-requirements.md
perl -nle 'print $1 if /^\| ((?:N?FR)-\d{3}) /' "$REQ" | sort >"$T"/cd_def_req
sort -u "$T"/cd_def_req >"$T"/cd_def_req_u
for id in $(uniq -d "$T"/cd_def_req); do err "요구사항 중복 정의: $id"; done
# Every requirement's last column is its acceptance criterion. An empty one is
# a requirement nobody can ever declare done (docs/90-conventions.md 6절).
perl -nle 'next unless /^\|\s*((?:N?FR)-\d{3})\s*\|(.*)$/;
	my ($id, $rest) = ($1, $2);
	my @c = split /\|/, $rest, -1;
	pop @c if @c && $c[-1] =~ /^\s*$/;
	my $last = @c ? $c[-1] : "";
	$last =~ s/\s//g;
	print $id if $last eq "";' "$REQ" >"$T"/cd_req_nocrit
while read -r id; do
	[ -n "$id" ] && err "$REQ: 완료 기준이 비어 있다: $id"
done <"$T"/cd_req_nocrit

# A criterion phrased as a deliberation ("…인지 결론", "…할지 검토") is not a
# criterion — it is an open decision wearing a requirement's clothes, and it can
# never be judged done. Those belong in D18. The empty-cell check above does not
# catch them because the cell is full.
perl -nle 'next unless /^\|\s*((?:N?FR)-\d{3})\s*\|(.*)$/;
	my ($id, $rest) = ($1, $2);
	my @c = split /\|/, $rest, -1;
	pop @c if @c && $c[-1] =~ /^\s*$/;
	my $crit = @c ? $c[-1] : "";
	next if $crit =~ /폐기/;
	print $id if $crit =~ /인지 결론|할지 검토|여부를 검토|결론을 낸다|판단한다$/;' "$REQ" >"$T"/cd_req_vague
while read -r id; do
	[ -n "$id" ] && err "$REQ: 완료 기준이 심의 형태다 (미결이지 기준이 아니다): $id — D18로 옮길 것"
done <"$T"/cd_req_vague

used '\b((?:N?FR)-\d{3})\b' >"$T"/cd_use_req
for id in $(comm -23 "$T"/cd_use_req "$T"/cd_def_req_u); do
	err "$REQ 에 정의되지 않은 요구사항 인용: $id"
done
done_ "요구사항 $(wc -l <"$T"/cd_def_req_u | tr -d ' ') 개 정의 · 인용 해석 · 완료 기준 전부 채워짐"

# --- 4. DEC- citations resolve -----------------------------------------------
begin
DEC=.ai/DECISIONS.md
perl -nle 'print $1 if /^#{2,3} (DEC-\d+(?:\.\d+)?)\b/' "$DEC" | sort -u >"$T"/cd_def_dec
used '\b(DEC-\d+(?:\.\d+)?)\b' >"$T"/cd_use_dec
for id in $(comm -23 "$T"/cd_use_dec "$T"/cd_def_dec); do
	err "$DEC 에 정의되지 않은 결정 인용: $id"
done
done_ "결정 $(wc -l <"$T"/cd_def_dec | tr -d ' ') 개 정의 · 인용 전부 해석됨"

# --- 5. M# citations resolve -------------------------------------------------
begin
MIS=.ai/MISTAKES.md
perl -nle 'print $1 if /^## (M\d+)\b/' "$MIS" | sort -u >"$T"/cd_def_mis
used '\b(M\d+)\b' >"$T"/cd_use_mis
for id in $(comm -23 "$T"/cd_use_mis "$T"/cd_def_mis); do
	err "$MIS 에 정의되지 않은 실수 인용: $id"
done
done_ "실수 기록 인용 전부 해석됨"

# --- 6..9. docs/ naming, index registration, H1 matches filename -------------
begin
INDEX=docs/README.md
for f in docs/*.md; do
	b=$(basename "$f")
	[ "$b" = "README.md" ] && continue

	echo "$b" | grep -qE '^[0-9]{2}-[a-z0-9-]+\.md$' ||
		err "파일명 규칙 위반 (NN-kebab-case.md): $b"

	grep -q "($b)" "$INDEX" || err "인덱스 미등록: $b"

	nn=$(echo "$b" | cut -c1-2)
	head -1 "$f" | grep -qE "^# D$nn\. " ||
		err "H1이 '# D$nn. '로 시작하지 않음: $f"
done
for f in $(perl -nle 'while (/\]\((\d{2}-[a-z0-9-]+\.md)\)/g) { print $1 }' "$INDEX" | sort -u); do
	[ -f "docs/$f" ] || err "인덱스가 없는 파일을 가리킴: docs/$f"
done
done_ "docs/ 파일명·인덱스 등록·H1 ID 일치"

# --- 10. the old, colliding decision-ID format stays gone --------------------
# `D3.1` / bare `D0`..`D4` used to mean decisions and collided with the doc IDs
# D00..D90. The prefix was split to DEC-; do not let the old form come back.
#
# Prose that must name the banned form in order to explain it (the conventions
# doc, changelog entries, the mistake record) opts out per line with the marker
# `checkdocs:allow-legacy-id`. Per line, not per file, so the exemption cannot
# quietly grow to cover a whole document.
begin
md_files |
	xargs perl -nle 'close ARGV if eof;
		next if /checkdocs:allow-legacy-id/;
		print "$ARGV:$.: $&" if /\bD\d\.\d+\b|\bD[0-4]\b(?![\d])/' 2>/dev/null >"$T"/cd_stale
while read -r line; do
	err "옛 결정 ID 형식 (DEC- 를 쓸 것): $line"
done <"$T"/cd_stale
done_ "옛 결정 ID 형식 없음"

# --- 11..14. screen inventory ------------------------------------------------
# Screens are defined once, in D11, as table rows. `접근` and `상태변경` are
# closed vocabularies so that "who can reach this screen, and can it change
# state?" is answerable by grep instead of by reading handlers
# (docs/90-conventions.md 6-1절).
begin
SCR=docs/11-screens.md
if [ ! -f "$SCR" ]; then
	err "화면 인벤토리가 없다: $SCR"
else
	perl -nle 'print $1 if /^\|\s*([PA]-\d{3})\s*\|/' "$SCR" | sort >"$T"/cd_def_scr
	sort -u "$T"/cd_def_scr >"$T"/cd_def_scr_u
	for id in $(uniq -d "$T"/cd_def_scr); do err "화면 중복 정의: $id"; done

	used '\b([PA]-\d{3})\b' >"$T"/cd_use_scr
	for id in $(comm -23 "$T"/cd_use_scr "$T"/cd_def_scr_u); do
		err "$SCR 에 정의되지 않은 화면 인용: $id"
	done

	# Closed vocabularies. Screens are locked with permissions, not roles: roles
	# are data an installation can add, so gating on one would mean editing our
	# code every time (docs/15-access-control.md P1, P2).
	perl -nle 'next unless /^\|\s*([PA]-\d{3})\s*\|([^|]*)\|([^|]*)\|([^|]*)\|([^|]*)\|([^|]*)\|([^|]*)\|/;
		($id, $acc, $mut, $cls) = ($1, $5, $6, $7);
		for ($acc, $mut, $cls) { s/^\s+//; s/\s+$// }
		print "접근 값이 허용 목록에 없다 ($id): [$acc]"     unless $acc =~ /^(공개|로그인|본인|권한:[a-z][a-z0-9]*\.[a-z][a-z0-9_]*)$/;
		print "상태변경 값이 허용 목록에 없다 ($id): [$mut]"  unless $mut =~ /^(있음|없음)$/;
		print "화면 유형이 SC-1..SC-9 이 아니다 ($id): [$cls]" unless $cls =~ /^SC-[1-9]$/;
		# An admin screen reachable without a permission is the accident this
		# whole table exists to prevent.
		print "관리자 화면인데 접근이 권한이 아니다 ($id): [$acc]" if $id =~ /^A-/ && $acc !~ /^권한:/;
		print "STATEFUL $id" if $mut eq "있음";
	' "$SCR" >"$T"/cd_scr_issues

	grep -v '^STATEFUL ' "$T"/cd_scr_issues >"$T"/cd_scr_bad
	while read -r line; do
		[ -n "$line" ] && err "$line"
	done <"$T"/cd_scr_bad

	# A state-changing screen must carry a detail section somewhere in docs/ —
	# these are the ones that can be abused, so they cannot be a bare table row.
	# The heading may cover several related screens, so the ID only has to
	# appear in it.
	grep '^STATEFUL ' "$T"/cd_scr_issues | cut -d' ' -f2 >"$T"/cd_scr_stateful
	while read -r id; do
		[ -z "$id" ] && continue
		grep -qhE "^#{2,4} .*$id" docs/*.md ||
			err "상태변경 화면인데 상세 절이 없다: $id (제목에 $id 를 포함할 것)"
	done <"$T"/cd_scr_stateful

	n_scr=$(wc -l <"$T"/cd_def_scr_u | tr -d ' ')
	n_state=$(wc -l <"$T"/cd_scr_stateful | tr -d ' ')
	done_ "화면 $n_scr 개 정의 (상태변경 $n_state 개) · 인용·어휘·상세 절 전부 확인"
fi

# --- 14-1. every mandatory FR is realised by a screen ------------------------
# The gap this closes: a feature gets a requirement and a public screen that
# consumes its data, but nothing that creates it. Exceptions are declared in
# D11 rather than hidden here, so adding one is visible in review.
begin
if [ -f "$SCR" ]; then
	# Cited = appears in the 관련 FR column of a screen row.
	perl -nle 'next unless /^\|\s*[PA]-\d{3}\s*\|.*\|([^|]*)\|\s*$/;
		my $c = $1;
		while ($c =~ /\b(FR-\d{3})\b/g) { print $1 }' "$SCR" | sort -u >"$T"/cd_fr_cited
	# Declared exceptions = rows of the "화면이 없는 필수 요구사항" table.
	perl -nle 'if (/^## 화면이 없는 필수 요구사항/) { $in = 1; next }
		if ($in && /^## /) { $in = 0 }
		next unless $in;
		print $1 if /^\|\s*(FR-\d{3})\s*\|/' "$SCR" | sort -u >"$T"/cd_fr_exempt
	sort -u "$T"/cd_fr_cited "$T"/cd_fr_exempt >"$T"/cd_fr_ok

	perl -nle 'print $1 if /^\|\s*(FR-\d{3})\s*\|[^|]*\|\s*필수\s*\|/' "$REQ" | sort -u >"$T"/cd_fr_must
	for fr in $(comm -23 "$T"/cd_fr_must "$T"/cd_fr_ok); do
		err "필수 요구사항을 실현하는 화면이 없다: $fr (화면을 추가하거나 $SCR 의 예외 표에 이유를 적을 것)"
	done
	done_ "필수 FR $(wc -l <"$T"/cd_fr_must | tr -d ' ') 건 · 화면 대응 또는 예외 선언 확인"
fi

# --- 14-2. every table has a screen that writes it and one that shows it -----
# The gap this closes is the one that actually happened six times: a table and
# a screen that reads it, with nothing that creates it (.ai/MISTAKES.md M8).
# Deliberate absences are written as "(사유)" so they are visible, not blank.
begin
COV=docs/16-data-coverage.md
if [ ! -f "$COV" ]; then
	err "데이터 커버리지 표가 없다: $COV"
else
	# D30 3-3 is the single source for table names. Reading them out of the
	# schema prose instead would tie this check to how that prose is formatted —
	# it already broke once when the schema moved from code fences to tables.
	perl -nle 'if (/^### 3-3\./) { $in = 1; next }
		if ($in && /^#{2,3} /) { $in = 0 }
		next unless $in && /^\| Phase /;
		print $1 while /`([a-z][a-z_]{2,})`/g;' docs/30-data-model.md | sort -u >"$T"/cd_tbl_d30
	[ -s "$T"/cd_tbl_d30 ] || err "docs/30-data-model.md 3-3 테이블 목록을 읽지 못했다 (검사가 헛돌았다)"

	perl -nle 'print $1 if /^\|\s*`([a-z][a-z_]{2,})`\s*\|/' "$COV" | sort -u >"$T"/cd_tbl_cov
	for t in $(comm -23 "$T"/cd_tbl_d30 "$T"/cd_tbl_cov); do
		err "$COV 에 없는 테이블: $t (만드는 화면·보여주는 화면을 적을 것)"
	done
	for t in $(comm -13 "$T"/cd_tbl_d30 "$T"/cd_tbl_cov); do
		err "$COV 가 D30 에 없는 테이블을 적었다: $t"
	done

	# Neither producer nor consumer may be blank.
	perl -nle 'next unless /^\|\s*`([a-z][a-z_]{2,})`\s*\|([^|]*)\|([^|]*)\|/;
		my ($t, $make, $show) = ($1, $2, $3);
		for ($make, $show) { s/^\s+//; s/\s+$// }
		print "만드는 화면이 비어 있다: $t"   if $make eq "";
		print "보여주는 화면이 비어 있다: $t" if $show eq "";' "$COV" >"$T"/cd_cov_blank
	while read -r line; do
		[ -n "$line" ] && err "$COV: $line"
	done <"$T"/cd_cov_blank

	done_ "테이블 $(wc -l <"$T"/cd_tbl_cov | tr -d ' ') 종 · 생산·소비 화면 전부 명시"
fi

# --- 14-3. every screen belongs to exactly one module ------------------------
# FR-710 lets an installation run as a plain site with the commerce routes not
# registered at all. That only holds if every screen is unambiguously in one
# module or the other — a screen nobody classified would be registered by
# whichever branch happens to touch it.
begin
if [ -f "$SCR" ]; then
	perl -nle 'print $1 if /^\|\s*([PA]-\d{3})\s*\|/' "$SCR" | sort -u >"$T"/cd_mod_all
	# Commerce = the bands D11 declares, plus P-905 (the declared exception).
	grep -E '^(P-[345]|A-5|P-905)' "$T"/cd_mod_all | sort -u >"$T"/cd_mod_shop
	comm -23 "$T"/cd_mod_all "$T"/cd_mod_shop >"$T"/cd_mod_core
	# A screen in neither list would mean the band regex and the ID set disagree.
	n_all=$(wc -l <"$T"/cd_mod_all | tr -d ' ')
	n_shop=$(wc -l <"$T"/cd_mod_shop | tr -d ' ')
	n_core=$(wc -l <"$T"/cd_mod_core | tr -d ' ')
	if [ $((n_shop + n_core)) -ne "$n_all" ]; then
		err "모듈 분류가 화면 총수와 맞지 않는다: 핵심 $n_core + 커머스 $n_shop != 전체 $n_all"
	fi
	# D11 must actually declare the module split, or the rule lives only here.
	grep -q '^## 모듈 구성' "$SCR" ||
		err "$SCR 에 '## 모듈 구성' 절이 없다 (FR-710)"
	grep -q 'P-905' "$SCR" ||
		err "$SCR 이 P-905 의 모듈 예외를 적지 않았다"
	done_ "모듈 분류 — 핵심 $n_core · 커머스 $n_shop (FR-710)"
fi

# --- 14-4. every HTML-rendering public screen has a template -----------------
# FR-308: the theme contract is only usable if the list of template names is
# complete. A screen with no template would silently fall through to whatever
# the core happens to render.
begin
THEME=docs/17-theme-contract.md
if [ ! -f "$THEME" ]; then
	err "테마 계약 문서가 없다: $THEME"
else
	# Public screens that answer GET are the candidates for a theme template.
	#
	# $1 and $4 are copied out first: evaluating another match in the condition
	# resets the capture variables, which silently emptied this list once.
	perl -nle 'next unless /^\|\s*(P-\d{3})\s*\|([^|]*)\|([^|]*)\|([^|]*)\|/;
		my ($id, $methods) = ($1, $4);
		print $id if $methods =~ /GET/;' "$SCR" | sort -u >"$T"/cd_tpl_get
	# Screens named in the template table, and screens declared template-less.
	perl -nle 'print $1 while /\b(P-\d{3})\b/g' "$THEME" | sort -u >"$T"/cd_tpl_named
	for id in $(comm -23 "$T"/cd_tpl_get "$T"/cd_tpl_named); do
		err "$THEME 에 템플릿도 예외도 없는 화면: $id (FR-308)"
	done
	for id in $(comm -13 "$T"/cd_tpl_get "$T"/cd_tpl_named); do
		err "$THEME 이 GET 없는(또는 없는) 화면에 템플릿을 배정했다: $id"
	done
	# The slash must be escaped: an unescaped one ends the m// delimiter and the
	# pattern silently matches nothing.
	n_tpl=$(perl -nle 'print $1 if /^\|\s*`([a-z][a-z0-9\/._-]*\.(?:html|xml|txt))`\s*\|/' "$THEME" |
		sort -u | wc -l | tr -d ' ')
	[ "$n_tpl" -gt 0 ] || err "$THEME 에서 템플릿 이름을 하나도 읽지 못했다 (표 형식 확인)"

	# ...and every template the core actually renders is one of them, and is a
	# file the fallback theme ships.
	#
	# The contract is a promise to theme authors: override this name and your
	# markup renders. A name the core renders but D17 never listed is a screen
	# an author cannot restyle without reading the source; a listed name with no
	# builtin behind it is a file they write that is never looked at. D17 said
	# `auth/verify.html` while the code rendered verify-done.html and
	# verify-failed.html, and nothing caught it — the check above compares
	# screen IDs, not file names.
	#
	# Only the direction "code → document" is checked. The other way round
	# would fail until Phase 4, because D17 describes the finished product and
	# 25 of its templates belong to screens not yet built.
	#
	# base.html (layout, prose not table), install.html (설치 트리 — 테마가
	# 아니다), admin/ (관리자 UI, 내장 전용) and builtin/ (embed 경로) are out
	# of scope by construction. sitemap.xml·robots.txt too: D17 marks them
	# 코어 생성 and the literals that match here are URL paths, not templates.
	BUILTIN=internal/theme/builtin
	perl -nle 'print $1 if /^\|\s*`([a-z][a-z0-9\/._-]*\.(?:html|xml|txt))`\s*\|/' "$THEME" |
		sort -u >"$T"/cd_tpl_names
	drift=0
	for t in $(find internal -name '*.go' ! -name '*_test.go' -print0 |
			xargs -0 grep -hoE '"[a-z][a-z0-9_-]*(/[a-z0-9._-]+)*\.(html|xml|txt)"' |
			tr -d '"' | sort -u |
			grep -Ev '^(admin|templates|builtin)/|^(base|install)\.html$' |
			grep -Ev '^(sitemap\.xml|robots\.txt)$'); do
		grep -qxF "$t" "$T"/cd_tpl_names ||
			{ err "코어가 그리는 템플릿이 $THEME 에 없다: $t (테마가 갈아끼울 수 없다)"; drift=1; }
		[ -f "$BUILTIN/$t" ] ||
			{ err "코어가 그리는 템플릿이 폴백 테마에 없다: $BUILTIN/$t"; drift=1; }
	done
	[ "$drift" -eq 0 ] && done_ "코어가 그리는 테마 템플릿이 전부 $THEME 에 있고 $BUILTIN/ 에 존재한다 (FR-308)"
	done_ "테마 템플릿 $n_tpl 종 · GET 공개 화면 $(wc -l <"$T"/cd_tpl_get | tr -d ' ') 개 전부 배정 또는 예외 (FR-308)"
fi

# --- 14-4b. no document contains a verbatim copy of itself ------------------
# docs/50-commerce.md carried THREE stale copies of its own 153-line middle,
# and the copies still said "아직 정하지 않은 것" about decisions W3-02 had
# closed. Every other check passed: the links resolved, the IDs existed, the
# headings were well-formed. A reader landing on the wrong copy would have
# implemented against a superseded document.
#
# 20 lines is the window. Shorter runs repeat legitimately — table headers,
# rule preambles, the `|---|---|` separators — and a rule that fires on those
# would be turned off within a week.
begin
dupes=0
for f in docs/*.md .ai/*.md; do
	[ -f "$f" ] || continue
	# Blank and separator-only lines are dropped before windowing: a run of
	# them is not duplicated prose, and keeping them lets two unrelated tables
	# look identical.
	d=$(grep -vE '^\s*$|^\|[-| :]+\|$' "$f" |
		perl -e 'my @l = <STDIN>; my %seen;
			for my $i (0 .. $#l - 19) {
				my $w = join "", @l[$i .. $i + 19];
				print "dup\n" and last if $seen{$w}++;
			}')
	if [ -n "$d" ]; then
		err "$f 안에 20줄 이상이 그대로 복제돼 있다 — 낡은 사본이 남았을 수 있다"
		dupes=1
	fi
done
[ "$dupes" -eq 0 ] && done_ "문서 안에 통째로 복제된 블록 없음"

# --- 14-5. open decisions live in one ledger --------------------------------
# Per-document tables drifted: six items stayed listed after being decided, and
# one item appeared in four documents at once (.ai/MISTAKES.md M9). Whoever
# makes a decision only edits the document they were working in.
begin
LEDGER=docs/18-open-decisions.md
if [ ! -f "$LEDGER" ]; then
	err "미결 대장이 없다: $LEDGER"
else
	for f in docs/*.md; do
		[ "$f" = "$LEDGER" ] && continue
		# A section heading alone is fine (it points at the ledger); table rows
		# under it are not.
		# Any non-separator table row under the heading means a table is back;
		# a pointer-only section has none.
		rows=$(awk '/^#{2,3} 아직 정하지 않은 것/{f=1;next} f&&/^#{1,3} /{f=0} f&&/^\| [^-|]/' "$f" | wc -l | tr -d ' ')
		[ "${rows:-0}" -gt 0 ] &&
			err "$f 에 미결 표가 있다 ($rows 행) — $LEDGER 로 옮길 것"
	done
	# An inline `- **미결**:` note in a screen detail is allowed (D18 rule 3),
	# but it must name the ledger entry it belongs to. Without that link the two
	# drift the same way per-document tables did: an item gets decided, the
	# ledger row is deleted, and the prose keeps saying "not decided yet".
	# This recurred after six items were closed (.ai/MISTAKES.md M9, M11).
	perl -nle 'print "$ARGV:$.: $_" if /^- \*\*미결\*\*/ && !/OPEN-\d{2}/' docs/*.md >"$T"/cd_open_inline
	while read -r line; do
		[ -n "$line" ] && err "인라인 미결이 대장 항목을 인용하지 않았다 (OPEN-## 를 적을 것): $line"
	done <"$T"/cd_open_inline

	perl -nle 'print $1 if /^- \*\*미결\*\*.*\b(OPEN-\d{2})\b/' docs/*.md | sort -u >"$T"/cd_open_cited
	perl -nle 'print $1 if /^\|\s*(OPEN-\d{2})\s*\|/' "$LEDGER" | sort -u >"$T"/cd_open_def
	for id in $(comm -23 "$T"/cd_open_cited "$T"/cd_open_def); do
		err "인라인 미결이 대장에 없는 항목을 인용한다 (이미 결정된 것 아닌가): $id"
	done

	# The rule above only sees `- **미결**:` lines. Every other citation —
	# a table cell in D19, a work item in D81 — rots unnoticed when the ledger
	# row is deleted: OPEN-15 (카테고리 계층) and OPEN-38 (툴체인 승급) both
	# stayed cited for days after they were decided, pointing at nothing.
	for f in docs/*.md; do
		[ "$f" = "$LEDGER" ] && continue
		perl -nle 'print "$ARGV\t$.\t$1" while /\b(OPEN-\d{2})\b/g' "$f"
	done | sort -u >"$T"/cd_open_all
	while IFS="$(printf '\t')" read -r f ln id; do
		[ -z "$id" ] && continue
		grep -q "^$id\$" "$T"/cd_open_def ||
			err "대장에 없는 미결 번호를 인용한다 (닫히면서 인용이 남았다): $f:$ln $id"
	done <"$T"/cd_open_all

	n_open=$(perl -nle 'print $1 if /^\|\s*(OPEN-\d{2})\s*\|/' "$LEDGER" | sort -u | wc -l | tr -d ' ')
	[ "$n_open" -gt 0 ] || err "$LEDGER 에서 OPEN- 항목을 하나도 읽지 못했다"
	dupes=$(perl -nle 'print $1 if /^\|\s*(OPEN-\d{2})\s*\|/' "$LEDGER" | sort | uniq -d)
	for id in $dupes; do err "미결 ID 중복: $id"; done
	done_ "미결 $n_open 건 · 대장 한 곳에만 존재"
fi

# --- 14-5b. the gap/defect ledger stays the single place --------------------
#
# **닫힌 항목을 가리키는 인용이 가장 위험하다.** 대장의 목적은 「무엇이 확인되지
# 않았는가」를 한 곳에서 읽는 것인데, 행을 지운 뒤 다른 문서의 인용이 남으면
# 그 문서는 이미 닫힌 구멍을 열린 것으로 말한다 — OPEN-## 에서 실제로 두 번
# 일어났다 (M9, M11). 같은 검사를 GAP/BUG 에도 건다.
begin
GAPS=docs/85-gaps.md
if [ ! -f "$GAPS" ]; then
	err "$GAPS 가 없다 — 결함·미검증 대장은 한 곳에 있어야 한다"
else
	perl -nle 'print $1 if /^\|\s*((?:GAP|BUG)-\d{2})\s*\|/' "$GAPS" | sort -u >"$T"/cd_gap_def
	# **문서만 보면 안 된다.** `BUG-01` 이 설명하는 자리는 나중에 고칠 코드이고,
	# 그 코드 옆에 `// BUG-01` 을 남기는 것이 이 ID 의 쓰임새다 — OPEN-## 은
	# 실제로 .go 에 열일곱 곳 인용돼 있다. 문서만 훑으면 대장에서 행을 지운 뒤
	# 코드 주석이 이미 메운 구멍을 열린 것으로 계속 말하고, 그것이 바로 이
	# 대장이 존재하는 이유다 (M9, M11). FR/NFR 인용 검사와 같은 헬퍼를 쓴다.
	# **docs/learnings/ 는 대조하지 않는다.** 그 파일들은 그날의 리뷰를 그대로
	# 굳힌 기록이라 고치지 않는다 — 살아 있는 대장과 맞추려 들면 GAP 하나를
	# 닫고 행을 지우는 순간, 그 번호를 언급한 기록이 영구히 빌드를 깨는데
	# 고칠 방법이 없다. 주입 케이스가 이 예외를 지킨다 (selftest.sh).
	id_files | while read -r f; do
		[ "$f" = "./$GAPS" ] && continue
		case "$f" in ./docs/learnings/*) continue ;; esac
		perl -nle 'print "$ARGV\t$.\t$1" while /\b((?:GAP|BUG)-\d{2})\b/g' "$f"
	done | sort -u >"$T"/cd_gap_cited
	while IFS="$(printf '\t')" read -r f ln id; do
		[ -z "$id" ] && continue
		grep -q "^$id\$" "$T"/cd_gap_def ||
			err "대장에 없는 결함·공백 번호를 인용한다 (닫히면서 인용이 남았다): $f:$ln $id"
	done <"$T"/cd_gap_cited

	n_gap=$(wc -l <"$T"/cd_gap_def | tr -d ' ')
	[ "$n_gap" -gt 0 ] || err "$GAPS 에서 GAP-/BUG- 항목을 하나도 읽지 못했다"
	dupes=$(perl -nle 'print $1 if /^\|\s*((?:GAP|BUG)-\d{2})\s*\|/' "$GAPS" | sort | uniq -d)
	for id in $dupes; do err "결함·공백 ID 중복: $id"; done

	# **닫는 방법이 없는 행은 대장이 아니라 비목표다.** 칸이 비면 그 행은
	# 영원히 남고, 남은 행이 늘면 대장은 읽히지 않는 목록이 된다.
	# **마지막 칸을 본다.** 열 번호로 세면 셀 안의 파이프 하나에 어긋난다.
	# 바깥 파이프를 먼저 떼고 나눈다 — 「끝의 빈 칸을 지운 뒤 끝을 본다」는
	# 찾으려는 그 칸을 먼저 지워서 영영 매치되지 않았다 (직접 주입해 보고 알았다).
	perl -nle 'next unless /^\|\s*GAP-\d{2}\s*\|/;
		my $r = $_; $r =~ s/^\|//; $r =~ s/\|\s*$//;
		my @c = split /\|/, $r, -1;
		print "$.: $_" if @c < 2 || $c[-1] =~ /^\s*$/' "$GAPS" >"$T"/cd_gap_noclose
	while read -r line; do
		[ -n "$line" ] && err "$GAPS 의 GAP 행에 닫는 방법이 없다: $line"
	done <"$T"/cd_gap_noclose

	done_ "결함·미검증 $n_gap 건 · 대장 한 곳에만 존재"
fi

# --- 14-6. the dependency table matches go.mod ------------------------------
# D21 states versions that were checked by querying, not remembered (M1). A
# table that drifts from go.mod is worse than no table: it is a wrong answer
# presented as a verified one.
begin
TECH=docs/21-tech-stack.md
if [ ! -f "$TECH" ]; then
	err "기술 스택 문서가 없다: $TECH"
else
	# Direct (non-indirect) requires, as go itself reports them.
	go list -m -f '{{if not .Indirect}}{{.Path}} {{.Version}}{{end}}' all 2>/dev/null |
		grep -v '^github.com/emirue/ondolith' | grep -v '^ *$' | sort >"$T"/cd_dep_mod
	# Rows whose first two cells are a backticked module and a backticked version.
	perl -nle 'print "$1 $2" if /^\|\s*`([a-z][^`]*)`\s*\|\s*`(v[^`]*)`\s*\|/' "$TECH" |
		sort >"$T"/cd_dep_doc

	for line in $(comm -23 "$T"/cd_dep_mod "$T"/cd_dep_doc | tr ' ' '@'); do
		err "$TECH 에 없거나 버전이 다른 의존성: $(echo "$line" | tr '@' ' ')"
	done
	for line in $(comm -13 "$T"/cd_dep_mod "$T"/cd_dep_doc | tr ' ' '@'); do
		err "$TECH 이 go.mod 에 없는 의존성을 적었다: $(echo "$line" | tr '@' ' ')"
	done

	# The go directive is a security boundary (D21 1절); the doc must state it.
	godir=$(perl -nle 'print $1 if /^go (\S+)/' go.mod)
	grep -q "\`$godir\`" "$TECH" ||
		err "$TECH 이 go.mod 의 최소 버전($godir)을 적지 않았다"

	done_ "의존성 $(wc -l <"$T"/cd_dep_mod | tr -d ' ') 종 · go.mod 와 $TECH 일치 · 툴체인 버전 명시"
fi

# --- 15. every screen is written up somewhere -------------------------------
# A screen that exists only as a table row was never actually designed.
begin
for id in $(cat "$T"/cd_def_scr_u 2>/dev/null); do
	case "$id" in
	P-*) detail=docs/12-screens-public.md ;;
	A-*) detail=docs/13-screens-admin.md ;;
	esac
	grep -q "$id" "$detail" 2>/dev/null || err "고아 화면 — $detail 에 언급이 없다: $id"
done
done_ "모든 화면이 상세 문서에 등장"

# --- 15-1. every state-changing screen has an input spec in D19 -------------
# D12/D13 say what a screen is for; D19 says what it accepts, what it refuses,
# and what error it returns. A screen that takes input without D19 is a form
# whose validation gets invented at implementation time — which is how an
# unbounded field or a client-trusted price gets in (docs/90-conventions.md 6-2절).
begin
IO=docs/19-screen-io.md
if [ ! -f "$IO" ]; then
	err "화면 입력·검증 명세가 없다: $IO"
else
	perl -nle 'print $1 if /^###\s+([PA]-\d{3})\b/' "$IO" | sort -u >"$T"/cd_io_spec
	for id in $(comm -23 "$T"/cd_io_spec "$T"/cd_def_scr_u); do
		err "$SCR 에 없는 화면을 $IO 가 명세한다: $id"
	done
	while read -r id; do
		[ -z "$id" ] && continue
		grep -q "^$id\$" "$T"/cd_io_spec ||
			err "상태변경 화면인데 입력 명세가 없다: $id ($IO 에 '### $id' 절을 쓸 것)"
	done <"$T"/cd_scr_stateful
	n_io=$(wc -l <"$T"/cd_io_spec | tr -d ' ')
	[ "$n_io" -gt 0 ] || err "$IO 에서 화면 절을 하나도 찾지 못했다 (검사가 헛돌았다)"

	# 15-2. D19 restates each screen's access and security class in its own
	# heading. Two hand-written copies drift (M9), and this pair drifting means
	# the validation spec defends a screen that is locked differently.
	perl -nle 'next unless /^\|\s*([PA]-\d{3})\s*\|([^|]*)\|([^|]*)\|([^|]*)\|([^|]*)\|([^|]*)\|([^|]*)\|/;
		($id, $acc, $cls) = ($1, $5, $7);
		for ($acc, $cls) { s/^\s+//; s/\s+$// }
		$acc =~ s/^권한://;
		print "$id\t$acc\t$cls"' "$SCR" >"$T"/cd_io_want

	# The heading itself may carry the metadata (admin sections) or the line
	# after it (public sections), so both are read together.
	perl -e 'my @l = <>; chomp @l;
		for my $i (0 .. $#l) {
			next unless $l[$i] =~ /^### ([PA]-\d{3})/;
			my $id = $1;
			my $head = join " ", @l[$i .. ($i + 3 > $#l ? $#l : $i + 3)];
			my ($cls) = $head =~ /(SC-[1-9])\b/;
			my ($acc) = $head =~ /`(공개|로그인|본인)`/;
			($acc) = $head =~ /`(?:권한:)?([a-z][a-z0-9]*\.[a-z][a-z0-9_]*)`/ unless $acc;
			print "$id\t", ($acc // "?"), "\t", ($cls // "?"), "\n";
		}' "$IO" >"$T"/cd_io_have

	sort "$T"/cd_io_want >"$T"/cd_io_want_s
	sort "$T"/cd_io_have >"$T"/cd_io_have_s
	while IFS="$(printf '\t')" read -r id acc cls; do
		[ -z "$id" ] && continue
		want=$(grep "^$id$(printf '\t')" "$T"/cd_io_want_s)
		[ -z "$want" ] && continue # unknown-screen case is reported above
		[ "$id$(printf '\t')$acc$(printf '\t')$cls" = "$want" ] ||
			err "$IO 의 $id 머리줄이 $SCR 과 다르다: [$acc / $cls] vs [$(echo "$want" | cut -f2-3 | tr '\t' '/')]"
	done <"$T"/cd_io_have_s
	done_ "상태변경 화면 $n_io 개 입력 명세 · 접근·유형이 $SCR 과 일치"
fi

# --- 15-1b. D19's own scope tables and counts match its sections -------------
# D19 states its scope three times over: a headline count, a per-band 대상 table,
# and the sections themselves. Adding two screens (P-514, A-512) updated the
# sections and every other document but not D19's own bookkeeping — the spec
# claimed 61 screens while specifying 63, and the 대상 table never named the new
# two. 15-1 cannot see this: it compares D19 against D11, never against itself.
begin
if [ -f "$IO" ]; then
	n_p=$(grep -c '^### P-' "$IO")
	n_a=$(grep -c '^### A-' "$IO")
	n_all=$((n_p + n_a))

	# The 대상 tables list screens one band per row: `| P-5xx | P-504 ... |`.
	perl -nle 'next unless /^\|\s*[PA]-\dxx[^|]*\|(.*)$/;
		my $row = $1;
		while ($row =~ /\b([PA]-\d{3})\b/g) { print $1 }' "$IO" | sort -u >"$T"/cd_io_band
	for id in $(comm -23 "$T"/cd_io_band "$T"/cd_io_spec); do
		err "$IO 대상 표에 있는데 절이 없는 화면: $id"
	done
	for id in $(comm -13 "$T"/cd_io_band "$T"/cd_io_spec); do
		err "$IO 이 명세하면서 대상 표에 올리지 않은 화면: $id"
	done

	# A band row may also declare its own size: `| A-5xx (9) | ... |`.
	perl -nle 'next unless /^\|\s*([PA]-\dxx)\s*\((\d+)\)\s*\|(.*)$/;
		my ($band, $want, $row) = ($1, $2, $3);
		my $have = 0;
		$have++ while $row =~ /\b[PA]-\d{3}\b/g;
		print "$band\t$want\t$have" if $want != $have' "$IO" >"$T"/cd_io_bandn
	while IFS="$(printf '\t')" read -r band want have; do
		[ -z "$band" ] && continue
		err "$IO 대역 $band 의 선언 개수가 실제와 다르다: ($want) vs $have 개"
	done <"$T"/cd_io_bandn

	# Every screen count written in prose. Limiting the scan to lines about
	# 화면/대상 keeps unrelated numbers out; leaving it otherwise generic means
	# rewording a sentence cannot silently drop it from the check.
	#
	# The expected value depends on WHERE the line is, not on "is it one of the
	# three counts". Set membership let `## 공개 화면 (28)` pass, because 28 is
	# the admin count — a wrong number that happens to be some other real one.
	# The document is three regions and each states exactly one figure:
	# the header speaks for both halves, then the public half, then the admin.
	perl -nle 'BEGIN { ($p, $a, $all) = @ARGV[0 .. 2]; @ARGV = ($ARGV[3]) }
		$want = $p if /^## 공개 화면/;
		$want = $a if /^## 관리자 화면/;
		$want = $all unless defined $want;
		next if /^### /;
		next unless /화면|대상/;
		my @n;
		while (/(?<!\d)(\d+)\s*개/g) { push @n, $1 }
		while (/\((\d+)\)/g) { push @n, $1 }
		for my $c (@n) { print "$.\t$c\t$want\t$_" }' "$n_p" "$n_a" "$n_all" "$IO" >"$T"/cd_io_counts
	n_counts=0
	while IFS="$(printf '\t')" read -r ln c want line; do
		[ -z "$ln" ] && continue
		n_counts=$((n_counts + 1))
		[ "$c" = "$want" ] ||
			err "$IO:$ln 의 화면 개수 $c 가 그 구간의 실제 값 $want 와 다르다 (공개 $n_p · 관리자 $n_a · 합 $n_all): $line"
	done <"$T"/cd_io_counts
	[ "$n_counts" -gt 0 ] || err "$IO 에서 화면 개수 진술을 하나도 읽지 못했다 (검사가 헛돌았다)"
	done_ "$IO 대상 표 · 개수 진술 $n_counts 건이 절 $n_all 개(공개 $n_p · 관리자 $n_a)와 구간별 일치"
fi

# --- 15-2. D30's column lists match the migrations that create them ---------
# A column written in the document but absent from the SQL is the hardest kind
# of drift to notice, because both sides look right on their own. It happened
# once with a single Phase 1 column.
#
# This used to compare only `users` against 00001_init.sql, which was the whole
# shipped schema at the time. Phase 1 turned ten more documented tables into
# real SQL, so the comparison follows every CREATE TABLE across every migration.
# Tables D30 still describes as planned (Phase 2, Phase 3) have no SQL yet and
# are skipped — they are checked the moment someone writes their migration.
begin
DM=docs/30-data-model.md
if [ ! -f "$DM" ] || [ -z "$(ls internal/migrations/*.sql 2>/dev/null)" ]; then
	err "데이터 모델 문서 또는 마이그레이션이 없다"
else
	# table<TAB>column, from CREATE TABLE bodies and ALTER TABLE ... ADD COLUMN.
	# Constraint clauses are upper-case so the lower-case column pattern skips
	# them, and so do the `--` comment lines.
	# **파일 이름 순서대로 읽고, 지운 것은 뺀다.** 앞선 판은 `CREATE TABLE` 과
	# `ADD COLUMN` 만 모아 `sort -u` 했다 — `DROP COLUMN` 을 처리할 자리가
	# 없어서, 한 번 만들어진 컬럼은 나중에 지워도 **영원히 「있어야 하는 컬럼」**
	# 으로 남았다. 00020 이 이 저장소 최초의 DROP COLUMN 이라 그때까지 드러나지
	# 않았고, 드러났을 때의 모양은 더 나쁘다: 문서를 **정확하게** 고쳐 그 행을
	# 지우면 검사가 「마이그레이션에 있는 컬럼이 D30 에서 빠졌다」로 오탐한다.
	# 즉 맹점이 틀린 문서를 통과시키고 옳은 문서를 막는다.
	#
	# `ls` 로 정렬해 넘긴다 — cat 의 glob 순서에 기대면 삭제가 생성보다 먼저
	# 처리될 수 있다.
	# shellcheck disable=SC2012
	ls internal/migrations/*.sql | sort | xargs cat | perl -e 'my $s = do { local $/; <> };
		my %col;   # "table\tcolumn" => 1. 순서대로 넣고 뺀다.
		my $seq = 0;
		# Only the Up half: Down drops things, it does not define them.
		for my $chunk (split /^-- \+goose Up/m, $s) {
			my ($u) = $chunk =~ /(.*?)^-- \+goose Down/ms;
			$u = $chunk unless defined $u;
			while ($u =~ /CREATE TABLE (\w+) \((.*?)^\);/gms) {
				my ($t, $body) = ($1, $2);
				$col{"$t\t$1"} = ++$seq while $body =~ /^\s+([a-z_]+)\s+\S/gm;
			}
			# Two steps on purpose. A single pattern with a nested quantifier
			# ((?:[^;]*?ADD COLUMN[^;]*?)+) backtracks catastrophically and hung
			# the whole check on inputs where the statement did not match.
			while ($u =~ /ALTER TABLE (\w+)([^;]*);/gms) {
				my ($t, $body) = ($1, $2);
				$col{"$t\t$1"} = ++$seq while $body =~ /ADD COLUMN (\w+)/g;
				# `IF EXISTS` 를 건너뛴다. 없으면 컬럼 이름 대신 `IF` 를 지우게
				# 되고, 실제로 지워진 컬럼은 「있어야 하는 컬럼」으로 남는다 —
				# 위 주석이 말하는 그 맹점이 형태만 바꿔 되살아난다.
				delete $col{"$t\t$1"}     while $body =~ /DROP COLUMN (?:IF EXISTS )?(\w+)/g;
			}
		}
		print "$_\n" for keys %col;' | sort -u >"$T"/cd_sch_sql

	# table<TAB>column from D30. A heading may name more than one table
	# (`password_reset_tokens` · `email_verification_tokens`) and a table may
	# have more than one block (`users` plus `users 추가분`), so both are unions.
	perl -e 'my @l = <>; chomp @l;
		my (@cur, $incols);
		for my $i (0 .. $#l) {
			my $line = $l[$i];
			if ($line =~ /^### ([a-z_]+)\s*$/) { @cur = ($1); $incols = 0; next }
			if ($line =~ /^\*\*(.+)\*\*/) {
				my @t = $1 =~ /`([a-z_]+)`/g;
				if (@t) { @cur = @t; $incols = 0 }
				next;
			}
			unless ($line =~ /^\|/) { $incols = 0 unless $line =~ /^\s*$/; next }
			# Only a table whose first header cell is 컬럼 defines columns. D30
			# also has key/value tables — the settings key list is `키 | 값 |
			# 화면 | Phase`, and reading it as columns invented ten of them.
			if ($line =~ /^\|\s*컬럼\s*\|/) { $incols = 1; next }
			next unless @cur && $incols;
			# A row the document itself defers ("Phase 2에서 추가") is not part of
			# the migration being compared.
			next if $line =~ /Phase [0-9]에서 추가/;
			next unless $line =~ /^\|([^|]*)\|/;
			my $cell = $1;
			for my $c ($cell =~ /`([a-z_]+)`/g) {
				print "$_\t$c\n" for @cur;
			}
		}' "$DM" | sort -u >"$T"/cd_sch_doc

	if [ ! -s "$T"/cd_sch_doc ] || [ ! -s "$T"/cd_sch_sql ]; then
		err "$DM 또는 마이그레이션에서 컬럼을 하나도 읽지 못했다 (검사가 헛돌았다)"
	fi

	cut -f1 "$T"/cd_sch_sql | sort -u >"$T"/cd_sch_tbl
	n_col=0
	while read -r t; do
		[ -z "$t" ] && continue
		grep "^$t$(printf '\t')" "$T"/cd_sch_sql | cut -f2 | sort -u >"$T"/cd_sch_s1
		grep "^$t$(printf '\t')" "$T"/cd_sch_doc | cut -f2 | sort -u >"$T"/cd_sch_d1
		if [ ! -s "$T"/cd_sch_d1 ]; then
			err "마이그레이션이 만드는 테이블인데 $DM 에 정의가 없다: $t"
			continue
		fi
		n_col=$((n_col + $(wc -l <"$T"/cd_sch_s1 | tr -d ' ')))
		for c in $(comm -23 "$T"/cd_sch_d1 "$T"/cd_sch_s1); do
			err "$DM 이 마이그레이션에 없는 컬럼을 적었다: $t.$c"
		done
		for c in $(comm -13 "$T"/cd_sch_d1 "$T"/cd_sch_s1); do
			err "마이그레이션에 있는데 $DM 에 없는 컬럼: $t.$c"
		done
	done <"$T"/cd_sch_tbl
	done_ "$DM ↔ 마이그레이션: 테이블 $(wc -l <"$T"/cd_sch_tbl | tr -d ' ') 종 · 컬럼 $n_col 개 일치"
fi

# --- 15-3. every screen has a work item -------------------------------------
# A screen with no work item never gets built: the WBS is what someone reads to
# decide what to do next. Two screens added in the same session that added them
# to D11/D12/D19 were missed here, and nothing noticed.
#
# The WBS groups screens into ranges (`P-203~P-206`), so those are expanded
# before comparing — matching IDs literally would report 20 false misses.
begin
WBS=docs/81-work-breakdown.md
if [ ! -f "$WBS" ]; then
	err "작업 분해 문서가 없다: $WBS"
else
	perl -e 'my $t = do { local $/; <> };
		my %c;
		$c{$1} = 1 while $t =~ /\b([PA]-\d{3})\b/g;
		while ($t =~ /\b([PA])-(\d{3})\s*~\s*[PA]?-?(\d{3})\b/g) {
			$c{sprintf "%s-%03d", $1, $_} = 1 for ($2 .. $3);
		}
		print "$_\n" for sort keys %c;' "$WBS" >"$T"/cd_wbs_cov

	# Phase 0 is already built and released; its screens are history, not work.
	printf 'P-001\nP-002\n' | sort >"$T"/cd_wbs_done
	comm -23 "$T"/cd_def_scr_u "$T"/cd_wbs_cov >"$T"/cd_wbs_gap
	for id in $(comm -23 "$T"/cd_wbs_gap "$T"/cd_wbs_done); do
		err "$WBS 에 작업 항목이 없는 화면: $id (만들 사람이 이 화면을 볼 일이 없다)"
	done
	done_ "화면 $(wc -l <"$T"/cd_def_scr_u | tr -d ' ') 개 전부 작업 항목 보유 (Phase 0 구현분 제외)"
fi

# --- 16..18. the permission ↔ screen map agrees in both directions ----------
# D11 says which permission opens a screen; D15 says which screens a permission
# opens. They are written by hand in two files, so they drift unless checked.
begin
ACL=docs/15-access-control.md
if [ ! -f "$ACL" ]; then
	err "권한 문서가 없다: $ACL"
else
	# permission key -> screens, from D15 §2.2 only. Scoped to that section
	# because other tables in the file (the seed matrix in §2.5) start rows
	# with a backticked permission key too and would otherwise be read as
	# permission definitions with an empty screen list.
	perl -nle 'if (/^### 2\.2 /) { $in = 1; next }
		if ($in && /^### /) { $in = 0 }
		next unless $in;
		next unless /^\|\s*`([a-z][a-z0-9]*\.[a-z][a-z0-9_]*)`\s*\|([^|]*)\|([^|]*)\|([^|]*)\|([^|]*)\|/;
		($k, $scr) = ($1, $5);
		$scr =~ s/^\s+//; $scr =~ s/\s+$//;
		print "$k\t$scr"' "$ACL" >"$T"/cd_perm_map
	cut -f1 "$T"/cd_perm_map | sort -u >"$T"/cd_perm_def

	# 16. every 권한: used in D11 is a permission D15 defines
	perl -nle 'print $1 if /^\|\s*[PA]-\d{3}\s*\|[^|]*\|[^|]*\|[^|]*\|\s*권한:([a-z0-9._]+)\s*\|/' "$SCR" |
		sort -u >"$T"/cd_perm_used
	for p in $(comm -23 "$T"/cd_perm_used "$T"/cd_perm_def); do
		err "$ACL 에 정의되지 않은 권한을 화면이 요구한다: $p"
	done

	# 17. every permission names at least one screen, and those screens exist
	while IFS="$(printf '\t')" read -r key screens; do
		[ -z "$key" ] && continue
		if [ -z "$screens" ]; then
			err "권한에 사용 화면이 없다 (죽은 권한): $key"
			continue
		fi
		for s in $(printf '%s' "$screens" | tr ',' ' '); do
			case "$s" in [PA]-[0-9][0-9][0-9]) ;; *) continue ;; esac
			grep -q "^| $s |" "$SCR" || err "권한 $key 가 존재하지 않는 화면을 가리킨다: $s"
		done
	done <"$T"/cd_perm_map

	# 18. if a screen's 접근 is 권한:X, D15's row for X must list that screen.
	#
	# Redirection, not a pipe: a `while` on the right of a pipe runs in a
	# subshell and every err() would be lost — the M3 failure, which this
	# check reintroduced once already. scripts/selftest.sh injects a mismatch
	# here so it cannot come back a fourth time.
	perl -nle 'print "$1\t$2" if /^\|\s*([PA]-\d{3})\s*\|[^|]*\|[^|]*\|[^|]*\|\s*권한:([a-z0-9._]+)\s*\|/' \
		"$SCR" >"$T"/cd_scr_perm
	while IFS="$(printf '\t')" read -r id key; do
		[ -z "$id" ] && continue
		row=$(grep "^$key$(printf '\t')" "$T"/cd_perm_map)
		case "$row" in
		*"$id"*) ;;
		*) err "$ACL 의 $key 행이 $id 를 사용 화면으로 적지 않았다" ;;
		esac
	done <"$T"/cd_scr_perm

	# 19. §2.5 seed matrix must cover exactly the permissions §2.2 defines.
	# Two hand-written tables in one file drift the same way two files do.
	perl -nle 'if (/^### 2\.5 /) { $in = 1; next }
		if ($in && /^### /) { $in = 0 }
		next unless $in;
		print $1 if /^\|\s*`([a-z][a-z0-9]*\.[a-z][a-z0-9_]*)`\s*\|/' "$ACL" |
		sort -u >"$T"/cd_perm_seed
	for p in $(comm -23 "$T"/cd_perm_def "$T"/cd_perm_seed); do
		err "권한이 2.5 시드 매트릭스에 없다: $p"
	done
	for p in $(comm -13 "$T"/cd_perm_def "$T"/cd_perm_seed); do
		err "2.5 시드 매트릭스에 정의되지 않은 권한이 있다: $p"
	done
	done_ "권한 $(wc -l <"$T"/cd_perm_def | tr -d ' ') 종 · 화면↔권한 양방향 일치 · 시드 매트릭스 일치"
fi

# --- 19b. the RBAC seed migration matches D15 -------------------------------
# The seed is D15 §2.2 and §2.5 hand-copied into INSERT statements, and D81's
# own risk table says the mitigation is "parse the document table and compare",
# not "write the pairs out a second time". A missing grant is invisible until
# somebody gets a 403 on a screen nobody can explain, because permissions carry
# no implication (D15 §2.1) — one missing cell locks that screen for that role.
#
# This is the same drift M9/M11/M12 recorded three times: a decision changes in
# one document and its copy elsewhere keeps the old answer.
begin
# Phase 마다 시드 파일이 하나씩 는다. 목록을 **적지 않고 찾는다** — 적어
# 두었더니 Phase 3 시드를 새 파일에 넣는 순간 검사가 그것을 못 보고, 권한을
# 하나 빼도 조용히 통과했다. 목록은 다음 Phase 에서 또 낡는다.
SEEDS=$(grep -l 'INSERT INTO permissions\|INSERT INTO role_permissions' \
	internal/migrations/*.sql 2>/dev/null | sort | tr '\n' ' ')
if [ -z "$SEEDS" ] || [ ! -f "$ACL" ]; then
	err "RBAC 시드 마이그레이션 또는 권한 문서가 없다"
else
	# 파일마다 돌린다. perl 에 여러 파일을 주고 <> 로 한 번에 슬러프하면 내용이
	# 이어 붙고, 첫 `-- +goose Down` 에서 자르는 순간 **두 번째 시드가 통째로
	# 사라진다** — 검사는 조용히 통과한다.
	: >"$T"/cd_seed_sql
	for f in $SEEDS; do
		perl -e 'my $s = do { local $/; <> };
			($s) = $s =~ /(.*?)^-- \+goose Down/ms or exit;
			if ($s =~ /INSERT INTO permissions[^;]*?VALUES(.*?);/s) {
				my $b = $1;
				print "perm\t$1\n" while $b =~ /\(\s*'"'"'([a-z][a-z0-9._]*)'"'"'/g;
			}
			if ($s =~ /INSERT INTO role_permissions[^;]*?FROM \(VALUES(.*?)\)\s*AS/s) {
				my $b = $1;
				print "grant\t$1\t$2\n"
					while $b =~ /\(\s*'"'"'([a-z_]+)'"'"'\s*,\s*'"'"'([a-z][a-z0-9._]*)'"'"'\s*\)/g;
			}
			if ($s =~ /INSERT INTO roles[^;]*?VALUES(.*?);/s) {
				my $b = $1;
				print "role\t$1\n" while $b =~ /\(\s*'"'"'([a-z_]+)'"'"'/g;
			}' "$f" >>"$T"/cd_seed_sql
	done

	# D15 §2.2. **어느 Phase 까지 볼지를 적지 않고 유도한다** — `[12]` 로
	# 굳어 있었더니 Phase 3 시드를 넣는 순간 그 권한들이 "문서에 없는 것" 으로
	# 보고됐다. 심어진 권한의 Phase 중 가장 큰 값까지가 대조 범위다.
	perl -nle 'if (/^### 2\.2 /) { $i = 1; next } if ($i && /^### /) { $i = 0 }
		next unless $i;
		print "$1\t$2" if /^\|\s*`([a-z][a-z0-9]*\.[a-z][a-z0-9_]*)`\s*\|[^|]*\|[^|]*\|\s*(\d+)\s*\|/' \
		"$ACL" | sort -u >"$T"/cd_perm_phase
	# 범위는 **시드 파일이 스스로 밝힌 Phase** 에서 온다. 심어진 권한의 Phase
	# 최대값으로 구하면 순환이다 — 문서가 어떤 권한을 나중 Phase 로 옮겨도 그
	# 권한 자신이 범위를 넓혀서 위반이 사라진다. 시드는 "Phase N 권한" 이라고
	# 적고, 그 줄이 없으면 검사가 멈춘다.
	# 파일마다 요구한다. 하나만 있으면 되게 두면 새 시드가 표시를 빠뜨려도
	# 조용히 지나가고, 그 파일의 권한은 범위 밖으로 밀려 "심지 않았다" 가 아니라
	# 아무 말도 없이 통과한다.
	max_phase=0
	for f in $SEEDS; do
		ph=$(perl -nle 'print $1 if /^-- Phase (\d+) 권한/' "$f" | head -1)
		if [ -z "$ph" ]; then
			err "$f 에 '-- Phase N 권한' 표시가 없다 (대조 범위를 정할 수 없다)"
			continue
		fi
		[ "$ph" -gt "$max_phase" ] && max_phase=$ph
	done
	awk -F'\t' -v m="$max_phase" '$2+0 <= m { print "perm\t" $1 }' \
		"$T"/cd_perm_phase | sort -u >"$T"/cd_seed_doc
	# D15 §2.5, restricted to those permissions. ● is a global grant; ◐ is board
	# scoped and the preset writes it when a board is created (2.4) — it must
	# never appear in a seed, or every board is already public before anyone
	# chooses a preset.
	perl -nle 'if (/^### 2\.5 /) { $i = 1; next } if ($i && /^### /) { $i = 0 }
		next unless $i;
		next unless /^\|\s*`([a-z][a-z0-9]*\.[a-z][a-z0-9_]*)`\s*\|([^|]*)\|([^|]*)\|([^|]*)\|([^|]*)\|/;
		my ($k, @r) = ($1, $2, $3, $4, $5);
		my @n = ("anonymous", "member", "editor", "operator");
		# Compare the literal byte sequence: perl reads the file as bytes, so a
		# \x{25cf} wide character never equals the three UTF-8 bytes on the page.
		for my $j (0 .. 3) { my $v = $r[$j]; $v =~ s/\s//g;
			print "grant\t$n[$j]\t$k" if $v eq "●" }' "$ACL" >>"$T"/cd_seed_doc
	# §1.1 builtin roles.
	perl -nle 'if (/^### 1\.1 /) { $i = 1; next } if ($i && /^### /) { $i = 0 }
		next unless $i;
		print "role\t$1" if /^\|\s*`([a-z_]+)`\s*\|/' "$ACL" >>"$T"/cd_seed_doc

	sort -u "$T"/cd_seed_sql >"$T"/cd_seed_sql_s
	sort -u "$T"/cd_seed_doc >"$T"/cd_seed_doc_s
	# Grants are only expected for the Phase 1 permissions; D15 §2.5 also lists
	# later-phase rows, which this migration correctly does not seed.
	grep '^perm	' "$T"/cd_seed_doc_s | cut -f2 | sort -u >"$T"/cd_seed_p1
	awk -F'\t' 'NR==FNR{p[$0];next} $1!="grant" || ($3 in p)' \
		"$T"/cd_seed_p1 "$T"/cd_seed_doc_s >"$T"/cd_seed_want

	for l in $(comm -23 "$T"/cd_seed_want "$T"/cd_seed_sql_s | tr '\t' '/'); do
		err "RBAC 시드가 $ACL 에 있는 것을 심지 않았다: $l"
	done
	for l in $(comm -13 "$T"/cd_seed_want "$T"/cd_seed_sql_s | tr '\t' '/'); do
		err "RBAC 시드가 $ACL 에 없는 것을 심는다: $l"
	done
	n_seed=$(wc -l <"$T"/cd_seed_want | tr -d ' ')
	[ "$n_seed" -gt 0 ] || err "$ACL 에서 시드 대상을 하나도 읽지 못했다 (검사가 헛돌았다)"
	done_ "RBAC 시드 $n_seed 건(역할·Phase 1 권한·부여)이 $ACL 과 일치"
fi

# --- 19c. D81 is a runnable plan, and its progress record is honest ---------
# D82 turns D81 into a loop: scripts/next-task.sh picks the next task whose
# prerequisites are all done. Three things have to hold or that loop misleads
# or stalls, and none of them are visible by reading the table.
begin
if [ ! -f "$WBS" ]; then
	err "작업 분해 문서가 없다: $WBS"
else
	perl -e '
		my $wbs = shift;
		open my $fh, "<", $wbs or die "$wbs: $!\n";
		my (@order, %t);
		while (my $l = <$fh>) {
			next unless $l =~ /^\|\s*(W\d-\d+)\s*\|([^|]*)\|([^|]*)\|([^|]*)\|/;
			my ($id, $what, $pre, $out) = ($1, $2, $3, $4);
			next if exists $t{$id};
			push @order, $id;
			$t{$id} = { what => $what, out => $out,
				done => ($what =~ /\*\*\(완료/ ? 1 : 0),
				opt  => ($what =~ /\(선택\)/ ? 1 : 0),
				pre  => [ $pre =~ /(W\d-\d+)/g ] };
		}
		close $fh;
		unless (@order) { print "ERR\t작업을 하나도 읽지 못했다 (검사가 헛돌았다)\n"; exit }

		# 1. Prerequisites must name real tasks, or next-task.sh waits forever
		#    on something that does not exist.
		for my $id (@order) {
			for my $p (@{ $t{$id}{pre} }) {
				print "ERR\t$id 의 선행 $p 가 표에 없다\n" unless exists $t{$p};
			}
		}

		# 2. The graph must be acyclic. A cycle is a deadlock the loop cannot
		#    report as anything but "no task is ready", with no clue why.
		my %indeg = map { $_ => scalar grep { exists $t{$_} } @{ $t{$_}{pre} } } ();
		for my $id (@order) {
			$indeg{$id} = scalar grep { exists $t{$_} } @{ $t{$id}{pre} };
		}
		my @q = grep { $indeg{$_} == 0 } @order;
		my %seen = map { $_ => 1 } @q;
		my $n = 0;
		while (my $id = shift @q) {
			$n++;
			for my $o (@order) {
				next if $seen{$o};
				next unless grep { $_ eq $id } @{ $t{$o}{pre} };
				$indeg{$o}--;
				if ($indeg{$o} == 0) { push @q, $o; $seen{$o} = 1 }
			}
		}
		print "ERR\t선행 관계에 순환이 있다 (" . (scalar(@order) - $n) . "건이 정렬 불가) — 루프가 교착된다\n"
			if $n != scalar @order;

		# 3. A task marked done must have produced its deliverable. Marking a
		#    row complete costs two words; this is what makes it cost the work.
		for my $id (@order) {
			next unless $t{$id}{done};
			# \s* on both sides: a deliverable written with a stray space inside
			# the backticks used to be skipped silently, so a task could be marked
			# done and its missing file never noticed.
			for my $f ($t{$id}{out} =~ /`\s*([A-Za-z0-9_\/.\-]+\.(?:sql|go|sh|md|json|mod))\s*`/g) {
				next if -e $f;
				my @hit = grep { -e $_ } map { "$_/$f" }
					qw(internal/migrations docs scripts internal cmd .);
				print "ERR\t완료로 표시된 $id 의 산출물이 없다: $f\n" unless @hit;
			}
		}

		my $done = grep { $t{$_}{done} } @order;
		my $opt  = grep { $t{$_}{opt} } @order;
		my %ph;
		$ph{ substr($_, 0, 2) }++ for @order;
		print "OK\t" . scalar(@order) . "\t$done\t$opt\t"
			. join(",", map { "$_=$ph{$_}" } sort keys %ph) . "\n";
	' "$WBS" >"$T"/cd_wbs_loop

	while IFS="$(printf '\t')" read -r kind a b c d; do
		[ "$kind" = "ERR" ] && err "$WBS: $a"
	done <"$T"/cd_wbs_loop

	# 4. The summary table restates the counts by hand. It said 117 while the
	#    table held 123, which is the number a reader plans a schedule with.
	sums=$(grep '^OK	' "$T"/cd_wbs_loop)
	if [ -n "$sums" ]; then
		n_all=$(printf '%s' "$sums" | cut -f2)
		n_opt=$(printf '%s' "$sums" | cut -f4)
		per=$(printf '%s' "$sums" | cut -f5)
		perl -e 'my ($per, $all, $opt, $wbs) = @ARGV;
			my %want = map { my ($k, $v) = split /=/; ($k, $v) } split /,/, $per;
			open my $fh, "<", $wbs or die;
			my ($seen_total, %seen_ph);
			while (my $l = <$fh>) {
				if ($l =~ /^\|\s*Phase (\d)[^|]*\|\s*(\d+)\s*\|/) {
					$seen_ph{"W$1"} = $2;
				}
				if ($l =~ /^\|\s*\*\*합계\*\*\s*\|\s*\*\*(\d+)\*\*\s*\|\s*\*\*(\d+)\*\*/) {
					$seen_total = $1;
					print "요약표 선택 수 $2 가 실제 $opt 와 다르다\n" if $2 != $opt;
				}
			}
			for my $p (sort keys %want) {
				next unless exists $seen_ph{$p};
				print "요약표 $p 작업 수 $seen_ph{$p} 가 실제 $want{$p} 와 다르다\n"
					if $seen_ph{$p} != $want{$p};
			}
			print "요약표 합계 " . ($seen_total // "없음") . " 가 실제 $all 와 다르다\n"
				if !defined $seen_total || $seen_total != $all;
		' "$per" "$n_all" "$n_opt" "$WBS" >"$T"/cd_wbs_sum
		while read -r line; do
			[ -n "$line" ] && err "$WBS: $line"
		done <"$T"/cd_wbs_sum
		done_ "$WBS 작업 $n_all 건 · 선행 순환 없음 · 완료 $(printf '%s' "$sums" | cut -f3)건의 산출물 실재 · 요약표 일치"
	fi
fi

# --- 19d. D20's package list matches internal/ ------------------------------
# W1-02 was written as "재확인" — go look and compare. A one-time look is worth
# nothing the next time a package is added, and the package list is what someone
# reads to decide where new code goes. So the comparison runs every build.
#
# Only the shipped block counts. D20 also lists "Phase 1 이후 추가될 자리"
# (auth/, theme/, content/ ...), which are deliberately absent from the tree.
begin
ARCH=docs/20-architecture.md
if [ ! -f "$ARCH" ]; then
	err "아키텍처 문서가 없다: $ARCH"
else
	perl -nle 'if (/^## 패키지 구조/) { $i = 1; next }
		if ($i && /^Phase 1 이후/) { $i = 0 }
		next unless $i;
		print $1 if /^\s{2}([a-z][a-z0-9_]*)\/\s/' "$ARCH" | sort -u >"$T"/cd_pkg_doc

	# A directory is a package when it holds a non-test .go file. templates/
	# dirs hold embedded assets and no Go, so they are not packages and must not
	# be listed.
	find internal -name '*.go' -not -name '*_test.go' 2>/dev/null |
		sed 's|^internal/||; s|/[^/]*$||' | grep -v '/' | sort -u >"$T"/cd_pkg_real

	if [ ! -s "$T"/cd_pkg_doc ] || [ ! -s "$T"/cd_pkg_real ]; then
		err "$ARCH 또는 internal/ 에서 패키지를 하나도 읽지 못했다 (검사가 헛돌았다)"
	fi
	for p in $(comm -23 "$T"/cd_pkg_doc "$T"/cd_pkg_real); do
		err "$ARCH 이 없는 패키지를 현재 구조로 적었다: internal/$p (「Phase 1 이후」 블록으로 옮길 것)"
	done
	for p in $(comm -13 "$T"/cd_pkg_doc "$T"/cd_pkg_real); do
		err "internal/$p 가 $ARCH 「패키지 구조」에 없다 — 새 코드를 어디 둘지 문서가 답하지 못한다"
	done
	done_ "$ARCH 패키지 구조 $(wc -l <"$T"/cd_pkg_real | tr -d ' ') 개가 internal/ 과 일치"
fi

# --- 19e. internal/app/screens.go matches D11's screen table ----------------
# The boot self-check (D15 4.4 검사 5) compares every registered route against
# this map. A map that disagrees with D11 makes that check confidently wrong in
# both directions: a screen D11 renamed passes as unknown, and a class D11
# changed passes as agreeing. It is a hand-copied table, which is the exact
# shape of .ai/MISTAKES.md M9 — so it is compared, every build.
begin
INV=internal/app/screens.go
if [ ! -f "$INV" ]; then
	err "화면 인벤토리가 없다: $INV"
else
	perl -nle 'print "$1 $2" if /^\t"([PA]-\d+)":\s+SC(\d)/' "$INV" | sort >"$T"/cd_inv_go
	perl -F'\|' -nle 'next unless /^\| [PA]-\d+ /;
		for (@F) { s/^\s+|\s+$//g }
		$F[7] =~ /^SC-(\d)$/ and print "$F[1] $1"' "$SCR" | sort >"$T"/cd_inv_doc

	if [ ! -s "$T"/cd_inv_go ] || [ ! -s "$T"/cd_inv_doc ]; then
		err "$INV 또는 $SCR 에서 화면을 하나도 읽지 못했다 (검사가 헛돌았다)"
	fi
	for l in $(comm -23 "$T"/cd_inv_go "$T"/cd_inv_doc | tr ' ' ':'); do
		err "$INV 의 항목이 $SCR 과 다르다: $(echo "$l" | tr ':' ' ') — D11 에 없거나 유형이 다르다"
	done
	for l in $(comm -13 "$T"/cd_inv_go "$T"/cd_inv_doc | tr ' ' ':'); do
		err "$SCR 의 화면이 $INV 에 없다: $(echo "$l" | tr ':' ' ') — 부팅 점검이 이 화면을 모른다"
	done
	done_ "$INV 화면 $(wc -l <"$T"/cd_inv_doc | tr -d ' ') 개가 $SCR 과 일치"
fi

# --- 19g. P5 exemptions in code match D15's list ----------------------------
# UnsafeGETReason turns off "안전 메서드는 상태를 바꾸지 않는다" for one route.
# An exemption nobody reviewed is the same as no rule, so the list lives in D15
# and the code is compared against it every build.
begin
TREE=internal/app/tree.go
if [ ! -f "$TREE" ]; then
	err "라우트 트리가 없다: $TREE"
else
	# 코드 쪽: UnsafeGETReason 이 붙은 라우트의 화면 ID.
	perl -nle 'if (/Screen: "([PA]-\d+)"/) { $id = $1 }
		print $id if /UnsafeGETReason:/ && $id' "$TREE" | sort -u >"$T"/cd_p5_go
	# 문서 쪽: 「P5 예외」표의 화면 ID.
	perl -nle 'if (/^### P5 예외/) { $in = 1; next } if ($in && /^#{2,3} /) { $in = 0 }
		print $1 if $in && /^\|.*\(([PA]-\d+)\)/' "$ACL" | sort -u >"$T"/cd_p5_doc

	for l in $(comm -23 "$T"/cd_p5_go "$T"/cd_p5_doc); do
		err "$TREE 의 P5 예외가 $ACL 「P5 예외」에 없다: $l"
	done
	for l in $(comm -13 "$T"/cd_p5_go "$T"/cd_p5_doc); do
		err "$ACL 이 예외로 적었는데 코드에 없다: $l"
	done
	done_ "P5 예외 $(wc -l <"$T"/cd_p5_doc | tr -d ' ') 건이 $ACL 과 $TREE 에서 일치"
fi

# --- 19f. internal/commerce/state.go matches D14's order state diagram ------
# D14 5절 opens by naming the commonest mistake: a dropdown listing every status
# with no server check. The defence is that the Go table IS the diagram — so the
# two are compared rather than hand-copied (.ai/MISTAKES.md M9). An arrow the
# document adds and the code misses is a transition an operator cannot make; one
# the code has and the document does not is a transition nobody agreed to.
begin
SM=internal/commerce/state.go
FLOW=docs/14-screen-flows.md
if [ ! -f "$SM" ] || [ ! -f "$FLOW" ]; then
	err "상태머신 또는 흐름 문서가 없다: $SM / $FLOW"
else
	# The mermaid arrows, minus the [*] endpoints — those are "이 상태가
	# 최종이다" markers and D14 says they have no screen.
	# Scoped to 5절: D14 holds several diagrams and the others use arrows of the
	# same shape — an unscoped read pulled a login-flow edge in as a transition.
	perl -nle 'if (/^## 5\. 주문 상태머신/) { $in = 1; next } if ($in && /^## /) { $in = 0 }
		next unless $in;
		print "$1>$2" if /^\s*(\S+)\s*-->\s*(\S+):/ && $1 ne "[*]" && $2 ne "[*]"' \
		"$FLOW" | sort -u >"$T"/cd_sm_doc
	# The Go map: `StatusX: {` opens a source state, `StatusY: {...}` inside it
	# is one arrow. Both sides are printed as the Korean labels the constants
	# hold, so the comparison does not depend on the Go identifier names.
	perl -nle '
		if (/^\tStatus(\w+)\s+Status = "([^"]+)"/) { $label{$1} = $2; next }
		if (/^\tStatus(\w+): \{$/)  { $from = $label{$1} // "?$1"; next }
		if (/^\t\},?$/)              { $from = undef; next }
		if ($from && /^\t\tStatus(\w+):\s*\{/) {
			print "$from>" . ($label{$1} // "?$1");
		}' "$SM" | sort -u >"$T"/cd_sm_go

	if [ ! -s "$T"/cd_sm_doc ] || [ ! -s "$T"/cd_sm_go ]; then
		err "$FLOW 또는 $SM 에서 전이를 하나도 읽지 못했다 (검사가 헛돌았다)"
	fi
	for l in $(comm -23 "$T"/cd_sm_go "$T"/cd_sm_doc); do
		err "$SM 에 있는데 $FLOW 다이어그램에 없는 전이: $(echo "$l" | tr '>' ' ')"
	done
	for l in $(comm -13 "$T"/cd_sm_go "$T"/cd_sm_doc); do
		err "$FLOW 다이어그램에 있는데 $SM 에 없는 전이: $(echo "$l" | tr '>' ' ')"
	done
	done_ "주문 상태 전이 $(wc -l <"$T"/cd_sm_doc | tr -d ' ') 건이 $FLOW 와 $SM 에서 일치 (FR-604)"
fi

# --- 20. D80's planning-completeness table counts match the documents -------
# That table is what anyone asking "얼마나 됐나" reads first, and every number in
# it is copied by hand from another document. The 2026-08-02 version was stale
# in five cells — FR 87 (80), NFR 25 (31), 화면 99 (101), 커버리지 35 (36),
# 템플릿 42 (43) — while `make check` stayed green (.ai/MISTAKES.md M12).
# A count nobody recomputes is a wrong answer wearing a checkmark.
begin
ROADMAP=docs/80-roadmap.md
if [ ! -f "$ROADMAP" ]; then
	err "로드맵 문서가 없다: $ROADMAP"
else
	# Expected values, recomputed from the documents that own them.
	{
		printf '10-requirements.md\t%s %s\n' \
			"$(perl -nle 'print $1 if /^\| (FR-\d{3}) /' "$REQ" | sort -u | wc -l | tr -d ' ')" \
			"$(perl -nle 'print $1 if /^\| (NFR-\d{3}) /' "$REQ" | sort -u | wc -l | tr -d ' ')"
		printf '11-screens.md\t%s\n' "$(wc -l <"$T"/cd_def_scr_u | tr -d ' ')"
		printf '15-access-control.md\t%s %s\n' \
			"$(perl -nle 'if (/^### 1\.1 /) { $in = 1; next } if ($in && /^#{2,3} /) { $in = 0 }
				print $1 if $in && /^\|\s*`([a-z_]+)`\s*\|/' "$ACL" | sort -u | wc -l | tr -d ' ')" \
			"$(wc -l <"$T"/cd_perm_def | tr -d ' ')"
		printf '16-data-coverage.md\t%s\n' "$(wc -l <"$T"/cd_tbl_cov | tr -d ' ')"
		printf '17-theme-contract.md\t%s\n' \
			"$(perl -nle 'print $1 if /^\|\s*`([a-z][a-z0-9\/._-]*\.(?:html|xml|txt))`\s*\|/' "$THEME" |
				sort -u | wc -l | tr -d ' ')"
		printf '19-screen-io.md\t%s\n' "$(wc -l <"$T"/cd_io_spec | tr -d ' ')"
		printf '81-work-breakdown.md\t%s\n' \
			"$(perl -nle 'print $1 if /^\|\s*(W\d-\d+)\s*\|/' "$WBS" | sort -u | wc -l | tr -d ' ')"
		printf '90-conventions.md\t%s\n' "$(ls docs/*.md .ai/*.md | wc -l | tr -d ' ')"
	} >"$T"/cd_rm_want

	# Rows of the 기획 완결성 table only. Phase sections link to the same
	# documents but their numbers are requirement IDs and section numbers, so
	# scanning past this heading would produce nothing but false positives.
	#
	# Links are captured before they are stripped: `[D10](10-requirements.md)`
	# would otherwise contribute a stray "10" to the row's numbers.
	perl -nle 'if (/^## 기획 완결성/) { $in = 1; next }
		if ($in && /^#{2,3} /) { $in = 0 }
		next unless $in && /^\|/;
		my @doc = /\]\(([0-9]{2}-[a-z-]+\.md)\)/g;
		next unless @doc;
		(my $bare = $_) =~ s/\[[^\]]*\]\([^)]*\)//g;
		my @num = $bare =~ /(\d+)/g;
		print "$_\t$.\t@num" for @doc' "$ROADMAP" >"$T"/cd_rm_have

	# Compared as an ordered sequence, not as a set. `(FR 80 / NFR 31)` and
	# `(FR 31 / NFR 80)` contain the same two numbers, and set membership called
	# the swapped one correct — a row can be wrong while every figure in it is
	# real. Order is the only thing that distinguishes them.
	n_rm=0
	while IFS="$(printf '\t')" read -r doc ln nums; do
		[ -z "$doc" ] && continue
		want=$(grep "^$doc$(printf '\t')" "$T"/cd_rm_want | cut -f2)
		[ -z "$want" ] && continue # a row for a document that states no count
		n_rm=$((n_rm + 1))
		[ "$nums" = "$want" ] ||
			err "$ROADMAP:$ln $doc 행의 숫자가 문서에서 센 값과 다르다: [${nums:-없음}] vs [$want]"
	done <"$T"/cd_rm_have
	[ "$n_rm" -gt 0 ] || err "$ROADMAP 기획 완결성 표에서 숫자를 가진 행을 하나도 읽지 못했다 (검사가 헛돌았다)"
	done_ "$ROADMAP 기획 완결성 $n_rm 행의 숫자가 각 문서에서 센 값과 일치"
fi

# ---- 마이그레이션이 CHANGELOG 에 들어갔는가 (NFR-307, W4-03) ------------------
#
# 운영자는 업그레이드 전에 CHANGELOG 만 읽는다 (D70). 스키마를 바꾸는 릴리즈가
# 거기 없으면, 되돌릴 수 없는 변경을 모르고 올린 뒤에야 알게 된다.
#
# 목록을 하드코딩하지 않고 **디렉터리에서 센다** — 하드코딩하면 새 마이그레이션이
# 검사에 안 보이고, 그 상태가 바로 이 검사가 막으려는 것이다.
CL=CHANGELOG.md
if [ -f "$CL" ]; then
	mig_missing=0
	mig_n=0
	for f in internal/migrations/*.sql; do
		[ -f "$f" ] || continue
		name=$(basename "$f")
		mig_n=$((mig_n + 1))
		grep -qF "$name" "$CL" || { err "$CL 에 없는 마이그레이션: $name"; mig_missing=1; }
	done
	if [ "$mig_n" -eq 0 ]; then
		err "마이그레이션을 하나도 찾지 못했다 (검사가 헛돌았다)"
	elif [ "$mig_missing" -eq 0 ]; then
		printf '  ✓ 마이그레이션 %s 개가 전부 %s 에 있다\n' "$mig_n" "$CL"
	fi
	# 다운그레이드 경로가 무엇인지 적혀 있어야 한다. `Down` 이 있다는 것과
	# 되돌릴 수 있다는 것은 다르다 (NFR-308).
	# **가장 최근 릴리즈 절 안에서 찾는다.** 파일 어딘가에 한 번 적혀 있으면
	# 통과하게 두면, 다음 릴리즈가 파괴적 변경을 넣고 아무 말도 안 해도 옛
	# 문장 하나로 계속 초록이 된다.
	latest_section=$(awk '/^## /{n++} n==1' "$CL")
	if [ -z "$latest_section" ]; then
		err "$CL 에서 릴리즈 절을 찾지 못했다 (검사가 헛돌았다)"
	elif printf '%s\n' "$latest_section" | grep -q "백업 복원"; then
		printf '  ✓ %s 의 최신 릴리즈 절이 되돌릴 수 없는 변경의 경로를 밝힌다\n' "$CL"
	else
		err "$CL 의 최신 릴리즈 절에 다운그레이드 경로(백업 복원)가 없다 (NFR-308)"
	fi
else
	err "$CL 이 없다"
fi

# --- 28b. D11 의 경로·메서드가 실제 라우트와 같다 --------------------------
#
# 부팅 자체 점검은 **화면 ID** 만 본다 — D11 에 있는 id 가 라우트에 있는가.
# 경로와 메서드는 보지 않으므로, 같은 id 로 다른 주소를 등록해도 조용히 통과한다.
# 실제로 일곱 화면이 그렇게 갈라져 있었다: A-508 은 문서가
# `/admin/payments/reconcile`, 구현이 `/admin/reconcile`; A-514·A-515·A-517 은
# `/admin/stock/*` 대 `/admin/scan/*`; A-513 은 `{id}` 유무; A-404·A-405 는
# 문서가 GET 을 적었는데 구현은 POST 뿐이다.
#
# **문서가 거짓이면 그 문서를 보고 만든 것이 전부 어긋난다.** D11 은 화면의
# 단일 정의이므로(D90) 여기서 대조한다.
begin
perl -ne 'next unless /^\|\s*([PA]-\d{3})\s*\|\s*[^|]+\|\s*`([^`]+)`\s*\|\s*([^|]+?)\s*\|/;
	my ($id, $path, $m) = ($1, $2, $3);
	for my $meth (split /\s*,\s*/, $m) {
		next unless $meth =~ /^(GET|POST|PUT|DELETE|PATCH)$/;
		print "$id\t$meth\t$path\n";
	}' docs/11-screens.md | sort -u >"$T"/cd_scr_want

# **파일 전체를 한 덩어리로 읽는다.** `Route{...}` 는 줄바꿈되어 등록되는
# 것이 있어서(P-514 등), 줄 단위로 훑으면 그 라우트가 「없는 것」이 된다 —
# 처음 만든 판이 실제로 그렇게 두 화면을 놓쳤다.
perl -0ne 'print "$1\t$2\t$3\n"
	while /Screen:\s*"([PA]-\d{3})",\s*Method:\s*"([A-Z]+)",\s*\n?\s*Pattern:\s*"([^"]+)"/gs' \
	internal/app/tree.go | sort -u >"$T"/cd_scr_have

if [ ! -s "$T"/cd_scr_want ] || [ ! -s "$T"/cd_scr_have ]; then
	err "D11 표 또는 tree.go 의 라우트를 읽지 못했다 (검사가 헛돌았다)"
else
	# 다른 문으로 서비스되는 화면과 와일드카드는 대조 대상이 아니다
	# (internal/app/screens.go servedOutsideTree). P-908 사이트 API·P-909 앱 문자 로그인·A-214 사이트 관리자 화면의
	# 라우트는 사이트 실행 파일이 정한다 (D42).
	grep -vE '^(P-001|P-002|P-903|P-904|P-905|P-908|P-909|A-102|A-214)\b' "$T"/cd_scr_want |
		grep -v '\*' >"$T"/cd_scr_want2
	for row in $(comm -23 "$T"/cd_scr_want2 "$T"/cd_scr_have | tr '\t' '|'); do
		err "D11 이 적은 라우트가 구현에 없다: $(echo "$row" | tr '|' ' ')"
	done
	done_ "D11 의 라우트 $(wc -l <"$T"/cd_scr_want2 | tr -d ' ')개가 전부 구현과 일치"
fi

# --- 28c. 모든 라우트를 어떤 화면이 가리킨다 --------------------------------
#
# **만들어 두고 잇지 않으면 없는 것과 같다.** 라우트가 있고 핸들러가 있고
# 화면까지 있는데 그 주소를 가리키는 링크나 폼이 하나도 없으면, 사용자는 주소를
# 직접 치지 않는 한 그 기능에 닿을 수 없다. 부팅 자체 점검도 28b 도 「라우트가
# 있는가」만 보므로 이것을 통과시킨다.
#
# 이 검사를 처음 돌렸을 때 나온 것: 글 삭제(P-207)·댓글 수정과 삭제(P-209·210)·
# 구매확정(P-510)·인증 메일 재발송(P-113)·교환 차액 결제(P-514)·메뉴 삭제·
# 카테고리 생성·관리자 환불과 반품 처리·QR 라벨. 전부 코드가 있는데 누를 자리가
# 없었다.
#
# **모양으로만 대조한다.** `{x}` 를 한 조각으로 치환해 맞추므로 `/verify/{token}`
# 은 `/verify/resend` 에 맞을 수 있다 — 그래서 그런 화면은 아래 목록에 이유와
# 함께 적는다. 실행 시점의 도달 가능성은 `make crawl` 이 본다.
begin
route_unlinked_reason() {
	case "$1 $2" in
	"GET /admin") echo "308 리다이렉트 — 화면이 아니다" ;;
	"GET /auth/{provider}/callback") echo "소셜 제공자가 되돌려 보낸다" ;;
	# /checkout/success 는 PG 의 successUrl 이다. 결제 화면의 「결제창이 열리지
	# 않으면」 폼이 이 주소를 가리켜 이 검사를 통과시키고 있었는데, 그 폼은
	# 파라미터 없이 와서 누를 때마다 실패했다 — 링크가 있다고 닿는 것이 아니다.
	"GET /checkout/success" | "GET /checkout/complete" | "GET /checkout/fail") echo "결제창이 되돌려 보낸다" ;;
	"GET /healthz") echo "운영 감시가 부른다" ;;
	"GET /robots.txt" | "GET /sitemap.xml") echo "크롤러가 읽는다" ;;
	"GET /static/{path...}") echo "문서가 자산을 건다" ;;
	"GET /shop/images/{id}") echo "문서가 <img src> 로 건다" ;;
	"GET /media/{id}" | "GET /media/{id}/thumb") echo "본문 HTML·목록이 <img src> 로 건다" ;;
	"POST /board/{slug}/media" | "POST /admin/pages/media") echo "에디터가 사진을 XHR 로 올린다 (data-upload)" ;;
	"GET /shop/p/{slug}/variant") echo "htmx 가 부른다" ;;
	"GET /verify/{token}" | "GET /password/reset/{token}") echo "메일의 링크로 들어온다" ;;
	"GET /password/new") echo "메일의 재설정 링크가 토큰을 쿠키로 옮기고 보낸다 (D60 「비밀이 든 주소」)" ;;
	"POST /board/{slug}/{id}/comments") echo "폼 action 을 핸들러가 넘긴다 (CommentForm.Action)" ;;
	*) echo "" ;;
	esac
}

find internal/theme/builtin internal/app/templates -name '*.html' -exec cat {} + >"$T"/cd_tpl 2>/dev/null
cat internal/admin/shell.go >>"$T"/cd_tpl
perl -0ne 'print "$1\t$2\n"
	while /Screen:\s*"[PA]-\d{3}",\s*Method:\s*"([A-Z]+)",\s*\n?\s*Pattern:\s*"([^"]+)"/gs' \
	internal/app/tree.go | sort -u >"$T"/cd_routes

if [ ! -s "$T"/cd_routes ] || [ ! -s "$T"/cd_tpl ]; then
	err "라우트 또는 템플릿을 읽지 못했다 (검사가 헛돌았다)"
else
	linked=0
	while IFS="$(printf '\t')" read -r meth pat; do
		[ -n "$pat" ] || continue
		re=$(printf '%s' "$pat" | sed 's|{\$}||; s|{[^}]*\.\.\.}|.*|g; s|{[^}]*}|[^"/]*|g')
		if grep -qE "(action|href|Path:)[ =]*\"$re\"" "$T"/cd_tpl; then
			linked=$((linked + 1))
			continue
		fi
		why=$(route_unlinked_reason "$meth" "$pat")
		[ -n "$why" ] || err "어느 화면도 가리키지 않는 라우트: $meth $pat"
	done <"$T"/cd_routes
	done_ "라우트 $linked 개를 화면이 가리킨다"
fi

# --- 29. handlerJudged 에 적힌 권한은 실제로 핸들러가 판정한다 --------------
#
# 이 목록에 적힌 권한은 부팅 자체 점검의 「어떤 라우트도 쓰지 않는 권한」 경고에서
# 빠진다. 그러니 판정하지 않는 권한을 여기 적으면 죽은 권한이 조용히 숨는다 —
# 경고를 끄는 목록은 그 자체로 검사가 필요하다. Can 과 CanOn 을 모두 본다:
# 라우트가 선언할 수 없는 이유는 게시판 스코프 말고도 있다 (한 경로가 두 동작을
# 받는 경우, 전이 대상이 폼 값에 있는 경우).
begin
perl -nle 'if (/^var handlerJudged = map\[string\]bool\{/) { $in = 1; next }
	if ($in && /^\}/) { $in = 0 }
	print $1 if $in && /^\t"([a-z][a-z_.]+)":\s+true,/;' internal/app/screens.go | sort -u >"$T"/cd_bs_list
# admin 패키지도 본다. 게시판 스코프 판정은 공개 화면(internal/app)과 관리자
# 화면(internal/admin) 양쪽에 있고, 한쪽만 훑으면 실제로 판정하는 권한을
# 「판정하지 않는다」고 보고한다 — 실제로 comment.moderate 가 그렇게 걸렸다.
# 판정 형태는 하나가 아니다: `Can("x")`, `CanOn("x", board)`, 그리고
# `perm := "x"; d.require(w, r, perm)` 처럼 변수로 넘기는 것도 있다. 형태를
# 열거하면 새 형태가 생길 때마다 이 검사가 거짓 경고를 낸다 — 그래서 **핸들러
# 소스에 그 이름이 문자열로 나오는지**만 본다. 잡으려는 것은 "어디서도 언급되지
# 않는 권한" 이고, 그 목적에는 이것으로 충분하다.
# **목록이 있는 파일은 제외한다.** screens.go 를 함께 훑으면 목록의 항목이
# 자기 자신을 만족시켜 검사가 통째로 헛돈다 — 실제로 주입한 가짜 권한이 그렇게
# 통과했다.
perl -nle 'print $1 while /"([a-z][a-z_]+\.[a-z_]+)"/g' \
	$(ls internal/app/*.go internal/admin/*.go | grep -v 'internal/app/screens\.go') |
	grep -v '^$' | sort -u >"$T"/cd_bs_used

if [ ! -s "$T"/cd_bs_list ]; then
	err "internal/app/screens.go 의 handlerJudged 를 읽지 못했다 (검사가 헛돌았다)"
elif [ ! -s "$T"/cd_bs_used ]; then
	err "핸들러에서 Can/CanOn 호출을 하나도 찾지 못했다 (검사가 헛돌았다)"
else
	for p in $(comm -23 "$T"/cd_bs_list "$T"/cd_bs_used); do
		err "handlerJudged 에 적혔는데 핸들러가 판정하지 않는다: $p"
	done
	done_ "handlerJudged $(wc -l <"$T"/cd_bs_list | tr -d ' ')개가 전부 핸들러에서 판정된다"
fi

# --- 30. docs/schema.sql 이 마이그레이션보다 뒤처지지 않았다 ---------------
#
# 이 파일은 ERD 도구에 올리는 통합 DDL 이고 `make schema` 가 만든다. 만드는
# 데 데이터베이스가 필요하므로 여기서 다시 뽑아 비교할 수는 없다 — 대신
# **마이그레이션이 만드는 테이블이 전부 들어 있는지**만 본다. 테이블을 추가한
# 마이그레이션을 넣고 재생성을 잊으면 여기서 걸린다.
#
# 이 검사가 필요한 이유는 이미 겪었다: `orders.user_id` 가 문서에는 RESTRICT,
# 스키마에는 SET NULL 로 갈라져 있었고 아무도 몰랐다. 손으로 맞추는 사본은
# 반드시 어긋나므로, 사본을 두려면 어긋남을 기계가 잡아야 한다.
begin
SCHEMA_SQL=docs/schema.sql
if [ ! -f "$SCHEMA_SQL" ]; then
	err "$SCHEMA_SQL 이 없다 — make schema"
else
	perl -nle 'print lc $1 while /^CREATE TABLE (?:IF NOT EXISTS )?(\w+)/gi' \
		internal/migrations/*.sql | sort -u >"$T"/cd_sch_mig
	perl -nle 'print lc $1 while /^CREATE TABLE (?:public\.)?(\w+)/gi' \
		"$SCHEMA_SQL" | sort -u >"$T"/cd_sch_dump

	[ -s "$T"/cd_sch_mig ] ||
		err "마이그레이션에서 CREATE TABLE 을 하나도 읽지 못했다 (검사가 헛돌았다)"
	[ -s "$T"/cd_sch_dump ] ||
		err "$SCHEMA_SQL 에서 CREATE TABLE 을 하나도 읽지 못했다 (검사가 헛돌았다)"

	for t in $(comm -23 "$T"/cd_sch_mig "$T"/cd_sch_dump); do
		err "$SCHEMA_SQL 에 없는 테이블: $t — 재생성이 필요하다 (make schema)"
	done
	done_ "$SCHEMA_SQL 이 마이그레이션의 테이블 $(wc -l <"$T"/cd_sch_mig | tr -d ' ')개를 전부 담고 있다"
fi

# --- 30-1. D19 오류표가 쓰는 상태코드는 0.3 규약에 선언돼 있다 --------------
#
# **규약이 문서 안에서만 살아 있으면 표가 하나씩 어긋난다.** 0.3 은 코드 여섯
# 개를 선언했는데 오류표는 400·413·500·502 를 백 번 가까이 썼다 — 선언에 없는
# 코드는 무엇을 뜻하는지 합의된 적이 없다는 뜻이고, 실제로 재고 네 행이 400
# 으로 적힌 채 구현은 전부 422 였다. 상황 칸은 기계가 못 읽지만 **코드 칸은
# 읽는다** — 읽을 수 있는 만큼은 잡는다.
begin
IO=docs/19-screen-io.md
if [ ! -f "$IO" ]; then
	err "$IO 가 없다"
else
	# 0.3 의 표는 첫 칸이 백틱에 싸인 코드다.
	perl -nle 'if (/^### 0\.3 HTTP 코드 규약/) { $in = 1; next } if ($in && /^### /) { $in = 0 }
		next unless $in;
		print $1 if /^\|\s*`(\d{3})`\s*\|/' "$IO" | sort -u >"$T"/cd_io_codes_def
	# **오류표의 행을 한 곳에서 뽑아 30-1 과 30-2 가 같은 것을 본다.** 두 검사가
	# 각자 정규식을 들고 있었을 때 둘 다 「코드 칸이 숫자뿐인 행」만 봤고, 뒤에
	# 설명이 붙은 칸(`302 → P-402`, `400, **본문 없음**`, `409. **DB 가 막는다**`,
	# `422 / 404`, `200 (저장됨)`)은 **통째로 안 읽혀 두 검사를 조용히 빠져나갔다**.
	# 그렇게 빠져나간 아홉 행이 `302` 였는데 저장소에 `http.StatusFound` 는 한
	# 곳도 없다(`http.StatusSeeOther` 215 곳) — 백틱 식별자까지 붙어 기계가 본
	# 것처럼 보이는데 본 적이 없는 자리다.
	#
	# 표는 머리글로 찾는다. 오류표에는 `HTTP` 칸이 있고, **몇 번째 칸인지는
	# 표마다 다르다** (P-408 은 `| # | 상황 | HTTP | …`). 머리글에서 `HTTP` 와
	# 상황 칸의 자리를 읽어 그 자리만 본다 — 자리를 고정하면 로그 칸의
	# `` `Error` `` 를 오류 식별자로 읽는 것 같은 일이 생긴다.
	#
	# 출력: 줄번호 · 화면 · 상황 칸 · 코드 칸.
	perl -nle 'if (/^### ([PA]-\d{3}) /) { $scr = $1 }
		my @c = split /\|/, $_, -1; shift @c;
		my $norm = sub { my $s = shift // ""; $s =~ s/\*\*//g; $s =~ s/^\s+|\s+$//g; $s };
		if (grep { $norm->($_) eq "HTTP" } @c) {
			($ih) = grep { $norm->($c[$_]) eq "HTTP" } 0 .. $#c;
			($is) = grep { $norm->($c[$_]) =~ /^(상황|조건)$/ } 0 .. $#c;
			$is = 0 unless defined $is;
			next;
		}
		if (defined $ih && !/^\|/) { undef $ih; next }
		next unless defined $ih && /^\|/;
		next if /^\|\s*-+/;
		printf "%d\t%s\t%s\t%s\n", $., $scr // "?", $norm->($c[$is]), $norm->($c[$ih]);' \
		"$IO" >"$T"/cd_io_rows

	# 코드 칸에서 세 자리 수를 전부 읽는다. `P-402`·`A-512` 처럼 앞뒤가 이어진
	# 것은 코드가 아니다.
	awk -F'\t' '{ c = $4
		while (match(c, /[0-9][0-9][0-9]/)) {
			d = substr(c, RSTART, 3)
			pre = RSTART > 1 ? substr(c, RSTART - 1, 1) : " "
			post = substr(c, RSTART + 3, 1)
			if (pre !~ /[-A-Za-z0-9_]/ && post !~ /[-A-Za-z0-9_]/) print $1 "\t" d
			c = substr(c, RSTART + 3)
		} }' "$T"/cd_io_rows | sort -u >"$T"/cd_io_codes_use

	[ -s "$T"/cd_io_codes_def ] ||
		err "$IO 0.3 절에서 코드 규약을 하나도 읽지 못했다 (검사가 헛돌았다)"
	[ -s "$T"/cd_io_rows ] ||
		err "$IO 오류표의 행을 하나도 읽지 못했다 (검사가 헛돌았다)"
	[ -s "$T"/cd_io_codes_use ] ||
		err "$IO 오류표에서 상태코드를 하나도 읽지 못했다 (검사가 헛돌았다)"

	n_bad=0
	while IFS="$(printf '\t')" read -r ln code; do
		[ -z "$code" ] && continue
		grep -q "^$code\$" "$T"/cd_io_codes_def || {
			err "$IO:$ln 오류표가 0.3 에 없는 상태코드를 쓴다: $code"
			n_bad=$((n_bad + 1))
		}
	done <"$T"/cd_io_codes_use
	[ "$n_bad" -eq 0 ] &&
		done_ "$IO 오류표의 상태코드가 0.3 규약 $(wc -l <"$T"/cd_io_codes_def | tr -d ' ')종 안에 있다"
fi

# --- 30-2. D19 오류표가 인용한 오류를 그 화면의 핸들러와 대조한다 ----------
#
# **30-1 은 「규약 안의 코드인가」만 본다.** 어느 행이 어느 핸들러의 어느 분기인지는
# 상황 칸(자연어)에 있어 기계가 못 읽는다 — 재고 네 행이 `400` 으로 적힌 채
# 구현이 `422` 였던 것을 사람이 읽고서야 찾았다.
#
# 그래서 상황 칸에 **오류 식별자**(`ErrOutOfStock`)를 적을 수 있게 하고, 적힌
# 행만 구현과 잇는다.
#
# **화면까지 본다.** 앞선 판은 저장소 전체에서 (오류 → 코드) 를 한 표로 모아
# 「어딘가에 그 조합이 있으면 통과」였다. 그러면 **그 화면이 낼 수 없는 오류를
# 인용해도 통과한다** — A-507 행에 `ErrTransitionNotAllowed` 를 잘못 달았는데,
# 같은 파일의 다른 함수(A-506·A-511)가 그 조합을 쓴다는 이유로 초록이었다.
# 그 화면의 핸들러가 실제로 그 오류를 그 코드로 내는지를 본다.
#
# **적히지 않은 행은 여전히 대조되지 않는다.** 그 수를 함께 알린다 — 얼마나
# 이어졌는지 말하지 않으면 이 검사가 전부를 본다고 읽힌다.
begin
if [ ! -f "$IO" ]; then
	err "$IO 가 없다"
else
	# **헬퍼가 들고 있는 상태코드를 푼다.** 분기 본문이 `d.notFound(w, r)` 한
	# 줄이면 코드는 그 헬퍼 안에 있다 — 53 개 (오류, 함수) 조합이 그 모양이라
	# 「대조할 수 없다」로 남아 있었다. 헬퍼가 헬퍼를 부르는 것도 따라간다(고정점).
	#
	# **본문 최상위(탭 하나)만 본다.** 함수 전체를 훑던 판은 `refundError` 를
	# `{404, 422}` 로 읽었다 — 그 404 는 「주문이 안 보이면」이라는 **다른 조건의
	# 조기 반환**인데 오류 분기의 결과와 뭉뚱그려졌고, 그러면 그 헬퍼를 타는 행이
	# 표에 404 를 잘못 적어도 통과한다. 헬퍼의 결과는 **끝까지 갔을 때 하는 일**
	# 이고, 그것만 최상위에 있다. 중첩 안에서만 코드가 나오는 헬퍼는 아무것도
	# 못 읽어 "?" 가 되고 「대조할 수 없다」로 실패한다 — 넓게 통과시키지 않는다.
	# **키는 `리시버타입.이름` 이다.** 이름만으로 모으면 두 패키지가 같은 이름의
	# 헬퍼를 가지는 순간 **서로 다른 코드가 한 버킷으로 조용히 합쳐진다** — 그
	# 방향은 "모르면 실패" 가 아니라 「더 넓은 집합으로 통과」라 이 검사의 목적을
	# 무력화한다. 지금도 `Can`·`CanOn` 이 `Actor` 와 `adminCaller` 에 겹쳐 있다.
	# 리시버 **변수 이름**도 파일마다 다르므로(`d`·`c`·`r`·`a`·`s`) 선언에서
	# 읽어 쓴다 — `d\.` 로 못 박으면 나머지 넷의 호출을 통째로 놓친다.
	perl -0777 -ne 'while (/(^func \((\w+) \*?(\w+)\) (\w+)\([^)]*\)[^{]*\{(.*?)\n\})/gsm) {
			my ($rv, $rt, $nm, $body) = ($2, $3, $4, $5);
			for my $l (split /\n/, $body) {
				next unless $l =~ /^\t[^\t]/;
				while ($l =~ /http\.Status(\w+)/g)   { print "$rt.$nm\t$1\n" }
				while ($l =~ /\b\Q$rv\E\.(\w+)\(/g)  { print "$rt.$nm\t\@$rt.$1\n" }
			}
		}' $(find internal/app internal/admin -name '*.go' ! -name '*_test.go') |
		sort -u >"$T"/cd_hraw
	# 임베딩 (`type shopDeps struct { publicDeps … }`) — 자식이 정의하지 않은
	# 이름은 부모 것이다. 이것이 없으면 `shopDeps.notFound` 가 안 풀린다.
	perl -0777 -ne 'while (/^type (\w+) struct \{(.*?)\n\}/gsm) { my ($n, $b) = ($1, $2);
			for my $l (split /\n/, $b) { print "$n\t$1\n" if $l =~ /^\t\*?(\w+)\s*$/ } }' \
		$(find internal/app internal/admin -name '*.go' ! -name '*_test.go') |
		sort -u >"$T"/cd_embed
	awk -F'\t' 'FILENAME == ARGV[1] { emb[$1] = $2; next }
		{ e[$1] = e[$1] " " $2; seen[$1] = 1 }
		END {
			for (d = 0; d < 6; d++) for (k in seen) { split(k, p, ".")
				for (t in emb) if (emb[t] == p[1] && !((t "." p[2]) in seen)) {
					e[t "." p[2]] = e[k]; seen[t "." p[2]] = 1 } }
			for (d = 0; d < 8; d++) for (k in e) { n = split(e[k], a, " ")
				for (j = 1; j <= n; j++) if (a[j] ~ /^@/) { t = substr(a[j], 2)
					if (t in e) { m = split(e[t], b, " ")
						for (x = 1; x <= m; x++) if (b[x] !~ /^@/ && index(" " e[k] " ", " " b[x] " ") == 0) e[k] = e[k] " " b[x] } } }
			for (k in e) { n = split(e[k], a, " "); s = ""
				for (j = 1; j <= n; j++) if (a[j] !~ /^@/ && index(s " ", " " a[j] " ") == 0) s = s " " a[j]
				if (s != "") { sub(/^ /, "", s); print k "\t" s } } }' \
		"$T"/cd_embed "$T"/cd_hraw | sort >"$T"/cd_hcodes
	[ -s "$T"/cd_hcodes ] || err "헬퍼에서 상태코드를 하나도 풀지 못했다 (검사가 헛돌았다)"

	# (오류 식별자, 상태코드, 함수) — switch 의 case 와 if 문 양쪽에서 뽑는다.
	# 함수 이름은 그 앞의 `func` 선언에서 온다.
	find internal/app internal/admin -name '*.go' ! -name '*_test.go' 2>/dev/null |
		while read -r f; do
			# **이름 붙은 sub 를 쓰지 않는다.** `-ne` 본문의 `my` 변수는 named sub
			# 와 공유되지 않아("Variable will not stay shared") 함수 귀속이
			# 조용히 어긋난다 — 실제로 P-406 이 다루는 오류를 「안 낸다」고 했다.
			# **블록의 끝은 그 블록의 들여쓰기로 찾는다.** 탭 하나로 못 박아
			# 두었더니 두 가지가 함께 틀렸다 — 2 탭 `case` 의 본문이 1 탭
			# 종료까지 흘러넘쳐 **다음 분기의 코드를 제 것으로 주웠고**
			# (`ErrNoUser` 는 본문에 코드가 없는데 500 을 냈다고 했다), 4 탭
			# `case` 는 통째로 놓쳤다 (`ErrUnknownPreset`). 여는 줄의 탭을
			# 잡아 같은 깊이의 `}`·`case` 에서 끊는다.
			perl -0777 -ne '
			my @fn;
			while (/^func (?:\((\w+) \*?(\w+)\) )?(\w+)\(/gm) { push @fn, [$-[0], $3, $2 // "", $1 // ""] }
			my $at = sub { my $p = shift; my $n = "?"; for (@fn) { last if $_->[0] > $p; $n = $_->[1] } $n };
			# 헬퍼 호출은 **그 함수의 리시버 타입**에 붙는다. 타입을 빼면 두 패키지의
			# 동명 헬퍼가 한 버킷으로 합쳐진다. 리시버 변수 이름도 선언에서 읽는다.
			my $rt = sub { my $p = shift; my $t = ""; for (@fn) { last if $_->[0] > $p; $t = $_->[2] } $t };
			my $rv = sub { my $p = shift; my $v = ""; for (@fn) { last if $_->[0] > $p; $v = $_->[3] } $v };
			while (/^(\t+)case ((?:\s*errors\.Is\(err, [\w.]+\),?)+)\s*:(.*?)(?=\n\1case |\n\1\})/gsm) {
				my ($c, $b, $p) = ($2, $3, $-[0]);
				my ($st) = $b =~ /http\.Status(\w+)/;
				# **코드가 본문에 없으면 부른 헬퍼 이름을 남긴다** — 위에서 푼
				# 헬퍼→코드집합으로 아래에서 잇는다. 조용히 빼면 그 화면이 그
				# 오류를 안 낸다고 잘못 말한다.
				# `http.NotFound(w, r)` 는 stdlib 이 404 를 쓴다 (net/http/server.go:
				# `Error(w, "404 page not found", StatusNotFound)`). 이것을 모르면
				# 관리자 화면 여섯 개의 ErrNotFound 가 영영 「대조할 수 없다」로 남는다.
				$st = "NotFound" if !$st && $b =~ /http\.NotFound\(/;
				unless ($st) {
					my ($v, $t) = ($rv->($p), $rt->($p));
					$st = ($v && $b =~ /\b\Q$v\E\.(\w+)\(/) ? "\@$t.$1" : "?";
				}
				my $n = $at->($p);
				while ($c =~ /errors\.Is\(err, [\w.]*?(\w+)\)/g) { print "$1\t$st\t$n\n" }
			}
			# **if 문도 본다.** case 만 훑던 판은 `if errors.Is(err, ErrEmailTaken)`
			# 형태를 통째로 놓쳤고, 그러면 그 오류를 인용한 행이 「핸들러에서
			# 찾지 못했다」로 오탐한다 — 문서가 맞는데 검사가 틀린 경우다.
			while (/^(\t+)if ((?:errors\.Is\(err, [\w.]+\)\s*\|\|?\s*)*errors\.Is\(err, [\w.]+\))\s*\{(.*?)\n\1\}/gsm) {
				my ($c, $b, $p) = ($2, $3, $-[0]);
				my ($st) = $b =~ /http\.Status(\w+)/;
				$st = "NotFound" if !$st && $b =~ /http\.NotFound\(/;
				unless ($st) {
					my ($v, $t) = ($rv->($p), $rt->($p));
					$st = ($v && $b =~ /\b\Q$v\E\.(\w+)\(/) ? "\@$t.$1" : "?";
				}
				my $n = $at->($p);
				while ($c =~ /errors\.Is\(err, [\w.]*?(\w+)\)/g) { print "$1\t$st\t$n\n" }
			}' "$f"
		done | sort -u >"$T"/cd_e2s_raw
	[ -s "$T"/cd_e2s_raw ] || err "핸들러에서 (오류 → 상태코드 → 함수) 를 하나도 뽑지 못했다 (검사가 헛돌았다)"

	# `@헬퍼` 를 그 헬퍼가 낼 수 있는 코드들로 편다. 못 푸는 헬퍼는 "?" 로
	# 남겨 「대조할 수 없다」로 실패시킨다 — 추정으로 통과시키지 않는다.
	awk -F'\t' 'NR==FNR { h[$1] = $2; next }
		$2 ~ /^@/ { k = substr($2, 2)
			if (k in h) { n = split(h[k], a, " ")
				for (i = 1; i <= n; i++) print $1 "\t" a[i] "\t" $3 }
			else print $1 "\t?\t" $3
			next }
		{ print }' "$T"/cd_hcodes "$T"/cd_e2s_raw | sort -u >"$T"/cd_e2s

	# (함수 → 화면) — 라우트 표가 유일한 출처다. Handler 는 다음 줄에 오므로
	# 파일 전체를 한 덩이로 읽는다.
	perl -0777 -ne 'while (/Screen: "([PA]-\d{3})".*?Handler: \w+\.(\w+)/gs) { print "$2\t$1\n" }' \
		internal/app/tree.go | sort -u >"$T"/cd_fn_scr0

	# **한 단계 위임을 따라간다.** `returnCreate` 는 곧바로 `returnKindCreate`
	# 를 부르고 오류 분기는 그 안에 있다 — 위임을 안 보면 그 화면이 그 오류를
	# 「안 낸다」고 잘못 말한다. 몸통이 한 줄짜리 위임인 함수만 잇는다.
	perl -0777 -ne 'while (/func \([^)]*\) (\w+)\([^)]*\) \{\n\t(?:return )?d\.(\w+)\([^\n]*\)\n\}/gs) { print "$1\t$2\n" }' \
		$(find internal/app internal/admin -name '*.go' ! -name '*_test.go') | sort -u >"$T"/cd_deleg
	awk -F'\t' 'NR==FNR { to[$1] = $2; next }
		{ print; if ($1 in to) print to[$1] "\t" $2 }' \
		"$T"/cd_deleg "$T"/cd_fn_scr0 | sort -u >"$T"/cd_fn_scr
	[ -s "$T"/cd_fn_scr ] || err "$IO 대조: tree.go 에서 (함수 → 화면) 을 하나도 뽑지 못했다"

	# (오류, 코드, 화면) 삼중항.
	awk -F'\t' 'NR==FNR { scr[$1] = scr[$1] " " $2; next }
		($3 in scr) { n = split(scr[$3], a, " "); for (i = 1; i <= n; i++) if (a[i] != "") print $1 "\t" $2 "\t" a[i] }' \
		"$T"/cd_fn_scr "$T"/cd_e2s | sort -u >"$T"/cd_e2ss
	[ -s "$T"/cd_e2ss ] || err "$IO 대조: (오류, 코드, 화면) 을 하나도 만들지 못했다"

	code_of() {
		case $1 in
		OK) echo 200 ;; SeeOther) echo 303 ;; BadRequest) echo 400 ;;
		Forbidden) echo 403 ;; NotFound) echo 404 ;; Conflict) echo 409 ;;
		RequestEntityTooLarge) echo 413 ;; UnprocessableEntity) echo 422 ;;
		TooManyRequests) echo 429 ;; InternalServerError) echo 500 ;;
		BadGateway) echo 502 ;; *) echo "" ;;
		esac
	}

	# 오류 식별자를 인용한 행 — **30-1 과 같은 행 목록에서 뽑는다.** 여기만
	# 따로 정규식을 들고 있었을 때 코드 칸이 `302 → P-402` 인 행(`ErrCartEmpty`)
	# 이 통째로 안 읽혔다. 백틱 식별자가 붙어 대조된 것처럼 보이는데 대조된 적도,
	# 안 이어졌다고 알려진 적도 없었다 — 이 검사가 없애려던 바로 그 모양이다.
	# 코드를 못 읽는 행은 **건너뛰지 않고 실패**시킨다.
	awk -F'\t' '{ if (match($3, /`Err[A-Za-z0-9_]+`/)) {
			id = substr($3, RSTART + 1, RLENGTH - 2)
			print $1 "\t" id "\t" $4 "\t" $2
		} }' "$T"/cd_io_rows >"$T"/cd_io_err
	n_linked=$(wc -l <"$T"/cd_io_err | tr -d ' ')

	while IFS="$(printf '\t')" read -r ln id cell scr; do
		[ -z "$id" ] && continue
		if [ "$scr" = "?" ]; then
			err "$IO:$ln 이 화면 절 밖에서 오류를 인용한다: $id"
			continue
		fi
		want=$(awk -F'\t' -v l="$ln" '$1==l {print $2}' "$T"/cd_io_codes_use | head -1)
		if [ -z "$want" ]; then
			err "$IO:$ln $scr 의 $id 는 코드 칸('$cell')에서 상태코드를 읽을 수 없어 대조되지 않는다"
			continue
		fi
		got=$(awk -F'\t' -v k="$id" -v s="$scr" '$1==k && $3==s {print $2}' "$T"/cd_e2ss)
		if [ -z "$got" ]; then
			any=$(awk -F'\t' -v k="$id" '$1==k {printf "%s ", $3}' "$T"/cd_e2ss)
			err "$IO:$ln $scr 의 핸들러는 $id 를 내지 않는다 (그 오류를 내는 화면: ${any:-없음})"
			continue
		fi
		ok_code=no
		unreadable=no
		for name in $got; do
			[ "$name" = "?" ] && unreadable=yes && continue
			[ "$(code_of "$name")" = "$want" ] && ok_code=yes
		done
		if [ "$ok_code" = no ] && [ "$unreadable" = yes ]; then
			# **코드를 읽을 수 없는 분기다** (헬퍼가 상태코드를 들고 있다).
			# 「맞다」고 통과시키지 않는다 — 이 검사의 요점은 대조이지 추정이
			# 아니다. 그 헬퍼가 상태코드를 직접 쓰게 바꾸면 대조된다.
			err "$IO:$ln $scr 의 $id 는 상태코드가 헬퍼 안에 있어 대조할 수 없다 — 그 분기가 코드를 직접 쓰게 하거나 인용을 지운다"
		elif [ "$ok_code" = no ]; then
			err "$IO:$ln $scr 의 $id 는 표에 $want 인데 구현은 $(for n in $got; do printf '%s ' "$(code_of "$n")"; done)를 낸다"
		fi
	done <"$T"/cd_io_err

	# **얼마나 이어졌는지 말한다.** 남은 행은 여전히 사람이 읽어야 한다.
	n_rows=$(wc -l <"$T"/cd_io_rows | tr -d ' ')
	done_ "$IO 오류표 $n_rows 행 중 $n_linked 행이 오류 식별자로 **그 화면의 핸들러와** 이어짐 (나머지는 사람이 읽는다)"
fi

# --- 31. D80 의 Phase 표시가 D81 의 완료 상태와 일치한다 --------------------
#
# **이 저장소가 네 Phase 동안 「Phase 0 진행 중」이라고 말한 채 초록이었다.**
# D81 의 작업 127 건 중 126 건이 완료였는데 D80 · README · CLAUDE.md 는 전부
# 설치 마법사를 만들고 있다고 적혀 있었다 — 진입점이 세 단계 낡으면 그것을
# 읽고 시작하는 사람은 이미 있는 것을 다시 만든다. 상태는 세는 것이지 적는
# 것이 아니다 (M12 와 같은 부류).
begin
ROADMAP=docs/80-roadmap.md
WBS=docs/81-work-breakdown.md
if [ ! -f "$ROADMAP" ] || [ ! -f "$WBS" ]; then
	err "$ROADMAP 또는 $WBS 가 없다"
else
	n_phase=0
	# **번호를 D80 의 제목에서 읽는다.** 0~4 를 적어 둔 판은 Phase 5·6 이 생긴 뒤 그 둘을 한 번도
	# 대조하지 않았다 — 표시가 틀려도 초록이었다.
	for n in $(grep -oE '^## Phase [0-9]+ —' "$ROADMAP" | grep -oE '[0-9]+'); do
		head_line=$(grep -n "^## Phase $n —" "$ROADMAP" | head -1)
		[ -z "$head_line" ] && continue
		n_phase=$((n_phase + 1))
		phase_mark=$(printf '%s' "$head_line" | sed 's/^[0-9]*://')

		# D81 은 Phase 0 을 표로 두지 않는다 (구현이 먼저였다) — 표가 없으면
		# 셀 것이 없으므로 건너뛴다. 표가 생기면 그때부터 대조된다.
		total=$(grep -cE "^\| W$n-[0-9]+ \|" "$WBS")
		[ "$total" -eq 0 ] && continue
		# **부분 문자열로 세지 않는다.** `완료` 만 찾으면 「미완료」가 완료로
		# 집계된다 — 이 저장소는 같은 부류(BRE 의 `\(`, BSD sort 의 collation)로
		# 이미 두 번 당했다. 표기는 언제나 `**(완료)**` 또는 `**(완료 — …)**` 다.
		done_n=$(grep -E "^\| W$n-[0-9]+ \|" "$WBS" | grep -cE '\*\*\(완료')

		if [ "$done_n" -eq "$total" ]; then
			want='✅ 완료'
		elif [ "$done_n" -eq 0 ]; then
			want='⏳ 대기'
		else
			want='🔄 진행 중'
		fi
		case "$phase_mark" in
		*"$want"*) ;;
		*) err "$ROADMAP 의 Phase $n 표시가 $WBS 와 다르다 (작업 $done_n/$total 완료 → '$want'): $phase_mark" ;;
		esac
	done
	[ "$n_phase" -gt 0 ] || err "$ROADMAP 에서 Phase 제목을 하나도 읽지 못했다 (검사가 헛돌았다)"
	done_ "Phase 표시 $n_phase 개가 $WBS 의 완료 상태와 일치"
fi

# --- 32. 테스트 DB 준비 판정은 TCP 로 묻는다 ---------------------------------
#
# **유닉스 소켓으로 물으면 초기화 중에 이미 준비됐다고 답한다.** 공식 postgres
# 이미지의 entrypoint 는 초기화 스크립트를 돌리려고 임시 서버를
# `-c listen_addresses=''`(소켓 전용)로 띄웠다가 끝나면 세운다
# (`docker-entrypoint.sh` 297·311 행). `pg_isready` 가 그 임시 서버를 보고
# 통과한 뒤, 그 사이 소켓이 사라져 실제 접속이 `No such file or directory` 로
# 깨진다 — 코드 문제처럼 보이는 실패다. CI `ui` 잡이 이것으로 죽었고, 소켓
# 기준으로 기다린 뒤 psql 이 로컬에서 3/3 실패하는 것을 재현했다 (TCP 는 0/3).
# 임시 서버는 TCP 를 열지 않으므로 TCP 는 안 속는다.
begin
TDBS=scripts/testdb.sh
if [ ! -f "$TDBS" ]; then
	err "$TDBS 가 없다"
elif ! grep -q 'pg_isready' "$TDBS"; then
	err "$TDBS 에 준비 판정(pg_isready)이 없다 — 검사가 헛돌았다"
elif grep 'pg_isready' "$TDBS" | grep -qv -- '-h 127\.0\.0\.1'; then
	err "$TDBS 의 준비 판정이 TCP 가 아니다 — 유닉스 소켓은 초기화 중 임시 서버를 보고 ready 라고 답한다"
else
	done_ "$TDBS 의 준비 판정을 TCP 로 한다 (초기화 중 임시 서버에 속지 않는다)"
fi


# --- 33. .ai/ 의 파일이 D90 1절 표와 같다 ------------------------------------
#
# D90 은 「.ai/ 는 네 파일로 고정」이라고 적은 채 파일이 일곱이 됐다 — 문서에만 적은 규칙은 지켜지지
# 않는다 (M3). 표에 없는 파일과, 파일이 없는 표 행을 둘 다 잡는다.
begin
CONV=docs/90-conventions.md
(cd .ai 2>/dev/null && ls -- *.md) | sort >"$T"/cd_ai_have
perl -ne 'if (/^\| `\.ai\/` 파일 \|/) { $in = 1; next }
	if ($in) { last unless /^\|/; print "$1\n" if /^\| `([^`]+\.md)` \|/ }' "$CONV" | sort >"$T"/cd_ai_doc
[ -s "$T"/cd_ai_doc ] || err "$CONV 에서 .ai/ 파일 표를 읽지 못했다 (검사가 헛돌았다)"
comm -23 "$T"/cd_ai_have "$T"/cd_ai_doc | while read -r f; do
	err "$CONV 1절 표에 없는 .ai/ 파일: $f"
done
comm -13 "$T"/cd_ai_have "$T"/cd_ai_doc | while read -r f; do
	err "파일이 없는 $CONV 1절 .ai/ 표 행: $f"
done
# while 이 파이프 안의 하위 셸이라 err 의 fail=1 이 밖으로 나오지 않는다 — 다시 세어 반영한다.
[ -z "$(comm -3 "$T"/cd_ai_have "$T"/cd_ai_doc)" ] || fail=1
[ -z "$(comm -3 "$T"/cd_ai_have "$T"/cd_ai_doc)" ] && done_ ".ai/ 파일 $(wc -l <"$T"/cd_ai_have | tr -d ' ')개가 $CONV 1절 표와 같다"
rm -f "$T"/cd_ai_have "$T"/cd_ai_doc

# --- 34. MISTAKES 의 항목이 전부 맨 위 색인 표에 있다 --------------------------
#
# 색인은 diff 를 보고 다시 볼 항목을 고르는 곳이다 (.ai/ENGINEERING.md 6절). 항목을 더하고 표에
# 안 넣으면 그 실수는 아무도 다시 보지 않는다 — 문서에만 적은 규칙은 지켜지지 않는다 (M3).
# 표가 없는 M 을 가리키는 쪽은 5번 검사가 잡는다.
begin
perl -ne 'if (/^## 이런 변경이면 다시 볼 항목/) { $in = 1; next }
	if ($in) { last if /^## /; print "$_\n" for /\b(M\d+)\b/g }' "$MIS" | sort -u >"$T"/cd_mis_idx
[ -s "$T"/cd_mis_idx ] || err "$MIS 에서 색인 표를 읽지 못했다 (검사가 헛돌았다)"
comm -23 "$T"/cd_def_mis "$T"/cd_mis_idx >"$T"/cd_mis_miss
while read -r id; do
	err "$MIS 맨 위 색인 표에 없는 실수 항목: $id"
done <"$T"/cd_mis_miss
[ -s "$T"/cd_mis_idx ] && [ ! -s "$T"/cd_mis_miss ] &&
	done_ "실수 항목 $(wc -l <"$T"/cd_def_mis | tr -d ' ')개가 전부 $MIS 색인 표에 있다"
rm -f "$T"/cd_mis_idx "$T"/cd_mis_miss

rm -f "$T"/cd_rm_want "$T"/cd_rm_have "$T"/cd_def_req "$T"/cd_def_req_u "$T"/cd_use_req "$T"/cd_def_dec \
	"$T"/cd_use_dec "$T"/cd_def_mis "$T"/cd_use_mis "$T"/cd_stale \
	"$T"/cd_def_scr "$T"/cd_def_scr_u "$T"/cd_use_scr "$T"/cd_scr_issues \
	"$T"/cd_scr_bad "$T"/cd_scr_stateful "$T"/cd_perm_map "$T"/cd_perm_def \
	"$T"/cd_perm_used "$T"/cd_scr_perm "$T"/cd_perm_seed "$T"/cd_fr_cited \
	"$T"/cd_io_spec "$T"/cd_io_want "$T"/cd_io_have \
	"$T"/cd_open_inline "$T"/cd_open_cited "$T"/cd_open_def \
	"$T"/cd_wbs_cov "$T"/cd_wbs_done "$T"/cd_wbs_gap \
	"$T"/cd_sch_doc "$T"/cd_sch_sql "$T"/cd_sch_mig "$T"/cd_sch_dump \
	"$T"/cd_bs_list "$T"/cd_bs_used "$T"/cd_scr_want "$T"/cd_scr_want2 "$T"/cd_scr_have \
	"$T"/cd_io_want_s "$T"/cd_io_have_s \
	"$T"/cd_fr_exempt "$T"/cd_fr_ok "$T"/cd_fr_must "$T"/cd_req_nocrit "$T"/cd_req_vague \
	"$T"/cd_tbl_d30 "$T"/cd_tbl_cov "$T"/cd_cov_blank \
	"$T"/cd_mod_all "$T"/cd_mod_shop "$T"/cd_mod_core \
	"$T"/cd_tpl_get "$T"/cd_tpl_named "$T"/cd_dep_mod "$T"/cd_dep_doc

if [ "$fail" -ne 0 ]; then
	printf '\ncheckdocs 실패 — 규칙은 docs/90-conventions.md\n'
	exit 1
fi
echo "checkdocs ok"
