// collect writes a support bundle, or counts a marker in files.
//
//	collect -kubeconfig K -namespace NS -out bundle.tar.gz
//	collect -marker TEXT FILE...     (looks inside tar.gz, base64 and gzip)
package main

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"maps"
	"os"
	"slices"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/tools/clientcmd"

	"bookstore.example/ship-to-customer/internal/collect"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "collect:", err)
		os.Exit(1)
	}
}

func run() error {
	kubeconfig := flag.String("kubeconfig", "", "the installer's kubeconfig")
	ns := flag.String("namespace", "", "the product's namespace")
	out := flag.String("out", "support-bundle.tar.gz", "file to write")
	marker := flag.String("marker", "", "count this text in the given files instead")
	flag.Parse()
	if *marker != "" {
		return scan(*marker, flag.Args())
	}
	if *kubeconfig == "" || *ns == "" {
		return errors.New("-kubeconfig and -namespace are required")
	}
	cfg, err := clientcmd.BuildConfigFromFlags("", *kubeconfig)
	if err != nil {
		return err
	}
	c, err := kubernetes.NewForConfig(cfg)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	tail := int64(200)
	logs := func(ctx context.Context, namespace, pod, container string, previous bool) ([]byte, error) {
		return c.CoreV1().Pods(namespace).GetLogs(pod, &corev1.PodLogOptions{Container: container, Previous: previous, TailLines: &tail}).DoRaw(ctx)
	}
	b, err := collect.Collect(ctx, c, *ns, logs, collect.Limits{})
	if err != nil {
		return err
	}
	var buf bytes.Buffer
	z := gzip.NewWriter(&buf)
	t := tar.NewWriter(z)
	for _, name := range slices.Sorted(maps.Keys(b.Files)) {
		data := b.Files[name]
		if err := t.WriteHeader(&tar.Header{Name: "support-bundle/" + name, Mode: 0o600, Size: int64(len(data)), ModTime: time.Now()}); err != nil {
			return err
		}
		if _, err := t.Write(data); err != nil {
			return err
		}
	}
	if err := errors.Join(t.Close(), z.Close()); err != nil {
		return err
	}
	if err := os.WriteFile(*out, buf.Bytes(), 0o600); err != nil {
		return err
	}
	fmt.Printf("wrote %d files, %d bytes compressed\n", len(b.Files), buf.Len())
	return nil
}

// scan prints the count per file and the total. It exits 0 either way: the
// caller decides what number it wanted.
func scan(marker string, files []string) error {
	total := 0
	report := func(name string, data []byte) {
		if n := collect.Count(data, marker); n > 0 {
			fmt.Printf("  %d in %s\n", n, name)
			total += n
		}
	}
	for _, f := range files {
		data, err := os.ReadFile(f)
		if err != nil {
			return err
		}
		if !strings.HasSuffix(f, ".tar.gz") {
			report(f, data)
			continue
		}
		z, err := gzip.NewReader(bytes.NewReader(data))
		if err != nil {
			return err
		}
		t := tar.NewReader(z)
		for {
			h, err := t.Next()
			if errors.Is(err, io.EOF) {
				break
			} else if err != nil {
				return err
			}
			entry, err := io.ReadAll(t)
			if err != nil {
				return err
			}
			report(h.Name, entry)
		}
	}
	fmt.Printf("marker found %d times\n", total)
	return nil
}
