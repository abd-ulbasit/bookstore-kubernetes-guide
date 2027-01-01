// Command flaglint fails a build when the flag file and the code disagree, or
// when a flag has no owner, purpose or removal date.
//
//	flaglint -flags flags.json [-today 2027-01-01] DIR
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

func main() {
	file := flag.String("flags", "flags.json", "the flag file")
	today := flag.String("today", time.Now().UTC().Format(time.DateOnly), "the date removal dates are held against")
	flag.Parse()
	day, err := time.Parse(time.DateOnly, *today)
	if err != nil || flag.NArg() != 1 {
		fmt.Fprintln(os.Stderr, "usage: flaglint [-flags FILE] [-today YYYY-MM-DD] DIR")
		os.Exit(2)
	}
	problems, err := lint(*file, flag.Arg(0), day)
	if err != nil {
		fmt.Fprintln(os.Stderr, "flaglint:", err)
		os.Exit(2)
	}
	for _, p := range problems {
		fmt.Println(p)
	}
	if len(problems) > 0 {
		os.Exit(1)
	}
	fmt.Println("flaglint: ok")
}

// definition is the part of a flagd flag that is checked.
type definition struct {
	Variants       map[string]any `json:"variants"`
	DefaultVariant string         `json:"defaultVariant"`
	Metadata       struct {
		Owner    string `json:"owner"`
		Purpose  string `json:"purpose"`
		RemoveBy string `json:"remove_by"`
		// Retiring marks a flag whose code is already gone: it stays in the
		// file until no running Pod reads it.
		Retiring bool `json:"retiring"`
	} `json:"metadata"`
}

// lint returns one line per problem. An error means it could not look.
func lint(flagFile, dir string, today time.Time) ([]string, error) {
	raw, err := os.ReadFile(flagFile)
	if err != nil {
		return nil, err
	}
	var file struct {
		Flags map[string]definition `json:"flags"`
	}
	if err := json.Unmarshal(raw, &file); err != nil {
		return nil, fmt.Errorf("%s: %w", flagFile, err)
	}
	read, problems, err := reads(dir)
	if err != nil {
		return nil, err
	}

	for _, name := range slices.Sorted(maps.Keys(file.Flags)) {
		d := file.Flags[name]
		add := func(format string, args ...any) {
			problems = append(problems, name+": "+fmt.Sprintf(format, args...))
		}
		if d.Metadata.Owner == "" {
			add("no owner")
		}
		if d.Metadata.Purpose == "" {
			add("no purpose")
		}
		if date, err := time.Parse(time.DateOnly, d.Metadata.RemoveBy); err != nil {
			add("no remove_by date")
		} else if date.Before(today) {
			add("remove_by %s has passed", d.Metadata.RemoveBy)
		}
		if _, ok := d.Variants[d.DefaultVariant]; d.DefaultVariant != "" && !ok {
			add("defaultVariant %q is not a variant", d.DefaultVariant)
		}
		kind, used := read[name]
		if !used && !d.Metadata.Retiring {
			add("no code reads it")
		}
		if kind == "Boolean" {
			for _, v := range slices.Sorted(maps.Keys(d.Variants)) {
				if _, ok := d.Variants[v].(bool); !ok {
					add("variant %q is not a boolean", v)
				}
			}
		}
	}
	for _, name := range slices.Sorted(maps.Keys(read)) {
		if _, ok := file.Flags[name]; !ok {
			problems = append(problems, name+": the code reads it and the file lacks it")
		}
	}
	return problems, nil
}

// reads finds every flag the code under dir evaluates, with the type it asks
// for. A flag read is a call to an OpenFeature client method: (ctx, key,
// default, evaluation context). Tests are not looked at.
func reads(dir string) (map[string]string, []string, error) {
	fset := token.NewFileSet()
	var files []*ast.File
	err := filepath.WalkDir(dir, func(path string, e fs.DirEntry, err error) error {
		if err != nil || e.IsDir() || !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return err
		}
		f, err := parser.ParseFile(fset, path, nil, 0)
		files = append(files, f)
		return err
	})
	if err != nil {
		return nil, nil, err
	}

	constants := map[string]string{}
	for _, f := range files {
		ast.Inspect(f, func(n ast.Node) bool {
			if spec, ok := n.(*ast.ValueSpec); ok && len(spec.Names) == len(spec.Values) {
				for i, name := range spec.Names {
					if s, ok := literal(spec.Values[i]); ok {
						constants[name.Name] = s
					}
				}
			}
			return true
		})
	}

	found, problems := map[string]string{}, []string{}
	for _, f := range files {
		ast.Inspect(f, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok || len(call.Args) < 4 {
				return true
			}
			method, ok := call.Fun.(*ast.SelectorExpr)
			if !ok {
				return true
			}
			kind := strings.TrimSuffix(strings.TrimSuffix(method.Sel.Name, "Details"), "Value")
			if !slices.Contains([]string{"Boolean", "String", "Int", "Float", "Object"}, kind) {
				return true
			}
			key, ok := literal(call.Args[1])
			if id, isName := call.Args[1].(*ast.Ident); isName {
				key, ok = constants[id.Name]
			}
			if !ok {
				at := fset.Position(call.Pos())
				problems = append(problems, fmt.Sprintf("%s:%d: the flag key is not a constant",
					filepath.Base(at.Filename), at.Line))
				return true
			}
			found[key] = kind
			return true
		})
	}
	return found, problems, nil
}

func literal(e ast.Expr) (string, bool) {
	lit, ok := e.(*ast.BasicLit)
	if !ok || lit.Kind != token.STRING {
		return "", false
	}
	s, err := strconv.Unquote(lit.Value)
	return s, err == nil
}
