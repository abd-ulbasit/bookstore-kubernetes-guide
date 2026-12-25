# Start any lab, and check it

Every lab in this guide builds on earlier ones. Two commands let you begin with
the chapter you are interested in, and tell you whether its result is there.
Run them from the root of the repository, on your own machine:

```sh
make lab-list                # the chapters that have the commands
make lab-start CH=02.03      # bring a kind cluster to the first step of a lab
make lab-check CH=02.03      # check the result, one line per point
```

They need `docker`, `kind`, `kubectl`, `make` and Python 3.8 or newer. Some
chapters' own commands need more:

| Tool | Chapters |
|---|---|
| `helm` | 02.04 to 02.06, 06.01 to 06.04, 06.06, 07.01, 07.04, 07.05, 08.02, 08.05, 09.01 |
| `openssl` | 02.04 to 02.06, 03.02, 06.01, 06.03, 06.04, 06.06, 07.01, 08.05, 09.01 |
| `jq` | 06.01, 06.02, 09.01 |

Some steps of 07.02 and 07.05 scan with `trivy`, and one of 07.04 uses the
`argocd` client. No point of `lab-check` needs either.

Chapter [00.07](../../00-foundations/07-local-cluster-setup.md) installs the
tools for the local cluster.

So far these chapters have the commands:

| Part | Chapters |
|---|---|
| 00, foundations | 00.07 and 00.08. The other chapters read, explain, or remove what they make |
| 01, core workloads | 01.01 to 01.08 |
| 02, networking | 02.01 to 02.08 |
| 03, config and storage | 03.01 to 03.06 |
| 04, scheduling | 04.01 to 04.03. 04.04 and 04.05 run as scripts that make and delete clusters of their own |
| 05, security | 05.00 to 05.02, 05.05, 05.07, 05.08 and 05.10. Not 05.03, 05.04, 05.06 or 05.09 |
| 06, production readiness | 06.01 to 06.06. 06.07 and 06.08 have scripts that check themselves |
| 07, delivery | 07.01, 07.02, 07.04 and 07.05. 07.03 mostly scans files, and 07.06 to 07.09 are scripts that clean up after themselves |
| 08, day 2 operations | 08.01 to 08.05. 08.06 to 08.08 are scripts that make and delete what they use and check themselves |
| 09, end to end | 09.01. lab-start makes the cluster and the images, and you assemble the rest |

## `make lab-start`

It creates the guide's kind cluster if it is missing, builds and loads the
Bookstore images, and applies what the earlier chapters applied. It waits until
that runs, prints what is in the cluster, and names the step to begin with.

- **It always returns to the first step.** Run it again to start over: it
  removes what this lab and every lab it does not build on left, and says what
  it removed. It also removes what an earlier lab left and this one must not
  find, such as the Ingress of chapter 02.04 when you start 02.05. Only the
  definitions (CRDs) that chapters 02.04 and 02.05 install, and one of the
  Loki chart of chapter 06.02, stay in the cluster, with the admission policy
  that comes with those of the Gateway API: other work may depend on them.
- **It can delete your Bookstore data.** Do not keep anything you need in the
  guide's cluster. The starts of 00.07, 05.01 and the labs of Parts 06, 07 and
  08 that you do not build on can delete it too, and 09.01 makes a used cluster
  again. A start in Part 01 deletes the `bookstore` namespace, with
  its database (01.06 keeps the namespace and removes the workloads and the
  database that other labs left). A start of 02.01, 02.02 or 04.02 removes the
  database too, and so can the start of any other lab that does not build on
  the one that made it.
- **It applies the chapters' own files and commands.** Nothing is copied, so
  the state is the one the text describes.
- **It never touches another cluster.** Its commands run with a kubeconfig that
  holds the guide's kind cluster and nothing else. If your `kubectl` points at
  any other cluster, it changes nothing and says how to switch, because the
  chapter's commands would go there. When it creates a cluster, kind points
  `kubectl` at the new one, and the command prints how to go back.
- **It writes a few files to `full-guide/`,** where the chapter's commands look
  for them: manifests that the chapter tells you to save, and in chapter 02.04 a
  throwaway certificate and its key. A file of the same name is overwritten.
  Git ignores all of them.
- **Part 04 needs three nodes.** Its labs use a cluster that is also named
  `bookstore`, with the config the chapter shows. 08.01 has three nodes too,
  with the same zones, so one cluster serves it and Part 04. Chapter 06.05
  needs one with four nodes. 09.01 has four nodes too and
  publishes ports 80 and 443 of your machine. If the cluster you have has another
  number of nodes, or other published ports, lab-start changes nothing and prints
  the command that deletes it. The same happens when you go back to a lab for
  one node. 09.01 alone deletes a used cluster itself and makes it again. If
  another program on your machine uses port 80 or 443, it stops before that and
  says how to find the program.
- **Some labs have a cluster of their own,** such as `p02-07-i` for chapter
  02.07. Then it prepares that one, and makes it again if it was used. Each
  cluster takes memory, so delete the ones you are done with:
  `kind delete cluster --name NAME`.

`make lab-list` shows how long each one took on a GitHub runner that had nothing
cached: the slowest of several runs, between 44 seconds and 5 min 11 s. The images
are built and pulled only once, so a laptop is slow the first time. For chapter
02.04, on an Apple M1 Pro with 4 CPUs for Docker, lab-start took 6 min 7 s with
two of the three images still to build, and 45 seconds when run again.

## `make lab-check`

Each line is one point of the lab: `passed`, or `not yet` with what was
expected, what was found, the step to look at and a hint. The hint does not give
the solution. Where it can, a check asks for behaviour: a request that must be
answered, or one that must get no answer.

```text
not yet  2. The client Pod runs in netdemo
            expected: Running
            found:    pods "client" not found
            look at:  "2. Pod to Pod across namespaces: the threat, working"
            hint:     The Pod is the third object in netdemo.yaml.
```

It changes nothing in the cluster. Its requests come from a short-lived Pod
([probe.yaml](probe.yaml)) that carries the guide's baseline, never counts as
Ready, and is deleted at the end. A few checks need a client outside the
cluster and use a container on the Docker network instead. A check that does not
match is repeated for 15 seconds, because a cluster needs a moment to settle.

The exit code is 0 only if every point passed. `make` turns any other result
into its own exit code 2.

A check reads the state at the end. Where a step puts something back, or ends
where it began, its check also passes before you do that step. So `passed` means
that the result is there, not that you ran the step.

Some chapters have later steps that the commands do not cover. The line near
the end of each lab says which steps `lab-check` reads.

Some steps are one script that checks itself and cleans up, such as steps 6a to
6h of chapter 02.06, steps 4a to 4k of chapter 01.07 and section 7 of chapter
03.05. `lab-check` does not cover those.

## Add a chapter

Write one file, `CHAPTER.ini`, in `full-guide/examples/labs/`.
[02.03.ini](02.03.ini) is a short example. It holds no copy of a command or a
manifest: it names the chapter's own blocks by a text that only one block holds,
and the unit tests fail when that is no longer true.

| Section | What it says |
|---|---|
| `[lab]` | `chapter`: the file under `full-guide/`. `begin`: how the heading of the first step starts. `after`: the lab whose result this one starts from. `images`: Bookstore services to build and load. `cluster`, `kind-config`, `fresh = yes`: for a lab with a cluster of its own. `note`: one thing to know before beginning. `measured`: how long lab-start took, and where. |
| `[files]` | A file that the chapter tells the reader to save, and a text from its YAML or JSON block. Several texts are joined into one file. |
| `[steps]` | `start`: the last steps before the lab begins. `leaves`: what later labs need from this one. `clean`: how to remove what no later lab needs; every start does it. `undo`: how to remove the rest, for a start of this lab or of one that does not build on it. |
| `[values]` | A name for something read from the cluster, used as `{name}` in a check. |
| `[check ...]` | One line of `lab-check`. |
| `[proof]` | How CI proves the file: `walk`, the chapter's commands; `break`, one command that spoils the result; `fails`, the checks that must then fail. |

The lines of `start`, `leaves`, `clean`, `undo` and `walk`:

| Line | Does |
|---|---|
| `kubectl ARGS` | runs it; in `clean` and `undo`, a missing object is fine |
| `block "TEXT"` | runs the chapter's shell block that holds TEXT; `block 02.01 "TEXT"` takes it from another lab's chapter |
| `save FILE ...` | writes files that `[files]` names to `full-guide/` |
| `sections "1." "4."` | every shell block from step 1 to the end of step 4 |
| `skip "TEXT"` | after `sections`: leaves out the block that holds TEXT |
| `uninstall NAME NAMESPACE` | removes a Helm release if it is there |

A check has a `step` (how its heading starts), a `hint`, an `expect`, and one of:

| Check | Passes when |
|---|---|
| `get = pod web -n shop -o jsonpath={.status.phase}` | `kubectl get` prints `expect`; the order of words does not matter. With `body`, a regular expression, the output must match that instead, and `expect` only says what is expected |
| `lookup = NAME` with `from = NAMESPACE` | the name resolves, from a Pod in that namespace, to `expect`: an address or `no such name` |
| `request = URL` with `from = NAMESPACE` | curl gets the status `expect`, such as `200`, `no answer` or `connection refused` |

A request can also have `labels` and `node` for the Pod it comes from
(`from = outside` is a container on the Docker network), `body` (a regular
expression), `resolve`, `ca`, `insecure`, `timeout`, `repeat` (new connections),
`reuse` (one connection), `parallel`, `distinct` (how many different answers),
`grpc` and `pad` (characters added to the URL). A check cannot read a Secret,
except for a certificate.

Then prove it. This needs a machine without the lab's cluster, and does what
CI does for every file here:

```sh
python3 .github/scripts/lab_proof.py 02.03
```

It starts the lab, sees `lab-check` fail, starts it again, runs the chapter's
commands, sees `lab-check` pass, breaks one thing, sees exactly the named checks
fail, and starts once more. Then it does the lab before this one and starts this
one again. After each start, the cluster must hold the same objects as after the
first. A chapter command that fails stops the proof only when a check depends on
it, so read the log too. In a pull request the
`lab-commands` workflow does it for each chapter that the change affects, and
for all of them once the pull request is ready. A Part that gets its first file
also needs a line under `paths` in `.github/workflows/lab-commands.yml`, and the
unit tests say so when it is missing.
