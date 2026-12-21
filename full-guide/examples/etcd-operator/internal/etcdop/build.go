package etcdop

import (
	"strings"

	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
	"k8s.io/utils/ptr"
)

const (
	uid          = 65532
	memberSA     = "etcd-member"
	pkiMount     = "/etc/etcd/pki"
	labelCluster = "etcd.lab.bookstore.example/cluster"
	labelMember  = "etcd.lab.bookstore.example/member"
)

func clusterLabels(c *EtcdCluster) map[string]string {
	return map[string]string{"app.kubernetes.io/name": "etcd", labelCluster: c.Name}
}

func memberLabels(c *EtcdCluster, member string) map[string]string {
	l := clusterLabels(c)
	l[labelMember] = member
	return l
}

func ownerRef(c *EtcdCluster) metav1.OwnerReference {
	return *metav1.NewControllerRef(c, GroupVersion.WithKind("EtcdCluster"))
}

func pvcName(member string) string { return "data-" + member }

func buildService(c *EtcdCluster) *corev1.Service {
	return &corev1.Service{
		ObjectMeta: metav1.ObjectMeta{Name: c.Name, Namespace: c.Namespace, Labels: clusterLabels(c), OwnerReferences: []metav1.OwnerReference{ownerRef(c)}},
		Spec: corev1.ServiceSpec{
			ClusterIP: corev1.ClusterIPNone, Selector: clusterLabels(c),
			// Peers must find each other before any of them is Ready.
			PublishNotReadyAddresses: true,
			Ports:                    []corev1.ServicePort{{Name: "client", Port: 2379}, {Name: "peer", Port: 2380}},
		},
	}
}

// buildClientService is the address applications and the backup Job use. It
// names Ready Pods only.
func buildClientService(c *EtcdCluster) *corev1.Service {
	return &corev1.Service{
		ObjectMeta: metav1.ObjectMeta{Name: c.Name + "-client", Namespace: c.Namespace, Labels: clusterLabels(c), OwnerReferences: []metav1.OwnerReference{ownerRef(c)}},
		Spec:       corev1.ServiceSpec{Selector: clusterLabels(c), Ports: []corev1.ServicePort{{Name: "client", Port: 2379}}},
	}
}

// buildPDB keeps a quorum of members available through voluntary disruption:
// minAvailable is the quorum of the voting members, not a share of the Pods.
func buildPDB(c *EtcdCluster, voting int) *policyv1.PodDisruptionBudget {
	min := intstr.FromInt32(int32(Quorum(voting)))
	return &policyv1.PodDisruptionBudget{
		ObjectMeta: metav1.ObjectMeta{Name: c.Name, Namespace: c.Namespace, Labels: clusterLabels(c), OwnerReferences: []metav1.OwnerReference{ownerRef(c)}},
		Spec: policyv1.PodDisruptionBudgetSpec{
			MinAvailable:               &min,
			Selector:                   &metav1.LabelSelector{MatchLabels: clusterLabels(c)},
			UnhealthyPodEvictionPolicy: ptr.To(policyv1.IfHealthyBudget),
		},
	}
}

func buildPVC(c *EtcdCluster, member string) *corev1.PersistentVolumeClaim {
	return &corev1.PersistentVolumeClaim{
		ObjectMeta: metav1.ObjectMeta{Name: pvcName(member), Namespace: c.Namespace, Labels: memberLabels(c, member), OwnerReferences: []metav1.OwnerReference{ownerRef(c)}},
		Spec: corev1.PersistentVolumeClaimSpec{
			AccessModes: []corev1.PersistentVolumeAccessMode{corev1.ReadWriteOnce},
			Resources:   corev1.VolumeResourceRequirements{Requests: corev1.ResourceList{corev1.ResourceStorage: resource.MustParse(c.Spec.StorageSize)}},
		},
	}
}

func baselineContainerSC() *corev1.SecurityContext {
	return &corev1.SecurityContext{
		AllowPrivilegeEscalation: ptr.To(false), ReadOnlyRootFilesystem: ptr.To(true),
		Capabilities: &corev1.Capabilities{Drop: []corev1.Capability{"ALL"}},
	}
}

func baselinePodSC() *corev1.PodSecurityContext {
	return &corev1.PodSecurityContext{
		RunAsNonRoot: ptr.To(true), RunAsUser: ptr.To[int64](uid), RunAsGroup: ptr.To[int64](uid), FSGroup: ptr.To[int64](uid),
		SeccompProfile: &corev1.SeccompProfile{Type: corev1.SeccompProfileTypeRuntimeDefault},
	}
}

func tlsVolume(secret string) corev1.Volume {
	return corev1.Volume{Name: "pki", VolumeSource: corev1.VolumeSource{Secret: &corev1.SecretVolumeSource{SecretName: secret}}}
}

// initialCluster lists name=peerURL for every name, the form --initial-cluster takes.
func initialCluster(n Naming, names []string) string {
	var p []string
	for _, nm := range names {
		p = append(p, nm+"="+n.Peer(nm))
	}
	return strings.Join(p, ",")
}

// buildPod makes one member's Pod. state is "new" for the first members of a
// cluster and "existing" for every later one, and for a restart.
func buildPod(c *EtcdCluster, n Naming, member, state string, names []string) *corev1.Pod {
	ctl := func(k, v string) corev1.EnvVar { return corev1.EnvVar{Name: k, Value: v} }
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: member, Namespace: c.Namespace, Labels: memberLabels(c, member), OwnerReferences: []metav1.OwnerReference{ownerRef(c)}},
		Spec: corev1.PodSpec{
			ServiceAccountName:           memberSA,
			AutomountServiceAccountToken: ptr.To(false),
			Hostname:                     member,
			Subdomain:                    c.Name,
			SecurityContext:              baselinePodSC(),
			Containers: []corev1.Container{{
				Name:  "etcd",
				Image: c.Spec.Image,
				Args: []string{
					"etcd", "--name=" + member, "--data-dir=/var/lib/etcd/data",
					"--listen-client-urls=https://0.0.0.0:2379", "--advertise-client-urls=" + n.Client(member),
					"--listen-peer-urls=https://0.0.0.0:2380", "--initial-advertise-peer-urls=" + n.Peer(member),
					"--listen-metrics-urls=http://0.0.0.0:2381",
					"--initial-cluster=" + initialCluster(n, names), "--initial-cluster-state=" + state,
					"--initial-cluster-token=" + c.Namespace + "-" + c.Name,
					"--quota-backend-bytes=134217728",
					// One certificate serves every member in this lab, and etcd refuses a peer
					// whose certificate names are not the names its address resolves to, so the
					// peer SAN check is skipped. Production issues one certificate per member
					// (cert-manager, per Pod) and leaves the check on.
					"--client-cert-auth", "--trusted-ca-file=" + pkiMount + "/ca.crt", "--cert-file=" + pkiMount + "/tls.crt", "--key-file=" + pkiMount + "/tls.key",
					"--peer-client-cert-auth", "--peer-skip-client-san-verification", "--peer-trusted-ca-file=" + pkiMount + "/ca.crt", "--peer-cert-file=" + pkiMount + "/tls.crt", "--peer-key-file=" + pkiMount + "/tls.key",
				},
				// etcdctl inside the Pod reads these, so kubectl exec needs no flags.
				Env: []corev1.EnvVar{ctl("ETCDCTL_ENDPOINTS", "https://localhost:2379"), ctl("ETCDCTL_CACERT", pkiMount+"/ca.crt"),
					ctl("ETCDCTL_CERT", pkiMount+"/tls.crt"), ctl("ETCDCTL_KEY", pkiMount+"/tls.key")},
				Ports: []corev1.ContainerPort{{Name: "client", ContainerPort: 2379}, {Name: "peer", ContainerPort: 2380}},
				// A learner is not ready to serve reads, and still has to be a Ready
				// Pod while it catches up, so the learner check is excluded.
				ReadinessProbe: &corev1.Probe{ProbeHandler: corev1.ProbeHandler{HTTPGet: &corev1.HTTPGetAction{Path: "/readyz?exclude=non_learner", Port: intstr.FromInt32(2381)}}, PeriodSeconds: 5},
				LivenessProbe:  &corev1.Probe{ProbeHandler: corev1.ProbeHandler{HTTPGet: &corev1.HTTPGetAction{Path: "/livez", Port: intstr.FromInt32(2381)}}, PeriodSeconds: 10, FailureThreshold: 6},
				Resources: corev1.ResourceRequirements{
					Requests: corev1.ResourceList{corev1.ResourceCPU: resource.MustParse("20m"), corev1.ResourceMemory: resource.MustParse("64Mi")},
					Limits:   corev1.ResourceList{corev1.ResourceMemory: resource.MustParse("256Mi")},
				},
				SecurityContext: baselineContainerSC(),
				VolumeMounts: []corev1.VolumeMount{
					{Name: "data", MountPath: "/var/lib/etcd"}, {Name: "pki", MountPath: pkiMount, ReadOnly: true}, {Name: "tmp", MountPath: "/tmp"},
				},
			}},
			Volumes: []corev1.Volume{
				{Name: "data", VolumeSource: corev1.VolumeSource{PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: pvcName(member)}}},
				tlsVolume(c.Spec.TLSSecret),
				{Name: "tmp", VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}}},
			},
		},
	}
}

func backupPVC(c *EtcdCluster) *corev1.PersistentVolumeClaim {
	p := buildPVC(c, "backup")
	p.Name = c.Name + "-backup"
	return p
}

// buildBackup is a CronJob whose Job takes a snapshot with etcdctl, then reads
// it back with etcdutl and prints its hash, revision and size. The snapshot goes
// to a volume of its own; etcdctl writes a temporary file and renames it, so a
// failed run leaves the last good snapshot in place.
func buildBackup(c *EtcdCluster, n Naming) *batchv1.CronJob {
	ctl := func(k, v string) corev1.EnvVar { return corev1.EnvVar{Name: k, Value: v} }
	mounts := []corev1.VolumeMount{{Name: "pki", MountPath: pkiMount, ReadOnly: true}, {Name: "backup", MountPath: "/backup"}, {Name: "tmp", MountPath: "/tmp"}}
	res := corev1.ResourceRequirements{
		Requests: corev1.ResourceList{corev1.ResourceCPU: resource.MustParse("10m"), corev1.ResourceMemory: resource.MustParse("32Mi")},
		Limits:   corev1.ResourceList{corev1.ResourceMemory: resource.MustParse("128Mi")},
	}
	return &batchv1.CronJob{
		ObjectMeta: metav1.ObjectMeta{Name: c.Name + "-backup", Namespace: c.Namespace, Labels: clusterLabels(c), OwnerReferences: []metav1.OwnerReference{ownerRef(c)}},
		Spec: batchv1.CronJobSpec{
			Schedule: c.Spec.Backup.Schedule, ConcurrencyPolicy: batchv1.ForbidConcurrent,
			SuccessfulJobsHistoryLimit: ptr.To[int32](2), FailedJobsHistoryLimit: ptr.To[int32](2),
			JobTemplate: batchv1.JobTemplateSpec{Spec: batchv1.JobSpec{
				BackoffLimit: ptr.To[int32](1), ActiveDeadlineSeconds: ptr.To[int64](300),
				Template: corev1.PodTemplateSpec{Spec: corev1.PodSpec{
					RestartPolicy: corev1.RestartPolicyNever, ServiceAccountName: memberSA, AutomountServiceAccountToken: ptr.To(false),
					SecurityContext: baselinePodSC(),
					InitContainers: []corev1.Container{{
						Name: "snapshot", Image: c.Spec.Image, SecurityContext: baselineContainerSC(), Resources: res, VolumeMounts: mounts,
						Command: []string{"etcdctl", "snapshot", "save", "/backup/snapshot.db"},
						Env: []corev1.EnvVar{ctl("ETCDCTL_ENDPOINTS", "https://"+c.Name+"-client."+c.Namespace+".svc:2379"), ctl("ETCDCTL_CACERT", pkiMount+"/ca.crt"),
							ctl("ETCDCTL_CERT", pkiMount+"/tls.crt"), ctl("ETCDCTL_KEY", pkiMount+"/tls.key")},
					}},
					Containers: []corev1.Container{{
						Name: "verify", Image: c.Spec.Image, SecurityContext: baselineContainerSC(), Resources: res, VolumeMounts: mounts,
						Command: []string{"etcdutl", "snapshot", "status", "/backup/snapshot.db", "-w", "table"},
					}},
					Volumes: []corev1.Volume{
						tlsVolume(c.Spec.TLSSecret),
						{Name: "backup", VolumeSource: corev1.VolumeSource{PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: c.Name + "-backup"}}},
						{Name: "tmp", VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}}},
					},
				}},
			}},
		},
	}
}
