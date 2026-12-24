# The Bookstore application

A small but realistic e-commerce system. The source and Dockerfiles are real
and the images actually build: see
[`examples/bookstore/app/`](examples/bookstore/app/README.md). It is kept
intentionally tiny so the focus stays on Kubernetes, not app code.

| Service | Type | Role |
|---|---|---|
| `storefront` | Stateless web UI (nginx static) | Browser UI calling catalog/orders |
| `catalog` | Stateless Go REST API | Book listing; reads Postgres, caches in Redis |
| `orders` | Stateless Go REST API | Place orders; writes Postgres, publishes to RabbitMQ |
| `payments-worker` | Go background consumer | Consumes RabbitMQ, processes payments |
| `postgres` | Stateful DB | Upstream `postgres` image |
| `redis` | Cache | Upstream `redis` image |
| `rabbitmq` | Message queue | Upstream `rabbitmq` image |

## Target architecture

```mermaid
flowchart TB
    user([User / Browser])

    subgraph cluster["Kubernetes cluster"]
        subgraph edge["Edge"]
            ing["Ingress / Gateway<br/>(TLS termination)"]
        end

        subgraph app["Bookstore namespace"]
            sf["storefront<br/>(nginx, Deployment)"]
            cat["catalog<br/>(Go API, Deployment + HPA)"]
            ord["orders<br/>(Go API, Deployment)"]
            pw["payments-worker<br/>(Go consumer, Deployment/KEDA)"]
        end

        subgraph data["Stateful backends"]
            pg[("postgres<br/>StatefulSet + PVC")]
            rd[("redis<br/>cache")]
            mq[["rabbitmq<br/>queue"]]
        end
    end

    user -->|HTTPS| ing
    ing -->|/| sf
    ing -->|/api/books| cat
    ing -->|/api/orders| ord
    cat -->|read| pg
    cat -->|cache| rd
    ord -->|write| pg
    ord -->|publish order event| mq
    mq -->|consume| pw
```

## How the app evolves (the narrative)

1. `catalog` as a single bare **Pod** (Part 01).
2. `catalog` + `storefront` as **Deployments**; **Services** wire them.
3. Config & DB credentials externalized to **ConfigMap/Secret**.
4. **Postgres** as a **StatefulSet** with persistent storage; schema applied by
   a migration **Job**.
5. `redis` cache and `rabbitmq` + `orders` + `payments-worker` added (async path).
6. **Ingress/Gateway** with TLS exposes storefront + APIs.
7. **Scheduling, autoscaling, observability, security** progressively applied.
8. **Packaged** (Helm + Kustomize overlays) and **delivered via Argo CD** with
   a canary rollout.
9. **Capstone:** the full system stood up from zero with GitOps, observed,
   autoscaled, hardened, with a DR runbook.

The manifests for each stage are listed under
[Example app and manifests](contents.md#example-app-and-manifests).
