// Package install serves the browser-based setup wizard.
//
// The install tree and the operating tree are separate route trees. This
// package is mounted only while the site is uninstalled; once Complete
// succeeds the caller swaps in the operating handler and this tree is gone.
package install

import (
	"context"
	"embed"
	"errors"
	"fmt"
	"html/template"
	"log/slog"
	"net"
	"net/http"
	"net/mail"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/jackc/pgx/v5/stdlib"
	"golang.org/x/crypto/bcrypt"

	"github.com/emirue/ondolith/internal/config"
	"github.com/emirue/ondolith/internal/httpsec"
	"github.com/emirue/ondolith/internal/install/installq"
	"github.com/emirue/ondolith/internal/migrations"
	"github.com/emirue/ondolith/internal/secretbox"
)

//go:embed templates/*.html
var templatesFS embed.FS

// minPasswordLen is the floor for the administrator password. Deliberately
// modest: this is a self-hosted product and a wizard that rejects the
// operator's password three times gets a weaker password, not a stronger one.
const minPasswordLen = 10

// defaultAdminName is what the admin is called in public when the installer
// left the name blank. Anything is better than the address they log in with.
const defaultAdminName = "관리자"

// connectTimeout bounds the database connection attempt so a wrong host does
// not hang the wizard.
const connectTimeout = 10 * time.Second

type handler struct {
	configPath  string
	log         *slog.Logger
	onInstalled func(*config.Config) error
	tmpl        *template.Template

	mu   sync.Mutex
	done bool
}

// New returns the install-mode route tree. onInstalled is called with the
// freshly written config once the database is ready; it is responsible for
// bringing up the operating tree.
func New(configPath string, log *slog.Logger, onInstalled func(*config.Config) error) (http.Handler, error) {
	tmpl, err := template.ParseFS(templatesFS, "templates/*.html")
	if err != nil {
		return nil, err
	}
	h := &handler{configPath: configPath, log: log, onInstalled: onInstalled, tmpl: tmpl}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /install", h.show)
	mux.HandleFunc("POST /install", h.submit)
	// Everything else: there is no site yet, so there is nowhere else to go.
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/install", http.StatusSeeOther)
	})

	// Even the installer gets CSRF protection: without it a page the operator
	// happens to be visiting could POST this form and claim the site.
	return httpsec.Headers(http.NewCrossOriginProtection().Handler(mux)), nil
}

// sslModes are libpq's sslmode values, in increasing order of strictness.
var sslModes = []string{"disable", "allow", "prefer", "require", "verify-ca", "verify-full"}

// form holds the wizard's input. Passwords are never echoed back.
type form struct {
	DBHost     string
	DBPort     string
	DBUser     string
	DBPassword string
	DBName     string
	DBSSLMode  string
	SiteName   string
	SiteType   string // "cms" 또는 "shop" (FR-710)
	AdminEmail string
	AdminName  string
	AdminPW    string
	AdminPW2   string

	Error string
}

// displayName is the name shown wherever the admin writes something public —
// a post, a comment.
//
// **이메일을 쓰지 않는다.** 여기에 이메일을 넣으면 게시판·댓글에 관리자 주소가
// 그대로 걸리고, 방문자 누구나 그것을 읽는다. 로그인 실패 응답이 계정의 존재를
// 감추는 것(FR-201)도 같이 무의미해진다 — 목록 한 줄이 이미 알려 준 뒤다.
func (f *form) displayName() string {
	if f.AdminName != "" {
		return f.AdminName
	}
	return defaultAdminName
}

// SSLModes is called from the template to render the sslmode <select>.
func (*form) SSLModes() []string { return sslModes }

func (h *handler) show(w http.ResponseWriter, r *http.Request) {
	h.render(w, http.StatusOK, &form{
		DBHost:    "127.0.0.1",
		DBPort:    "5432",
		DBName:    "ondolith",
		DBSSLMode: "disable",
		SiteType:  "cms",
	})
}

func (h *handler) render(w http.ResponseWriter, code int, f *form) {
	f.AdminPW, f.AdminPW2, f.DBPassword = "", "", ""
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(code)
	if err := h.tmpl.ExecuteTemplate(w, "install.html", f); err != nil {
		h.log.Error("설치 화면 렌더링 실패", "err", err)
	}
}

func (h *handler) submit(w http.ResponseWriter, r *http.Request) {
	if err := r.ParseForm(); err != nil {
		http.Error(w, "잘못된 요청입니다.", http.StatusBadRequest)
		return
	}
	f := &form{
		DBHost:     strings.TrimSpace(r.PostFormValue("db_host")),
		DBPort:     strings.TrimSpace(r.PostFormValue("db_port")),
		DBUser:     strings.TrimSpace(r.PostFormValue("db_user")),
		DBPassword: r.PostFormValue("db_password"),
		DBName:     strings.TrimSpace(r.PostFormValue("db_name")),
		DBSSLMode:  strings.TrimSpace(r.PostFormValue("db_sslmode")),
		SiteName:   strings.TrimSpace(r.PostFormValue("site_name")),
		SiteType:   siteTypeOrDefault(r.PostFormValue("site_type")),
		AdminEmail: strings.ToLower(strings.TrimSpace(r.PostFormValue("admin_email"))),
		AdminName:  strings.TrimSpace(r.PostFormValue("admin_name")),
		AdminPW:    r.PostFormValue("admin_password"),
		AdminPW2:   r.PostFormValue("admin_password_confirm"),
	}

	if err := f.validate(); err != nil {
		f.Error = err.Error()
		h.render(w, http.StatusBadRequest, f)
		return
	}

	// One installation at a time, and only one ever.
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.done {
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}

	secretKey, err := secretbox.NewKey()
	if err != nil {
		f.Error = fmt.Sprintf("봉인 키를 만들지 못했습니다: %v", err)
		h.render(w, http.StatusInternalServerError, f)
		return
	}
	cfg := &config.Config{
		DatabaseURL:   f.dsn(),
		SiteName:      f.SiteName,
		InstalledAt:   time.Now().UTC(),
		SecureCookies: requestIsHTTPS(r),
		SiteURL:       requestOrigin(r),
		SecretKey:     secretKey,
	}

	if err := h.provision(r.Context(), cfg, f); err != nil {
		// The operator is the only audience here and they are the one who can
		// fix a bad host or a missing database, so show them the real error.
		f.Error = err.Error()
		h.render(w, http.StatusBadRequest, f)
		return
	}

	if err := config.Save(h.configPath, cfg); err != nil {
		f.Error = fmt.Sprintf("설정 파일을 저장하지 못했습니다: %v", err)
		h.render(w, http.StatusInternalServerError, f)
		return
	}
	// **설정 파일이 써진 순간이 설치다** (D20). 여기서 닫는다 — 아래 운영 모드
	// 전환이 실패해도 DSN 과 관리자는 이미 있으므로, 이 문을 열어 두면 포트에
	// 닿는 누구나 자기 DSN·관리자로 다시 제출해 설정을 덮어쓰고, 다음 재시작이
	// 그 사람의 DB 로 부팅한다. 전환 실패는 재설치가 아니라 재시작으로 푼다.
	h.done = true

	if err := h.onInstalled(cfg); err != nil {
		f.Error = fmt.Sprintf("운영 모드 전환에 실패했습니다: %v — 설치는 끝났습니다. 서버를 재시작하세요.", err)
		h.render(w, http.StatusInternalServerError, f)
		return
	}

	h.log.Info("설치 완료", "site", cfg.SiteName, "admin", f.AdminEmail)
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

// provision connects to the database, applies migrations and creates the
// first administrator. It leaves nothing behind on failure except whatever
// migrations already committed, which are re-runnable.
func (h *handler) provision(ctx context.Context, cfg *config.Config, f *form) error {
	ctx, cancel := context.WithTimeout(ctx, connectTimeout)
	defer cancel()

	pool, err := pgxpool.New(ctx, cfg.DatabaseURL)
	if err != nil {
		return fmt.Errorf("데이터베이스 접속 설정이 올바르지 않습니다: %w", err)
	}
	defer pool.Close()

	if err := pool.Ping(ctx); err != nil {
		return fmt.Errorf("데이터베이스에 연결할 수 없습니다: %w", err)
	}

	db := stdlib.OpenDBFromPool(pool)
	defer db.Close()
	if err := migrations.Run(ctx, db); err != nil {
		return fmt.Errorf("마이그레이션에 실패했습니다: %w", err)
	}

	hash, err := bcrypt.GenerateFromPassword([]byte(f.AdminPW), bcrypt.DefaultCost)
	if err != nil {
		return fmt.Errorf("비밀번호를 처리하지 못했습니다: %w", err)
	}

	// **계정과 역할을 한 문장에서 만든다.**
	//
	// 관리자로 만드는 것은 `user_roles` 행이다. 권한은 역할이 정하고 (D15),
	// 그 밖의 어떤 컬럼도 판정에 쓰이지 않는다 — Phase 0 의 `is_admin` 은
	// 00020 이 지웠다 (W2-01).
	//
	// 00003 의 백필(`WHERE u.is_admin`)은 **마이그레이션 시점에 한 번** 도는데
	// 설치는 마이그레이션을 먼저 돌리고 계정을 나중에 만든다 — 그 순서 때문에
	// 백필은 늘 빈 테이블을 보고, 새로 설치한 사이트의 유일한 관리자는 역할이
	// 없는 채로 남아 `/admin` 에서 「권한이 없습니다」를 본다. 되돌릴 화면이
	// 관리자 화면 안에 있으므로 그 사이트는 손댈 방법이 없다. 그래서 설치가
	// 역할을 **직접** 부여한다.
	//
	// CTE 로 묶는 이유: 계정만 만들고 역할 부여에서 실패하면 정확히 위의 잠긴
	// 상태가 되고, 재설치는 「이미 계정이 존재한다」로 거부된다. 둘은 함께
	// 성립하거나 함께 없어야 한다.
	// 문장 자체는 queries/install.sql 에 있다 (D22 6절).
	//
	// 기본 설정은 계정보다 먼저 넣는다. 계정을 만든 뒤 실패하면 재설치가 「이미
	// 계정이 존재한다」로 막혀 그 사이트는 인증 꺼짐으로 굳는다 (FR-214). 질의가
	// 회원이 없는 DB 에만 넣으므로, 운영 중인 DB 에 재설치해도 설정은 그대로다.
	q := installq.New(pool)
	if err := q.SeedDefaultSettings(ctx, f.SiteType); err != nil {
		return fmt.Errorf("기본 설정을 넣지 못했습니다: %w", err)
	}
	n, err := q.CreateFirstAdmin(ctx, installq.CreateFirstAdminParams{
		Email: f.AdminEmail, PasswordHash: string(hash), DisplayName: f.displayName()})
	if err != nil {
		return fmt.Errorf("관리자 계정을 만들지 못했습니다: %w", err)
	}
	if n == 0 {
		return fmt.Errorf("이미 %s 계정이 존재하는 데이터베이스입니다. 빈 데이터베이스를 사용하거나 다른 이메일을 입력하세요", f.AdminEmail)
	}
	return nil
}

// siteTypeOrDefault is the wizard's 사이트 종류: 칸이 없는 요청(옛 스크립트·자동화)은 예전처럼 cms 다.
// 모르는 값은 그대로 넘겨 validate 가 거부한다.
func siteTypeOrDefault(v string) string {
	if v = strings.TrimSpace(v); v != "" {
		return v
	}
	return "cms"
}

func (f *form) validate() error {
	switch {
	case f.DBHost == "":
		return errors.New("데이터베이스 호스트를 입력하세요.")
	case f.DBUser == "":
		return errors.New("데이터베이스 사용자를 입력하세요.")
	case f.DBName == "":
		return errors.New("데이터베이스 이름을 입력하세요.")
	case f.SiteName == "":
		return errors.New("사이트 이름을 입력하세요.")
	case f.SiteType != "cms" && f.SiteType != "shop":
		return errors.New("사이트 종류 값이 올바르지 않습니다.")
	}

	port, err := strconv.Atoi(f.DBPort)
	if err != nil || port < 1 || port > 65535 {
		return errors.New("포트는 1에서 65535 사이의 숫자여야 합니다.")
	}

	if !slices.Contains(sslModes, f.DBSSLMode) {
		return errors.New("SSL 모드 값이 올바르지 않습니다.")
	}

	if _, err := mail.ParseAddress(f.AdminEmail); err != nil {
		return errors.New("관리자 이메일 형식이 올바르지 않습니다.")
	}
	// **표시 이름에 이메일을 받지 않는다** (NFR-212). 기본값만 고쳐서는 절반이다 —
	// 칸을 열어 두면 운영자는 주소를 붙여넣고, 그 값이 글·댓글 작성자 줄에 그대로
	// 걸린다. 안내 문구는 막지 못한다.
	if strings.Contains(f.AdminName, "@") {
		return errors.New("표시 이름에 이메일을 쓰지 마세요. 글·댓글에 그대로 보입니다.")
	}
	if len([]rune(f.AdminPW)) < minPasswordLen {
		return fmt.Errorf("관리자 비밀번호는 %d자 이상이어야 합니다.", minPasswordLen)
	}
	if f.AdminPW != f.AdminPW2 {
		return errors.New("관리자 비밀번호가 서로 다릅니다.")
	}
	return nil
}

// dsn builds the connection URL through net/url so that passwords containing
// ':', '@' or '/' survive.
func (f *form) dsn() string {
	u := &url.URL{
		Scheme: "postgres",
		User:   url.UserPassword(f.DBUser, f.DBPassword),
		Host:   net.JoinHostPort(f.DBHost, f.DBPort),
		Path:   "/" + f.DBName,
	}
	q := u.Query()
	q.Set("sslmode", f.DBSSLMode)
	u.RawQuery = q.Encode()
	return u.String()
}

// requestIsHTTPS decides the Secure cookie flag. X-Forwarded-Proto is only
// meaningful behind a trusted reverse proxy; getting it wrong writes a wrong
// value into the config, which the operator can edit. It is not a trust
// boundary — nothing is authorised on the strength of this.
// requestOrigin is the scheme and host the operator reached the wizard with —
// the only Host header this program ever trusts (see config.SiteURL).
func requestOrigin(r *http.Request) string {
	scheme := "http"
	if requestIsHTTPS(r) {
		scheme = "https"
	}
	return scheme + "://" + r.Host
}

func requestIsHTTPS(r *http.Request) bool {
	if r.TLS != nil {
		return true
	}
	return strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https")
}
