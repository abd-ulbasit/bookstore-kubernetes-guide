# 09: Securing LLM serving and the model supply chain

> Serving a language model adds four things the recommender in
> [ch.06](06-model-serving-and-inference.md) did not have: a model file that
> is code until shown otherwise, a runtime whose own API key does not cover
> every route, a per-tenant cost that a request cap does not bound, and an
> outbound path for whatever the model's callers do. The chapter scans,
> converts, lists, signs and verifies a model, serves it on vLLM under
> `restricted`, puts a gateway and an egress gateway around it, and maps the
> OWASP LLM Top 10 to what runs.

**Estimated time:** ~45 min read, ~35 min hands-on (the lab is scripted; its
committed run passed in 499s on a runner).

**Prerequisites:** [12.06](06-model-serving-and-inference.md): the pickle lab,
the bearer-token endpoint and the cost ceiling this chapter builds on ·
[12.07](07-ml-pipelines-and-workflows.md): eval records the model's SHA-256,
and serving does not check it yet ·
[05.03](../05-security/03-supply-chain.md): digests, SBOMs and signing for
images · [05.02](../05-security/02-pod-security.md): the `restricted` level ·
[05.07](../05-security/07-admission-control-and-policy-as-code.md):
ValidatingAdmissionPolicy · [02.06](../02-networking/06-network-policies.md):
default-deny and the DNS gotcha ·
[01.01](../01-core-workloads/01-pods.md#baseline): the baseline every Pod here
carries.

**You'll know after this:**

- say which OWASP LLM Top 10 items a platform team owns, and which belong to
  the application and to [12.10](10-securing-agents-and-mcp-servers.md)
- scan a model file, and say what a scanner that passes a file does not prove
- convert a pickle checkpoint to safetensors, and say why that removes the code
  path instead of detecting it
- record a model in a CycloneDX ML-BOM and validate it against the schema
- sign a model directory and refuse a changed copy before the server starts
- write an admission rule that refuses an unpinned model source, a moving
  revision, `--trust-remote-code` and an unpinned image
- run vLLM as non-root with a read-only root filesystem and no egress, and say
  which routes `--api-key` leaves open
- put a gateway in front with a per-tenant key, a rate limit and a body cap,
  cap the context length in vLLM, and allow-list an LLM API by hostname

<!-- tags: ml, llm-serving, vllm, model-supply-chain, security, modelscan, safetensors, model-signing, ml-bom, admission, egress, rate-limiting -->

## Why this exists

[12.01](01-why-ml-on-kubernetes.md) mapped the OWASP LLM Top 10 onto a
recommender. It marked LLM01, LLM05, LLM07 and LLM08 as "Not present". Those
rows were about the recommender, not about this service. This chapter serves a
real LLM, so every item in the OWASP list gets a status here: run in the lab,
cited to a source, or owned by [12.10](10-securing-agents-and-mcp-servers.md).

The earlier chapters left two controls open. The
[12.06](06-model-serving-and-inference.md) chapter says the load-time digest
check is "not in the predictor yet". [12.07](07-ml-pipelines-and-workflows.md)
calls signing "the next control". This chapter builds both. It loads a
checkpoint that runs code, shows the runtime's open routes, and shows a
request past the context length. Each risk is shown first and then closed, so
the reader sees the control work and not only the configuration.

The chapter teaches no new attack. Its job is to make the model a file the
platform can check, a server the platform can bound, and a tenant the platform
can limit, using the same baseline and gates the earlier parts used for images
and workloads.

## Mental model

A model is code and data from a stranger. The weights file may be a pickle,
and a pickle is a program that runs when it is loaded. The repository may
change after you reviewed it. Treat a model the way you would treat an image
from a registry you do not run yourself: name it exactly, check it, record it,
and verify it again where it runs.

The chain has nine links. Each link answers one threat, and none is enough
alone:

1. **Pinned source.** Name the model by repository and commit, never by a
   branch. The admission rule in step 12 refuses a moving revision.
2. **Fetch.** Download that commit and check every file against a recorded
   hash (step 8).
3. **Scan.** Run a scanner over the pickle files (steps 4 to 6).
4. **Convert.** Write the weights as safetensors, a format that does not run
   code when it is read (step 7).
5. **Record.** List the model in a CycloneDX ML-BOM and validate the BOM
   against the schema (step 9).
6. **Sign.** Sign the model directory (step 10).
7. **Verify at load.** An init container checks the signature before the
   server starts, and a copy with one byte changed does not start (steps 13 to
   15).
8. **Serve behind a gateway.** A NetworkPolicy admits only the gateway, and
   the gateway holds the keys, the route allow-list and the limits (steps 16
   to 18).
9. **Egress through a gateway.** Outside calls from the model server or an
   agent go through an egress gateway that allows names and nothing else
   (steps 20 and 21).

The lab does not run every link on the SmolLM2 weights. The lab fetches
SmolLM2 as an allow-list of eight files, and its weights are in
safetensors, so the scan and the conversion run on small sample checkpoints
that the lab writes. The real model goes through the
fetch, record, sign and verify links.

A scan is a filter. It catches what its rules know about, and it can miss the
rest. Hugging Face says its own pickle scan is "not 100% foolproof"
([pickle security](https://huggingface.co/docs/hub/security-pickle)). In step
6 ModelScan passes a pickle that runs code when it is loaded, so a clean scan
result is not proof that a file is safe. A scanner that flags a file is useful
evidence, and a scanner that passes one is not.

A signature proves who signed which bytes. It does not prove that the weights
are good. The OpenSSF model signing format records a file hash for each file
in the model directory ([model signing spec][oms-spec]). A model that was
poisoned before it was signed verifies cleanly. Signing protects the bytes
after the signature, and it says nothing about the bytes before it.

Safetensors is different in kind. The format stores tensors and a JSON header,
and the Hugging Face project describes it as "a new simple format for storing
tensors safely (as opposed to pickle)". Its list of main oppositions gives
pickle as "Unsafe, runs arbitrary code"
([safetensors](https://github.com/huggingface/safetensors)). Converting
removes the code path. A scanner only detects it.

## Threats and controls

Only threats specific to serving an LLM are listed here. Each control is one
this chapter runs, and the last column says where the topic goes deeper.

| Threat | Control this chapter teaches | Goes deeper |
|---|---|---|
| A model file runs code when it is loaded | Build a hostile pickle, scan it as a filter, then convert the clean checkpoint to safetensors (steps 3 to 7) | [12.06](06-model-serving-and-inference.md), [05.03](../05-security/03-supply-chain.md) |
| A model is swapped on the volume after review | Sign the directory, verify it in an init container, and refuse a changed copy (steps 10, 14, 15) | [05.03](../05-security/03-supply-chain.md) |
| An unvetted or moving source reaches the cluster | Admission rule that refuses an unpinned image, a hub name, a moving revision and `--trust-remote-code` (step 12) | [05.07](../05-security/07-admission-control-and-policy-as-code.md) |
| `--api-key` leaves `/metrics` and `/tokenize` open | Gateway with a route allow-list, and a NetworkPolicy that admits only the gateway (steps 16, 17) | [02.06](../02-networking/06-network-policies.md), [12.06](06-model-serving-and-inference.md) |
| One tenant's volume of requests costs everyone | Per-tenant key and rate limit and a body cap at the gateway, and a context cap in vLLM (step 18) | [12.06](06-model-serving-and-inference.md) |
| A prompt is written to a log | Request logging off, checked with a canary string in both logs (step 19) | [12.06](06-model-serving-and-inference.md) |
| The model server or an agent can call anywhere | Default-deny egress, and an egress gateway that allows named hosts only (steps 14, 20, 21) | [02.06](../02-networking/06-network-policies.md) |

### OWASP LLM Top 10 as a map of this service

The OWASP Top 10 for LLM Applications 2025 lists ten risks. The table gives
each one a row. The second column says where this service meets the risk. The
third says which control covers it and where it runs. The last column is the
status: run in the lab with its step, cited to a source, or owned by [12.10](10-securing-agents-and-mcp-servers.md).
A status of "run" means the lab showed the control working. It does not mean
the risk is gone.

| Item | Where this service meets it | Control and where it runs | Status |
|---|---|---|---|
| LLM01 Prompt Injection | Text sent to the model, and text it returns, is untrusted input to anything that reads it | No platform control. The 4k body cap in step 18 bounds cost (LLM10), not injection. The application decides what the text may do. | Owned by [12.10](10-securing-agents-and-mcp-servers.md) |
| LLM02 Sensitive Information Disclosure | A prompt that holds secrets or personal data could reach a log | Request logging is off in vLLM, and a canary in the prompt appears in no log line (step 19). The canary shows only that request logging is off. vLLM does not isolate tenants inside one process, which is the cross-tenant case in LLM02 (cited to the [vLLM security guide](https://docs.vllm.ai/en/latest/usage/security/), not run). Redaction before prompts leave the cluster is not run. | Run for logging (step 19); tenant isolation cited |
| LLM03 Supply Chain | Model files from a public hub, pickle code, and moving commits | Pinned commit and per-file hashes (step 8), scan (steps 4 to 6), safetensors (step 7), ML-BOM (step 9), signature (steps 10, 14, 15), admission (step 12) | Run (steps 3 to 12) |
| LLM04 Data and Model Poisoning | A signed model could have been poisoned before it was signed | A signature catches a swap after signing (steps 10, 15). It does not catch poison before signing. Training data is outside this chapter. | Run for a swap (steps 10, 15); poison not covered |
| LLM05 Improper Output Handling | The gateway returns the model's text to the caller | The caller must treat the text as untrusted. Nothing here checks the output. | Owned by [12.10](10-securing-agents-and-mcp-servers.md) |
| LLM06 Excessive Agency | No tools are defined for the model in this service | None here. The application decides what a model may call. | Owned by [12.10](10-securing-agents-and-mcp-servers.md) |
| LLM07 System Prompt Leakage | vLLM holds no system prompt | Any system prompt an application adds should be treated as readable. The application owns it. | Owned by [12.10](10-securing-agents-and-mcp-servers.md) |
| LLM08 Vector and Embedding Weaknesses | No vector store in this service | Nothing to run here. [12.28](28-a-retrieval-service-with-an-evaluation-gate.md) runs one, with two tenants and a planted document (LLM09 in the 2026 list). | Cited ([OWASP LLM Top 10](https://genai.owasp.org/llm-top-10/)) |
| LLM09 Misinformation | The model can be wrong | The evaluation gate in [12.07](07-ml-pipelines-and-workflows.md). It is a quality check, not a security control. | Cited (12.07) |
| LLM10 Unbounded Consumption | One tenant's requests, long contexts and outbound calls cost everyone | Body cap and per-tenant rate limit at the gateway, context length in vLLM (step 18). Egress rate limit at the egress gateway (step 21). | Run (steps 18, 21) |

Three OWASP pages back the rows above. The LLM03 page asks for an inventory
with an SBOM, names AI BOMs and ML SBOMs as an emerging area, points to OWASP
CycloneDX for them, and asks for signing and file hashes
([LLM03](https://genai.owasp.org/llmrisk/llm032025-supply-chain/)). It does
not discuss pickle, and its one mention of safetensors is the title of a
reference link, so the format choice in this chapter is the platform's own.
The LLM10 page asks for rate limits per source with quotas, input size limits,
and resource limits with timeouts and throttling
([LLM10](https://genai.owasp.org/llmrisk/llm102025-unbounded-consumption/)).
The LLM02 page asks for data sanitization before a prompt reaches the model
and for least-privilege access. It gives no logging guidance, so the logging
check in step 19 is this chapter's own ([LLM02][owasp-llm02]).

### What a platform team does first

Three items in the table can be enforced without the application's code:
LLM03, LLM10 and LLM02. They come first, because each one is a control the
platform sets on its own side of the wire.

- **LLM03.** The admission rule, the scanner, the conversion and the signature
  refuse a model before it runs. A Pod that declares a moving source in
  the ways the policy reads is refused, whether or not the application is
  well written.
- **LLM10.** The gateway's body cap and per-tenant rate limit, and vLLM's
  context cap, bound one tenant's use. The egress gateway's rate limit bounds
  an agent's outbound calls. None of them depends on the application counting
  its own requests.
- **LLM02.** Request logging is off, and the canary in step 19 checks that it
  stays off in the vLLM log and in the gateway log. The platform owns both
  settings.

LLM01, LLM05, LLM06 and LLM07 need the application and [12.10](10-securing-agents-and-mcp-servers.md). The platform can
keep the model server free of tools it does not need and keep the network
closed to what the application does not name. It cannot make the application's
text safe, so those rows stay owned by [12.10](10-securing-agents-and-mcp-servers.md).

The next sections build the lab in the order of the chain above. Each control
is shown working before the chapter moves on, and each deliberate failure is
labelled as one.

The chain is also a way to read an incident. When a model misbehaves, or a
request costs more than it should, the first question is which link let it
through. A missing signature points at link six or seven. A tenant key that
reaches a route it should not, points at link eight. Naming the link tells the
reader which control to check first, and which record to pull.

[oms-spec]: https://github.com/ossf/model-signing-spec
[owasp-llm02]: https://genai.owasp.org/llmrisk/llm022025-sensitive-information-disclosure/

## Diagrams

Two diagrams carry this part of the chapter. The first follows a model from
the public hub to the Pod that serves it. The second marks where trust changes
hands once the model is running. OWASP puts the same concern under LLM03,
Supply Chain: use only models from verifiable sources, and check their
integrity with signing and file hashes ([OWASP
LLM03:2025](https://genai.owasp.org/llmrisk/llm032025-supply-chain/)).

### The model supply chain, from hub to Pod (Mermaid)

```mermaid
flowchart LR
  A["Hub at a pinned commit<br/>12fd25f7"] --> B["Fetch and hash check<br/>every file, SHA-256"]
  B --> C["Sandboxed scan<br/>ModelScan and picklescan"]
  C --> D["Convert to safetensors"]
  D --> E["ML-BOM<br/>CycloneDX 1.6"]
  E --> F["Sign<br/>model-signing, P-256 key"]
  F --> G["Volume<br/>read-only /models"]
  G --> H["Init container<br/>verify the signature"]
  H --> I["vLLM serves the model"]
```

Read the chart from left to right. Each arrow is a place where the file can be
refused. The lab runs the scan and the conversion on sample pickle files,
because the weights the lab fetches are already safetensors; every other box
runs on the real model. The hash check refuses any file whose SHA-256 differs from the pinned
value. The scan runs in a sandbox, so a pickle that runs code on load does not
run on the host. Conversion removes pickle from the artifact that is served.
The safetensors README lists pickle among its main oppositions as "Unsafe,
runs arbitrary code"
([safetensors](https://github.com/huggingface/safetensors)). The ML-BOM
records what the model is. The signature binds every file to one key. The init
container checks the signature again, inside the Pod that serves the model, so
a copy changed on the volume does not start.

A scanner is one gate, not the whole of it. Hugging Face says its own pickle
scan is "not 100% foolproof" ([Hugging Face pickle
security](https://huggingface.co/docs/hub/security-pickle)). In the committed
run, ModelScan 0.8.8 reported no issues on a pickle that calls
`timeit.timeit`, and that pickle ran its print when loaded. picklescan 1.0.5
flagged the same file. This is why the lab checks the hash and the signature
as well as the scan.

### Trust boundaries of the served model (ASCII)

```text
 p12-09-client             p12-09-llm
+----------------+   (1)  +----------------------------+
| tenant client  |------->| gateway (nginx)            |
| holds a key    |        |  - API key on each route   |
+----------------+        |  - rate limit per tenant   |
                          |  - body size cap           |
                          |  - route allow-list        |
                          +-------------+--------------+
                                        | (2) allowed routes only
                                        v
                          +----------------------------+
                          | vLLM                       |
                          |  no egress                 |
                          |  model mounted read-only   |
                          +----------------------------+

 agent namespace                        p12-09-egress
+----------------+  (3)  +---------------------------------+
| agent          |------>| egress gateway                  |
+----------------+       |  - hostname allow-list          |
        |                +---------------------------------+
        |  direct egress is refused by NetworkPolicy
        x
   any other host
```

There are three boundaries, and the lab tests each one. At (1) a request
without a key gets a 401, and a body over the size cap gets a 413. Past the
gateway, a NetworkPolicy admits traffic to vLLM only from the gateway, and
vLLM has no route to the internet. At (2) the gateway forwards only the routes
on its list. vLLM's own security guide says not to rely on `--api-key` alone.
It also lists routes that stay open even with a key set, among them
`/metrics` and `/tokenize`, and it says vLLM does not isolate tenants inside
one process ([vLLM security](https://docs.vllm.ai/en/latest/usage/security/)).
The gateway is what separates tenants and routes, so it has to be in place
before the endpoint is exposed.

At (3) the agent's outbound calls go through the egress gateway, and the
NetworkPolicy refuses any other path out. The egress gateway forwards plain
HTTP by hostname only. It does not handle CONNECT, so it does not cover HTTPS
APIs. Treat it as a control for HTTP upstreams, and plan the HTTPS case
separately.

## Hands-on: a signed model behind a hardened endpoint

**Run it with its script.** The blocks below show what
[labs/12-09.sh](../examples/security-lab/labs/12-09.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/12-09.sh`.

This lab builds the chain from the first diagram on one kind node. Then it
starts vLLM behind a gateway and shows each boundary refusing a bad input.
Some steps are deliberate failures, and the transcript labels each one as
deliberate. The fields in a Pod's security context are explained in
[chapter 05.02](../05-security/02-pod-security.md), and the supply-chain
basics are in [chapter 05.03](../05-security/03-supply-chain.md).

### Lab header

**Tier A.** One kind node, on a GitHub Actions runner (Ubuntu 26.04.1, 4 vCPU,
about 16 GiB). CPU only. The kind node is a container, so the whole lab runs
inside Docker on the runner. Run it only against a kind cluster you own: the
script refuses any kubectl context whose name does not start with `kind-`.

- **Cluster.** kind v0.33.0 from
  [`cluster-restricted-default.yaml`](../examples/security-lab/kind/cluster-restricted-default.yaml),
  with the node image at Kubernetes v1.37.0 and kubectl v1.37.2.
- **Images.** Each third-party image is pinned by digest, with its tag in a
  comment. The vLLM build is the v0.35.0 x86_64 CPU image,
  `vllm/vllm-openai-cpu`. The tools image, `p12-09-tools:lab`, is built by the
  lab from the Python base below, so it carries the tag the build produced.

```text
vllm/vllm-openai-cpu@sha256:5af55dea0e78377c16e1c54d328e6a39134d62ea6c88374fd6bebe2918977a35 # v0.35.0-x86_64
nginx/nginx-unprivileged@sha256:0f745d7ec5cb09d75655840bbb697623f07feff3a35c5d9125c2275639c5bf55 # 1.31.11-alpine
python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
```

- **Packages.** ModelScan 0.8.8, picklescan 1.0.5, model-signing 1.1.1,
  safetensors 0.8.0 and cyclonedx-python-lib 11.14.0, all in the tools image
  built in Part 1.
- **Model.**
  [HuggingFaceTB/SmolLM2-135M-Instruct](https://huggingface.co/HuggingFaceTB/SmolLM2-135M-Instruct)
  at commit `12fd25f77366fa6b3b4b768ec3050bf629380bac`, licensed Apache-2.0.
  It comes from the public hub and is not gated.
- **Committed run.** [GitHub Actions run
  48684649265](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48684649265).
  The script ended with "all checks passed in 499s". The job that wraps it,
  which also builds the cluster, took 9 minutes 43 seconds.
- **Script and evidence.** The lab script is
  [`labs/12-09.sh`](../examples/security-lab/labs/12-09.sh), and the captured
  output is in
  [`evidence/12-09.txt`](../examples/security-lab/evidence/12-09.txt). Every
  output block in this chapter is checked against that file. A "step N" in
  this chapter is the `## step N` marker in that file. The helper files the
  lab writes (`probe.py`, `nonet.py` and the Python scripts run in the
  sandbox) are heredocs in the script.
- **What you need.** A kind cluster built as in
  [00.07](../00-foundations/07-local-cluster-setup.md), and local Docker,
  because the script builds an image and loads it into kind. About 6 GiB of
  free disk and 4 vCPU. An x86_64 host, because the vLLM image is x86_64 only.
  The script ran for 499s on the runner.
- **Cleanup.** The script deletes three namespaces (`p12-09-llm`,
  `p12-09-client` and `p12-09-egress`), one policy and its binding, and the
  one local image, `p12-09-tools:lab`. The model comes from the public hub,
  and nothing reaches a cloud account.

It took four runs. Runs 1 and 2 failed some of the script's own checks, and
runs 3 and 4 passed. Six things did not work the first time, and each one is
fixed in the lab now.

1. `docker build --progress=plain -q` was refused ("progress=plain and quiet
   cannot be used together"), so the tools image never existed. Every sandbox
   step failed, the Pods sat in ImagePullBackOff, and the script waited its
   full 15 minutes for vLLM. The script now stops early, and its waits end on
   an image-pull error.
2. The first timeit payload passed None as the timer, so it raised TypeError
   instead of printing.
3. The tampered-model Pod stayed Pending. Its vLLM container requested 2 of
   the 4 CPUs, on top of the serving Pod's 2. It now requests 100m.
4. model-signing 1.1.1 fails at import, because certifi and pyOpenSSL are not
   in its declared dependencies. The requirements file pins them.
5. nginxinc/nginx-unprivileged is marked no longer maintained on Docker Hub,
   so the lab uses `nginx/nginx-unprivileged`.
6. Several of the script's expected strings did not match what the tools
   print, and were rewritten. The signature check, for example, quotes file
   names with escaped quotes and calls the directory `model`.

### Part 1: one tools image from pinned, hash-checked packages

The sandbox tools (ModelScan, picklescan, model-signing and the rest) run from
one image. The base is pinned by digest, and every Python package in the image
comes from a hash-locked file. The tools read files that may be hostile, so
their own supply chain has to be as tight as the model's.

The base is `python:3.12-slim`, pinned to the index digest
`sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016`.
The digest was read with `docker buildx imagetools inspect`
([Python image on Docker Hub](https://hub.docker.com/_/python)). Keep the tag
in a comment beside the digest, so a reader can see which release it is.

The Python line is 3.12 because ModelScan 0.8.8 declares `requires_python` as
`<3.13,>=3.10` ([modelscan 0.8.8](https://pypi.org/project/modelscan/0.8.8/)).
The lock was resolved with uv for CPython 3.12 on x86_64 manylinux. It holds
64 packages, with 84 `--hash=sha256:` lines. The hashes are the PyPI SHA-256
values, so pip can check each downloaded file before it installs it. The lock
file is `12-09-requirements.txt`. An excerpt, with the hash lines left out,
looks like this:

```text
# requirements, excerpt. The --hash=sha256: lines are left out.
model-signing==1.1.1
modelscan==0.8.8
picklescan==1.0.5
safetensors==0.8.0
cyclonedx-python-lib==11.14.0
# ... the rest of the 64 pins, including certifi and pyOpenSSL
```

The image installs the file with `pip install --require-hashes --no-deps`.
Each flag closes one gap. `--require-hashes` makes pip refuse any file whose
hash is not in the lock. `--no-deps` installs only what the lock lists, so
nothing arrives by way of a dependency nobody reviewed. The lab's command does
not add `--only-binary :all:`. Add it in a build of your own: it refuses
source distributions, so no `setup.py` runs at build time. The lock was
checked for aarch64 with uv's platform option, and the lab only built the
image on x86_64.

The Dockerfile sets the base, installs the lock, and drops to a non-root user.
The script writes it, in full:

```dockerfile
FROM python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps -r /tmp/requirements.txt && rm /tmp/requirements.txt
ENV HOME=/tmp PYTHONDONTWRITEBYTECODE=1
USER 65532:65532
WORKDIR /tmp
```

`USER 65532:65532` makes the image non-root by default, and `HOME=/tmp` gives
the tools a writable home on a read-only root, because `/tmp` is the one path
the lab mounts writable.

Why pin undeclared dependencies too? model-signing 1.1.1 does not declare
certifi or pyOpenSSL, yet its command line needs both. Without them the CLI
fails at import, as it did when the image was first tried, before the first
recorded run. A lock built only from declared metadata would leave them out,
and the image would then depend on whatever happened to be installed. Pinning
them puts them under the same hash check as every other package. Nothing in
the image arrives unreviewed, including the packages the tool forgot to
declare.

Build the image and list what it holds. Step 2 of the committed run does
both, from the lab's working directory:

```bash
grep -c -- '--hash=sha256:' tools/requirements.txt; docker build -q -t p12-09-tools:lab tools >/dev/null && echo built p12-09-tools:lab
```

<!-- gate: output -->
```text
84
built p12-09-tools:lab
```

```bash
docker run --rm p12-09-tools:lab pip list --format=freeze | grep -iE '^(modelscan|picklescan|model-signing|safetensors|numpy|cyclonedx-python-lib)=='
```

<!-- gate: output -->
```text
cyclonedx-python-lib==11.14.0
model-signing==1.1.1
modelscan==0.8.8
numpy==2.5.5
picklescan==1.0.5
safetensors==0.8.0
```

The `pip list` output shows the five tools that the later steps call, at the
versions the lock names. numpy is on the list as well, because the lab's
sample checkpoints are numpy arrays.

The tools never run on the host. Every later step runs them with `--network
none`, `--read-only`, `--cap-drop ALL` and `--user 65532`, and mounts an input
directory read-only wherever the step only reads it. A hostile file reaches a
process that has no network, cannot write to its own image, and holds no
capabilities. The step that loads a deliberately hostile pickle uses the same
network, root-filesystem and capability limits, so that demonstration runs
under the same limits as the scan.

The image also shows why the scan is only one gate. ModelScan and picklescan
are separate tools with separate rule sets, and the lab runs both on each
file. They can disagree, as the timeit pickle shows in Part 2. The pinned
versions matter for the same reason. picklescan has had advisories for stdlib
modules missing from its blocklist. GHSA-g38g-8gr9-h9xp, for example, was
fixed in 1.0.4 ([advisory](https://github.com/advisories/GHSA-g38g-8gr9-h9xp)).
The lab pins 1.0.5, which is past that fix.

### Part 2: scan the file, then decide what to load

A scanner is a filter. It reads a file, compares what it finds with a list its
authors keep, and reports the matches. This part runs two such scanners on the
same small files and shows where they disagree. The pickle opcodes behind a
load, and the Pod-level load itself, are covered in [ch.06 section
1][ch06-pickle]. They are not repeated here.

Every command below runs in the lab's sandbox: no network (`--network none`),
a read-only root filesystem (`--read-only`), all capabilities dropped
(`--cap-drop ALL`) and uid 65532 (`--user 65532:65532`). The image is the
lab's tools image, `p12-09-tools:lab`. The lab builds it from a pinned
`python:3.12-slim` base and a hash-locked requirements file. `$work` is the
lab's working directory. The commands are copied as the lab ran them, without
the `$ ` prompt.

#### Three files: one clean, two hostile

The lab writes three pickle files into `art/`. The first holds NumPy arrays.
The second calls `exec`. The third calls `timeit.timeit`, which runs the
string it is given as a statement. The script that writes them is
`.make.py`, run with `python -I` inside the sandbox. It is short enough to
read in full:

```python
import pickle, timeit
import numpy as np

weights = {"embed": np.arange(12, dtype=np.float32).reshape(3, 4), "bias": np.zeros(4, dtype=np.float32)}
pickle.dump(weights, open("/art/clean.pkl", "wb"))

class Exec:
    def __reduce__(self):
        return (exec, ("print('payload ran')",))
pickle.dump(Exec(), open("/art/hostile-exec.pkl", "wb"))

class Timeit:
    def __reduce__(self):
        return (timeit.timeit, ("print('payload ran')", "pass", timeit.default_timer, 1))
pickle.dump(Timeit(), open("/art/hostile-timeit.pkl", "wb"))
```

`__reduce__` tells pickle which callable to call, and with which arguments,
when the file is loaded. The payload is a harmless `print`. The first version
of the `timeit` payload passed `None` as the timer, so it raised an error and
printed nothing. The default timer fixes that.

```bash
docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 -v "$work/art:/art" p12-09-tools:lab python -I /art/.make.py && wc -c art/*.pkl
```

<!-- gate: output -->
```text
263 art/clean.pkl
 59 art/hostile-exec.pkl
 86 art/hostile-timeit.pkl
408 total
```

Size does not tell the files apart. The clean file is the largest of the
three, at 263 bytes, and both hostile files are smaller. A file name does not
tell them apart either. The scanners below look at what each file imports,
not at its name or its size.

#### ModelScan and picklescan agree, then they do not

ModelScan 0.8.8 is the latest ModelScan release, dated 2026-02-18. Its CLI
takes `-p` for the path to scan. Its exit codes are what a CI job needs: 0 for
no issues, 1 for issues found, 2 for a scan error, 3 for no supported files
and 4 for a usage error. The source is the [ModelScan
repository](https://github.com/protectai/modelscan).

Scan the clean file first. The pipe through `tail` keeps only the summary.

```bash
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab modelscan -p /art/clean.pkl 2>&1 | tail -3; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
--- Summary ---

 No issues found! 🎉
exit=0
```

Now scan the file that calls `exec`. The `grep` keeps the count, the finding
and its description.

```bash
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab modelscan -p /art/hostile-exec.pkl 2>&1 | grep -E 'Total Issues:|CRITICAL: |Description'; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
Total Issues: 1
    - CRITICAL: 1
  - Description: Use of unsafe operator 'exec' from module 'builtins'
exit=1
```

ModelScan reports one CRITICAL finding and exits 1. The clean file passes
with exit 0, and the `exec` file fails with exit 1.

picklescan 1.0.5 was released on 2026-07-01. Its CLI takes `-p` for the path.
The loop below runs it on all three files and prints the infected-file count
and any finding for each one.

```bash
for f in clean hostile-exec hostile-timeit; do docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab picklescan -p /art/$f.pkl 2>&1 | grep -E 'FOUND|Infected files'; echo "$f exit=${PIPESTATUS[0]}"; done
```

<!-- gate: output -->
```text
Infected files: 0
clean exit=0
/art/hostile-exec.pkl: dangerous import 'builtins exec' FOUND
Infected files: 1
hostile-exec exit=1
/art/hostile-timeit.pkl: dangerous import 'timeit timeit' FOUND
Infected files: 1
hostile-timeit exit=1
```

picklescan flags both hostile files and exits 1 on each. It names the import
it matched: `builtins exec` for the first file and `timeit timeit` for the
second. The clean file has no infected files and exits 0. On the `exec` file
the two scanners agree. On the `timeit` file they do not, and the next
heading shows what that means.

#### A scan that passes is not a proof (deliberate)

This step is deliberate. It shows a scanner passing a file that does run
code. The lab runs ModelScan on the `timeit` file, the one picklescan flagged.

```bash
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab modelscan -p /art/hostile-timeit.pkl 2>&1 | tail -2; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text

 No issues found! 🎉
exit=0
```

ModelScan 0.8.8 prints "No issues found" and exits 0. The lab then loads the
same file in the sandbox, with no network and a read-only root:

```bash
docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab python -I -c "import pickle; pickle.load(open('/art/hostile-timeit.pkl', 'rb'))"
```

<!-- gate: output -->
```text
payload ran
```

The load printed `payload ran`. The sandbox limited what that code could
reach. It did not stop the code from running, and ModelScan had passed the
file.

The output supports a narrow conclusion. Two blocklist scanners disagree on
one file: picklescan flags it, and ModelScan does not. Each one checks a
file's imports against a list. A pass from either one means the file did not
match that list. It does not mean the file is safe to load.

The projects say the same thing. Hugging Face's own pickle page says that
"this is not 100% foolproof ... the safe/unsafe imports lists we have are
maintained in a best-effort manner" ([Hugging Face pickle
security][hf-pickle]).

The advisory record points the same way for picklescan. On 2026-12-11 the
GitHub advisory database listed 59 picklescan advisories that are not marked
as duplicates. One of them is critical:
[GHSA-g38g-8gr9-h9xp](https://github.com/advisories/GHSA-g38g-8gr9-h9xp),
"PickleScan has multiple stdlib modules with direct RCE not in blocklist",
fixed in 1.0.4. These advisories are cited from the database. The lab did not
rerun that query.

Pick a scanner for what it covers, and run both in CI. picklescan 1.0.5 is
the current release, dated 2026-07-01, and it flagged both hostile files in
this run. It can also scan a Hub model directly with `-hf`. ModelScan's last
release is 2026-02-18. The project says it supports H5, Pickle and SavedModel
formats and any pickle-derived format, and it has a JSON report format.

Both are CI filters, and neither is the gate. A pass from either one is one
input. The gate is the rule for what may be loaded at all: a pinned source and
revision, a digest, and a preference for safetensors wherever the model
offers it.

#### Convert to safetensors

Conversion loads the pickle, so it runs whatever code the pickle holds. Do it
only in the sandbox, and only for a file you have a reason to trust. A scan
that passed is not that reason, as the last step showed. The lab converts
`clean.pkl`, the file it wrote itself, and writes the result to `out/`. The
script that does it:

```python
import json, pickle, struct
from safetensors.numpy import load_file, save_file

weights = pickle.load(open("/art/clean.pkl", "rb"))
save_file(weights, "/out/clean.safetensors")
raw = open("/out/clean.safetensors", "rb").read()
n = struct.unpack("<Q", raw[:8])[0]
print("header bytes:", n)
print("header:", json.dumps(json.loads(raw[8:8 + n]), sort_keys=True))
print("tensors:", {k: (v.dtype.name, list(v.shape)) for k, v in sorted(load_file("/out/clean.safetensors").items())})
```

Run it:

```bash
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" -v "$work/out:/out" p12-09-tools:lab python -I /art/.convert.py
```

<!-- gate: output -->
```text
header bytes: 120
header: {"bias": {"data_offsets": [0, 16], "dtype": "F32", "shape": [4]}, "embed": {"data_offsets": [16, 64], "dtype": "F32", "shape": [3, 4]}}
tensors: {'bias': ('float32', [4]), 'embed': ('float32', [3, 4])}
```

The header is a JSON object of 120 bytes. Each key is a tensor name, and each
value gives three things. `dtype` is the element type: `F32` is 32-bit float.
`shape` is the tensor's dimensions. `data_offsets` is the byte range of that
tensor in the data that follows the header. `bias` has shape `[4]`, so 4
floats of 4 bytes each take the 16 bytes from offset 0 to 16. `embed` has
shape `[3, 4]`, 12 floats or 48 bytes, from offset 16 to 64. The last line
of the output confirms the same two tensors when they are read back.

The safetensors README calls the format "a new simple format for storing
tensors safely (as opposed to pickle)". Its list of main oppositions gives
pickle "Unsafe, runs arbitrary code". It also sets "a limit on the size of the
header of 100MB to prevent parsing extremely large JSON"
([safetensors](https://github.com/huggingface/safetensors)).

The lab then scans the converted file with ModelScan:

```bash
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/out:/out:ro" p12-09-tools:lab modelscan -p /out/clean.safetensors --show-skipped 2>&1 | grep -E 'No issues|skipped|did not scan'
```

<!-- gate: output -->
```text
 No issues found! 🎉
Total skipped: 1 - run with --show-skipped to see the full list.
The following file /out/clean.safetensors was skipped during a ModelScan scan: 
Model Scan did not scan file
```

ModelScan did not scan the safetensors file. It skipped it. The "No issues
found" line in that output covers no file, so this run is not a clean result.
ModelScan's README does not mention safetensors. A skip is what ModelScan
reports for a format it does not read, so the scanner's pass cannot be used as
evidence for this file.

Conversion changes the container. It does not make the weights trustworthy. A
safetensors file holds tensors and no code, so a load cannot run a payload
hidden in it. Nothing in the conversion checks that the tensors came from the
model you meant to use, that they were not altered before conversion, or that
their training data was clean. Those questions are about provenance: the
source, the pinned revision, a digest and a signature. Provenance and digests
are in [ch.07](07-ml-pipelines-and-workflows.md). Image signing and the supply
chain are in [Part 05 ch.03](../05-security/03-supply-chain.md).

Code can also reach a model by another route, which is the `trust_remote_code`
flag. In the transformers library it defaults to `False`. When it is `True`,
the library runs Python code from the Hub repository on your machine. The
transformers docs say it "should only be set to True for repositories you
trust and in which you have read the code, as it will execute code present on
the Hub on your local machine" ([transformers Auto classes][hf-auto]). The
pinned repository has no `auto_map` entry in its `config.json`, so the flag
has no custom code to load from it. Part 3 shows that check.

[ch06-pickle]: 06-model-serving-and-inference.md#1-read-the-model-file-before-you-load-it-pickle
[hf-pickle]: https://huggingface.co/docs/hub/security-pickle
[hf-auto]: https://huggingface.co/docs/transformers/en/model_doc/auto

### Part 3: a real model, pinned, listed and signed

This part uses a real model. The model is
[HuggingFaceTB/SmolLM2-135M-Instruct][model], licensed Apache-2.0 and not
gated, small enough to run on the CPU image in this lab. You will fetch it at
one commit, check every file, describe it in an ML-BOM, sign the directory and
then watch verification fail on purpose.

The model is the easy part. The supply chain around it is where it goes wrong:
a name that moves, a file you did not expect, a description nobody can
validate, and a signature that covers only some of the bytes. Each step below
closes one of those gaps.

#### Fetch at a commit and check every file

Hub names are moving targets. The `revision` argument can be a branch, a tag
or a commit, and it defaults to `main` ([transformers
docs](https://huggingface.co/docs/transformers/en/model_doc/auto)). A fetch by
name therefore gets whatever `main` points to on the day you run it. Pin the
commit instead. This lab pins `12fd25f77366fa6b3b4b768ec3050bf629380bac`, the
head commit of the model repository as of 2026-12-11.

The same page says `trust_remote_code` defaults to `False` and should be set
to `True` only for repositories you trust and whose code you have read. This
repository gives you no reason to set it. Its `config.json` has no `auto_map`
entry, so loading it runs no code from the repository. The weights are in
`model.safetensors`. The lab does not take the whole repository. It fetches an
allow-list of eight files and refuses anything named `.bin`, `.pt`, `.pth`,
`.pkl` or `.ckpt`. The repository at this commit also holds
`training_args.bin`, which is a torch pickle, and ONNX files, and the lab
fetches none of them. The hub's tree API for the commit lists them, and I
inspected `training_args.bin` with `pickletools` only, without loading it. Its
opcodes name `alignment.configs DPOConfig`, so it is a real pickle. Fetching by
an explicit allow-list and refusing pickle extensions is itself a control: a
file you did not list never reaches the disk. The safetensors README calls the format "a new
simple format for storing tensors safely (as opposed to pickle)", and its
list of main oppositions gives pickle as "Unsafe, runs arbitrary code"
([huggingface/safetensors](https://github.com/huggingface/safetensors)).

Step 8 downloads eight files from `resolve/<commit>/<file>`. Each one is
checked with `sha256sum -c` against values pinned in the script. The hub
publishes a hash only for files stored with Git LFS, which here is
`model.safetensors`. The other seven hashes were computed from a download at
this commit on 2026-12-11, so they are only as trustworthy as that download.
The check on `model.safetensors` is stronger. The hub's LFS pointer at
`raw/<commit>/model.safetensors` carries its own `oid`, and the script compares
the local file against it.

The pins are in a file, `model.sha256`, which the script writes. The first
column is the SHA-256 and the second is the file name:

```text
8eb740e8bbe4cff95ea7b4588d17a2432deb16e8075bc5828ff7ba9be94d982a  config.json
87b916edaaab66b3899b9d0dd0752727dff6666686da0504d89ae0a6e055a013  generation_config.json
0b54e8aa4e53d5383e2e4bc635a56b43f9647f7b13832d5d9ecd8f82dac4f510  merges.txt
5af571cbf074e6d21a03528d2330792e532ca608f24ac70a143f6b369968ab8c  model.safetensors
2b7379f3ae813529281a5c602bc5a11c1d4e0a99107aaa597fe936c1e813ca52  special_tokens_map.json
9ca9acddb6525a194ec8ac7a87f24fbba7232a9a15ffa1af0c1224fcd888e47c  tokenizer.json
4ec77d44f62efeb38d7e044a1db318f6a939438425312dfa333b8382dbad98df  tokenizer_config.json
82b84012e3add4d01d12ba14442026e49b8cbbaead1f79ecf3d919784f82dc79  vocab.json
```

The commands below use `REPO` set to the repository and `REV` set to the
commit.

```bash
for f in $(awk '{print $2}' model.sha256); do curl -fsSL --retry 3 -o model/$f "https://huggingface.co/$REPO/resolve/$REV/$f" || echo "download failed: $f"; done; (cd model && sha256sum -c ../model.sha256)
```

<!-- gate: output -->
```text
config.json: OK
generation_config.json: OK
merges.txt: OK
model.safetensors: OK
special_tokens_map.json: OK
tokenizer.json: OK
tokenizer_config.json: OK
vocab.json: OK
```

Next, compare the weights with the hub's own hash, then check for files that
could run code when loaded.

```bash
curl -fsSL "https://huggingface.co/$REPO/raw/$REV/model.safetensors" | grep -E '^(oid|size)'; echo "local: sha256:$(sha256sum model/model.safetensors | cut -d' ' -f1)"
```

<!-- gate: output -->
```text
oid sha256:5af571cbf074e6d21a03528d2330792e532ca608f24ac70a143f6b369968ab8c
size 269060552
local: sha256:5af571cbf074e6d21a03528d2330792e532ca608f24ac70a143f6b369968ab8c
```

```bash
echo "pickle-format files: $(ls model | grep -cE '\.(bin|pt|pth|pkl|ckpt)$')"; echo "auto_map entries (custom code) in config.json: $(grep -c '"auto_map"' model/config.json)"
```

<!-- gate: output -->
```text
pickle-format files: 0
auto_map entries (custom code) in config.json: 0
```

Both counts are zero, and both count the eight fetched files, not the
repository. The signature and the ML-BOM in the steps below cover the same
eight files and nothing else in the repository. The pinned hash of `model.safetensors` matches the
hub's LFS `oid`, and all eight files match the pinned values. The first
download of each file is only as good as the pins it is checked against.

#### An ML-BOM that validates

A software bill of materials lists the components a service is built from. An
ML-BOM does the same for a model: its files, its source and its image. The
CycloneDX 1.6 JSON schema has a `machine-learning-model` value in the
component `type` enum, and a `modelCard` object for model metadata ([CycloneDX
1.6 JSON reference](https://cyclonedx.org/docs/1.6/json/)). The OWASP LLM03
page on supply chain says "AI BOMs and ML SBOMs are an emerging area" and
points to CycloneDX ([OWASP
LLM03:2025](https://genai.owasp.org/llmrisk/llm032025-supply-chain/)). Treat
the format as young, and check the spec release before you rely on it.

The latest CycloneDX specification release is 1.7.2, published 2026-09-17
([CycloneDX releases](https://github.com/CycloneDX/specification/releases)).
This lab validates against 1.6. The Python library it uses,
cyclonedx-python-lib 11.14.0, supports schema versions 1.0 to 1.7, so a later
run can validate 1.7 without a new library.

The generator runs in the lab's tools image with no network, a read-only root
and all capabilities dropped. It takes the commit, the repository, and the
digests of the vLLM and gateway images as arguments. The script:

```python
import hashlib, json, sys
from cyclonedx.schema import SchemaVersion
from cyclonedx.validation.json import JsonStrictValidator

rev, repo, vllm_digest, nginx_digest = sys.argv[1:5]
weights = open("/model/model.safetensors", "rb").read()
cfg = json.load(open("/model/config.json"))
bom = {
    "bomFormat": "CycloneDX", "specVersion": "1.6", "version": 1,
    "metadata": {"component": {"type": "application", "bom-ref": "llm-serving", "name": "llm-serving"}},
    "components": [
        {"type": "machine-learning-model", "bom-ref": "model", "name": repo, "version": rev,
         "licenses": [{"license": {"id": "Apache-2.0"}}],
         "hashes": [{"alg": "SHA-256", "content": hashlib.sha256(weights).hexdigest()}],
         "externalReferences": [{"type": "distribution", "url": f"https://huggingface.co/{repo}/tree/{rev}"}],
         "modelCard": {"modelParameters": {"task": "text-generation",
                                           "architectureFamily": "llama",
                                           "modelArchitecture": cfg["architectures"][0]}}},
        {"type": "container", "bom-ref": "runtime", "name": "vllm/vllm-openai-cpu", "version": "v0.35.0-x86_64",
         "hashes": [{"alg": "SHA-256", "content": vllm_digest}]},
        {"type": "container", "bom-ref": "gateway", "name": "nginx/nginx-unprivileged", "version": "1.31.11-alpine",
         "hashes": [{"alg": "SHA-256", "content": nginx_digest}]},
    ],
    "dependencies": [{"ref": "llm-serving", "dependsOn": ["model", "runtime", "gateway"]}],
}
text = json.dumps(bom, indent=2)
err = JsonStrictValidator(SchemaVersion.V1_6).validate_str(text)
print("schema 1.6:", "valid" if err is None else err)
open("/out/ai-bom.cdx.json", "w").write(text)
bom["components"][0]["type"] = "machine-learning-modell"
err = JsonStrictValidator(SchemaVersion.V1_6).validate_str(json.dumps(bom))
print("with a misspelt component type:", "valid" if err is None else str(err)[:70])
```

The command that runs it is:

```bash
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" -v "$work/model:/model:ro" -v "$work/out:/out" p12-09-tools:lab python -I /art/.bom.py "$REV" "$REPO" "${VLLM#*@sha256:}" "${NGINX#*@sha256:}"
```

The generator checks its own output against the 1.6 schema. It then checks a
copy with a misspelt component type, to show that the validator refuses it.

<!-- gate: output -->
```text
schema 1.6: valid
with a misspelt component type: 'machine-learning-modell' is not one of ['application', 'framework', '
```

The second line is the validator's refusal. It is cut off in the transcript
after the first few allowed values. The point of the check is that the
misspelt type fails, not that the message is complete. A BOM with a
bad `type` does not validate, so a tool that reads the BOM can reject it.

Now list the components and the model card from the BOM file.

```bash
jq -c '.components[] | {type, name, version: (.version | .[0:12]), sha256: (.hashes[0].content | .[0:12])}' out/ai-bom.cdx.json; jq -c '.components[0].modelCard' out/ai-bom.cdx.json
```

<!-- gate: output -->
```text
{"type":"machine-learning-model","name":"HuggingFaceTB/SmolLM2-135M-Instruct","version":"12fd25f77366","sha256":"5af571cbf074"}
{"type":"container","name":"vllm/vllm-openai-cpu","version":"v0.35.0-x86_","sha256":"5af55dea0e78"}
{"type":"container","name":"nginx/nginx-unprivileged","version":"1.31.11-alpi","sha256":"0f745d7ec5cb"}
{"modelParameters":{"task":"text-generation","architectureFamily":"llama","modelArchitecture":"LlamaForCausalLM"}}
```

The `jq` filter shortens the `version` and the hash to 12 characters, so the
output shows prefixes. The three components are:

- the model, with the commit as its `version` and the SHA-256 of
  `model.safetensors` as its hash;
- the vLLM image, `vllm/vllm-openai-cpu`, by the digest the lab pins;
- the gateway image, `nginx/nginx-unprivileged`, by its pinned digest.

The model card holds three parameters: the task, the architecture family and
the architecture class. Those are what the config file says about the model.
They are not a description of how it was trained.

The BOM does not hold the model's training data or its lineage. This lab has
no dataset component and no training record. A reviewer who needs to know
where the weights came from has to go to the model card on the Hub and to the
upstream project. The model's SHA-256 here plays the part of the digest that
chapter [12.07](07-ml-pipelines-and-workflows.md) records for its own model,
so the two kinds of record can be compared.

A BOM lists hashes. It does not prove who produced them. That is the job of
the signature in the next part.

#### Sign the directory, verify it, change one byte (deliberate)

The OpenSSF Model Signing specification
([model-signing-spec](https://github.com/ossf/model-signing-spec)) defines a
detached signature file in the Sigstore Bundle format. Inside is a DSSE
envelope holding an in-toto statement, and the statement carries a manifest of
file hashes, SHA-256 by default. The spec allows four signing methods: bare
keys, self-signed certificates, PKI and Sigstore. The reference implementation
is
[sigstore/model-transparency](https://github.com/sigstore/model-transparency),
which ships the `model_signing` Python package and CLI. This lab uses v1.1.1,
released 2025-10-10.

This lab signs with a key, not with Sigstore. Keyless signing is the default
in the reference CLI, and it needs an OIDC identity to bind the certificate
to. The lab runner has none, so keyless signing is not run here. It is cited
here for the case where a CI job can prove who it is.

The key is a P-256 key pair made with `openssl ecparam -name prime256v1` in
the work directory. The private key is never printed. The lab makes both key
files readable by the sandbox user, because the container runs as uid 65532.
That is acceptable for a throwaway key in a temporary directory and not for a
real one. The signing step mounts the key directory read-only. The two
`docker` verify steps mount the same directory read-only, so `key.priv` is
visible to them too in this throwaway lab. Real use keeps the private key
elsewhere and mounts only `pub.pem`, which is all the in-cluster Pods get,
through a ConfigMap. The model directory is mounted read-only too, so
the signing step cannot change the bytes it signs.

Step 10 signs the directory, prints the statement that the signature holds,
and verifies the result.

```bash
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/keys:/keys:ro" -v "$work/model:/model:ro" -v "$work/out:/out" p12-09-tools:lab model_signing sign key /model --private_key /keys/key.priv --signature /out/model.sig; echo "exit=$?"
```

<!-- gate: output -->
```text
Signing succeeded
exit=0
```

The signature file is a Sigstore bundle. Its DSSE payload is base64 encoded,
so decode it before you read it. The `jq` filter prints the predicate type and
the name of each file the signature covers.

```bash
jq -r .dsseEnvelope.payload out/model.sig | base64 -d | jq -c '{predicateType, files: [.predicate.resources[].name]}'
```

<!-- gate: output -->
```text
{"predicateType":"https://model_signing/signature/v1.0","files":["config.json","generation_config.json","merges.txt","model.safetensors","special_tokens_map.json","tokenizer.json","tokenizer_config.json","vocab.json"]}
```

All eight files are listed, and that includes the tokenizer files. That is the
difference from image signing in [05.03](../05-security/03-supply-chain.md).
An image signature covers the image's digest. A model signature covers every
file in the model directory, so a changed tokenizer is caught as well as a
changed weight file. The same idea holds in both: a signature over the bytes,
checked before the bytes are used.

Now verify the signed directory, unchanged.

```bash
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/keys:/keys:ro" -v "$work/model:/model:ro" -v "$work/out:/out:ro" p12-09-tools:lab model_signing verify key /model --signature /out/model.sig --public_key /keys/pub.pem; echo "exit=$?"
```

<!-- gate: output -->
```text
Verification succeeded
exit=0
```

Next, the deliberate failures. Two copies of the signed directory are made
with a change. In `model-changed`, one byte of `config.json` differs. In
`model-extra`, there is an unsigned file, `extra.bin`. The lab script builds
both copies. Each verification must exit 1, and each message says what failed.

```bash
for d in model-changed model-extra; do docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/keys:/keys:ro" -v "$work/$d:/model:ro" -v "$work/out:/out:ro" p12-09-tools:lab model_signing verify key /model --signature /out/model.sig --public_key /keys/pub.pem 2>&1 | cut -c1-110; echo "$d exit=${PIPESTATUS[0]}"; done
```

<!-- gate: output -->
```text
Verification failed with error: Signature mismatch: ['Hash mismatch for \'config.json\': Expected \'Digest(alg
model-changed exit=1
Verification failed with error: Signature mismatch: ["Extra files found in model 'model': extra.bin"]
model-extra exit=1
```

The first failure is a hash mismatch on `config.json`. The second is a file
that the signature does not list. The `cut` in the loop keeps each message to
110 columns, so the first message stops partway through the expected digest.
The exit code comes from `PIPESTATUS[0]`, which is the `docker run` exit
status, not the exit status of `cut`.

Both failures matter for the same reason. A signature that only covers the
files it was made over is not enough. A verifier must also refuse a directory
that has gained a file, or the attacker can add a loader or a payload next to
a model that still verifies. The check fails closed: a changed file or an
extra file stops the verification, so nothing downstream should load the
directory.

What the signature proves is narrow. It shows that the directory matched the
key holder's signature when it was signed. It does not show the model is safe
to run, and it does not show the training was sound. It is one control. The
hash pins in the fetch step, the BOM and the admission rules in later steps
are the other controls, and each one answers a different question.

[model]: https://huggingface.co/HuggingFaceTB/SmolLM2-135M-Instruct

### Part 4: serve it under restricted

Steps 1 to 10 gave the model a checked, signed copy on disk. This part serves
that copy. The server runs in a namespace that `restricted` admits. An
admission policy refuses a Pod that is not pinned, that allows remote code, or
that names an unapproved model source. The server starts only after an init
container has checked the signature.

The tools image exists only in the host's Docker, so the script loads it into
the cluster with `kind load docker-image p12-09-tools:lab`. The init
container, the loader and the two client Pods use it. The commands and output
are steps 11 to 22 of the lab transcript,
[evidence/12-09.txt](../examples/security-lab/evidence/12-09.txt). Each output
block is copied from it without edits. The commands use the shell variables
`$LLM`, `$CLI` and `$EGR`. Set them to `p12-09-llm`, `p12-09-client` and
`p12-09-egress`.

#### Namespaces, ServiceAccounts and default-deny

Step 11 creates three namespaces. `p12-09-llm` holds the model server, its
loader and the gateway in front of it. `p12-09-client` holds the client.
`p12-09-egress` holds the agent, the egress gateway and a stub upstream.

Each namespace has three Pod Security labels set to `restricted`: enforce,
audit and warn, pinned to Kubernetes v1.37. The [Pod Security
Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/)
define what `restricted` admits. Each namespace also gets a default-deny
[NetworkPolicy](https://kubernetes.io/docs/concepts/services-networking/network-policies/),
so no traffic flows until a later step adds an explicit allow. Each workload
has its own ServiceAccount, and none of the Pods mounts an API token.

The first command applies `namespaces.yaml`: the three Namespaces, each with
its default-deny policy. The file in full:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p12-09-llm
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p12-09-llm
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: v1
kind: Namespace
metadata:
  name: p12-09-client
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p12-09-client
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: v1
kind: Namespace
metadata:
  name: p12-09-egress
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p12-09-egress
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
```

The three `-version` labels pin the `restricted` definition to Kubernetes
v1.37, so a later upgrade does not change what the label means. The policy's
empty `podSelector` selects every Pod in its namespace, and it lists both
policy types with no rules, so nothing enters or leaves until a later step
allows it. [02.06](../02-networking/06-network-policies.md) explains why DNS
needs its own allow, and every egress policy below carries one.

```bash
kubectl apply -f namespaces.yaml 2>&1 | grep -E 'namespace/|networkpolicy'
```

<!-- gate: output -->
```text
namespace/p12-09-llm created
networkpolicy.networking.k8s.io/default-deny created
namespace/p12-09-client created
networkpolicy.networking.k8s.io/default-deny created
namespace/p12-09-egress created
networkpolicy.networking.k8s.io/default-deny created
```

The script then creates one ServiceAccount for each workload. None of them is
bound to a Role, because no workload here calls the API.

```bash
for sa in llm gateway loader; do kubectl create sa $sa -n $LLM; done
kubectl create sa client -n $CLI
for sa in agent egress-gw stub; do kubectl create sa $sa -n $EGR; done
```

```bash
kubectl get sa -A --no-headers | grep p12-09 | awk '{print $1, $2}'; kubectl get ns $LLM $CLI $EGR -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```text
p12-09-client client
p12-09-client default
p12-09-egress agent
p12-09-egress default
p12-09-egress egress-gw
p12-09-egress stub
p12-09-llm default
p12-09-llm gateway
p12-09-llm llm
p12-09-llm loader
NAME            STATUS   AGE   ENFORCE
p12-09-llm      Active   0s    restricted
p12-09-client   Active   0s    restricted
p12-09-egress   Active   0s    restricted
```

Kubernetes creates a `default` ServiceAccount in each namespace, and the
listing shows them. The workloads each have their own, and none of them is
`default`.

Step 11 also makes three random API keys, one for each of two tenants and
one for vLLM itself, and stores two things the serving Pod reads: vLLM's key
in a Secret, and the model's public key in a ConfigMap. The transcript does
not print any key. The commands:

```bash
KEY_A="sk-lab-$(openssl rand -hex 12)"
KEY_B="sk-lab-$(openssl rand -hex 12)"
KEY_UP="sk-lab-$(openssl rand -hex 12)"
kubectl create secret generic vllm-key -n $LLM --from-literal=VLLM_API_KEY="$KEY_UP"
kubectl create configmap model-pubkey -n $LLM --from-file=pub.pem=keys/pub.pem
```

The keys live in shell variables and on a command line, which is acceptable in
a throwaway lab and not in a real cluster. Production keeps them in a secrets
manager (see
[11.05](../11-advanced-production-patterns/05-secrets-at-scale.md)).

#### An admission rule on model sources

The Pod Security labels check the baseline. They do not check where a model
comes from. Step 12 adds a ValidatingAdmissionPolicy, `p12-09-model-serving`,
and a binding. They apply to Pods in namespaces whose names start with
`p12-09-`. The policy runs four validations:

1. Images by digest. Every image is pinned with `@sha256:`. The one exception
   is the locally built `p12-09-tools` image.
2. No `--trust-remote-code`. The flag makes vLLM run code from the model
   repository. The [vLLM serve
   reference](https://docs.vllm.ai/en/latest/cli/serve/) sets it to False by
   default.
3. A vLLM container's first argument starts with `/models/`. The server reads
   a local directory that the init container verifies. It does not fetch a
   name from the Hub at start.
4. A vLLM Pod carries the annotation `models.example/source`, with a value of
   the form `hf://HuggingFaceTB/<name>@<40 hex>`. The revision must be a
   40-character commit. Transformers accepts a branch, a tag or a commit as
   `revision`, and it defaults to `main`
   ([docs](https://huggingface.co/docs/transformers/en/model_doc/auto)). A
   branch or tag can move, so the policy asks for the commit.

The policy and binding, shown in full:

```yaml
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: p12-09-model-serving
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
  matchConditions:
    - name: lab-namespaces-only
      expression: "request.namespace.startsWith('p12-09-')"
  validations:
    - expression: >-
        object.spec.containers.all(c, c.image.contains('@sha256:') || c.image.startsWith('p12-09-tools:')) &&
        (!has(object.spec.initContainers) || object.spec.initContainers.all(c, c.image.contains('@sha256:') || c.image.startsWith('p12-09-tools:')))
      message: "every image must be pinned by digest (the locally built p12-09-tools image is the one exception)"
      reason: Invalid
    - expression: >-
        object.spec.containers.all(c, !(has(c.args) && c.args.exists(a, a == '--trust-remote-code'))) &&
        (!has(object.spec.initContainers) || object.spec.initContainers.all(c, !(has(c.args) && c.args.exists(a, a == '--trust-remote-code'))))
      message: "--trust-remote-code runs code from the model repository and is not allowed"
      reason: Invalid
    - expression: >-
        object.spec.containers.all(c, !c.image.startsWith('vllm/') || (has(c.args) && size(c.args) > 0 && c.args[0].startsWith('/models/')))
      message: "vLLM must serve a verified local path under /models/, not a hub name"
      reason: Invalid
    - expression: >-
        !object.spec.containers.exists(c, c.image.startsWith('vllm/')) ||
        (has(object.metadata.annotations) && 'models.example/source' in object.metadata.annotations &&
         object.metadata.annotations['models.example/source'].matches('^hf://HuggingFaceTB/[A-Za-z0-9._-]+@[0-9a-f]{40}$'))
      message: "a vLLM Pod must declare models.example/source as hf://HuggingFaceTB/<name>@<40-hex commit>"
      reason: Invalid
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: p12-09-model-serving
spec:
  policyName: p12-09-model-serving
  validationActions: ["Deny"]
```

`failurePolicy: Fail` makes the API server refuse a Pod when the policy cannot
be evaluated, so a broken policy does not become an open door. The binding's
`validationActions: ["Deny"]` is what turns the policy from a declaration
into a refusal. The `matchConditions` entry limits the policy to the lab's
namespaces.

```bash
kubectl apply -f policy.yaml; kubectl get validatingadmissionpolicy p12-09-model-serving -o jsonpath='{.status.typeChecking}'; echo
```

<!-- gate: output -->
```text
validatingadmissionpolicy.admissionregistration.k8s.io/p12-09-model-serving created
validatingadmissionpolicybinding.admissionregistration.k8s.io/p12-09-model-serving created
{}
```

The transcript notes the binding was enforced about two seconds after apply.
An empty `{}` means the type checker reported nothing.

The next five commands are deliberate. Each changes one part of the vLLM Pod
in `llm.yaml` and sends it to the API server as a server-side dry run, so
nothing is created. The `sed` at the end strips the `denied request:` prefix.

A tag alone is refused, because a tag can be moved to another image:

```bash
sed 's|image: vllm/vllm-openai-cpu@sha256:[0-9a-f]*.*|image: vllm/vllm-openai-cpu:v0.35.0-x86_64|' llm.yaml | kubectl apply --dry-run=server -f - 2>&1 | sed 's/.*denied request: //'
```

<!-- gate: output -->
```text
every image must be pinned by digest (the locally built p12-09-tools image is the one exception)
```

```bash
sed 's|"--max-num-seqs"|"--trust-remote-code", "--max-num-seqs"|' llm.yaml | kubectl apply --dry-run=server -f - 2>&1 | sed 's/.*denied request: //'
```

<!-- gate: output -->
```text
--trust-remote-code runs code from the model repository and is not allowed
```

```bash
sed 's|args: \["/models/smollm2"|args: ["HuggingFaceTB/SmolLM2-135M-Instruct"|' llm.yaml | kubectl apply --dry-run=server -f - 2>&1 | sed 's/.*denied request: //'
```

<!-- gate: output -->
```text
vLLM must serve a verified local path under /models/, not a hub name
```

```bash
sed -E 's|(models.example/source: .*)@[0-9a-f]{40}|\1@main|' llm.yaml | kubectl apply --dry-run=server -f - 2>&1 | sed 's/.*denied request: //'
```

<!-- gate: output -->
```text
a vLLM Pod must declare models.example/source as hf://HuggingFaceTB/<name>@<40-hex commit>
```

```bash
sed 's|hf://HuggingFaceTB/|hf://attacker/|' llm.yaml | kubectl apply --dry-run=server -f - 2>&1 | sed 's/.*denied request: //'
```

<!-- gate: output -->
```text
a vLLM Pod must declare models.example/source as hf://HuggingFaceTB/<name>@<40-hex commit>
```

The `@main` refusal and the outside-the-allow-list refusal print the same
sentence. The policy gives the whole source requirement one message, so you
compare the value with the requirement yourself.

The unchanged Pod is admitted:

```bash
kubectl apply --dry-run=server -f llm.yaml
```

<!-- gate: output -->
```text
pod/llm created (server dry run)
```

This rule checks a declaration. It reads the image string, the arguments and
the annotation. It does not read the model's bytes. A Pod that declares the
right commit can still mount files that differ from it, and the signature
check in step 14 is what catches that.

The rule is also a name-keyed guardrail, and it is easy to dodge. Rules 3 and
4 key on `c.image.startsWith('vllm/')`, so the same pinned image spelled
`docker.io/vllm/vllm-openai-cpu@sha256:...` skips both the `/models/` path rule
and the annotation rule. Rule 2 inspects `c.args` for an exact
`--trust-remote-code`, so a Pod that sets `command: ["vllm", "serve", ...,
"--trust-remote-code"]` passes it. The lab did not run either bypass. To
harden the CEL, match the image with `c.image.matches('(^|/)vllm/')`, and scan
both `c.command` and `c.args` for the flag, guarding the optional `c.command`
with `has()`. Even then it is a check on what the Pod declares. Pair it with
the signature check, which does not depend on names.

The rule also covers Pods only. A KServe InferenceService names its model in a
`storageUri` field, and this policy does not read that field. KServe's
[Hugging Face storage
provider](https://kserve.github.io/website/docs/model-serving/storage/providers/hf)
accepts `hf://` URIs with an optional revision. The lab did not run a KServe
path, so that behaviour is cited here, not tested.

How admission policies are written and tested is covered in
[05.07](../05-security/07-admission-control-and-policy-as-code.md).

#### Put the signed model on a volume

A loader Pod copies the model and its signature onto a PersistentVolumeClaim
mounted at `/models`. Its manifest and the claim, shown in full:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: models
  namespace: p12-09-llm
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 2Gi
```

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: loader
  namespace: p12-09-llm
  labels:
    app: loader
spec:
  serviceAccountName: loader
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: loader
      image: p12-09-tools:lab
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 100m, memory: 128Mi}
        limits: {memory: 512Mi}
      volumeMounts:
        - {name: models, mountPath: /models}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: models
      persistentVolumeClaim: {claimName: models}
    - {name: tmp, emptyDir: {}}
```

The claim is applied in step 11 and the loader in step 13. The loader sleeps
so that the next commands can copy into it.

```bash
kubectl apply -f pvc.yaml
kubectl apply -f loader.yaml
```

```bash
kubectl wait --for=condition=Ready pod/loader -n p12-09-llm --timeout=300s
```

<!-- gate: output -->
```text
pod/loader condition met
```

The lab uses `tar` over `kubectl exec` rather than `kubectl cp`. One stream
carries the whole tree, and `--no-same-owner` stops `tar` from restoring the
source owners on the volume. The copy prints nothing.

```bash
kubectl exec -n p12-09-llm loader -- mkdir -p /models/smollm2 && tar -C model -cf - . | kubectl exec -i -n p12-09-llm loader -- tar -xf - -C /models/smollm2 --no-same-owner && tar -C out -cf - model.sig | kubectl exec -i -n p12-09-llm loader -- tar -xf - -C /models --no-same-owner
```

Now a deliberate second copy, so that a check has something to refuse. The
command appends one space to `config.json` in the copy. The appended byte
changes the file's length and hash.

```bash
kubectl exec -n p12-09-llm loader -- sh -c 'cp -r /models/smollm2 /models/tampered && printf " " >> /models/tampered/config.json && ls /models && du -sh /models/smollm2 | cut -f1'
```

<!-- gate: output -->
```text
model.sig
smollm2
tampered
260M
```

Delete the loader. The volume stays:

```bash
kubectl delete pod loader -n p12-09-llm --wait=true >/dev/null && echo "loader removed; the volume stays"
```

<!-- gate: output -->
```text
loader removed; the volume stays
```

Serving Pods read the volume, not the loader, so the signature check belongs
in the serving Pod, where it runs every time the server starts.

#### Start vLLM behind a signature check

The serving Pod is `llm` in `p12-09-llm`. Its init container `verify` runs
`model_signing verify key` before the `vllm` container starts. The vLLM CPU
image is pinned by digest and runs as uid 65532. The rest of the hardening is
the baseline in [01.01](../01-core-workloads/01-pods.md#baseline): no
capabilities, a read-only root, `RuntimeDefault` seccomp and no mounted token.
The manifest, shown in full:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: llm
  namespace: p12-09-llm
  labels:
    app: llm
  annotations:
    models.example/source: "hf://HuggingFaceTB/SmolLM2-135M-Instruct@12fd25f77366fa6b3b4b768ec3050bf629380bac"
spec:
  serviceAccountName: llm
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  initContainers:
    - name: verify
      image: p12-09-tools:lab
      command: ["model_signing", "verify", "key", "/models/smollm2", "--signature", "/models/model.sig", "--public_key", "/keys/pub.pem"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 100m, memory: 256Mi}
        limits: {memory: 1Gi}
      volumeMounts:
        - {name: models, mountPath: /models, readOnly: true}
        - {name: keys, mountPath: /keys, readOnly: true}
        - {name: tmp, mountPath: /tmp}
  containers:
    - name: vllm
      image: vllm/vllm-openai-cpu@sha256:5af55dea0e78377c16e1c54d328e6a39134d62ea6c88374fd6bebe2918977a35 # v0.35.0-x86_64
      args: ["/models/smollm2", "--served-model-name", "smollm2", "--host", "0.0.0.0", "--port", "8000", "--dtype", "float32", "--max-model-len", "512", "--max-num-seqs", "4"]
      env:
        - {name: HF_HUB_OFFLINE, value: "1"}
        - {name: VLLM_NO_USAGE_STATS, value: "1"}
        - {name: DO_NOT_TRACK, value: "1"}
        - {name: HOME, value: /tmp}
        - {name: XDG_CACHE_HOME, value: /tmp/.cache}
        - {name: XDG_CONFIG_HOME, value: /tmp/.config}
        - {name: VLLM_CPU_KVCACHE_SPACE, value: "1"}
        - name: VLLM_API_KEY
          valueFrom:
            secretKeyRef: {name: vllm-key, key: VLLM_API_KEY}
      ports:
        - {containerPort: 8000}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: "2", memory: 3Gi}
        limits: {memory: 6Gi}
      startupProbe:
        httpGet: {path: /health, port: 8000}
        periodSeconds: 10
        failureThreshold: 90
      readinessProbe:
        httpGet: {path: /health, port: 8000}
        periodSeconds: 10
      volumeMounts:
        - {name: models, mountPath: /models, readOnly: true}
        - {name: tmp, mountPath: /tmp}
        - {name: shm, mountPath: /dev/shm}
  volumes:
    - name: models
      persistentVolumeClaim: {claimName: models, readOnly: true}
    - name: keys
      configMap: {name: model-pubkey}
    - {name: tmp, emptyDir: {sizeLimit: 2Gi}}
    - {name: shm, emptyDir: {medium: Memory, sizeLimit: 1Gi}}
```

The Service that fronts it:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: llm
  namespace: p12-09-llm
spec:
  selector:
    app: llm
  ports:
    - {port: 8000, targetPort: 8000}
```

The Pod sets `runAsUser: 65532` itself. The v0.35.0 `Dockerfile.cpu` has no
`USER` line, so the image runs as root unless the Pod says otherwise
([Dockerfile.cpu](https://github.com/vllm-project/vllm/blob/v0.35.0/docker/Dockerfile.cpu)).
The baseline sets `fsGroup` only where a volume needs it, and the lab gives
the Pods that mount the claim the same GID as their user. The serving Pod
mounts the claim read-only in both containers.

The vLLM-specific fields:

- `HF_HUB_OFFLINE=1`. The [Hugging Face environment
  variables](https://huggingface.co/docs/huggingface_hub/en/package_reference/environment_variables)
  page says no HTTP calls are made to the Hub when it is set. The model is
  already on the volume.
- `VLLM_NO_USAGE_STATS=1` and `DO_NOT_TRACK=1`. vLLM sends usage statistics by
  default. Either variable turns that off. See the [usage statistics
  page](https://docs.vllm.ai/en/latest/usage/usage_stats/).
- Cache paths under `/tmp`. The root is read-only, so caches land in the
  `/tmp` emptyDir. vLLM's [security
  guide](https://docs.vllm.ai/en/latest/usage/security/) says cache
  directories are trusted, because cache loading has no integrity check.
- `/dev/shm` from an emptyDir. The CPU docs' [server
  example](https://docs.vllm.ai/en/latest/getting_started/installation/cpu/)
  passes `--shm-size=4g` to Docker. Here the Pod mounts a writable `/dev/shm`
  on a read-only root.
- `--dtype float32` and `VLLM_CPU_KVCACHE_SPACE=1`. The first picks the
  weight type for this CPU run, one of the types the CPU docs list for x86.
  The second is the KV cache size in GiB, which the CPU docs mark as the
  legacy setting. Both are sized for a four-CPU runner, not for production.
- `--max-model-len 512`. The context length, prompt and output together, is
  capped at 512.
- `--max-num-seqs 4`. The [serve
  reference](https://docs.vllm.ai/en/latest/cli/serve/) describes it as the
  maximum number of sequences processed in a single iteration. Four keeps the
  CPU run small. It is a sizing choice, not a security control.
- No `--trust-remote-code`. The default is False, and step 12 refuses it.
- No request logging. `--enable-log-requests` defaults to False, and prompts
  are logged only at DEBUG level, per the [serve
  reference](https://docs.vllm.ai/en/latest/cli/serve/).
- The key comes from the Secret. vLLM's security guide says `--api-key` covers
  only the `/v1`, `/v2`, `/inference` and `/cohere` prefixes. Do not rely
  on it for `/metrics` or `/tokenize`.

```bash
kubectl apply -f llm.yaml -f llm-svc.yaml
```

<!-- gate: output -->
```text
pod/llm created
service/llm created
```

```bash
kubectl get pod llm -n p12-09-llm -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,READY:.status.containerStatuses[0].ready,INIT:.status.initContainerStatuses[0].state.terminated.reason
```

<!-- gate: output -->
```text
NAME   PHASE     READY   INIT
llm    Running   true    Completed
```

```bash
kubectl logs llm -n p12-09-llm -c verify
```

<!-- gate: output -->
```text
Verification succeeded
```

The next command tests the read-only paths and reads the kernel's record of
the process:

```bash
kubectl exec -n p12-09-llm llm -c vllm -- sh -c 'id -u; touch /models/x 2>&1; touch /opt/x 2>&1; grep -E "^(Seccomp|CapEff|NoNewPrivs):" /proc/self/status'
```

<!-- gate: output -->
```text
65532
touch: cannot touch '/models/x': Read-only file system
touch: cannot touch '/opt/x': Read-only file system
CapEff: 0000000000000000
NoNewPrivs: 1
Seccomp:    2
```

The user is 65532 and both writes fail. `CapEff` is all zeros, so no
capability is held. `NoNewPrivs` is 1, so a setuid binary cannot raise
privilege. `Seccomp` is 2, the filter mode that `RuntimeDefault` uses.

The script `nonet.py` tries to reach an outside name and prints the error.
This shows that name resolution is closed from the vLLM Pod. It does not show
a connection to a literal IP address failing, and the lab did not try one. The
default-deny NetworkPolicy is what closes the IP path.
It is a heredoc in the lab script, and it runs with `python -I`:

```python
import socket
try:
    socket.create_connection(("huggingface.co", 443), timeout=8)
    print("connected")
except Exception as e:
    print("no connection:", type(e).__name__, e)
```

```bash
kubectl exec -i -n p12-09-llm llm -c vllm -- python -I - < nonet.py
```

<!-- gate: output -->
```text
no connection: gaierror [Errno -3] Temporary failure in name resolution
```

```bash
kubectl exec -n p12-09-llm llm -c vllm -- python -c "import vllm; print('vllm', vllm.__version__)" 2>&1 | tail -1
```

<!-- gate: output -->
```text
vllm 0.35.0
```

The vLLM CPU docs add `--security-opt seccomp=unconfined` and
`--cap-add SYS_NICE` to their server example, for NUMA memory-policy calls.
They say `get_mempolicy: Operation not permitted` can appear while inference
still works, and they suggest a custom seccomp profile in place of
`unconfined`. This Pod does neither. It stays on `RuntimeDefault` with no
capabilities, and the log shows the cost:

```bash
kubectl logs llm -n p12-09-llm -c vllm | grep -iE 'mempolicy|not permitted|numa' | cut -c1-170 | head -4; echo "matching log lines: $(kubectl logs llm -n p12-09-llm -c vllm | grep -ciE 'mempolicy|not permitted|numa')"
```

<!-- gate: output -->
```text
(APIServer pid=1) INFO 12-11 00:51:08 [numa_utils.py:575] Automatic NUMA binding unavailable on this host; starting unbound. Enable debug logging for the skip reason.
get_mempolicy: Operation not permitted
[W1211 00:51:22.076201971 utils.cpp:41] Warning: numa_migrate_pages failed. errno: 1 (function init_cpu_memory_env)
set_mempolicy: Operation not permitted
matching log lines: 5
```

Five lines match, and the server still answered completions in the committed
run. That was the CPU image only. A GPU image was not run. Whether to loosen
the seccomp profile for NUMA is your call, made against your own hardware.

#### The tampered copy never starts (deliberate)

This is the check that chapters 12.06 and 12.07 said was missing. The next
Pod mounts the tampered copy from step 13. Its manifest, shown in full:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: llm-tampered
  namespace: p12-09-llm
  labels:
    app: llm-tampered
  annotations:
    models.example/source: "hf://HuggingFaceTB/SmolLM2-135M-Instruct@12fd25f77366fa6b3b4b768ec3050bf629380bac"
spec:
  serviceAccountName: llm
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  initContainers:
    - name: verify
      image: p12-09-tools:lab
      command: ["model_signing", "verify", "key", "/models/tampered", "--signature", "/models/model.sig", "--public_key", "/keys/pub.pem"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 100m, memory: 256Mi}
        limits: {memory: 1Gi}
      volumeMounts:
        - {name: models, mountPath: /models, readOnly: true}
        - {name: keys, mountPath: /keys, readOnly: true}
        - {name: tmp, mountPath: /tmp}
  containers:
    - name: vllm
      image: vllm/vllm-openai-cpu@sha256:5af55dea0e78377c16e1c54d328e6a39134d62ea6c88374fd6bebe2918977a35 # v0.35.0-x86_64
      args: ["/models/tampered", "--served-model-name", "smollm2", "--host", "0.0.0.0", "--port", "8000", "--dtype", "float32", "--max-model-len", "512", "--max-num-seqs", "4"]
      env:
        - {name: HF_HUB_OFFLINE, value: "1"}
        - {name: VLLM_NO_USAGE_STATS, value: "1"}
        - {name: DO_NOT_TRACK, value: "1"}
        - {name: HOME, value: /tmp}
        - {name: XDG_CACHE_HOME, value: /tmp/.cache}
        - {name: XDG_CONFIG_HOME, value: /tmp/.config}
        - {name: VLLM_CPU_KVCACHE_SPACE, value: "1"}
        - name: VLLM_API_KEY
          valueFrom:
            secretKeyRef: {name: vllm-key, key: VLLM_API_KEY}
      ports:
        - {containerPort: 8000}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: "100m", memory: 256Mi}
        limits: {memory: 6Gi}
      startupProbe:
        httpGet: {path: /health, port: 8000}
        periodSeconds: 10
        failureThreshold: 90
      readinessProbe:
        httpGet: {path: /health, port: 8000}
        periodSeconds: 10
      volumeMounts:
        - {name: models, mountPath: /models, readOnly: true}
        - {name: tmp, mountPath: /tmp}
        - {name: shm, mountPath: /dev/shm}
  volumes:
    - name: models
      persistentVolumeClaim: {claimName: models, readOnly: true}
    - name: keys
      configMap: {name: model-pubkey}
    - {name: tmp, emptyDir: {sizeLimit: 2Gi}}
    - {name: shm, emptyDir: {medium: Memory, sizeLimit: 1Gi}}
```

It differs from `llm` in its name and label, the model path in the `verify`
command and the vLLM arguments, and its requests. It asks for 100m of CPU and
256Mi of memory, because it never starts vLLM. The first version asked for the
same 2 CPUs as `llm` and stayed Pending, since the node has 4.

```bash
kubectl apply -f llm-tampered.yaml
```

<!-- gate: output -->
```text
pod/llm-tampered created
```

```bash
kubectl get pod llm-tampered -n p12-09-llm -o json | jq -r '"init verify: exitCode=\((.status.initContainerStatuses[0] | (.state.terminated // .lastState.terminated)).exitCode)", "vllm container: \(.status.containerStatuses[0].state.waiting.reason)"'
```

<!-- gate: output -->
```text
init verify: exitCode=1
vllm container: PodInitializing
```

```bash
kubectl logs llm-tampered -n p12-09-llm -c verify --tail=1 | cut -c1-120
```

<!-- gate: output -->
```text
Verification failed with error: Signature mismatch: ['Hash mismatch for \'config.json\': Expected \'Digest(algorithm=\'s
```

The verifier exited 1. An init container must succeed before the regular
containers start, so the `vllm` container never ran and the server never
loaded the model. The verifier names `config.json`, the file whose hash no
longer matches the signed manifest. That is the byte step 13 added.

A KServe serving path needs the same check. A KServe InferenceService gets its
model through `storageUri`, and the download comes from the Hub. The lab does
not run that path, so this is cited from the [KServe storage
documentation](https://kserve.github.io/website/docs/model-serving/storage/providers/hf)
and not run here. The check has to sit after the model arrives and before the
server reads it.

#### vLLM's own key, and what it leaves open (deliberate)

vLLM's `--api-key` option (or the `VLLM_API_KEY` variable) turns on Bearer
checks, but only under some path prefixes. The security guide says the key
covers `/v1`, `/v2`, `/inference` and `/cohere`. It also lists routes that
stay open when a key is set, `/metrics` and `/tokenize` among them. Its advice
is to put a reverse proxy in front that allow-lists the endpoints you expose,
and not to rely on the key alone ([vLLM security
guide](https://docs.vllm.ai/en/latest/usage/security/)).

The bearer check on the predictor itself is in [chapter
12.06](06-model-serving-and-inference.md).

Step 16 is a deliberate first version. It lets a client in `p12-09-client`
reach vLLM directly, through two temporary NetworkPolicies. The point is to see
what the key covers before anything sits in front of it. `KEY_UP` holds vLLM's
key, set earlier in the lab.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-client-direct
  namespace: p12-09-llm
spec:
  podSelector:
    matchLabels:
      app: llm
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-09-client
      ports:
        - {protocol: TCP, port: 8000}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: client-egress-direct
  namespace: p12-09-client
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-09-llm
          podSelector:
            matchLabels:
              app: llm
      ports:
        - {protocol: TCP, port: 8000}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
```

The client is a Pod in its own namespace. It runs the tools image, because that
image has Python, and it sleeps so that the later steps can `kubectl exec`
requests from it:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: p12-09-client
  labels:
    app: client
spec:
  serviceAccountName: client
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: client
      image: p12-09-tools:lab
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 50m, memory: 64Mi}
        limits: {memory: 256Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
```

Each request is made by a small script, `probe.py`, which the lab pipes to
`python -I -` inside the client. It sends one request, or `--repeat` of them,
and prints the status and the start of the body, or a count of statuses. The
options are `--key` for a bearer token, `--data` and `--bytes` for a body,
`--show` for how many characters to print, `--pick` for one field of the JSON
reply, `--timeout` and `--proxy`. The script:

```python
import collections, json, sys, urllib.error, urllib.request

url, opts = sys.argv[1], dict(zip(sys.argv[2::2], sys.argv[3::2]))
proxies = {"http": opts["--proxy"]} if "--proxy" in opts else {}
opener = urllib.request.build_opener(urllib.request.ProxyHandler(proxies))
body = None
if "--data" in opts:
    body = opts["--data"].encode()
elif "--bytes" in opts:
    body = json.dumps({"model": "smollm2", "prompt": "a" * int(opts["--bytes"]), "max_tokens": 1}).encode()
headers = {"Content-Type": "application/json"} if body else {}
if "--key" in opts:
    headers["Authorization"] = "Bearer " + opts["--key"]
show = int(opts.get("--show", "100"))
counts = collections.Counter()
last = ""
for _ in range(int(opts.get("--repeat", "1"))):
    req = urllib.request.Request(url, data=body, headers=headers)
    try:
        r = opener.open(req, timeout=float(opts.get("--timeout", "60")))
        code, text = r.status, r.read().decode(errors="replace")
    except urllib.error.HTTPError as e:
        code, text = e.code, e.read().decode(errors="replace")
    except Exception as e:
        code, text = "no answer", type(e).__name__ + ": " + str(getattr(e, "reason", e))
    counts[code] += 1
    last = text
if int(opts.get("--repeat", "1")) > 1:
    print("statuses:", dict(sorted(counts.items(), key=lambda kv: str(kv[0]))))
else:
    if "--pick" in opts:
        try:
            last = json.dumps(json.loads(last)[opts["--pick"]], sort_keys=True)
        except Exception:
            pass
    print(code, last.strip().replace("\n", " ")[:show])
```

```bash
kubectl apply -f direct.yaml -f client.yaml 2>&1 | grep -E 'created|configured'; kubectl wait --for=condition=Ready pod/client -n p12-09-client --timeout=300s
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/allow-client-direct created
networkpolicy.networking.k8s.io/client-egress-direct created
pod/client created
pod/client condition met
```

With no key, `/v1/models` is refused:

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://llm.p12-09-llm.svc:8000/v1/models < probe.py
```

<!-- gate: output -->
```text
401 {"error":"Unauthorized"}
```

With the key, the same path answers:

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://llm.p12-09-llm.svc:8000/v1/models --key "$KEY_UP" --show 70 < probe.py
```

<!-- gate: output -->
```text
200 {"object":"list","data":[{"id":"smollm2","object":"model","created":17
```

`/metrics` and `/tokenize` answer with no key at all. The first is the
Prometheus metrics page, the second turns a prompt into token IDs. Neither
was asked to show a key:

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://llm.p12-09-llm.svc:8000/metrics --show 40 < probe.py
```

<!-- gate: output -->
```text
200 # HELP python_gc_objects_collected_total
```

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://llm.p12-09-llm.svc:8000/tokenize --data '{"model":"smollm2","prompt":"hello"}' --show 60 < probe.py
```

<!-- gate: output -->
```text
200 {"count":1,"max_model_len":512,"tokens":[28120],"token_strs"
```

So `--api-key` on its own gives you one locked door and several open ones. A
client that can reach the pod can read the metrics and tokenize text for free.
The next step closes the network path to vLLM, so that only a gateway that
holds the key can get there.

#### A gateway, and a NetworkPolicy that admits only the gateway

The gateway is nginx, from the `nginx/nginx-unprivileged` image, pinned by
digest. It runs as UID 101 with a read-only root filesystem. Its temp paths and
its pid file sit on an emptyDir, and its config comes from a Secret. The
config does five things:

- maps the `Authorization` header to a tenant, and answers 401 for a missing
  or unknown key;
- limits requests per tenant with `limit_req_zone`, and answers 429 when a
  tenant is over its limit. nginx answers 503 by default, so the config sets
  `limit_req_status 429` ([nginx docs][nginx-limit-req]);
- caps the request body at 4k, with `client_max_body_size 4k`;
- allow-lists `/v1/completions`, `/v1/chat/completions` and `/v1/models`, and
  answers 404 for every other path;
- holds vLLM's key itself. A client never sends it, and the gateway adds it to
  the request it forwards.

The lab keeps the config in `gateway.conf`, with three placeholders,
`@KEY_A@`, `@KEY_B@` and `@KEY_UP@`, in the places where the config below shows
`Bearer <key>`. It fills them in with `sed` and stores the result in a Secret.
The nginx config is not a Kubernetes manifest, so the Secret is made from the
file:

```bash
sed -e "s|@KEY_A@|$KEY_A|" -e "s|@KEY_B@|$KEY_B|" -e "s|@KEY_UP@|$KEY_UP|" gateway.conf > gateway.rendered
kubectl create secret generic gateway-conf -n $LLM --from-file=nginx.conf=gateway.rendered
```

Here is the rendered config. The lab masks the keys with `sed`, so you see
`Bearer <key>` where a real key sits.

```bash
sed -E 's/Bearer sk-lab-[0-9a-f]+/Bearer <key>/' gateway.rendered
```

<!-- gate: output -->
```text
worker_processes 1;
pid /tmp/nginx.pid;
error_log /dev/stderr warn;
events { worker_connections 256; }
http {
  client_body_temp_path /tmp/client_temp;
  proxy_temp_path /tmp/proxy_temp;
  fastcgi_temp_path /tmp/fastcgi_temp;
  uwsgi_temp_path /tmp/uwsgi_temp;
  scgi_temp_path /tmp/scgi_temp;
  log_format gw 'tenant=$tenant "$request_method $uri" $status';
  access_log /dev/stdout gw;
  map $http_authorization $tenant {
    default "";
    "Bearer <key>" tenant-a;
    "Bearer <key>" tenant-b;
  }
  limit_req_zone $tenant zone=per_tenant:1m rate=30r/m;
  limit_req_status 429;
  server {
    listen 8080;
    client_max_body_size 4k;
    location = /health { return 200 "ok\n"; }
    location ~ ^/v1/(completions|chat/completions|models)$ {
      if ($tenant = "") { return 401 "missing or unknown key\n"; }
      limit_req zone=per_tenant burst=5 nodelay;
      proxy_pass http://llm:8000;
      proxy_set_header Authorization "Bearer <key>";
      proxy_read_timeout 120s;
    }
    location / { return 404; }
  }
}
```

The Deployment mounts that Secret as `nginx.conf`. The lab builds this shape
once and uses it for the gateway, the egress gateway and the stub upstream,
with a different name, ServiceAccount and Secret each time. It is the baseline
with `runAsUser: 101`, the UID the `nginx-unprivileged` image declares
([nginx-unprivileged](https://github.com/nginx/docker-nginx-unprivileged)).
The root is read-only, and `/tmp` is the one writable path, because the config
puts nginx's pid file and temp directories there. The probe is a TCP check on
the listen port. In full, with its Service:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: gateway
  namespace: p12-09-llm
spec:
  replicas: 1
  selector:
    matchLabels:
      app: gateway
  template:
    metadata:
      labels:
        app: gateway
    spec:
      serviceAccountName: gateway
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 101
        runAsGroup: 101
        fsGroup: 101
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: nginx
          image: nginx/nginx-unprivileged@sha256:0f745d7ec5cb09d75655840bbb697623f07feff3a35c5d9125c2275639c5bf55 # 1.31.11-alpine
          command: ["nginx", "-c", "/etc/nginx/nginx.conf", "-g", "daemon off;"]
          ports:
            - {containerPort: 8080}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 128Mi}
          readinessProbe:
            tcpSocket: {port: 8080}
            periodSeconds: 5
          volumeMounts:
            - {name: conf, mountPath: /etc/nginx/nginx.conf, subPath: nginx.conf, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: conf
          secret: {secretName: gateway-conf}
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata:
  name: gateway
  namespace: p12-09-llm
spec:
  selector:
    app: gateway
  ports:
    - {port: 8080, targetPort: 8080}
```

The NetworkPolicies are what make the gateway the only way in. Three of them
do it. The client may reach the gateway and nothing else in `p12-09-llm`. The
gateway may reach vLLM and DNS. And vLLM accepts traffic from the gateway
alone. The default-deny policy in each namespace, from the setup earlier in
the chapter, stays in place under them.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: llm-from-gateway
  namespace: p12-09-llm
spec:
  podSelector:
    matchLabels:
      app: llm
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: gateway
      ports:
        - {protocol: TCP, port: 8000}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: gateway-in-and-out
  namespace: p12-09-llm
spec:
  podSelector:
    matchLabels:
      app: gateway
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-09-client
      ports:
        - {protocol: TCP, port: 8080}
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: llm
      ports:
        - {protocol: TCP, port: 8000}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: client-to-gateway
  namespace: p12-09-client
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p12-09-llm
          podSelector:
            matchLabels:
              app: gateway
      ports:
        - {protocol: TCP, port: 8080}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
```

Apply the gateway and its policies, then delete the two direct policies from
step 16:

```bash
kubectl apply -f lockdown.yaml -f gateway.yaml && kubectl wait --for=condition=Available deployment/gateway -n p12-09-llm --timeout=300s
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/llm-from-gateway created
networkpolicy.networking.k8s.io/gateway-in-and-out created
networkpolicy.networking.k8s.io/client-to-gateway created
deployment.apps/gateway created
service/gateway created
deployment.apps/gateway condition met
```

```bash
kubectl delete networkpolicy allow-client-direct -n p12-09-llm && kubectl delete networkpolicy client-egress-direct -n p12-09-client && kubectl get networkpolicy -A --no-headers | grep p12-09 | awk '{print $1, $2}'
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io "allow-client-direct" deleted from p12-09-llm namespace
networkpolicy.networking.k8s.io "client-egress-direct" deleted from p12-09-client namespace
p12-09-client client-to-gateway
p12-09-client default-deny
p12-09-egress default-deny
p12-09-llm default-deny
p12-09-llm gateway-in-and-out
p12-09-llm llm-from-gateway
```

Now the client cannot reach vLLM at all, not even on the open routes:

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://llm.p12-09-llm.svc:8000/metrics --timeout 6 < probe.py
```

<!-- gate: output -->
```text
no answer URLError: timed out
```

The NetworkPolicy refused that request at the network layer. vLLM never saw
it. The gateway is the one place the policy still admits the client, and the
next step tests it.

Where this stops. Keys in a config file, in a Secret, is a lab shape. It works
for two tenants on one cluster. It does not give you per-user identity.
Production puts an AI gateway or a mesh in front, with JWTs checked at the
edge. The mesh chapter, [chapter
11.04](../11-advanced-production-patterns/04-service-mesh.md), is the place to
start. [Chapter 12.18](18-releasing-and-metering-an-llm-service.md) takes
the tenant from a checked token. vLLM also does not isolate tenants inside
one process, as its security guide says. The gateway decides who gets in, and
it cannot make two tenants invisible to each other once they are inside.

#### Keys, routes, tokens, size and rate

Step 18 runs the same checks through the gateway, and then the refusals that
the config makes on purpose.

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/models < probe.py
```

<!-- gate: output -->
```text
401 missing or unknown key
```

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/models --key "$KEY_A" --show 70 < probe.py
```

<!-- gate: output -->
```text
200 {"object":"list","data":[{"id":"smollm2","object":"model","created":17
```

`/metrics` and `/tokenize` are not on the allow-list, so the gateway answers
404 to both. The lab sent them with a key, and the config's catch-all
`location /` answers 404 without one too. The body is nginx's HTML error page,
and the probe prints its first 28 characters. In the transcript that page has a
carriage return after `<html>`, which the evidence gate cannot match line by
line, so these two blocks are not gated. The gateway log in step 19 records
both 404s, and that block is gated.

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/metrics --key "$KEY_A" --show 28 < probe.py
```

```text
404 <html> <head><title>404 Not
```

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/tokenize --key "$KEY_A" --data '{"model":"smollm2","prompt":"hello"}' --show 28 < probe.py
```

```text
404 <html> <head><title>404 Not
```

A completion on an allowed route returns the usage counts, which is what you
want to meter against:

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/completions --key "$KEY_A" --data '{"model":"smollm2","prompt":"The capital of France is","max_tokens":8,"temperature":0}' --pick usage < probe.py
```

<!-- gate: output -->
```text
200 {"completion_tokens": 8, "completion_tokens_details": null, "prompt_tokens": 5, "total_tokens": 13}
```

Now the deliberate refusals. The first one asks for more output tokens than the
model's context allows. `--max-model-len` sets the context length for prompt
and output together, and the lab serves with 512. The gateway passes the
request on, and vLLM refuses it with a 400:

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/completions --key "$KEY_A" --data '{"model":"smollm2","prompt":"The capital of France is","max_tokens":1000}' --show 150 < probe.py
```

<!-- gate: output -->
```text
400 {"error":{"message":"max_tokens=1000 cannot be greater than max_model_len=512. Please request fewer output tokens. (parameter=max_tokens, value=1000)"
```

The second sends an oversized body. The gateway's `client_max_body_size 4k`
answers 413 before anything reaches vLLM. The probe's `--bytes 5000` option
builds the body:

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/completions --key "$KEY_A" --bytes 5000 --show 0 < probe.py
```

<!-- gate: output -->
```text
413 
```

The third is the rate limit. Tenant B sends twelve quick requests. The
`limit_req_zone` for B allows six and refuses six with 429, and tenant A is
not affected:

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/models --key "$KEY_B" --repeat 12 < probe.py
```

<!-- gate: output -->
```text
statuses: {200: 6, 429: 6}
```

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/models --key "$KEY_A" --show 40 < probe.py
```

<!-- gate: output -->
```text
200 {"object":"list","data":[{"id":"smollm2"
```

The token cap in this lab is the context length. Per-request output caps and
spend budgets are the controls that stop a single caller from running up a
bill, and they are the ones this lab does not run.
[Chapter 12.18](18-releasing-and-metering-an-llm-service.md) runs an output
cap and a token limit at a gateway. The OWASP LLM10 entry,
[Unbounded Consumption][owasp-llm10], lists rate limits with quotas, input
size limits and resource limits with timeouts as its prevention steps. Its
prevention list has no separate spend-budget item. The recommender's cost
ceiling, a quota and a request cap, is in section 3 of [chapter
12.06](06-model-serving-and-inference.md). The per-tenant limit here plays the
same part for an LLM.

#### The prompt stays out of the logs

Logs are a second place where data leaks. Step 19 sends a prompt with a canary
string in it, then searches the vLLM and gateway logs for the string.

```bash
kubectl exec -i -n p12-09-client client -- python -I - http://gateway.p12-09-llm.svc:8080/v1/completions --key "$KEY_A" --data '{"model":"smollm2","prompt":"CANARY-7F3A is a made-up secret","max_tokens":2}' --pick usage < probe.py
```

<!-- gate: output -->
```text
200 {"completion_tokens": 2, "completion_tokens_details": null, "prompt_tokens": 14, "total_tokens": 16}
```

```bash
echo "vllm log lines with the canary: $(kubectl logs llm -n p12-09-llm -c vllm | grep -c CANARY-7F3A)"; echo "gateway log lines with the canary: $(kubectl logs deploy/gateway -n p12-09-llm | grep -c CANARY-7F3A)"; kubectl logs deploy/gateway -n p12-09-llm | grep '^tenant=' | sort | uniq -c
```

<!-- gate: output -->
```text
vllm log lines with the canary: 0
gateway log lines with the canary: 0
      1 tenant= "GET /v1/models" 401
      1 tenant=tenant-a "GET /metrics" 404
      2 tenant=tenant-a "GET /v1/models" 200
      1 tenant=tenant-a "POST /tokenize" 404
      2 tenant=tenant-a "POST /v1/completions" 200
      1 tenant=tenant-a "POST /v1/completions" 400
      1 tenant=tenant-a "POST /v1/completions" 413
      6 tenant=tenant-b "GET /v1/models" 200
      6 tenant=tenant-b "GET /v1/models" 429
```

The gateway log holds the tenant, the method, the path and the status. It does
not hold the body, so the prompt cannot reach it. vLLM's own logging is the
second half of the default. Request logging is off in `vllm serve`
(`--enable-log-requests` defaults to False), and prompts are logged only at
DEBUG. `--max-log-len` limits how many prompt characters a log line can carry
when you turn logging on ([vLLM serve
options](https://docs.vllm.ai/en/latest/cli/serve/)).

Keep that default, and check it again after every vLLM upgrade. A later
release that changes the default, or a debug level left on in a
troubleshooting session, would move the prompts into the logs without any
other change in this chapter.

### Part 5: egress to an LLM API, by hostname

An agent that calls an LLM API is a path out of the cluster. If it can reach
any host, a prompt injection or a bad tool call can send data to a server you
do not run. This part puts the agent in its own namespace with default-deny
egress. It can reach one host, by name, through an egress gateway that checks
the hostname before it forwards anything.

The upstream is a stub inside the cluster. It has two Service names, `llm-api`
and `exfil`, so that a hostname tells them apart. The stub returns the host
it was called by. No real LLM API was called.

The egress gateway is another nginx, running like the first one, with the same
rate and burst values. It forwards plain HTTP by `Host` header, and it allows
one name.

```nginx
worker_processes 1;
pid /tmp/nginx.pid;
error_log /dev/stderr warn;
events { worker_connections 256; }
http {
  client_body_temp_path /tmp/client_temp;
  proxy_temp_path /tmp/proxy_temp;
  fastcgi_temp_path /tmp/fastcgi_temp;
  uwsgi_temp_path /tmp/uwsgi_temp;
  scgi_temp_path /tmp/scgi_temp;
  log_format eg '"$request_method $scheme://$host$uri" $status';
  access_log /dev/stdout eg;
  resolver <kube-dns ClusterIP> valid=10s ipv6=off;
  map $host $allowed {
    default 0;
    llm-api.p12-09-egress.svc.cluster.local 1;
  }
  limit_req_zone $binary_remote_addr zone=calls:1m rate=30r/m;
  limit_req_status 429;
  server {
    listen 8080;
    location / {
      if ($allowed = 0) { return 403 "egress to this host is not on the allow-list\n"; }
      limit_req zone=calls burst=5 nodelay;
      proxy_pass http://$host$uri$is_args$args;
      proxy_set_header Host $host;
    }
  }
}
```

Three lines carry the control. The `map` gives every host the value 0 except
the one allowed name. The `if` answers 403 for a host whose value is 0. The
`proxy_pass` uses the host name as a variable, so nginx needs a `resolver`,
and the lab writes the ClusterIP of the `kube-dns` Service into that line
when it creates the file. `limit_req_zone` counts per caller address, with the
same rate and burst as the first gateway.

The stub answers on both names with the same nginx build. Its `return` line
echoes the `Host` it was called with:

```nginx
worker_processes 1;
pid /tmp/nginx.pid;
error_log /dev/stderr warn;
events { worker_connections 64; }
http {
  client_body_temp_path /tmp/client_temp;
  proxy_temp_path /tmp/proxy_temp;
  fastcgi_temp_path /tmp/fastcgi_temp;
  uwsgi_temp_path /tmp/uwsgi_temp;
  scgi_temp_path /tmp/scgi_temp;
  access_log off;
  server {
    listen 8080;
    location / { default_type application/json; return 200 '{"served_by":"stub","host":"$host"}'; }
  }
}
```

Both files go into Secrets, which the Deployments mount as `nginx.conf`:

```bash
kubectl create secret generic egress-gw-conf -n $EGR --from-file=nginx.conf=egress-gw.conf
kubectl create secret generic stub-conf -n $EGR --from-file=nginx.conf=stub.conf
```

The policies in `egress.yaml` put the agent behind the gateway. The agent may
reach the gateway and DNS, and nothing else. The gateway may reach the stub
and DNS. The stub accepts traffic from the gateway alone. The file holds two
Deployments with their Services, the `llm-api` and `exfil` Services that
both select the stub, the agent Pod and the three policies. In full:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: egress-gw
  namespace: p12-09-egress
spec:
  replicas: 1
  selector:
    matchLabels:
      app: egress-gw
  template:
    metadata:
      labels:
        app: egress-gw
    spec:
      serviceAccountName: egress-gw
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 101
        runAsGroup: 101
        fsGroup: 101
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: nginx
          image: nginx/nginx-unprivileged@sha256:0f745d7ec5cb09d75655840bbb697623f07feff3a35c5d9125c2275639c5bf55 # 1.31.11-alpine
          command: ["nginx", "-c", "/etc/nginx/nginx.conf", "-g", "daemon off;"]
          ports:
            - {containerPort: 8080}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 128Mi}
          readinessProbe:
            tcpSocket: {port: 8080}
            periodSeconds: 5
          volumeMounts:
            - {name: conf, mountPath: /etc/nginx/nginx.conf, subPath: nginx.conf, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: conf
          secret: {secretName: egress-gw-conf}
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata:
  name: egress-gw
  namespace: p12-09-egress
spec:
  selector:
    app: egress-gw
  ports:
    - {port: 8080, targetPort: 8080}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: stub
  namespace: p12-09-egress
spec:
  replicas: 1
  selector:
    matchLabels:
      app: stub
  template:
    metadata:
      labels:
        app: stub
    spec:
      serviceAccountName: stub
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 101
        runAsGroup: 101
        fsGroup: 101
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: nginx
          image: nginx/nginx-unprivileged@sha256:0f745d7ec5cb09d75655840bbb697623f07feff3a35c5d9125c2275639c5bf55 # 1.31.11-alpine
          command: ["nginx", "-c", "/etc/nginx/nginx.conf", "-g", "daemon off;"]
          ports:
            - {containerPort: 8080}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 128Mi}
          readinessProbe:
            tcpSocket: {port: 8080}
            periodSeconds: 5
          volumeMounts:
            - {name: conf, mountPath: /etc/nginx/nginx.conf, subPath: nginx.conf, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: conf
          secret: {secretName: stub-conf}
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata:
  name: stub
  namespace: p12-09-egress
spec:
  selector:
    app: stub
  ports:
    - {port: 8080, targetPort: 8080}
---
apiVersion: v1
kind: Service
metadata:
  name: llm-api
  namespace: p12-09-egress
spec:
  selector:
    app: stub
  ports:
    - {port: 80, targetPort: 8080}
---
apiVersion: v1
kind: Service
metadata:
  name: exfil
  namespace: p12-09-egress
spec:
  selector:
    app: stub
  ports:
    - {port: 80, targetPort: 8080}
---
apiVersion: v1
kind: Pod
metadata:
  name: agent
  namespace: p12-09-egress
  labels:
    app: agent
spec:
  serviceAccountName: agent
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: agent
      image: p12-09-tools:lab
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 50m, memory: 64Mi}
        limits: {memory: 256Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: agent-to-egress-gw
  namespace: p12-09-egress
spec:
  podSelector:
    matchLabels:
      app: agent
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: egress-gw
      ports:
        - {protocol: TCP, port: 8080}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: egress-gw-in-and-out
  namespace: p12-09-egress
spec:
  podSelector:
    matchLabels:
      app: egress-gw
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: agent
      ports:
        - {protocol: TCP, port: 8080}
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: stub
      ports:
        - {protocol: TCP, port: 8080}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: stub-from-egress-gw
  namespace: p12-09-egress
spec:
  podSelector:
    matchLabels:
      app: stub
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app: egress-gw
      ports:
        - {protocol: TCP, port: 8080}
```

Apply it and wait for it:

```bash
kubectl apply -f egress.yaml 2>&1 | grep -E 'deployment|pod/|networkpolicy|service/'; kubectl wait --for=condition=Available deployment/egress-gw deployment/stub -n p12-09-egress --timeout=300s; kubectl wait --for=condition=Ready pod/agent -n p12-09-egress --timeout=300s
```

<!-- gate: output -->
```text
deployment.apps/egress-gw created
service/egress-gw created
deployment.apps/stub created
service/stub created
service/llm-api created
service/exfil created
pod/agent created
networkpolicy.networking.k8s.io/agent-to-egress-gw created
networkpolicy.networking.k8s.io/egress-gw-in-and-out created
networkpolicy.networking.k8s.io/stub-from-egress-gw created
deployment.apps/egress-gw condition met
deployment.apps/stub condition met
pod/agent condition met
```

Step 21 first shows what the default-deny policy does on its own. The agent
calls the allowed name directly, and the connection times out:

```bash
kubectl exec -i -n p12-09-egress agent -- python -I - http://llm-api.p12-09-egress.svc.cluster.local/v1/chat --timeout 6 < probe.py
```

<!-- gate: output -->
```text
no answer URLError: timed out
```

Then it calls the same name through the egress gateway:

```bash
kubectl exec -i -n p12-09-egress agent -- python -I - http://llm-api.p12-09-egress.svc.cluster.local/v1/chat --proxy http://egress-gw:8080 < probe.py
```

<!-- gate: output -->
```text
200 {"served_by":"stub","host":"llm-api.p12-09-egress.svc.cluster.local"}
```

Step 21 continues with two deliberate refusals. The first asks for a host that
is not on the list. The second runs twelve calls in a loop, which the gateway's
per-agent limit cuts short:

```bash
kubectl exec -i -n p12-09-egress agent -- python -I - http://exfil.p12-09-egress.svc.cluster.local/steal --proxy http://egress-gw:8080 < probe.py
```

<!-- gate: output -->
```text
403 egress to this host is not on the allow-list
```

```bash
kubectl exec -i -n p12-09-egress agent -- python -I - http://llm-api.p12-09-egress.svc.cluster.local/v1/chat --proxy http://egress-gw:8080 --repeat 12 < probe.py
```

<!-- gate: output -->
```text
statuses: {200: 5, 429: 7}
```

The gateway's log is the record of what was allowed and what was refused:

```bash
kubectl logs deploy/egress-gw -n p12-09-egress | grep '^"' | sort | uniq -c
```

<!-- gate: output -->
```text
      1 "GET http://exfil.p12-09-egress.svc.cluster.local/steal" 403
      6 "GET http://llm-api.p12-09-egress.svc.cluster.local/v1/chat" 200
      7 "GET http://llm-api.p12-09-egress.svc.cluster.local/v1/chat" 429
```

The allow-list here is a hostname list in a config file, and the check is on
the `Host` header. That is enough to show the shape. It is not enough for
production, and the limits are real:

- this nginx forwards plain HTTP only. It has no CONNECT, so it does not carry
  HTTPS to a real LLM API, and the lab's upstream is a stub in the cluster.

Production forms are cited here, not run. A proxy that supports the HTTP
CONNECT method can carry HTTPS and check the host it is asked to reach.
Cilium can match DNS names in egress rules, with `toFQDNs` and a DNS proxy
([Cilium DNS docs](https://docs.cilium.io/en/stable/security/dns/)). The lab
cluster uses its default CNI, so that form is not run. FQDN policy is owned by
chapter [12.10](10-securing-agents-and-mcp-servers.md).

#### Tear down

Step 22 removes what the chapter made. It deletes the three namespaces, which
takes the policies and the Pods with them, and then the admission policy and
its binding from step 12.

```bash
kubectl delete ns p12-09-llm p12-09-client p12-09-egress --wait=false; kubectl delete validatingadmissionpolicybinding p12-09-model-serving; kubectl delete validatingadmissionpolicy p12-09-model-serving
```

<!-- gate: output -->
```text
namespace "p12-09-llm" deleted
namespace "p12-09-client" deleted
namespace "p12-09-egress" deleted
validatingadmissionpolicybinding.admissionregistration.k8s.io "p12-09-model-serving" deleted
validatingadmissionpolicy.admissionregistration.k8s.io "p12-09-model-serving" deleted

all checks passed in 499s
```

[nginx-limit-req]: https://nginx.org/en/docs/http/ngx_http_limit_req_module.html
[owasp-llm10]: https://genai.owasp.org/llmrisk/llm102025-unbounded-consumption/

## Cited, not run

The lab did not run anything in this list. Each item points to its upstream
page, and no output is shown for it.

- Keyless Sigstore model signing. The lab signed with a key pair. Keyless
  signing needs an OIDC identity. See
  [sigstore/model-transparency](https://github.com/sigstore/model-transparency)
  and the [OMS spec](https://github.com/ossf/model-signing-spec).
- KServe `storageUri` with `hf://REPO/MODEL:REVISION`, and an admission rule
  on that field. See the [KServe Hugging Face
  page](https://kserve.github.io/website/docs/model-serving/storage/providers/hf).
  The lab's rule sits on Pods, not on the InferenceService.
- Hostname egress for HTTPS to a real LLM API. The lab's egress gateway
  forwards plain HTTP by `Host` to a stub in the cluster, and it has no
  CONNECT. Cilium FQDN policy allows a host name instead of an IP. See the
  [Cilium DNS policy page](https://docs.cilium.io/en/stable/security/dns/).
  The lab cluster uses its default CNI. The agent chapter, [12.10](10-securing-agents-and-mcp-servers.md), owns FQDN policy.
- ModelScan's TensorFlow and H5 scanners. The lab scanned pickle files only.
  The [ModelScan repository](https://github.com/protectai/modelscan) lists the
  formats it supports.
- A GPU vLLM image and GPU tenant isolation. The lab ran the CPU image
  `vllm/vllm-openai-cpu`. See [12.02](02-gpus-and-accelerators.md) for the GPU
  path.
- Prompt redaction, output filtering and tool permissions, for OWASP LLM01,
  LLM02, LLM05, LLM06 and LLM07. These belong to the application and to [12.10](10-securing-agents-and-mcp-servers.md). The platform cannot see inside a prompt.
- Agent loop and iteration caps, and per-request output caps. These live in
  the application and in [12.10](10-securing-agents-and-mcp-servers.md). The lab bounds only
  request rate and context length.
- Per-request output caps and spend budgets in an AI gateway. The lab refused a
  `max_tokens` above `--max-model-len` inside vLLM. It set no gateway cap and
  no spend budget. [12.18](18-releasing-and-metering-an-llm-service.md)
  sets a gateway cap on `max_tokens` and a per-tenant token budget. It counts
  tokens, not money.

## How it works under the hood

### Why pickle runs code

A pickle is a small program for a stack machine. Its opcodes import a name
from any installed module, and `REDUCE` calls that callable with arguments
from the same stream. Loading the file calls whatever it names, inside
`pickle.load`, before any model code runs. The callables need not look
dangerous: `builtins.exec` and `timeit.timeit` are ordinary library functions.
In step 6 the lab loaded `hostile-timeit.pkl` with no network and printed
`payload ran`. The weight-loading path is in
[12.06](06-model-serving-and-inference.md).

### The safetensors layout

A `.safetensors` file has three parts. The first 8 bytes are an unsigned
little-endian integer, the header length. The next that many bytes are a JSON
object with one key per tensor, giving its `dtype`, `shape` and
`data_offsets`. The rest of the file is raw tensor bytes, and each offset pair
points into it. A loader reads one length, parses one bounded object and maps
the bytes. It runs nothing from the file. The README caps the header at 100MB.

Step 7 converted the clean checkpoint. Its header was 120 bytes.

### What the OMS signature holds

`model_signing sign key` writes one file, a Sigstore bundle. Its media type is
`application/vnd.dev.sigstore.bundle.v0.3+json`. The `dsseEnvelope` holds a
base64 payload, and the decoded payload is an in-toto statement. Its predicate
type is `https://model_signing/signature/v1.0`. Its `resources` list has one
entry per file, with a name, an algorithm and a digest. The signature covers
the file set as well as the bytes.

Step 10 decoded the payload with this command:

```bash
jq -r .dsseEnvelope.payload out/model.sig | base64 -d | jq -c '{predicateType, files: [.predicate.resources[].name]}'
```

<!-- gate: output -->
```text
{"predicateType":"https://model_signing/signature/v1.0","files":["config.json","generation_config.json","merges.txt","model.safetensors","special_tokens_map.json","tokenizer.json","tokenizer_config.json","vocab.json"]}
```

The output lists names only. The hashes sit in the same payload, and `verify`
recomputes each one.

### How a ValidatingAdmissionPolicy evaluates CEL

For each matching request, the API server binds the object to `object` and
evaluates each `validations` expression. Each one is CEL and returns a
boolean. A `false` denies the request and returns the expression's `message`.
Macros walk lists: `object.spec.containers.all(...)` is true only if the
predicate holds for every container. The check runs before the object is
stored, so a refused Pod never starts. The policy is stable from Kubernetes
v1.30, per the [ValidatingAdmissionPolicy
page](https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/).

The policy sees only the object. It reads the annotation and the image string,
never the weights. The lab's policy printed `status.typeChecking` as `{}`
after step 12, and it refused five Pods, each with its own message.

### How nginx limit_req counts

Each request maps to a key, and nginx keeps a counter per key that drains at
`rate`. A request that finds the counter over the rate is excess. With no
`burst`, excess is refused. With `burst=n`, up to `n` excess requests queue,
and nginx spaces them to the rate. `nodelay` serves the queued requests at
once, but they still hold burst slots, and those slots refill at the rate.
Anything past the burst gets `limit_req_status`, which the lab sets to 429.
The [limit_req
module](https://nginx.org/en/docs/http/ngx_http_limit_req_module.html)
documents each parameter.

In step 18 one tenant sent 12 quick requests and got `{200: 6, 429: 6}`. The
other tenant still got 200 in the same run.

### Why NetworkPolicy plus a gateway are two layers

A NetworkPolicy decides which sources may open a connection to a port. It works
on IPs, ports and labels, and it cannot read a request. The gateway decides
which requests an allowed client may make: route, key, body size and rate. Who
may connect is the first question. What they may ask is the second.

Each layer fails alone. A NetworkPolicy with no gateway lets its one client
send `/metrics`, a 5051-byte body or a `max_tokens` of 1000 to vLLM. In step
17 the client could not reach vLLM directly (`URLError: timed out`). Through
the gateway it got 401 with no key, 200 with a tenant key, 404 for `/metrics`
and `/tokenize`, 413 for the large body, and 400 for the `max_tokens` above
the context length.

### The init container gate

The `verify` init container runs before `vllm` starts. In step 14 the Pod was
`Running`, and `verify` had completed. Its log was one line:

```bash
kubectl logs llm -n p12-09-llm -c verify
```

<!-- gate: output -->
```text
Verification succeeded
```

The `vllm` container then ran as uid 65532 under `RuntimeDefault`, with no
capabilities and a read-only root. Its log showed NUMA warnings:

```bash
kubectl logs llm -n p12-09-llm -c vllm | grep -iE 'mempolicy|not permitted|numa' | cut -c1-170 | head -4; echo "matching log lines: $(kubectl logs llm -n p12-09-llm -c vllm | grep -ciE 'mempolicy|not permitted|numa')"
```

<!-- gate: output -->
```text
(APIServer pid=1) INFO 12-11 00:51:08 [numa_utils.py:575] Automatic NUMA binding unavailable on this host; starting unbound. Enable debug logging for the skip reason.
get_mempolicy: Operation not permitted
[W1211 00:51:22.076201971 utils.cpp:41] Warning: numa_migrate_pages failed. errno: 1 (function init_cpu_memory_env)
set_mempolicy: Operation not permitted
matching log lines: 5
```

These are the warnings the vLLM CPU docs predict without `seccomp=unconfined`
and `SYS_NICE`. The lab kept `RuntimeDefault`, the server still answered, and
the warnings stayed. The docs prefer a custom seccomp profile to
`unconfined`.

## Production notes

> **In production:** Sign in CI with keyless Sigstore, and verify against an
> identity. There is no long-lived key file to copy off a runner.

> **In production:** Mirror models to a private registry, and never pull from
> the hub at Pod start. Mirror, pin, sign, then mount read-only, as steps 8 to
> 14 did with a volume in place of a registry.

> **In production:** Keep `HF_HUB_OFFLINE=1` on serving Pods. The Hugging Face
> docs say no HTTP calls are made to the Hub when it is set. See the
> [environment variables
> page](https://huggingface.co/docs/huggingface_hub/en/package_reference/environment_variables).

> **In production:** Treat vLLM cache directories as trusted. The vLLM security
> guide says cache loading has no integrity check. A cache that another tenant
> can write is an unverified input.

> **In production:** Never set `VLLM_SERVER_DEV_MODE=1` in a production
> environment that serves general traffic, per the vLLM security guide.

> **In production:** Re-run the open-route check after every vLLM upgrade. The
> guide lists routes that stay open with `--api-key` set, including `/metrics`
> and `/tokenize`. vLLM v0.35.0 was published on 2026-12-08, so expect change.

> **In production:** A CI scanner is a filter, and the signature is the gate.
> Picklescan flagged `hostile-timeit.pkl` in step 5, and ModelScan did not in
> step 6. Admission and the `verify` init container refuse a model whether or
> not a scan passed.

> **In production:** Keep the privileged GPU stack in its own namespace, as
> [12.02](02-gpus-and-accelerators.md) explains, so the serving namespace can
> stay at `restricted`.

## Quick Reference

Secure forms only. `$work` is the lab's scratch directory.

### Sandboxed scan commands

Each scan runs with no network, a read-only root, all capabilities dropped and
a non-root user.

```bash
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab modelscan -p /art/clean.pkl 2>&1 | tail -3; echo "exit=${PIPESTATUS[0]}"
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab modelscan -p /art/hostile-exec.pkl 2>&1 | grep -E 'Total Issues:|CRITICAL: |Description'; echo "exit=${PIPESTATUS[0]}"
for f in clean hostile-exec hostile-timeit; do docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" p12-09-tools:lab picklescan -p /art/$f.pkl 2>&1 | grep -E 'FOUND|Infected files'; echo "$f exit=${PIPESTATUS[0]}"; done
```

### Convert to safetensors

```bash
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/art:/art:ro" -v "$work/out:/out" p12-09-tools:lab python -I /art/.convert.py
```

### Sign and verify with a key

```bash
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/keys:/keys:ro" -v "$work/model:/model:ro" -v "$work/out:/out" p12-09-tools:lab model_signing sign key /model --private_key /keys/key.priv --signature /out/model.sig; echo "exit=$?"
docker run --rm --network none --read-only --cap-drop ALL --user 65532:65532 -v "$work/keys:/keys:ro" -v "$work/model:/model:ro" -v "$work/out:/out:ro" p12-09-tools:lab model_signing verify key /model --signature /out/model.sig --public_key /keys/pub.pem; echo "exit=$?"
```

### Pin the source

The lab's admission rule refuses a source outside `hf://HuggingFaceTB/`, and a
branch such as `@main`. This fragment goes under a Pod's `metadata:`.

```yaml
metadata:
  annotations:
    models.example/source: "hf://HuggingFaceTB/SmolLM2-135M-Instruct@12fd25f77366fa6b3b4b768ec3050bf629380bac"
```

### Serving Pod fragment

This fragment carries the baseline. It has no `kind:` line, and the `<...>`
values are yours to fill in. The init container is the one in your own tools
image, so it carries that image's tag. The API key, the probes and the cache
paths are in the full Pod in step 14.

```yaml
metadata:
  annotations:
    models.example/source: "hf://HuggingFaceTB/SmolLM2-135M-Instruct@12fd25f77366fa6b3b4b768ec3050bf629380bac"
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  initContainers:
    - name: verify
      image: <tools-image>
      command: ["model_signing", "verify", "key", "/models/<dir>", "--signature", "/models/model.sig", "--public_key", "/keys/pub.pem"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: <cpu>, memory: <memory>}
        limits: {memory: <memory>}
      volumeMounts:
        - name: models
          mountPath: /models
          readOnly: true
        - name: keys
          mountPath: /keys
          readOnly: true
        - name: tmp
          mountPath: /tmp
  containers:
    - name: vllm
      image: <vllm-image>@sha256:<digest>   # tag in a comment: <tag>
      args: ["/models/<dir>", "--max-model-len", "<n>"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: <cpu>, memory: <memory>}
        limits: {memory: <memory>}
      volumeMounts:
        - name: models
          mountPath: /models
          readOnly: true
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: models
      persistentVolumeClaim:
        claimName: <model-claim>
    - name: keys
      configMap:
        name: <public-key-configmap>
    - name: tmp
      emptyDir: {}
```

### Gateway directives

These go in the gateway's `http` block. Each tenant gets its own counter, and a
request past the burst gets 429.

```nginx
map $http_authorization $tenant {
  default "";
  # one line per tenant key, "Bearer <key>" to a tenant name
}
limit_req_zone $tenant zone=tenants:<size> rate=<rate>;
limit_req_status 429;

location ~ ^/v1/(completions|chat/completions|models)$ {
  if ($tenant = "") { return 401; }
  limit_req zone=tenants burst=<n> nodelay;
  proxy_pass http://<vllm-service>:<port>;
}
```

### Checklist

- Pin each model source to a commit, and refuse `@main`.
- Mirror models privately, pull at build time, and set `HF_HUB_OFFLINE=1`.
- Sign in CI, and verify in an init container before the server starts.
- Use safetensors, and scan any pickle in a sandbox as a filter only.
- Serve with `--api-key`, and admit only the gateway with a NetworkPolicy.
- Cap body size and rate per tenant at the gateway, and the context length in
  vLLM.
- Deny egress by default, and allow the model host through a gateway only.
- Keep the GPU stack in its own namespace, and re-probe routes after upgrades.

## Test your understanding

1. ModelScan passed `hostile-timeit.pkl`. What is wrong, and what next?

    <details>
    <summary>Answer</summary>

    ModelScan does not flag `timeit.timeit`, so it reported no issues with exit 0.
    Loading the file still runs the call. Do not load it. Quarantine it and run
    picklescan, which flags `timeit timeit` with exit 1. Fail the build when
    either scanner flags a file. The signature gate refuses it too, since an
    unsigned pickle has no valid signature.

    </details>

2. Why does `verify` fail on an extra file, and why is that wanted?

    <details>
    <summary>Answer</summary>

    The signature lists the files it covers. An extra file such as `extra.bin`
    changes the set, and the lab's verify exited 1 with "Extra files found in
    model". That is wanted. A file added beside the weights can change what a
    loader picks up, so the signature covers the directory, not only the names
    in it.

    </details>

3. The admission rule accepts a Pod whose annotation names the right commit,
   but the weights differ. What catches it?

    <details>
    <summary>Answer</summary>

    The admission rule reads the annotation and image string, not the weights. The
    `verify` init container catches it. It runs `model_signing verify` against the
    public key before the server starts, and the Pod with the tampered copy stayed
    in `PodInitializing` with `verify` exited 1.

    </details>

4. `--api-key` is set, but `/metrics` still answers. Why, and where is the fix?

    <details>
    <summary>Answer</summary>

    The vLLM security guide says `--api-key` covers only the `/v1`, `/v2`,
    `/inference` and `/cohere` prefixes. `/metrics` is outside them, and the lab
    got 200 for it with no key. The fix sits outside vLLM's flags. The gateway
    allows only the routes you expose, which made `/metrics` return 404, and a
    NetworkPolicy admits only the gateway to the vLLM port.

    </details>

5. Tenant B gets 429 and tenant A does not. Which directive decides, and what
   changes if the zone keyed on client address?

    <details>
    <summary>Answer</summary>

    The `limit_req_zone` key picks the counter, and `limit_req` with `burst` and
    `nodelay` sets how excess requests are handled. A per-tenant zone keys on
    `$tenant`. If the zone keyed on client address, tenants behind one address
    would share a counter, so one tenant's burst could throttle another. A tenant
    spreading traffic over addresses could also dodge its own limit.

    </details>

6. The egress gateway refuses exfiltration and allows `llm-api`. Why can it not
   protect an HTTPS API as written, and what would?

    <details>
    <summary>Answer</summary>

    The gateway forwards plain HTTP by host name and does not handle CONNECT. An
    HTTPS API travels inside TLS, so the gateway cannot read its host or path. For
    HTTPS, use an egress proxy that supports CONNECT and allows by host name, or
    DNS-based FQDN policy in the CNI, such as Cilium's, which is cited and not run.

    </details>

7. Which OWASP items does the platform own, and which does it not?

    <details>
    <summary>Answer</summary>

    The platform owns most of LLM03 Supply Chain: signing, verification at load,
    admission and scanning. It owns the gateway side of LLM10 Unbounded
    Consumption: rate limits and body caps, with the context length set in vLLM.
    Output-token caps and spend budgets were not run here.
    [12.18](18-releasing-and-metering-an-llm-service.md) runs the caps. It owns
    part of LLM02: request logging stays off, and step 19 found the canary in no
    log line. It does not own LLM01 Prompt Injection, LLM05 Improper Output
    Handling, LLM06 Excessive Agency or LLM07 System Prompt Leakage. Those belong
    to the application and to [12.10](10-securing-agents-and-mcp-servers.md).

    </details>

## Further reading

- OWASP, [LLM02:2025 Sensitive Information
  Disclosure](https://genai.owasp.org/llmrisk/llm022025-sensitive-information-disclosure/).
- OWASP, [LLM03:2025 Supply
  Chain](https://genai.owasp.org/llmrisk/llm032025-supply-chain/).
- OWASP, [LLM10:2025 Unbounded
  Consumption](https://genai.owasp.org/llmrisk/llm102025-unbounded-consumption/).
- vLLM, [security guide](https://docs.vllm.ai/en/latest/usage/security/).
- ProtectAI, [ModelScan](https://github.com/protectai/modelscan), and
  [picklescan 1.0.5 on PyPI](https://pypi.org/project/picklescan/1.0.5/).
- Sigstore,
  [model-transparency](https://github.com/sigstore/model-transparency), and
  the OpenSSF [model signing
  spec](https://github.com/ossf/model-signing-spec).
- CycloneDX, [ML-BOM capability page](https://cyclonedx.org/capabilities/mlbom/)
  and the [1.6 JSON reference](https://cyclonedx.org/docs/1.6/json/).
- Hugging Face, [pickle
  scanning](https://huggingface.co/docs/hub/security-pickle) and the
  [safetensors README](https://github.com/huggingface/safetensors).
- Kubernetes,
  [ValidatingAdmissionPolicy](https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/).
- nginx, [limit_req
  module](https://nginx.org/en/docs/http/ngx_http_limit_req_module.html).
- Rosso et al., _Production Kubernetes_, ch.12 "Multitenancy", for tenant
  isolation at the namespace and cluster level, since vLLM does not isolate
  tenants inside one process.
