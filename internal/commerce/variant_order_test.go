package commerce

import (
	"strings"
	"testing"
)

// 조합 표는 운영자가 정의한 옵션 순서를 따라야 한다 (A-503). 조합의 값은 JSONB 라서 저장 때 순서를
// 잃고, 조회는 가격 차액·id 로 정렬해 행이 뒤섞였다 — 재고를 채우는 사람이 「M 검정」을 찾아 헤맸다.
func TestSortVariantsFollowsDefinedOrder(t *testing.T) {
	defined := []Option{
		{Name: "색상", Values: []string{"검정", "흰색"}},
		{Name: "사이즈", Values: []string{"S", "M", "L"}},
	}
	vs := []Variant{
		{ID: "a", OptionValues: map[string]string{"색상": "흰색", "사이즈": "S"}},
		{ID: "b", OptionValues: map[string]string{"색상": "검정", "사이즈": "L"}},
		{ID: "c", OptionValues: map[string]string{"색상": "검정", "사이즈": "S"}},
		{ID: "d", OptionValues: map[string]string{"색상": "흰색", "사이즈": "M"}},
		{ID: "e", OptionValues: map[string]string{"색상": "검정", "사이즈": "M"}},
	}
	got := SortVariants(vs, defined)
	var ids []string
	for _, v := range got {
		ids = append(ids, v.ID)
	}
	// 검정 S·M·L, 흰색 S·M
	if strings.Join(ids, "") != "cebad" {
		t.Errorf("순서 = %v, want c e b a d (색상 먼저, 그 안에서 S·M·L)", ids)
	}
	if vs[0].ID != "a" {
		t.Error("받은 조각을 제자리에서 바꿨다 — 호출자의 목록이 달라진다")
	}
}

func TestLabelInDefinedOrderNamesGroupsAsDefined(t *testing.T) {
	defined := []Option{{Name: "색상"}, {Name: "사이즈"}}
	got := LabelInDefinedOrder(map[string]string{"사이즈": "M", "색상": "검정"}, defined)
	if got != "색상: 검정 / 사이즈: M" {
		t.Errorf("라벨 = %q, want %q", got, "색상: 검정 / 사이즈: M")
	}
	// 정의에 없는 그룹(옛 조합)은 뒤에 사전순으로 남는다 — 사라지지 않는다.
	got = LabelInDefinedOrder(map[string]string{"재질": "면", "색상": "검정"}, defined)
	if got != "색상: 검정 / 재질: 면" {
		t.Errorf("정의에 없는 그룹 = %q, want %q", got, "색상: 검정 / 재질: 면")
	}
}
