// preflight checks a customer's cluster before an install. It is read only.
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/tools/clientcmd"

	"bookstore.example/ship-to-customer/internal/preflight"
	"bookstore.example/ship-to-customer/internal/release"
)

func main() {
	ok, err := run()
	if err != nil {
		fmt.Fprintln(os.Stderr, "preflight:", err)
		os.Exit(2)
	}
	if !ok {
		os.Exit(1)
	}
}

func run() (bool, error) {
	kubeconfig := flag.String("kubeconfig", "", "the installer's kubeconfig (required)")
	ns := flag.String("namespace", "", "the namespace to install into (required)")
	manifest := flag.String("manifest", "", "output of helm template for this install (required)")
	size := flag.String("size", "", "the size file, which states its minimum (required)")
	registry := flag.String("registry", "", "base URL of the registry, for example http://127.0.0.1:5001 (required)")
	images := flag.String("images", "", "images.lock from the bundle (required)")
	lo := flag.String("min-version", "1.35", "oldest supported Kubernetes minor")
	hi := flag.String("max-version", "1.37", "newest supported Kubernetes minor")
	flag.Parse()
	for _, v := range []*string{kubeconfig, ns, manifest, size, registry, images} {
		if *v == "" {
			flag.Usage()
			return false, fmt.Errorf("a required flag is missing")
		}
	}
	in := preflight.Input{Namespace: *ns, Registry: strings.TrimSuffix(*registry, "/"), MinVersion: *lo, MaxVersion: *hi}
	data, err := os.ReadFile(*manifest)
	if err != nil {
		return false, err
	}
	if in.Objects, err = release.Parse(data); err != nil {
		return false, err
	}
	if in.Need, err = release.ReadSize(*size); err != nil {
		return false, err
	}
	lock, err := os.ReadFile(*images)
	if err != nil {
		return false, err
	}
	// images.lock has one "NAME sha256:DIGEST KEYS" line per image.
	list, err := release.ParseList(string(lock))
	if err != nil {
		return false, err
	}
	for _, e := range list {
		in.Images = append(in.Images, preflight.Ref{Repository: "bookstore/" + e.Name, Digest: e.Source})
	}
	// Only the named file: never fall back to the operator's own kubeconfig,
	// which may be an administrator's.
	cfg, err := clientcmd.BuildConfigFromFlags("", *kubeconfig)
	if err != nil {
		return false, err
	}
	c, err := kubernetes.NewForConfig(cfg)
	if err != nil {
		return false, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	ok := true
	for _, r := range preflight.Run(ctx, c, in) {
		if r.OK {
			fmt.Printf("PASS %-13s %s\n", r.Check, r.Detail)
			continue
		}
		ok = false
		fmt.Printf("FAIL %-13s %s\n     %-13s %s\n", r.Check, r.Detail, "to do:", r.Fix)
	}
	return ok, nil
}
