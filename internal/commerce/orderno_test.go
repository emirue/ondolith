package commerce

import (
	"strings"
	"testing"
	"time"
)

var orderNoAt = time.Date(2026, 8, 5, 12, 0, 0, 0, time.UTC)

// SC-3 3항: 주문번호는 순번이 아니다. 순번이면 번호 하나로 이웃 주문을 훑을 수
// 있고, P-504 비회원 조회가 정확히 그 번호를 입력으로 받는다.
func TestOrderNoIsNotSequential(t *testing.T) {
	const n = 500
	seen := map[string]bool{}
	var prev string
	for i := range n {
		got := NewOrderNo(orderNoAt)
		if seen[got] {
			t.Fatalf("주문번호가 겹쳤다: %s", got)
		}
		seen[got] = true

		// 연속 두 개가 인접하면 순번이다. 같은 날짜 접두사를 뺀 나머지를 비교한다.
		if i > 0 {
			a := strings.SplitN(prev, "-", 2)[1]
			b := strings.SplitN(got, "-", 2)[1]
			if adjacent(a, b) {
				t.Errorf("연속한 두 주문번호가 인접하다: %s → %s", prev, got)
			}
			// 앞자리가 계속 같으면 뒷자리만 도는 순번이다.
			if a[:4] == b[:4] {
				t.Logf("주의: 앞 4자리가 같다 (%s, %s) — 우연이면 무시", a, b)
			}
		}
		prev = got
	}
	if len(seen) != n {
		t.Errorf("%d개 생성에 고유 %d개", n, len(seen))
	}
}

// adjacent reports whether b is a's immediate successor in the alphabet — the
// shape a sequence has.
func adjacent(a, b string) bool {
	if len(a) != len(b) {
		return false
	}
	// 마지막 글자만 한 칸 다르고 나머지가 같으면 순번이다.
	if a[:len(a)-1] != b[:len(b)-1] {
		return false
	}
	ia := strings.IndexByte(orderNoAlphabet, a[len(a)-1])
	ib := strings.IndexByte(orderNoAlphabet, b[len(b)-1])
	return ia >= 0 && ib == ia+1
}

// 읽어서 옮겨 적는 번호다 (P-504). 헷갈리는 글자를 넣지 않는다.
func TestOrderNoAvoidsConfusableCharacters(t *testing.T) {
	for range 200 {
		got := NewOrderNo(orderNoAt)
		tail := strings.SplitN(got, "-", 2)[1]
		for _, bad := range "01258BILOSZ" {
			if strings.ContainsRune(tail, bad) {
				t.Fatalf("헷갈리는 글자 %q 가 들어갔다: %s", bad, got)
			}
		}
	}
}

// D30: 32자 상한. 사람이 입력하는 값이라 길이도 제약이다.
func TestOrderNoFitsTheColumn(t *testing.T) {
	got := NewOrderNo(orderNoAt)
	if len(got) < 6 || len(got) > 32 {
		t.Errorf("길이 %d — 6~32 범위여야 한다: %s", len(got), got)
	}
	if !strings.HasPrefix(got, "20260805-") {
		t.Errorf("날짜 접두사가 없다: %s", got)
	}
}

// 접두사는 사람이 목록을 읽으라고 있는 것이고, 엔트로피는 뒤에 있다. 날짜가
// 같아도 번호는 겹치지 않는다.
func TestSameDayNumbersStillDiffer(t *testing.T) {
	a := NewOrderNo(orderNoAt)
	b := NewOrderNo(orderNoAt)
	if a == b {
		t.Errorf("같은 날짜에 같은 번호가 나왔다: %s", a)
	}
	if a[:8] != b[:8] {
		t.Errorf("같은 날짜인데 접두사가 다르다: %s, %s", a, b)
	}
}

// 바이트를 알파벳 길이로 나눈 나머지로 옮기면 256 % 25 = 6 이라 앞 여섯 글자가
// 더 자주 나온다. 250 이상은 버려야 25글자가 같은 확률이다.
func TestOrderNoTailSkipsBytesThatWouldBiasTheAlphabet(t *testing.T) {
	in := []byte{250, 251, 252, 253, 254, 255, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9}
	got := string(orderNoTail(feed(in)))
	if want := orderNoAlphabet[:orderNoRandomLen]; got != want {
		t.Errorf("250 이상은 건너뛰어야 한다: got %q, want %q", got, want)
	}
}

// 경계: 249 는 마지막 글자가 되고 250 은 버려진다. 한 칸 어긋나면(249 를 버리거나
// 250 을 받으면) 이 시험이 그 자리에서 값으로 실패한다.
func TestOrderNoTailKeepsTheLastByteBelowTheLimit(t *testing.T) {
	// 끝의 9 는 쓰이지 않는 여분이다 — 경계가 어긋나 한 글자가 더 필요해도 읽을 바이트가
	// 남아 있어 panic 이 아니라 값 불일치로 실패한다.
	in := []byte{249, 250, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9}
	got := string(orderNoTail(feed(in)))
	want := orderNoAlphabet[len(orderNoAlphabet)-1:] + orderNoAlphabet[:9]
	if got != want {
		t.Errorf("got %q, want %q", got, want)
	}
}

// 0~249 는 알파벳 25글자에 정확히 열 번씩 닿는다. 앞에 250~255 를 붙여도 개수가
// 같아야 한다 — 그 여섯 바이트가 글자로 바뀌면 앞 여섯 글자가 열한 번이 된다.
func TestOrderNoTailGivesEveryLetterTheSameCount(t *testing.T) {
	in := []byte{250, 251, 252, 253, 254, 255}
	for i := range 250 {
		in = append(in, byte(i))
	}
	r := feed(in)
	count := map[byte]int{}
	for range 250 / orderNoRandomLen {
		for _, c := range orderNoTail(r) {
			count[c]++
		}
	}
	for i := range len(orderNoAlphabet) {
		if c := count[orderNoAlphabet[i]]; c != 10 {
			t.Errorf("%c: %d번 나왔다, 10번이어야 한다", orderNoAlphabet[i], c)
		}
	}
}

// feed hands out in one byte at a time. Running dry is a bug in the test, and the
// index panic says so.
func feed(in []byte) func() byte {
	return func() byte {
		v := in[0]
		in = in[1:]
		return v
	}
}
