package admin

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/emirue/ondolith/internal/apikeys"
	"github.com/emirue/ondolith/internal/auth"
	"github.com/emirue/ondolith/internal/commerce"
	"github.com/emirue/ondolith/internal/content"
	"github.com/emirue/ondolith/internal/theme"
)

// Caller is what a handler needs to know about the request's actor. The app
// package supplies it; keeping it an interface here means admin does not import
// app and the two can be tested apart.
type Caller interface {
	Can(perm string) bool
	// CanOn answers for a board-scoped permission (D15 2.4). A moderator of one
	// board is not a moderator of the next.
	CanOn(perm string, board auth.BoardID) bool
	// CanOnScreen answers for a theme screen (D41 4절) — 화면 하나를 맡은 역할은
	// 다른 화면을 열지 못한다.
	CanOnScreen(perm, screen string) bool
	UserID() string
	// Email is the audit snapshot: the log keeps it even after the account is
	// deleted (D30 operation_logs).
	Email() string
	IsSuperuser() bool
	NeedsReauth() bool
	// ConfirmReauth checks the password typed into the destructive screen's
	// own form and, on success, re-stamps the window (D15 5.3-1).
	//
	// **이것이 없으면 재인증 안내는 장식이다.** 화면은 비밀번호 칸을 그리는데
	// 읽는 곳이 없으면, 15분이 지난 운영자는 로그아웃했다 들어오기 전에는
	// 환불을 영원히 할 수 없다.
	ConfirmReauth(password string) bool
	// Notify 는 돌아갈 화면(to)에 한 번 보일 성공 알림을 싣는다 (FR-724). 처리기는 직접
	// 부르지 않고 d.done 을 거친다.
	Notify(to, msg string)
}

// reauthOK is the one shape every destructive handler uses: 창이 살아 있거나,
// 이 요청의 비밀번호로 되살렸거나.
func reauthOK(c Caller, r *http.Request) bool {
	return !c.NeedsReauth() || c.ConfirmReauth(r.PostFormValue("password"))
}

// Deps are the collaborators the admin screens use.
type Deps struct {
	Content *content.Store
	Auth    *auth.Store
	Caller  func(*http.Request) Caller
	Render  func(w http.ResponseWriter, r *http.Request, name string, code int, data any)
	// Version and Migrations feed A-602. They are values rather than a
	// database read so that the system screen works even when the database is
	// the thing that is unwell.
	Version string
	// SiteVersion is the site binary's build (D42 12절), "" in the core's own.
	SiteVersion string
	Migrations  func(context.Context) (applied []string, pending int, err error)
	// ThemeFallback is why boot served the built-in theme instead of the active one
	// (FR-313), or "" — A-602 shows it. nil reads as "".
	ThemeFallback func() string
	// ValidateTheme checks a candidate theme directory before A-202 switches to
	// it, returning a warning for a check it could not make. Injected so admin
	// does not import theme.
	ValidateTheme func(name string) (warn string, err error)
	// OnThemeChange is called after A-202 records a new active theme, so the
	// renderer can pick it up without a restart (FR-303). Injected because admin
	// does not import theme.
	OnThemeChange func(name string)
	// Rebuild reassembles the operating tree and swaps it in (D20 모듈 게이팅).
	// A-201 calls it after saving an assembly-time key — 사이트 유형(FR-710),
	// 관리자 배색 — so the change lands without a restart. nil 이면 재시작이
	// 필요하다는 뜻이고, 핸들러는 그것을 로그에 남긴다.
	Rebuild func() error
	// Attachments is A-309's store. Injected because the upload directory is
	// configuration (NFR-304) and admin must not resolve it.
	// Commerce is the Phase 3 store. nil 이면 커머스 화면이 등록되지 않은
	// 것이고 (FR-710), 그 라우트는 애초에 트리에 없다.
	Commerce    *commerce.Store
	Attachments *content.Attachments
	// Media 는 에디터로 올린 본문 사진이다 (A-310, FR-514).
	Media *content.MediaStore
	// Images 는 A-502 의 상품 이미지 저장소다. Attachments 와 같은 이유로
	// 주입한다 — 업로드 디렉터리는 설정이다 (NFR-304).
	Images *commerce.Images
	// OpLog records D15 7절's audit entries. Injected so admin does not decide
	// where the trail lives.
	OpLog *content.OpLog
	// Logger surfaces a failed audit write. An audit trail that silently stops
	// recording is worse than one that is missing — the gap reads as "nothing
	// happened".
	Logger *slog.Logger
	// InstallTheme unpacks an uploaded theme zip (A-203). Injected so admin does
	// not import theme, and so the upload root stays configuration (NFR-304).
	// replace 는 같은 이름의 테마를 덮어쓸지다. 활성 테마면 A-203 이 409 로
	// 거부하므로 여기까지 오지 않는다 (OPEN-42 결정).
	InstallTheme func(name string, r io.ReaderAt, size int64, replace bool) error
	// InstalledThemes lists what A-203 put in the theme directory (A-202 이 나열한다).
	InstalledThemes func() ([]string, error)
	// BoardSkins lists the board skins the built-in theme carries (A-305 의 선택칸, theme.Loader.BoardSkins).
	BoardSkins func() []string
	// ThemeScreens is the active theme's admin.json screens (D41, theme.Loader.AdminScreens).
	// 테마는 실행 중에 바뀌므로(A-202) 값이 아니라 함수다.
	ThemeScreens func() []theme.Screen
	// Gateway 는 A-508 이 PG 에 실제 상태를 물을 때 쓴다. nil 이면 대사가
	// 우리 기록만 보여준다 — 조회 없이 「일치」로 그리지 않는다.
	Gateway func() commerce.Gateway
	// BaseURL 은 A-206 이 **표시만** 하는 콜백 주소를 만드는 데 쓴다.
	// 요청에서 만든다 — 설정으로 두면 관리자가 그 값을 바꿔 인가 코드를
	// 다른 곳으로 돌릴 수 있고, 그것이 D19 A-206 이 콜백 URL 을 받지 않기로
	// 한 이유다.
	BaseURL func(*http.Request) string
	// SendReset delivers a forced-reset link (A-402). Injected and fire-and-
	// forget: mail delivery must not decide whether an account operation
	// succeeded, and the raw token is never logged or rendered.
	SendReset func(email, token string)
	// SendMailTest sends A-205's test mail with the saved SMTP settings and
	// waits for the answer — unlike SendReset, the point is to see the result.
	// The address is always the signed-in administrator's (D13); the subject and
	// body are the operator's or mailTestSubject·mailTestBody.
	SendMailTest func(ctx context.Context, to, subject, body string) error
	// Limiter and Limits carry D15 4.3-2's thresholds into the screens that
	// have one (A-205 test send: per account, 5 an hour).
	Limiter *auth.Limiter
	Limits  auth.Limits
	// DumpDB writes `pg_dump --format=custom` of the site database, and UploadDir is
	// the upload folder — together they are A-604's backup (FR-713).
	DumpDB    func(ctx context.Context, w io.Writer) error
	UploadDir string
	// BackupDir holds the automatic backups A-604 lists and hands out (FR-715).
	BackupDir string
	// APIKeys and SiteAPI are A-213's (D42 6절): the app keys, and this binary's site API as
	// "METHOD /api/site/…" lines — 확장이 없는 실행 파일이면 비어 있다.
	APIKeys *apikeys.Store
	SiteAPI []string
	// SMSPhoneLogin, SMSCustom and SendSMSTest are A-215's (D42 9절): whether this binary has phone login,
	// whether the site brought its own sender (then SENS is unused), and a send with the saved settings.
	SMSPhoneLogin bool
	SMSCustom     bool
	SendSMSTest   func(ctx context.Context, to, text string) error
	// SecureCookies is config.SecureCookies — A-604 가 내려받기 시작을 알리는 쿠키도 세션 쿠키와 같은 Secure 를 단다 (FR-727).
	SecureCookies bool
	// Files is where uploads live (FR-717) — A-210 「옮기기」가 쓴다.
	Files *content.Files
	// CheckStorage is A-210's 연결 확인 against the given settings: a probe
	// object written, read and deleted. code is the service's error code when it
	// answered with a refusal, "" when it never answered. Injected so admin does
	// not import the SDK.
	CheckStorage func(ctx context.Context, settings map[string]string) (code string, err error)
}

// actionLabels names operation-log actions for A-603. 코드(<자원>.<동사>)를 그대로
// 보이면 운영자가 「settings.update」가 무엇인지 따로 알아야 했다. 이름표에 없는 새
// 동작은 화면이 코드 그대로 보인다.
var actionLabels = map[string]string{
	"settings.update": "설정 변경", "backup.download": "백업 내려받기", "backup.settings": "자동 백업 설정",
	"backup.auto": "자동 백업", "mail.failed": "메일 발송 실패", "theme.upload": "테마 업로드",
	"board.manage": "게시판 관리", "post.moderate": "글 관리", "comment.moderate": "댓글 관리",
	"user.create": "사용자 생성", "user.update": "사용자 변경", "user.delete": "사용자 삭제",
	"user.reset_password": "재설정 강제", "role.manage": "역할 권한", "role.assign": "역할 부여",
	"product.manage": "상품 관리", "category.create": "카테고리 생성", "category.update": "카테고리 변경",
	"category.reparent": "카테고리 이동", "category.delete": "카테고리 삭제",
	"order.update": "주문 변경", "order.transition": "주문 상태 변경", "order.shipment": "송장 입력",
	"order.refund": "환불", "return.pickup": "반품 수거", "return.settle": "반품 환불 확정",
	"return.reject": "반품 거부", "return.exchange": "교환 처리", "payment.reconcile": "결제 대사",
	"theme.edit_content": "테마 화면 편집",
}

// require is the per-handler permission check.
//
// Every screen calls it even though the tree gate already ran: the gate saw
// `/admin/...` and nothing else, so it cannot know that THIS request is a page
// delete rather than a page list (D15 4.2). "The middleware already checked" is
// the sentence that precedes the hole.
func (d *Deps) require(w http.ResponseWriter, r *http.Request, perm string) (Caller, bool) {
	c := d.Caller(r)
	if !c.Can(perm) {
		d.forbid(w, r)
		return nil, false
	}
	return c, true
}

// isCreate reports whether this request is the "make a new one" form.
//
// **만들기 화면은 자기 주소를 갖는다** (`/admin/pages/new`), 그래서 `{id}` 는
// 비어 있다. 옛 주소(`/admin/pages/{id}` 에 `new`)로 오는 요청도 같은 뜻으로
// 받는다 — 판정이 흩어져 있으면 다섯째 화면이 그것을 잊는다.
func isCreate(id string) bool { return id == "" || id == "new" }

// fail writes the response a store error deserves and reports whether the
// handler must stop. A nil error writes nothing and returns false, so the
// call reads as the `if err != nil` it replaces:
//
//	order, err := d.Commerce.OrderByNo(ctx, no)
//	if d.fail(w, r, err) {
//		return
//	}
//
// **"없다"는 404 다.** 없는 id 를 물어본 것은 서버 잘못이 아니고, 500 으로
// 답하면 정상적인 오탈자가 로그에서 장애와 구별되지 않는다.
//
// 그 밖의 모든 것은 500 에 **한 문장**이다. 스토어가 만든 문구는 브라우저에
// 닿지 않는다 — 제약 이름·컬럼명·SQL 조각이 그대로 새는 경로가 여기다
// (D14 2절). 원인은 로그가 받는다.
//
// 도메인 오류(ErrOutOfStock 같은 것)는 화면마다 문구와 코드가 다르므로 여기서
// 다루지 않는다. 호출자가 먼저 걸러내고, 남은 것만 넘긴다.
func (d *Deps) fail(w http.ResponseWriter, r *http.Request, err error) bool {
	switch {
	case err == nil:
		return false
	case errors.Is(err, commerce.ErrNotFound),
		errors.Is(err, content.ErrNotFound),
		errors.Is(err, auth.ErrNoUser):
		d.refuse(w, r, http.StatusNotFound, "찾을 수 없습니다.")
	default:
		d.serverError(w, r, err)
	}
	return true
}

// ---- A-201 사이트 설정 -------------------------------------------------------

// siteSettingKeys is what A-201 owns. Listing them is what keeps one screen
// from writing another screen's keys: there is no generic settings editor
// (D30 settings).
var siteSettingKeys = append([]string{
	"site.name", "site.dev_mode", "site.type",
	"auth.email_verification_required",
	// 회원가입을 닫는다 (FR-217). 빈 값이 「받음」이라 이 키가 없던 사이트는 지금처럼 열려 있다.
	"auth.signup_closed",
	// 관리자 콘솔 배색. **부팅 때 읽던 값인데 그것을 저장하는 화면이 없었다** —
	// 다섯 방향이 스타일시트에 있는데 고를 방법이 없었다.
	"admin.theme",
	// 관리자 메뉴 숨김 (FR-720). 체크박스 여러 개라 SettingsSave 가 따로 읽는다 (HiddenNavValue).
	hiddenMenusKey,
	// 공개 폼 스팸 방지 (FR-216). 둘 다 있어야 켜진다. 비밀키는 봉인되고 다시 보이지 않는다.
	"turnstile.site_key", "turnstile.secret_key",
	// 기본 설명·대표 이미지·GA4 는 「검색 노출」(A-211, seoSettingKeys)에 있다.
	// 지도 키 (FR-716) — mapKeyNames 와 같은 목록이다.
	"map.naver_key", "map.kakao_key", "map.google_key", "map.google_map_id",
	// 사업자 정보 아홉 칸(표시 의무 여덟 + 업무시간)이 뒤에 붙는다 (FR-711). 쇼핑몰에서만 열리던 화면에 있었는데,
	// 회사 홈페이지(cms)도 푸터에 싣는다.
}, commerce.BusinessKeys...)

const hiddenMenusKey = "admin.hidden_menus"

// mapKeyNames are the map providers' browser keys (FR-716): 네이버 ncpKeyId, 카카오
// JavaScript 키, 구글 API 키와 Map ID. **공개값이다** — 페이지에 실려 SDK 를 부르고, 각
// 콘솔에 등록한 도메인에서만 동작한다. 그래서 봉인하지 않지만 `<script>` 의 속성이 되므로
// mapKey 모양만 받는다.
var mapKeyNames = []string{"map.naver_key", "map.kakao_key", "map.google_key", "map.google_map_id"}

var mapKey = regexp.MustCompile(`^[A-Za-z0-9_-]{0,100}$`)

// adminThemes 는 admin.css 가 아는 배색이다 (`data-admin-theme="1a"` … `1e`).
//
// **빈 값이 곧 기본(1b)이다.** 여기에 "1b" 를 채워 넣으면 「고르지 않았다」와
// 「1b 를 골랐다」가 같은 모양이 되고, admin.css 의 `:root:not([data-admin-theme])`
// 다크 블록이 영원히 매치되지 않는다 — 그렇게 스무 줄짜리 다크 콘솔이 한 번
// 죽은 적이 있다 (app.defaultAdminTheme 주석).
var adminThemes = map[string]bool{"": true, "1a": true, "1b": true, "1c": true, "1d": true, "1e": true}

func (d *Deps) SettingsForm(w http.ResponseWriter, r *http.Request) {
	if _, ok := d.require(w, r, "settings.update"); !ok {
		return
	}
	// renderSettings 를 거친다 — Turnstile 비밀키는 「저장됐는지」 만 나간다.
	d.renderSite(w, r, http.StatusOK, "")
}

func changed(kv, prev map[string]string, key string) bool {
	v, ok := kv[key]
	return ok && v != prev[key]
}

func (d *Deps) SettingsSave(w http.ResponseWriter, r *http.Request) {
	c, ok := d.require(w, r, "settings.update")
	if !ok {
		return
	}
	if err := r.ParseForm(); err != nil {
		d.refuse(w, r, http.StatusBadRequest, "잘못된 요청입니다.")
		return
	}
	kv := map[string]string{}
	for _, k := range siteSettingKeys {
		if v := r.PostFormValue(k); v != "" || r.PostForm.Has(k) {
			kv[k] = v
		}
	}
	// Turnstile 비밀키 빈 칸은 그대로 둔다. 끄려면 사이트 키를 비운다.
	dropBlankSecrets(kv)
	// D19 A-201 의 길이·형식. 사이트 이름은 P-001 의 site_name 과 같은 상한이다.
	if v, ok := kv["site.name"]; ok && (strings.TrimSpace(v) == "" || utf8.RuneCountInString(v) > 100) {
		d.renderSite(w, r,
			http.StatusUnprocessableEntity, "사이트 이름은 1~100자입니다.")
		return
	}
	// 사업자 정보는 비워도 저장한다 — 필수가 아니다. 쇼핑몰의 빈 항목은 경고다 (FR-711).
	for _, k := range commerce.BusinessKeys {
		if v, ok := kv[k]; ok {
			kv[k] = strings.TrimSpace(v)
			if utf8.RuneCountInString(kv[k]) > 200 {
				d.renderSite(w, r,
					http.StatusUnprocessableEntity, "사업자 정보는 항목마다 200자 이내입니다.")
				return
			}
		}
	}
	for _, k := range mapKeyNames {
		if v, ok := kv[k]; ok {
			kv[k] = strings.TrimSpace(v)
			if !mapKey.MatchString(kv[k]) {
				d.renderSite(w, r,
					http.StatusUnprocessableEntity, "지도 키는 영문·숫자·-·_ 로 100자 이내입니다.")
				return
			}
		}
	}
	for _, k := range []string{"turnstile.site_key", "turnstile.secret_key"} {
		if len(kv[k]) > 200 {
			d.renderSite(w, r,
				http.StatusUnprocessableEntity, "Turnstile 키가 너무 깁니다 (200자 이내).")
			return
		}
	}
	// FR-710: the site type is a closed vocabulary. An unknown value would
	// leave the router assembling a tree nobody described.
	if t, ok := kv["site.type"]; ok && t != "cms" && t != "shop" {
		d.renderSite(w, r,
			http.StatusUnprocessableEntity, "사이트 유형은 cms 또는 shop 이어야 합니다.")
		return
	}
	// 배색도 닫힌 어휘다. 모르는 값을 저장하면 `data-admin-theme` 에 그대로
	// 찍히고, admin.css 의 어느 블록과도 매치되지 않아 콘솔이 기본으로 보인다 —
	// 저장은 됐는데 아무 일도 안 일어나는 상태다.
	if t, ok := kv["admin.theme"]; ok && !adminThemes[t] {
		d.renderSite(w, r,
			http.StatusUnprocessableEntity, "관리자 배색은 1a~1e 중 하나여야 합니다.")
		return
	}
	// 비밀이 아닌 키 전부의 이전 값 — 무엇이 바뀌었는지 작업 로그가 적는다.
	var plain []string
	for _, k := range siteSettingKeys {
		if !content.IsSecretSetting(k) {
			plain = append(plain, k)
		}
	}
	prev, err := d.Content.Settings(r.Context(), plain...)
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	// 관리자 메뉴 숨김 (FR-720). 위 루프는 첫 값(빈 hidden input)만 읽으므로 전부 다시 읽는다.
	// 칸이 없는 부분 POST 는 kv 에 없어 그대로 남는다.
	if r.PostForm.Has(hiddenMenusKey) {
		v, err := HiddenNavValue(r.PostForm[hiddenMenusKey], prev[hiddenMenusKey], prev["site.type"] == "shop")
		if err != nil {
			d.renderSite(w, r, http.StatusUnprocessableEntity,
				"숨길 수 없는 메뉴입니다. 대시보드·사이트 설정·약관·결제 설정·역할·권한은 늘 보입니다.")
			return
		}
		kv[hiddenMenusKey] = v
	}
	typeChanged := changed(kv, prev, "site.type")
	if typeChanged {
		// 결제 경로를 닫는 전환은 미완결 주문이 있으면 거부한다 (D13 전환
		// 규칙, D19 A-201 409) — 구매자를 결제 중간에 가두지 않는다.
		// ponytail: 세는 것과 교체 사이에 P-406 이 끼어들 수 있다. D19 의
		// FOR UPDATE/FOR SHARE 잠금 쌍은 아직 없다 (D85 GAP-10).
		if kv["site.type"] == "cms" && d.Commerce != nil {
			n, err := d.Commerce.OpenOrders(r.Context())
			if err != nil {
				d.serverError(w, r, err)
				return
			}
			if n > 0 {
				d.log(r, c, "settings.update", "settings", "site.type",
					"사이트 유형 전환 거부: 미완결 주문 "+strconv.Itoa(n)+"건")
				d.renderSite(w, r, http.StatusConflict,
					"완결되지 않은 주문이 "+strconv.Itoa(n)+"건 있습니다. 완결 후 다시 시도하세요.")
				return
			}
		}
		// 파괴적 전환이다 (D15 SC-5 4항, D19 A-201 거부 조건).
		if !reauthOK(c, r) {
			d.renderSite(w, r,
				http.StatusForbidden, "비밀번호를 다시 입력하세요.")
			return
		}
	}
	if err := d.Content.PutSettings(r.Context(), kv); err != nil {
		d.serverError(w, r, err)
		return
	}
	if typeChanged {
		d.log(r, c, "settings.update", "settings", "site.type",
			"사이트 유형 "+prev["site.type"]+" → "+kv["site.type"])
	}
	// 자격증명 변경은 작업 로그 대상이다 (D15 7절). 값은 남기지 않는다.
	if changed(kv, prev, "turnstile.site_key") || kv["turnstile.secret_key"] != "" {
		d.log(r, c, "settings.update", "settings", "turnstile", "스팸 방지(Turnstile) 키 변경")
	}
	// 나머지 저장도 남긴다 (D19 A-201). 바뀐 키 이름만 적는다.
	var names []string
	for _, k := range plain {
		if k == "site.type" || k == "turnstile.site_key" || k == hiddenMenusKey || !changed(kv, prev, k) {
			continue
		}
		names = append(names, k)
	}
	if len(names) > 0 {
		d.log(r, c, "settings.update", "settings", "site", "사이트 설정 변경: "+strings.Join(names, ", "))
	}
	// 숨김은 소유자 화면에서도 메뉴를 감추므로 무엇을 감췄는지까지 남긴다. 화면 ID 는 비밀이 아니다.
	if changed(kv, prev, hiddenMenusKey) {
		d.log(r, c, "settings.update", "settings", hiddenMenusKey,
			"관리자 메뉴 숨김: "+orNone(prev[hiddenMenusKey])+" → "+orNone(kv[hiddenMenusKey]))
	}
	d.done(w, r, c, "/admin/settings", "사이트 설정을 저장했습니다.")
	// 조립 때 읽는 키 — 사이트 유형(라우트), 관리자 배색·메뉴 숨김(렌더러), 개발 모드(템플릿 로더).
	if !typeChanged && !changed(kv, prev, "admin.theme") && !changed(kv, prev, hiddenMenusKey) &&
		!changed(kv, prev, "site.dev_mode") {
		return
	}
	// 조립 시점 키가 바뀌었다 — 운영 트리를 다시 조립해 원자 교체한다 (D20).
	// **응답을 먼저 쓴다.** 세션 커밋은 첫 WriteHeader 에서 옛 풀로 일어나고,
	// 교체는 옛 풀을 닫는다. 응답은 핸들러가 돌아갈 때 나가므로 사람은 다음
	// 요청부터 새 트리를 본다. 조립이 실패하면 교체하지 않는다 — 옛 트리가
	// 계속 서비스하고, 로그가 재시작하라고 말한다.
	if d.Rebuild == nil {
		if d.Logger != nil {
			d.Logger.Warn("운영 트리 재조립 장치가 없다 — 재시작해야 반영된다")
		}
		return
	}
	if err := d.Rebuild(); err != nil && d.Logger != nil {
		d.Logger.Error("운영 트리 재조립 실패 — 재시작하면 반영된다", "err", err)
	}
}

// ---- A-205 / A-206 자격증명 설정 ---------------------------------------------

// secretKeys never travel back to the browser. The value is written once and
// read only by the code that uses it (D19 A-205): re-displaying it turns every
// admin screen view into a credential disclosure, and "it is masked in the UI"
// is not the same as "it was never sent".
//
// 목록은 content.IsSecretSetting 하나다 — 봉인(at rest)과 비노출(화면)이 같은
// 이름들을 봐야 한다.
func isSecretKey(k string) bool { return content.IsSecretSetting(k) }

// dropBlankSecrets removes the secret settings a form left blank. 빈 비밀칸은
// 「그대로 두라」이지 「지우라」가 아니다 — 화면이 현재 값을 보여줄 수 없으므로 빈
// 칸이 정상 상태이고, 지우면 다른 항목을 고치러 온 관리자가 자격증명을 날린다.
func dropBlankSecrets(kv map[string]string) {
	for k, v := range kv {
		if isSecretKey(k) && v == "" {
			delete(kv, k)
		}
	}
}

// formSettings splits stored settings for a form: 비밀값은 설정됐는지만(saved),
// 나머지는 값(shown). 비밀값은 브라우저에 다시 가지 않는다.
func formSettings(kv map[string]string) (shown map[string]string, saved map[string]bool) {
	shown, saved = map[string]string{}, map[string]bool{}
	for k, v := range kv {
		if isSecretKey(k) {
			saved[k] = v != ""
			continue
		}
		shown[k] = v
	}
	return shown, saved
}

// unreadableWarning is what a settings screen says when a stored secret no
// longer opens (content.SettingsForForm). 그 칸은 「미설정」으로 그려지고, 운영자가
// 무엇을 해야 하는지는 이 줄이 말한다 (D60 「저장된 자격증명」).
func unreadableWarning(unreadable []string) string {
	if len(unreadable) == 0 {
		return ""
	}
	return "저장된 비밀값을 열 수 없습니다 — 설정 파일(ondolith.json)의 secret_key 가 바뀌었습니다. " +
		"「미설정」으로 보이는 비밀값 칸에 다시 입력해 저장하세요."
}

var mailSettingKeys = []string{
	"mail.smtp_host", "mail.smtp_port", "mail.smtp_user", "mail.smtp_password",
	"mail.tls_mode", "mail.from_address", "mail.from_name",
}

// renderSettings draws a settings screen — **정상 경로와 오류 경로가 같은
// 함수를 쓴다.**
//
// 앞 판은 갈라져 있었다: 정상 경로는 `Settings` 와 `SecretSaved` 를 넘기고
// 오류 경로는 `{"Error": …}` 만 넘겼는데, 화면은 `{{index .Settings "…"}}` 로
// 값을 그리므로 템플릿이 nil 맵을 색인하다 터졌다 — **검증에 걸릴 때마다
// 422 대신 500** 이 나갔다. 오류 경로는 정상 경로보다 훨씬 덜 지나가므로
// 이런 것이 오래 남는다. 한 함수로 두면 갈라질 자리가 없다.
//
// 비밀값은 **설정됐는지만** 나간다. 화면이 그 값을 보여 줄 수 없으므로 빈 칸이
// 정상 상태이고, 빈 칸을 저장으로 받으면 지워진다 (MailSettingsSave).
func (d *Deps) renderSettings(w http.ResponseWriter, r *http.Request,
	screen string, keys []string, code int, msg string,
) {
	d.renderSettingsNotice(w, r, screen, keys, code, msg, "")
}

// renderSettingsNotice is renderSettings with a success line as well.
func (d *Deps) renderSettingsNotice(w http.ResponseWriter, r *http.Request,
	screen string, keys []string, code int, msg, notice string,
) {
	d.renderSettingsData(w, r, screen, keys, code, msg, notice, nil)
}

// renderSettingsData is the shared body; more adds what one screen draws besides its keys.
func (d *Deps) renderSettingsData(w http.ResponseWriter, r *http.Request,
	screen string, keys []string, code int, msg, notice string,
	more func(kv map[string]string, data map[string]any),
) {
	kv, unreadable, err := d.Content.SettingsForForm(r.Context(), keys...)
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	shown, saved := formSettings(kv)
	data := map[string]any{"Settings": shown, "SecretSaved": saved,
		"Error": msg, "Notice": notice, "Warning": unreadableWarning(unreadable)}
	if more != nil {
		more(kv, data)
	}
	d.Render(w, r, screen, code, data)
}

// renderSite is A-201's form. 사업자 정보 칸의 이름과 순서를 함께 넘기고, 쇼핑몰인데 빈
// 항목이 있으면 대시보드와 같은 말로 알린다 (FR-711).
func (d *Deps) renderSite(w http.ResponseWriter, r *http.Request, code int, msg string) {
	d.renderSettingsData(w, r, "admin/settings.html", siteSettingKeys, code, msg, "",
		func(kv map[string]string, data map[string]any) {
			data["BusinessKeys"], data["BusinessLabels"] = commerce.BusinessKeys, commerce.BusinessLabels
			// 관리자 메뉴 숨김 (FR-720) — 지금 사이트 유형의 선택지와 숨긴 화면.
			data["HideChoices"] = HideChoices(kv["site.type"] == "shop")
			data["Hidden"] = ParseHiddenNav(kv[hiddenMenusKey])
			if bw := businessWarning(kv); bw != "" {
				data["Warning"] = strings.TrimSpace(data["Warning"].(string) + " " + bw)
			}
			// 개발 모드는 거부하지 않고 경고한다 (D19 A-201, NFR-104).
			if kv["site.dev_mode"] != "" {
				data["Warning"] = strings.TrimSpace(data["Warning"].(string) +
					" 개발 모드가 켜져 있습니다 — 요청마다 템플릿을 다시 읽어 느려집니다. 운영 중에는 끄세요.")
			}
		})
}

// businessWarning is FR-711's 「쇼핑몰인데 표시 의무 항목이 비었다」, or "". 저장을 막지
// 않기로 했으므로(설치 직후는 항상 비어 있다) 대시보드와 A-201 이 이 말을 띄운다.
func businessWarning(kv map[string]string) string {
	if kv["site.type"] != "shop" {
		return ""
	}
	missing := commerce.MissingBusinessKeys(kv)
	if len(missing) == 0 {
		return ""
	}
	return "사업자 정보가 비어 있습니다: " + strings.Join(missing, ", ") + " — 전자상거래법 표시 의무 항목입니다."
}

func (d *Deps) MailSettingsForm(w http.ResponseWriter, r *http.Request) {
	if _, ok := d.require(w, r, "settings.update"); !ok {
		return
	}
	d.renderSettings(w, r, "admin/mail.html", mailSettingKeys, http.StatusOK, "")
}

// MailSettingsSave is A-205's write. **superuser 만 저장한다** (D15 5.1 R7).
//
// 비밀번호 재설정·인증 토큰은 이 SMTP 로 나간다. `settings.update` 만 가진
// 운영자가 호스트를 자기 서버로 돌린 뒤 superuser 이메일로 재설정을 요청하면
// 토큰을 받아 superuser 가 된다 — R6 이 막은 계정 조작을 메일 경로로 우회하는
// 길이다. 보는 것(GET)은 settings.update 로 남긴다: 호스트 이름은 비밀이 아니다.
func (d *Deps) MailSettingsSave(w http.ResponseWriter, r *http.Request) {
	c, ok := d.require(w, r, "settings.update")
	if !ok {
		return
	}
	if !c.IsSuperuser() {
		d.renderSettings(w, r, "admin/mail.html", mailSettingKeys, http.StatusForbidden,
			"메일(SMTP) 설정은 최고 관리자만 바꿀 수 있습니다.")
		return
	}
	// 메일 경로를 바꾸면 이후 모든 계정 복구 메일의 수신처가 바뀐다 (D15 5.3-1).
	if !reauthOK(c, r) {
		d.renderSettings(w, r, "admin/mail.html", mailSettingKeys, http.StatusForbidden,
			"비밀번호를 다시 입력하세요.")
		return
	}
	if err := r.ParseForm(); err != nil {
		d.refuse(w, r, http.StatusBadRequest, "잘못된 요청입니다.")
		return
	}
	kv := map[string]string{}
	for _, k := range mailSettingKeys {
		kv[k] = r.PostFormValue(k)
	}
	dropBlankSecrets(kv)
	if m, ok := kv["mail.tls_mode"]; ok && m != "none" && m != "starttls" && m != "tls" {
		d.renderSettings(w, r, "admin/mail.html", mailSettingKeys,
			http.StatusUnprocessableEntity, "TLS 모드 값이 올바르지 않습니다.")
		return
	}
	// D19 A-205 의 형식 검사. 빈 값은 받는다 — 「설정이 비어 있는 상태 저장:
	// 거부하지 않는다」. 검사하지 않으면 잘못 적은 설정이 저장되고, 그 뒤의
	// 재설정·인증 메일은 어떤 화면에도 드러나지 않은 채 전부 실패한다.
	if msg := mailSettingsProblem(kv); msg != "" {
		d.renderSettings(w, r, "admin/mail.html", mailSettingKeys, http.StatusUnprocessableEntity, msg)
		return
	}
	if err := d.Content.PutSettings(r.Context(), kv); err != nil {
		d.serverError(w, r, err)
		return
	}
	// 값은 남기지 않는다 — 비밀번호가 섞여 있고 로그는 지워지지 않는다 (D15 7절).
	d.log(r, c, "settings.update", "settings", "mail", "메일(SMTP) 설정 변경")
	d.done(w, r, c, "/admin/settings/mail", "메일 설정을 저장했습니다.")
}

// MailTest is A-205's test send (D13, D19 A-205). It answers with the result
// on the same screen: the one place a mail failure may be shown, because the
// person asking is the operator, not a visitor probing for accounts (FR-207).
//
// **받는 주소를 받지 않는다** (D13) — 로그인한 관리자 본인에게만 보낸다. 주소를
// 받으면 우리 SMTP 가 임의 주소로 쏘는 중계가 된다. 문은 저장과 같다: superuser
// + 재인증 (D15 5.1 R7). 이 경로로 운영자가 SMTP 를 두드려 볼 수 있으므로
// 계정당 5회/시간이다 (D15 4.3-2).
func (d *Deps) MailTest(w http.ResponseWriter, r *http.Request) {
	c, ok := d.require(w, r, "settings.update")
	if !ok {
		return
	}
	if !c.IsSuperuser() {
		d.renderSettings(w, r, "admin/mail.html", mailSettingKeys, http.StatusForbidden,
			"메일(SMTP) 설정은 최고 관리자만 바꿀 수 있습니다.")
		return
	}
	// 재확인은 받지 않는다 (FR-726, D15 5.3-1) — 저장된 설정으로 이 관리자 본인 주소에만, 시간당 5번 보낸다.
	// 입력받는 호스트가 없어 A-210 연결 확인처럼 저장된 비밀을 남의 서버로 보낼 길이 없다.
	if d.SendMailTest == nil {
		d.refuse(w, r, http.StatusNotFound, "시험 발송을 쓸 수 없습니다.")
		return
	}
	// 제목·내용은 운영자가 정한다 — 비우면 기본 문구. 한도보다 먼저 본다: 잘못 넣은 요청이 시간당 5회를 쓰지 않는다.
	subject, body := strings.TrimSpace(r.PostFormValue("subject")), strings.TrimSpace(r.PostFormValue("body"))
	if problem := mailTestProblem(subject, body); problem != "" {
		d.renderSettingsData(w, r, "admin/mail.html", mailSettingKeys, http.StatusUnprocessableEntity, problem, "",
			func(_ map[string]string, data map[string]any) { data["TestSubject"], data["TestBody"] = subject, body })
		return
	}
	if subject == "" {
		subject = mailTestSubject
	}
	if body == "" {
		body = mailTestBody
	}
	if d.Limiter != nil && !d.Limiter.Allow("mail-test:acct:"+c.Email(), d.Limits.MailTestAccount) {
		w.Header().Set("Retry-After", "3600")
		d.renderSettings(w, r, "admin/mail.html", mailSettingKeys, http.StatusTooManyRequests,
			"시험 발송은 한 시간에 5번까지입니다. 잠시 후 다시 시도하세요.")
		return
	}
	to := c.Email()
	if err := d.SendMailTest(r.Context(), to, subject, body); err != nil {
		reason := err.Error()
		if len([]rune(reason)) > 200 {
			reason = string([]rune(reason)[:200]) + "…"
		}
		d.log(r, c, "mail.failed", "mail", "시험 발송", to+" 에 시험 메일을 보내지 못했습니다 — "+reason)
		d.renderSettings(w, r, "admin/mail.html", mailSettingKeys, http.StatusOK,
			"발송에 실패했습니다: "+reason)
		return
	}
	d.renderSettingsNotice(w, r, "admin/mail.html", mailSettingKeys, http.StatusOK, "",
		to+" 로 시험 메일을 보냈습니다. 받은편지함과 스팸함을 확인하세요.")
}

// 시험 메일의 기본 제목·내용 (D19 A-205) — 운영자가 칸을 비우면 이것으로 보낸다. 사이트 이름 머리말은
// 발송기가 붙인다.
const (
	mailTestSubject    = "메일 설정 시험"
	mailTestBody       = "관리자 화면에서 보낸 메일 설정 시험입니다. 이 메일을 받으셨다면 SMTP 설정이 맞습니다."
	mailTestSubjectMax = 200
	mailTestBodyMax    = 5000
)

// mailTestProblem is the refusal for A-205's test subject and body, or "". 제목은 한 줄이다 — 줄바꿈은
// 머리글을 끊으려는 시도다(발송기가 인코딩하지만 화면에서 먼저 막는다).
func mailTestProblem(subject, body string) string {
	switch {
	case strings.ContainsAny(subject, "\r\n"):
		return "제목은 한 줄로 적습니다."
	case utf8.RuneCountInString(subject) > mailTestSubjectMax:
		return "제목은 200자까지입니다."
	case utf8.RuneCountInString(body) > mailTestBodyMax:
		return "내용은 5,000자까지입니다."
	}
	return ""
}

// mailSettingsProblem checks the non-empty SMTP fields and normalizes them in
// place: trimmed, and the sender lower-cased (D30 3절). It returns the refusal
// shown to the operator, or "" when the values may be stored.
func mailSettingsProblem(kv map[string]string) string {
	for _, k := range []string{"mail.smtp_host", "mail.smtp_port", "mail.from_address"} {
		if v, ok := kv[k]; ok {
			kv[k] = strings.TrimSpace(v)
		}
	}
	if h := kv["mail.smtp_host"]; h != "" && !smtpHostOK(h) {
		return "SMTP 호스트는 smtp.example.com 처럼 이름이나 IP 주소만 적습니다(스킴·포트 없이)."
	}
	if p := kv["mail.smtp_port"]; p != "" {
		if n, err := strconv.Atoi(p); err != nil || n < 1 || n > 65535 {
			return "포트는 1~65535 사이의 숫자여야 합니다."
		}
	}
	if a := kv["mail.from_address"]; a != "" {
		n, err := content.ValidateEmail(a)
		if err != nil {
			return "보내는 주소가 이메일 형식이 아닙니다."
		}
		kv["mail.from_address"] = n
	}
	return ""
}

// smtpHostOK accepts a bare host name or IP address. The dialer joins it with
// the port field, so "host:587" would dial "host:587:587" and a scheme or a
// space never resolves — both fail only later, at send time, out of sight.
func smtpHostOK(h string) bool {
	if net.ParseIP(h) != nil {
		return true
	}
	if len(h) > 253 {
		return false
	}
	for _, label := range strings.Split(h, ".") {
		if label == "" || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, c := range label {
			// 밑줄은 RFC 1123 호스트명에는 없지만 Docker compose 서비스 이름(mail_relay)에
			// 흔하고 리졸버가 해석한다 — 막으면 그런 릴레이를 쓸 수 없다.
			if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
				return false
			}
		}
	}
	return true
}

// ---- A-301 / A-302 / A-303 페이지 --------------------------------------------

func (d *Deps) PageList(w http.ResponseWriter, r *http.Request) {
	if _, ok := d.require(w, r, "page.view"); !ok {
		return
	}
	pages, err := d.Content.Pages(r.Context())
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	d.Render(w, r, "admin/pages.html", http.StatusOK, map[string]any{"Pages": pages})
}

// PageForm is A-302's GET. The id "new" is the empty form rather than a second
// screen: D11 gives A-302 one path, and a separate /new route would be a screen
// with no id in the inventory.
func (d *Deps) PageForm(w http.ResponseWriter, r *http.Request) {
	// 만들기 폼은 page.create 다 — PageSave 와 같고, 라우트(`/admin/pages/new`)가
	// 적은 것도 그것이다 (D15 2.2).
	id := r.PathValue("id")
	perm := "page.update"
	if isCreate(id) {
		perm = "page.create"
	}
	if _, ok := d.require(w, r, perm); !ok {
		return
	}
	if isCreate(id) {
		d.renderPageEdit(w, r, http.StatusOK, map[string]any{})
		return
	}
	p, err := d.Content.PageByID(r.Context(), id)
	if errors.Is(err, content.ErrNotFound) {
		d.refuse(w, r, http.StatusNotFound, "페이지를 찾을 수 없습니다.")
		return
	}
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	d.renderPageEdit(w, r, http.StatusOK, map[string]any{"Page": p})
}

// renderPageEdit draws A-302 with the map keys the editor's 「지도 넣기」 needs (FR-716).
// 지도 키를 못 읽으면 지도 단추만 빠진다 — 페이지 편집까지 막을 일이 아니다.
func (d *Deps) renderPageEdit(w http.ResponseWriter, r *http.Request, code int, data map[string]any) {
	if kv, err := d.Content.Settings(r.Context(), mapKeyNames...); err == nil {
		data["Maps"] = kv
	}
	if isCreate(r.PathValue("id")) {
		data["Title"] = "새 페이지"
	}
	d.Render(w, r, "admin/page-edit.html", code, data)
}

// Dashboard is A-101. It shows nothing but the shell: FR-702 makes the panel
// optional, and an empty screen beats numbers nobody specified.
// dashboardItems 는 위젯 하나가 보여 줄 줄 수다. 대시보드는 훑어보는 화면이지
// 목록 화면이 아니다 — 길어지면 아래의 진짜 목록 화면과 하는 일이 겹친다.
const dashboardItems = 5

func (d *Deps) Dashboard(w http.ResponseWriter, r *http.Request) {
	c, ok := d.require(w, r, "admin.access")
	if !ok {
		return
	}
	data := map[string]any{}

	// **각 위젯은 그 데이터에 대한 권한이 있을 때만 조회한다** (D13 A-101).
	//
	// 「그릴 때 숨긴다」가 아니라 **묻지 않는다**. 데이터를 가져다 놓고
	// 템플릿에서 가리면, 그 템플릿을 고치는 날 편집자에게 매출이 보인다 —
	// 화면은 권한 검사의 자리가 아니다 (D15 4.4).
	if c.Can("post.view") {
		if boards, err := d.Content.Boards(r.Context()); err == nil {
			ids := make([]string, 0, len(boards))
			slugs := make(map[string]string, len(boards)) // 제목을 글로 잇는다
			for _, b := range boards {
				ids = append(ids, b.ID)
				slugs[b.ID] = b.Slug
			}
			data["BoardSlugs"] = slugs
			// **비밀글은 넣지 않는다.** 관리자 화면이라도 목록 요약에 남의
			// 비밀글 제목이 뜨면 그 글은 비밀이 아니다 — 여는 것은 게시판
			// 화면에서 권한을 다시 보고 한다. secretIn 을 비워 넘긴다.
			if posts, err := d.Content.RecentPosts(r.Context(), ids, nil, "", dashboardItems); err == nil {
				data["Posts"] = posts
			}
		}
	}
	// 주문 위젯은 커머스가 켜져 있고 order.view 가 있을 때만이다. Commerce 가
	// nil 인 것은 조립 시점에 커머스를 끈 사이트다 (FR-710).
	if d.Commerce != nil && c.Can("order.view") {
		if orders, _, err := d.Commerce.AdminOrders(r.Context(), "", nil, nil, 1); err == nil {
			if len(orders) > dashboardItems {
				orders = orders[:dashboardItems]
			}
			data["Orders"] = orders
		}
	}
	// **shop 모드에서 표시 의무 항목이 비어 있으면 알린다** (FR-711).
	//
	// 저장을 막지 않기로 했으므로 (설치 직후는 항상 비어 있다) 알리는 자리가
	// 없으면 그 결정이 "아무도 모르는 채 빠져 있다" 가 된다. 대시보드는
	// 관리자가 반드시 지나는 화면이다.
	kv, err := d.Content.Settings(r.Context(), append(
		[]string{"site.type"}, commerce.BusinessKeys...)...)
	if bw := businessWarning(kv); err == nil && bw != "" {
		data["Warning"] = bw
	}
	// **메일(SMTP)이 비어 있으면 알린다** (FR-708). 새 설치는 인증이 켜진 채로
	// 시작하므로(FR-214) SMTP 전에는 가입한 회원이 인증 메일을 받지 못하는데, 공개
	// 화면은 그것을 말할 수 없다 (FR-207). 이 줄이 그 사실을 아는 자리다.
	if mk, err := d.Content.Settings(r.Context(), "mail.smtp_host"); err == nil && mk["mail.smtp_host"] == "" {
		data["MailWarning"] = "메일(SMTP)이 설정되지 않아 가입 인증·비밀번호 재설정 메일이 나가지 않습니다. 설정하기 전에는 이메일 인증을 요구하지 않고, 비밀번호 재설정은 쓸 수 없습니다."
	}
	d.Render(w, r, "admin/dashboard.html", http.StatusOK, data)
}

func (d *Deps) PageSave(w http.ResponseWriter, r *http.Request) {
	// **만들기와 고치기는 다른 권한이다** (D15 2.2: page.create / page.update).
	//
	// 둘 다 page.update 로 받고 있었다. 그래서 `page.create` 는 역할 편집기에
	// 나타나고 부여할 수 있는데 아무 데서도 판정되지 않는 죽은 권한이었고,
	// 반대로 「고칠 수만 있고 만들 수는 없는」 역할을 만들 방법이 없었다.
	// 부팅 자체 점검이 매 부팅 「어떤 라우트도 쓰지 않는 권한」으로 말하고
	// 있었지만, 게시판 스코프 권한 6건의 거짓 경고에 묻혀 있었다.
	perm := "page.update"
	if isCreate(r.PathValue("id")) {
		perm = "page.create"
	}
	c, ok := d.require(w, r, perm)
	if !ok {
		return
	}
	if err := r.ParseForm(); err != nil {
		d.refuse(w, r, http.StatusBadRequest, "잘못된 요청입니다.")
		return
	}
	slug := strings.TrimSpace(r.PostFormValue("slug"))
	if err := content.ValidateSlug(slug); err != nil {
		d.renderPageEdit(w, r, http.StatusUnprocessableEntity, map[string]any{"Error": slugMessage(err)})
		return
	}
	body, bodyHTML := content.FormBody(r.PostFormValue("body"), r.PostFormValue("body_html"))
	// pages_body_html_len CHECK 에 맡기면 500 이다 — 글(P-205)과 같은 상한을 앞에서 본다.
	if content.TooLong(bodyHTML, content.MaxBodyHTMLLen) {
		d.renderPageEdit(w, r, http.StatusUnprocessableEntity,
			map[string]any{"Error": "본문이 너무 깁니다. 서식 포함 200,000자까지 쓸 수 있습니다."})
		return
	}
	p := content.Page{
		Slug:     slug,
		Title:    r.PostFormValue("title"),
		Body:     body,
		BodyHTML: bodyHTML,
		Template: r.PostFormValue("template"),
	}
	// Status is absent on purpose: publishing is page.publish, and letting an
	// edit carry a status would hand page.update the other permission's power.
	var err error
	if id := r.PathValue("id"); !isCreate(id) {
		err = d.Content.UpdatePage(r.Context(), id, p)
	} else {
		_, err = d.Content.CreatePage(r.Context(), p)
	}
	if errors.Is(err, content.ErrSlugTaken) {
		d.renderPageEdit(w, r, http.StatusConflict, map[string]any{"Error": "이미 사용 중인 주소입니다. 다른 주소를 입력해 주세요."})
		return
	}
	// **없는 페이지를 고치려 한 것은 404 다.** `d.fail` 이 그 판정을 갖고 있는데
	// 여기서는 쓰지 않아, 지운 페이지의 편집 폼을 다시 제출하면 500 이 났다.
	if d.fail(w, r, err) {
		return
	}
	notice := "페이지를 저장했습니다."
	if isCreate(r.PathValue("id")) {
		notice = "페이지를 만들었습니다."
	}
	d.done(w, r, c, "/admin/pages", notice)
}

// PagePublish is A-303. It requires page.publish specifically — reaching A-302
// is not enough, because the two permissions exist to be separable.
func (d *Deps) PagePublish(w http.ResponseWriter, r *http.Request) {
	c, ok := d.require(w, r, "page.publish")
	if !ok {
		return
	}
	to := content.PageStatus(r.PostFormValue("status"))
	if err := d.Content.SetPageStatus(r.Context(), r.PathValue("id"), to); err != nil {
		if errors.Is(err, content.ErrTransitionBase) || errors.Is(err, content.ErrStatusUnknown) {
			d.refuse(w, r, http.StatusUnprocessableEntity, "허용되지 않는 상태 전이입니다.")
			return
		}
		d.fail(w, r, err)
		return
	}
	notice := "페이지를 게시했습니다."
	if to != content.StatusPublished {
		notice = "페이지를 게시 중단했습니다 — 초안으로 돌렸습니다."
	}
	d.done(w, r, c, "/admin/pages", notice)
}

// PageDelete is its own permission too.
func (d *Deps) PageDelete(w http.ResponseWriter, r *http.Request) {
	c, ok := d.require(w, r, "page.delete")
	if !ok {
		return
	}
	if err := d.Content.DeletePage(r.Context(), r.PathValue("id")); d.fail(w, r, err) {
		return
	}
	d.done(w, r, c, "/admin/pages", "페이지를 삭제했습니다.")
}

// ---- A-402 사용자 -------------------------------------------------------------

// userPageSize bounds A-401. An unbounded list is one seed script away from
// loading every account into memory to draw one screen.
const userPageSize = 50

// UserList is A-401. It needs user.view, which A-402 does not imply — the two
// permissions exist separately in D15 2.2 and nothing here may join them.
func (d *Deps) UserList(w http.ResponseWriter, r *http.Request) {
	if _, ok := d.require(w, r, "user.view"); !ok {
		return
	}
	page := 0
	if n, err := strconv.Atoi(r.URL.Query().Get("page")); err == nil && n > 0 {
		page = min(n, adminMaxPage) // OFFSET 이 int32 를 넘지 않게
	}
	// **한 행 더 읽어 다음 쪽이 있는지 본다.** 앞 판은 「다음」을 조건 없이
	// 그려서, 사용자가 한 명뿐인 사이트도 무한히 다음 쪽을 제시했다 — 링크를
	// 따라가는 검사가 35쪽까지 걸어가 요청 제한에 걸렸다. 전체 개수를 세는
	// COUNT 를 따로 치지 않는 이유는 그 값이 화면에 필요하지 않기 때문이다.
	q := strings.TrimSpace(r.URL.Query().Get("q"))
	users, err := d.Auth.SearchUsers(r.Context(), q, userPageSize+1, page*userPageSize)
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	// **자르는 조건은 길이로 판단한다.** `if hasNext` 로 자르면 그 판정이
	// 틀리는 날 `users[:userPageSize]` 가 범위를 벗어나 **패닉**이 된다 —
	// 잘못된 페이지 표시가 500 으로 커지는 것이고, 변이를 심어 보고 알았다.
	// 길이로 자르면 판정이 무엇이든 이 줄은 안전하다.
	hasNext := len(users) > userPageSize
	if len(users) > userPageSize {
		users = users[:userPageSize]
	}
	prev := page - 1
	if prev < 0 {
		prev = 0
	}
	// **목록에 보이기로 한 항목만 열이 된다** (A-406 `show_in_list`). 이것이
	// 없는 동안 그 체크박스는 아무 일도 하지 않는 스위치였다.
	fields, err := d.Content.UserFields(r.Context())
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	var columns []content.FieldSchema
	for _, f := range fields {
		if f.ShowInList {
			columns = append(columns, f)
		}
	}
	d.Render(w, r, "admin/users.html", http.StatusOK, map[string]any{
		"Users": users, "Page": page, "HasNext": hasNext, "Columns": columns, "Q": q,
		// Pre-computed rather than arithmetic in the template: html/template has
		// no maths, and adding an `add` function to the map is a function the
		// next screen will also reach for something it should not compute.
		"PageNo": page + 1, "PrevPage": prev, "NextPage": page + 1,
	})
}

// UserDetail is the A-402 read. D19 puts it behind user.update, not user.view:
// user.view is the list (A-401), and the two are separate rows in D15 2.2.
func (d *Deps) UserDetail(w http.ResponseWriter, r *http.Request) {
	if _, ok := d.require(w, r, "user.update"); !ok {
		return
	}
	d.renderUserDetail(w, r, r.PathValue("id"), http.StatusOK, "")
}

// renderUserDetail draws A-402 for id, with msg on top. 재확인을 받지 못한 계정 조작·역할 부여와 빼기가 이 화면을
// 다시 그린다 (D15 5.3-1 「403 + 그 화면의 폼 재표시」).
func (d *Deps) renderUserDetail(w http.ResponseWriter, r *http.Request, id string, code int, msg string) {
	// 다시 그릴 사용자가 없으면 이유만 말한다 — 재확인 실패면 그 403 을 그대로, 화면을 열려던 것이면 404 다.
	// uuid 가 아닌 id 는 없는 사용자다 (uuid 컬럼과 비교하면 22P02 로 500 이 된다).
	missing := func() {
		if code == http.StatusOK {
			d.refuse(w, r, http.StatusNotFound, "사용자를 찾을 수 없습니다.")
			return
		}
		d.refuse(w, r, code, msg)
	}
	if !content.IsUUID(id) {
		missing()
		return
	}
	u, err := d.Auth.FindUserByID(r.Context(), id)
	if errors.Is(err, auth.ErrNoUser) {
		missing()
		return
	}
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	// The hash is not in User, and nothing here puts it back: D19 lists it
	// under "받지 않는 필드" in both directions.
	roles, err := d.Auth.Roles(r.Context())
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	// 지금 가진 역할 — 「역할 부여」 선택 칸만 있어 무엇을 갖고 있는지, 무엇을 뺄지 알 수 없었다 (A-405).
	held, err := d.Auth.UserRoleKeys(r.Context(), u.ID)
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	d.Render(w, r, "admin/user-detail.html", code, map[string]any{"User": u, "Roles": roles, "Held": held, "Error": msg})
}

// guardAccountOp is the shared front door for the A-402 account actions —
// deactivate, reactivate, delete and forced password reset.
//
// Each is a step of an account takeover (reactivation opens an account someone
// locked), so D19 puts the same three refusals on each: re-authentication (D15 5.3-1), R6 (only a superuser
// may operate on a superuser holder), and no self-targeting. Writing them once
// is what keeps a later fourth action from getting two of the three.
func (d *Deps) guardAccountOp(w http.ResponseWriter, r *http.Request, c Caller, target string) bool {
	if !reauthOK(c, r) {
		// 거절 화면이 아니라 그 화면을 칸과 함께 다시 그린다 (D15 5.3-1) — 거절 화면에서 뒤로 가면 칸이 없던
		// 화면이 나와 같은 403 이 되풀이된다.
		d.renderUserDetail(w, r, target, http.StatusForbidden, "비밀번호를 다시 입력하세요.")
		return false
	}
	if auth.SameID(target, c.UserID()) {
		// Locking yourself out, or deleting the actor the log points at.
		d.refuse(w, r, http.StatusForbidden, "자기 계정에는 이 작업을 할 수 없습니다.")
		return false
	}
	holds, err := d.Auth.HoldsSuperuser(r.Context(), target)
	if err != nil {
		d.serverError(w, r, err)
		return false
	}
	actor := auth.Actor{UserID: c.UserID(), Perms: auth.NewPermissions(c.IsSuperuser(), nil)}
	if err := auth.CanOperateOnAccount(actor, holds); err != nil {
		d.forbid(w, r)
		return false
	}
	return true
}

// UserDeactivate is the destructive account operation R6 and 5.2 both guard.
func (d *Deps) UserDeactivate(w http.ResponseWriter, r *http.Request) {
	c, ok := d.require(w, r, "user.update")
	if !ok {
		return
	}
	target := r.PathValue("id")
	if !d.guardAccountOp(w, r, c, target) {
		return
	}
	// 5.2: the last superuser cannot be switched off, and two administrators
	// doing it at once must not both succeed. The store serialises.
	if err := d.Auth.SetActive(r.Context(), target, false); err != nil {
		if errors.Is(err, auth.ErrLastSuperuser) {
			d.refuse(w, r, http.StatusConflict, "마지막 관리자는 비활성화할 수 없습니다.")
			return
		}
		d.serverError(w, r, err)
		return
	}
	// D15 7절·D19 A-402: 사용자 생성·비활성·삭제·재설정은 작업 로그에 남긴다.
	d.log(r, c, "user.update", "user", target, "사용자 비활성화")
	// 상세로 돌아간다 — 바뀐 상태가 거기 보인다. 목록으로 보내면 무엇이 됐는지 모른다.
	d.done(w, r, c, "/admin/users/"+target, "사용자를 비활성화했습니다 — 로그인할 수 없습니다.")
}

// UserActivate brings a deactivated account back (A-402). 비활성화(관리자) ·
// 탈퇴(본인, P-110) 모두 비활성으로 끝나는데 되돌릴 길이 없어서, 탈퇴 안내의
// 「관리자에게 문의」를 받은 관리자도 살릴 수 없었다. 비활성화와 같은 문턱(재인증·
// 자기 계정 금지·superuser 보유자는 superuser 만)을 지난다.
func (d *Deps) UserActivate(w http.ResponseWriter, r *http.Request) {
	c, ok := d.require(w, r, "user.update")
	if !ok {
		return
	}
	target := r.PathValue("id")
	if !d.guardAccountOp(w, r, c, target) {
		return
	}
	if err := d.Auth.SetActive(r.Context(), target, true); err != nil {
		d.serverError(w, r, err)
		return
	}
	d.log(r, c, "user.update", "user", target, "사용자 활성화")
	d.done(w, r, c, "/admin/users/"+target, "사용자를 활성화했습니다.")
}

// UserDelete needs user.delete — reaching A-402 with user.update is not enough,
// because D19 gives each action its own row.
func (d *Deps) UserDelete(w http.ResponseWriter, r *http.Request) {
	c, ok := d.require(w, r, "user.delete")
	if !ok {
		return
	}
	target := r.PathValue("id")
	if !d.guardAccountOp(w, r, c, target) {
		return
	}
	err := d.Auth.DeleteUser(r.Context(), target)
	switch {
	case errors.Is(err, auth.ErrLastSuperuser):
		d.refuse(w, r, http.StatusConflict, "마지막 관리자는 삭제할 수 없습니다.")
	case errors.Is(err, auth.ErrUserInUse):
		// FR-212: an order needs its buyer to exist for settlement and disputes.
		// Deactivation is the answer, which is why D15 5.3 makes it the default.
		d.refuse(w, r, http.StatusConflict, "기록이 남아 있어 삭제할 수 없습니다. 비활성화하세요.")
	case errors.Is(err, auth.ErrNoUser):
		d.refuse(w, r, http.StatusNotFound, "사용자를 찾을 수 없습니다.")
	case err != nil:
		d.serverError(w, r, err)
	default:
		d.log(r, c, "user.delete", "user", target, "사용자 삭제")
		d.done(w, r, c, "/admin/users", "사용자를 삭제했습니다.")
	}
}

// UserResetPassword forces a reset. It does NOT set a password: D19 keeps
// "타인의 비밀번호를 설정하지 않는다" and offers only the forced reset, so an
// administrator never learns a credential they could then use as that user.
//
// An inactive account is a legal target — it is part of coming back (D19).
func (d *Deps) UserResetPassword(w http.ResponseWriter, r *http.Request) {
	c, ok := d.require(w, r, "user.reset_password")
	if !ok {
		return
	}
	target := r.PathValue("id")
	if !d.guardAccountOp(w, r, c, target) {
		return
	}
	ctx := r.Context()
	u, err := d.Auth.FindUserByID(ctx, target)
	if errors.Is(err, auth.ErrNoUser) {
		d.refuse(w, r, http.StatusNotFound, "사용자를 찾을 수 없습니다.")
		return
	}
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	// 메일이 나가지 않으면 하지 않는다. 비밀번호를 비우고 연결을 끊은 뒤 주인이 돌아올
	// 길은 재설정 메일 하나뿐이다 — 그것이 없으면 계정이 잠긴다.
	kv, err := d.Content.Settings(ctx, "mail.smtp_host")
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	if kv["mail.smtp_host"] == "" {
		d.refuse(w, r, http.StatusConflict,
			"메일을 보낼 수 없어 재설정을 강제하면 이 계정에 들어갈 방법이 없어집니다. 메일 설정(A-205)을 먼저 하세요.")
		return
	}
	// Sessions and the password end first, together. Issuing the token first
	// would leave a window where the takeover being undone is still logged in,
	// and a password left valid lets the taker log straight back in (D15 5.4).
	// So do the social links — one the taker attached is a way back in that no
	// session cutoff closes — in the same transaction. The owner re-links at P-111.
	unlinked, err := d.Auth.RevokeCredentials(ctx, target)
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	raw, err := d.Auth.IssueToken(ctx, auth.KindPasswordReset, target)
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	if d.SendReset != nil {
		d.SendReset(u.Email, raw)
	}
	// 토큰·링크는 넣지 않는다 (D15 7절 「절대 기록하지 않음」). 「비밀번호」가 든 요약은
	// 작업 로그가 자격증명으로 보고 가리므로(content.Redacted) 낱말을 피한다.
	d.log(r, c, "user.reset_password", "user", target,
		"재설정 강제 (세션 종료·로그인 수단 회수·소셜 연결 "+strconv.FormatInt(unlinked, 10)+"개 해제·재설정 메일 발송)")
	// 메일은 뒤에서 보낸다(SendReset) — 「보냈습니다」라고 하면 확인하지 않은 것을 확인한 것처럼 말한다.
	d.done(w, r, c, "/admin/users", "그 사용자의 로그인을 모두 끊었습니다 — 비밀번호 재설정 메일을 보내는 중입니다.")
}

// UserCreate needs user.create, which is again its own permission (D19).
func (d *Deps) UserCreate(w http.ResponseWriter, r *http.Request) {
	c, ok := d.require(w, r, "user.create")
	if !ok {
		return
	}
	if err := r.ParseForm(); err != nil {
		d.refuse(w, r, http.StatusBadRequest, "잘못된 요청입니다.")
		return
	}
	// 문구는 가입(P-103)과 같다. err.Error() 는 `content: …` 접두어가 붙은 내부 문자열이다.
	email, err := content.ValidateEmail(r.PostFormValue("email"))
	if err != nil {
		d.Render(w, r, "admin/user-detail.html", http.StatusUnprocessableEntity,
			map[string]any{"Error": "이메일 형식이 올바르지 않습니다."})
		return
	}
	password := r.PostFormValue("password")
	if err := content.ValidatePassword(password); err != nil {
		d.Render(w, r, "admin/user-detail.html", http.StatusUnprocessableEntity,
			map[string]any{"Error": "비밀번호는 10자 이상이어야 합니다."})
		return
	}
	name := strings.TrimSpace(r.PostFormValue("display_name"))
	if n := len([]rune(name)); n < 1 || n > 50 {
		d.Render(w, r, "admin/user-detail.html", http.StatusUnprocessableEntity,
			map[string]any{"Error": "표시 이름은 1~50자입니다."})
		return
	}
	hash, err := auth.HashPassword(password)
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	// No role is assigned here. Handing user.create the ability to pick a role
	// would make it a way to mint an administrator (A-405 owns that).
	id, err := d.Auth.CreateUser(r.Context(), email, hash, name)
	if err != nil {
		if errors.Is(err, auth.ErrEmailTaken) {
			d.Render(w, r, "admin/user-detail.html", http.StatusConflict,
				map[string]any{"Error": "이미 사용 중인 이메일입니다."})
			return
		}
		d.serverError(w, r, err)
		return
	}
	// 관리자가 만든 계정은 인증된 채로 둔다 (FR-214) — 관리자가 보증한 주소이고, 인증을
	// 켠 사이트는 미인증 계정의 로그인을 막으므로 그대로 두면 만든 계정이 들어오지 못한다.
	if err := d.Auth.MarkEmailVerified(r.Context(), id); err != nil {
		d.serverError(w, r, err)
		return
	}
	d.log(r, c, "user.create", "user", id, "사용자 생성: "+email)
	d.done(w, r, c, "/admin/users", "사용자 계정을 만들었습니다.")
}

// ---- A-602 시스템 정보 --------------------------------------------------------

// System reports version and migration state. It does NOT report the DSN: that
// string carries the database password, and an admin screen is exactly where
// someone would paste a screenshot from (C5).
func (d *Deps) System(w http.ResponseWriter, r *http.Request) {
	if _, ok := d.require(w, r, "settings.view"); !ok {
		return
	}
	applied, pending, err := d.Migrations(r.Context())
	data := map[string]any{
		"Version":     d.Version,
		"SiteVersion": d.SiteVersion,
		"Applied":     applied,
		"Pending":     pending,
		"DBReadable":  err == nil,
	}
	// 레이아웃의 경고 띠로 나간다 — 부팅이 활성 테마 대신 내장 테마로 띄웠다는 것 (FR-313).
	if msg := d.themeFallback(); msg != "" {
		data["Warning"] = msg
	}
	d.Render(w, r, "admin/system.html", http.StatusOK, data)
}

// log writes one audit entry (D15 7절).
//
// A failure is logged and swallowed rather than failing the operation: the
// change already happened, and refusing to report success would tell the
// operator to do it again. The Logger is what makes the gap visible.
func (d *Deps) log(r *http.Request, c Caller, action, targetType, targetID, summary string) {
	if d.OpLog == nil {
		return
	}
	// 요청이 끊겨도 남긴다 — 일은 이미 했다 (D15 7절).
	err := d.OpLog.Record(context.WithoutCancel(r.Context()), content.Entry{
		ActorID: c.UserID(), ActorEmail: c.Email(),
		Action: action, TargetType: targetType, TargetID: targetID,
		Summary: summary, IP: r.RemoteAddr,
	})
	if err != nil && d.Logger != nil {
		d.Logger.Error("작업 로그 기록 실패", "action", action, "target", targetID, "err", err)
	}
}

// done ends a change that worked: one line for the screen it returns to, then 303 (FR-724, D19 C11).
//
// 알림은 세션에 실려 돌아간 화면에서 한 번 보이고, 새로 고침하면 사라진다. 무엇이 됐는지를
// 적는다 — 「저장했습니다」만으로는 여러 칸 중 무엇이 들어갔는지 모른다. **비밀번호·키·토큰은
// 넣지 않는다** — 세션은 DB 에 저장된다.
func (d *Deps) done(w http.ResponseWriter, r *http.Request, c Caller, to, notice string) {
	c.Notify(to, notice)
	http.Redirect(w, r, to, http.StatusSeeOther)
}

// ---- A-601 작업 로그 -----------------------------------------------------------

// oplogPageSize bounds the log screen. The table only grows (D15 7절 keeps it
// forever), so an unbounded read is a query that gets slower every day.
const oplogPageSize = 100

// OpLogList is A-601. It is read-only by construction: OpLog has no Update and
// no Delete, and the database refuses both anyway (D30).
func (d *Deps) OpLogList(w http.ResponseWriter, r *http.Request) {
	if _, ok := d.require(w, r, "log.view"); !ok {
		return
	}
	if d.OpLog == nil {
		d.refuse(w, r, http.StatusInternalServerError, "일시적인 오류입니다.")
		return
	}
	page := 0
	if n, err := strconv.Atoi(r.URL.Query().Get("page")); err == nil && n > 0 {
		page = min(n, adminMaxPage) // OFFSET 이 int32 를 넘지 않게
	}
	// 기간 조회 (D19 0.6): 기록 시각 기준. 기본은 기간 조건 없음.
	q := r.URL.Query()
	p, perr := parsePeriod(q.Get("from"), q.Get("to"), time.Local)
	// Count 는 거부 화면에도 있어야 한다 — 템플릿의 `number` 가 nil 을 받으면
	// 422 가 500 이 된다.
	data := map[string]any{"From": p.From, "To": p.To, "PageNo": page + 1, "Count": int64(0),
		"Quick": quickLinks("/admin/oplog", nil, time.Now(), true)}
	if perr != nil {
		data["Error"] = perr.Error()
		d.Render(w, r, "admin/oplog.html", http.StatusUnprocessableEntity, data)
		return
	}
	ctx := r.Context()
	entries, err := d.OpLog.RecentBetween(ctx, p.Since, p.Until, oplogPageSize, page*oplogPageSize)
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	total, err := d.OpLog.Count(ctx, p.Since, p.Until)
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	// `Total` 이 아니라 `Count` 다 — 이 화면의 숫자는 금액이 아니라 건수이고,
	// 「…Total」 이라는 이름은 금액 표시 검사가 찾는 이름이다. 이름 하나로
	// 금액과 건수가 섞이면 그 검사는 예외를 달기 시작하고, 예외가 붙은
	// 검사는 다음 화면에서 진짜 금액을 놓친다.
	data["Entries"] = entries
	data["Count"] = total
	data["ActionLabels"] = actionLabels
	// **쪽 이동 링크가 기간을 싣는다.** 이 화면의 쪽 번호는 0 부터라 pager 를 쓰지
	// 않고 직접 만든다 (`?page=1` 이 둘째 쪽이다).
	link := func(n int) string {
		v := withPeriod(nil, p)
		if n > 0 {
			v.Set("page", strconv.Itoa(n))
		}
		return ListURL("/admin/oplog", v, 0)
	}
	if page > 0 {
		data["PrevURL"] = link(page - 1)
	}
	if int64((page+1)*oplogPageSize) < total {
		data["NextURL"] = link(page + 1)
	}
	d.Render(w, r, "admin/oplog.html", http.StatusOK, data)
}

// ---- A-406 회원 프로필 항목 (FR-215) ---------------------------------------
//
// **게시판 커스텀 필드(A-306)와 같은 기계를 쓴다** (DEC-3.9). 정의는 행이고
// 값은 JSONB 이므로 **개수 제한이 없다** — 여분 칸을 열 개 만들어 두는 방식은
// 열한 번째에서 ALTER TABLE 을 요구한다.

// UserFieldList is A-406 GET.
func (d *Deps) UserFieldList(w http.ResponseWriter, r *http.Request) {
	if _, ok := d.require(w, r, "user.update"); !ok {
		return
	}
	fields, err := d.Content.UserFields(r.Context())
	if err != nil {
		d.serverError(w, r, err)
		return
	}
	data := map[string]any{"Fields": fields, "Types": content.FieldTypes()}
	fieldToEdit(r, fields, data)
	d.Render(w, r, "admin/user-fields.html", http.StatusOK, data)
}

// UserFieldSave is A-406 POST — 저장과 삭제가 한 화면이다.
func (d *Deps) UserFieldSave(w http.ResponseWriter, r *http.Request) {
	c, ok := d.require(w, r, "user.update")
	if !ok {
		return
	}
	if err := r.ParseForm(); err != nil {
		d.refuse(w, r, http.StatusBadRequest, "잘못된 요청입니다.")
		return
	}
	ctx := r.Context()

	if key := r.PostFormValue("delete"); key != "" {
		if err := d.Content.DeleteUserField(ctx, key); err != nil {
			d.serverError(w, r, err)
			return
		}
		// 값은 남는다 (D14 3절 규칙 4) — 운영자가 곧 궁금해할 것이므로 적어 둔다.
		d.log(r, c, "user.update", "user_field", key,
			"회원 항목 '"+key+"' 정의 삭제 (회원이 적은 값은 보존)")
		d.done(w, r, c, "/admin/user-fields", "회원 항목을 삭제했습니다 — "+key+" (회원이 적은 값은 남아 있습니다)")
		return
	}

	f := content.FieldSchema{
		Key:        strings.TrimSpace(r.PostFormValue("key")),
		Label:      strings.TrimSpace(r.PostFormValue("label")),
		Type:       content.FieldType(r.PostFormValue("field_type")),
		Required:   r.PostFormValue("is_required") != "",
		ShowInList: r.PostFormValue("show_in_list") != "",
		Options:    splitOptions(r.PostFormValue("options")),
	}
	if n, err := strconv.Atoi(r.PostFormValue("sort_order")); err == nil {
		f.Sort = n
	}
	// 정의 검사는 저장소가 DB 앞에서 한다(SaveUserField) — 거부 이유는 그 오류에서 문구로 바꾼다.
	if err := d.Content.SaveUserField(ctx, f); err != nil {
		fields, _ := d.Content.UserFields(ctx)
		d.Render(w, r, "admin/user-fields.html", http.StatusUnprocessableEntity,
			map[string]any{"Fields": fields, "Types": content.FieldTypes(),
				"Error": d.refusal(r, fieldDefMessage(err, f), err)})
		return
	}
	d.log(r, c, "user.update", "user_field", f.Key, "회원 항목 '"+f.Key+"' 저장")
	d.done(w, r, c, "/admin/user-fields", "회원 항목을 저장했습니다 — "+f.Key)
}
