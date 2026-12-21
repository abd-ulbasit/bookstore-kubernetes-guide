// checker reads the history that cmd/hist prints and asks Porcupine whether
// some single order of the operations, one that respects real time, explains
// every result. The model is a register per key: a put sets it, a get must
// return it, a cas succeeds exactly when the register holds the old value.
// Exit status 0 means every key is linearizable, 1 means one is not.
package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"math"
	"os"
	"sort"
	"time"

	"github.com/anishathalye/porcupine"
)

type op struct {
	Client int    `json:"client"`
	Group  string `json:"group"`
	Kind   string `json:"kind"`
	Key    string `json:"key"`
	Arg    string `json:"arg"`
	Old    string `json:"old"`
	Out    string `json:"out"`
	Ok     bool   `json:"ok"`
	Err    string `json:"err"`
	Mode   string `json:"mode"`
	Call   int64  `json:"call"`
	Return int64  `json:"return"`
}

// in and out are what Porcupine sees for one operation.
type in struct{ Kind, Arg, Old string }
type out struct {
	Val     string
	Ok      bool
	Unknown bool // a write that errored: it may or may not have taken effect
}

var register = porcupine.Model{
	Init: func() interface{} { return "" },
	Step: func(state, input, output interface{}) (bool, interface{}) {
		s, i, o := state.(string), input.(in), output.(out)
		switch i.Kind {
		case "put":
			return true, i.Arg
		case "cas":
			if o.Unknown {
				// It may have applied. Placed last, it changes nothing.
				if s == i.Old {
					return true, i.Arg
				}
				return true, s
			}
			if s == i.Old {
				return o.Ok, i.Arg
			}
			return !o.Ok, s
		default: // get
			return o.Val == s, s
		}
	},
	DescribeOperation: func(input, output interface{}) string {
		i, o := input.(in), output.(out)
		switch i.Kind {
		case "put":
			return fmt.Sprintf("put(%q)", i.Arg)
		case "cas":
			return fmt.Sprintf("cas(%q -> %q) = %v", i.Old, i.Arg, o.Ok)
		}
		return fmt.Sprintf("get() = %q", o.Val)
	},
}

func main() {
	skip := flag.String("skip-mode", "", "leave out the reads made with this consistency (l or s)")
	flag.Parse()

	var all []op
	sc := bufio.NewScanner(os.Stdin)
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	var first, last int64 = math.MaxInt64, 0
	for sc.Scan() {
		var o op
		if err := json.Unmarshal(sc.Bytes(), &o); err != nil {
			fmt.Fprintln(os.Stderr, "bad history line:", err)
			os.Exit(2)
		}
		if o.Kind == "" {
			continue // not a history line (a stray log line)
		}
		all = append(all, o)
		first, last = min(first, o.Call), max(last, o.Return)
	}
	dropped, skipped := 0, 0
	byKey := map[string][]porcupine.Operation{}
	for _, o := range all {
		if o.Kind == "get" && o.Err != "" {
			dropped++ // a read that failed learned nothing
			continue
		}
		if o.Kind == "get" && *skip != "" && o.Mode == *skip {
			skipped++
			continue
		}
		ret, unknown := o.Return, false
		if o.Kind != "get" && o.Err != "" {
			ret, unknown = last+1, true // still running as far as anyone can tell
		}
		byKey[o.Key] = append(byKey[o.Key], porcupine.Operation{
			ClientId: o.Client, Call: o.Call, Return: ret,
			Input:  in{o.Kind, o.Arg, o.Old},
			Output: out{Val: o.Out, Ok: o.Ok, Unknown: unknown},
		})
	}
	keys := make([]string, 0, len(byKey))
	for k := range byKey {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	fmt.Printf("history: %d operations, %d reads that failed and were left out, %d reads skipped by -skip-mode\n", len(all), dropped, skipped)
	bad := 0
	for _, k := range keys {
		ops := byKey[k]
		res, info := porcupine.CheckOperationsVerbose(register, ops, 30*time.Second)
		switch res {
		case porcupine.Ok:
			fmt.Printf("%s: %d operations: linearizable\n", k, len(ops))
		case porcupine.Illegal:
			bad++
			fmt.Printf("%s: %d operations: NOT linearizable\n", k, len(ops))
			explain(info, ops, first)
		default:
			bad++
			fmt.Printf("%s: %d operations: no verdict inside the time limit\n", k, len(ops))
		}
	}
	if bad > 0 {
		os.Exit(1)
	}
}

// explain shows where the search got stuck. It takes the longest ordering
// Porcupine managed to build, replays it to find what the register held at its
// end, and lists the first operations that fit nowhere after it.
func explain(info porcupine.LinearizationInfo, ops []porcupine.Operation, t0 int64) {
	var best []int
	for _, part := range info.PartialLinearizations() {
		for _, lin := range part {
			if len(lin) > len(best) {
				best = lin
			}
		}
	}
	placed := map[int]bool{}
	var state interface{} = register.Init()
	for _, i := range best {
		placed[i] = true
		_, state = register.Step(state, ops[i].Input, ops[i].Output)
	}
	var rest []int
	for i := range ops {
		if !placed[i] {
			rest = append(rest, i)
		}
	}
	sort.Slice(rest, func(a, b int) bool { return ops[rest[a]].Call < ops[rest[b]].Call })
	fmt.Printf("  the longest valid order places %d of %d operations and ends with the register at %q;\n  the earliest operations that fit nowhere after it:\n", len(best), len(ops), state)
	for n, i := range rest {
		if n == 3 {
			fmt.Printf("  ... and %d more\n", len(rest)-3)
			break
		}
		o := ops[i]
		fmt.Printf("  client %d, +%.2fs to +%.2fs: %s\n", o.ClientId, float64(o.Call-t0)/1e9, float64(o.Return-t0)/1e9, register.DescribeOperation(o.Input, o.Output))
	}
}
