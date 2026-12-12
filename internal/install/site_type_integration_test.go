package install

import (
	"context"
	"net/http"
	"testing"
)

// FR-710: 설치 마법사가 사이트 유형를 묻는다. 예전에는 묻지 않아 쇼핑몰을 열려는 사람이 설치 뒤
// 「사이트 설정」 맨 아래에서 cms → shop 전환 폼을 찾아야 했다.
func TestInstallRecordsTheChosenSiteType(t *testing.T) {
	dsn := testDSN(t)
	ctx := context.Background()

	siteType := func(t *testing.T, form map[string]string) (int, string) {
		t.Helper()
		pool := freshSchema(t, dsn)
		f := installForm(dsn)
		for k, v := range form {
			f.Set(k, v)
		}
		rec := newWizard(t).post(f)
		var got string
		if rec.Code == http.StatusSeeOther {
			if err := pool.QueryRow(ctx,
				`SELECT COALESCE((SELECT value FROM settings WHERE key = 'site.type'), '')`).Scan(&got); err != nil {
				t.Fatal(err)
			}
		}
		return rec.Code, got
	}

	if code, got := siteType(t, map[string]string{"site_type": "shop"}); code != http.StatusSeeOther || got != "shop" {
		t.Errorf("쇼핑몰로 설치 → HTTP %d·site.type %q, want 303·shop", code, got)
	}
	if code, got := siteType(t, map[string]string{"site_type": "cms"}); code != http.StatusSeeOther || got != "cms" {
		t.Errorf("홈페이지로 설치 → HTTP %d·site.type %q, want 303·cms", code, got)
	}
	// 칸이 없는 요청(옛 스크립트·자동화)은 예전처럼 cms 로 설치된다.
	if code, got := siteType(t, nil); code != http.StatusSeeOther || got != "cms" {
		t.Errorf("칸 없이 설치 → HTTP %d·site.type %q, want 303·cms", code, got)
	}
	if code, _ := siteType(t, map[string]string{"site_type": "blog"}); code != http.StatusBadRequest {
		t.Errorf("모르는 종류 → HTTP %d, want 400", code)
	}
}
