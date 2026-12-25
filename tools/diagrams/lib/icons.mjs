// Which icon and which role colour a box gets.
//
// ICONS is the list of names. RULES says which words in a title pick a name.
// Words match whole: "Pod" is found in "catalog Pod" and "Pods", never in
// "Podman". The start of the title decides; the line under it is read only for
// a product name. A box that no rule knows gets no icon, which is better than
// a wrong one. An author can set or remove one with a comment in the diagram,
// which GitHub and Mermaid ignore:
//
//     %% icon: nodeId redis
//     %% icon: nodeId none

import fs from "node:fs";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
export const KUBERNETES = new URL("../icons/kubernetes/", import.meta.url);

/** name: where its drawing comes from. A few have no rule and are there for authors. */
export const ICONS = {
  // Kubernetes icons, vendored in icons/kubernetes (NOTICE.md).
  ...from("k8s", `api sched c-m c-c-m kubelet k-proxy etcd control-plane node pod deploy rs sts ds job cronjob svc
    ing ep netpol cm secret sa role rb ns pv pvc sc vol crd hpa vpa quota limits`),
  // Product logos, from the npm packages.
  ...from("logos", `redis nginx helm prometheus grafana aws kubernetes jupyter jenkins gitlab=gitlab-icon
    postgres=postgresql rabbitmq=rabbitmq-icon kafka=kafka-icon traefik=traefik-proxy-icon envoy=envoy-icon
    argo=argo-icon terraform=terraform-icon crossplane=crossplane-icon github=github-icon docker=docker-icon
    vault=vault-icon sigstore=sigstore-icon otel=opentelemetry-icon slack=slack-icon pagerduty=pagerduty-icon
    s3=aws-s3 rds=aws-rds ec2=aws-ec2 eks=aws-eks iam=aws-iam kms=aws-kms elb=aws-elb route53=aws-route53
    cloudtrail=aws-cloudtrail cloudwatch=aws-cloudwatch sns=aws-sns gcp=google-cloud azure=azure-icon
    pytorch=pytorch-icon hugging-face=hugging-face-icon`),
  ...from("devicon", `istio cilium backstage harbor containerd keycloak kyverno falco thanos kubeflow knative
    loki=grafanaloki jaeger=jaegertracing opentofu flux=fluxcd`),
  // Plain glyphs from Lucide, drawn in the colour of the role.
  ...from("lucide", `activity app-window archive bell bot box boxes circle-check circle-question-mark circle-x clock cloud
    container cpu credit-card database file-text gauge git-branch git-pull-request globe gpu hard-drive key-round
    laptop list-ordered lock monitor network package refresh-cw route scale scroll-text search server shield-check
    siren terminal triangle-alert user users webhook workflow`),
};
function from(set, names) {
  return Object.fromEntries(names.trim().split(/\s+/).map((n) => {
    const [name, source = name] = n.split("=");
    return [name, `${set}:${source}`];
  }));
}

export const ROLES = ["client", "control", "workload", "data", "queue", "network", "security", "observe", "deliver", "infra"];

// role, icon, words. The first line that matches wins, table by table. A phrase
// with a capital letter matches as written ("Service" is the Kubernetes kind,
// "service" is any program); the others match in any case. A plural s is
// always allowed. `=` in front: the words that name the thing are exactly these;
// `^`: they start with these.

// Phrases that hold a word of a later table but mean something else.
const PHRASES = compile(`
client    terminal          ^kubectl; ^git push
client    app-window        client request; writers; readers
control   refresh-cw        =operators; external secrets operator; sealed secrets controller; node-repair; applicationset controller
network   istio             istio sidecar
observe   activity          node-exporter; kube-state-metrics; metrics-server; dcgm exporter; cadvisor
observe   triangle-alert    regression
infra     cpu               node kernel; linux kernel
data      hard-drive        csi driver; csi node plugin; csi plugin; csi controller; ebs-csi; ebs-csi node plugin; node-driver-registrar; node directories; csi-attacher; csi-provisioner; csi-resizer; csi-snapshotter
network   network           pod cidr; service cidr; node subnet; service mesh; gateway endpoint
network   route             service proxy
security  key-round         pod identity; workload identity; admin credential; =token; read-only token; token.actions.githubusercontent.com; oidc issuer; catalog leaf; workload intermediate; mesh intermediate
security  shield-check      in-cluster security; pod security admission; admission webhook; admission control; trivy operator
data      file-text         user values
client    user              operator action; platform-team operator; =operator; human operator; on-call; secondary on-call
control   hpa               managed HPA; HPA controller
workload  bot               model server; inferenceservice; vllm
workload  container         log sidecar; sidecar; init container; catalog container
deliver   workflow          CI Job; CI job; ci runner; ci scan; ci build
workload  pod               catalog replica
workload  ds                =node agent
network   gauge             rate limit
`);

// The Kubernetes kinds.
const KINDS = compile(`
workload  sts               StatefulSet
workload  ds                DaemonSet
workload  rs                ReplicaSet
workload  deploy            Deployment
workload  cronjob           CronJob
workload  job               Job; RayJob; TrainJob; JobSet
workload  pod               pod
network   ep                EndpointSlice; EndpointSlices; Endpoints
security  netpol            NetworkPolicy; NetworkPolicies
network   svc               Service
network   ing               Ingress
network   route             HTTPRoute; GatewayClass
data      pvc               persistentVolumeClaim; pvc
data      archive           VolumeSnapshot; VolumeSnapshotContent
data      pv                PersistentVolume; pv
data      sc                StorageClass
infra     cm                ConfigMap
security  secret            Secret
security  sa                ServiceAccount; SA
security  rb                RoleBinding; ClusterRoleBinding
security  role              ClusterRole; RBAC
control   quota             ResourceQuota
control   limits            LimitRange
control   crd               CustomResourceDefinition; crd; CompositeResourceDefinition; ExternalSecret; SealedSecret
control   vpa               VPA
control   hpa               HPA; HorizontalPodAutoscaler
infra     ns                Namespace; namespace
`);

// Products and programs. These are also looked for further on in a short title.
const PRODUCTS = compile(`
control   api               kube-apiserver; apiserver; api server; kubernetes api; k8s api
control   sched             kube-scheduler; default-scheduler
control   c-c-m             cloud-controller-manager
control   c-m               kube-controller-manager; controller manager; ctrl-mgr
control   kubelet           kubelet
network   k-proxy           kube-proxy
observe   bell              alertmanager
observe   otel              opentelemetry; otel; collector agent; collector gateway
observe   prometheus        prometheus; promql; pushgateway
observe   grafana           grafana
observe   loki              loki
observe   jaeger            jaeger
observe   thanos            thanos
observe   cloudtrail        cloudtrail
observe   cloudwatch        cloudwatch
observe   pagerduty         pagerduty
observe   slack             slack
security  vault             hashicorp vault; vault
security  keycloak          keycloak
security  sigstore          sigstore; cosign; fulcio; rekor
security  kyverno           kyverno
security  falco             falco; falcosidekick
security  kms               aws kms
security  iam               aws iam; aws sts; iam role
data      postgres          postgres; postgresql; pg_stat_statements; cnpg
data      redis             redis
data      rds               rds
data      s3                s3
data      harbor            harbor
data      hugging-face      hugging face
queue     rabbitmq          rabbitmq
queue     kafka             kafka
queue     sns               sns topic
deliver   argo              argo; argocd; app-argo-cd-self; Application; AppProject; ApplicationSet; WorkflowTemplate; Sensor
deliver   flux              flux
deliver   helm              helm
deliver   terraform         terraform; terraform.tfstate
deliver   opentofu          opentofu
deliver   crossplane        crossplane
deliver   github            github
deliver   gitlab            gitlab
deliver   jenkins           jenkins
deliver   docker            docker
deliver   backstage         backstage
network   istio             istio; istiod; ztunnel; waypoint
network   envoy             envoy
network   cilium            cilium; hubble
network   traefik           traefik
network   nginx             nginx
network   route53           route 53; route53
network   elb               alb; nlb; elb
infra     containerd        containerd
infra     eks               eks
infra     ec2               ec2
infra     gcp               google cloud; gcp
infra     azure             azure; aks
infra     aws               aws
workload  jupyter           jupyterhub; jupyter
workload  pytorch           pytorch; pytorchjob; torchrun
workload  kubeflow          kubeflow
workload  knative           knative
`);

// Plain words, last.
const WORDS = compile(`
client    terminal          kubectl; crictl; kubeadm upgrade; cli; git push; terminal; shell; editor
client    laptop            laptop
workload  monitor           storefront; frontend
workload  search            =search; search service
workload  box               =catalog; =orders; payments-worker; payments-gateway; =recommendations; recommendations api; =events; =payments; webhook-receiver; orders-service; outbox-publisher; reviews-api; catalog-blue; catalog-green; catalog canary; payments-webhook-receiver
control   refresh-cw        operator; controller; ctrl; reconciler; reconcile; karpenter; keda; kueue; kuberay; autoscaler; descheduler; informer; kured
control   etcd              etcd
control   sched             scheduler
control   control-plane     control plane; control-plane
network   scale             load balancer; lb; vip
network   route             gateway; nat; conntrack; proxy; transit gateway
network   globe             dns; coredns; kube-dns; cdn; internet
client    user              user; you; people; person; customer; browser; shopper; developer; dev; engineer; attacker; admin; administrator; reader; moderator; human; approver; reviewer; auditor; responder; team
client    app-window        client; caller; writer
network   network           cni; vpc; vnet; subnet; eni; nic; eth0; network; macvlan
data      vol               volume; emptyDir; hostPath
infra     container         container runtime; runc; container
infra     gpu               gpu; device plugin; nvidia; nvidia.com/gpu
infra     node              node
infra     cpu               kernel; cpu; cgroup
infra     server            =server; velero server; spire server; tool server; repo-server; machine; vm; bare metal; virtual machine; rack a1; rack a2; rack b1; rack b2; host a1; host a2; host b1; host b2
infra     kubernetes        cluster; kubernetes
infra     cloud             cloud provider api; cloud api; cloud sts; cloud sdk
security  shield-check      admission; =policy; waf; coraza; opa; gatekeeper; psa; authorizationpolicy; trivy; scanner; guardduty; security hub
security  webhook           webhook
security  key-round         authn; authz; tls; certificate; sts; irsa; kek; dek; pki; oidc; cert-manager; spire agent
security  lock              encryption provider; sops
queue     list-ordered      queue; workqueue; activeq; backoffq; unschedulableq; localqueue; clusterqueue
observe   bell              alert; pager
observe   siren             incident
observe   search            meilisearch
observe   activity          metric; trace; servicemonitor; slo; sli; recording rule
observe   scroll-text       log; fluent bit; alloy
deliver   git-pull-request  pull request; pr
deliver   git-branch        git; gitops; gitea; repository; repo
deliver   archive           registry; ecr; mlflow
deliver   package           image; chart; sbom; artifact; bundle
infra     cloud             =cloud
deliver   workflow          ci; pipeline; build; runner
workload  bot               predictor; engine; llm
data      database          database; db; tsdb; =store; object store; object storage; bucket; tempo
data      hard-drive        disk; ebs; storage; storage backend
data      file-text         =file; history file; workflow file; mounted file; sentinel file; kubeconfig; yaml; rendered manifest
observe   clock             =schedule; timer
client    credit-card       stripe; price; cost; bill; opencost; kubecost
workload  box               =application; =app; app process; workload; =service; backend service; =bookstore; unchanged bookstore
`);

/** Every rule, in the order in which they are tried. */
export const RULES = [PHRASES, KINDS, PRODUCTS, WORDS].flat();

/** Rule lines to { role, icon, test }. */
function compile(text) {
  return text.trim().split("\n").map((line) => {
    const [, role, icon, words] = /^(\S+)\s+(\S+)\s+(.+)$/.exec(line);
    const parts = words.split(";").map((w) => w.trim());
    const re = (p) => p.replace(/^[=^]/, "").replace(/[.*+?^${}()|[\]\\]/g, "\\$&").replace(/[ -]/g, "[ -]");
    const START = { "=": "^", "^": "^", "": "(?<![\\p{L}\\p{N}_])" };
    const group = (mark, list, flags) => list.length && new RegExp(
      `${START[mark]}(?:${list.map(re).join("|")})(?:e?s)?${mark === "=" ? "$" : "(?![\\p{L}\\p{N}_])"}`, flags);
    const plain = parts.filter((p) => !/^[=^]/.test(p));
    const tests = [
      group("", plain.filter((p) => /[A-Z]/.test(p)), "u"),
      group("", plain.filter((p) => !/[A-Z]/.test(p)), "iu"),
      group("=", parts.filter((p) => p[0] === "="), "iu"),
      group("^", parts.filter((p) => p[0] === "^"), "iu"),
    ].filter(Boolean);
    const only = group("=", parts, "iu");
    return { role, icon, test: (s) => tests.some((t) => t.test(s)), only: (s) => only.test(s) };
  });
}

// A title that starts with one of these says what happens, not what is there.
const ACTION = new RegExp(`^(?:${`abort accumulate ack add admit align allow answer append attest audit automate bad bind block blocked
  bump charge check checks choose claim clean cleanup code config consolidate convert copy create cut day decide declare
  decode default defaults delete diagnose drain drop edit enforce escape evaluate evict exit fail fetch fill first fix flip for
  forecast forward generate get graceful hold if inject install installs keep kill lead limit load measure merge
  move need no observe on once only open pause pick place plan pop post-flight pre-flight promote provision pull(?!.request) push put
  raise rank read rebuild record recover refuse refused reject remove render repair request resolve restart restore
  retry return revoke right-size roll rollback rotate run scan scope score select send set shadow sign start starts stay steal
  stop submit swap sync taint take terminate test then train uncordon unpack update upgrade validate verify wait weight when
  widen wire write yes`.split(/\s+/).join("|")}|build the|per node|threat model|declarative api)(?![\\w-])`, "i");
const NUMBER = /^(?:\d+[.)]\s*|step \w+\s*[:.-]\s*|(?:and|or|goal):\s*|L\d+\s+|\d+\s+(?=[a-z])|plane \d\w?\s*[-:]\s*)/i;
// The words that name the thing end here.
const STOP = /[(:,;/→⇒=]|\s(?:--|[-—+&])\s|->|\s(?:on|in|at|for|with|from|to|by|of|per|that|then|and|or|via|using|is|are|stand-in|asks?|calls?|picks?|places?|mounts?|creates?|scales?|holds?|gets?|sees?|runs?|starts?|joins?|goes|stays?|fires?|opens?|passes|ends|reads?|writes?|verifies|checks?|adds\S*|deletes?|deleted|created|admitted|rejected|evicted|recorded|removed|before|after|within|as|when|if)(?=\s)/i;

/** The words that name the thing: "catalog Pods" of "catalog Pods :8080". */
export function headPhrase(title) {
  const bare = title.replace(NUMBER, "").replace(/^['"“]|['"”]$/g, "").trim();
  const cut = bare.search(STOP);
  return (cut > 0 ? bare.slice(0, cut) : bare).trim();
}

const CLOUDS = [/\b(?:AWS|EKS|Route53)\b/, /\b(?:GCP|GKE|Google)\b/, /\b(?:Azure|AKS|AGIC)\b/];
const POD = KINDS.find((r) => r.icon === "pod");
const CLOUD = WORDS.find((r) => r.icon === "cloud");

/** { icon, role } for a box. icon is null when nothing fits. */
export function pick(lines, shape, override) {
  const title = lines[0] ?? "";
  if (override !== undefined) {
    if (override === "none") return { icon: null, role: "plain" };
    return { icon: override, role: RULES.find((r) => r.icon === override)?.role ?? pick(lines, shape).role };
  }
  if (shape === "diamond" || shape === "question") return { icon: "circle-question-mark", role: "ask" };
  const bare = title.replace(NUMBER, "");
  const find = (rules, text) => rules.find((r) => r.test(text));
  // "BookstoreTenant/acme" is one object of a custom kind.
  if (shape === "cylinder" && /^[A-Z]\w+\/[a-z][\w-]*(?: |$)/.test(bare) && !find(KINDS, bare.split("/")[0])) {
    return { icon: "crd", role: "control" };
  }
  let rule = null;
  if (!ACTION.test(bare) && !/^[(/]/.test(bare)) {
    const head = headPhrase(title);
    rule = /\bPods?$/.test(head) ? POD : find(RULES, head);
    // "container runtime (containerd)": the product says more than the word.
    if (WORDS.includes(rule) && rule.role !== "control") {
      const product = (/\(([^)]+)\)$/.exec(title)?.[1] ?? lines[1] ?? "").replace(/^\(|\)$/g, "");
      rule = PRODUCTS.find((r) => r.only(product)) ?? rule;
    }
    // A logo of one cloud would be wrong for a box that names two.
    if (CLOUDS.filter((cloud) => cloud.test(title)).length > 1) rule = find(WORDS, title) ?? CLOUD;
    // "storefront, catalog, orders" is none of the three.
    const list = bare.replace(/\s*\(.*/, "").split(/,\s+|\s+and\s+/).map((item) => find(RULES, headPhrase(item)));
    const icons = new Set(list.map((r) => r?.icon)).size;
    if (list.length > 2 && list.every(Boolean) && list[0].role !== "client" &&
      (icons > 2 || (icons > 1 && list.every((r) => r.role === "workload")))) rule = { ...list[0], icon: "boxes" };
  }
  // A short title such as "Submit PyTorchJob", then a second line that is only
  // a product name, such as "(containerd)".
  if (!rule && title.split(/\s+/).length <= 6) rule = find(PRODUCTS, bare.split(/\s+/).slice(0, 3).join(" "));
  if (!rule && lines[1]) rule = PRODUCTS.find((r) => r.only(lines[1].replace(/^\(|\)$/g, "")));
  if (rule) return { icon: rule.icon, role: rule.role };
  // The shape says that something is stored; "NodeRepair" is a custom kind.
  if (shape === "cylinder") return /^(?:[A-Z][a-z]+){2,}$/.test(bare) ? { icon: "crd", role: "control" } : { icon: "database", role: "data" };
  return { icon: null, role: "plain" };
}

const sets = {};
/** One icon of an npm package: { body, width, height }. */
function packaged(set, name) {
  sets[set] ??= JSON.parse(fs.readFileSync(require.resolve(`@iconify-json/${set}/icons.json`), "utf8"));
  const all = sets[set];
  const icon = all.icons[name] ?? all.icons[all.aliases?.[name]?.parent];
  if (!icon) throw new Error(`@iconify-json/${set} has no icon "${name}"`);
  return { body: icon.body, width: icon.width ?? all.width ?? 16, height: icon.height ?? all.height ?? 16 };
}

/**
 * How to draw an icon. A Lucide glyph is lines in the drawing itself, so that
 * it takes the role colour; a logo or a Kubernetes icon is a file of the site.
 */
export function drawing(name) {
  const [set, source] = ICONS[name].split(":");
  if (set === "lucide") return { kind: "glyph", body: packaged(set, source).body };
  return { kind: set === "k8s" ? "kubernetes" : "logo", file: `${name}.svg` };
}

/** The bytes of the file for a logo or a Kubernetes icon. */
export function iconFile(name) {
  const [set, source] = ICONS[name].split(":");
  if (set === "k8s") return fs.readFileSync(new URL(`${source}.svg`, KUBERNETES), "utf8");
  const { body, width, height } = packaged(set, source);
  return `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 ${width} ${height}">` +
    `${body.replaceAll("currentColor", "#222")}</svg>\n`;
}
