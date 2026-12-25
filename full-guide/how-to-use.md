# How to use this guide

Read the parts in order: each builds on the last, and the Bookstore manifests
are cumulative. If you only have a week, or one kind of work in mind,
[appendix E](appendix/E-learning-paths.md) gives ordered paths: a fast track,
the full course, a platform track, and a track for Go services, controllers and
an LLM platform. For the long, ordered route through every chapter, with
checkpoints, hours and a troubleshooting gauntlet to practise on, read
[appendix G](appendix/G-mastery-path.md). Keep
[appendix A](appendix/A-kubectl-cheatsheet.md) and
[appendix B](appendix/B-glossary.md) open as you work.

The [table of contents](contents.md) lists every chapter.

## Finding things on the site

- **Menu.** The tabs at the top group the Parts by subject, and the column on
  the left shows the Parts of the open tab. "Next" at the foot of a page
  follows the numbers of the chapters.
- **Search.** Press `/`, `s` or `f` and type a question, an error message or a
  chapter's number, such as `12.13`. The arrow keys move through the results
  and Enter opens one. A result names its Part, its chapter and its section.
  The search runs in your browser, and no search service gets what you type.
  Opening a result puts the words it matched into the address of the page.
- **Meanings.** A term with a dotted underline has its meaning in the
  [glossary](appendix/B-glossary.md). Point at it, tap it or move to it with
  the Tab key. Escape closes the meaning.
- **Full or Essentials.** Under the title of most chapters are two buttons with
  reading times. Full is the whole chapter and what you get until you choose.
  Essentials closes the sections that a first reading can skip and shows the
  first lines of long blocks. Nothing is removed: a closed title opens with a
  click, and so does a link or a search result that leads into it. Your browser
  keeps the choice for all chapters, and nothing about what you read is kept.

### How the hours are counted

The [start page](README.md) and [appendix E](appendix/E-learning-paths.md) give
one figure for a goal or a path: the "Estimated time" that its chapters give for
reading and for hands-on, added up. Reading every line and running every lab
takes longer:

| Goal | By the chapters' own times | Every line and every lab |
|---|---|---|
| Get a first app running | <!-- size:first-app -->14 chapters, about 20 hours<!-- /size --> | <!-- size:upper-first-app -->about 60 hours<!-- /size --> |
| Run it safely in production | <!-- size:production -->72 chapters, about 100 hours<!-- /size --> | <!-- size:upper-production -->about 465 hours<!-- /size --> |
| Build and run a platform | <!-- size:platform -->64 chapters, about 95 hours<!-- /size --> | <!-- size:upper-platform -->about 540 hours<!-- /size --> |
| Serve ML and LLM workloads | <!-- size:models -->28 chapters, about 50 hours<!-- /size --> | <!-- size:upper-models -->about 225 hours<!-- /size --> |
| Practise fixing broken clusters | <!-- size:repair -->11 chapters, about 15 hours<!-- /size --> | <!-- size:upper-repair -->about 95 hours<!-- /size --> |
| Go services and an LLM platform (appendix E, Path 4) | <!-- size:llm-platform -->21 chapters, about 35 hours<!-- /size --> | <!-- size:upper-llm-platform -->about 175 hours<!-- /size --> |

Both are estimates to plan with. Nobody has timed readers.

- **The chapters' own times.** "Half-day" counts as 4 hours, and a range counts
  as its middle. What a chapter adds in words, such as a second lab, is not
  counted. The estimates of <!-- size:not-counted -->6 chapters (02.08, 19.07, 20.02, 20.03, 20.04, 20.05)<!-- /size -->
  give no reading time, so these count as zero.
- **Every line and every lab** is the pace of
  [appendix G](appendix/G-mastery-path.md#hours): one hour for every 350 lines of
  a chapter, with its code and output, and one hour for each lab.

The paths of [appendix F](appendix/F-concept-map.md#section-4-topic-driven-reading-paths)
name one rough figure each, which follows neither count.

## How chapters are structured

Every chapter follows the same ten-section anatomy, in order:

1. **Title + one-line summary**
2. **Why this exists**: the problem it solves (motivation before mechanism)
3. **Mental model**: a one-paragraph intuition
4. **Threats and controls**: a table of the threats specific to the subject, the control the chapter teaches, and where the topic goes deeper
5. **Diagram(s)**: Mermaid for flow/architecture/lifecycle, ASCII for inline structure
6. **Hands-on with the Bookstore**: runnable, copy-pasteable, builds on the previous chapter
7. **How it works under the hood**: internals depth, not just usage
8. **Production notes**: HA, cloud differences, pitfalls/anti-patterns (`> **In production:**` callouts)
9. **Quick Reference**: key `kubectl` commands + a minimal manifest skeleton + a short checklist
10. **Further reading**: a specific book citation + the official docs URL

A **Test your understanding** section, with at least one question on the
chapter's security dimension, sits before Further reading.

### Callout legend

> **In production:** Throughout the guide, a block quote that begins with
> **`In production:`** flags how something differs in a real production / managed
> cloud environment versus the local kind setup: HA topology, cloud
> provider behavior, scale considerations, and anti-patterns to avoid. When you
> are only learning locally you can skip these; when you go to production, they
> are the important part.

## Prerequisites

- Comfort with a Unix-like command line and basic Linux/HTTP concepts.
- **Git**, to get the manifests and the lab scripts.
- **Docker** (or another OCI runtime): kind runs the cluster in containers.
- **kubectl**: the Kubernetes CLI (install in [Part 00 ch.07](00-foundations/07-local-cluster-setup.md)).
- **kind** for the local cluster.
- ~4 GB RAM free for the local cluster + Bookstore.
- (Optional, used in later parts) `helm`, `kustomize` (built into recent
  `kubectl`), and the `argocd` CLI, each installed in the chapter that needs it.

No cloud account is required for any hands-on.

## Running the examples locally

The labs come in two kinds. In some you type the steps, and the chapter gives
the commands and files. A lab that says **Run it with its script** is run by a
script in `examples/security-lab/labs/`, and its blocks show what that script
runs and prints: they use functions, variables and files that only the script
has, so run the script and read the blocks beside its output.

Get the examples. The commands of a chapter start in the folder `full-guide/`,
unless it says otherwise:

```sh
git clone https://github.com/abd-ulbasit/bookstore-kubernetes-guide.git
cd bookstore-kubernetes-guide/full-guide
```

Many command blocks have comments. zsh, the shell of a new terminal on macOS,
does not accept a comment that you type or paste: it passes the `#` to the
command, and an apostrophe in the comment opens a quotation that swallows the
lines after it. Turn comments on, for this terminal and for later ones:

```sh
setopt interactive_comments
echo 'setopt interactive_comments' >> ~/.zshrc
```

bash accepts them as it is.

Install kind. Part 00 ch.07 also installs kubectl with a checksum check:

```sh
# kind (Kubernetes IN Docker); v0.33.0 defaults to Kubernetes v1.37.0
go install sigs.k8s.io/kind@v0.33.0
#   or: brew install kind, then check that `kind version` says v0.33.0
```

Create a cluster:

```sh
kind create cluster --name bookstore

kubectl cluster-info
kubectl get nodes
```

Build and load the Bookstore images (full instructions in
[`examples/bookstore/app/README.md`](examples/bookstore/app/README.md)):

```sh
cd examples/bookstore/app
docker build -t bookstore/catalog:dev         ./catalog
docker build -t bookstore/orders:dev          ./orders
docker build -t bookstore/payments-worker:dev ./payments-worker
docker build -t bookstore/storefront:dev      ./storefront

kind load docker-image bookstore/catalog:dev --name bookstore   # repeat per image
```

Tear down when done:

```sh
kind delete cluster --name bookstore
```

You can also begin in the middle of the guide. From the root of the repository,
`make lab-start CH=02.03` brings a kind cluster to the first step of that
chapter's lab, and `make lab-check CH=02.03` checks the result. Many chapters
of Parts 00 to 09 have these commands so far.
[Start any lab, and check it](examples/labs/README.md) explains them and says
what else they need.

## Reading this guide as a rendered site

This guide is authored as plain Markdown: that is the source of truth, and
the GitHub repository tree is the canonical reading experience. The same
content is also published as a rendered **MkDocs Material** site:

- **Live site:** <https://k8s-guide.basit.engineer/>
  (the URL is set in `mkdocs.yml` at the project root; every push to `main`
  rebuilds and redeploys the site via the `.github/workflows/docs.yml`
  workflow).
- **Local preview:** from the project root (one level above `full-guide/`)

  ```sh
  pip install -r requirements.txt
  make serve              # http://127.0.0.1:8000, needs Node 24
  # or one-shot build:
  make build              # writes a static site/ tree
  ```

  Python 3.10+ is recommended. The rendered site adds full-text search,
  light/dark mode, code-copy buttons, tabbed blocks, and admonitions: all
  powered by the Material theme plus the `awesome-pages` and
  `git-revision-date-localized` plugins pinned in `requirements.txt`.

  The diagrams are Mermaid blocks in the Markdown, which GitHub shows as they
  are. On the site each one is a drawing, made by `make diagrams` before the
  build (`make serve` and `make build` run it), with a text version, and with
  buttons to enlarge it and to walk through a sequence step by step.

The site is a **rendered view** of the Markdown under `full-guide/`. Anything
you read on the site can also be read directly in this directory: chapter
files, code samples in `examples/`, runbooks and templates all live as
plain files in the repository. If something looks off on the site, the
Markdown source is authoritative.
