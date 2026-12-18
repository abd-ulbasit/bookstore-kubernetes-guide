// shelfctl: a small client-go tool, not a controller. It lists Shelves with the
// dynamic client (the CRD has no generated Go client), watches them, applies
// one with server-side apply, and lists ConfigMaps with the typed clientset.
//
//	shelfctl list  NAMESPACE
//	shelfctl watch NAMESPACE SECONDS
//	shelfctl apply NAMESPACE NAME TITLE SECRET
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"time"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/watch"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/tools/clientcmd"
	"k8s.io/utils/ptr"
)

var shelves = schema.GroupVersionResource{Group: "lab.bookstore.example", Version: "v1alpha1", Resource: "shelves"}

func main() {
	if len(os.Args) < 3 {
		fmt.Fprintln(os.Stderr, "usage: shelfctl list|watch|apply NAMESPACE ...")
		os.Exit(2)
	}
	// Kubeconfig as kubectl finds it: $KUBECONFIG, then ~/.kube/config. In a
	// Pod, use rest.InClusterConfig() instead.
	cfg, err := clientcmd.NewNonInteractiveDeferredLoadingClientConfig(
		clientcmd.NewDefaultClientConfigLoadingRules(), &clientcmd.ConfigOverrides{}).ClientConfig()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	cfg.QPS, cfg.Burst = 20, 40 // the client-side limit: 5 and 10 if left unset
	cfg.UserAgent = "shelfctl/lab"
	dyn := dynamic.NewForConfigOrDie(cfg)
	typed := kubernetes.NewForConfigOrDie(cfg)
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	ns := os.Args[2]

	switch os.Args[1] {
	case "list":
		list, err := dyn.Resource(shelves).Namespace(ns).List(ctx, metav1.ListOptions{})
		die(err)
		for _, s := range list.Items {
			ready, _, _ := unstructured.NestedString(readyCondition(&s), "status")
			fmt.Printf("shelf %-10s generation=%d ready=%s\n", s.GetName(), s.GetGeneration(), ready)
		}
		cms, err := typed.CoreV1().ConfigMaps(ns).List(ctx, metav1.ListOptions{LabelSelector: "app.kubernetes.io/managed-by=shelf-controller"})
		die(err)
		for _, cm := range cms.Items {
			fmt.Printf("configmap %-15s data=%v\n", cm.Name, cm.Data)
		}
	case "watch":
		secs, _ := strconv.Atoi(os.Args[3])
		ctx, cancel := context.WithTimeout(ctx, time.Duration(secs)*time.Second)
		defer cancel()
		// A streaming list: the existing objects arrive as ADDED events, then a
		// BOOKMARK marks the end of the initial state. One request, no LIST.
		w, err := dyn.Resource(shelves).Namespace(ns).Watch(ctx, metav1.ListOptions{
			AllowWatchBookmarks:  true,
			SendInitialEvents:    ptr.To(true),
			ResourceVersionMatch: metav1.ResourceVersionMatchNotOlderThan,
		})
		die(err)
		defer w.Stop()
		for ev := range w.ResultChan() {
			if o, ok := ev.Object.(*unstructured.Unstructured); ok && ev.Type == watch.Bookmark {
				fmt.Printf("%-9s initial-events-end=%s rv=%s\n", ev.Type, o.GetAnnotations()["k8s.io/initial-events-end"], o.GetResourceVersion())
			} else if ok {
				ready, _, _ := unstructured.NestedString(readyCondition(o), "status")
				fmt.Printf("%-9s %-10s rv=%s ready=%s\n", ev.Type, o.GetName(), o.GetResourceVersion(), ready)
			}
		}
	case "apply":
		name, title, secret := os.Args[3], os.Args[4], os.Args[5]
		body, _ := json.Marshal(map[string]any{
			"apiVersion": shelves.GroupVersion().String(), "kind": "Shelf",
			"metadata": map[string]any{"name": name, "namespace": ns},
			"spec":     map[string]any{"title": title, "isbnSecret": secret},
		})
		// Server-side apply: one field manager name, and force on conflicts
		// because this tool owns the fields it sends.
		out, err := dyn.Resource(shelves).Namespace(ns).Patch(ctx, name, types.ApplyPatchType, body,
			metav1.PatchOptions{FieldManager: "shelfctl", Force: ptr.To(true)})
		die(err)
		fmt.Printf("applied shelf/%s generation=%d resourceVersion=%s\n", out.GetName(), out.GetGeneration(), out.GetResourceVersion())
	}
}

func readyCondition(u *unstructured.Unstructured) map[string]any {
	conds, _, _ := unstructured.NestedSlice(u.Object, "status", "conditions")
	for _, c := range conds {
		if m, ok := c.(map[string]any); ok && m["type"] == "Ready" {
			return m
		}
	}
	return map[string]any{"status": "(none yet)"}
}

func die(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, "shelfctl:", err)
		os.Exit(1)
	}
}
