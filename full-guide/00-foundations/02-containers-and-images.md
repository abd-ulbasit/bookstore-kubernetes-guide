# 02: Containers and images

> What a container actually is (Linux kernel features, not magic), how an
> image is built, addressed, and pulled, taught by building the real
> Bookstore `catalog` image.

**Estimated time:** ~15 min read · ~30 min hands-on

**Prerequisites:** [Part 00 ch.01](01-why-kubernetes.md): why Kubernetes runs containers

**You'll know after this:**

- explain what a Linux container actually is (namespaces + cgroups, not a VM)
- read and write a small multi-stage `Dockerfile`
- understand image references (registry/repo:tag@digest) and the image-pull flow
- build and push the Bookstore `catalog` image
- recognize the layers, OCI standard, and distroless/non-root patterns

<!-- tags: foundations, containers, images, dockerfile, oci -->

## Why this exists

Kubernetes runs **containers**. Every Pod is one or more containers; every
deploy ships **images**. If "container" and "image" are fuzzy, everything above
them (Pods, probes, registries, image pull policy, supply-chain security) is
fuzzy too. The errors you will hit most as a beginner (`ImagePullBackOff`,
`CrashLoopBackOff`, "works locally, fails in the cluster", a 900 MB image that
takes forever to pull, "why is it running as root?") are *all* container/image
problems, not Kubernetes problems. This chapter makes the foundation concrete so
the rest of the guide stands on rock.

We do it the way the whole guide works: by building the **actual** image for
the Bookstore `catalog` service (a real Go API you'll deploy in
[chapter 06](06-declarative-api-model.md) and
[chapter 07](07-local-cluster-setup.md)) and explaining every line of its real
`Dockerfile`.

## Mental model

An **image** is a read-only, content-addressed *filesystem + metadata*: a
frozen template of "everything this program needs to run". A **container** is
*a normal Linux process* (or a few) started from that image, then **isolated**
(it sees its own filesystem, process tree, network, hostname) and
**constrained** (capped CPU/memory) by the Linux kernel. There is no
"lightweight VM" inside, same kernel as the host, just fenced off. Build once
→ an immutable image; run that image many times → many identical, disposable
containers. That immutability + identicality is exactly what makes the
"cattle" model and reproducible rollouts of
[chapter 01](01-why-kubernetes.md) possible.

## Threats and controls

This chapter owns the image-level threats below. Each row names the control
the chapter teaches and where the topic goes deeper. The Pod field that
enforces a non-root user, `runAsNonRoot`, is taught in
[01.01](../01-core-workloads/01-pods.md#baseline).

| Threat | Control taught here | Goes deeper |
|---|---|---|
| Every container on a node shares one host kernel | Named only. The hardening flags in the hands-on narrow what a process can reach | [Pod security](../05-security/02-pod-security.md) |
| A bloated image gives an attacker a shell, a package manager and tools | Multi-stage build on a distroless static base, which has no shell | [Pod security](../05-security/02-pod-security.md) |
| The process runs as root | The image declares `USER 65532:65532` | [Pod security](../05-security/02-pod-security.md) |
| A secret ends up in a layer, where a later delete does not remove it | No secrets in build arguments or copied files. Keep files out of the context with `.dockerignore`, mount secrets with `RUN --mount=type=secret`, and read the layers, not only the history. See [what a .dockerignore keeps out](#what-a-dockerignore-keeps-out-of-the-image) and [a deleted file](#a-deleted-file-is-still-in-the-image) | [Supply chain](../05-security/03-supply-chain.md) |
| A mutable tag changes what runs without any manifest change | Digest pin on third-party base images; the local build keeps its build tag | [Supply chain](../05-security/03-supply-chain.md) |
| A known CVE ships in a dependency the image contains | The first Trivy scan, read as a finding with its fixed version | [Supply chain](../05-security/03-supply-chain.md) |
| `ADD` fetches bytes from a URL that can change between two builds | `COPY` by default; `ADD --checksum` for a remote file. See [COPY or ADD](#copy-or-add) | [Supply chain](../05-security/03-supply-chain.md) |
| A base image drifts, or its pin goes stale and stops receiving fixes | A [base image policy](#a-base-image-policy): digest pin, smallest base, scheduled rebuild | [Supply chain](../05-security/03-supply-chain.md) |

## Containers vs. VMs

```
   VIRTUAL MACHINES                     CONTAINERS
   ┌───────────┐ ┌───────────┐          ┌───────────┐ ┌───────────┐
   │   App A   │ │   App B   │          │   App A   │ │   App B   │
   │  bins/libs│ │  bins/libs│          │  bins/libs│ │  bins/libs│
   │ Guest OS  │ │ Guest OS  │  <- full ├───────────┴─┴───────────┤
   │ (kernel)  │ │ (kernel)  │     OS   │   Container runtime     │
   ├───────────┴─┴───────────┤    each  ├─────────────────────────┤
   │       Hypervisor        │          │    Host OS (one kernel) │  <- shared
   ├─────────────────────────┤          ├─────────────────────────┤
   │       Host hardware     │          │      Host hardware      │
   └─────────────────────────┘          └─────────────────────────┘
   Isolation: strong (own kernel)       Isolation: process-level (shared kernel)
   Start: tens of seconds               Start: milliseconds
   Size: GBs (whole OS per VM)          Size: MBs (just app + libs)
```

A VM virtualizes *hardware* and runs a whole guest OS per instance: strong
isolation, heavy. A container virtualizes the *OS*: all containers on a host
share that host's single kernel and are merely isolated from each other by
kernel features. That's why a container starts in milliseconds and is
megabytes: there's no second OS to boot or carry. The trade is a weaker
isolation boundary (a shared kernel is a shared attack surface), which is why
[Pod security](../05-security/02-pod-security.md) and not running as root
matter, and why some platforms add a thin VM around containers (gVisor, Kata)
when stronger isolation is required.

## How it works under the hood

### A container is namespaces + cgroups (+ a root filesystem)

There is no single "container" object in Linux. A container is the combination
of three kernel mechanisms applied to a process:

1. **Namespaces: what the process can *see* (isolation).** Each namespace type
   gives the process its own private view of one kind of global resource:

   | Namespace | Isolates | Effect inside the container |
   |---|---|---|
   | `pid` | Process IDs | Its own PID tree; the entrypoint is PID 1 |
   | `net` | Network stack | Own interfaces, IPs, routing, ports |
   | `mnt` | Mount points | Its own filesystem tree (the image's rootfs) |
   | `uts` | Hostname/domain | Its own hostname |
   | `ipc` | SysV IPC / shm | Isolated shared-memory & semaphores |
   | `user` | UID/GID mapping | Can map container-root → unprivileged host UID |
   | `cgroup` | cgroup root view | Hides the host's cgroup hierarchy |

   This is *why a container "feels like" its own machine*. It has its own
   process list, network, and filesystem, while actually being host processes.

2. **cgroups (control groups): what the process can *use* (limits).** cgroups
   account for and cap CPU, memory, I/O, and PIDs for a group of processes.
   This is the kernel feature behind Kubernetes resource
   `requests`/`limits` ([resources & QoS](../01-core-workloads/03-resources-and-qos.md)):
   a memory limit is a cgroup limit; exceed it and the kernel OOM-kills the
   process, which surfaces as a restart in Kubernetes.

3. **A root filesystem** unpacked from the image and mounted (typically via an
   overlay filesystem, see layers below), so the process sees the image's
   `/usr`, `/bin`, app binary, etc., not the host's.

```
 HOST KERNEL (one, shared)
 ├── cgroup: catalog  (cpu.max=… , memory.max=512Mi)   ← limits (what it can USE)
 │   └── namespaces { pid, net, mnt, uts, ipc, user }  ← isolation (what it can SEE)
 │       └── PID 1: /catalog            (the Go process; its own /, own net)
 └── cgroup: redis
     └── namespaces { … }
         └── PID 1: redis-server
 (Same kernel underneath both. "Container" = process + its namespaces + its cgroup + its rootfs)
```

Kubernetes does not call these syscalls itself. The kubelet asks a **container
runtime** (containerd via the CRI) to do it; the runtime (through `runc`)
creates the namespaces and cgroups. That chain is
[chapter 05](05-node-components.md).

### Images: the OCI spec, layers, content addressing

An image is standardized by the **OCI Image Specification**. It is *not* a
single blob; it is:

- a **manifest** (JSON) listing the config + the ordered layers,
- a **config** (JSON: entrypoint, env, user, working dir, architecture),
- one or more **layer** tarballs (the filesystem, in diffs).

**Layers.** Each build instruction that changes the filesystem produces a
layer: a *diff* over the layer below. At run time the layers are stacked
read-only via an overlay filesystem, plus a thin writable layer on top for that
container instance (discarded when the container is removed; this is why
in-container writes are ephemeral and why state must go to
[volumes](../03-config-and-storage/03-volumes.md)).

**Content addressing.** Every layer and the config are referenced by the SHA-256
**digest** of their content (e.g. `sha256:9b2a…`). Identical content ⇒ identical
digest ⇒ stored and pulled **once** and shared across images and nodes. This is
why a small base layer shared by many services is cheap, and why image **digests
are immutable** (the name is the hash of the bytes; change a byte → different
digest).

**Tags vs. digests.**

- A **tag** (`bookstore/catalog:dev`, `nginx:1.27`) is a *mutable human label*
  that points at a digest *today*. It can be re-pointed tomorrow: `:latest`
  especially is a moving target.
- A **digest** (`bookstore/catalog@sha256:…`) names *exact* bytes, forever.

> **In production:** pin by **digest** (or an immutable, never-reused tag) so a
> rollout is byte-for-byte reproducible and a rollback returns to the *exact*
> prior image. Never deploy `:latest` to production. Two nodes can pull two
> different images under the same name, and `imagePullPolicy` interacts badly
> with it. ([Supply chain](../05-security/03-supply-chain.md) goes deeper:
> signing and provenance.)

### Registries and the pull flow

A **registry** (Docker Hub, GHCR, ECR/GCR/ACR, Harbor) is content-addressed
storage for images, speaking the OCI Distribution API. When a node needs an
image it does **not** download one big file; it fetches the manifest, then
only the layers it doesn't already have cached:

```mermaid
sequenceDiagram
    autonumber
    participant K as kubelet (on the node)
    participant R as Container runtime (containerd)
    participant Reg as Registry (e.g. GHCR)
    K->>R: Ensure image bookstore/catalog:dev present
    R->>Reg: GET /v2/.../manifests/dev  (resolve tag)
    Reg-->>R: Image manifest (config digest + ordered layer digests)
    R->>R: Which layer digests are already cached locally?
    loop only the missing layers
        R->>Reg: GET /v2/.../blobs/sha256:<LAYER>
        Reg-->>R: Layer blob (compressed tar)
        R->>R: Verify digest, unpack into layer store
    end
    R->>Reg: GET /v2/.../blobs/sha256:<CONFIG>
    Reg-->>R: Image config (entrypoint, env, user)
    R->>R: Assemble overlay rootfs, ready to run as a container
```

Consequences you will rely on later: layer caching makes redeploys of a changed
top layer fast even if the base is huge; a private registry needs an
`imagePullSecret`; `imagePullPolicy` (`IfNotPresent` / `Always` / `Never`)
decides whether step 2 even contacts the registry, central to the local
`kind load` trick in [chapter 07](07-local-cluster-setup.md).

### Building minimal images: multi-stage and distroless

Two ideas make images small, fast to pull, and safe, and the `catalog`
Dockerfile uses both:

- **Multi-stage build.** Use a big toolchain image to *compile*, then `COPY`
  only the resulting artifact into a tiny final image. The compiler, source,
  and module cache never reach the shipped image.
- **Minimal / distroless base.** `gcr.io/distroless/static` contains *no shell,
  no package manager, no busybox*: essentially just CA certs and the
  files needed to run a static binary. Smaller (faster pulls, less storage),
  and a drastically smaller attack surface (no `sh` for an attacker to use, far
  fewer CVEs to patch). The `nonroot` variant additionally bakes in an
  unprivileged user.

A static binary also needs no C library. The `catalog` build turns cgo off for
that reason, and
[glibc, musl and static binaries](#glibc-musl-and-static-binaries) measures
what a C library mismatch looks like. [The same service, built
naively](#the-same-service-built-naively) measures what the two ideas above
save.

## Hands-on with the Bookstore: build & run `catalog`

We now containerize the first real Bookstore service. The source lives at
[`examples/bookstore/app/catalog/`](../examples/bookstore/app/catalog/) and is
a tiny Go HTTP API: it serves `GET /books` (in-memory sample unless `DB_DSN` is
set), and exposes `GET /healthz`, `GET /readyz`, `GET /metrics`. It reads the
port from `PORT` (default `8080`) and shuts down gracefully on `SIGTERM`.

### The real Dockerfile, line by line

This is the **actual** file at
[`examples/bookstore/app/catalog/Dockerfile`](../examples/bookstore/app/catalog/Dockerfile)
(read it yourself; it is intentionally short):

```dockerfile
# syntax=docker/dockerfile:1@sha256:4edf897a3ffa55b89f906fc8cc78afdb3f1834cc9c7083565e611a8a7d5fe99e
# Multi-stage build -> single static binary on distroless (nonroot).
# Built and referenced by chapters as: bookstore/catalog:dev

FROM golang:1.26.12-alpine@sha256:e48d0fb2a2d1aa6959b08cc4424ac6ec0f166af3812b6beec13b56dfc401c674 AS build
WORKDIR /src

# Cache module downloads separately from source for faster rebuilds.
COPY go.mod go.sum* ./
RUN go mod download

COPY . .
# CGO disabled => fully static binary that runs on scratch/distroless-static.
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/catalog .

FROM gcr.io/distroless/static:nonroot@sha256:18f4cc26c9ffa7f20a359298be7deadac5c607c8e03a02b8119f1a5fc2f82c99
WORKDIR /
COPY --from=build /out/catalog /catalog
# 65532 is the "nonroot" UID/GID in distroless images.
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/catalog"]
```

What each line does and *why it is written this way*:

- **`# syntax=docker/dockerfile:1@sha256:…`**: selects the BuildKit Dockerfile
  frontend (stable v1 line), enabling modern build features regardless of the
  local Docker version. The digest pins that frontend image, so the parser that
  reads this file is the same bytes on every build.
- **`FROM golang:1.26.12-alpine@sha256:… AS build`**: stage 1, named `build`. A
  full Go toolchain (on small Alpine) used *only to compile*. Nothing in this
  stage ships. The tag names an exact patch release, not `1.26`: the Go standard
  library is compiled *into* the binary, so the toolchain patch decides which
  stdlib CVEs ship. The digest pins the same bytes as the tag, so a re-pushed
  tag cannot change the toolchain. CI's `go-toolchain-matches-scan` step checks
  that the tag matches the version `govulncheck` scans with.
- **`WORKDIR /src`**: sets/creates the working directory for subsequent
  commands in this stage.
- **`COPY go.mod go.sum* ./` then `RUN go mod download`**: copy *only* the
  dependency manifests first and download modules. This is deliberate **layer
  cache** engineering: dependencies change rarely, so as long as `go.mod`/
  `go.sum` are unchanged, Docker reuses the cached "download" layer and skips
  re-fetching modules on every code edit. (`go.sum*`: the `*` tolerates the
  file being absent.)
- **`COPY . .`**: now copy the rest of the source. This layer invalidates on
  any code change, but the expensive module layer above it stays cached.
- **`RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/catalog .`**:
  compile. `CGO_ENABLED=0` produces a **fully static** binary (no libc
  dependency) so it can run on a base with *no* shared libraries.
  `GOOS=linux` targets the container OS. `-trimpath` strips local filesystem
  paths (reproducibility/privacy). `-ldflags="-s -w"` drops the symbol table
  and DWARF debug info (smaller binary). Output goes to `/out/catalog`.
- **`FROM gcr.io/distroless/static:nonroot@sha256:…`**: stage 2 starts a
  brand-new, tiny final image: distroless static (just CA certs + the minimum
  to run a static binary), `nonroot` variant (a built-in unprivileged user,
  UID 65532). The digest pins the exact base bytes, so a new push under the
  same tag cannot change what this image is built on. The tag before it names
  the variant for a reader.
- **`WORKDIR /`**: final image working directory.
- **`COPY --from=build /out/catalog /catalog`**: copy *only* the compiled
  binary out of the `build` stage. The toolchain, source, and module cache are
  all left behind. The shipped image is essentially `{CA certs} + {one binary}`.
- **`USER 65532:65532`**: run as the non-root `nonroot` UID/GID. The
  container does not run as root even before Kubernetes adds its own
  [security context](../05-security/02-pod-security.md). The baseline's
  `runAsUser` and `runAsGroup` repeat these numbers
  ([01.01](../01-core-workloads/01-pods.md#baseline)).
- **`EXPOSE 8080`**: documents the listening port (metadata; does not publish
  anything by itself). Matches the app's default `PORT`.
- **`ENTRYPOINT ["/catalog"]`**: exec form; PID 1 in the container *is* the Go
  binary directly (no shell wrapper), so it receives `SIGTERM` and runs its
  graceful-shutdown path, which is exactly what Kubernetes needs for clean
  rollouts and Pod termination ([health & lifecycle](../01-core-workloads/02-health-and-lifecycle.md)).

The result: a tiny, static, non-root, single-process image, textbook input
for Kubernetes.

### Build and run it locally

> Prerequisites: [the examples](../how-to-use.md#running-the-examples-locally)
> and a running Docker-compatible daemon (Docker Engine, Rancher Desktop or
> Podman). If `docker …` reports "Cannot connect to the Docker daemon", start
> your engine first. If it does not expose `/var/run/docker.sock`, point Docker
> at its socket with `DOCKER_HOST` (see your engine's docs for the path).

The steps below run in the order the chapter's evidence transcript records
them. Run each command against your own engine. The first part of the
transcript was captured on a remote engine host, which is why its timestamps
and host names differ.

> **Lab, tier A.** Docker only, no cluster. The image hygiene checks in this
> chapter (a `.dockerignore`, `COPY` against `ADD`, a deleted file, the naive
> build, glibc against musl and the base image policy) are steps 1a to 7a of
> [`00-02.txt`](../examples/security-lab/evidence/00-02.txt). A GitHub Actions
> runner recorded them later with
> [`labs/00-02-hygiene.sh`](../examples/security-lab/labs/00-02-hygiene.sh), in
> [this run](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48716143353).
> The run used Docker 29.4.2 and Trivy 0.76.1, and the script exited 0.
>
> What did not work the first time: run 1 of the lab failed its own check in
> the `ADD` step. A file that `ADD` fetches from a URL has mode 600, and the
> non-root user could not read it. The first `.dockerignore` size comparison
> also read one changed file, because BuildKit can send only the changes to a
> directory it has seen. The chapter now shows the mode, and it uses a fresh
> directory for the second context.
>
> Run the lab only against an engine you own. The `ADD` step serves a file
> from the loopback address, so the script and the engine must run on the
> same Linux host. Passwords in the lab are random strings made for the run,
> and none is a credential.

### Lint the Dockerfile first

Lint before the build, the way a pipeline does. Hadolint v2.15.1 runs from
its image, pinned by digest. A clean run prints nothing, so the control
below shows the linter reading its input.

```sh
# hadolint v2.15.1, pinned by digest
docker run --rm -i ghcr.io/hadolint/hadolint@sha256:32dac94127fd60b7b7e3fbfc65e1383b9b5e25c9bfd7b8536de7a539fe68a12d < catalog/Dockerfile
```

The lint of `catalog/Dockerfile` prints nothing and exits zero. A silent
linter proves nothing by itself, so run it on a Dockerfile with known problems:

```sh
printf 'FROM alpine:latest\nRUN apk add curl\nUSER root\n' | docker run --rm -i ghcr.io/hadolint/hadolint@sha256:32dac94127fd60b7b7e3fbfc65e1383b9b5e25c9bfd7b8536de7a539fe68a12d /bin/hadolint --no-color -
```

<!-- gate: output -->
```text
-:1 DL3007 warning: Using latest is prone to errors if the image will ever update. Pin the version explicitly to a release tag
-:2 DL3019 info: Use the `--no-cache` switch to avoid the need to use `--update` and remove `/var/cache/apk/*` when done installing packages
-:2 DL3018 warning: Pin versions in apk add. Instead of `apk add <package>` use `apk add <package>=<version>`
-:3 DL3002 warning: Last USER should not be root
-:3 DL3066 info: Non-numeric user-id may not be resolvable by host system
```

Each finding prints the line, the rule, and the message. The control has five
findings: an unpinned `latest` tag, apk packages installed without pinned
versions or a cache cleanup, a final `USER root`, and a non-numeric user ID.

### Build the image

```sh
# from the guide's folder, full-guide/
cd examples/bookstore/app

# Build the image (tag it exactly as later chapters expect)
docker build -t bookstore/catalog:dev ./catalog

# How small is it?
docker image ls bookstore/catalog:dev
```

<!-- gate: output -->
```text
IMAGE                   ID             DISK USAGE   CONTENT SIZE   EXTRA
bookstore/catalog:dev   13d7f0b70505       29.1MB         6.86MB   U    
```

Most of the layers come from the distroless base: CA certificates, the passwd
and group files, time zone data and a few system files. The catalog adds one
layer, the binary.

The image's baked-in metadata matches the spec:

```sh
docker image inspect bookstore/catalog:dev --format 'Entrypoint={{.Config.Entrypoint}} User={{.Config.User}} Exposed={{.Config.ExposedPorts}}'
```

<!-- gate: output -->
```text
Entrypoint=[/catalog] User=65532:65532 Exposed=map[8080/tcp:{}]
```

### What a .dockerignore keeps out of the image

A build sends its whole context, the directory named at the end of the
`docker build` command, to the builder. `COPY . .` then puts every file it
finds into the image. A `.dockerignore` file at the root of the context
removes the files that match its patterns before the context is sent. The
`catalog` directory has none.

The hygiene checks below work in one scratch directory, so nothing is
written in the repository. Later sections continue in it. Set `REPO` to the
path of your clone. The `df` directory holds the Dockerfiles. The commands
use bash and the Linux versions of `sha256sum`, `ls` and `xargs`, and they
need `jq`, `openssl`, `git`, `file` and `python3`. Every
`FROM busybox@sha256:73aaf0...` is the busybox 1.36 image that the chapter
already uses. The containers run with the chapter's hardening flags and a
numeric user.

```sh
REPO=/path/to/your/clone
P0002_WORK=$(mktemp -d) && cd "$P0002_WORK"
mkdir df
cp -R "$REPO/full-guide/examples/bookstore/app/catalog" catalog
```

This step is a deliberate action: it builds an image that leaks a secret, so
that you can see the leak. The password is a random string made for the run.
Copy the catalog directory, add a `.env` and a `.git` directory, and write a
Dockerfile that copies the whole context:

```sh
cp -R catalog leak
printf 'DB_PASSWORD=lab-%s\n' "$(openssl rand -hex 8)" > leak/.env
git -C leak init -q && git -C leak add -A
cat > df/leak <<'EOF'
# busybox:1.36, pinned by digest
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
WORKDIR /app
COPY . .
EOF
```

Build it, and keep the lines that report the context transfer:

```sh
docker build --progress=plain -f df/leak -t p00-02-hyg/leak:dev leak 2>&1 | grep -E 'transferring context: [0-9]'
```

<!-- gate: output -->
```text
#4 transferring context: 2B done
#5 transferring context: 54.65kB done
```

Read the larger figure, on the second line. The context is 54.65kB, and it
includes `.env` and `.git`. Run the image as the non-root user, list `/app`,
and print the file:

```sh
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/leak:dev sh -c 'ls -A /app; cat /app/.env'
```

<!-- gate: output -->
```text
.env
.git
Dockerfile
go.mod
go.sum
main.go
main_test.go
DB_PASSWORD=lab-0e979888c9baf69e
```

The secret is in the image. Your password differs, because it is random. The
history grep from [Check the image](#check-the-image-before-it-ships) does
not find it:

```sh
docker history --no-trunc --format '{{.CreatedBy}}' p00-02-hyg/leak:dev | grep -c -i -E 'secret|token|password|api.?key'
```

<!-- gate: output -->
```text
0
```

The history lists instructions, not files. The only instruction that copies
the files is `COPY . .`, which contains no secret word. A zero from that grep
does not show that the image is clean, so the next check reads the files.

Now build the same context with a `.dockerignore`. Use a fresh copy of the
directory. BuildKit can send only the changes to a directory it has seen
before, and a fresh copy gives a complete context to compare with the first
figure:

```sh
cp -R leak clean
printf '.env\n.git\n' > clean/.dockerignore
docker build --progress=plain -f df/leak -t p00-02-hyg/clean:dev clean 2>&1 | grep -E 'transferring context: [0-9]'
```

<!-- gate: output -->
```text
#3 transferring context: 50B done
#4 transferring context: 16.87kB done
```

The context drops to 16.87kB. Run the image again, list `/app`, read the
file, and print the exit code:

```sh
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/clean:dev sh -c 'ls -A /app; cat /app/.env; echo "exit=$?"'
```

<!-- gate: output -->
```text
.dockerignore
Dockerfile
go.mod
go.sum
main.go
main_test.go
cat: can't open '/app/.env': No such file or directory
exit=1
```

The `.env` file is gone from the image. The `.dockerignore` is in the
listing, because `COPY . .` copies it like any other file. The build context
page says that matching files are removed before the context is sent
([build context](https://docs.docker.com/build/concepts/context/)). The
page on building with a context says that the Dockerfile and the
`.dockerignore` are still sent to the builder, even when they are excluded
([context transfer](https://docs.docker.com/build/building/context/)).

A multi-stage build whose final stage copies only the binary does not carry
`.env` into the final image. That is a reading of the Dockerfile, not a
measurement. The build stage and the context transfer still see the file, so
keep the `.dockerignore`.

### COPY or ADD

`COPY` and `ADD` both take local files. `ADD` also extracts a local tar
archive, and it can fetch a URL. Both differences matter for an image. Start
with a tar archive in a build context, and a Dockerfile that uses each:

```sh
mkdir -p payload ctx-add
printf 'hello from the archive\n' > payload/hello.txt
tar -cf ctx-add/app.tar -C payload .
cat > df/add <<'EOF'
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
COPY app.tar /copy/app.tar
ADD app.tar /add/
EOF
docker build -q -f df/add -t p00-02-hyg/add:dev ctx-add > /dev/null && echo built
```

<!-- gate: output -->
```text
built
```

```sh
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/add:dev find /copy /add
```

<!-- gate: output -->
```text
/copy
/copy/app.tar
/add
/add/hello.txt
```

`COPY` kept the archive as it was. `ADD` extracted it. The reference says
that local tar archives are extracted by default
([Dockerfile reference](https://docs.docker.com/reference/dockerfile/)).

The URL form needs a server, so that the bytes can change between two builds
of the same Dockerfile. This step is a deliberate action: it builds an image
from a file that a server can change. Serve one file from the loopback
address. Set `PORT` to a free port first, for example `PORT=8099`:

```sh
mkdir -p srv
cp ctx-add/app.tar srv/payload.tar
python3 -I -m http.server "$PORT" --bind 127.0.0.1 --directory srv > srv.log 2>&1 &
SRV_PID=$!
sleep 2
V1=$(sha256sum srv/payload.tar | cut -d' ' -f1); echo "served file, first version: sha256:$V1"
```

<!-- gate: output -->
```text
served file, first version: sha256:9634cc3deaaf5f445daa4ad01bcdc2981da955a3f26ead6a2c41bffc7cd834bb
```

The Dockerfile names the loopback address, so the engine must run on the
same host as this server. The lab's engine was a Linux host. A remote engine
or a desktop VM cannot reach `127.0.0.1` here.

```sh
cat > df/url <<EOF
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
ADD http://127.0.0.1:$PORT/payload.tar /url/payload.tar
EOF
tail -n 1 df/url | sed "s/:$PORT/:PORT/"
docker build -q -f df/url -t p00-02-hyg/url:dev ctx-add > /dev/null && echo built
```

<!-- gate: output -->
```text
ADD http://127.0.0.1:PORT/payload.tar /url/payload.tar
built
```

The `sed` shows the line with `PORT` in place of your port number. This run
has no `--user`, so it runs as root, and it shows who owns the fetched file:

```sh
docker run --rm --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/url:dev sh -c 'find /url; ls -ln /url/payload.tar; sha256sum /url/payload.tar'
```

<!-- gate: output -->
```text
/url
/url/payload.tar
-rw-------    1 0        0            10240 Dec 11 04:50 /url/payload.tar
9634cc3deaaf5f445daa4ad01bcdc2981da955a3f26ead6a2c41bffc7cd834bb  /url/payload.tar
```

`ADD` did not extract the remote archive. `find` lists only `payload.tar`.
The file is mode 600 and owned by UID 0, so a non-root user in the image
cannot read it. The date in the listing is the day of the build. The
reference says that a remote file's permissions are 600, that a remote tar
"is not extracted by default", and that `ADD --unpack` extracts it
([Dockerfile reference](https://docs.docker.com/reference/dockerfile/)). The
lab did not run `--unpack`, as [Cited, not run](#cited-not-run) lists.

Change the file on the server, and build the same Dockerfile again:

```sh
printf 'changed on the server\n' > payload/hello.txt
tar -cf srv/payload.tar -C payload .
V2=$(sha256sum srv/payload.tar | cut -d' ' -f1); echo "served file, second version: sha256:$V2"
docker build -q --no-cache -f df/url -t p00-02-hyg/url:dev ctx-add > /dev/null && echo "rebuilt from the same Dockerfile"
```

<!-- gate: output -->
```text
served file, second version: sha256:cdf8f839a66d499dce0718b53560ff80a187a66d5b21d3ec6c98559cc60e117c
rebuilt from the same Dockerfile
```

```sh
docker run --rm --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/url:dev sha256sum /url/payload.tar
```

<!-- gate: output -->
```text
cdf8f839a66d499dce0718b53560ff80a187a66d5b21d3ec6c98559cc60e117c  /url/payload.tar
```

The same Dockerfile produced two images with different bytes. To pin the
bytes, give `ADD` the expected SHA-256 with `--checksum`. The first
version's value is in `V1`, and the server now holds the second version, so
the build must fail:

```sh
cat > df/url-pinned <<EOF
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
ADD --checksum=sha256:$V1 http://127.0.0.1:$PORT/payload.tar /url/payload.tar
EOF
docker build --progress=plain -f df/url-pinned -t p00-02-hyg/url-pinned:dev ctx-add 2>&1 | grep -i -E 'checksum|ERROR' | sed -e "s/:$PORT/:PORT/g" -e "s/$V1/<first version>/g" -e "s/$V2/<second version>/g" | head -n 3
echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
#4 [2/2] ADD --checksum=sha256:<first version> http://127.0.0.1:PORT/payload.tar /url/payload.tar
#4 ERROR: digest mismatch sha256:<second version>: sha256:<first version>
 > [2/2] ADD --checksum=sha256:<first version> http://127.0.0.1:PORT/payload.tar /url/payload.tar:
exit=1
```

The build stops when the bytes no longer match. The `sed` in that command
replaces the two hashes, so the output stays short. Set the checksum to the
current value, and the build succeeds:

```sh
sed -i "s/--checksum=sha256:$V1/--checksum=sha256:$V2/" df/url-pinned
docker build -q -f df/url-pinned -t p00-02-hyg/url-pinned:dev ctx-add > /dev/null && echo "built with a matching --checksum"
```

<!-- gate: output -->
```text
built with a matching --checksum
```

The rule for this chapter is short. Use `COPY` by default. Use `ADD` only to
fetch a remote file, and always with `--checksum`. The best practices page
says `ADD` is the choice when you need to download a remote artifact as part
of your build, and that it validates a checksum
([best practices](https://docs.docker.com/build/building/best-practices/)).
Do not `ADD` a URL for code that the image then runs.

### Check the image before it ships

The history and the scan each run on the built image. Each check gets a
control: the same command runs on a throwaway image with a planted secret. A
clean result on the catalog then means the tool read its input and found
nothing.

**Read the layers for secrets.** A secret passed as a build argument stays in
the image history. A file copied into a layer and deleted later stays in that
layer, and the history shows only the instruction that copied it, so
[read the layers directly](#a-deleted-file-is-still-in-the-image). Start with
the history, then grep it for secret-looking words:

```sh
docker history --no-trunc --format '{{.CreatedBy}}' bookstore/catalog:dev
docker history --no-trunc --format '{{.CreatedBy}}' bookstore/catalog:dev | grep -c -i -E 'secret|token|password|api.?key'
```

<!-- gate: output -->
```text
ENTRYPOINT ["/catalog"]
EXPOSE [8080/tcp]
USER 65532:65532
COPY /out/catalog /catalog # buildkit
WORKDIR /
# ...
bazel build @trixie//base-files/amd64:data_statusd
```

<!-- gate: output -->
```text
0
```

The history shows the catalog's own steps at the top, then the base layers.
Nothing in the build instructions matches a secret word. That is a statement
about instructions only. [What a .dockerignore keeps out of the
image](#what-a-dockerignore-keeps-out-of-the-image) shows a secret that this
grep cannot see.

A zero means something only if the same grep finds a planted secret. Build a
control image on your engine: a throwaway with a build argument named
`API_TOKEN`, and a private key generated at build time, so no key is written
into the repository. The image is never shipped:

```sh
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out key.pem
cat > Dockerfile <<'EOF'
# busybox:1.36, pinned by digest
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
ARG API_TOKEN=control-value
COPY key.pem /etc/control/key.pem
EOF
docker build -q -t control/secret:dev .
docker history --no-trunc --format '{{.CreatedBy}}' control/secret:dev | grep -i -E 'secret|token|password|api.?key'
docker history --no-trunc --format '{{.CreatedBy}}' control/secret:dev | grep -c -i -E 'secret|token|password|api.?key'
```

<!-- gate: output -->
```text
ARG API_TOKEN=control-value
```

<!-- gate: output -->
```text
1
```

The grep finds the build argument in the control, so the catalog's 0 means the
history holds no secret-looking step.

**Scan the image** with Trivy 0.76.1, the version this guide's CI pins. Save the
image to a tar file first, so Trivy reads the same bytes whether the engine is
local or remote:

```sh
docker save bookstore/catalog:dev > catalog-dev.tar
trivy image --input catalog-dev.tar
```

<!-- gate: output -->
```text
# ...
Report Summary

┌───────────────────────────────┬──────────┬─────────────────┬─────────┐
│            Target             │   Type   │ Vulnerabilities │ Secrets │
├───────────────────────────────┼──────────┼─────────────────┼─────────┤
│ catalog-dev.tar (debian 13.7) │  debian  │        0        │    -    │
├───────────────────────────────┼──────────┼─────────────────┼─────────┤
│ catalog                       │ gobinary │        1        │    -    │
└───────────────────────────────┴──────────┴─────────────────┴─────────┘
Legend:
- '-': Not scanned
- '0': Clean (no security findings detected)


catalog (gobinary)
==================
Total: 1 (UNKNOWN: 1, LOW: 0, MEDIUM: 0, HIGH: 0, CRITICAL: 0)

┌──────────────────┬────────────────┬──────────┬────────┬───────────────────┬───────────────┬────────────────────────────────────────────────────┐
│     Library      │ Vulnerability  │ Severity │ Status │ Installed Version │ Fixed Version │                       Title                        │
├──────────────────┼────────────────┼──────────┼────────┼───────────────────┼───────────────┼────────────────────────────────────────────────────┤
│ golang.org/x/sys │ CVE-2026-39824 │ UNKNOWN  │ fixed  │ v0.34.0           │ 0.44.0        │ Invoking integer overflow in NewNTUnicodeString in │
│                  │                │          │        │                   │               │ golang.org/x/sys/windows                           │
│                  │                │          │        │                   │               │ https://avd.aquasec.com/nvd/cve-2026-39824         │
└──────────────────┴────────────────┴──────────┴────────┴───────────────────┴───────────────┴────────────────────────────────────────────────────┘
```

The OS packages have no findings. The one finding is in `golang.org/x/sys`
v0.34.0, a module compiled into the Go binary, and Trivy lists 0.44.0 as
the fixed version. Trivy matches module versions, so it cannot tell whether the
binary calls the affected Windows code. govulncheck, which this guide's CI runs,
checks reachability. The fix is to raise that module in `go.mod` and rebuild.
This chapter leaves the example at its current version, so the scan here matches
what the guide ships. A scan run later lists a second finding, because the
vulnerability data moves, as [the measurement of the naive
build](#the-same-service-built-naively) shows.

The scan's log lines, which the block elides, include `[secret] Secret scanning
is enabled`, so the scanner was on. The Secrets column reads `-` with no secret
section below it. Trivy's legend calls `-` "not
scanned", which does not settle what happened, so check the scanner against a
control. Scan the control image, which holds a planted key, with the same
scanner:

```sh
docker save control/secret:dev > control-secret.tar
trivy image --input control-secret.tar --scanners secret --report summary | sed '/^\/etc\/control\/key.pem (secrets)/,$d'
```

The `sed` cuts the output at the detail section for the control's key, which
repeats the key's first lines (masked) under a header. The summary is enough
for this check.

<!-- gate: output -->
```text
# ...
Report Summary

┌──────────────────────┬──────┬─────────┐
│        Target        │ Type │ Secrets │
├──────────────────────┼──────┼─────────┤
│ /etc/control/key.pem │ text │    1    │
└──────────────────────┴──────┴─────────┘
Legend:
- '-': Not scanned
- '0': Clean (no security findings detected)
```

The control's layer holds a private key. Trivy's detail section, which the
`sed` cuts, reports it as an `AsymmetricPrivateKey` at HIGH severity. The
scanner read that file from the layer and counted it in the Secrets column. The
catalog's `-` therefore means the scanner produced no secret result for its
image, and the scan's detail sections list no secret.

### A deleted file is still in the image

A later `RUN rm` does not remove a file from the image. The delete is a new
layer, and the file stays in the layer that copied it. This step is a
deliberate action: the Dockerfile copies a file with a password and deletes
it in the next step. It continues in the scratch directory from
[the `.dockerignore` check](#what-a-dockerignore-keeps-out-of-the-image):

```sh
mkdir -p del
printf 'DB_PASSWORD=lab-%s\n' "$(openssl rand -hex 8)" > del/deploy.env
cat > df/del <<'EOF'
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
COPY deploy.env /opt/deploy.env
RUN rm /opt/deploy.env
EOF
docker build -q -f df/del -t p00-02-hyg/del:dev del > /dev/null && echo built
```

<!-- gate: output -->
```text
built
```

```sh
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/del:dev ls -A /opt; echo "exit=$?"
```

<!-- gate: output -->
```text
exit=0
```

`ls -A /opt` prints nothing, so the file is gone from the running container.
The history shows the two instructions, and it does not show the file:

```sh
docker history --no-trunc --format '{{.CreatedBy}}' p00-02-hyg/del:dev | head -n 2
```

<!-- gate: output -->
```text
RUN /bin/sh -c rm /opt/deploy.env # buildkit
COPY deploy.env /opt/deploy.env # buildkit
```

Save the image, and list the files in each layer. `docker save` writes a tar
archive. Its `manifest.json` lists the layer files in order, and the loop
reads that list with `jq`:

```sh
mkdir saved-del && docker save p00-02-hyg/del:dev | tar -x -C saved-del
n=0; for l in $(jq -r '.[0].Layers[]' saved-del/manifest.json); do n=$((n+1)); echo "layer $n: $(tar -tf "saved-del/$l" | grep 'deploy.env' | tr '\n' ' ')"; done
```

<!-- gate: output -->
```text
layer 1: 
layer 2: opt/deploy.env 
layer 3: opt/.wh.deploy.env 
```

Layer 2 holds the file. Layer 3 holds a whiteout, an empty file named
`.wh.deploy.env`, which hides the file from the merged filesystem. The OCI
layer spec defines a whiteout this way, and a whiteout hides files in the
layers below it
([OCI image layer spec](https://github.com/opencontainers/image-spec/blob/main/layer.md)).
The old layer is still in the image, and in every copy of the image that was
pulled. Read the file back from layer 2 and compare it with the original:

```sh
for l in $(jq -r '.[0].Layers[]' saved-del/manifest.json); do tar -tf "saved-del/$l" | grep -q '^opt/deploy.env$' && tar -xOf "saved-del/$l" opt/deploy.env > recovered.env; done
cat recovered.env
cmp recovered.env del/deploy.env && echo "identical to the file the build deleted"
```

<!-- gate: output -->
```text
DB_PASSWORD=lab-6dfd8d513e2422c1
identical to the file the build deleted
```

The chapter's secret-scan control works for a related reason. Its planted key
sits in a layer, and the scanner reads the layers.

The fix is to keep the secret out of every layer. A BuildKit secret mount
makes the file available to one `RUN` step, under `/run/secrets/`, and it
writes nothing to a layer. This Dockerfile reads the secret and writes only
its length. The secret goes in with `--secret` at build time:

```sh
printf 'lab-%s\n' "$(openssl rand -hex 8)" > dbpass.txt
cat > df/mount <<'EOF'
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
RUN --mount=type=secret,id=dbpass wc -c < /run/secrets/dbpass > /bytes.txt
EOF
docker build -q -f df/mount --secret id=dbpass,src=dbpass.txt -t p00-02-hyg/mount:dev del > /dev/null && echo built
```

<!-- gate: output -->
```text
built
```

```sh
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/mount:dev cat /bytes.txt
```

<!-- gate: output -->
```text
21
```

The `21` is the length of the secret line, so the build read the secret. Now
search every layer of both images for the text of the secret. The control is
the image from the step above, which holds the deleted file:

```sh
layer_hits() { # saved-dir needle: how many lines of each layer hold the needle
  local n=0 l
  for l in $(jq -r '.[0].Layers[]' "$1/manifest.json"); do
    n=$((n+1)); echo "layer $n: $(tar -xOf "$1/$l" 2>/dev/null | grep -a -c -F -- "$2") line(s)"
  done
}
mkdir saved-mount && docker save p00-02-hyg/mount:dev | tar -x -C saved-mount
echo "control, the image with the deleted file:"; layer_hits saved-del "$(cat del/deploy.env)"
echo "the secret mount image:"; layer_hits saved-mount "$(cat dbpass.txt)"
```

<!-- gate: output -->
```text
control, the image with the deleted file:
layer 1: 0 line(s)
layer 2: 1 line(s)
layer 3: 0 line(s)
the secret mount image:
layer 1: 0 line(s)
layer 2: 0 line(s)
```

The control gives one hit, in the layer that holds the file. The mount image
gives zero in every layer. The zeros mean something, because the same search
finds the text in the control. A later `RUN rm` is not a fix, as the control
shows. Build arguments and `ENV` values persist in the image too, as the
chapter's own history grep showed for `ARG API_TOKEN`. The Docker secrets
page gives the same warning, which is why neither one is a place for a secret
([build secrets](https://docs.docker.com/build/building/secrets/)).

### Run it with the hardening flags

Run the image in the foreground. Each of the three hardening flags first appears
here, and each maps to a field in the
[security baseline](../01-core-workloads/01-pods.md#baseline), which sets the
same control on a Pod:

```sh
docker run --rm --name catalog -p 8080:8080 -e PORT=8080 --read-only --cap-drop=ALL --security-opt=no-new-privileges bookstore/catalog:dev
```

- **`--read-only`** mounts the root filesystem read-only. The baseline's
  `readOnlyRootFilesystem: true` does the same, and writable paths come from
  an `emptyDir`.
- **`--cap-drop=ALL`** removes every Linux capability. A Go server on port 8080
  needs none. The baseline's `capabilities: drop: ["ALL"]` does the same.
- **`--security-opt=no-new-privileges`** stops a process from gaining privileges
  through a setuid binary or file capabilities. The baseline's
  `allowPrivilegeEscalation: false` sets the same flag.

Call the endpoints Kubernetes uses as probes from a second terminal on the
machine where the container runs. The port is published there, so `localhost`
reaches it.

```sh
curl -s localhost:8080/healthz
```

<!-- gate: output -->
```text
{"status":"ok"}
```

```sh
curl -s localhost:8080/readyz
```

<!-- gate: output -->
```text
{"status":"ready"}
```

```sh
curl -s localhost:8080/books | head -c 110; echo
```

<!-- gate: output -->
```text
[{"id":1,"title":"The Go Programming Language","author":"Donovan \u0026 Kernighan","price":39.99},{"id":2,"tit
```

Read the settings back from the running container:

```sh
docker top catalog -o uid,pid,args
docker inspect --format 'ReadonlyRootfs={{.HostConfig.ReadonlyRootfs}} CapDrop={{.HostConfig.CapDrop}} SecurityOpt={{.HostConfig.SecurityOpt}} User={{.Config.User}}' catalog
```

<!-- gate: output -->
```text
UID                 PID                 COMMAND
65532               3531486             /catalog
```

<!-- gate: output -->
```text
ReadonlyRootfs=true CapDrop=[ALL] SecurityOpt=[no-new-privileges] User=65532:65532
```

The process runs as UID 65532, the user the image declares. The flags are
applied as written.

Stop the container from the second terminal with `docker stop catalog`. That
sends SIGTERM, then SIGKILL if the process has not exited within the grace
period. Ctrl-C in the foreground terminal sends SIGINT instead. The entrypoint
is exec form, so the Go binary is PID 1 and receives the signal itself:

```sh
docker stop catalog
```

<!-- gate: output -->
```text
catalog
```

The stop command prints only the container name. The handler's log lines appear
in the foreground terminal where the container ran. The captured run saved that
terminal's output to `catalog-run.log`, and it reads:

<!-- gate: output -->
```text
{"time":"2026-10-30T23:16:27.289502108Z","level":"INFO","msg":"DB_DSN unset; serving in-memory sample books"}
{"time":"2026-10-30T23:16:27.289953855Z","level":"INFO","msg":"catalog listening","addr":":8080"}
{"time":"2026-10-30T23:16:30.261914713Z","level":"INFO","msg":"shutdown signal received","signal":"terminated"}
{"time":"2026-10-30T23:16:30.262030119Z","level":"INFO","msg":"shutdown complete"}
```

### Deliberate failures

Two of the runs below fail on purpose, and each shows a control working. The
busybox run without flags is a contrast, not a failure: it succeeds, and it
shows what the flags change.

**No shell.** Override the entrypoint with a shell. The image has none, so the
container never starts. This is the no-shell property from the threats table:

```sh
docker run --rm --entrypoint sh bookstore/catalog:dev -c 'echo hi'
```

<!-- gate: output -->
```text
docker: Error response from daemon: failed to create task for container: failed to create shim task: OCI runtime create failed: runc create failed: unable to start container process: error during container init: exec: "sh": executable file not found in $PATH
```

**Read-only root and dropped capabilities.** The catalog image has no shell to
run a write, so this check uses busybox, a small image that has one. The
digest is the busybox 1.36 image. The `tr` only replaces tabs in the output
with spaces, so the lines read as plain text.

```sh
# busybox:1.36, pinned by digest
docker run --rm busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 sh -c 'touch /probe && echo wrote-probe; grep -E "CapEff|NoNewPrivs" /proc/self/status' | tr '\t' ' '
```

<!-- gate: output -->
```text
wrote-probe
CapEff: 00000000a80425fb
NoNewPrivs: 0
```

That contrast run, with no flags, shows the write succeeding, the capability set
full, and `no-new-privileges` off. Now the same command with the three flags.
This run fails on purpose:

```sh
# busybox:1.36, pinned by digest
docker run --rm --read-only --cap-drop=ALL --security-opt=no-new-privileges busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 sh -c 'touch /probe && echo wrote-probe; grep -E "CapEff|NoNewPrivs" /proc/self/status' | tr '\t' ' '
```

<!-- gate: output -->
```text
touch: /probe: Read-only file system
CapEff: 0000000000000000
NoNewPrivs: 1
```

The write is denied, the capability set is empty, and `NoNewPrivs` is 1. The
three flags changed the three things the contrast run showed: the writable root,
the capability set and `NoNewPrivs`.

### The same service, built naively

The chapter's Dockerfile is a multi-stage build on a distroless base. This
step is a deliberate action: it builds the same service in one stage on the
full Go image, with no `USER` line, and then measures both. The base is pinned
by digest, so the measurement repeats. It continues in the scratch directory
from [the `.dockerignore` check](#what-a-dockerignore-keeps-out-of-the-image).
The hardened build is the chapter's own Dockerfile under a lab tag, so that
cleanup is one filter:

```sh
cat > df/naive <<'EOF'
# golang:1.26.12, pinned by digest here so the measurement repeats
FROM golang@sha256:2c0eaf6743e8e92dbd002be17345b4abe0579a4c76cb393d2bd7cf1c6d23f8bb
WORKDIR /src
COPY . .
RUN go build -o /catalog .
EXPOSE 8080
CMD ["/catalog"]
EOF
docker build -q -f df/naive -t p00-02-hyg/naive:dev catalog > /dev/null && echo "naive built"
docker build -q -t p00-02-hyg/catalog:dev catalog > /dev/null && echo "hardened built"
```

<!-- gate: output -->
```text
naive built
hardened built
```

The table takes every value from the recording of this lab. The sections
below show where each one comes from:

| | naive | hardened |
|---|---|---|
| Disk usage / content size | 1.72GB / 402MB | 29.7MB / 6.87MB |
| Layers, filesystem entries | 10, 42534 | 14, 1454 |
| Trivy OS package findings | 1846 (CRITICAL 2, HIGH 150, MEDIUM 648, LOW 971, UNKNOWN 75) | 0 |
| Trivy language package findings | 12 (all UNKNOWN) | 2 (both UNKNOWN) |
| hadolint | no findings, exit 0 | no findings (see [Lint the Dockerfile first](#lint-the-dockerfile-first)) |
| `Config.User` | empty, so root (uid 0) | 65532:65532 |
| Tools in the image | sh, curl, wget, git, gcc, make present | no shell |

Sizes come from `docker image ls`. The hardened row reads 29.7MB and 6.87MB
here, and 29.1MB and 6.86MB in [the chapter's earlier
listing](#build-the-image), for the same Dockerfile. The two recordings ran
on different engines on different days, and this chapter does not explain
the small difference. Compare rows within one recording, and compare ratios,
not counts.

```sh
docker image ls --filter 'reference=p00-02-hyg/naive' --filter 'reference=p00-02-hyg/catalog'
```

<!-- gate: output -->
```text
# ...
IMAGE                    ID             DISK USAGE   CONTENT SIZE   EXTRA
p00-02-hyg/catalog:dev   e61401ffe0eb       29.7MB         6.87MB        
p00-02-hyg/naive:dev     7286079a38a5       1.72GB          402MB        
```

The output starts with a `WARNING` line about human-readable output, which
the block elides. Count the layers and the filesystem entries in each saved
image:

```sh
for i in naive catalog; do
  docker save p00-02-hyg/$i:dev -o $i.tar && mkdir saved-$i && tar -xf $i.tar -C saved-$i
  echo "$i: $(jq -r '.[0].Layers | length' saved-$i/manifest.json) layers, $(for l in $(jq -r '.[0].Layers[]' saved-$i/manifest.json); do tar -tf saved-$i/$l; done | wc -l) filesystem entries"
done
```

<!-- gate: output -->
```text
naive: 10 layers, 42534 filesystem entries
catalog: 14 layers, 1454 filesystem entries
```

Scan the saved images with Trivy, and count the findings by class and
severity. The scan is limited to vulnerabilities, and the output is JSON that
the `jq` program counts:

```sh
for i in naive catalog; do
  echo "$i image, Trivy 0.76.1 vulnerability scan of the saved image:"
  trivy image --quiet --input $i.tar --format json --scanners vuln | jq -r '
    [.Results[]? | .Class as $c | (.Vulnerabilities // [])[] | {c: $c, s: .Severity}] as $v
    | ["os-pkgs","lang-pkgs"][] as $c
    | [$v[] | select(.c == $c)] as $m
    | "  \($c): \($m | length) total (" + (["CRITICAL","HIGH","MEDIUM","LOW","UNKNOWN"] | map(. as $s | "\($s) \([$m[] | select(.s == $s)] | length)") | join(", ")) + ")"'
done
```

<!-- gate: output -->
```text
naive image, Trivy 0.76.1 vulnerability scan of the saved image:
  os-pkgs: 1846 total (CRITICAL 2, HIGH 150, MEDIUM 648, LOW 971, UNKNOWN 75)
  lang-pkgs: 12 total (CRITICAL 0, HIGH 0, MEDIUM 0, LOW 0, UNKNOWN 12)
catalog image, Trivy 0.76.1 vulnerability scan of the saved image:
  os-pkgs: 0 total (CRITICAL 0, HIGH 0, MEDIUM 0, LOW 0, UNKNOWN 0)
  lang-pkgs: 2 total (CRITICAL 0, HIGH 0, MEDIUM 0, LOW 0, UNKNOWN 2)
```

The chapter's Trivy block reports one finding for the catalog. This scan
reports two. List them:

```sh
trivy image --quiet --input catalog.tar --format json --scanners vuln | jq -r '.Results[]? | .Class as $c | (.Vulnerabilities // [])[] | "\($c) \(.VulnerabilityID) \(.PkgName) \(.InstalledVersion) \(.Severity)"'
```

<!-- gate: output -->
```text
lang-pkgs CVE-2026-39824 golang.org/x/sys v0.34.0 UNKNOWN
lang-pkgs CVE-2026-97050 stdlib v1.26.12 UNKNOWN
```

The first is the `golang.org/x/sys` finding from the chapter's scan. The
second is a record for the standard library, `stdlib v1.26.12`, which the
chapter's scan did not list. The Dockerfile and the Go toolchain pin are the
same in both builds, so the difference most likely comes from the scanner's
vulnerability data, which changes over time. This chapter did not compare the
two databases, so that cause is the likely one, not a proven one. The count
depends on the date of the scan.

The hardened image's two findings are in the binary: one module it links,
and the standard library that the toolchain compiled in. A rebuild with newer
versions is the fix, as the Trivy section of this chapter says.

Now the linter, and the user in the image metadata:

```sh
# hadolint v2.15.1, pinned by digest
docker run --rm -i ghcr.io/hadolint/hadolint@sha256:32dac94127fd60b7b7e3fbfc65e1383b9b5e25c9bfd7b8536de7a539fe68a12d /bin/hadolint --no-color - < df/naive; echo "exit=$?"
```

<!-- gate: output -->
```text
exit=0
```

```sh
for i in naive catalog; do echo "$i: User=$(docker image inspect --format '{{.Config.User}}' p00-02-hyg/$i:dev)"; done
```

<!-- gate: output -->
```text
naive: User=
catalog: User=65532:65532
```

Last, the tools that a process in the naive container can use. This run has
no `--user`, so it shows the default user of the image:

```sh
docker run --rm --read-only --cap-drop=ALL --security-opt=no-new-privileges --entrypoint sh p00-02-hyg/naive:dev -c 'echo "uid in the naive container: $(id -u)"; for t in sh curl wget git gcc make; do command -v $t >/dev/null && echo "$t: present" || echo "$t: absent"; done'
```

<!-- gate: output -->
```text
uid in the naive container: 0
sh: present
curl: present
wget: present
git: present
gcc: present
make: present
```

What the measurement shows:

- The linter passes the naive file. The file has no line that a hadolint
  rule flags, so the exit code is 0. A linter reads the Dockerfile, and the
  problems here are in the image. A missing `USER` line is not one of the
  rules that fired in this run.
- The findings are in the image, not in the Dockerfile. The 1846 OS package
  findings come from the packages of the full Go image, which a static
  binary does not need at run time. The hardened image reports none, because
  it holds the binary and a few base files, so the scan has little to report.
- The 2 findings in the hardened image are in the binary. Only a rebuild with
  newer versions removes them.
- The naive base is pinned by digest, so the measurement repeats. The counts
  still depend on the vulnerability database, so compare ratios. The naive
  content is more than 50 times the size of the hardened content.
- The chapter's earlier count of 1 is now 2. The likely cause is the
  scanner's data, as described above.

### glibc, musl and static binaries

Alpine's C library is musl, and Debian's is glibc. The musl wiki lists the
differences, among them the dynamic loader, and DNS over TCP, which musl did
not support before 1.2.4
([musl differences](https://wiki.musl-libc.org/functional-differences-from-glibc.html)).
A binary built for one therefore does not necessarily run on the other. The
distroless `static` image has no libc at all, and the `base` image adds glibc
([distroless base README](https://github.com/GoogleContainerTools/distroless/blob/main/base/README.md)).
This chapter did not measure the DNS difference.

Check the catalog binary first. It is copied out of the image built above:

```sh
docker create --name p00-02-hyg-cp p00-02-hyg/catalog:dev > /dev/null && docker cp p00-02-hyg-cp:/catalog bin-catalog && docker rm p00-02-hyg-cp > /dev/null
file -b bin-catalog | sed -E 's/, (Go )?BuildID.*//'
```

<!-- gate: output -->
```text
ELF 64-bit LSB executable, x86-64, version 1 (SYSV), statically linked
```

The catalog binary is static, so it needs no C library. That is what
`CGO_ENABLED=0` in the catalog's build step buys: cgo is off, and the binary
does not depend on a C library
([cgo](https://pkg.go.dev/cmd/cgo)).

Now take the `id` program from a glibc image, and put it on an Alpine image.
This step is a deliberate action: the image it builds does not run.

```sh
mkdir -p empty
cat > df/glibc <<'EOF'
# debian:trixie-slim (glibc) and alpine:3.23 (musl), each pinned by digest
FROM debian@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS src
FROM alpine@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
COPY --from=src /usr/bin/id /glibc-id
EOF
docker build -q -f df/glibc -t p00-02-hyg/glibc-on-musl:dev empty > /dev/null && echo built
docker create --name p00-02-hyg-cp p00-02-hyg/glibc-on-musl:dev > /dev/null && docker cp p00-02-hyg-cp:/glibc-id bin-glibc-id && docker rm p00-02-hyg-cp > /dev/null
file -b bin-glibc-id | sed -E 's/, (Go )?BuildID.*//'
```

<!-- gate: output -->
```text
built
ELF 64-bit LSB pie executable, x86-64, version 1 (SYSV), dynamically linked, interpreter /lib64/ld-linux-x86-64.so.2
```

On Debian the program runs and prints its user ID:

```sh
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges debian@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 /usr/bin/id -u
```

<!-- gate: output -->
```text
65532
```

On Alpine the same file fails:

```sh
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/glibc-on-musl:dev /glibc-id -u; echo "exit=$?"
```

<!-- gate: output -->
```text
exec /glibc-id: no such file or directory
exit=255
```

The message names `/glibc-id`, but that file is there. The missing file is
the loader the binary asks for, `/lib64/ld-linux-x86-64.so.2`, which the
Alpine image does not have. The message misleads, so read the `file` output
first. A `dynamically linked` binary with an `interpreter` line needs that
loader in the image.

### A base image policy

Three rules cover the base image. Each one has a check or a cited reason.

**Pin by digest, and keep the tag next to it.** The best practices page says
that a digest guarantees the same image even if the publisher replaces the
tag ([best practices](https://docs.docker.com/build/building/best-practices/)).
The check below counts the `FROM` lines that have no digest. The control is a
Dockerfile with a floating tag, so the check can be seen to fail:

```sh
unpinned() { grep -E '^FROM ' "$1" | grep -v -E '@sha256:[0-9a-f]{64}'; }
echo "FROM lines of the catalog Dockerfile:"; grep -E '^FROM ' catalog/Dockerfile | sed -E 's/@sha256:([0-9a-f]{12})[0-9a-f]+/@sha256:\1.../'
echo "not pinned by digest: $(unpinned catalog/Dockerfile | wc -l | tr -d ' ')"
printf 'FROM alpine:latest\nRUN true\n' > df/control
echo "control, a Dockerfile with a floating tag, not pinned by digest: $(unpinned df/control | wc -l | tr -d ' ')"
```

<!-- gate: output -->
```text
FROM lines of the catalog Dockerfile:
FROM golang:1.26.12-alpine@sha256:e48d0fb2a2d1... AS build
FROM gcr.io/distroless/static:nonroot@sha256:18f4cc26c9ff...
not pinned by digest: 0
control, a Dockerfile with a floating tag, not pinned by digest: 1
```

The catalog has no unpinned `FROM` line. The control has one, so the check
can fail, and its zero means something.

**Use the smallest base that runs the program.** A static binary built with
`CGO_ENABLED=0` runs on distroless `static`, or on `scratch`. A glibc binary
needs a base that has glibc, such as distroless `base`. An Alpine base brings
musl, so use it only when the image needs a shell and musl is acceptable. The
`:debug` variants of distroless images add a busybox shell. They are for
debugging, not for shipping
([distroless README](https://github.com/GoogleContainerTools/distroless/blob/main/README.md)).
This chapter did not build an Alpine final stage to compare with distroless.

**Rebuild on a schedule, and bump the pin by a reviewed change.** A digest
stops a tag from moving the bytes under you, and it also stops fixes from
arriving. The best practices page says to rebuild images regularly, and to
use `--pull` to check for a newer base. Distroless tracks upstream Debian and
opens a pull request when it updates, but it gives no fixed rebuild schedule.
The schedule belongs to your pipeline, and a weekly job, or a job that runs
when an advisory lands, is a common shape. That is advice, and this chapter
did not write or run such a job. The drift check below asks the registry what
each pinned tag points at now:

```sh
grep -E '^FROM ' catalog/Dockerfile | sed -n -E 's/^FROM ([^@ ]+)@(sha256:[0-9a-f]+).*/\1 \2/p' | while read -r ref pinned; do
  now=$(docker buildx imagetools inspect "$ref" | awk '/^Digest:/ {print $2; exit}')
  if [ -z "$now" ]; then echo "$ref: could not resolve the tag"
  elif [ "$now" = "$pinned" ]; then echo "$ref: the tag still points at the pinned digest"
  else echo "$ref: the tag has moved on, now ${now:0:19}..., pinned ${pinned:0:19}..."
  fi
done
```

<!-- gate: output -->
```text
golang:1.26.12-alpine: the tag still points at the pinned digest
gcr.io/distroless/static:nonroot: the tag has moved on, now sha256:8ce6dd87e982..., pinned sha256:18f4cc26c9ff...
```

The `golang` tag still points at the pinned bytes. The distroless tag has
moved to a newer digest since the Dockerfile was pinned. The pin still names
the bytes this Dockerfile was built on, so the sentence in
[the line-by-line walkthrough](#the-real-dockerfile-line-by-line) about the
digest stays true. The check does not say that the old digest is vulnerable.
The action for the second line is to rebuild, scan the new base, review the
change, and then bump the pin in a commit. This chapter keeps the old pin, so
the `docker image ls` row and the Trivy output above still match the
Dockerfile.

Clean up. Stop the server, remove the lab images, and delete the scratch
directory:

```sh
kill "$SRV_PID"
docker image ls -q --filter 'reference=p00-02-hyg/*' | sort -u | xargs -r docker image rm -f > /dev/null
cd / && rm -rf "${P0002_WORK:-}"
```

This removes only the images tagged `p00-02-hyg/`. The base images that the
steps pulled stay on the engine, and so does the BuildKit cache. They are
busybox, alpine, debian, golang, hadolint, and the golang-alpine and
distroless images of the catalog build. On an engine you use for other work,
list them with `docker image ls` and remove the ones you do not want with
`docker image rm`. `docker builder prune` clears the build cache.

### Cited, not run

The lab did not run the items below. Each one names the source that the
chapter relies on instead.

- **`ADD --unpack` extracting a remote tar.** The lab showed that a remote
  tar is not extracted by default, and it did not run the flag that
  extracts it. See the
  [Dockerfile reference](https://docs.docker.com/reference/dockerfile/).
- **A multi-stage build that leaks through its build stage.** The lab built
  no such image. The statement that the final stage carries only what it
  copies comes from the [best practices
  page](https://docs.docker.com/build/building/best-practices/), and the
  context transfer is shown only for the single stage build.
- **An Alpine final stage compared with distroless.** The lab measured no
  Alpine based build of the catalog.
- **The musl DNS behaviour.** The lab did not test DNS over TCP. See the [musl
  wiki](https://wiki.musl-libc.org/functional-differences-from-glibc.html).
- **A scheduled rebuild job.** No workflow was written or run. The advice
  follows the [best practices
  page](https://docs.docker.com/build/building/best-practices/).

## Production notes

> **In production:** build images in **CI**, not on a laptop, so what runs
> traces back to a commit. The scan from this chapter belongs in that pipeline,
> and Kubernetes will not vet an image for you. Signing and provenance are in
> [supply chain](../05-security/03-supply-chain.md) and
> [CI/CD](../07-delivery/03-cicd-pipeline.md).

> **In production:** match the image **architecture** to your nodes (e.g.
> `arm64` vs `amd64`) or publish a multi-arch manifest list: a frequent cause
> of `exec format error` `CrashLoopBackOff` when a laptop-built `arm64` image
> lands on `amd64` nodes.

## Quick Reference

Core image/container commands (Docker; `nerdctl`/`podman` are near-identical):

```sh
docker build -t name:tag ./context        # build an image from a Dockerfile
docker image ls                            # list local images (+ sizes)
docker image inspect name:tag              # entrypoint, user, env, layers, digest
docker history --no-trunc name:tag        # layers and the instruction behind each
docker run --rm -p 8080:8080 -e PORT=8080 --read-only --cap-drop=ALL --security-opt=no-new-privileges name:tag
docker top <name> -o uid,pid,args          # processes and their UID inside
docker save name:tag > name.tar            # write the image to a tar for a scanner
docker build --secret id=NAME,src=FILE ./context  # secret for a secret mount
docker buildx imagetools inspect name:tag         # prints the Digest line
ADD --checksum=sha256:<HASH> URL DEST             # Dockerfile: pinned fetch
trivy image --input name.tar               # scan the image for CVEs and secrets
docker run --rm -i <hadolint-digest> < Dockerfile   # lint a Dockerfile
docker ps                                  # running containers
docker stop <ID> / docker rm <ID>          # stop / remove (sends SIGTERM then SIGKILL)
docker pull / docker push name:tag         # registry round-trip
# After `docker push`, read the immutable digest the registry assigned:
docker inspect --format '{{index .RepoDigests 0}}' name:tag   # -> name@sha256:<DIGEST>
# You then reference that name@sha256:<DIGEST> form in manifests (NOT via
# `docker tag`, which can only create another *tag*, never a digest).
```

A `.dockerignore` at the root of the build context:

```text
.env
.git
*.pem
```

A secret mount in a Dockerfile, which writes nothing to a layer:

```dockerfile
RUN --mount=type=secret,id=NAME <command that reads /run/secrets/NAME>
```

Minimal production-shaped Dockerfile skeleton (multi-stage, non-root, static):

```dockerfile
# syntax=docker/dockerfile:1@sha256:<DIGEST>
FROM golang:<GO_VERSION>-alpine@sha256:<DIGEST> AS build
WORKDIR /src
COPY <DEPS-MANIFEST> ./          # copy dep manifests first → cache deps
RUN <FETCH-DEPS>
COPY . .
RUN <build -> /out/app>          # produce a single, ideally static, artifact

FROM gcr.io/distroless/static:nonroot@sha256:<DIGEST>   # tiny, no shell, nonroot user
COPY --from=build /out/app /app          # ship ONLY the artifact
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/app"]              # exec form → app is PID 1, receives SIGTERM
```

Image checklist before it goes near a cluster:

- [ ] Multi-stage: no compiler/source/secrets in the final image
- [ ] Minimal base (distroless/scratch) where feasible
- [ ] Runs as a non-root user; no unnecessary capabilities; run with
      `--read-only`, `--cap-drop=ALL` and `--security-opt=no-new-privileges`
- [ ] `ENTRYPOINT` in exec form (PID 1 gets signals → graceful shutdown)
- [ ] Tagged immutably / referenced by digest in deployment manifests
- [ ] Correct target architecture (or multi-arch manifest)
- [ ] Linted with hadolint, scanned with Trivy, and no secrets in the layers
      (read the layers, not only `docker history`)
- [ ] `.dockerignore` excludes `.env`, `.git`, keys and build output
- [ ] COPY by default; ADD only for a remote file, with `--checksum`
- [ ] no secret in ARG, ENV or a COPY that a later RUN deletes; use a
      secret mount
- [ ] base image pinned by digest, bump scheduled, tag moves checked
- [ ] Built in CI, scanned, and ideally signed

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Why are containers said to have a *weaker* isolation boundary than VMs, and what concrete Kubernetes defaults exist to compensate?**
    <details><summary>Show answer</summary>

    Containers on a node share one host kernel: a kernel CVE is a cross-container escape vector, whereas each VM has its own kernel. To compensate, Kubernetes pushes non-root users, dropped capabilities, read-only rootfs, seccomp, and (for very sensitive workloads) sandboxed runtimes like gVisor/Kata via RuntimeClass (see §Containers vs. VMs).

    </details>

2. **A teammate's Pod uses `image: bookstore/catalog:latest` and deploys two replicas. They report that one replica behaves differently from the other. What's the likely cause, and what's the fix?**
    <details><summary>Show answer</summary>

    `:latest` is a *mutable* tag: the two nodes pulled the image at different times and got different bytes under the same name. Default `imagePullPolicy` for `:latest` is `Always`, so each pull may see the registry at a different revision. Fix: pin by digest (`image@sha256:…`) or an immutable, never-reused tag so a name maps to exactly one set of bytes (see §Tags vs. digests).

    </details>

3. **The `catalog` Dockerfile copies `go.mod`/`go.sum` and runs `go mod download` *before* `COPY . .`. Explain the layer-cache reasoning. What would change if these two lines were swapped?**
    <details><summary>Show answer</summary>

    Docker invalidates a layer when its input changes, and every layer below the invalidation rebuilds. By copying dependency manifests first and downloading modules in a dedicated layer, that expensive layer stays cached as long as `go.mod`/`go.sum` are unchanged. Swapping the lines would invalidate `go mod download` on *any* source edit: every code change re-downloads modules from scratch (see §Hands-on: line-by-line, the `COPY go.mod` step).

    </details>

4. **The catalog image has no shell. What does `docker run --entrypoint sh bookstore/catalog:dev` show, and why does that matter if an attacker gets code execution in the process?**
    <details><summary>Show answer</summary>

    The run fails with `executable file not found in $PATH`, the deliberate failure in the hands-on. An attacker who gets code execution in the process still has to bring every tool with them. The read-only root refuses writes except to volumes you mount, so the foothold is much harder to use (see §Hands-on: Deliberate failures and §Threats and controls).

    </details>

5. **A Dockerfile copies a key, uses it, then runs `rm` on it. `docker run`
   shows no key. Is the image clean, and how do you check?**
    <details><summary>Show answer</summary>

    No. The layer that copied the key still holds it, and the delete only
    hides the file. Save the image with `docker save`, list the files in each
    layer, and read the key back from the layer that copied it. Use a secret
    mount instead, so the key never enters a layer (see
    [a deleted file](#a-deleted-file-is-still-in-the-image)).

    </details>

6. **`docker history | grep -i password` prints 0 on an image built with
   `COPY . .`. What does that prove?**
    <details><summary>Show answer</summary>

    Only that no instruction line matched. The history lists instructions,
    not files, so a copied `.env` does not show up in it. Read the files
    themselves, as the `.dockerignore` section does with `ls -A /app` and
    `cat`, and keep the file out of the context in the first place (see
    [what a .dockerignore keeps out](#what-a-dockerignore-keeps-out-of-the-image)).

    </details>

7. **Hadolint passes your single stage Dockerfile, and Trivy reports 1846
   findings for its image. Which tool is wrong?**
    <details><summary>Show answer</summary>

    Neither. Hadolint reads the Dockerfile, and Trivy reads the image. The
    findings come from the packages of the full Go base image, which the
    naive image ships. A multi-stage build on distroless carries none of
    them (see
    [the same service, built naively](#the-same-service-built-naively)).

    </details>

## Further reading

- **Poulton, _The Kubernetes Book_**: containers and images as the unit
  Kubernetes schedules; building and running them.
- **Lukša, _Kubernetes in Action_, 2nd edition**, "Understanding containers":
  Linux namespaces and cgroups, images and layers, the OCI model, from first
  principles.
- **Ibryam & Huß, _Kubernetes Patterns_, 2nd edition**: the "Image Builder"
  pattern: image build strategies and in-cluster builds.
- Official: <https://kubernetes.io/docs/concepts/containers/images/> covers
  images, tags, digests, and pull policy as Kubernetes consumes them. OCI
  specs: <https://github.com/opencontainers/image-spec>.
- Docker: <https://docs.docker.com/reference/cli/docker/container/run/> lists
  `--read-only`, `--cap-drop` and `--security-opt`, including
  `no-new-privileges`.
- Distroless: <https://github.com/GoogleContainerTools/distroless> describes
  the static base and its `:debug` variants, which add a shell.
- Hadolint: <https://github.com/hadolint/hadolint> documents the linter and
  the stdin form used in this chapter.
- Docker Dockerfile reference (`ADD`, `COPY`, `--checksum`, `--unpack`):
  <https://docs.docker.com/reference/dockerfile/>
- Docker build context and `.dockerignore`:
  <https://docs.docker.com/build/concepts/context/>
- Docker build secrets and secret mounts:
  <https://docs.docker.com/build/building/secrets/>
- Docker build best practices, including pinning and `ADD`:
  <https://docs.docker.com/build/building/best-practices/>
- OCI image layer spec, including whiteouts:
  <https://github.com/opencontainers/image-spec/blob/main/layer.md>
- musl, and its functional differences from glibc:
  <https://wiki.musl-libc.org/functional-differences-from-glibc.html>
- Distroless base images, and what `base` adds to `static`:
  <https://github.com/GoogleContainerTools/distroless/blob/main/base/README.md>
