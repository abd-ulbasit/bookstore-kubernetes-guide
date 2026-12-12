// fakegpu is a fake kubelet device plugin and a pod-resources client, for the
// guide's lab 12-11. It advertises a count of made-up devices under one
// extended resource name, serves the kubelet's DevicePlugin gRPC service on a
// Unix socket, and sets an environment variable in each container that is
// given devices. It touches no hardware.
//
//	fakegpu plugin  [-resource example.com/gpu] [-count 4] [-dir DIR]
//	fakegpu podres  [-socket /var/lib/kubelet/pod-resources/kubelet.sock]
//
// Writing a device ID into the file "fake-gpu.unhealthy" beside the plugin's
// socket marks that device Unhealthy in the next ListAndWatch message.
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/protobuf/encoding/protojson"
	dp "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
	pr "k8s.io/kubelet/pkg/apis/podresources/v1"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: fakegpu plugin|podres [flags]")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "plugin":
		runPlugin(os.Args[2:])
	case "podres":
		runPodRes(os.Args[2:])
	default:
		fmt.Fprintln(os.Stderr, "usage: fakegpu plugin|podres [flags]")
		os.Exit(2)
	}
}

type plugin struct {
	dp.UnimplementedDevicePluginServer
	resource      string
	count         int
	dir           string
	sockName      string
	unhealthyFile string
}

func (p *plugin) GetDevicePluginOptions(context.Context, *dp.Empty) (*dp.DevicePluginOptions, error) {
	log.Printf("GetDevicePluginOptions called")
	return &dp.DevicePluginOptions{}, nil
}

// devices returns the device list, with the IDs named in the unhealthy file
// marked Unhealthy.
func (p *plugin) devices() ([]*dp.Device, string) {
	bad := map[string]bool{}
	raw, _ := os.ReadFile(filepath.Join(p.dir, p.unhealthyFile))
	for _, id := range strings.Fields(string(raw)) {
		bad[id] = true
	}
	var out []*dp.Device
	var sig []string
	for i := 0; i < p.count; i++ {
		id := fmt.Sprintf("gpu-%d", i)
		h := dp.Healthy
		if bad[id] {
			h = dp.Unhealthy
		}
		out = append(out, &dp.Device{ID: id, Health: h})
		sig = append(sig, id+"="+h)
	}
	return out, strings.Join(sig, ",")
}

func (p *plugin) ListAndWatch(_ *dp.Empty, s dp.DevicePlugin_ListAndWatchServer) error {
	log.Printf("ListAndWatch: stream opened")
	last := ""
	for {
		devs, sig := p.devices()
		if sig != last {
			if err := s.Send(&dp.ListAndWatchResponse{Devices: devs}); err != nil {
				log.Printf("ListAndWatch: stream closed: %v", err)
				return err
			}
			log.Printf("ListAndWatch: sent %s", sig)
			last = sig
		}
		select {
		case <-s.Context().Done():
			log.Printf("ListAndWatch: stream closed by the kubelet")
			return nil
		case <-time.After(time.Second):
		}
	}
}

func (p *plugin) Allocate(_ context.Context, req *dp.AllocateRequest) (*dp.AllocateResponse, error) {
	resp := &dp.AllocateResponse{}
	for _, c := range req.ContainerRequests {
		ids := append([]string(nil), c.DevicesIds...)
		sort.Strings(ids)
		log.Printf("Allocate: container asks for %v", ids)
		resp.ContainerResponses = append(resp.ContainerResponses, &dp.ContainerAllocateResponse{
			Envs:        map[string]string{"FAKE_GPU_VISIBLE_DEVICES": strings.Join(ids, ",")},
			Annotations: map[string]string{"example.com/fake-gpu-ids": strings.Join(ids, ",")},
		})
	}
	return resp, nil
}

func (p *plugin) PreStartContainer(context.Context, *dp.PreStartContainerRequest) (*dp.PreStartContainerResponse, error) {
	return &dp.PreStartContainerResponse{}, nil
}

func (p *plugin) GetPreferredAllocation(context.Context, *dp.PreferredAllocationRequest) (*dp.PreferredAllocationResponse, error) {
	return &dp.PreferredAllocationResponse{}, nil
}

// serve listens on the plugin socket, starts gRPC, registers with the kubelet,
// and returns when the socket file disappears or the kubelet's socket is replaced.
func (p *plugin) serve() error {
	sock := filepath.Join(p.dir, p.sockName)
	os.Remove(sock)
	l, err := net.Listen("unix", sock)
	if err != nil {
		return err
	}
	srv := grpc.NewServer()
	dp.RegisterDevicePluginServer(srv, p)
	var wg sync.WaitGroup
	wg.Add(1)
	go func() { defer wg.Done(); srv.Serve(l) }()
	defer func() { srv.Stop(); wg.Wait() }()

	kubeletSock := filepath.Join(p.dir, "kubelet.sock")
	conn, err := grpc.NewClient("unix://"+kubeletSock, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		return err
	}
	defer conn.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_, err = dp.NewRegistrationClient(conn).Register(ctx, &dp.RegisterRequest{
		Version:      dp.Version,
		Endpoint:     p.sockName,
		ResourceName: p.resource,
	})
	if err != nil {
		return fmt.Errorf("register: %w", err)
	}
	log.Printf("Register: kubelet accepted %s (API %s, endpoint %s)", p.resource, dp.Version, p.sockName)
	ino := inode(kubeletSock)
	for {
		time.Sleep(2 * time.Second)
		if _, err := os.Stat(sock); err != nil {
			log.Printf("plugin socket is gone; registering again")
			return nil
		}
		if inode(kubeletSock) != ino {
			log.Printf("kubelet socket was replaced; registering again")
			return nil
		}
	}
}

func inode(path string) uint64 {
	fi, err := os.Stat(path)
	if err != nil {
		return 0
	}
	return sysInode(fi)
}

func runPlugin(args []string) {
	fs := flag.NewFlagSet("plugin", flag.ExitOnError)
	p := &plugin{sockName: "fake-gpu.sock", unhealthyFile: "fake-gpu.unhealthy"}
	fs.StringVar(&p.resource, "resource", "example.com/gpu", "extended resource name to advertise")
	fs.IntVar(&p.count, "count", 4, "number of fake devices")
	fs.StringVar(&p.dir, "dir", dp.DevicePluginPath, "the kubelet's device-plugins directory")
	fs.Parse(args)
	log.SetFlags(log.LstdFlags | log.LUTC)
	for {
		if err := p.serve(); err != nil {
			log.Printf("serve: %v; trying again in 3s", err)
			time.Sleep(3 * time.Second)
		}
	}
}

func runPodRes(args []string) {
	fs := flag.NewFlagSet("podres", flag.ExitOnError)
	sock := fs.String("socket", "/var/lib/kubelet/pod-resources/kubelet.sock", "the kubelet's pod-resources socket")
	fs.Parse(args)
	conn, err := grpc.NewClient("unix://"+*sock, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		log.Fatal(err)
	}
	defer conn.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	c := pr.NewPodResourcesListerClient(conn)
	l, err := c.List(ctx, &pr.ListPodResourcesRequest{})
	if err != nil {
		log.Fatalf("List: %v", err)
	}
	a, err := c.GetAllocatableResources(ctx, &pr.AllocatableResourcesRequest{})
	if err != nil {
		log.Fatalf("GetAllocatableResources: %v", err)
	}
	m := protojson.MarshalOptions{Indent: "  "}
	lb, _ := m.Marshal(l)
	ab, _ := m.Marshal(a)
	fmt.Printf("{\"list\": %s, \"allocatable\": %s}\n", lb, ab)
}
