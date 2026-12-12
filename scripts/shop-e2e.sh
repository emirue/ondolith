#!/bin/sh
# 신규 쇼핑몰 주인과 고객의 하루 (D83 T1~T8 과 겹치지 않는 시나리오).
#
# make e2e 의 본 시나리오는 「관리자가 설치하고 쇼핑몰로 바꾸고 자기가 주문하는」 길이다. 여기서는 **쇼핑몰로 설치한
# 사이트**를 처음 여는 주인과, 그 가게에 오는 서로 다른 고객 셋(회원 · 다른 회원 · 비회원)을 밟는다:
#
#   A 쇼핑몰로 설치 — 마법사가 사이트 유형을 받는다(재시작·전환 없이 /shop 이 열린다), 관리자 메뉴는 「쇼핑몰」과
#     「쇼핑몰 설정」으로 갈린다. PG 가 없으면 주문서는 거절된다
#   B 준비 — 약관 · 정책 · 카테고리 · 옵션 둘인 상품 · 재고 · PG. 조합 표는 정의한 옵션 순서다
#   C 회원 고객 — 메일(SMTP)이 없는 사이트에서도 가입하자마자 로그인된다. 약관 없이는 주문되지 않고, 배송비는
#     무료배송 기준(5만 원)을 따르며, 재고는 주문이 잡고, 남는 재고보다 많이는 담기지 않는다. 남의 주문은 열리지 않는다
#   D 비회원 고객 — 로그인 없이 주문하고 주문번호·연락처로만 조회된다(틀리면 같은 거절)
#   E 결제 없이 떠난 주문 — 10분이 지나면 결제실패가 되고 잡았던 재고가 돌아온다
#   F 주인의 확인 — 상태 필터는 주문이 흐르는 순서고, 만료된 주문이 목록에 있다
#
# 결제 승인(토스 인증)은 사람의 카드 인증이 있어야 해서 여기에 없다 (D73). 그 이후는 `make e2e` T7 과 통합 시험이 본다.
#
# 실행: make e2e (scripts/e2e.sh · site-e2e.sh 뒤에 이어 돈다)
set -u

cd "$(dirname "$0")/.." || exit 1

PORT=${SHOP_E2E_PORT:-18105}
BASE="http://127.0.0.1:$PORT"
DB=ondolith_shop_e2e
WORK=$(mktemp -d)
BIN=$WORK/ondolith
ADMIN_PW='shop-e2e-admin-passphrase'
BUYER_PW='shop-e2e-buyer-passphrase'
JAR_ADMIN=$WORK/jar-admin
JAR_BUYER=$WORK/jar-buyer
JAR_OTHER=$WORK/jar-other
JAR_GUEST=$WORK/jar-guest
JAR=$JAR_ADMIN

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '  ✓ %s\n' "$*"; }
bad() { fail=$((fail + 1)); printf '  ✗ %s\n' "$*"; }
want() { [ "$2" = "$3" ] && ok "$1" || bad "$1 — want $2, got $3"; }
code() { m=$1; p=$2; shift 2; curl -s -o /dev/null -w '%{http_code}' -b "$JAR" -c "$JAR" -X "$m" "$BASE$p" "$@"; }
body() { m=$1; p=$2; shift 2; curl -s -b "$JAR" -c "$JAR" -X "$m" "$BASE$p" "$@"; }
sql() { docker exec "$CID" psql -U ondolith -d "$DB" -tAc "$1" 2>/dev/null | tr -d '\r'; }
# pos <문구> — 직전에 받아 둔 $PAGE 안의 바이트 위치. 없으면 빈 값. 「A 가 B 보다 앞」을 위치로 잰다.
pos() { printf '%s' "$PAGE" | grep -bo -F "$1" | head -1 | cut -d: -f1; }
# before <case> <앞> <뒤> — $PAGE 에서 앞 문구가 뒤 문구보다 먼저 나온다.
before() {
	a=$(pos "$2")
	b=$(pos "$3")
	if [ -z "$a" ] || [ -z "$b" ]; then
		bad "$1 — 화면에 없다 (「$2」=${a:-없음}, 「$3」=${b:-없음})"
	elif [ "$a" -lt "$b" ]; then
		ok "$1"
	else
		bad "$1 — 순서가 반대다 (「$2」$a, 「$3」$b)"
	fi
}

cleanup() {
	[ -n "${SRV:-}" ] && kill "$SRV" 2>/dev/null
	[ -n "${CID:-}" ] && docker exec "$CID" psql -U ondolith -d postgres -q -c "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1
	rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

DSN=$(sh scripts/testdb.sh dsn) || exit 1
PGPORT=$(echo "$DSN" | sed 's|.*:\([0-9]*\)/.*|\1|')
CID=$(docker ps --filter "publish=$PGPORT" -q)
[ -n "$CID" ] || { echo "테스트 DB 컨테이너가 없다 — sh scripts/testdb.sh up" >&2; exit 1; }
docker exec "$CID" psql -U ondolith -d postgres -q -c \
	"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$DB'" >/dev/null 2>&1
docker exec "$CID" psql -U ondolith -d postgres -q -c "DROP DATABASE IF EXISTS $DB" -c "CREATE DATABASE $DB OWNER ondolith" || exit 1

go build -o "$BIN" ./cmd/ondolith || exit 1
if lsof -ti ":$PORT" >/dev/null 2>&1; then
	lsof -ti ":$PORT" | xargs kill -9 2>/dev/null
	sleep 1
fi

start() {
	(cd "$WORK" && exec "$BIN" -addr "127.0.0.1:$PORT" -config ./ondolith.json >>"$WORK/log" 2>&1) &
	SRV=$!
	i=0
	while [ "$i" -lt 100 ]; do
		if curl -s -o /dev/null "$BASE/"; then
			kill -0 "$SRV" 2>/dev/null && return 0
			bad "프로세스가 죽었다 — 옛 서버가 응답하고 있다"
			return 1
		fi
		i=$((i + 1))
		sleep 0.1
	done
	bad "서버가 뜨지 않았다"
	return 1
}
restart() {
	kill "$SRV" 2>/dev/null
	wait "$SRV" 2>/dev/null
	i=0
	while [ "$i" -lt 100 ] && lsof -ti ":$PORT" >/dev/null 2>&1; do
		i=$((i + 1))
		sleep 0.1
	done
	start
}
start || { cat "$WORK/log"; exit 1; }

# **JAR 는 부르는 쪽이 문장으로 정한다.** `$(...)` 안에서 JAR= 를 바꾸면 서브셸이 끝날 때 사라져, 시나리오 전체가
# 엉뚱한 사람(관리자)의 쿠키로 돌고도 초록이 된다 — 이 스크립트의 첫 판이 그랬다.
login() { # login <email> <password>  (현재 JAR 로)
	code POST /login --data-urlencode "email=$1" --data-urlencode "password=$2"
}
signup() { # signup <email> <name>  (현재 JAR 로)
	code POST /signup --data-urlencode "email=$1" --data-urlencode "display_name=$2" \
		--data-urlencode "password=$BUYER_PW" --data-urlencode "password_confirm=$BUYER_PW"
}

echo "신규 쇼핑몰 주인과 고객의 하루"

# ---- A · 쇼핑몰로 설치 --------------------------------------------------------
echo "A — 쇼핑몰로 설치"

want "A1 설치 마법사에 사이트 유형 칸이 있다" 1 \
	"$(body GET /install | grep -c 'name="site_type"')"
want "A1 쇼핑몰로 설치" 303 "$(code POST /install \
	--data-urlencode "db_host=127.0.0.1" --data-urlencode "db_port=$PGPORT" \
	--data-urlencode "db_name=$DB" --data-urlencode "db_user=ondolith" \
	--data-urlencode "db_password=ondolith" --data-urlencode "db_sslmode=disable" \
	--data-urlencode "site_name=하루 상점" --data-urlencode "site_type=shop" \
	--data-urlencode "admin_email=owner@example.com" --data-urlencode "admin_name=주인" \
	--data-urlencode "admin_password=$ADMIN_PW" --data-urlencode "admin_password_confirm=$ADMIN_PW")"
want "A1 설정에 shop 이 들어갔다" shop "$(sql "select value from settings where key='site.type'")"
want "A1 전환 없이 /shop 이 바로 열린다" 200 "$(code GET /shop)"
JAR=$JAR_ADMIN
want "A1 관리자 로그인" 303 "$(login owner@example.com "$ADMIN_PW")"

PAGE=$(body GET /admin/)
printf '%s' "$PAGE" | grep -q '>커머스<' && bad "A2 옛 「커머스」 그룹이 남아 있다" || ok "A2 옛 「커머스」 그룹이 없다"
before "A2 「쇼핑몰」 그룹이 「쇼핑몰 설정」보다 먼저다" '>쇼핑몰<' '>쇼핑몰 설정<'
before "A2 주문이 상품보다 위에 있다 (매일 쓰는 것이 먼저)" '>주문<' '>상품<'
before "A2 쇼핑몰 설정 안에 결제 설정이 있다" '>쇼핑몰 설정<' '>결제 설정<'

# 장바구니에 담을 것이 있어야 주문서가 PG 검사까지 간다 — 그 전에 PG 가 없는 상태를 본다.
want "A3 PG 가 없으면 주문서를 거절한다" 503 "$(code GET /checkout)"

# ---- B · 가게 준비 ------------------------------------------------------------
echo "B — 가게 준비"
JAR=$JAR_ADMIN

want "B1 필수 약관" 303 "$(code POST /admin/terms \
	--data-urlencode "kind=이용약관" --data-urlencode "version=1.0" \
	--data-urlencode "effective_at=$(date +%Y-%m-%d)" \
	--data-urlencode "body=시험 약관" --data-urlencode "is_required=on")"
want "B2 배송비·무료배송 기준" 303 "$(code POST /admin/commerce/policy \
	--data-urlencode "order.return_days=7" --data-urlencode "order.confirm_days=8" \
	--data-urlencode "order.return_fee_policy=차감" --data-urlencode "order.return_fee_amount=3000" \
	--data-urlencode "shipping.flat_fee=3000" --data-urlencode "shipping.free_threshold=50000")"
want "B3 카테고리" 303 "$(code POST /admin/categories/new \
	--data-urlencode "name=의류" --data-urlencode "slug=apparel" --data-urlencode "sort_order=0")"
CAT=$(sql "select id from categories where slug='apparel'")
want "B4 옵션이 둘인 상품" 303 "$(code POST /admin/products/new \
	--data-urlencode "name=기본 티셔츠" --data-urlencode "slug=tee" \
	--data-urlencode "base_price=19000" --data-urlencode "description=면 100%" \
	--data-urlencode "is_visible=on" --data-urlencode "category_id=$CAT")"
PROD=$(sql "select id from products where slug='tee'")
want "B4 옵션 저장 — 색상 → 사이즈" 303 "$(code POST "/admin/products/$PROD/options" \
	--data-urlencode "option_name=색상" --data-urlencode "option_values=검정, 흰색" \
	--data-urlencode "option_name=사이즈" --data-urlencode "option_values=S, M, L")"
want "B4 조합이 2×3 = 6개 생긴다" 6 "$(sql "select count(*) from product_variants where product_id='$PROD'")"

# 조합 표는 운영자가 정의한 순서다 — 검정 S·M·L 다음 흰색 S·M·L (가나다·무작위가 아니라).
PAGE=$(body GET "/admin/products/$PROD/variants")
before "B5 조합 표: 검정 S → 검정 M" '색상: 검정 / 사이즈: S' '색상: 검정 / 사이즈: M'
before "B5 조합 표: 검정 M → 검정 L" '색상: 검정 / 사이즈: M' '색상: 검정 / 사이즈: L'
before "B5 조합 표: 검정 L → 흰색 S" '색상: 검정 / 사이즈: L' '색상: 흰색 / 사이즈: S'

vid() { sql "select id from product_variants where product_id='$PROD' and option_values->>'색상'='$1' and option_values->>'사이즈'='$2'"; }
V_BM=$(vid 검정 M)
V_WS=$(vid 흰색 S)
for v in $(sql "select id from product_variants where product_id='$PROD'"); do
	code POST "/admin/products/$PROD/variants" --data-urlencode "variant_id=$v" \
		--data-urlencode "sku_$v=" --data-urlencode "price_delta_$v=0" \
		--data-urlencode "delta_$v=5" --data-urlencode "version_$v=0" >/dev/null
done
want "B6 조합마다 재고 5" 6 "$(sql "select count(*) from product_variants where product_id='$PROD' and stock=5")"
want "B7 PG 설정" 303 "$(code POST /admin/settings/payment \
	--data-urlencode "pg.provider=toss" --data-urlencode "pg.client_key=test_ck" \
	--data-urlencode "pg.secret_key=test_sk")"

# ---- C · 회원 고객 ------------------------------------------------------------
echo "C — 회원 고객"

JAR=$JAR_BUYER
want "C1 가입" 200 "$(signup buyer@example.com 구매자)"
# 이 사이트에는 메일(SMTP)이 없다. 인증을 요구하면 고객이 영영 로그인하지 못한다 (FR-214).
want "C1 메일이 없는 사이트에서도 가입 직후 로그인된다" 303 "$(login buyer@example.com "$BUYER_PW")"
want "C1 로그인 상태다" 200 "$(code GET /me)"
body GET /me | grep -q "buyer@example.com" && ok "C1 이 세션은 구매자다" || bad "C1 이 세션이 구매자가 아니다"

want "C2 장바구니 담기 (검정 M × 2)" 303 "$(code POST /cart/items \
	--data-urlencode "variant_id=$V_BM" --data-urlencode "quantity=2")"
PAGE=$(body GET /cart)
printf '%s' "$PAGE" | grep -q "41,000원" && ok "C2 합계 = 38,000 + 배송비 3,000" || bad "C2 합계가 41,000원이 아니다"

checkout() { # checkout <email> <phone> [agree: terms id]
	if [ -n "${3:-}" ]; then
		code POST /checkout --data-urlencode "receiver_name=받는이" --data-urlencode "receiver_phone=$2" \
			--data-urlencode "postcode=06236" --data-urlencode "address1=서울 강남구" \
			--data-urlencode "orderer_email=$1" --data-urlencode "orderer_phone=$2" \
			--data-urlencode "agreed_terms=$3"
	else
		code POST /checkout --data-urlencode "receiver_name=받는이" --data-urlencode "receiver_phone=$2" \
			--data-urlencode "postcode=06236" --data-urlencode "address1=서울 강남구" \
			--data-urlencode "orderer_email=$1" --data-urlencode "orderer_phone=$2"
	fi
}
TERM=$(sql "select id from terms where kind='이용약관' limit 1")
c=$(checkout buyer@example.com 01011112222)
case "$c" in 4??) ok "C3 필수 약관 없이는 주문되지 않는다 ($c)" ;; *) bad "C3 필수 약관 없이 주문이 통과했다 (HTTP $c)" ;; esac
want "C3 거절된 주문은 만들어지지 않는다" 0 "$(sql "select count(*) from orders")"
want "C4 약관에 동의하면 주문이 만들어지고 결제 화면으로 간다" 303 "$(checkout buyer@example.com 01011112222 "$TERM")"
NO1=$(sql "select order_no from orders order by created_at desc limit 1")
# 시나리오가 정말 이 고객의 세션으로 돌았는지 — 관리자 쿠키로 돌고도 초록이 되던 첫 판의 결함을 막는다.
want "C4 주문의 주인은 이 구매자다" buyer@example.com \
	"$(sql "select u.email from orders o join users u on u.id=o.user_id where o.order_no='$NO1'")"
want "C4 상태는 결제대기" 결제대기 "$(sql "select status from orders where order_no='$NO1'")"
want "C4 금액은 서버가 계산한다 (41,000)" 41000 "$(sql "select total_amount from orders where order_no='$NO1'")"
want "C5 주문이 재고를 잡는다 (5 → 3)" 3 "$(sql "select stock from product_variants where id='$V_BM'")"

want "C6 무료배송: 57,000원어치 담기 (검정 M × 3)" 303 "$(code POST /cart/items \
	--data-urlencode "variant_id=$V_BM" --data-urlencode "quantity=3")"
want "C6 무료배송 기준 이상이면 주문 57,000원" 303 "$(checkout buyer@example.com 01011112222 "$TERM")"
NO2=$(sql "select order_no from orders order by created_at desc limit 1")
want "C6 배송비 0원 → 합계 57,000" 57000 "$(sql "select total_amount from orders where order_no='$NO2'")"
want "C6 재고가 바닥났다 (3 → 0)" 0 "$(sql "select stock from product_variants where id='$V_BM'")"
c=$(code POST /cart/items --data-urlencode "variant_id=$V_BM" --data-urlencode "quantity=1")
want "C7 품절 조합은 담기지 않는다" 422 "$c"

# 남의 주문은 열리지 않는다 (SC-3). 로그인했어도 마찬가지다.
JAR=$JAR_OTHER
want "C8 다른 회원 가입" 200 "$(signup other@example.com 다른이)"
want "C8 다른 회원 로그인" 303 "$(login other@example.com "$BUYER_PW")"
want "C8 남의 주문은 열리지 않는다" 404 "$(code GET "/orders/$NO1")"
JAR=$JAR_BUYER
want "C8 내 주문은 열린다" 200 "$(code GET "/orders/$NO1")"

# ---- D · 비회원 고객 ----------------------------------------------------------
echo "D — 비회원 고객"
JAR=$JAR_GUEST
want "D1 비회원도 장바구니에 담는다 (흰색 S × 1)" 303 "$(code POST /cart/items \
	--data-urlencode "variant_id=$V_WS" --data-urlencode "quantity=1")"
want "D1 비회원 주문" 303 "$(checkout guest@example.com 01033334444 "$TERM")"
NO3=$(sql "select order_no from orders where orderer_email='guest@example.com' limit 1")
[ -n "$NO3" ] && ok "D1 비회원 주문번호가 발급됐다" || bad "D1 비회원 주문이 만들어지지 않았다"
want "D1 합계 = 19,000 + 배송비 3,000" 22000 "$(sql "select total_amount from orders where order_no='$NO3'")"

JAR=$WORK/jar-lookup
want "D2 번호와 연락처가 맞으면 조회된다" 303 "$(code POST /orders/guest \
	--data-urlencode "order_no=$NO3" --data-urlencode "phone=01033334444")"
want "D2 조회한 주문이 열린다" 200 "$(code GET "/orders/$NO3")"
JAR=$WORK/jar-lookup2
want "D3 연락처가 틀리면 거절한다" 400 "$(code POST /orders/guest \
	--data-urlencode "order_no=$NO3" --data-urlencode "phone=01099999999")"
want "D3 없는 주문번호도 같은 거절이다" 400 "$(code POST /orders/guest \
	--data-urlencode "order_no=20000101-NOSUCHORDER" --data-urlencode "phone=01033334444")"
want "D3 조회에 실패한 쪽은 주문을 열 수 없다" 404 "$(code GET "/orders/$NO3")"

# ---- E · 결제 없이 떠난 주문 --------------------------------------------------
echo "E — 결제 없이 떠난 주문"
# 10분이 지난 것으로 만든다. 만료는 서버가 뜰 때와 1분마다 돈다 — 재시작이 그 첫 번을 부른다.
sql "update orders set created_at = now() - interval '20 minutes' where status='결제대기'" >/dev/null
restart || exit 1
i=0
while [ "$i" -lt 50 ] && [ "$(sql "select count(*) from orders where status='결제대기'")" != "0" ]; do
	i=$((i + 1))
	sleep 0.2
done
want "E1 결제대기였던 주문이 모두 결제실패가 됐다" 3 "$(sql "select count(*) from orders where status='결제실패'")"
want "E2 잡았던 재고가 돌아왔다 (검정 M 0 → 5)" 5 "$(sql "select stock from product_variants where id='$V_BM'")"
want "E2 비회원 주문의 재고도 돌아왔다 (흰색 S → 5)" 5 "$(sql "select stock from product_variants where id='$V_WS'")"
JAR=$JAR_BUYER
want "E3 돌아온 재고로 다시 담을 수 있다" 303 "$(code POST /cart/items \
	--data-urlencode "variant_id=$V_BM" --data-urlencode "quantity=1")"

# ---- F · 주인의 확인 ----------------------------------------------------------
echo "F — 주인의 확인"
JAR=$JAR_ADMIN
login owner@example.com "$ADMIN_PW" >/dev/null
PAGE=$(body GET /admin/orders)
before "F1 상태 필터: 결제대기 → 결제완료" '>결제대기<' '>결제완료<'
before "F1 상태 필터: 결제완료 → 배송준비" '>결제완료<' '>배송준비<'
before "F1 상태 필터: 배송완료 → 구매확정" '>배송완료<' '>구매확정<'
before "F1 상태 필터: 구매확정 → 반품접수" '>구매확정<' '>반품접수<'
PAGE=$(body GET "/admin/orders?status=결제실패")
for n in "$NO1" "$NO2" "$NO3"; do
	printf '%s' "$PAGE" | grep -q "$n" && ok "F2 결제실패 목록에 $n" || bad "F2 결제실패 목록에 $n 이 없다"
done
want "F3 주문 상세가 열린다" 200 "$(code GET "/admin/orders/$NO1")"

echo
echo "shop-e2e: $pass 통과 · $fail 실패"
[ "$fail" -eq 0 ]
