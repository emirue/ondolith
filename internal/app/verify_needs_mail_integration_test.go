package app

import (
	"context"
	"net/http"
	"net/url"
	"strings"
	"testing"

	"github.com/emirue/ondolith/internal/auth"
)

// FR-214: 인증은 메일을 보낼 수 있는 사이트에서만 강제한다.
//
// 설치 직후는 인증이 「켬」이고 SMTP 는 비어 있다. 그대로 두면 가입한 고객이 인증 메일을
// 받을 수 없어 영영 로그인하지 못하는데, 화면은 「메일을 보냈습니다」라고 말했다 — 새로
// 연 쇼핑몰에서 아무도 주문할 수 없었다. 메일이 나갈 수 없다면 강제하지 않는다(비밀번호
// 재설정이 mailReady 로 하는 것과 같다). SMTP 를 설정하는 순간 강제가 시작된다.
func TestVerificationIsEnforcedOnlyWhereMailCanGoOut(t *testing.T) {
	srv, pool := liveSite(t)
	ctx := context.Background()
	if _, err := pool.Exec(ctx, `INSERT INTO settings (key, value) VALUES ('auth.email_verification_required', '1')
		 ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value`); err != nil {
		t.Fatal(err)
	}
	hash, err := auth.HashPassword("correct horse battery")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := auth.NewStore(pool).CreateUser(ctx, "buyer@example.com", hash, "구매자"); err != nil {
		t.Fatal(err)
	}

	login := func() *http.Response {
		t.Helper()
		form := url.Values{"email": {"buyer@example.com"}, "password": {"correct horse battery"}}
		req, err := http.NewRequest(http.MethodPost, srv.URL+"/login", strings.NewReader(form.Encode()))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		req.Header.Set("Origin", srv.URL)
		resp, err := client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		return resp
	}

	if resp := login(); resp.StatusCode != http.StatusSeeOther {
		t.Fatalf("SMTP 가 없는 사이트의 미인증 계정 로그인 → HTTP %d, want 303 (인증 메일이 나갈 수 없는데 막으면 영영 못 들어온다)", resp.StatusCode)
	}

	if _, err := pool.Exec(ctx, `INSERT INTO settings (key, value) VALUES ('mail.smtp_host', 'smtp.example.test')
		 ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value`); err != nil {
		t.Fatal(err)
	}
	if resp := login(); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("SMTP 를 설정한 사이트의 미인증 계정 로그인 → HTTP %d, want 403 — 위 통과가 「인증을 아예 안 본다」였다", resp.StatusCode)
	}
}
