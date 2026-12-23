package routes

import "testing"

func TestBuildScopesTheQueryToTheTenant(t *testing.T) {
	rules, err := New("prod-1", "eu", true).Build([]string{"checkout"})
	if err != nil {
		t.Fatal(err)
	}
	want := `{cluster="prod-1",region="eu",level!="debug",namespace="checkout"}`
	if got := rules[0].Query(); got != want {
		t.Fatalf("query = %s, want %s", got, want)
	}
}

func TestBuildKeepsOrder(t *testing.T) {
	rules, err := New("prod-1", "eu", false).Build([]string{"search", "checkout"})
	if err != nil {
		t.Fatal(err)
	}
	if rules[0].Tenant != "search" || rules[1].Tenant != "checkout" {
		t.Fatalf("order = %v", rules)
	}
}

func TestBuildRefusesBadNames(t *testing.T) {
	for _, name := range []string{"", `a",namespace="b`, "a}b"} {
		if _, err := New("c", "r", false).Build([]string{name}); err == nil {
			t.Errorf("Build(%q) succeeded", name)
		}
	}
	if _, err := New("c", "r", false).Build([]string{"a", "a"}); err == nil {
		t.Error("a duplicate tenant was accepted")
	}
}
