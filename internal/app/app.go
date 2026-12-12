// Package app builds the operating-mode route tree — everything the site
// serves once it is installed.
package app

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/alexedwards/scs/pgxstore"
	"github.com/alexedwards/scs/v2"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/jackc/pgx/v5/stdlib"

	"github.com/markbates/goth"

	"github.com/emirue/ondolith/internal/admin"
	"github.com/emirue/ondolith/internal/apikeys"
	"github.com/emirue/ondolith/internal/applogin"
	"github.com/emirue/ondolith/internal/auth"
	"github.com/emirue/ondolith/internal/backup"
	"github.com/emirue/ondolith/internal/commerce"
	"github.com/emirue/ondolith/internal/config"
	"github.com/emirue/ondolith/internal/content"
	"github.com/emirue/ondolith/internal/httpsec"
	"github.com/emirue/ondolith/internal/migrations"
	"github.com/emirue/ondolith/internal/secretbox"
	"github.com/emirue/ondolith/internal/siteext"
	"github.com/emirue/ondolith/internal/sms"
	"github.com/emirue/ondolith/internal/theme"
)

// sessionLifetime is how long a session survives without activity.
const sessionLifetime = 12 * time.Hour

// newSessionManager applies the session cookie hardening NFR-204 requires.
//
// Split out of New() because New() needs a live database: leaving these three
// flags inline would put a security requirement behind an integration test,
// and it would pass silently on any machine without PostgreSQL
// (.ai/MISTAKES.md M4).
func newSessionManager(store scs.Store, secureCookies bool) *scs.SessionManager {
	s := scs.New()
	s.Store = store
	s.Lifetime = sessionLifetime
	s.Cookie.HttpOnly = true
	s.Cookie.SameSite = http.SameSiteLaxMode
	s.Cookie.Secure = secureCookies
	return s
}

// withMiddleware wraps the route tree in the layers the architecture allows,
// outermost first: security headers, CSRF, session load/save, then the routes
// (docs/20-architecture.md). Split out for the same reason as above — the CSRF
// layer is NFR-205 and must be testable without a database.
// methodOverride lets an HTML form reach the cart's PATCH/DELETE routes
// (P-403·P-404). 폼은 POST 밖에 못 보내서 내장 테마의 「변경」·「빼기」가
// `_method` 를 싣는데, 그것을 읽는 곳이 없어 실제 브라우저에서는 둘 다 405
// 였다 — 테스트는 PATCH 를 직접 보내 초록이었다.
//
// 좁게 연다: POST 만, `/cart/items/` 아래만, PATCH·DELETE 로만. GET 은 상태
// 변경이 될 수 없고, CSRF 검사는 바깥에서 이미 이 POST 를 봤다. 본문은 폼
// 필드 둘뿐이라 64KB 로 자른다 — 여기서 먼저 읽으므로 상한도 여기서 건다.
func methodOverride(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost && strings.HasPrefix(r.URL.Path, "/cart/items/") {
			r.Body = http.MaxBytesReader(w, r.Body, 64<<10)
			switch m := r.PostFormValue("_method"); m {
			case http.MethodPatch, http.MethodDelete:
				r.Method = m
			}
		}
		h.ServeHTTP(w, r)
	})
}

func withMiddleware(h http.Handler, sessions *scs.SessionManager) http.Handler {
	h = sessions.LoadAndSave(methodOverride(h))
	return httpsec.Headers(http.NewCrossOriginProtection().Handler(h))
}

// poolConfig is the operating tree's connection pool settings, apart from New so
// that a test can open a pool the same way and ask the server what it got.
func poolConfig(dsn string) (*pgxpool.Config, error) {
	pcfg, err := pgxpool.ParseConfig(dsn)
	if err != nil {
		return nil, err
	}
	// 유휴 30분 뒤 첫 요청이 접속부터 여는 지연을 피한다. 상한은 기본값
	// (max(4, CPU))에 둔다 — NFR-101 의 1 vCPU 상자에서 4 다.
	pcfg.MinConns = 1
	// **매 실행마다 인자 값으로 계획한다.** pgx 는 질의를 준비된 문장으로 보내고,
	// PostgreSQL 은 같은 문장을 다섯 번 실행한 뒤 인자를 모르는 일반 계획으로
	// 넘어갈 수 있다. 정렬 키를 `ORDER BY CASE WHEN $sort = … END` 로 받는 질의
	// (D22 6절)는 일반 계획에서 어느 CASE 가 살아 있는지 알 수 없어 인덱스 순서를
	// 못 쓰고 전부 정렬한다 — 게시판 목록이 0.36ms 에서 318ms 가 됐고, 그 접속이
	// 살아 있는 동안 계속 그랬다 (실측). 계획 비용은 질의마다 0.1ms 남짓이다.
	pcfg.ConnConfig.RuntimeParams["plan_cache_mode"] = "force_custom_plan"
	return pcfg, nil
}

// New brings up the operating tree: connection pool, session store, and the
// route table. The returned func releases the pool and must be called on
// shutdown.
//
// Pending migrations are applied here rather than only at install time, so that
// upgrading is "replace the binary and restart".
//
// The boot self-check runs before a single route serves, and a failure returns
// an error rather than starting anyway (FR-110): a server that comes up in the
// wrong state has its wrong state discovered by a visitor.
// rebuild reassembles this tree from the same config and swaps it in; A-201
// calls it when an assembly-time setting changes (D20 모듈 게이팅).
func New(ctx context.Context, cfg *config.Config, version string, log *slog.Logger,
	rebuild func() error,
) (http.Handler, func(), error) {
	return NewSite(ctx, cfg, version, "", log, rebuild, siteext.Extension{})
}

// NewSite is New with a site binary's extension (D42): its migrations run after the core's, its
// API is served under /api/site/ and its admin pages under /admin/site/. The zero Extension is the
// core's own binary. siteVersion is the site build A-602 shows, "" for the core's own.
func NewSite(ctx context.Context, cfg *config.Config, version, siteVersion string, log *slog.Logger,
	rebuild func() error, ext siteext.Extension,
) (http.Handler, func(), error) {
	pcfg, err := poolConfig(cfg.DatabaseURL)
	if err != nil {
		return nil, nil, fmt.Errorf("app: pool: %w", err)
	}
	pool, err := pgxpool.NewWithConfig(ctx, pcfg)
	if err != nil {
		return nil, nil, fmt.Errorf("app: pool: %w", err)
	}
	if err := pool.Ping(ctx); err != nil {
		pool.Close()
		return nil, nil, fmt.Errorf("app: 데이터베이스에 연결할 수 없습니다: %w", err)
	}

	db := stdlib.OpenDBFromPool(pool)
	if err := migrations.Run(ctx, db); err != nil {
		_ = db.Close()
		pool.Close()
		return nil, nil, fmt.Errorf("app: 마이그레이션: %w", err)
	}
	// 사이트 표는 코어 뒤에, 버전 표를 따로 써서 만든다 (D42 4절 3). 실패하면 서버가 뜨지 않는다 — 표 없이 뜬 사이트
	// 기능은 요청마다 500 이다.
	if err := migrations.RunSite(ctx, db, ext.Migrations); err != nil {
		_ = db.Close()
		pool.Close()
		return nil, nil, fmt.Errorf("app: %w", err)
	}

	sessionStore := pgxstore.New(pool)
	sessions := newSessionManager(sessionStore, cfg.SecureCookies)
	fail := func(err error) (http.Handler, func(), error) {
		sessionStore.StopCleanup()
		_ = db.Close()
		pool.Close()
		return nil, nil, err
	}

	authStore := auth.NewStore(pool)
	contentStore := content.NewStore(pool)
	// 자격증명 봉인 (secretbox). 키는 설정 파일에 산다 — DB 가 지키려는 대상이라
	// 거기 둘 수 없고, 관리자가 매번 입력하면 재시작이 사람에게 묶인다.
	// 설치가 만들지만 v0.1.0·v0.2.0 설치본에는 없으므로 여기서 만들어 저장한다.
	// 저장할 수 없으면 기동하지 않는다: 이번에 봉인한 값을 다음 부팅이 못 연다.
	if cfg.SecretKey == "" {
		k, err := secretbox.NewKey()
		if err != nil {
			return fail(fmt.Errorf("app: secret_key: %w", err))
		}
		cfg.SecretKey = k
		if cfg.Path != "" {
			if err := config.Save(cfg.Path, cfg); err != nil {
				return fail(fmt.Errorf("app: secret_key 를 %s 에 저장하지 못했습니다 — 봉인한 시크릿을 다음 부팅이 열 수 없다: %w", cfg.Path, err))
			}
			log.Warn("secret_key 를 만들어 저장했습니다 — 설정 파일을 DB 와 함께 백업하세요 (D72 5절)", "path", cfg.Path)
		} else {
			log.Warn("secret_key 가 없고 설정 파일 경로도 없어 이번 프로세스에서만 쓰는 키로 봉인합니다")
		}
	}
	box, err := secretbox.New(cfg.SecretKey)
	if err != nil {
		return fail(fmt.Errorf("app: secret_key: %w", err))
	}
	contentStore.UseSealer(box)
	if n, err := contentStore.SealLegacySecrets(ctx); err != nil {
		return fail(fmt.Errorf("app: 평문 시크릿 봉인: %w", err))
	} else if n > 0 {
		log.Info("평문으로 저장돼 있던 자격증명을 봉인했습니다", "count", n)
	}

	// **업로드 디렉터리를 만든다.** 아무도 만들지 않아서 `os.OpenRoot` 가 없는
	// 경로에서 실패했고, 그래서 첨부는 화면을 붙여도 저장될 수 없었다 —
	// 설치도 부팅도 이 디렉터리를 만들지 않았다 (FR-506).
	//
	// 여기서 하는 이유: 경로는 설정값이고(NFR-304) 운영자가 옮길 수 있으므로,
	// 설치 한 번이 아니라 **뜰 때마다** 확인해야 한다.
	if err := os.MkdirAll(cfg.Uploads(), 0o700); err != nil {
		return fail(fmt.Errorf("업로드 디렉터리를 만들 수 없다 (%s): %w", cfg.Uploads(), err))
	}
	// 업로드 폴더는 백업에 통째로 들어간다 — 그 안에 백업 폴더가 있으면 다음 백업이 이전
	// 백업을 싣고 하루마다 커진다 (FR-715). 설정을 고치기 전에는 뜨지 않는다.
	if cfg.BackupsInsideUploads() {
		return fail(fmt.Errorf("backup_dir(%s) 가 upload_dir(%s) 안에 있다 — 밖으로 옮기세요", cfg.Backups(), cfg.Uploads()))
	}

	// Settings are read per request, not cached: A-201 changes them from the
	// running server and FR-303 says the next request reflects it.
	// 부팅 ctx 에서 **취소만 뗀다.** 이 클로저는 요청마다 불리는데, 부팅 ctx 는
	// SIGTERM 에 취소되고 그 순간부터 srv.Shutdown 이 비우는 15초 동안의 모든
	// 요청이 `context canceled` 로 빈 설정을 받았다 — 사이트 이름 없는 화면,
	// 게이트웨이 nil 로 503 인 결제. 종료 신호는 서버가 받고, 설정 조회는 그
	// 신호와 무관하게 끝까지 답한다.
	settingCtx := context.WithoutCancel(ctx)
	setting := func(keys ...string) map[string]string {
		kv, err := contentStore.Settings(settingCtx, keys...)
		if err != nil {
			log.Error("설정 조회", "err", err)
			return map[string]string{}
		}
		return kv
	}
	// **설치 마법사가 받은 사이트 이름을 DB 로 옮긴다** (FR-102). 설치는 이름을 설정 파일(site_name)에만
	// 써서, A-201 이 DB 의 site.name 을 읽어 칸이 비었고 그대로 저장하면 422 였다 (사이트 보고 2026-11-14).
	// DB 가 비었을 때만 옮긴다 — 운영자가 바꾼 이름은 그대로다. 설치 직후 전환도 이 조립을 거치므로 새 설치와
	// 이미 설치된 사이트가 함께 고쳐진다.
	if cfg.SiteName != "" && setting("site.name")["site.name"] == "" {
		if err := contentStore.PutSettings(settingCtx, map[string]string{"site.name": cfg.SiteName}); err != nil {
			log.Warn("사이트 이름을 설정으로 옮기지 못했다", "err", err)
		}
	}
	// A-201 의 Turnstile 키 (FR-216). 둘 다 있어야 켜진다 — spamGuard.check 와 위젯이
	// 같은 조건을 봐야 「위젯은 없는데 토큰을 요구한다」가 생기지 않는다.
	turnstileKeys := func() (string, string) {
		kv := setting("turnstile.site_key", "turnstile.secret_key")
		return kv["turnstile.site_key"], kv["turnstile.secret_key"]
	}
	site := func() theme.Site {
		kv := setting("site.name", "site.meta_description", "site.og_image", "site.type", "analytics.ga4_id",
			"seo.google_verification", "seo.naver_verification", "seo.bing_verification", "seo.noindex",
			"map.naver_key", "map.kakao_key", "map.google_key", "map.google_map_id", "auth.signup_closed")
		s := theme.Site{
			Name:            kv["site.name"],
			MetaDescription: kv["site.meta_description"],
			OGImage:         kv["site.og_image"],
			Type:            kv["site.type"],
			Analytics:       kv["analytics.ga4_id"],
			Maps: theme.MapKeys{Naver: kv["map.naver_key"], Kakao: kv["map.kakao_key"],
				Google: kv["map.google_key"], GoogleMapID: kv["map.google_map_id"]},
			SignupClosed: kv["auth.signup_closed"] != "",
			SEO: theme.SEO{GoogleVerify: kv["seo.google_verification"], NaverVerify: kv["seo.naver_verification"],
				BingVerify: kv["seo.bing_verification"], NoIndex: kv["seo.noindex"] != ""},
		}
		if s.Name == "" {
			s.Name = cfg.SiteName
		}
		if s.Type == "" {
			s.Type = "cms"
		}
		if key, secret := turnstileKeys(); key != "" && secret != "" {
			s.Turnstile = key
		}
		// 사업자 정보는 사이트 유형과 상관없이 **입력한 항목만** 푸터에 나간다 (FR-711).
		// 회사 홈페이지(cms)도 싣는다. 빈 항목을 그리면 그것이 곧 오류로 보이므로 뺀다.
		raw := setting(commerce.BusinessKeys...)
		s.Business = map[string]string{}
		for _, k := range commerce.BusinessKeys {
			if v := raw[k]; v != "" {
				// **키가 아니라 항목 이름으로 넘긴다.** 테마는 우리 설정 키를
				// 몰라야 하고, `business.reg_no` 는 방문자가 읽을 말이 아니다.
				s.Business[commerce.BusinessLabels[k]] = v
			}
		}
		if len(s.Business) == 0 {
			s.Business = nil
		}
		return s
	}
	// 조립 때 한 번 읽는다 — A-201 이 이 값을 바꾸면 운영 트리를 다시 조립한다 (D20).
	dev := setting("site.dev_mode")["site.dev_mode"] != ""
	// A theme name is a directory under the theme root, never a path: the
	// setting comes from A-202 and an operator typing `../..` must not aim the
	// loader at the filesystem.
	themeDir := func() string { return themePath(cfg, setting("theme.active")["theme.active"]) }

	// The loader is swapped, not mutated: A-202 activates a theme on a running
	// server and FR-303 says the next request uses it. A pointer swap means a
	// request already rendering finishes against the loader it started with,
	// instead of having its template set change underneath it.
	var loaderRef atomic.Pointer[theme.Loader]
	loader := loaderRef.Load
	// Each loader binds asset() to itself, so a render started before a theme
	// switch retains the matching asset hashes.
	funcs := theme.FuncMap(theme.Deps{URLFor: urlFor})
	newLoader := func(dir string) *theme.Loader {
		return theme.New(theme.Builtin(), dir, dev, funcs)
	}
	// 부팅 때도 활성 테마의 requires 를 본다 (FR-313). A-202 는 켤 때 보지만, 켜진 테마의 파일을 바꾸고
	// 재시작하는 배포는 그 검사를 지나지 않는다. 코어가 낮으면 사이트를 내리지 않고 내장 테마로 띄운다 —
	// theme.active 는 그대로라 코어를 올리면 그 테마로 돌아온다. 까닭은 A-602 가 보이고, 다른 테마를 켜면 걷힌다.
	var themeFallback atomic.Pointer[string]
	bootDir := themeDir()
	if bootDir != "" {
		m, err := theme.ReadManifest(bootDir)
		if err != nil {
			log.Warn("활성 테마 theme.json", "dir", bootDir, "err", err)
		}
		warn, err := theme.CheckRequires(m.Requires, version)
		switch {
		case errors.Is(err, theme.ErrRequiresNewer):
			msg := fmt.Sprintf("활성 테마 「%s」 대신 내장 테마로 띄웠습니다 — %v. 코어를 올리면 그 테마로 돌아오고, 테마 화면(A-202)에서 다른 테마를 켜도 됩니다.",
				filepath.Base(bootDir), err)
			log.Error("활성 테마가 더 높은 코어를 요구해 내장 테마로 띄웁니다", "theme", filepath.Base(bootDir), "requires", m.Requires, "version", version)
			themeFallback.Store(&msg)
			bootDir = ""
		case err != nil:
			log.Warn("활성 테마 요구 버전", "theme", filepath.Base(bootDir), "err", err)
		case warn != "":
			log.Warn("활성 테마 요구 버전", "theme", filepath.Base(bootDir), "경고", warn)
		}
	}
	loaderRef.Store(newLoader(bootDir))
	limiter := auth.NewLimiter()
	limits := auth.DefaultLimits()

	// mailReady 는 A-205 에 SMTP 호스트가 있는지다. 요청마다 읽는다 — 설정은 언제든 바뀐다.
	mailReady := func() bool { return setting("mail.smtp_host")["mail.smtp_host"] != "" }
	// FR-214: 인증은 **메일이 나갈 수 있을 때만** 강제한다. 설치 직후는 인증 「켬」·SMTP 비어 있음이라,
	// 강제하면 가입한 고객이 인증 메일을 받을 수 없어 영영 로그인하지 못한다(새 쇼핑몰에서 아무도 주문 못 함).
	verifyRequired := func() bool {
		return setting("auth.email_verification_required")["auth.email_verification_required"] != "" && mailReady()
	}
	// A-201 의 「회원가입 받지 않음」 (FR-217). 테마의 가입 링크(site().SignupClosed)와 같은 키다.
	signupClosed := func() bool { return setting("auth.signup_closed")["auth.signup_closed"] != "" }
	// 오류 원문은 **개발 빌드에서만** 보인다. `site.dev_mode` 는 DB 설정이라
	// 관리자 폼 하나로 켜지고, 테마 작업(FR-306 재파싱)을 위해 켜 둔 채 잊으면
	// 공개 500 페이지가 pgx 오류·파일 경로를 찍는다 — D60 이 원문을 허용한
	// 화면은 설치 페이지 하나다. 재파싱은 dev_mode 가, 원문 노출은 빌드가 정한다.
	// 공개 화면의 사이트 모델은 활성 테마의 로고·파비콘을 싣는다 (FR-310). 테마는 실행 중에 바뀌므로
	// (A-202) 요청마다 지금 로더에서 읽는다.
	brandedSite := func() theme.Site {
		s := site()
		b := loader().Brand()
		s.Logo, s.Favicon = b.Logo, b.Favicon
		return s
	}
	pub := &publicDeps{content: contentStore, loader: loader, builtin: newLoader(""), log: log, site: brandedSite, siteURL: cfg.SiteURL,
		dev:            dev && theme.IsDevBuild(version),
		verifyRequired: verifyRequired,
		// P-907. 풀을 통째로 넘기지 않는다 — 헬스체크가 필요한 것은
		// "지금 DB 에 닿는가" 하나이고, 그보다 넓은 접근은 그 화면이 더
		// 많은 것을 말하게 되는 경로가 된다.
		ping: func(c context.Context) error { return pool.Ping(c) },
	}
	// A-206 에서 켠 프로바이더. 로그인 화면과 연결 관리 화면이 함께 쓴다 —
	// 두 곳이 각자 판단하면 "로그인 화면엔 버튼이 있는데 눌러도 404" 가 된다.
	socialConfigOf := func(name string) auth.SocialConfig {
		return auth.SocialConfigFrom(name, setting(
			auth.SocialSettingKey(name, "client_id"),
			auth.SocialSettingKey(name, "client_secret"),
			auth.SocialSettingKey(name, "enabled")))
	}
	enabledSocial := func() []auth.SocialConfig {
		var out []auth.SocialConfig
		for _, n := range auth.SocialProviderKeys() {
			if cfg := socialConfigOf(n); cfg.Enabled {
				out = append(out, cfg)
			}
		}
		return out
	}

	lg := &loginDeps{sm: sessions, store: authStore, limiter: limiter, limits: limits, secureCookies: cfg.SecureCookies,
		render: pub.renderNamed, log: log, social: func() []auth.SocialConfig { return enabledSocial() }}
	siteName := func() string { return site().Name }
	mailer := auth.NewMailer(settingsSender{settings: setting, log: log, site: siteName}, log)
	// D13: 끝내 나가지 못한 메일은 작업 로그에 남긴다. 화면은 실패를 말할 수
	// 없어서(FR-207) 여기가 아니면 운영자가 알 곳이 없다. 자동 백업과 같이 주체는
	// system 이다 (D15 7절). 본문은 받지 않는다 — 재설정 링크가 곧 토큰이다.
	mailer.OnFail = func(to, subject string, err error) {
		e, ok := mailFailureEntry(to, subject, err)
		if !ok {
			return
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if rerr := contentStore.OpLog().Record(ctx, e); rerr != nil {
			log.Error("작업 로그 기록 실패", "action", "mail.failed", "err", rerr)
		}
	}
	// 메일 링크의 주소는 설치 때 잡아 둔 값이다 (config.SiteURL). 비어 있으면
	// 링크가 `/password/reset/…` 뿐이라 메일에서 눌리지 않는다 — v0.1.0 으로
	// 설치한 사이트가 그렇다. 요청의 Host 로 채우지 않는 이유는 그 필드에 있다.
	if cfg.SiteURL == "" {
		log.Warn("site_url 이 비어 있어 메일의 링크에 주소가 없습니다 — ondolith.json 에 site_url 을 적으세요 (예: https://example.com)")
	}
	turnstile := auth.Turnstile{Client: &http.Client{Timeout: 10 * time.Second}, URL: auth.TurnstileVerifyURL}
	spam := spamGuard{keys: turnstileKeys, verify: turnstile.Verify, log: log}
	acc := &accountDeps{loginDeps: *lg, mailer: mailer, baseURL: strings.TrimSuffix(cfg.SiteURL, "/"),
		userFields: contentStore.UserFields, verifyRequired: verifyRequired, signupClosed: signupClosed, spam: spam,
		mailReady: mailReady}
	// 로그인·소셜 로그인의 미인증 판정은 가입 쪽이 안다(인증 설정·재발송) (FR-214).
	lg.unverified = acc.refuseUnverified

	// FR-710 style: the direction is a setting, not a rebuild. The handoff's
	// five directions share one markup, so switching is a token swap.
	shopMode := site().Type == "shop"
	commerceStore := commerce.NewStore(pool)
	// **커머스일 때만 채운다** (FR-710). nil 이면 홈이 신상품 절을 그리지
	// 않는다 — 핸들러 안에서 `if 커머스켜짐` 을 검사하는 대신 조립 시점에
	// 정한다. tree.go 가 라우트를 가르는 것과 같은 규칙이고, 그래야 검사를
	// 빠뜨릴 자리가 생기지 않는다.
	if shopMode {
		pub.shopSitemap = func(c context.Context) ([]commerce.SitemapProduct, []commerce.Category, error) {
			products, err := commerceStore.SitemapProducts(c, sitemapProductsMax)
			if err != nil {
				return nil, nil, err
			}
			cats, err := commerceStore.Categories(c)
			return products, cats, err
		}
		pub.products = func(c context.Context, limit int) ([]commerce.Product, error) {
			return commerceStore.ListProducts(c, commerce.ProductQuery{
				VisibleOnly: true, Sort: "new", PerPage: limit, Page: 1,
			})
		}
	}
	adminUI, err := newAdminRenderer(func() string { return site().Name },
		func() theme.Brand { return loader().Brand() }, setting("admin.theme")["admin.theme"], shopMode, log)
	if err != nil {
		return fail(fmt.Errorf("app: 관리자 스타일: %w", err))
	}
	// 테마 화면 (D41). 테마는 실행 중에 바뀌므로 요청마다 지금 로더에서 읽는다.
	adminUI.themeScreens = func() []theme.Screen { return loader().AdminScreens() }
	// 관리자 메뉴 숨김 (FR-720). 조립 때 한 번 읽는다 — 바꾸면 A-201 이 다시 조립한다.
	adminUI.hiddenNav = admin.ParseHiddenNav(setting("admin.hidden_menus")["admin.hidden_menus"])
	// 저장 성공 알림 (FR-724) — 처리기가 adminCaller.Notify 로 실은 것을 돌아간 화면이 꺼낸다.
	adminUI.sm = sessions
	// 사이트 관리자 화면 (D42 7절) — 대시보드 바로 아래 「사이트」 묶음.
	adminUI.siteNav = admin.SiteNav(ext.Admin)
	// 선언 오류는 활성화(A-202)가 보여 주지만, 이미 켜진 테마로 부팅할 때는 로그가 유일한 자리다.
	if _, warns := theme.ReadAdmin(bootDir); len(warns) > 0 {
		log.Warn("테마 화면 선언 (admin.json)", "경고", strings.Join(warns, " · "))
	}
	// 콜백 주소는 **요청에서** 만든다 (A-206 은 표시만 한다). 설정으로 두면
	// 관리자가 그 값을 바꿔 인가 코드를 다른 곳으로 돌릴 수 있고, 그것이
	// D19 A-206 이 콜백 URL 을 받지 않기로 한 이유다.
	baseURL := func(r *http.Request) string {
		scheme := "http"
		if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
			scheme = "https"
		}
		return scheme + "://" + r.Host
	}

	// 업로드가 사는 곳 (FR-717). 기본은 upload_dir 이고, A-210 이 S3 를 고르면 버킷이다.
	// 첨부·본문 사진·상품 이미지·A-210 옮기기가 이 하나를 쓴다.
	// 자동 백업도 같은 버킷을 쓴다 (FR-722) — 클라이언트를 하나로 나눠 쓴다.
	storage := &storageRemote{settings: contentStore.SettingsForForm}
	files := content.NewFiles(cfg.Uploads(), storage.resolve)

	ad := &admin.Deps{
		Content: contentStore,
		Auth:    authStore,
		Caller: func(r *http.Request) admin.Caller {
			return adminCaller{a: ActorFrom(r.Context()), now: time.Now,
				ctx: r.Context(), auth: authStore, sm: sessions,
				limiter: limiter, limit: limits.ReauthAccount}
		},
		Render:        adminUI.Render,
		Commerce:      commerceStore,
		Attachments:   contentStore.AttachmentsIn(files),
		Media:         contentStore.MediaIn(files),
		Images:        commerceStore.ImagesIn(files),
		Files:         files,
		CheckStorage:  checkStorage,
		DumpDB:        backup.Dump(cfg.DatabaseURL),
		UploadDir:     cfg.Uploads(),
		BackupDir:     cfg.Backups(),
		SecureCookies: cfg.SecureCookies,
		APIKeys:       apikeys.New(pool),
		SiteAPI:       siteAPILines(ext),
		SMSPhoneLogin: ext.Phone.Lookup != nil,
		SMSCustom:     ext.SMS != nil,
		// 시험 발송은 앱의 인증번호와 같은 길로 보낸다 — 사이트 함수가 있으면 그것이다. 사이트 함수가 받는 문맥도
		// 같게 한다(요청과 떨어져 있고 30초 시한).
		SendSMSTest: func(ctx context.Context, to, text string) error {
			ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), smsSendTimeout)
			defer cancel()
			return smsSender(ext.SMS, contentStore.Settings)(ctx, to, text)
		},
		OpLog:       contentStore.OpLog(),
		Logger:      log,
		BaseURL:     baseURL,
		Version:     version,
		SiteVersion: siteVersion,
		Migrations:  func(c context.Context) ([]string, int, error) { return migrations.Status(c, db) },
		ValidateTheme: func(name string) (string, error) {
			// 이름을 테마 루트 아래 디렉터리로 푼다 — 로더가 쓰는 것과 같은
			// 방식이어야, 검증에 통과한 것과 실제로 그려지는 것이 같아진다.
			return theme.ValidateThemeDir(themePath(cfg, name), version)
		},
		// themePath 를 여기서도 거친다. 이름과 경로를 섞으면 세 곳(로더 초기화·
		// 검증·교체)이 서로 다른 것을 가리키고, 검증에 통과한 테마가 그려지지
		// 않는다 — 그 셋이 어긋난 상태를 통합 테스트가 잡았다.
		OnThemeChange: func(name string) {
			themeFallback.Store(nil) // 운영자가 테마를 골랐다 — 내장으로 띄운 까닭은 더 이상 없다
			loaderRef.Store(newLoader(themePath(cfg, name)))
		},
		ThemeFallback: func() string {
			if p := themeFallback.Load(); p != nil {
				return *p
			}
			return ""
		},
		Rebuild: rebuild,
		InstallTheme: func(name string, rd io.ReaderAt, size int64, replace bool) error {
			return theme.Install(cfg.Themes(), name, rd, size, replace)
		},
		InstalledThemes: func() ([]string, error) { return theme.Installed(cfg.Themes()) },
		BoardSkins:      func() []string { return loaderRef.Load().BoardSkins() },
		ThemeScreens:    func() []theme.Screen { return loaderRef.Load().AdminScreens() },
		SendReset: func(email, token string) {
			mailer.SendAsync(email, "비밀번호 재설정",
				resetMailBody(strings.TrimSuffix(cfg.SiteURL, "/")+"/password/reset/"+token))
		},
		// 시험 발송은 기다려서 결과를 본다 — 재시도 큐(mailer)를 거치지 않는다.
		SendMailTest: func(ctx context.Context, to, subject, body string) error {
			return settingsSender{settings: setting, log: log, site: siteName}.Send(ctx, to, subject, body)
		},
		Limiter: limiter, Limits: limits,
	}

	bd := &boardDeps{publicDeps: pub, sm: sessions, log: log,
		attachments: contentStore.AttachmentsIn(files), authStore: authStore,
		media: contentStore.MediaIn(files), spam: spam}

	// **이름과 어댑터를 한 곳에서 낸다.** 둘을 따로 읽으면 갈라진다 — 실제로
	// 「사용 안 함」을 처음 넣었을 때 이름 쪽만 고쳐서, 웹훅 경로와
	// `payments.pg` 라벨은 닫히고 **승인 경로는 그대로 열려 있었다.**
	// 관리자는 껐다고 믿는데 고객은 결제를 끝까지 완료하는 상태였다.
	//
	// 빈 이름과 nil 어댑터는 **항상 함께 나온다** (그 불변식을 테스트가 고정
	// 한다). 시크릿 키가 남아 있어도 결제사를 고르지 않았으면 만들지 않는다.
	pgAdapter := func() (string, commerce.Gateway) {
		kv := setting("pg.provider", "pg.secret_key")
		return pgAdapterFor(kv["pg.provider"], kv["pg.secret_key"])
	}

	// 소셜 로그인 (P-106·P-107·P-111). 설정은 요청마다 읽는다 — A-206 이
	// 키를 바꾸면 재시작 없이 반영돼야 한다 (FR-303).
	//
	// **콜백 URL 은 요청에서 만든다.** 설정으로 두면 관리자가 그 값을 바꿔
	// 인가 코드를 다른 곳으로 돌릴 수 있고, 그것이 D19 A-206 이 콜백 URL 을
	// 받지 않기로 한 이유다.
	soc := &socialDeps{publicDeps: pub, sm: sessions, store: authStore, unverified: acc.refuseUnverified,
		confirm: acc.confirmPassword,
		provider: func(r *http.Request, name string) (goth.Provider, error) {
			cfg := socialConfigOf(name)
			// **꺼진 프로바이더는 없는 것과 같다** (FR-709). 자격증명이
			// 남아 있어도 만들지 않는다 — 「사용 안 함」이 화면에서만
			// 꺼지고 경로는 열려 있는 상태를 만들지 않는다 (A-209 에서
			// 같은 실수를 했다).
			if !cfg.Enabled {
				return nil, fmt.Errorf("app: %s 는 활성화되지 않았습니다", name)
			}
			secret := setting(auth.SocialSettingKey(name, "client_secret"))[auth.SocialSettingKey(name, "client_secret")]
			return auth.NewSocialProvider(name, cfg.ClientID, secret,
				auth.SocialCallbackURL(baseURL(r), name))
		},
		// **로그인 화면과 같은 목록을 쓴다.** 두 곳이 각자 판단하면
		// "버튼은 있는데 눌러도 404" 가 된다.
		enabled: enabledSocial}

	sh := &shopDeps{publicDeps: pub, sm: sessions, store: commerceStore, log: log,
		images:  commerceStore.ImagesIn(files),
		limiter: limiter, limits: limits,
		// 요청마다 읽는다. A-512 가 바꾸면 다음 요청부터 반영돼야 하고,
		// 부팅 때 붙잡아 두면 재시작 전까지 옛 값으로 계산한다.
		shipping: func() commerce.Shipping {
			kv := setting(commerce.SettingShippingFlatFee, commerce.SettingShippingFreeThreshold)
			return commerce.Shipping{
				FlatFee:       atoiOr(kv[commerce.SettingShippingFlatFee], 0),
				FreeThreshold: atoiOr(kv[commerce.SettingShippingFreeThreshold], 0),
			}
		},
		pgName: func() string { n, _ := pgAdapter(); return n },
		// 공개 키다. 시크릿은 어떤 경로로도 화면에 오지 않는다 (D19 P-407).
		pgClientKey: func() string { return setting("pg.client_key")["pg.client_key"] },
		gateway:     func() commerce.Gateway { _, g := pgAdapter(); return g }}

	// A-508 은 PG 에 실제 상태를 묻는다. sh 가 만들어진 뒤라야 하므로 여기서
	// 붙인다 — 조립 순서를 바꾸는 대신 한 줄을 옮긴다.
	ad.Gateway = sh.gateway

	static := func(w http.ResponseWriter, r *http.Request) {
		loader().StaticHandler("/static/").ServeHTTP(w, r)
	}
	// FR-710: 조립 시점에 정한다. site.type 이 shop 이 아니면 커머스 라우트는
	// 등록되지 않고, 등록되지 않은 것은 404 다.
	registry := buildTree(pub, lg, acc, bd, ad, sh, soc, shopMode, static)

	loginStore := applogin.New(pool)
	// 사이트 API (D42 5절, P-908). 본 트리 밖에서 받는다 — 아래 문 나누기. 라우트 표에는 부팅 검사(D11·SC-9)를 위해
	// 올리되 처리기는 문지기를 거친 것이다: 본 트리로 새어 들어와도 키 검사를 건너뛰지 못한다.
	siteHandler := (&siteAPI{
		routes: ext.API,
		enabled: func(c context.Context) (bool, error) {
			kv, err := contentStore.Settings(c, admin.SettingAPIEnabled)
			return kv[admin.SettingAPIEnabled] == "1", err
		},
		lookup:  apikeys.New(pool).Lookup,
		limiter: limiter,
		db:      db,
		log:     log,
		// 문자 인증 로그인 (D42 8절). 사이트가 발송 함수를 주면 그것, 아니면 A-215 의 SENS 설정.
		phone:    ext.Phone,
		login:    loginStore,
		siteName: siteName,
		send:     smsSender(ext.SMS, contentStore.Settings),
		sendFailed: func(phone string, err error) {
			log.Error("인증번호 문자 발송 실패", "to", sms.Mask(phone), "err", err)
			e, ok := smsFailureEntry(phone, err)
			if !ok {
				return
			}
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			if rerr := contentStore.OpLog().Record(ctx, e); rerr != nil {
				log.Error("작업 로그 기록 실패", "action", "sms.failed", "err", rerr)
			}
		},
		spawn: func(f func()) { go f() },
	}).handler()
	// 문자 로그인을 켰는데 보낼 길이 없으면 코드 요청은 늘 202 인데 문자가 나가지 않는다 — 조용히 고장 난 로그인이다.
	if ext.Phone.Lookup != nil && ext.SMS == nil {
		if kv, err := contentStore.Settings(ctx, admin.SMSSettingKeys...); err == nil && !admin.SMSConfigured(kv) {
			log.Warn("문자 로그인이 켜졌는데 문자(SMS) 설정이 비어 있어 인증번호가 나가지 않습니다 — 관리자 「설정 → 문자(SMS)」에서 넣으세요")
		}
	}
	for _, rt := range ext.API {
		registry.Add(Route{Screen: "P-908", Method: rt.Method, Pattern: siteext.APIPrefix + rt.Path,
			Class: SC9, Handler: siteHandler.ServeHTTP})
	}
	if ext.Phone.Lookup != nil {
		for _, op := range []string{"code", "verify", "logout"} {
			registry.Add(Route{Screen: "P-909", Method: "POST", Pattern: siteext.APIPrefix + "/auth/" + op,
				Class: SC9, Handler: siteHandler.ServeHTTP})
		}
	}

	// 사이트 관리자 화면 (D42 7절, A-214). **본 트리 안이다** — 관리자 문·교차 출처 보호·요청 상한이 그대로 붙는다.
	// 한 처리기가 폼(GET)과 제출(POST)을 받는다. 권한은 감싸개가 본다(siteadmin.go).
	if len(ext.Admin) > 0 {
		field, err := adminUI.reauthField()
		if err != nil {
			return fail(fmt.Errorf("app: 재확인 칸: %w", err))
		}
		sa := siteAdmin{render: adminUI.Render, caller: ad.Caller, needsReauth: adminUI.needsReauth, db: db, log: log,
			endSubject: loginStore.EndSubject,
			record:     contentStore.OpLog().Record, reauthField: field}
		for _, p := range ext.Admin {
			h := sa.page(p)
			registry.Add(Route{Screen: "A-214", Method: "GET", Pattern: siteext.AdminPrefix + p.Path, Class: SC4,
				Permission: p.Permission, Handler: h})
			registry.Add(Route{Screen: "A-214", Method: "POST", Pattern: siteext.AdminPrefix + p.Path, Class: SC5,
				Permission: p.Permission, Handler: h})
		}
	}
	// 사이트 권한을 넣는다 — 아래 부팅 검사가 표의 권한 키와 라우트를 대조하므로 그 앞이다. 코드에서 빠진 권한은
	// 지우지 않는다(준 역할이 남아 있을 수 있다). 부팅이 「어떤 라우트도 쓰지 않는 권한」으로 알린다.
	for _, p := range ext.Permissions {
		if err := authStore.EnsurePermission(ctx, p.Key, strings.TrimSpace(p.Name)); err != nil {
			return fail(fmt.Errorf("app: 사이트 권한 %s: %w", p.Key, err))
		}
	}

	perms, err := authStore.PermissionKeys(ctx)
	if err != nil {
		return fail(fmt.Errorf("app: 권한 목록: %w", err))
	}
	// The administrator menu is still a second list (internal/admin/shell.go)
	// rather than something derived from the route table, which is what W1-35's
	// criterion asked for. Until it is derived, this compares them: a menu entry
	// with no route is a link that 404s, and it looks exactly like a link the
	// caller lacks permission for — nobody reports it.
	for _, p := range admin.NavPaths(shopMode) {
		if !registry.HasPath(p) {
			res0 := "관리자 메뉴가 등록되지 않은 경로를 가리킨다: " + p
			return fail(fmt.Errorf("app: %s", res0))
		}
	}

	res := registry.Check(perms, screenInventory)
	// cms 가 일부러 등록하지 않은 쇼핑몰 화면·권한은 경고가 아니다 (FR-710). 한 줄씩 찍었더니 부팅마다
	// 58줄이 나와 진짜 경고가 묻혔다 (사이트 보고 2026-11-14) — 그 몫은 INFO 한 줄로 접는다.
	var leftOut map[string]bool
	if !shopMode {
		leftOut = shopOnly(registry)
	}
	folded := 0
	for _, id := range res.Unrouted {
		if leftOut[id] {
			folded++
			continue
		}
		log.Warn("라우트 자체 점검", "경고", "D11 에 있는데 라우트가 없는 화면: "+id)
	}
	for _, p := range res.Unused {
		if leftOut[p] {
			folded++
			continue
		}
		log.Warn("라우트 자체 점검", "경고", "어떤 라우트도 쓰지 않는 권한: "+p)
	}
	if folded > 0 {
		log.Info("라우트 자체 점검: 쇼핑몰이 아니라 등록하지 않은 화면·권한", "개수", folded)
	}
	if err := res.Err(); err != nil {
		return fail(err)
	}

	mux := http.NewServeMux()
	registry.Mount(mux)
	// D15 4.1's order, outermost first: [1] CSRF, [2] session, [3] actor load,
	// [4] tree gate + rate limit, [5] mux. The gate reads the Actor, so it has
	// to sit INSIDE the loader — outside it, every request looks anonymous and
	// the gate sends a logged-in administrator to the login form.
	h := withActor(sessions, authStore, log)(
		withAdminRateLimit(limiter, limits.AdminTreeIP)(withTreeGate(mux, pub.forbidden)))
	h = withMiddleware(h, sessions)

	// **P-905 는 본 트리 밖이다** (D15 SC-8 1항). 세션도 CSRF 도 액터도 붙지
	// 않는다 — PG 의 서버에는 줄 쿠키가 없고, `CrossOriginProtection` 이 이
	// 요청을 통과시키는 것은 브라우저 헤더가 없어서 생기는 우연이지 설계된
	// 보호가 아니다. 그 우연에 기대는 대신 아예 다른 문으로 받는다.
	//
	// `cms` 모드에서는 등록하지 않는다 — 커머스가 없으면 결제 웹훅도 없다.
	var hooks http.Handler
	if shopMode {
		hooks = webhookMux(webhookDeps{store: commerceStore,
			gateway: sh.gateway, pgName: sh.pgName, log: log})
	}
	// **정적 자산도 본 트리 밖이다.** 세션 로드·액터 로드·권한 조회는 화면을
	// 위한 것이고 CSS 한 장에는 쓸 데가 없다 — 안에 두면 페이지 하나가 자산
	// 수만큼 DB 왕복을 더 한다(1 vCPU, 풀 4). scs 가 붙이는 `Vary: Cookie` 는
	// 공유 캐시도 막았다. 보안 헤더는 그대로 진다. 라우트 등록(P-906)은 남긴다
	// — 기동 검사가 D11 과 대조하는 것이 그 표다.
	staticOutside := httpsec.Headers(http.HandlerFunc(static))
	// **사이트 API 도 본 트리 밖이다** (D15 SC-9). 앱에는 쿠키가 없고, 세션 조회·액터 로드는 앱 요청마다 쓸모없는 DB
	// 왕복이다. 막는 것은 앱 키다 — 교차 출처 보호가 이 요청을 통과시키는 것은 브라우저 헤더가 없어서다.
	siteOutside := httpsec.Headers(siteHandler)
	main := h
	h = withProxyClientIP(cfg.ProxyIPHeader)(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasPrefix(r.URL.Path, "/static/"):
			staticOutside.ServeHTTP(w, r)
		case hooks != nil && strings.HasPrefix(r.URL.Path, "/webhooks/"):
			hooks.ServeHTTP(w, r)
		case strings.HasPrefix(r.URL.Path, siteext.APIPrefix+"/"):
			siteOutside.ServeHTTP(w, r)
		default:
			main.ServeHTTP(w, r)
		}
	}))

	// 결제대기·입금대기 만료 (D14: → 결제실패, 시스템). NFR-103 대로 고루틴이다.
	// AuthWindow 가 지난 주문은 P-408 이 승인을 거부하므로 결제될 길이 없는데,
	// 그 주문이 차감한 재고는 잡혀 있었다 — 결제 없이 떠난 장바구니마다 재고가
	// 하나씩 사라졌다. 1분마다 최대 100건.
	stopExpire := make(chan struct{})
	if shopMode {
		go func() {
			t := time.NewTicker(time.Minute)
			defer t.Stop()
			for {
				n, err := commerceStore.ExpirePendingOrders(settingCtx,
					time.Now().Add(-commerce.AuthWindow), 100)
				if err != nil {
					log.Warn("결제대기 만료", "err", err)
				} else if n > 0 {
					log.Info("결제대기 만료", "orders", n)
				}
				// 입금 기한이 지난 가상계좌 주문 (D14: 입금대기 → 결제실패). 기한이 지난 것은 PG 에
				// 묻고(결제사가 꺼져 있으면 건너뛴다), 결제가 이미 닫힌 입금대기는 그냥 놓는다.
				_, gw := pgAdapter()
				if n, err := commerceStore.ExpireDepositOrders(settingCtx, gw, time.Now(), 20); err != nil {
					log.Warn("입금 기한 만료", "err", err)
				} else if n > 0 {
					log.Info("입금 기한 만료", "orders", n)
				}
				select {
				case <-stopExpire:
					return
				case <-t.C:
				}
			}
		}()
	}

	// 자동 백업 (FR-715). 1분마다 A-604 의 설정을 보고, 정한 시각이면 하나 만든다. 하루 한 번,
	// 수동 백업과 겹치면 양보한다(backup.Scheduler). 파일 저장소가 S3 면 버킷으로 간다 (FR-722).
	sched := newBackupScheduler(settingCtx, cfg, contentStore, storage, backup.Dump(cfg.DatabaseURL), log)
	stopBackup := make(chan struct{})
	go func() {
		t := time.NewTicker(time.Minute)
		defer t.Stop()
		for {
			select {
			case <-stopBackup:
				return
			case now := <-t.C:
				sched.Tick(settingCtx, now)
			}
		}
	}()

	// 조회수 반영 (FR-504). 글을 열 때마다 쓰지 않고 모아 두었다가 viewFlushEvery 마다 한 번에
	// 쓴다(content.viewBuffer). 멈출 때 남은 것을 쓰고 끝낸다 — 그 전에 풀을 닫으면 잃는다.
	// 반영마다 시간을 제한한다: cleanup 이 이 고루틴을 기다리므로, 걸린 반영이 종료를 막으면 안 된다.
	stopViews, viewsDone := make(chan struct{}), make(chan struct{})
	flushViews := func() {
		ctx, cancel := context.WithTimeout(settingCtx, 5*time.Second)
		defer cancel()
		if err := contentStore.FlushViewCounts(ctx); err != nil {
			log.Warn("조회수 반영", "err", err)
		}
	}
	go func() {
		defer close(viewsDone)
		t := time.NewTicker(viewFlushEvery)
		defer t.Stop()
		for {
			select {
			case <-stopViews:
				flushViews()
				return
			case <-t.C:
				flushViews()
			}
		}
	}()

	cleanup := func() {
		close(stopViews)
		<-viewsDone
		close(stopBackup)
		close(stopExpire)
		sessionStore.StopCleanup()
		_ = db.Close()
		pool.Close()
	}
	return h, cleanup, nil
}

// viewFlushEvery is how often gathered view counts are written (FR-504): a post
// read a thousand times in this window costs one row update, not a thousand.
// It is also how many views a crash can lose.
const viewFlushEvery = 30 * time.Second

// themePath resolves a theme NAME to its directory.
//
// A name is a directory under the theme root, never a path: the value comes
// from A-202 and an operator typing `../..` must not aim the loader at the
// filesystem. Empty means the built-in theme.
func themePath(cfg *config.Config, name string) string {
	if name == "" {
		return ""
	}
	return filepath.Join(cfg.Themes(), filepath.Base(name))
}

// backupSchedule reads A-604's settings (FR-715). 고른 적이 없으면 꺼짐과 backup 의 기본
// 시각·보관 개수다 — A-604 화면이 보이는 값과 같다.
func backupSchedule(kv map[string]string) backup.Schedule {
	last, _ := time.Parse(time.RFC3339, kv[admin.SettingBackupLastAt])
	return backup.Schedule{Enabled: kv["backup.auto"] != "",
		Hour: atoiOr(kv["backup.hour"], backup.DefaultHour), Keep: atoiOr(kv["backup.keep"], backup.DefaultKeep),
		Last: last}
}

// newBackupScheduler wires FR-715's scheduler to the settings, the operation log and — when A-210 keeps files
// in S3 — the same bucket (FR-722). 떼어 둔 이유: 시험이 Tick 을 직접 부른다. dump 는 pg_dump 다.
func newBackupScheduler(ctx context.Context, cfg *config.Config, store *content.Store, storage *storageRemote,
	dump func(context.Context, io.Writer) error, log *slog.Logger,
) *backup.Scheduler {
	return &backup.Scheduler{
		Settings: func() backup.Schedule {
			kv, err := store.Settings(ctx, "backup.auto", "backup.hour", "backup.keep", admin.SettingBackupLastAt)
			if err != nil {
				log.Error("설정 조회", "err", err)
			}
			return backupSchedule(kv)
		},
		Dump: dump, Uploads: cfg.Uploads(), Dir: cfg.Backups(),
		// 파일 저장소를 S3 로 쓰는 동안만 버킷이다. 시크릿을 열 수 없으면 오류 — 그날은 로컬에 남기고 실패로 적는다.
		Remote: func(ctx context.Context) (backup.Remote, error) {
			r, write, err := storage.resolve(ctx)
			if err != nil || !write {
				return nil, err
			}
			return r, nil
		},
		Record: func(summary string, err error) {
			if err != nil {
				log.Error("자동 백업 실패", "summary", summary, "err", err)
				summary += " — " + truncate(err.Error(), 300)
			} else {
				log.Info(summary)
			}
			// 사람이 아니라 서버가 한 일이다 — 주체는 system.
			if err := store.OpLog().Record(ctx, content.Entry{ActorEmail: "system",
				Action: "backup.auto", TargetType: "system", TargetID: "backup", Summary: summary}); err != nil {
				log.Error("작업 로그 기록 실패", "action", "backup.auto", "err", err)
			}
		},
		// 마지막 자동 백업 — A-604 가 보이고(조용한 실패를 사람이 알아챈다), 재시작한 같은 날 다시 만들지 않는다.
		Done: func(s backup.Saved) {
			where := "local:" + s.Name
			if s.Where == "s3" {
				where = "s3:" + backup.RemotePrefix + s.Name
			}
			if err := store.PutSettings(ctx, map[string]string{
				admin.SettingBackupLastAt: s.Time.Format(time.RFC3339), admin.SettingBackupLastWhere: where,
			}); err != nil {
				log.Error("마지막 자동 백업 기록", "err", err)
			}
		},
	}
}

// mailFailureEntry is the operation-log row for a mail that never went out, or
// false when the failure is not worth a row.
//
// SMTP 가 비어 있어서 실패한 것은 남기지 않는다. 그 상태는 대시보드가 알리고,
// 남기면 공개 재설정·가입 요청마다 지울 수 없는 행이 하나씩 쌓여 외부에서 작업
// 로그를 채울 수 있다. 제목은 「대상」에 둔다: 요약은 자격증명 낱말 검사
// (content.Redacted)를 거치는데 「비밀번호 재설정」 제목이 걸려 요약 전체가
// 가려졌다. SMTP 응답에 그 낱말이 있으면(Gmail 535 「Password not accepted」)
// 요약은 여전히 가려진다 — 행과 대상은 남고, 원인은 A-205 시험 발송이 보인다.
func mailFailureEntry(to, subject string, err error) (content.Entry, bool) {
	if errors.Is(err, ErrMailNotConfigured) {
		return content.Entry{}, false
	}
	return content.Entry{ActorEmail: "system", Action: "mail.failed", TargetType: "mail",
		TargetID: subject, Summary: to + " 에 메일을 보내지 못했습니다 — " + truncate(err.Error(), 300)}, true
}

// smsFailureEntry is the op-log line for a login code that did not go out — 번호는 가리고 인증번호는 넣지 않는다.
// 설정이 비어 있는 것은 남기지 않는다(부팅 경고와 A-215 가 말한다) — 메일과 같다.
func smsFailureEntry(phone string, err error) (content.Entry, bool) {
	if errors.Is(err, sms.ErrNotConfigured) {
		return content.Entry{}, false
	}
	return content.Entry{ActorEmail: "system", Action: "sms.failed", TargetType: "sms", TargetID: sms.Mask(phone),
		Summary: "인증번호 문자를 보내지 못했습니다 — " + truncate(err.Error(), 300)}, true
}

// smsSender picks how login codes go out: the site's own function, or SENS with the A-215 settings read
// at send time — 저장하면 다음 문자부터 바로 쓴다.
func smsSender(custom func(context.Context, string, string) error,
	settings func(context.Context, ...string) (map[string]string, error),
) func(context.Context, string, string) error {
	if custom != nil {
		return custom
	}
	return func(ctx context.Context, to, text string) error {
		kv, err := settings(ctx, admin.SMSSettingKeys...)
		if err != nil {
			return fmt.Errorf("문자 설정을 읽지 못했다: %w", err)
		}
		return admin.SENSFrom(kv).Send(ctx, to, text)
	}
}

func truncate(s string, n int) string {
	if r := []rune(s); len(r) > n {
		return string(r[:n]) + "…"
	}
	return s
}

// atoiOr parses a setting that must be a number, falling back when it is not.
//
// 설정 값은 사람이 A-512 에서 입력한다. 숫자가 아니면 0 으로 두고 넘어가는
// 이유는, 여기서 오류를 내면 배송비 설정 오타 하나가 상점 전체를 500 으로
// 만들기 때문이다. 검증은 저장하는 화면의 몫이다.
func atoiOr(s string, fallback int) int {
	n, err := strconv.Atoi(s)
	if err != nil {
		return fallback
	}
	return n
}
