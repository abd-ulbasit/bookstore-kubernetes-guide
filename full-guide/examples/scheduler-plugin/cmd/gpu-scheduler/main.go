// Command gpu-scheduler is kube-scheduler with the plugins of package gpuwhole
// compiled in. A plugin cannot be loaded into a running scheduler: it is Go
// code linked into a scheduler binary, so adding one means shipping a second
// binary (or replacing the first).
package main

import (
	"os"

	"k8s.io/component-base/cli"
	_ "k8s.io/component-base/logs/json/register"
	"k8s.io/kubernetes/cmd/kube-scheduler/app"

	"bookstore.example/scheduler-plugin/internal/gpuwhole"
)

func main() {
	var options []app.Option
	for name, factory := range gpuwhole.Registry() {
		options = append(options, app.WithPlugin(name, factory))
	}
	os.Exit(cli.Run(app.NewSchedulerCommand(options...)))
}
