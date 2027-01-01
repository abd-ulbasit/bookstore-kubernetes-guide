package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const code = `package p

const FlagA = "a"

func f(c client, ctx, ev any) {
	_ = c.Boolean(ctx, FlagA, false, ev)
	_ = err.String() // not a flag read
}
`

const meta = `"metadata":{"owner":"o","purpose":"p","remove_by":"2027-03-31"}`

func entry(name, extra string) string {
	return `"` + name + `":{"state":"ENABLED","variants":{"on":true,"off":false},"defaultVariant":"off",` + extra + `}`
}

func TestLint(t *testing.T) {
	a := entry("a", meta)
	for _, c := range []struct {
		name, flags, code, today string
		want                     []string
	}{
		{name: "clean", flags: a},
		{name: "no metadata", flags: entry("a", `"metadata":{}`),
			want: []string{"a: no owner", "a: no purpose", "a: no remove_by date"}},
		{name: "date passed", flags: a, today: "2027-04-01",
			want: []string{"a: remove_by 2027-03-31 has passed"}},
		{name: "code reads a flag the file lacks", flags: "",
			want: []string{"a: the code reads it and the file lacks it"}},
		{name: "no code reads it", flags: a + "," + entry("b", meta),
			want: []string{"b: no code reads it"}},
		{name: "retiring flag may have no reader", flags: a + "," + entry("b",
			`"metadata":{"owner":"o","purpose":"p","remove_by":"2027-03-31","retiring":true}`)},
		{name: "wrong type", flags: strings.Replace(a, `"on":true,"off":false`, `"on":"yes","off":"no"`, 1),
			want: []string{`a: variant "off" is not a boolean`, `a: variant "on" is not a boolean`}},
		{name: "default variant missing", flags: strings.Replace(a, `"defaultVariant":"off"`, `"defaultVariant":"x"`, 1),
			want: []string{`a: defaultVariant "x" is not a variant`}},
		{name: "key that is not a constant", flags: a, code: strings.Replace(code, "FlagA, false", "name(), false", 1),
			want: []string{"p.go:6: the flag key is not a constant", "a: no code reads it"}},
	} {
		t.Run(c.name, func(t *testing.T) {
			dir := t.TempDir()
			src := c.code
			if src == "" {
				src = code
			}
			put(t, dir, "p.go", src)
			put(t, dir, "flags.json", `{"flags":{`+c.flags+`}}`)
			today := c.today
			if today == "" {
				today = "2027-01-01"
			}
			day, _ := time.Parse(time.DateOnly, today)
			got, err := lint(filepath.Join(dir, "flags.json"), dir, day)
			if err != nil {
				t.Fatal(err)
			}
			if strings.Join(got, "\n") != strings.Join(c.want, "\n") {
				t.Errorf("got %q, want %q", got, c.want)
			}
		})
	}
}

func TestBrokenFileIsAnError(t *testing.T) {
	dir := t.TempDir()
	put(t, dir, "flags.json", `{"flags":{`)
	if _, err := lint(filepath.Join(dir, "flags.json"), dir, time.Now()); err == nil {
		t.Error("want an error")
	}
}

// The shipped file and the shipped code agree.
func TestThisModule(t *testing.T) {
	day, _ := time.Parse(time.DateOnly, "2027-01-01")
	got, err := lint("../../flags.json", "../..", day)
	if err != nil || len(got) != 0 {
		t.Errorf("%v %q", err, got)
	}
}

func put(t *testing.T, dir, name, content string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}
