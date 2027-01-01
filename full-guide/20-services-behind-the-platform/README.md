# Part 20: Services behind the platform

Read this Part any time after [Part 06][part06].
[Chapter 12.26](../12-kubernetes-for-machine-learning/26-an-llm-gateway-in-go.md)
and the controllers after it build on 20.01. The number only says it was added
last.

Parts 00 to 19 run services. This Part writes them, queries them, speeds them
up and reviews them. It is for you if you are a platform or backend engineer
who owns Go code that runs on the cluster. A probe, a resource limit and a
retry policy can only do so much for a program that has no deadlines, holds
its database connections too long or loses an update. The fix for those is in
the code and in the queries.

## What this Part does not own

It links to the chapters that already cover these, and does not repeat them.

- Go basics for controllers: [chapter 11.02][ch1102].
- Retries and deadlines between services: [chapter 02.08][ch0208].
- The transactional outbox: [chapter 13.06][ch1306].
- Locks and online schema change: [chapter 15.07][ch1507].
- Running PostgreSQL: [chapter 08.07][ch0807].
- Attacks on an API: [chapter 18.07][ch1807].
- Secure code review gates: [chapter 18.06][ch1806].
- Collecting profiles: [chapter 06.03][ch0603].
- Load tests: [chapter 06.06][ch0606].

## Chapter plan

Each line gives the number, the title and what the chapter is for. The
chapters are numbered in reading order.

- **[20.01 A Go service that survives production: deadlines, pools, load
  limits, shutdown and its own traces][ch2001].** What a
  service does when its dependencies are slow, when it has more work than it
  can take and when it is told to stop.
- **[20.02 Writes that stay correct: API contracts, idempotency keys,
  isolation and lost updates][ch2002].** What keeps data right when a request
  is sent twice or two writers meet.
- **[20.03 PostgreSQL for the person who writes the queries: plans, indexes,
  statistics and vacuum][ch2003].** Why a query is slow, and what to change in
  the query and in the schema.
- **[20.04 A streaming service with gRPC and client certificates][ch2004].** A
  service that streams to its clients and knows from their certificates who
  they are.
- **[20.05 Make it faster and prove it][ch2005].** Finding where the time
  goes, and showing with a repeatable measurement that a change helped.
- **[20.06 Changing and reviewing code you did not write][ch2006].** Reading
  an unfamiliar program, changing it safely and finding the faults in a
  change, whether a person or an agent wrote it.
- **[20.07 Running a message pipeline from the consumer side][ch2007].** What
  the owner of a consumer handles when messages back up or cannot be
  processed.
- **[20.08 A process that takes days: durable workflows with
  Temporal][ch2008].** An order that survives crashes, waits for hours, undoes
  its steps and gets new code while old runs are open.

## The rules for this Part

The security rules of the rest of the guide apply unchanged. These are added
for every chapter.

- **No chapter is written before its lab has run**, and every command in it
  is pasted from a terminal that executed it.
- **Start from code that is broken.** The lab shows the fault, you fix it,
  and the same measurement runs again.
- **Write down a prediction** before each measured step. A wrong guess stays
  on the page.
- **Every program has tests**, runs with the race detector and is small
  enough to read in one sitting.
- **Each chapter ends with "Rebuild it":** a one-page brief with acceptance
  checks and no steps, for building the core again from an empty directory.

## How the labs run

The code for a chapter is one small Go module under
`full-guide/examples/services/<name>/`, unless the chapter extends an earlier
module. Each module sits in the tree beside its chapter. The original Bookstore
services stay as they are, because other chapters quote them.

Each chapter names the tools and versions its lab ran, taken from the
terminal that ran them. A lab that needs a cluster uses kind on your own
machine, keeps the Pod Security `restricted` default of
[`cluster-restricted-default.yaml`][kind-config] and says how to clean up. Run
the labs only on clusters and databases you own, because they break the
programs they run on purpose.

[part06]: ../06-production-readiness/01-observability-metrics.md
[ch0208]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md
[ch0603]: ../06-production-readiness/03-tracing.md
[ch0606]: ../06-production-readiness/06-capacity-and-cost.md
[ch0807]: ../08-day-2-operations/07-database-recovery-with-cloudnativepg.md
[ch2001]: 01-a-go-service-that-survives-production.md
[ch1102]: ../11-advanced-production-patterns/02-operator-development.md
[ch1306]: ../13-grand-capstone-bookstore-platform/06-payments-and-event-sourcing.md
[ch1507]: ../15-day-to-day-production-ops/07-rollback-playbook.md
[ch1806]: ../18-devsecops-practice/06-application-security-for-platform-engineers.md
[ch1807]: ../18-devsecops-practice/07-api-security-and-dast.md
[ch2002]: 02-writes-that-stay-correct.md
[ch2003]: 03-postgresql-for-the-person-who-writes-the-queries.md
[ch2004]: 04-a-streaming-service-with-grpc-and-client-certificates.md
[ch2005]: 05-make-it-faster-and-prove-it.md
[ch2006]: 06-changing-and-reviewing-code-you-did-not-write.md
[ch2007]: 07-running-a-message-pipeline-from-the-consumer-side.md
[ch2008]: 08-a-process-that-takes-days.md
[kind-config]: ../examples/security-lab/kind/cluster-restricted-default.yaml
