// gorun: what the Go runtime does inside a container's cgroup.
//
//	gorun info          print the Go version, GOMAXPROCS, the memory limit and the cgroup files
//	gorun spin SECONDS  four busy goroutines and a 1 ms heartbeat; print the cgroup's throttling counters
//	gorun mem MIB SECS  keep MIB of live data and churn garbage; print the GC and cgroup memory numbers
package main

import (
	"fmt"
	"math"
	"os"
	"runtime"
	"runtime/debug"
	"sort"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

const cg = "/sys/fs/cgroup/"

func read(name string) string {
	b, err := os.ReadFile(cg + name)
	if err != nil {
		return "n/a"
	}
	return strings.TrimSpace(string(b))
}

// cpuStat returns the counters of cpu.stat.
func cpuStat() map[string]int64 {
	m := map[string]int64{}
	for _, line := range strings.Split(read("cpu.stat"), "\n") {
		f := strings.Fields(line)
		if len(f) == 2 {
			m[f[0]], _ = strconv.ParseInt(f[1], 10, 64)
		}
	}
	return m
}

func info() {
	godebug := ""
	if bi, ok := debug.ReadBuildInfo(); ok {
		for _, s := range bi.Settings {
			if s.Key == "DefaultGODEBUG" {
				// Only the two settings that Go 1.25 added for GOMAXPROCS.
				for _, kv := range strings.Split(s.Value, ",") {
					if strings.HasPrefix(kv, "containermaxprocs=") || strings.HasPrefix(kv, "updatemaxprocs=") {
						godebug += kv + " "
					}
				}
			}
		}
	}
	lim := "none"
	if l := debug.SetMemoryLimit(-1); l != math.MaxInt64 {
		lim = fmt.Sprintf("%d MiB", l>>20)
	}
	if godebug == "" {
		godebug = "(none: the Go 1.25 defaults)"
	}
	fmt.Printf("%s NumCPU=%d GOMAXPROCS=%d GODEBUG defaults: %s\n", runtime.Version(), runtime.NumCPU(), runtime.GOMAXPROCS(0), strings.TrimSpace(godebug))
	fmt.Printf("cpu.max=%q memory.max=%q GOMEMLIMIT: %s\n", read("cpu.max"), read("memory.max"), lim)
}

func spin(secs int) {
	info()
	before := cpuStat()
	var done atomic.Bool
	for i := 0; i < 4; i++ {
		go func() {
			n := 0
			for !done.Load() {
				n++
			}
		}()
	}
	// The heartbeat sleeps 1 ms and records how late it wakes. While the cgroup
	// is throttled no thread of the process runs, so the lateness is the stall.
	var late []float64
	end := time.Now().Add(time.Duration(secs) * time.Second)
	for time.Now().Before(end) {
		t := time.Now()
		time.Sleep(time.Millisecond)
		late = append(late, float64(time.Since(t)-time.Millisecond)/1e6)
	}
	done.Store(true)
	after := cpuStat()
	sort.Float64s(late)
	d := func(k string) int64 { return after[k] - before[k] }
	fmt.Printf("heartbeat lateness: p50 %.1f ms, p99 %.1f ms, max %.1f ms\n", late[len(late)/2], late[len(late)*99/100], late[len(late)-1])
	fmt.Printf("cpu.stat over %d s: nr_periods %d, nr_throttled %d\n", secs, d("nr_periods"), d("nr_throttled"))
}

var sink []byte

func mem(liveMiB, secs int) {
	info()
	live := make([][]byte, liveMiB)
	for i := range live {
		live[i] = make([]byte, 1<<20)
		for j := 0; j < len(live[i]); j += 4096 {
			live[i][j] = 1
		}
	}
	fmt.Printf("live data %d MiB, memory.current %d MiB\n", liveMiB, cur()>>20)
	var peak int64
	end := time.Now().Add(time.Duration(secs) * time.Second)
	for i := 0; time.Now().Before(end); i++ {
		sink = make([]byte, 1<<20) // 1 MiB of garbage
		sink[0] = 1
		time.Sleep(5 * time.Millisecond) // about 200 MiB of garbage a second
		if i%8 == 0 {
			if c := cur(); c > peak {
				peak = c
			}
		}
	}
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	fmt.Printf("survived %d s: GC cycles %d, peak memory.current %d MiB, memory.events: %s\n", secs, ms.NumGC, peak>>20, strings.ReplaceAll(read("memory.events"), "\n", " "))
	runtime.KeepAlive(live)
}

func cur() int64 {
	v, _ := strconv.ParseInt(read("memory.current"), 10, 64)
	return v
}

func main() {
	arg := func(i int) int {
		n, _ := strconv.Atoi(os.Args[i])
		return n
	}
	switch {
	case len(os.Args) == 2 && os.Args[1] == "info":
		info()
	case len(os.Args) == 3 && os.Args[1] == "spin":
		spin(arg(2))
	case len(os.Args) == 4 && os.Args[1] == "mem":
		mem(arg(2), arg(3))
	default:
		fmt.Fprintln(os.Stderr, "usage: gorun info | spin SECONDS | mem MIB SECONDS")
		os.Exit(2)
	}
}
