# infra-repo

The example infrastructure repository of chapter 10.13. It manages objects in
a kind cluster, so it needs no cloud account.

- `bootstrap/`: what the cluster owner applies once per environment: the
  namespaces, a default-deny NetworkPolicy in each, and the plan and apply
  identities with their Roles.
- `modules/app/`: a ConfigMap, a Secret and a volume claim.
- `envs/dev/`, `envs/prod/`: one root and one state each, with a committed
  provider lock file.
- `rebuild/`: the apply wrapper to write, its acceptance checks and an encoded
  answer.

`examples/security-lab/labs/10-13.sh` runs the whole flow and its failures.
