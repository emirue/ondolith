// Package admin builds the administrator tree.
//
// The screens here answer to D15's SC-4 (read) and SC-5/SC-6 (change)
// checklists. The tree gate has already checked admin.access by the time a
// handler runs; every handler still checks its own permission, because the gate
// saw a path prefix and not a target (D15 4.2).
package admin

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"net/http"
	"slices"
	"sort"
	"strings"

	"github.com/emirue/ondolith/internal/siteext"
	"github.com/emirue/ondolith/internal/theme"
)

// NavItem is one entry in the administrator menu.
type NavItem struct {
	Screen     string
	Title      string
	Path       string
	Group      string
	Permission string
	Order      int
	// Shop marks a commerce screen. cms 모드에서는 라우트가 등록되지 않으므로
	// 메뉴에도 없어야 한다 — 부팅 점검이 "메뉴가 없는 경로를 가리킨다" 로
	// 잡는다.
	Shop bool
}

// nav is the administrator menu.
//
// A-307·A-308 의 Permission 은 전역 post.moderate · comment.moderate 다.
// 화면의 실제 판정은 게시판 단위이지만(D15 2.4), 메뉴는 게시판을 모른다 —
// 전역 부여를 가진 사람에게만 보여 주는 쪽이, admin.access 만 있는 사람에게
// 열리지 않는 메뉴를 보여 주는 것보다 낫다. 숨기는 것은 UX 이고 경로는
// 스스로 검사한다 (D15 4.3).
//
// 메뉴는 등록된 화면에서 파생되어야 하지만(D20) 아직은 별도 목록이다.
// 부팅 시 라우트와 대조해 죽은 링크를 막는다 (internal/app/app.go).
//
// D20 says the menu comes from the route table. A hand-kept menu drifts the
// moment a screen is added or a path changes, and the drift is invisible: the
// screen works, the link does not exist, and nobody finds out until somebody
// looks for it.
var nav = []NavItem{
	{Screen: "A-101", Title: "대시보드", Path: "/admin/", Group: "", Permission: "admin.access", Order: 0},
	{Screen: "A-301", Title: "페이지", Path: "/admin/pages", Group: "콘텐츠", Permission: "page.view", Order: 10},
	{Screen: "A-304", Title: "게시판", Path: "/admin/boards", Group: "콘텐츠", Permission: "board.view", Order: 12},
	{Screen: "A-307", Title: "글 관리", Path: "/admin/posts", Group: "콘텐츠", Permission: "post.moderate", Order: 14},
	{Screen: "A-308", Title: "댓글 관리", Path: "/admin/comments", Group: "콘텐츠", Permission: "comment.moderate", Order: 16},
	{Screen: "A-309", Title: "첨부 관리", Path: "/admin/attachments", Group: "콘텐츠", Permission: "post.moderate", Order: 18},
	{Screen: "A-204", Title: "메뉴", Path: "/admin/menus", Group: "콘텐츠", Permission: "menu.manage", Order: 20},
	{Screen: "A-401", Title: "사용자", Path: "/admin/users", Group: "사용자", Permission: "user.view", Order: 30},
	{Screen: "A-406", Title: "회원 항목", Path: "/admin/user-fields", Group: "사용자", Permission: "user.update", Order: 31},
	{Screen: "A-403", Title: "역할·권한", Path: "/admin/roles", Group: "사용자", Permission: "role.view", Order: 40},
	{Screen: "A-201", Title: "사이트 설정", Path: "/admin/settings", Group: "설정", Permission: "settings.update", Order: 50},
	{Screen: "A-211", Title: "검색 노출", Path: "/admin/settings/seo", Group: "설정", Permission: "settings.update", Order: 55},
	{Screen: "A-205", Title: "메일", Path: "/admin/settings/mail", Group: "설정", Permission: "settings.update", Order: 60},
	{Screen: "A-206", Title: "소셜 로그인", Path: "/admin/settings/social", Group: "설정", Permission: "settings.update", Order: 65},
	{Screen: "A-210", Title: "파일 저장소", Path: "/admin/settings/storage", Group: "설정", Permission: "settings.update", Order: 70},
	{Screen: "A-213", Title: "커스텀 API", Path: "/admin/settings/api", Group: "설정", Permission: "settings.update", Order: 72},
	{Screen: "A-215", Title: "문자(SMS)", Path: "/admin/settings/sms", Group: "설정", Permission: "settings.update", Order: 73},
	{Screen: "A-202", Title: "테마", Path: "/admin/themes", Group: "설정", Permission: "theme.view", Order: 80},
	{Screen: "A-601", Title: "작업 로그", Path: "/admin/oplog", Group: "설정", Permission: "log.view", Order: 85},
	{Screen: "A-604", Title: "백업", Path: "/admin/backup", Group: "설정", Permission: "settings.update", Order: 88},
	// 커머스 항목. Shop=true 라 site.type=cms 에서는 메뉴에도 트리에도 없다
	// (FR-710) — 등록되지 않은 경로를 가리키는 메뉴는 404 링크이고, 그것은
	// 권한이 없어 안 열리는 링크와 똑같이 보인다.
	//
	// 그룹은 일의 빈도로 가른다: 「쇼핑몰」은 매일 하는 일(주문·상품·재고·카테고리·결제 목록), 「쇼핑몰 설정」은
	// 한 번 정하거나 문제가 생길 때 보는 것(정책·약관·결제 설정·웹훅 이력). 한 그룹에 아홉을 섞었을 때 주문을 처리하러
	// 온 사람이 설정 사이에서 주문을 찾았다. 화면 ID·경로는 그대로다 — 숨김 설정(FR-720)과 고정 화면이 ID 에 물려 있다.
	{Screen: "A-501", Title: "상품", Path: "/admin/products", Group: "쇼핑몰", Permission: "product.view", Order: 22, Shop: true},
	{Screen: "A-509", Title: "카테고리", Path: "/admin/categories", Group: "쇼핑몰", Permission: "product.manage", Order: 24, Shop: true},
	{Screen: "A-504", Title: "주문", Path: "/admin/orders", Group: "쇼핑몰", Permission: "order.view", Order: 21, Shop: true},
	{Screen: "A-512", Title: "커머스 정책", Path: "/admin/commerce/policy", Group: "쇼핑몰 설정", Permission: "settings.update", Order: 26, Shop: true},
	{Screen: "A-207", Title: "약관", Path: "/admin/terms", Group: "쇼핑몰 설정", Permission: "settings.update", Order: 27, Shop: true},
	{Screen: "A-209", Title: "결제 설정", Path: "/admin/settings/payment", Group: "쇼핑몰 설정", Permission: "settings.update", Order: 28, Shop: true},
	{Screen: "A-508", Title: "결제 목록", Path: "/admin/reconcile", Group: "쇼핑몰", Permission: "payment.view", Order: 25, Shop: true},
	{Screen: "A-603", Title: "웹훅 수신 이력", Path: "/admin/webhooks", Group: "쇼핑몰 설정", Permission: "payment.view", Order: 29, Shop: true},
	// 재고 항목은 「재고」 하나다 (A-517). 입고(A-514)·조사(A-515)는 그 목록의
	// 행이 보내는 폼이라 메뉴가 없다 — 같은 조합을 다루는 일을 세 메뉴에 나누면
	// 사용자가 「어디서 해야 하지」부터 고민한다 (D13).
	{Screen: "A-517", Title: "재고", Path: "/admin/stock", Group: "쇼핑몰", Permission: "product.view", Order: 23, Shop: true},
	{Screen: "A-602", Title: "시스템 정보", Path: "/admin/system", Group: "설정", Permission: "settings.view", Order: 90},
}

// NavGroup is the menu as the template draws it.
type NavGroup struct {
	Title string
	Items []NavItem
}

// Nav returns the menu the caller may see.
//
// Hiding an item is UX, not security (D15 4.3) — every path still checks on its
// own. But a menu that advertises screens the caller cannot open is a list of
// things to go and try, so the filter is worth having.
//
// hidden are the core screens A-201 hides for everyone (FR-720, ParseHiddenNav).
// 고정 화면(navLocked)은 들어 있어도 숨지 않는다. extra 에는 적용하지 않는다 — 테마
// 화면은 숨김 대상이 아니고, 안 쓰면 admin.json 에서 뺀다 (D41 4절).
//
// extra are menu entries that do not come from this list — the active theme's
// screens (ThemeNav), already filtered by their screen scope.
func Nav(can func(string) bool, shop bool, hidden map[string]bool, extra ...NavItem) []NavGroup {
	byGroup := map[string][]NavItem{}
	var order []string
	items := make([]NavItem, 0, len(nav)+len(extra))
	for _, it := range nav {
		if hidden[it.Screen] && !navLocked[it.Screen] {
			continue
		}
		items = append(items, it)
	}
	items = append(items, extra...)
	// 안정 정렬 — 순서가 같으면 코어 메뉴가 먼저, 테마 화면은 선언 순서대로다.
	sort.SliceStable(items, func(i, j int) bool { return items[i].Order < items[j].Order })

	for _, it := range items {
		if it.Shop && !shop {
			continue
		}
		if it.Permission != "" && !can(it.Permission) {
			continue
		}
		if _, seen := byGroup[it.Group]; !seen {
			order = append(order, it.Group)
		}
		byGroup[it.Group] = append(byGroup[it.Group], it)
	}
	out := make([]NavGroup, 0, len(order))
	for _, g := range order {
		out = append(out, NavGroup{Title: g, Items: byGroup[g]})
	}
	return out
}

// navLocked are the screens FR-720 never hides: 대시보드, 숨김을 되돌리는 이 설정
// 화면(A-201 — 숨기면 되돌리러 들어올 곳이 없다), 쇼핑몰의 약관(주문서의 필수 동의)과
// 결제 설정(PG 키가 없으면 결제가 안 된다), 역할·권한.
var navLocked = map[string]bool{"A-101": true, "A-201": true, "A-207": true, "A-209": true, "A-403": true}

// HideChoices is A-201's 「관리자 메뉴」 checkboxes: the menu for this site type
// without the locked screens. 권한과 상관없이 전부다 — 숨김은 모든 관리자에게 적용된다.
func HideChoices(shop bool) []NavGroup {
	var out []NavGroup
	for _, g := range Nav(func(string) bool { return true }, shop, nil) {
		var items []NavItem
		for _, it := range g.Items {
			if !navLocked[it.Screen] {
				items = append(items, it)
			}
		}
		if len(items) > 0 {
			out = append(out, NavGroup{Title: g.Title, Items: items})
		}
	}
	return out
}

// ParseHiddenNav reads `admin.hidden_menus`. 모르는 ID 는 그대로 두고 Nav 가 무시한다 —
// 코어 업그레이드로 없어진 화면 ID 가 남아 있어도 관리자 화면이 깨지지 않는다.
func ParseHiddenNav(v string) map[string]bool {
	out := map[string]bool{}
	for _, id := range strings.Split(v, ",") {
		if id = strings.TrimSpace(id); id != "" {
			out[id] = true
		}
	}
	return out
}

// HiddenNavValue is the `admin.hidden_menus` A-201 saves (FR-720): the checked
// screens, sorted and comma-joined. 고정 화면이나 메뉴에 없는 ID 는 오류다.
//
// shop 이 아니면 폼에 커머스 선택지가 없으므로, 이전 값(prev)의 커머스 ID 를 남긴다 —
// cms 로 저장했다가 shop 으로 돌아와도 숨긴 커머스 메뉴는 그대로 숨는다. prev 의 그 밖의
// ID 는 폼이 다시 보낸 것만 남고, 없어진 ID 는 여기서 빠진다.
func HiddenNavValue(submitted []string, prev string, shop bool) (string, error) {
	known := make(map[string]NavItem, len(nav))
	for _, it := range nav {
		known[it.Screen] = it
	}
	set := map[string]bool{}
	for _, id := range submitted {
		if id == "" {
			continue
		}
		if _, ok := known[id]; !ok || navLocked[id] {
			return "", fmt.Errorf("admin: 숨길 수 없는 메뉴 %q", id)
		}
		set[id] = true
	}
	if !shop {
		for id := range ParseHiddenNav(prev) {
			if it, ok := known[id]; ok && it.Shop && !navLocked[id] {
				set[id] = true
			}
		}
	}
	return strings.Join(slices.Sorted(maps.Keys(set)), ","), nil
}

// ThemeNav is the menu entries for the active theme's screens (D41 5절): one per
// screen the caller may open, under the declared group and order. 판정은 화면
// 단위라 Permission 칸으로 걸 수 없다 — 여기서 거르고 Nav 에는 거른 것만 준다.
// 경로는 부팅 점검(NavPaths)에 들지 않는다: 테마가 실행 중에 바뀌므로 고정 목록이
// 아니고, 모두 A-212 한 라우트(`/admin/theme/{key}`)가 받는다.
func ThemeNav(screens []theme.Screen, canScreen func(key string) bool) []NavItem {
	var out []NavItem
	for _, s := range screens {
		if canScreen(s.Key) {
			out = append(out, NavItem{Screen: "A-212", Title: s.Title, Path: "/admin/theme/" + s.Key,
				Group: s.Group, Order: s.Order})
		}
	}
	return out
}

// SiteNav is the menu entries for a site binary's admin pages (D42 7절): 「사이트」 묶음, 등록 순서대로, 대시보드 바로
// 아래. 사이트 화면은 사이트가 하는 일 자체라 설정 묶음 뒤로 밀지 않는다. Menu 가 빈 화면(상세)은 메뉴에 없다.
// 경로는 부팅 점검(NavPaths)에 들지 않는다 — 같은 목록에서 라우트를 만들므로 어긋날 수 없다.
func SiteNav(pages []siteext.AdminPage) []NavItem {
	var out []NavItem
	for _, p := range pages {
		if p.Menu != "" {
			// Order 1 은 대시보드(0) 다음이다. 같은 값끼리는 안정 정렬이라 등록 순서가 남는다.
			out = append(out, NavItem{Screen: "A-214", Title: p.Menu, Path: siteext.AdminPrefix + p.Path,
				Group: "사이트", Permission: p.Permission, Order: 1})
		}
	}
	return out
}

// NavPaths is the same for paths.
func NavPaths(shop bool) []string {
	out := make([]string, 0, len(nav))
	for _, it := range nav {
		if it.Shop && !shop {
			continue
		}
		out = append(out, it.Path)
	}
	sort.Strings(out)
	return out
}

// CurrentGroup marks the active item for the template.
func CurrentGroup(groups []NavGroup, path string) string {
	best := ""
	for _, g := range groups {
		for _, it := range g.Items {
			if path == it.Path || (len(path) > len(it.Path) && path[:len(it.Path)] == it.Path &&
				it.Path != "/admin" && path[len(it.Path)] == '/') {
				if len(it.Path) > len(best) {
					best = it.Path
				}
			}
		}
	}
	return best
}

// Forbidden is the one refusal shape for the admin tree.
func Forbidden(w http.ResponseWriter) {
	http.Error(w, "권한이 없습니다.", http.StatusForbidden)
}

// forbid is Forbidden inside the admin layout — 관리자 화면 안의 거절이다.
func (d *Deps) forbid(w http.ResponseWriter, r *http.Request) {
	d.refuse(w, r, http.StatusForbidden, "권한이 없습니다.")
}

// refuse answers a refused admin request inside the admin layout (admin/refusal.html).
// http.Error 는 레이아웃 없는 흰 화면 한 줄이라 운영자가 어디서 무엇이 거절됐는지 보고
// 돌아갈 길이 없었다. 렌더러가 없는 조립(일부 시험)은 예전처럼 평문이다.
func (d *Deps) refuse(w http.ResponseWriter, r *http.Request, code int, msg string) {
	if d.Render == nil {
		http.Error(w, msg, code)
		return
	}
	d.Render(w, r, "admin/refusal.html", code, map[string]any{"Error": msg})
}

// serverError answers a failure the operator cannot fix from the form: the
// cause goes to the log and the page says one sentence (D22 3절, NFR-210).
// 원인이 없는 500 — 조립에서 빠진 의존성 — 만 refuse 를 직접 부른다. 남길 원인이 없다.
func (d *Deps) serverError(w http.ResponseWriter, r *http.Request, err error) {
	d.logFailure(r, err)
	d.refuse(w, r, http.StatusInternalServerError, "일시적인 오류입니다.")
}

// logFailure is the one log line a failure nobody can fix from the form leaves
// (D22 3절). serverError·refusal·stockError 가 같은 줄을 쓴다. 브라우저가 끊어
// 취소된 요청은 장애가 아니라 남기지 않는다.
func (d *Deps) logFailure(r *http.Request, err error) {
	if d.Logger == nil || errors.Is(err, context.Canceled) {
		return
	}
	d.Logger.Error("요청 처리 실패", "path", r.URL.Path, "err", err)
}
