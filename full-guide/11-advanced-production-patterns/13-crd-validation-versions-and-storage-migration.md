# 13: A CRD API that lasts: validation, versions and storage migration

> A CRD is an API other teams build on. This chapter keeps its objects valid
> as the rules tighten, and moves them to a new version without leaving any
> object unreadable.

**Estimated time:** ~45 min read · ~25 min hands-on (the script takes about
4 minutes on a runner)

**Lab tier:** A (kind). Run the lab only against a cluster you own.

**Prerequisites:** [11.02](02-operator-development.md): the BookstoreTenant
CRD, its conversion webhook and the `StorageVersionMigration` clause this
chapter runs · [00.06](../00-foundations/06-declarative-api-model.md): spec and
status, list types, server-side apply · [11.01](01-admission-webhooks.md): when
a webhook is still the answer ·
[05.07](../05-security/07-admission-control-and-policy-as-code.md): the same
CEL in ValidatingAdmissionPolicy ·
[08.05](../08-day-2-operations/05-operators-and-crds.md): consuming other
people's CRDs

**You'll know after this:**

- write CEL rules in a CRD schema with a `message`, a `reason` and a
  `fieldPath`, and say what the cost budget refuses
- make a field immutable with a transition rule, and say when a transition
  rule does not run
- tighten a schema under live objects, and predict which updates ratchet
- add a version with conversion `None`, flip the storage version and read
  `status.storedVersions`
- run a StorageVersionMigration and check the objects, not only the status
- remove a served version without making any object unreadable

<!-- tags: platform-engineering, crds, cel, validation, api-versioning, storage-version-migration, olm, day-2 -->

## Why this exists

[11.02](02-operator-development.md) built the BookstoreTenant type. It
is a CustomResourceDefinition (CRD), and other teams write objects of that
kind to ask for what they need. Once teams depend on it, the type has two
jobs it did not have before: keep every stored object valid, and change
without breaking the objects that already exist. The schema markers and
server-side apply that write the type are taught in
[00.06](../00-foundations/06-declarative-api-model.md) and in 11.02. This
chapter uses them and does not repeat them.

The chapter has three parts. The concept sections come first: validation and
API design, then versions and storage. The hands-on is one scripted lab on a
kind cluster, in twelve steps. It ends with what the lab did not run, how it
works under the hood, production notes, a quick reference and questions.

Three failures are common, and this chapter prevents each one:

- **A bad object nobody refuses.** A value of the wrong shape, or one that
  breaks a rule the team meant to keep, is stored. A controller reads it and
  acts on it.
- **A stricter rule that locks out updates.** A new rule makes existing
  objects invalid. Then even an unrelated edit to one of them is refused.
- **A version removed under live data.** A version is dropped from the CRD
  while objects are still stored at it. Those objects can no longer be read.

## Mental model

Four facts carry the rest of the chapter.

- **The apiserver does the checks.** Schema validation, CEL rules and
  ratcheting all run inside the API server. None of them needs a webhook to
  be reachable. A CEL rule sees one object at a time. It cannot compare that
  object with another one. CEL rules have been stable since Kubernetes v1.29.
  Source: the [CRD reference][crd].
- **Storage holds one version per object.** etcd keeps each object at the
  version it was last written at, which is the storage version at that
  moment. A request in another version is converted on the way in
  or out. With `conversion.strategy: None`, which is the default, only the
  `apiVersion` changes, so a change that needs logic needs a conversion
  webhook. Source: the [versioning guide][versioning].
- **`storedVersions` is the record.** Each time a version is marked as the
  storage version, the API server adds it to `status.storedVersions`. Some
  objects may still be stored at any version in that list. A version cannot
  leave the CRD while it is listed. Removing an entry is a separate step, done
  after the objects are rewritten. Do not read a trimmed list as proof that
  they were: in the lab it was trimmed while a migration ended `Failed`, which
  is a known 1.37.x bug, fixed in v1.38.0 ([#143102][svm-issue]). Source: the
  [versioning guide][versioning].
- **A migration rewrites.** An update rewrites an object at the current
  storage version, and that is the only way an object changes version. To
  rewrite every object at once, run a StorageVersionMigration. The API
  reached GA in Kubernetes v1.37. Source: the [v1.37 blog post][blog].

## Threats and controls

The threats here belong to the CRD API itself. Each row is a way a team can
break its own API, and each names the control this chapter teaches.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| An unvalidated spec reaches a controller (step 2) | Schema and CEL rules refuse the object at the API server, with a message, a reason and a field path | [CRD validation rules][crd] |
| An immutable field changes after the controller acted (step 3) | A transition rule with `oldSelf`, which runs only on updates where the old and the new value both exist | [Transition rules][crd] |
| A rule so costly it slows every write (step 4) | The server prices each rule when the CRD is written and refuses one over budget. Bounded lengths keep the price down | [CEL cost estimation][crd] |
| A tightened rule locks out old objects (step 6) | Ratcheting: an invalid part that the update leaves alone is accepted. A new object, or a broken field changed to another broken value, is refused | [Validation ratcheting][crd] and [KEP-4008][ratchet-kep] |
| A user writes `status` (step 5) | The status subresource. Writes to `.status` through the main resource are ignored, and RBAC can limit `/status` to the controller, as [00.06][lk-status] explains | [Status subresource][crd] |
| Objects become unreadable after a version is dropped (steps 8, 9 and 11) | Flip the storage version, migrate every object, check `storedVersions`, and only then remove the old version | [Versioning][versioning] and [storage version migration][svm] |
| A webhook outage is a validation bypass or a single point of failure | CEL rules need no webhook, so they run in the API server with no extra service to fail. A webhook stays for logic CEL cannot express | [Admission webhooks](01-admission-webhooks.md) |

## Diagrams

### Diagram A, one request through a CRD (Mermaid)

```mermaid
flowchart TD
  A["Request at the request version"] --> B["Decode"]
  B --> C["Defaults for the request version"]
  C --> D["Mutating admission webhooks"]
  D --> E["Defaults again, after the webhooks"]
  E --> F["Validate: schema, CEL rules, ratcheting"]
  F --> G["Convert to the storage version"]
  G --> H[("etcd, each object at the version it was written at")]
  H --> I["Read: defaults of the version the object is stored at"]
  I --> J["Convert to the request version"]
  J --> K["Response"]
```

Defaults are applied in three places: to the request object, on read from
etcd, and after the mutating webhooks. A default that is applied on read is
not written back to etcd. It is saved only when an update persists the
object. Source: the [CRD reference][crd]. The docs state the places for
defaults. The positions of the validate and convert boxes are drawn from how
the API server handles a request, and the lab does not measure them.

The upstream page says storage version defaults. In the lab, an object still
stored at `v1alpha1` did not get `v1beta1`'s default when read through
`v1beta1` (step 7), so read it as the version the object was written at.

### Diagram B, the life of a CRD version (ASCII)

```
 1. Start: v1alpha1 is served and is the storage version
    served:         v1alpha1
    storage:        v1alpha1
    storedVersions: [v1alpha1]
    objects:        all at v1alpha1

 2. Add v1beta1, then flip the storage version to v1beta1
    served:         v1alpha1, v1beta1
    storage:        v1beta1
    storedVersions: [v1alpha1, v1beta1]
    objects:        old objects stay at v1alpha1, new ones go to v1beta1

 3. Run a StorageVersionMigration
    served:         v1alpha1, v1beta1
    storage:        v1beta1
    storedVersions: [v1beta1]
    objects:        all rewritten at v1beta1

 4. Stop serving v1alpha1 (served: false)
    served:         v1beta1
    storage:        v1beta1
    storedVersions: [v1beta1]

 5. Remove v1alpha1 from spec.versions
    served:         v1beta1
    storage:        v1beta1
    storedVersions: [v1beta1]
```

Between steps 2 and 3, objects written before the flip are still stored at
v1alpha1. Step 4 can be undone: `served: true` brings v1alpha1 back for
clients that still use it. Step 5 is refused while v1alpha1 is still listed
in `storedVersions`. Source for the sequence: the
[versioning guide][versioning].

## Validation in the schema

A custom resource is checked in layers. The OpenAPI schema runs first and
checks shape, type and range. CEL rules in `x-kubernetes-validations` come
next and check what a schema cannot say about one object. A check that
needs another object, an outside lookup or a change to the object belongs
in a webhook. That split is covered in
[11.01](01-admission-webhooks.md), and the last part of this section
returns to it.

The lab creates a CRD with the same kind of fields as the `BookstoreTenant`
from [11.02](02-operator-development.md): a name pattern, a replica count and
a tier. It is a namespaced stand-in in another group, `lab.p11-13.example`.
The 11.02 type is cluster-scoped, and its change from `size` to `tier` is
the kind that needs a conversion webhook, which this lab does not run. The
operator is not part of it. The reader applies the CRD in lab
step 1. The rules in this section are the ones that CRD needs.

Each part below names the rule it teaches and the lab step that shows it.
The lab steps are forward references. Read this section first, then run
the steps in order.

### OpenAPI constraints first

Start with what a schema can state on its own. The fields that matter most
here are `type`, `enum`, `pattern`, `minimum`, `maximum` and `default`. A
schema constraint names the field that broke it, so the error is easy to
read and easy to fix.

For the lab CRD, the schema constrains three fields under `spec`:

- `tenantName` has a `pattern` that starts with a lowercase letter and
  then takes lowercase letters, digits and hyphens. It is at most 40
  characters long.
- `replicas` is an integer from 0 to 5, and it defaults to 1 when the
  user leaves it out.
- `tier` is an `enum` of `small`, `medium` and `large`.

The fragment below is the `spec` part of the schema, cut down to these three
fields. It is not a manifest. The lab applies the complete CRD in step 1.

```yaml
# Fragment: the schema under openAPIV3Schema.properties.spec.
# Not a manifest. The lab applies the full CRD in step 1.
type: object
properties:
  tenantName:
    type: string
    maxLength: 40
    pattern: '^[a-z][a-z0-9-]*$'
  replicas:
    type: integer
    minimum: 0
    maximum: 5
    default: 1
  tier:
    type: string
    enum: ["small", "medium", "large"]
```

The `maxLength: 40` on `tenantName` is there for the cost budget, covered
below. A rule is priced at the largest value the schema allows, so a bounded
field costs less to read than an unbounded one.

Schema errors and rule errors do not arrive together. When the schema check
fails, the server skips the CEL rules for that object and says so. The lab
recorded the message in step 2, at evidence lines 196 to 199 of the
[transcript][evidence]:

<!-- gate: output -->
```text
# ...
* <nil>: Invalid value: null: some validation rules were not checked because the object was invalid; correct the existing errors to complete validation
```

Read that as an order of work. Fix the schema errors first. The CEL rule
errors appear only after the object passes the schema.

### CEL rules: self, messages, reason and fieldPath

A CEL rule sits in the schema node it guards. Its `rule` is an expression
over `self`, which is the value at that node. CEL rules have been stable
since Kubernetes 1.29. The upstream page states the limit that matters
most: "no cross-object or stateful validation rules are supported". A
rule sees the current object and nothing else. It cannot read another
resource, count objects in the cluster or remember a value from an earlier
request.

Each rule can also carry four fields that shape the error a user sees.

- `message` is a fixed string. The server returns it when the rule fails.
- `messageExpression` is a CEL expression that builds the message from the
  object. Use it when the text should name the value that broke the rule.
  It costs budget like any other expression, as the cost section shows.
- `reason` sets the kind of refusal. The values are `FieldValueInvalid`,
  `FieldValueForbidden`, `FieldValueRequired` and `FieldValueDuplicate`.
  The default is `FieldValueInvalid`. The HTTP status follows the reason
  of the first rule that fails, so order the rules with that in mind.
- `fieldPath` names the field the error points at. It is a relative JSON
  path from the rule's own location. It must name a field that exists in
  the schema, and it cannot index an array by number. A path that does not
  exist, or one that uses `[0]`, is a mistake in the CRD itself.

The CRD is checked when it is written. Each rule is compiled at that time,
and a rule that does not compile fails the CRD write. A typo in a rule
shows up at `kubectl apply` for the CRD, not on the first object someone
creates. The lab shows that refusal in step 2.

Compiling a rule is not the same as passing it. A rule that compiles can
still refuse every object. That is why the lab tries bad objects in step 2.
Each refusal in that step carries the rule's message and the field path
it points at, so you can check both before you rely on them.

Keep one rule to one concern. A rule that guards two things fails with one
message for two problems. Two small rules, each with its own `message` and
`fieldPath`, tell the user which field to fix.

### Transition rules and immutable fields

A transition rule is a rule that names `oldSelf`. It compares the value
stored before the update with the value being written, so it can say that
a field may not change. Its rules are narrower than an ordinary rule, and
the upstream page lists them. A transition rule applies only in these cases:

- on an update, where both an old value and a new value exist;
- never on create, because there is no old value;
- not when an optional field is being set or unset, because one side is
  missing;
- only on a correlatable schema. An array's parent must be a list with
  `x-kubernetes-list-type: map`, so each item can be matched to its old
  copy.

The usual form for a field that must not change is `self.foo ==
oldSelf.foo`, written on the parent node. The lab writes the rule on the
field itself, where it reads `self == oldSelf`, on `tenantName`. Step 3 tries
a change to `tenantName` first, and the refusal is deliberate. Then it
changes `replicas`, which the rule does not guard, and that change goes
through.

Two cases need care. The first is an optional field. A plain transition
rule does nothing when the field is set or unset, so it cannot stop a user
from adding an immutable field later on. `optionalOldSelf` covers that
case. It has been stable since 1.33 and first available in 1.28. With it,
the rule always evaluates, and `oldSelf` becomes an optional value that the
rule must handle. The upstream page gives a second way to catch a field
that is added or removed: put a transition rule on the parent node. Check the
upstream page for the exact CEL form before you use either.

The second is ratcheting. A transition rule never ratchets, so it is
checked on every update that reaches its node, even for an object created
before the rule existed. Ratcheting is explained
in its own part below.

### The cost budget

The API server estimates the cost of each rule when the CRD is written. It
rejects a rule whose estimate is too high. A CRD also has a total budget
for all of its rules together. At run time, the CEL interpreter halts a
rule that runs too many instructions. The three checks answer different
questions: is the rule too expensive to store, is the whole schema too
expensive, and is this one run too long.

The estimate assumes the worst case when a limit is missing. A string with
no `maxLength`, an array with no `maxItems` or an object with no
`maxProperties` can be as long as the server allows, so a rule that reads
it is priced at that size. Bound every field that a rule iterates or
measures. The upstream guidance names three limits to set:

- `maxItems` on an array that a rule loops over;
- `maxProperties` on an object that a rule counts or walks;
- `maxLength` on a string that a rule reads or joins.

Lab step 4 runs the cost check as a server dry run, with
`kubectl apply --dry-run=server`. The dry run creates nothing. Its
deliberate part is a rule that is cheap, with a message that is not.

On the 1.37.0 kind node, a `messageExpression` that called `string()` on an
integer field overran the budget. The server refused the CRD at dry run with
the message "estimated messageExpression cost exceeds budget by factor of
more than 100x" (evidence lines 239 to 245). The lab CRD's own message
expression concatenates `tenantName`, a string with `maxLength: 40`, and the
server accepted it in step 1. This is what the lab recorded on that version.
It is not an upstream rule, and the exact limit can change between releases.
Test each message expression at dry run, and keep the expression to fields
that have limits.

### Ratcheting

Validation ratcheting lets an update succeed when the object was already
invalid, provided the update did not change the invalid part. It became
stable in Kubernetes 1.33. It was alpha in 1.28 and beta in 1.30, behind
the `CRDValidationRatcheting` feature gate. The design is in
[KEP-4008][ratchet-kep], and the behaviour is in the upstream
[CRD page][crd].

Ratcheting is a way to tighten a schema without breaking objects that
already exist. It is not a way to keep a broken object forever. The
objects still need fixing, and the update that touches the broken part
will be checked in full.

Some changes are not ratcheted. Each one is checked on every update, even
when the object already breaks it:

- `allOf`, `oneOf`, `anyOf`, `not`, and everything under them;
- changes to `x-kubernetes-list-type` or `x-kubernetes-list-map-keys`;
- changes to the list of `required` fields;
- adding, removing or renaming properties;
- removing `additionalProperties`;
- built-in `metadata` validation.

CEL rules ratchet only when they do not use `oldSelf`. A transition rule
never ratchets. So a CEL rule without `oldSelf` can be waived for an
existing object, and a transition rule cannot be waived.

The upstream page says a rule is ratcheted "if their values are unchanged".
The value is the one at the node the rule sits on. A rule written on a parent
node, such as `spec`, sees a changed value whenever any field under it
changes, so it is checked again. A rule on the leaf field it guards is
checked again only when that field changes. That is a reading of the sentence.
It is not in the lab recording, and the lab puts its rules on leaf fields. A
check of the reading on a local 1.37.0 kind node while this chapter was being
edited agreed with it: an update to a sibling field was refused by a new rule
on `spec`, and an update that touched no field under `spec` passed with a
warning. To keep a new rule from locking out unrelated edits, write it on
the field it guards.

Lab step 6 tightens the schema under an object that already breaks it.
On 1.37.0 the recording shows four results, at evidence lines 265 to 313:

- a pattern violation that was already there passes silently on an
  unrelated update;
- a CEL rule violation that was already there passes with a `Warning:` line;
- changing the broken field to another invalid value is refused;
- a new object with the same values is refused.

The second and fourth results are the ones to plan around. A warning is easy
to miss in a pipeline log. A new object gets no ratchet, so a new resource
must pass the full schema from the first write.

## API design rules for a platform CRD

The rules here decide what a CRD looks like before anyone writes a
controller for it. They are the cheapest place to get the API right. A
field renamed in a shipped CRD is a version change, and the versioning
steps in this chapter are the cost of getting it wrong.

### Spec, status and conditions

The [API conventions][api-conv] give the shape of an object. `spec` is the
desired state, and its names are declarative. A name says what is wanted, such
as `replicas`, not the action to take, such as `scaleUp`. `status` is the
observed state. A controller writes it, and a user reads it.

Conditions are the usual way to report observed state. Each condition
carries these fields:

- `type`, the name of the thing the condition reports on;
- `status`, which is `True`, `False` or `Unknown`;
- `observedGeneration`, which ties the condition to the spec it was
  computed from;
- `lastTransitionTime`, which records when `status` last changed;
- `reason`, which is required, and gives a short cause a program can match;
- `message`, a human sentence with the detail.

The conventions do not recommend a polarity as a rule. A condition can be
written as `Ready=True` or as `Degraded=True`. Pick one polarity for each
condition type, write it in the field's description, and keep it. Mixing
the two for the same kind of fact makes every consumer read the status
twice.

Conditions are a list, and a list needs a merge key. Declare the list as
`x-kubernetes-list-type: map` with `type` as the key, so a controller can
update one condition without rewriting the others. The lab's step 5 writes
the list. The reasoning is in [00.06][lk-declarative], under
"List types and merge keys".

Make `status` a subresource. The upstream page says PUT and PATCH on the
custom resource ignore changes to `.status`, and a PUT to `/status` ignores
everything except `.status`. That keeps users and controllers out of each
other's fields. Lab step 5 also tries a condition `status` outside `True`,
`False` and `Unknown`, and the refusal is deliberate.

### Defaults

A default is a convenience for an optional field. The conventions set two
limits. A default goes only on an optional field. A default must never
override a value the user set. In the lab, `replicas` defaults to 1 when
the user omits it, and a value the user sets stays as set.

Two behaviours surprise people. The first is where defaults apply. The
upstream page says the server applies defaults to the request, when it
reads an object from etcd, and after mutating admission webhooks run. A
default applied on read is not written back to etcd until an update
persists it. A stored object can therefore carry a default that the store
does not hold yet.

The second is defaults across versions. The lab added a default in
v1beta1 for `costCenter`. An object stored at v1alpha1 and read as
v1beta1 did not get the default, which steps 7 and 9 of the lab show. After
the migration, the stored object held
`"costCenter":"unassigned"`. This is lab evidence, not an upstream claim.
Treat a default added in a new version as something a migration must
write down, not as something every reader will see.

### Immutable fields

A field that must not change after create is a transition rule. The rule
compares the old value with the new one, as covered above. For `tenantName`
the rule is `self == oldSelf` on the field, with a `message` that tells the
user the field is fixed. The lab leaves `reason` at its default, so the
refusal reads `Invalid value`. Set `reason: FieldValueForbidden` to have it
read `Forbidden`.

Keep two cautions in mind. The rule runs on update only. It cannot stop a
wrong value on create, so the create path needs a schema constraint or a
webhook for that. The second caution is about existing objects. Transition
rules never ratchet, so a rule you add later applies to every update that
changes the field, including on objects created before the rule existed.

Use a transition rule only for a field that a later change would really
break. Each transition rule is one more check on every update that touches
its field, so a short list of them is easier to reason about than a long
one.

### CEL in the schema or a webhook

Put a check in CEL when it is about one object. The rule runs inside the
API server, so there is no server of your own to keep up, and it is priced
by the cost budget above. The schema and the rule together answer every
question about a single object's contents.

Use a webhook when the check needs more than the object. A webhook is the
right tool for a cross-object check, a lookup against an outside system or
a mutation that writes a value into the object. The webhook itself carries
the operational cost: it has to run, answer in time and be upgraded with
the rest of the platform. [Chapter 11.01](01-admission-webhooks.md) covers
how a webhook is built and run. The policy engines that sit on admission
are covered in [05.07][lk-security].

A reader of a platform CRD should be able to tell which kind of check is in
play. A rule in the schema is visible in the CRD. A check in a webhook is
visible only in the webhook's configuration and code. Name the webhook in
the CRD's description when one is present.

### What does not belong in a CRD

A custom resource fits a declarative API. The [custom resources concept
page][cr-concept] describes that shape: relatively few, small objects,
configuration that changes infrequently, humans who read and write it, CRUD
operations and no transactions across objects.

The same page lists signs that an API is not declarative. Each one is a
reason to choose another design:

- RPCs, and "do this" calls that return a synchronous reply or an
  operation ID;
- large data, more than a few kB per object, or thousands of objects;
- high bandwidth, tens of requests per second sustained;
- end-user data.

Each sign is a check on the design. A CRD that holds a stream of events,
or a log of user uploads, is the wrong shape even when the schema is clean.

A ConfigMap is the better fit when a program reads a file. A ConfigMap holds
an existing file format that a Pod consumes as a file or as environment
variables. A custom resource is the better fit when you want `kubectl` and
client libraries, automation that watches the object, and the `.spec`,
`.status` and `.metadata` conventions. That page draws the same line.

## Versions and storage

A CRD can serve more than one version of its API at the same time. Each
object is still stored in etcd at exactly one version, the one marked
`storage: true`. This section sets out the model you need before you change
a CRD's shape. The steps that prove it are in the lab, and the sections
after this one only explain what they show.

### Served, storage and storedVersions

Each entry in `spec.versions` has flags that do different jobs.

`served` decides whether the API server answers requests for that version at
all. `storage` decides the version that objects are written at. `deprecated`
with `deprecationWarning` only adds a warning to requests for that version.
It changes nothing about what is stored or served. Those two fields have been
stable since Kubernetes 1.19. The lab recording shows the `Warning:` line
that a client gets when it uses the deprecated version (evidence line 467 of
the [transcript][evidence]).

Two rules decide what an object looks like in etcd.

The first rule is that an update rewrites the object at the version that is
the storage version at that moment. The [versioning page][versioning] says
this is the only way an object changes from one version to another. A read
does not change the stored bytes. It only changes the copy the client
receives.

The second rule is that the API server records every version that has ever
been marked as the storage version in the CRD's `status.storedVersions`. No
object can exist at a version that was never the storage version. So this
list is the set of versions you have to account for before you can drop one.
Making a new version the storage version adds an entry. The list shrinks only
when a migration or a manual patch trims it, and that should happen only after
the objects have moved. The rest of this section covers that work.

You can read the list with `kubectl get crd` and a JSONPath expression on
`.status.storedVersions`. The lab reads it before and after each change to
the CRD, and it is the first thing to check before you remove a version.

### Conversion: None, or a webhook

Conversion is what the API server does when a request asks for a version
other than the one the object is stored at. The field is
`spec.conversion.strategy`.

`None` is the default. The strategy assumes the same schema for every
version, and it only changes the `apiVersion` field on the way through. It
fits a new version whose shape matches the old one, for example when the
only difference is the version name and the fields are unchanged. The
upstream page says that when there are no schema changes, only `apiVersion`
is modified.

When the schemas differ, `None` has a cost. A field that one version's schema
does not list is pruned when an object is read or written through that
version, as the [field pruning rules][crd-pruning] say for any unknown field.
Suppose `v1beta1` adds `costCenter` and `v1alpha1` does not. A read through
`v1alpha1` returns the object without `costCenter`. A write through
`v1alpha1`, even a patch of another field, stores the object without it. The
value is erased with no error. So adding a field under `None` means that
every client still on the old version loses the field on its next write,
until it moves to the new version. A conversion webhook that keeps the field
for the old version is the way to avoid that.

A webhook is for changes that need logic. A field is renamed and reshaped, a
value is derived from another field, or the two versions hold different data
that must be mapped in both directions. The API server calls the webhook to
convert the object between versions.

Admission webhooks are covered in [11.01](01-admission-webhooks.md). The
conversion webhook for the BookstoreTenant CRD is built in step 5 of the
hands-on in [11.02](02-operator-development.md), which converts between
`v1alpha1` and a `v1beta1` hub. This section does not rebuild it. Read that
step if you need the Go code, and read this one for the rules that apply
whatever language the webhook is written in. The lab here adds one optional
field with a default and needs no mapping logic, so it keeps `None`. It
accepts the pruning cost above, which step 7 comes back to.

A webhook adds a moving part to every read of the CRD. The `None` strategy
has no such part, so keep to it while the change is a version rename.

### Removing a served version safely

The [versioning page][versioning] lists the steps for removing a version.
Each one should be checked before the next one starts.

1. Make sure every client has moved to the new version.
2. Set `served: false` on the old version. A client that still uses it gets
   an error. Setting `served: true` again undoes this step.
3. Make sure the stored objects have been upgraded, either with a
   StorageVersionMigration or by rewriting each object by hand.
4. Check that the new version has `storage: true`.
5. Check that the old version is no longer in `status.storedVersions`.
6. Remove the old version from `spec.versions`.
7. Drop the webhook conversion for that version.

The API server enforces part of step 6. While the old version is still listed
in `status.storedVersions`, an apply that removes it from `spec.versions` is
refused. The lab shows the refusal in step 8, at evidence line 498. The CRD
stays as it was, and the objects stay where they are.

That refusal is the safe failure. The unsafe one comes from removing the
version before the objects have moved, and you can make the list lie by
trimming `storedVersions` by hand. Step 11 of the lab does that on purpose.

The page lists `served: false` as step 2, before the check that the stored
objects were upgraded. The recommended order below puts the migration first,
and gives the reason.

### StorageVersionMigration

A StorageVersionMigration asks the control plane to rewrite every object of
one resource at the current storage version. It is a built-in API in the group
`storagemigration.k8s.io`, version `v1`.

The API reached GA in Kubernetes v1.37. The
[v1.37 blog post][blog] says it is "fully stable and enabled by default
across all v1.37 Kubernetes clusters". The [KEP-4192 record][kep4192] gives
the path: alpha in 1.30, beta in 1.35, stable in 1.37. The controller runs in
kube-controller-manager, and its feature gate is `StorageVersionMigrator`.

The [task page][svm] has a header that lags the GA. It still says beta and
disabled by default, while its own "Before you begin" text says the gate and
the REST API are enabled by default in all clusters. This chapter follows
the blog, the KEP and the recording. In the lab, a kind node running
Kubernetes v1.37.0 served the API with no runtime-config flag (evidence lines
16 to 31 of the [transcript][evidence]).

The object has a small spec. `spec.resource.group` names the API group, and
`spec.resource.resource` names the resource. There is no version field. The
migration always rewrites objects at the storage version, so you do not name
one.

The status carries conditions. `Running` is set while the migration works.
`Succeeded` is set when it finishes, with the reason
`StorageVersionMigrationSucceeded`. `Failed` is set when it cannot finish.
The docs give a `kubectl wait` call that waits for the `Succeeded` condition
on the migration object.

For a CRD, success means more than the condition. The upstream docs say that
after success, the CRD's `status.storedVersions` is set to contain only the
preferred version. If it is not, the blog says "the CRD was updated during
the migration", and the migration should be retried. Check the CRD after
every migration, not only the condition on the migration object.

The resource must have an integer resource version. Built-in resources and
CRDs have one. The task page warns that a migration fails when the resource
lacks it, and gives aggregated APIs as the example.

The same API has other uses, which this chapter cites and does not run.
Encryption at rest is one. After a key rotation, existing objects stay
encrypted with the old key until they are rewritten, and a migration does the
rewrite. Storage compression is another. The task page marks it alpha.

Before the built-in API existed, people rewrote objects with scripts that ran
`kubectl get` and `kubectl replace`, or they used the out-of-tree
`kube-storage-version-migrator` project. The blog covers both.

### Manual alternative

If you cannot use a StorageVersionMigration, the upstream docs describe a
manual path. Make the new version the storage version. Rewrite every object of
the CRD with its content unchanged, so each one is stored at the new version.
Then set the CRD's stored versions to the new version alone. The docs do this
with a merge patch of `kubectl patch customresourcedefinitions` on the
`status` subresource, setting `storedVersions` to a list holding only your
version name.

Use this only after you have checked every object. The patch does not read
the objects. If one is still stored at the old version when you run it, the
list no longer names that version, and dropping the old version then leaves
that object unreadable. The same failure is described in the next
subsection.

### The recommended order, and why

The order this chapter recommends differs from the removal list above in one
place: the migration comes before `served: false`. Do it in this sequence.

1. Migrate while the old version is still served. Run the
   StorageVersionMigration, wait for `Succeeded`, and check the objects at
   the new version with `kubectl get`. Check the objects, not only the
   status.
2. Check that `status.storedVersions` now lists only the new version.
3. Set `served: false` on the old version.
4. Remove the old version from `spec.versions`.

The order is an observation from the lab, and the next subsection says what
upstream knows about the failure. The v1.37 blog gives a reason for the same direction. It says you cannot safely
drop the old version from `storedVersions` or drop serving support until
every resource in storage has been rewritten.

The lab ran the sequence in this order in 2 of 2 runs, and it passed both
times (runs 50312000564 and 50315977965). In the other order, the lab set
`served: false` on `v1alpha1` first and then ran the migration. In the four
runner runs of that order with no pause, the migration was applied a few
seconds after `served: false`. Two ended `Failed` (runs 50303929763 and
50309499582). Two ended `Succeeded`, after a migration of 82 seconds (run
50305699605) and 15 seconds (run 50306798494). The timing was the same in
all four, so the same order failed 2 of 4 times and the failure is
intermittent.

In the failing runs, the migration ended `Failed` with the message
`resource "lab.p11-13.example/v1alpha1, Resource=bookstoretenants"
does not support discovery operations: [update patch list]`.
The message names `v1alpha1`, the version that had just stopped being
served. That is a hint, not a finding: it may be that the controller manager
looked for a version the API server no longer served. The lab did not test
that.

`status.storedVersions` read `["v1alpha1","v1beta1"]` just before the
migration was applied. When the migration ended `Failed`, it read
`["v1beta1"]`, and two objects were still stored at `v1alpha1`. So the
version was trimmed from the list although the migration failed. Dropping
`v1alpha1` from the CRD made those two objects unreadable. The API server
reported them as corrupt, because the conversion request named a group and
version it could not handle.

The failure did not reproduce when the lab was run again on demand. The
trim on a failed migration is a known bug, not something this lab found: it is
upstream issue [kubernetes/kubernetes#143102][svm-issue], "a failed migration
removes old versions from the CRD's status.storedVersions". Pull request
[#143103][svm-pr] fixed it, and the [v1.38.0 changelog][cl-138] lists the fix.
The v1.37.0 to v1.37.4 changelogs do not, so a cluster on 1.37.x still has the
bug. The issue describes the same sequence as the lab: a `Failed` migration,
`storedVersions` trimmed to the storage version, the old version then accepted
for removal from `spec.versions`, and objects that fail with "corrupt object
... request to convert CR from an invalid group/version".

The `Failed` migration itself matches a path in the migrator's source. In
`pkg/controller/storageversionmigrator/resourceversion.go` at v1.37.0,
`resourceFor` takes the first version of the resource from a cached REST
mapper, and the file's comment says discovery is resynced every 30 seconds.
`isResourceMigratable` then asks live discovery about that version. For a
version that has just been set to `served: false` the answer is not found, and
`failMigration` is called with "not retrying". That fits the message and the
intermittency, because it depends on whether the cache has caught up. It was
read in the v1.37.0 source and not reproduced, so treat it as the likely
cause, not a measured one. It also supports the order above. Runs 6 and 7
passed in the recommended order, so the advice stands on that and on the
source. On any release before 1.38.0, check the objects, not only
`storedVersions`.

### OLM in a paragraph

OLM v1, which is the [operator-controller project][olm1], is a redesign of OLM
v0. Its own documentation says there is no concrete migration path between the
two, because the concepts differ. A ClusterExtension names a package, a
version or a version range, and an `upgradeConstraintPolicy` of
`CatalogProvided` or `SelfCertified`. Before an upgrade, OLM v1 runs a [CRD
upgrade safety preflight check][olm-safety]. The check blocks removing a
stored version, a scope change, a removed field, a new required field and a
type change. The preflight also blocks tightening an existing field: new enum
restrictions, a raised minimum or lowered maximum, new min/max constraints, and
added or changed defaults. Ratcheting lets the API server accept such a
schema, but OLM v1 refuses the upgrade unless the check is off or the change
goes into a new version. It allows adding a version that leaves the existing
ones alone.
The check can be turned off with
`.spec.install.preflight.crdUpgradeSafety.enforcement` set to `None`. Turning
it off skips the protection this section describes, so do it only with a
migration plan of your own. For the operator side, see step 7 of the hands-on
in [11.02](02-operator-development.md). For the consumer side, see
[08.05](../08-day-2-operations/05-operators-and-crds.md). Nothing in the lab
installs OLM, so this paragraph is cited, not run.

## Hands-on: validation, versions and a migration

This lab runs the validation half of the chapter on a real API server. You
will write a CRD in five stages. At each stage you will try bad objects and
watch the server refuse them, check that the messages name the field, and see
which changes an existing object survives. Steps 1 to 6 are the validation
half. Steps 7 to 12 are the version and migration half.

**Run it with its script.** The blocks below show what
[labs/11-13.sh](../examples/security-lab/labs/11-13.sh) runs, so do not paste
them as they stand.

### Lab header

- **Tier:** A, a kind cluster you own. The script stops unless the current
  context starts with `kind-`, and it refuses a remote Docker engine.
- **How to run it:** from the repository root, with a kind context current,
  run `bash full-guide/examples/security-lab/labs/11-13.sh`. The script is
  [labs/11-13.sh](../examples/security-lab/labs/11-13.sh).
- **What ran:** `labs/11-13.sh` on one kind node. Kubernetes v1.37.0 (the node
  image is pinned by digest in
  `examples/security-lab/kind/cluster-restricted-default.yaml`), kind v0.33.0,
  containerd 2.3.4, kubectl v1.37.2, jq 1.8.1. No image beyond the node's own.
- **Pods:** the lab runs no Pod, so the Pod baseline from
  [01.01](../01-core-workloads/01-pods.md) has no workload to attach to in
  this chapter. The namespace holds no Pod either, so it has no default-deny
  NetworkPolicy. Every manifest here is a CRD, a custom resource or a
  StorageVersionMigration.
- **Manifests not shown in full:** the three scratch CRDs of steps 2 and 4
  (`broken`, `costs` in two forms and `messages`) are applied only as server
  dry runs, and the server refuses most of them. The chapter shows the line or
  the diff that matters for each, and `labs/11-13.sh` holds the whole file.
  The first stage of the real CRD, the objects and the migrations are shown in
  full. Its later stages are shown as diffs against the stage before. The
  script writes stages crd-3 to crd-5 and the `bad-*.yaml`, `cost-*.yaml` and
  `svm-*.yaml` files itself, so those are in the script, not in this text.
- **Namespace:** `p11-13-api`, labelled `restricted` for enforce, audit and
  warn.
- **Recording:** `evidence/11-13.txt`. It ran on a GitHub Actions runner, not
  on the lab host. The run is [50315977965][run].
- **Where it ran:** a GitHub-hosted runner with 4 vCPU and about 16 GiB of
  memory.
- **Memory:** the node container used 582.8 MiB at the end of the script
  (step 12 below). That is a `docker stats` point reading, not a sampled
  peak. Memory pressure read `some avg10=0.00`. The estimate going in was
  1.1 GiB.
- **Runtime:** 3 minutes 45 seconds.
- **Size:** the script is 711 lines. One shell function writes the CRD in
  five stages, and the script calls it once per stage.
- **Steps:** the script has 13 numbered steps, and the recording uses those
  numbers. Chapter step 1 is script steps 1 and 2. Chapter step 2 is script
  steps 3 and 3b. Chapter steps 3 to 12 are script steps 4 to 13, each one
  lower. The chapter's step numbers are the ones used everywhere else in the
  chapter.

Seven runner runs were needed before the script passed in its final form. Run
1 (50301755373) failed at CRD apply: a `messageExpression` that called
`string()` on an integer overran the cost budget, and every later step failed
with it. The fix turned that case into the deliberate half of chapter step 4.
Runs 2 and 5 (50303929763, 50309499582) failed the migration after the old
version stopped being served. `status.storedVersions` was trimmed to
`["v1beta1"]` although the migration ended `Failed`, and two objects became
unreadable when the old version was dropped. Runs 3 and 4 (50305699605,
50306798494) ran the same order with the same timing and passed, after 82 s
and 15 s of migration. The script then migrates before it stops serving the
old version. Runs 6 and 7
passed that way. A wrong-order attempt after a 100 s pause also passed, so the
lab shows the trimmed-by-hand case instead. That case does not depend on
timing: the objects are stored at one version while the list says another.

During development on a local kind cluster, a CRD with two versions whose
schemas differed but whose `selectableFields` were identical was refused with
`spec.selectableFields: Invalid value: "": may only be set when
validations.schema is included`. The recording gives v1beta1 an extra
selectable field, which avoids the error. This is not documented upstream, so
treat it as an observation from this lab.

### 1. The cluster and the CRD

The first step checks the tools and the API group before anything is written.
The client and server versions are printed, and the API group
`storagemigration.k8s.io` is checked. The StorageVersionMigration API reached
GA in Kubernetes v1.37 and is on by default, per the [v1.37 blog post][blog].
The kind node serves it with no runtime-config flag set.

```bash
kubectl version --client | head -1
```

<!-- gate: output -->
```text
Client Version: v1.37.2
```

```bash
kubectl version -o json | jq -r '"server " + .serverVersion.gitVersion'
```

<!-- gate: output -->
```text
server v1.37.0
```

```bash
jq --version
```

<!-- gate: output -->
```text
jq-1.8.1
```

```bash
kubectl api-resources --api-group=storagemigration.k8s.io
```

<!-- gate: output -->
```text
NAME                       SHORTNAMES   APIVERSION                   NAMESPACED   KIND
storageversionmigrations                storagemigration.k8s.io/v1   false        StorageVersionMigration
```

```bash
kubectl get --raw /apis/storagemigration.k8s.io/v1 | jq -r '.groupVersion'
```

<!-- gate: output -->
```text
storagemigration.k8s.io/v1
```

The script then creates the namespace, labels it `restricted`, and applies the
first stage of the CRD. The CRD is shown once in full below. The script writes
it as `crd-1.yaml`. Later stages change it, and the chapter shows each change
as a diff. The CRD has no Pod in it, so the Pod baseline does not apply to it.

```bash
kubectl create namespace p11-13-api
```

<!-- gate: output -->
```text
namespace/p11-13-api created
```

```bash
kubectl label namespace p11-13-api pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
```

<!-- gate: output -->
```text
namespace/p11-13-api labeled
```

```yaml
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: bookstoretenants.lab.p11-13.example
spec:
  group: lab.p11-13.example
  scope: Namespaced
  names:
    plural: bookstoretenants
    singular: bookstoretenant
    kind: BookstoreTenant
    listKind: BookstoreTenantList
  conversion:
    strategy: None
  versions:
    - name: v1alpha1
      served: true
      storage: true
      subresources:
        status: {}
      selectableFields:
        - jsonPath: .spec.tier
      additionalPrinterColumns:
        - { name: Tier, type: string, jsonPath: .spec.tier }
        - { name: Replicas, type: integer, jsonPath: .spec.replicas }
        - { name: Domain, type: string, jsonPath: .spec.domain }
        - { name: Age, type: date, jsonPath: .metadata.creationTimestamp }
      schema:
        openAPIV3Schema:
          type: object
          required: [spec]
          properties:
            spec:
              type: object
              required: [tenantName, tier]
              x-kubernetes-validations:
                - rule: "self.minReplicas <= self.replicas && self.replicas <= self.maxReplicas"
                  messageExpression: "'tenant ' + self.tenantName + ' needs minReplicas <= replicas <= maxReplicas'"
                  fieldPath: ".replicas"
                - rule: "self.tier != 'small' || self.replicas <= 2"
                  message: "a small tenant runs at most 2 replicas"
                  reason: FieldValueForbidden
                  fieldPath: ".replicas"
              properties:
                tenantName:
                  type: string
                  maxLength: 40
                  pattern: '^[a-z][a-z0-9-]*$'
                  x-kubernetes-validations:
                    - rule: "self == oldSelf"
                      message: "tenantName is immutable"
                tier:
                  type: string
                  enum: [small, medium, large]
                replicas:
                  type: integer
                  minimum: 0
                  maximum: 5
                  default: 1
                minReplicas:
                  type: integer
                  minimum: 0
                  default: 1
                maxReplicas:
                  type: integer
                  maximum: 5
                  default: 5
                domain:
                  type: string
                  maxLength: 253
                owner:
                  type: string
                  maxLength: 63
            status:
              type: object
              properties:
                phase:
                  type: string
                  maxLength: 32
                observedGeneration:
                  type: integer
                  format: int64
                conditions:
                  type: array
                  maxItems: 8
                  x-kubernetes-list-type: map
                  x-kubernetes-list-map-keys: [type]
                  items:
                    type: object
                    required: [type, status, reason]
                    properties:
                      type: { type: string, maxLength: 63 }
                      status: { type: string, enum: ["True", "False", "Unknown"] }
                      reason: { type: string, maxLength: 63 }
                      message: { type: string, maxLength: 256 }
                      lastTransitionTime: { type: string, format: date-time }
```

```bash
kubectl apply -f crd-1.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/bookstoretenants.lab.p11-13.example created
```

The schema carries the rules this chapter uses. The `spec` rules compare
fields with each other. The `tenantName` rule is a transition rule, because it
refers to `oldSelf`. The `status` block has a map-keyed `conditions` list. The
`additionalPrinterColumns` add the Tier, Replicas and Domain columns, and
`selectableFields` lets a field selector filter on `spec.tier`, a feature
stable since Kubernetes v1.32.

The script then applies three objects, `acme`, `legacy` and `third`. They
are custom resources with no Pod in them:

```yaml
apiVersion: lab.p11-13.example/v1alpha1
kind: BookstoreTenant
metadata:
  name: acme
  namespace: p11-13-api
spec:
  tenantName: acme
  tier: medium
  replicas: 2
  domain: acme.example.com
  owner: team-books
---
apiVersion: lab.p11-13.example/v1alpha1
kind: BookstoreTenant
metadata:
  name: legacy
  namespace: p11-13-api
spec:
  tenantName: legacy
  tier: small
  domain: Shop.Example.COM
  owner: Team_Books
---
apiVersion: lab.p11-13.example/v1alpha1
kind: BookstoreTenant
metadata:
  name: third
  namespace: p11-13-api
spec:
  tenantName: third
  tier: large
  replicas: 3
```

```bash
kubectl apply -f acme.yaml -f legacy.yaml -f third.yaml
```

<!-- gate: output -->
```text
bookstoretenant.lab.p11-13.example/acme created
bookstoretenant.lab.p11-13.example/legacy created
bookstoretenant.lab.p11-13.example/third created
```

```bash
kubectl -n p11-13-api get bookstoretenants
```

<!-- gate: output -->
```text
NAME     TIER     REPLICAS   DOMAIN             AGE
acme     medium   2          acme.example.com   0s
legacy   small    1          Shop.Example.COM   0s
third    large    3                             0s
```

```bash
kubectl -n p11-13-api get bookstoretenants --field-selector spec.tier=small
```

<!-- gate: output -->
```text
NAME     TIER    REPLICAS   DOMAIN             AGE
legacy   small   1          Shop.Example.COM   0s
```

```bash
kubectl -n p11-13-api get bookstoretenant third -o jsonpath='{.spec}{"\n"}'
```

<!-- gate: output -->
```text
{"maxReplicas":5,"minReplicas":1,"replicas":3,"tenantName":"third","tier":"large"}
```

The `minReplicas` and `maxReplicas` values on `third` are the schema defaults,
1 and 5. A field left out of a write reads back with its default. The `legacy`
domain, `Shop.Example.COM`, was accepted at this stage. The schema has no
pattern on `domain` yet. Step 6 comes back to it.

### 2. Bad objects, refused with their messages

**Deliberate:** each of the three objects below breaks a rule, and the server
refuses it on a dry run. Nothing is stored. The script writes each object to a
file and applies it with `--dry-run=server`. Only the `spec` of each object is
shown. The metadata and the `kind` line are in the script.

```yaml
spec:
  tenantName: bad-range
  tier: medium
  replicas: 4
  maxReplicas: 3
```

```bash
kubectl apply --dry-run=server -f bad-range.yaml
```

<!-- gate: output -->
```text
The BookstoreTenant "bad-range" is invalid: spec.replicas: Invalid value: tenant bad-range needs minReplicas <= replicas <= maxReplicas
```

The message comes from `messageExpression`, and the field path is
`spec.replicas` because the rule names `.replicas` as its `fieldPath`. The
rule is a CEL expression in the schema, and the message is evaluated against
the object the client sent.

```yaml
spec:
  tenantName: bad-small
  tier: small
  replicas: 3
```

```bash
kubectl apply --dry-run=server -f bad-small.yaml
```

<!-- gate: output -->
```text
The BookstoreTenant "bad-small" is invalid: spec.replicas: Forbidden: a small tenant runs at most 2 replicas
```

This second rule sets `reason: FieldValueForbidden`, so the error reads
`Forbidden` and not `Invalid`. A client can tell the two apart from the
response, and so can a script that reads the reason.

```yaml
spec:
  tenantName: Bad_Name
  tier: huge
```

```bash
kubectl apply --dry-run=server -f bad-schema.yaml
```

<!-- gate: output -->
```text
The BookstoreTenant "bad-schema" is invalid:
* spec.tenantName: Invalid value: "Bad_Name": spec.tenantName in body should match '^[a-z][a-z0-9-]*$'
* spec.tier: Unsupported value: "huge": supported values: "small", "medium", "large"
* <nil>: Invalid value: null: some validation rules were not checked because the object was invalid; correct the existing errors to complete validation
```

The schema errors come first, and the last line says what the server did not
do. When an object fails the schema, the server skips the CEL rules and says
so. The last line asks for the existing errors to be corrected so that
validation can complete.

**Deliberate:** a CRD can be refused before any object exists. The script
applies a CRD named `broken` whose one rule has a typo in the field name. The
rule is `self.sizee > 0`.

```bash
kubectl apply --dry-run=server -f bad-rule.yaml
```

<!-- gate: output -->
```text
The CustomResourceDefinition "broken.lab.p11-13.example" is invalid: spec.validation.openAPIV3Schema.properties[spec].x-kubernetes-validations[0].rule: Invalid value: {"Rule":"self.sizee \u003e 0","Message":"","MessageExpression":"","Reason":null,"FieldPath":"","OptionalOldSelf":null}: compilation failed: ERROR: <input>:1:5: undefined field 'sizee'
 | self.sizee > 0
 | ....^
```

CEL rules are compiled when the CRD is written. A rule that does not compile
fails the CRD write, so a typo never reaches the objects. The error points at
the column of the bad name.

### 3. A transition rule for an immutable field

A rule that refers to `oldSelf` is a transition rule. It runs only on an
update where the old and the new value both exist, and it never runs on
create. Here it is `self == oldSelf` on `tenantName`. The [CRD reference][crd]
has the full rules for when a transition rule runs.

**Deliberate:** the first patch tries to change `tenantName`. The server
refuses it.

```bash
kubectl -n p11-13-api patch bookstoretenant acme --type=merge -p '{"spec":{"tenantName":"acme2"}}'
```

<!-- gate: output -->
```text
The BookstoreTenant "acme" is invalid: spec.tenantName: Invalid value: "acme2": tenantName is immutable
```

The second patch changes `replicas`. The rule is on `tenantName` only, so the
patch passes.

```bash
kubectl -n p11-13-api patch bookstoretenant acme --type=merge -p '{"spec":{"replicas":3}}'
```

<!-- gate: output -->
```text
bookstoretenant.lab.p11-13.example/acme patched
```

```bash
kubectl -n p11-13-api get bookstoretenant acme -o jsonpath='{.spec.tenantName} {.spec.replicas}{"\n"}'
```

<!-- gate: output -->
```text
acme 3
```

Here the rule sits on the field it protects. A change to `replicas` does not
reach it.

### 4. The cost budget

The API server estimates the cost of every rule when the CRD is written. A
rule that loops over a list with no size limit is costed at the worst case, so
the estimate grows with the largest list the schema allows. The first CRD in
this step iterates `hosts` with `self.all(...)` and has no `maxItems` on the
array or `maxLength` on the items. The second CRD adds both bounds. The script
writes both files, and the diff shows only the lines that differ.

```bash
diff -u cost-unbounded.yaml cost-bounded.yaml
```

<!-- gate: output -->
```text
@@ -19,7 +19,9 @@
               properties:
                 hosts:
                   type: array
+                  maxItems: 25
                   items:
                     type: string
+                    maxLength: 10
                   x-kubernetes-validations:
                     - rule: "self.all(h, h.contains('.example.com'))"
```

```bash
kubectl apply --dry-run=server -f cost-unbounded.yaml
```

<!-- gate: output -->
```text
The CustomResourceDefinition "costs.lab.p11-13.example" is invalid:
* spec.validation.openAPIV3Schema.properties[spec].properties[hosts].x-kubernetes-validations[0].rule: Forbidden: estimated rule cost exceeds budget by factor of more than 100x (try simplifying the rule, or adding maxItems, maxProperties, and maxLength where arrays, maps, and strings are declared)
* spec.validation.openAPIV3Schema.properties[spec].properties[hosts].x-kubernetes-validations[0].rule: Forbidden: contributed to estimated rule cost total exceeding cost limit for entire OpenAPIv3 schema
* spec.validation.openAPIV3Schema: Forbidden: x-kubernetes-validations estimated rule cost total for entire OpenAPIv3 schema exceeds budget by factor of more than 100x (try simplifying the rule, or adding maxItems, maxProperties, and maxLength where arrays, maps, and strings are declared)
```

```bash
kubectl apply --dry-run=server -f cost-bounded.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/costs.lab.p11-13.example created (server dry run)
```

The bounded version passes. The server reports it as a dry run, so nothing is
created.

**Deliberate:** the cost estimate also covers the message. A rule can be cheap
and its `messageExpression` can still be too expensive. The script writes a
`messageExpression` that calls `string()` on an integer field. This is the
case that run 1 hit by accident, and it stays in the lab on purpose.

```bash
kubectl apply --dry-run=server -f cost-message.yaml
```

<!-- gate: output -->
```text
The CustomResourceDefinition "messages.lab.p11-13.example" is invalid:
* spec.validation.openAPIV3Schema.properties[spec].x-kubernetes-validations[0].messageExpression: Forbidden: estimated messageExpression cost exceeds budget by factor of more than 100x (try simplifying the rule, or adding maxItems, maxProperties, and maxLength where arrays, maps, and strings are declared)
* spec.validation.openAPIV3Schema.properties[spec].x-kubernetes-validations[0].messageExpression: Forbidden: contributed to estimated rule cost total exceeding cost limit for entire OpenAPIv3 schema
* spec.validation.openAPIV3Schema: Forbidden: x-kubernetes-validations estimated rule cost total for entire OpenAPIv3 schema exceeds budget by factor of more than 100x (try simplifying the rule, or adding maxItems, maxProperties, and maxLength where arrays, maps, and strings are declared)
```

The fix is to keep the message string-typed and bounded. Concatenate a
`maxLength` string field, or write the message as a plain `message`. The
budget counts the message as well as the rule, so a cheap rule can still fail
with an expensive message.

### 5. Status and conditions

The status is a subresource. A patch to the main resource cannot change it,
and a patch to `/status` cannot change anything else. The script patches the
conditions through `--subresource=status`. The conditions are a list keyed by
`type`.

The patch file `conditions.json` holds the phase, the observed generation and
two conditions:

```json
{"status":{"phase":"Ready","observedGeneration":1,"conditions":[
 {"type":"Ready","status":"True","reason":"Reconciled","lastTransitionTime":"2026-12-18T10:00:00Z"},
 {"type":"Degraded","status":"False","reason":"NoProblem","lastTransitionTime":"2026-12-18T10:00:00Z"}]}}
```

```bash
kubectl -n p11-13-api patch bookstoretenant acme --type=merge --subresource=status --patch-file conditions.json
```

<!-- gate: output -->
```text
bookstoretenant.lab.p11-13.example/acme patched
```

```bash
kubectl -n p11-13-api get bookstoretenant acme -o jsonpath='{.status.phase} {.status.conditions[*].type}{"\n"}'
```

<!-- gate: output -->
```text
Ready Ready Degraded
```

The output reads as the phase, `Ready`, followed by the two condition types,
`Ready` and `Degraded`.

**Deliberate:** the same status written through the main resource is ignored.
The phase stays where it was.

```bash
kubectl -n p11-13-api patch bookstoretenant acme --type=merge -p '{"status":{"phase":"Hacked"}}'
```

<!-- gate: output -->
```text
bookstoretenant.lab.p11-13.example/acme patched (no change)
```

```bash
kubectl -n p11-13-api get bookstoretenant acme -o jsonpath='{.status.phase}{"\n"}'
```

<!-- gate: output -->
```text
Ready
```

**Deliberate:** a condition status outside `True`, `False` and `Unknown` is
refused by the enum in the schema.

```bash
kubectl -n p11-13-api patch bookstoretenant acme --type=merge --subresource=status -p '{"status":{"conditions":[{"type":"Ready","status":"Maybe","reason":"Reconciled"}]}}'
```

<!-- gate: output -->
```text
The BookstoreTenant "acme" is invalid:
* status.conditions[0].status: Unsupported value: "Maybe": supported values: "True", "False", "Unknown"
* <nil>: Invalid value: null: some validation rules were not checked because the object was invalid; correct the existing errors to complete validation
```

The status block is the part of the schema a controller writes, so it is where
a bad value does the most damage. Keep the enum on the condition status, and
keep the status out of reach of the main resource.

### 6. Ratcheting: tighten the schema under a live object

Validation ratcheting lets the server accept an update that leaves an invalid
resource invalid, as long as the update does not change the broken part. This
step tightens the schema while `legacy` already breaks the new rules. The
second stage of the CRD adds a pattern on `domain`, and a CEL rule on `owner`.
The diff shows the change.

```bash
diff -u crd-1.yaml crd-2.yaml
```

<!-- gate: output -->
```text
@@ -68,9 +68,13 @@
                 domain:
                   type: string
                   maxLength: 253
+                  pattern: '^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$'
                 owner:
                   type: string
                   maxLength: 63
+                  x-kubernetes-validations:
+                    - rule: "self.matches('^[a-z][a-z0-9-]*$')"
+                      message: "owner must be a lowercase DNS label"
             status:
               type: object
               properties:
```

```bash
kubectl apply -f crd-2.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/bookstoretenants.lab.p11-13.example configured
```

```bash
kubectl -n p11-13-api get bookstoretenant legacy -o jsonpath='{.spec.domain} {.spec.owner}{"\n"}'
```

<!-- gate: output -->
```text
Shop.Example.COM Team_Books
```

`legacy` already holds an uppercase domain and an owner with an underscore.
Both break the new rules. The server keeps the object as it is.

**Deliberate:** a new object with the same values is refused. Ratcheting only
forgives the values that were already stored. It does not let new objects in.

The file `legacy-copy.yaml` has the same spec values as `legacy`, with a new
name:

```yaml
spec:
  tenantName: legacy-copy
  tier: small
  domain: Shop.Example.COM
  owner: Team_Books
```

```bash
kubectl apply -f legacy-copy.yaml
```

<!-- gate: output -->
```text
The BookstoreTenant "legacy-copy" is invalid:
* spec.domain: Invalid value: "Shop.Example.COM": spec.domain in body should match '^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$'
* spec.owner: Invalid value: "Team_Books": owner must be a lowercase DNS label
```

An update that leaves the broken fields alone passes. The server returns the
broken rule as a warning, not as an error. The CEL rule on `owner` produces
the warning. The pattern on `domain` produces none, because the server
ratchets a pattern silently.

```bash
kubectl -n p11-13-api patch bookstoretenant legacy --type=merge -p '{"spec":{"replicas":2}}'
```

<!-- gate: output -->
```text
Warning: spec.owner: Invalid value: "Team_Books": owner must be a lowercase DNS label
bookstoretenant.lab.p11-13.example/legacy patched
```

```bash
kubectl -n p11-13-api get bookstoretenant legacy -o jsonpath='{.spec.replicas} {.spec.domain} {.spec.owner}{"\n"}'
```

<!-- gate: output -->
```text
2 Shop.Example.COM Team_Books
```

**Deliberate:** changing a broken field to another broken value is refused.
Ratcheting only holds while the field stays as it was. The first patch changes
`domain` and the server refuses the new value. The second patch changes
`owner` to another value that breaks the rule.

```bash
kubectl -n p11-13-api patch bookstoretenant legacy --type=merge -p '{"spec":{"domain":"Other.Example.COM"}}'
```

<!-- gate: output -->
```text
Warning: spec.owner: Invalid value: "Team_Books": owner must be a lowercase DNS label
The BookstoreTenant "legacy" is invalid: spec.domain: Invalid value: "Other.Example.COM": spec.domain in body should match '^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$'
```

```bash
kubectl -n p11-13-api patch bookstoretenant legacy --type=merge -p '{"spec":{"owner":"Other_Team"}}'
```

<!-- gate: output -->
```text
The BookstoreTenant "legacy" is invalid: spec.owner: Invalid value: "Other_Team": owner must be a lowercase DNS label
```

A fix passes, and it changes both broken fields in one update.

```bash
kubectl -n p11-13-api patch bookstoretenant legacy --type=merge -p '{"spec":{"domain":"shop.example.com","owner":"team-books"}}'
```

<!-- gate: output -->
```text
bookstoretenant.lab.p11-13.example/legacy patched
```

Ratcheting is how a team tightens a schema without a stop-the-world rewrite.
It does not make old values valid. Transition rules are never ratcheted. The
[ratcheting section of the CRD reference][crd] lists the exceptions. The [KEP
for validation ratcheting][ratchet-kep] gives the design.

### 7. A second version and a new storage version

The third stage of the CRD adds `v1beta1`, makes it the storage version, marks
`v1alpha1` as deprecated and adds a `costCenter` field with a default. The
CRD keeps `conversion: strategy: None`. With that strategy the API server
assumes the same schema for every version and only sets the `apiVersion` of
an object. A schema change that needs custom logic needs a conversion webhook
instead. Step 5 of the hands-on in [11.02](02-operator-development.md) builds
one.

The lab adds `costCenter` to `v1beta1` only, and `v1alpha1` stays served
while the objects move. With `None`, a client that writes an object through
`v1alpha1` in that window would drop its `costCenter`, because the old
schema does not list the field. The lab has no such client and does not run
that write. The [Cited, not run](#cited-not-run) section records the check.

First the state before the change. `storedVersions` lists only `v1alpha1`:

```bash
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
```

<!-- gate: output -->
```text
["v1alpha1"]
```

The CRD holds three objects, and `kubectl` cannot say which version each one
is stored at, because it always shows the version it asked for. The lab reads
the stored bytes from etcd. The `stored` helper runs `etcdctl` inside the
etcd Pod of the kind control plane and prints each object's name, the
`apiVersion` it is stored at, and its `costCenter` if one is stored. It needs
control plane access, which a kind cluster gives you and a managed cluster
does not. The script sets `GROUP=lab.p11-13.example` and `NS=p11-13-api`
before it defines the helper:

```bash
ETCD=$(kubectl -n kube-system get pod -l component=etcd -o name)
ETCD_FLAGS="--endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key"
stored() { # the plural, bookstoretenants by default
  local k v
  for k in $(kubectl -n kube-system exec "$ETCD" -- etcdctl $ETCD_FLAGS get "/registry/$GROUP/${1:-bookstoretenants}/$NS/" --prefix --keys-only 2>/dev/null); do
    v=$(kubectl -n kube-system exec "$ETCD" -- etcdctl $ETCD_FLAGS get "$k" --print-value-only 2>/dev/null)
    printf '%-7s %s %s\n' "${k##*/}" "$(printf '%s' "$v" | grep -ao '^{"apiVersion":"[^"]*"' | cut -d'"' -f4)" "$(printf '%s' "$v" | grep -ao '"costCenter":"[^"]*"')"
  done
}
```

```bash
stored
```

<!-- gate: output -->
```text
acme    lab.p11-13.example/v1alpha1
legacy  lab.p11-13.example/v1alpha1
third   lab.p11-13.example/v1alpha1
```

All three objects are stored at `v1alpha1`, and none holds a `costCenter`. The
diff shows the change to the CRD. The lab keeps the two stages as `crd-2.yaml`
and `crd-3.yaml`. Lines marked `# ...` are elided from the output.

```bash
diff -u crd-2.yaml crd-3.yaml
```

<!-- gate: output -->
```text
@@ -15,11 +15,99 @@
   versions:
     - name: v1alpha1
       served: true
+      storage: false
+      deprecated: true
+      deprecationWarning: "lab.p11-13.example/v1alpha1 BookstoreTenant is deprecated; use lab.p11-13.example/v1beta1"
+      subresources:
+        status: {}
+      selectableFields:
+        - jsonPath: .spec.tier
+      additionalPrinterColumns:
+        - { name: Tier, type: string, jsonPath: .spec.tier }
+        - { name: Replicas, type: integer, jsonPath: .spec.replicas }
+        - { name: Domain, type: string, jsonPath: .spec.domain }
+        - { name: Age, type: date, jsonPath: .metadata.creationTimestamp }
+      schema:
# ...
+                      lastTransitionTime: { type: string, format: date-time }
+    - name: v1beta1
+      served: true
       storage: true
       subresources:
         status: {}
       selectableFields:
         - jsonPath: .spec.tier
+        - jsonPath: .spec.costCenter
       additionalPrinterColumns:
# ...
@@ -75,6 +163,10 @@
                   x-kubernetes-validations:
                     - rule: "self.matches('^[a-z][a-z0-9-]*$')"
                       message: "owner must be a lowercase DNS label"
+                costCenter:
+                  type: string
+                  maxLength: 32
+                  default: unassigned
             status:
               type: object
               properties:
```

The `v1alpha1` version stays in the list, now with `storage: false`. The
`v1beta1` version is new, and its `costCenter` default is `unassigned`. The
`selectableFields` of `v1beta1` has one more entry than `v1alpha1`. That is
deliberate. During development, a CRD with two versions whose schemas
differed and whose `selectableFields` were identical was refused (see the lab
header), so the lab gives `v1beta1` its own field.

```bash
kubectl apply -f crd-3.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/bookstoretenants.lab.p11-13.example configured
```

```bash
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
```

<!-- gate: output -->
```text
["v1alpha1","v1beta1"]
```

```bash
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{range .spec.versions[*]}{.name} served={.served} storage={.storage} deprecated={.deprecated}{"\n"}{end}'
```

<!-- gate: output -->
```text
v1alpha1 served=true storage=false deprecated=true
v1beta1 served=true storage=true deprecated=
```

`storedVersions` now lists both versions. The API server adds a version to
that list the moment it becomes the storage version, and keeps it there. It
does not remove one by itself. Step 8 shows what that rule refuses. The
[versioning page][versioning] states the rule: the server records each
version that was ever the storage version.

Reading through the new version works for all three objects:

```bash
kubectl -n p11-13-api get bookstoretenants.v1beta1.lab.p11-13.example
```

<!-- gate: output -->
```text
NAME     TIER     REPLICAS   DOMAIN             AGE
acme     medium   3          acme.example.com   12s
legacy   small    2          shop.example.com   12s
third    large    3                             12s
```

```bash
kubectl -n p11-13-api get bookstoretenant.v1beta1.lab.p11-13.example third -o jsonpath='{.apiVersion} {.spec.costCenter}{"\n"}'
```

<!-- gate: output -->
```text
lab.p11-13.example/v1beta1
```

The `third` object is still stored at `v1alpha1`, so it holds no
`costCenter`, and the read through `v1beta1` does not apply the new default
to it. The object gets `unassigned` when something rewrites it at the storage
version. Reading the same object through `v1alpha1` shows the deprecation
warning:

```bash
kubectl -n p11-13-api get bookstoretenant.v1alpha1.lab.p11-13.example third -o jsonpath='{.apiVersion} [{.spec.costCenter}]{"\n"}'
```

<!-- gate: output -->
```text
Warning: lab.p11-13.example/v1alpha1 BookstoreTenant is deprecated; use lab.p11-13.example/v1beta1
lab.p11-13.example/v1alpha1 []
```

The flip changed nothing in etcd yet:

```bash
stored
```

<!-- gate: output -->
```text
acme    lab.p11-13.example/v1alpha1
legacy  lab.p11-13.example/v1alpha1
third   lab.p11-13.example/v1alpha1
```

A new object is written at the storage version. An update rewrites an object
at the storage version too, and the versioning page calls that the only way
an object moves between versions. The lab creates `fresh` at `v1beta1`, then
patches `acme` through `v1beta1`:

```yaml
apiVersion: lab.p11-13.example/v1beta1
kind: BookstoreTenant
metadata:
  name: fresh
  namespace: p11-13-api
spec:
  tenantName: fresh
  tier: medium
```

```bash
kubectl apply -f fresh.yaml
```

<!-- gate: output -->
```text
bookstoretenant.lab.p11-13.example/fresh created
```

```bash
kubectl -n p11-13-api patch bookstoretenant.v1beta1.lab.p11-13.example acme --type=merge -p '{"spec":{"replicas":2}}'
```

<!-- gate: output -->
```text
bookstoretenant.lab.p11-13.example/acme patched
```

```bash
stored
```

<!-- gate: output -->
```text
acme    lab.p11-13.example/v1beta1 "costCenter":"unassigned"
fresh   lab.p11-13.example/v1beta1 "costCenter":"unassigned"
legacy  lab.p11-13.example/v1alpha1
third   lab.p11-13.example/v1alpha1
```

Two objects are now stored at `v1beta1`: the new `fresh` and the updated
`acme`. Both carry the default. `legacy` and `third` are still at `v1alpha1`
and have no `costCenter`. The list still holds both versions:

```bash
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
```

<!-- gate: output -->
```text
["v1alpha1","v1beta1"]
```

Nothing has started a migration. The lab checks for one:

```bash
kubectl get storageversionmigrations.storagemigration.k8s.io
```

<!-- gate: output -->
```text
No resources found
```

A storage version change does not start a migration on its own. Until one
runs, objects that were written earlier stay at the old version.

### 8. The CRD cannot drop a version that may still be stored

**Deliberate:** the next step is to remove `v1alpha1` from the CRD, because
it is deprecated. The lab applies `crd-5.yaml`, which is the CRD without that
version. Step 10 shows it as a diff. The server refuses it:

```bash
kubectl apply -f crd-5.yaml
```

<!-- gate: output -->
```text
The CustomResourceDefinition "bookstoretenants.lab.p11-13.example" is invalid: status.storedVersions[0]: Invalid value: "v1alpha1": missing from spec.versions; v1alpha1 was previously a storage version, and must remain in spec.versions until a storage migration ensures no data remains persisted in v1alpha1 and removes v1alpha1 from status.storedVersions
```

The refusal names the rule. `v1alpha1` was a storage version, so it stays in
the CRD until a storage migration removes it from `storedVersions`. The state
in etcd after the refused apply:

```bash
stored
```

<!-- gate: output -->
```text
acme    lab.p11-13.example/v1beta1 "costCenter":"unassigned"
fresh   lab.p11-13.example/v1beta1 "costCenter":"unassigned"
legacy  lab.p11-13.example/v1alpha1
third   lab.p11-13.example/v1alpha1
```

The `legacy` and `third` objects are still stored at `v1alpha1`. Dropping the
version now would leave them unreadable, as step 11 shows on a second CRD.

### 9. Migrate, then verify the objects

A StorageVersionMigration rewrites every object of a resource at the current
storage version. It is a built-in API in `storagemigration.k8s.io/v1`. The
[storage version migration task][svm] describes it, and the [v1.37 blog
post][blog] says it is on by default in that release. The object is named
`p11-13-bookstoretenants` and targets the `bookstoretenants` resource in the
`lab.p11-13.example` group. The manifest is complete. A StorageVersionMigration
has no Pod spec, so the Pod baseline does not apply to it:

```yaml
apiVersion: storagemigration.k8s.io/v1
kind: StorageVersionMigration
metadata:
  name: p11-13-bookstoretenants
spec:
  resource:
    group: lab.p11-13.example
    resource: bookstoretenants
```

This is the lab's recommended order: `v1alpha1` is still served while the
migration runs. Before the migration, record the resource version of each
object. A changed resource version shows that the object was written:

```bash
kubectl -n p11-13-api get bookstoretenants.v1beta1.lab.p11-13.example -o custom-columns=NAME:.metadata.name,RV:.metadata.resourceVersion
```

<!-- gate: output -->
```text
NAME     RV
acme     655
fresh    654
legacy   642
third    627
```

Before the migration, `third` has no `costCenter`: reading that field alone
prints an empty line. Now apply the migration and wait for it to finish:

```bash
kubectl apply -f svm.yaml
```

<!-- gate: output -->
```text
storageversionmigration.storagemigration.k8s.io/p11-13-bookstoretenants created
```

```bash
kubectl wait --for=condition=Succeeded storageversionmigration.storagemigration.k8s.io/p11-13-bookstoretenants --timeout=300s
```

<!-- gate: output -->
```text
storageversionmigration.storagemigration.k8s.io/p11-13-bookstoretenants condition met
```

A migration that ends `Failed` never becomes `Succeeded`, so this
`kubectl wait` would run to its timeout. In the two failed runner runs it
did, and printed `timed out waiting for the condition`. Watch for `Failed=True`
too, as the `svm_wait` helper in step 11 does.

```bash
kubectl get storageversionmigration.storagemigration.k8s.io p11-13-bookstoretenants -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->
```text
Running=False MigrationCompleted
Succeeded=True StorageVersionMigrationSucceeded
```

The condition says the migration succeeded. The list in the CRD status is the
next thing to check:

```bash
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
```

<!-- gate: output -->
```text
["v1beta1"]
```

`storedVersions` now holds only `v1beta1`. A green condition and a shorter
list are not the whole check, though. Read the objects too:

```bash
stored
```

<!-- gate: output -->
```text
acme    lab.p11-13.example/v1beta1 "costCenter":"unassigned"
fresh   lab.p11-13.example/v1beta1 "costCenter":"unassigned"
legacy  lab.p11-13.example/v1beta1 "costCenter":"unassigned"
third   lab.p11-13.example/v1beta1 "costCenter":"unassigned"
```

All four objects are stored at `v1beta1`, and each has `costCenter` set to
`unassigned`. The resource versions show what the migration did:

```bash
kubectl -n p11-13-api get bookstoretenants.v1beta1.lab.p11-13.example -o custom-columns=NAME:.metadata.name,RV:.metadata.resourceVersion
```

<!-- gate: output -->
```text
NAME     RV
acme     655
fresh    654
legacy   677
third    678
```

```bash
kubectl -n p11-13-api get bookstoretenant.v1beta1.lab.p11-13.example third -o jsonpath='{.spec.costCenter}{"\n"}'
```

<!-- gate: output -->
```text
unassigned
```

`acme` and `fresh` were already at `v1beta1`, so their resource versions did
not change. `legacy` and `third` were stored at `v1alpha1`, and the migration
rewrote them. Their resource versions moved, and `third` now has its default.

**Deliberate:** a migration for a resource that does not exist ends in
`Failed`. The lab keeps this one to show what a failed migration reports. The
manifest is `svm-missing.yaml`, the same shape as the one above with
`resource: nosuchthings` and the name `p11-13-nosuchthings`:

```bash
kubectl apply -f svm-missing.yaml
```

<!-- gate: output -->
```text
storageversionmigration.storagemigration.k8s.io/p11-13-nosuchthings created
```

```bash
kubectl wait --for=condition=Failed storageversionmigration.storagemigration.k8s.io/p11-13-nosuchthings --timeout=120s
```

<!-- gate: output -->
```text
storageversionmigration.storagemigration.k8s.io/p11-13-nosuchthings condition met
```

```bash
kubectl get storageversionmigration.storagemigration.k8s.io p11-13-nosuchthings -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->
```text
Running=False MigrationCompleted
Failed=True StorageVersionMigrationFailed
```

```bash
kubectl delete storageversionmigration.storagemigration.k8s.io p11-13-nosuchthings
```

<!-- gate: output -->
```text
storageversionmigration.storagemigration.k8s.io "p11-13-nosuchthings" deleted
```

The lesson of this step is to check the objects as well as `storedVersions`.
The list is what the server records, and the objects are what a client reads.
A migration that reports success is only as good as the objects it leaves
behind.

### 10. Stop serving, then remove

Serving and storing are separate settings. `served: false` stops the API
server from answering requests at that version. It does not touch the stored
data. The lab changes one line in the CRD:

```bash
diff -u crd-3.yaml crd-4.yaml
```

<!-- gate: output -->
```text
@@ -14,7 +14,7 @@
     strategy: None
   versions:
     - name: v1alpha1
-      served: true
+      served: false
       storage: false
       deprecated: true
       deprecationWarning: "lab.p11-13.example/v1alpha1 BookstoreTenant is deprecated; use lab.p11-13.example/v1beta1"
```

Apply it and check both reads:

```bash
kubectl apply -f crd-4.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/bookstoretenants.lab.p11-13.example configured
```

```bash
kubectl get --raw /apis/lab.p11-13.example/v1alpha1/namespaces/p11-13-api/bookstoretenants
```

<!-- gate: output -->
```text
Error from server (NotFound): the server could not find the requested resource
```

```bash
kubectl -n p11-13-api get bookstoretenants.v1beta1.lab.p11-13.example -o name
```

<!-- gate: output -->
```text
bookstoretenant.lab.p11-13.example/acme
bookstoretenant.lab.p11-13.example/fresh
bookstoretenant.lab.p11-13.example/legacy
bookstoretenant.lab.p11-13.example/third
```

The `v1alpha1` path now returns `NotFound`. The four objects are still there,
and `v1beta1` still reads them. The CRD can stay in this state while clients
move off the version. A client that still uses `v1alpha1` gets an error,
which is the signal to fix it. Setting `served: true` again brings the
version back.

Removing the version is now accepted. The diff below shows the removal. The
removed block is long, so the middle of it is elided:

```bash
diff -u crd-4.yaml crd-5.yaml
```

<!-- gate: output -->
```text
@@ -13,93 +13,6 @@
   conversion:
     strategy: None
   versions:
-    - name: v1alpha1
-      served: false
# ...
-                      lastTransitionTime: { type: string, format: date-time }
     - name: v1beta1
       served: true
       storage: true
```

```bash
kubectl apply -f crd-5.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/bookstoretenants.lab.p11-13.example configured
```

```bash
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}'
```

<!-- gate: output -->
```text
v1beta1 served=true storage=true
```

```bash
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
```

<!-- gate: output -->
```text
["v1beta1"]
```

```bash
kubectl -n p11-13-api get bookstoretenants
```

<!-- gate: output -->
```text
NAME     TIER     REPLICAS   DOMAIN             AGE
acme     medium   2          acme.example.com   119s
fresh    medium   1                             106s
legacy   small    2          shop.example.com   119s
third    large    3                             119s
```

The final `storedVersions` is `["v1beta1"]`, and all four objects are still
there. The migration in step 9 made this possible. While `storedVersions`
still held `v1alpha1`, the apply in step 8 was refused.

An upgrade test is the check that a controller and its clients survive this
sequence against released versions of the API: the old controller, the new
controller and the same objects. It belongs to [11.14](14-controller-engineering-and-testing.md).

### 11. When storedVersions is trimmed too early

The lab's second CRD, `gadgets`, has one field, `color`, and the same two
versions. The lab writes three stages of it. `gadget-1.yaml` has only
`v1alpha1`, served and stored. `gadget-2.yaml`, shown below, has both
versions, with `v1beta1` as the storage version. `gadget-5.yaml` has only
`v1beta1`. The CRD is complete:

```yaml
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: gadgets.lab.p11-13.example
spec:
  group: lab.p11-13.example
  scope: Namespaced
  names: { plural: gadgets, singular: gadget, kind: Gadget, listKind: GadgetList }
  versions:
    - name: v1alpha1
      served: true
      storage: false
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                color: { type: string, maxLength: 16 }
    - name: v1beta1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                color: { type: string, maxLength: 16 }
```

Two objects are created at `v1alpha1`, then the storage version changes to
`v1beta1`:

```yaml
apiVersion: lab.p11-13.example/v1alpha1
kind: Gadget
metadata:
  name: red
  namespace: p11-13-api
spec:
  color: red
---
apiVersion: lab.p11-13.example/v1alpha1
kind: Gadget
metadata:
  name: blue
  namespace: p11-13-api
spec:
  color: blue
```

```bash
kubectl apply -f gadget-1.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/gadgets.lab.p11-13.example created
```

```bash
kubectl apply -f gadgets.yaml
```

<!-- gate: output -->
```text
gadget.lab.p11-13.example/red created
gadget.lab.p11-13.example/blue created
```

```bash
kubectl apply -f gadget-2.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/gadgets.lab.p11-13.example configured
```

```bash
kubectl get crd gadgets.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
```

<!-- gate: output -->
```text
["v1alpha1","v1beta1"]
```

The `stored` helper takes the plural of the resource. It shows that both
objects are still at `v1alpha1`:

```bash
stored gadgets
```

<!-- gate: output -->
```text
blue    lab.p11-13.example/v1alpha1
red     lab.p11-13.example/v1alpha1
```

**Deliberate:** the mistake this step shows is a hand edit of
`storedVersions`. The status subresource can be patched directly. The
[versioning page][versioning] uses a patch like this as the last step of its
manual procedure, after every object has been rewritten. The lab runs it
before any rewrite, then applies `gadget-5.yaml`, the CRD without
`v1alpha1`:

```bash
kubectl patch crd gadgets.lab.p11-13.example --subresource=status --type=merge -p '{"status":{"storedVersions":["v1beta1"]}}'
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/gadgets.lab.p11-13.example patched
```

```bash
kubectl apply -f gadget-5.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/gadgets.lab.p11-13.example configured
```

```bash
kubectl -n p11-13-api get gadgets.v1beta1.lab.p11-13.example
```

<!-- gate: output -->
```text
Error from server (StorageReadError): failed to read one or more gadgets.lab.p11-13.example from the storage: StorageError: corrupt object, Code: 7, Key: /registry/lab.p11-13.example/gadgets/p11-13-api/blue, ResourceVersion: 0, AdditionalErrorMsg: object not decodable revision=833: request to convert CR from an invalid group/version: lab.p11-13.example/v1alpha1 (and 1 more)
```

The CRD without `v1alpha1` was accepted, because `storedVersions` no longer
listed it. The two objects are still in etcd at `v1alpha1`, and the API server
cannot decode them any more. Reads of the `gadgets` resource now fail. The
objects are still in etcd, but nothing can read them through the API until
the version comes back.

The recovery puts the version back into the CRD and restores the list, so
that it says what the objects need. Then the migration runs. The migration
manifest, `svm-gadgets.yaml`, has the same shape as the one in step 9, with
`resource: gadgets` and the name `p11-13-gadgets`.

```bash
kubectl apply -f gadget-2.yaml
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/gadgets.lab.p11-13.example configured
```

```bash
kubectl patch crd gadgets.lab.p11-13.example --subresource=status --type=merge -p '{"status":{"storedVersions":["v1alpha1","v1beta1"]}}'
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/gadgets.lab.p11-13.example patched
```

```bash
kubectl -n p11-13-api get gadgets.v1beta1.lab.p11-13.example
```

<!-- gate: output -->
```text
NAME   AGE
blue   6s
red    6s
```

The script now waits 60 seconds. This is a precaution. The chapter's own
finding is that a migration applied soon after a change to the CRD failed in
2 of 4 runner runs, and the wait gives the controller manager time to settle
after the CRD change before it is asked to migrate. An earlier
recording of the recovery, run 6, had no wait and passed, so the wait is
not shown to be needed.

```bash
sleep 60
```

```bash
kubectl apply -f svm-gadgets.yaml
```

<!-- gate: output -->
```text
storageversionmigration.storagemigration.k8s.io/p11-13-gadgets created
```

The lab waits with a small helper, `svm_wait`, which polls the migration for
up to three minutes until it has `Succeeded=True` or `Failed=True`. The
`kubectl wait` line from step 9 only stops on `Succeeded`, so a `Failed`
migration would hold it to the timeout:

```bash
svm_wait() { local i=0; while [ $i -lt 180 ]; do kubectl get storageversionmigration.storagemigration.k8s.io "$1" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}' 2>/dev/null | grep -q 'Succeeded=True\|Failed=True' && return 0; sleep 3; i=$((i+3)); done; return 1; }
```

Then check the migration and the objects:

```bash
kubectl get storageversionmigration.storagemigration.k8s.io p11-13-gadgets -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
```

<!-- gate: output -->
```text
Running=False MigrationCompleted
Succeeded=True StorageVersionMigrationSucceeded
```

```bash
kubectl get crd gadgets.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
```

<!-- gate: output -->
```text
["v1beta1"]
```

```bash
stored gadgets
```

<!-- gate: output -->
```text
blue    lab.p11-13.example/v1beta1
red     lab.p11-13.example/v1beta1
```

Both objects are at `v1beta1` now, and the list says so. The order matters.
The list was trimmed before the objects were moved, and a read failed until
the version and the list were restored. The migration has to run while the
old version is still in the CRD and still in `storedVersions`.

**What the transcript does not show.** The failure of an immediate migration
is not in the transcript. It is described from the run logs. In two of the
four runner runs where the migration was applied after `served: false`, the
same end state appeared. The other two runs, with the same timing, passed. The
migration ended `Failed`, two objects were still stored at `v1alpha1`, and
dropping that version made them unreadable. That output is not committed with
the lab, and the failure was not reproduced on demand. The recorded order,
which migrates while the old version is still served and only then stops
serving, passed in runs 6 and 7. The [Cited, not run](#cited-not-run) section
links the run logs.

### 12. The footprint and the cleanup

The whole lab runs on one kind node, and it runs no Pod of its own. The
footprint of that node is small. Measure it with `docker stats` and check the
memory pressure of the host:

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' $(docker ps -q --filter label=io.x-k8s.kind.cluster)
```

<!-- gate: output -->
```text
NAME                      CPU %     MEM USAGE / LIMIT
bookstore-control-plane   11.73%    582.8MiB / 15.61GiB
```

Linux only: on macOS skip the pressure line, because `/proc/pressure` does
not exist there.

```bash
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=6
full avg10=0.00 avg60=0.00 avg300=0.00 total=6
```

The node used 582.8 MiB at that point, and both pressure lines are zero on
the averages. The lab then checks that nothing is left behind:

```bash
kubectl get ns p11-13-api 2>&1 | tail -1
```

<!-- gate: output -->
```text
Error from server (NotFound): namespaces "p11-13-api" not found
```

```bash
kubectl get crd bookstoretenants.lab.p11-13.example gadgets.lab.p11-13.example 2>&1 | tail -2
```

<!-- gate: output -->
```text
Error from server (NotFound): customresourcedefinitions.apiextensions.k8s.io "bookstoretenants.lab.p11-13.example" not found
Error from server (NotFound): customresourcedefinitions.apiextensions.k8s.io "gadgets.lab.p11-13.example" not found
```

```bash
kubectl get storageversionmigration.storagemigration.k8s.io 2>&1 | tail -1
```

<!-- gate: output -->
```text
No resources found
```

The namespace is gone, both CRDs are gone, and no migration is left.

## Cited, not run

The lab checks the parts of this chapter that it can check on a kind node. The
items below are claims this chapter makes from upstream sources, or runs that
were not committed. None of them is in the transcript, so each one names where
the claim comes from.

- **A conversion webhook for a change in schema that needs logic.** Step 5 of
  the hands-on in [11.02](02-operator-development.md) runs one. The change in
  this chapter is schema-only, so `conversion.strategy: None` is the right
  choice here. Source: the [versioning page][versioning].
- **`optionalOldSelf`, and ratcheting of transition rules.** Both are
  documented. The lab ratchets only rules and constraints that do not use
  `oldSelf`. Source: the [CRD page][crd], under validation ratcheting and
  `optionalOldSelf`.
- **Re-encrypting Secrets through a migration after a key rotation.** Re-encrypting
  Secrets needs an EncryptionConfiguration on the API server, which the
  guide's shared kind config does not set, so the lab does not run it. Source:
  the [storage version migration task][svm], which lists encryption at rest
  and key rotation as uses.
- **Pruning of a field through the version that lacks it, under
  `conversion: None`.** The lab adds `costCenter` to `v1beta1` only and does
  not write through `v1alpha1`. It was checked by hand on a kind v1.37.0 node
  with a throwaway CRD, not in the committed transcript. The CRD had a
  `v1alpha1` without `costCenter`, a `v1beta1` with it, strategy `None` and
  storage at `v1beta1`. An object created at `v1beta1` with
  `costCenter: cc1` read back through `v1alpha1` as `{"color":"red"}`. A
  merge patch of `color` through `v1alpha1` then left the stored object as
  `{"color":"blue"}`, and `costCenter` was gone. Source: the [field pruning
  section][crd-pruning] of the CRD page.
- **Ratcheting of a rule on a parent node.** The claim that a rule on `spec`
  is checked again when any sibling field changes was checked by hand on a
  kind v1.37.0 node with a throwaway CRD, not in the committed transcript.
  A rule on `spec` refused an update to a sibling field with `spec: Invalid
  value: a must be lowercase`. A status patch and a label update passed, with a
  warning. Source: the [CRD page][crd], under validation ratcheting.
- **A migration during a change to the CRD.** The v1.37 blog says that if
  `storedVersions` was not updated after a successful migration, the CRD
  changed during the migration and the migration should be retried. The lab
  did not provoke this. Source: the [v1.37 blog post][blog].
- **A migration applied after `served: false`.** Two of four runner runs
  failed this way, with the migration in state `Failed` and the message `does
  not support discovery operations: [update patch list]`. The other two
  succeeded, and all four applied the migration a few seconds after `served:
  false`. The failure is intermittent and is not reproduced on demand, so it
  is not in the committed transcript. The recorded order, migrate first and
  stop serving after, passed in both later runs. Run logs:
  [50309499582][run-5] and [50303929763][run-2]. The trim of
  `storedVersions` on a failed migration is the known upstream bug
  [kubernetes/kubernetes#143102][svm-issue], fixed by [#143103][svm-pr] in
  [v1.38.0][cl-138] and absent from the v1.37.0 to v1.37.4 changelogs. The
  explanation of the `Failed` state from `resourceversion.go` was read in the
  v1.37.0 source, not reproduced.
- **OLM v0 and OLM v1 installs, ClusterExtension upgrades and the CRD upgrade
  safety preflight.** The lab installs no operator. Source: the
  [operator-controller documentation][olm1], its [upgrade support
  page][olm-upgrade] and its [CRD upgrade safety page][olm-safety].
- **The out-of-tree `kube-storage-version-migrator`, and the manual rewrite,
  on clusters older than 1.37.** The v1.37 blog names both. The lab ran on
  1.37.0 only. Sources: the [v1.37 blog post][blog] and the [versioning
  page][versioning] for the manual rewrite.
- **Ratcheting on Kubernetes before 1.30.** The feature was alpha in 1.28 and
  is behind the `CRDValidationRatcheting` gate, so the gate has to be on. It
  became beta in 1.30 and stable in 1.33. Sources: [KEP-4008][ratchet-kep]
  and the [CRD page][crd].

## How it works under the hood

The API server does six things with a custom resource. Each one is a separate
step, and each one can be checked.

**CEL is compiled when the CRD is written.** A rule under
`x-kubernetes-validations` is compiled when the CRD is created or updated. A
rule that does not compile fails the CRD write, so a broken rule never reaches
a request. The same write also estimates the cost of every rule. An estimate
over the budget fails the write too. The estimate assumes the worst case when
a list or string has no bound, which is why the bounds in the Quick Reference
matter. Step 4 of the lab shows an unbounded `self.all(...)` refused at
`--dry-run=server`, and the same rule accepted once `maxItems` and `maxLength`
are set (evidence lines 217 to 245 of the [transcript][evidence]).

**The rule is evaluated per request.** At request time the rules run against
the object in the request. The interpreter stops a rule that runs too many
instructions. Because the rules run inside the API server, a rule needs no
webhook, and no webhook can be down for it to run.

**Ratcheting compares the old and the new object, field by field.** A rule
that fails on an object already in storage does not block an update, as long
as the update did not change the part of the object the rule covers. The
ratchet works per part. The server takes the old object and the new object,
finds the invalid parts, and refuses the update only when an invalid part was
changed. In the lab, a pattern violation that was already stored passed
silently on an update to an unrelated field. A rule violation that was already
stored passed with a `Warning:` line. Changing the broken field to another
invalid value was refused, and so was a new object with the same values. A
transition rule, one that uses `oldSelf`, is never ratcheted.

**Storage encodes at the storage version.** The API server writes each object
at the version named as the storage version. An update rewrites the object at
that version. A read from etcd is decoded and returned in the version the
client asked for. The object is not rewritten when it is read. That is the
reason a migration is needed at all: an object written at `v1alpha1` stays at
`v1alpha1` until something updates it. Step 7 shows it with `stored`, which
reads the bytes from etcd.

**`storedVersions` is kept by the API server, and the migrator trims it.** The
API server adds a version to `status.storedVersions` each time that version is
marked as the storage version. It does not remove a version by itself. After a
StorageVersionMigration, the migrator rewrites every object and updates
`storedVersions` so that only the preferred version remains. In the lab, the
value after the migration was `["v1beta1"]` (step 9). Do not take the trim as
a sign that the objects moved: on 1.37.x a failed migration can trim the list
too, which is a known bug fixed in v1.38.0 ([#143102][svm-issue]). In two of the four runner runs that applied
the migration right after `served: false`, the list went from
`["v1alpha1","v1beta1"]` to `["v1beta1"]` while the migration ended
`Failed`, and two objects were still stored at `v1alpha1`. Read the objects,
as the `stored` helper does.

**The migrator rewrites each object through an update, so only objects stored
at the old version get a new resourceVersion.** The rewrite is an update
through the API. In step 9, `acme` and `fresh` were already at `v1beta1`, and
their resourceVersions did not change. `legacy` and `third` were stored at
`v1alpha1`, and their resourceVersions moved from 642 and 627 to 677 and 678
(evidence lines 506 to 545).

## Production notes

> **In production:** version the CRD like a built-in API. Give it a version
> policy, deprecation warnings and a removal sequence before the first change,
> not after the first breaking one. Clients and controllers depend on the
> version names in the same way they depend on `apps/v1`.

> **In production:** check the objects, not only `storedVersions`. The field
> says which versions the API server has ever stored, and a person can edit
> it. It does not say that every object is readable. Before you remove a
> version, read the objects and confirm that each one reads. On a cluster
> where you can reach etcd, read the stored `apiVersion` as the lab's
> `stored` helper does. On one where you cannot, list every object of the
> resource through the new version and check that none of them errors.

> **In production:** migrate before you stop serving. The order is migrate
> first, check the objects, then set `served: false`, then remove the
> version. The lab's recorded order passed in both of its later runs. The
> other order failed 2 of 4 times with the same timing each time. The
> `storedVersions` trim that followed is a known 1.37.x bug
> ([#143102][svm-issue], fixed in v1.38.0), and the `Failed` state matches a
> stale REST mapper in the migrator's source, so treat this order as the safe
> one. Do not count on a fast or a slow start to avoid it. On any release
> before 1.38.0, check the objects, not only `storedVersions`. The versioning
> page lists `served: false` earlier.

> **In production:** never patch `storedVersions` by hand without a rewrite.
> Trimming the field before the objects are rewritten leaves objects that the
> API server cannot read. The lab did this on purpose (evidence lines 714 to
> 722). Reads then return `StorageReadError`, and the objects are unreadable
> until the version is put back and the migration runs. An unreadable object
> is an availability problem: a controller that cannot list the objects cannot
> reconcile them.

> **In production:** tighten by adding constraints that do not use `oldSelf`.
> A new rule with no `oldSelf` is ratcheted, so the objects already stored
> keep working while new writes must pass. A transition rule is never
> ratcheted, so it is checked on every update that reaches its node, even for
> objects created before the rule existed. Add one only when old objects can
> satisfy it.

> **In production:** bound every list and string that a rule iterates. Set
> `maxItems` on each list and `maxLength` on each string that a rule reads.
> Without a bound the cost estimate assumes the worst case, and the CRD write
> is refused when the estimate is over budget. The bound is also the limit on
> the work a single request can make the API server do.

> **In production:** on a managed control plane, the cluster version decides
> the path. On 1.37 the StorageVersionMigration API is served and the migrator
> runs in the control plane, and the API is on by default. On an older
> cluster you cannot count on the API,
> so you either install the out-of-tree migrator or rewrite the objects by
> hand with a script that reads and writes each one. Check the server version
> with the cluster provider before you plan a removal.

> **In production:** Helm and GitOps need the CRD to land before anything that
> uses it. Helm installs the files in a chart's `crds/` directory once, before
> the templates, and never upgrades or deletes them, so a CRD change needs its
> own step. For the packaging side, see
> [07.01](../07-delivery/01-packaging-helm.md). For the ordering of
> applications in a GitOps tool, see
> [07.04](../07-delivery/04-gitops-argocd.md).

> **In production:** OLM v1 has a CRD upgrade safety preflight. It blocks
> removing a stored version, changing the scope, removing a field, adding a
> required field and changing a field's type. It also blocks tightening an
> existing field: new enum restrictions, a raised minimum or lowered maximum,
> new min/max constraints, and added or changed defaults. Ratcheting lets the
> API server accept such a schema, but OLM v1 refuses the upgrade unless the
> check is off or the change goes into a new version ([OLM safety
> page][olm-safety]). Treat it as a second gate after
> your own review, not a replacement for it. It can be switched off with
> `.spec.install.preflight.crdUpgradeSafety.enforcement: None`, so check that
> the setting is not off. The concepts are in
> [08.05](../08-day-2-operations/05-operators-and-crds.md).

## Quick Reference

A CRD has no Pod in it, so the baseline from Part 01 does not apply. The
manifest below is complete and can be applied as it is. It has a cross-field
rule, a transition rule and bounded lists.

```yaml
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: tenants.platform.example.com
spec:
  group: platform.example.com
  scope: Namespaced
  names:
    kind: Tenant
    listKind: TenantList
    plural: tenants
    singular: tenant
  versions:
    - name: v1beta1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              required: ["tenantName", "replicas", "maxReplicas", "owners"]
              x-kubernetes-validations:
                - rule: "self.replicas <= self.maxReplicas"
                  message: "replicas must not exceed maxReplicas"
                  reason: FieldValueInvalid
                  fieldPath: ".replicas"
              properties:
                tenantName:
                  type: string
                  maxLength: 63
                  x-kubernetes-validations:
                    - rule: "self == oldSelf"
                      message: "tenantName is immutable"
                replicas:
                  type: integer
                  minimum: 0
                maxReplicas:
                  type: integer
                  minimum: 0
                owners:
                  type: array
                  maxItems: 10
                  items:
                    type: string
                    maxLength: 253
                  x-kubernetes-validations:
                    - rule: "self.all(o, size(o) > 0)"
                      message: "owner names must not be empty"
```

Read the `storedVersions` field of a CRD. The command below reads the value
from the lab's CRD. Use the name of your own CRD in its place.

```bash
kubectl get crd bookstoretenants.lab.p11-13.example -o jsonpath='{.status.storedVersions}{"\n"}'
```

Start a migration for one group and resource. This is the lab's manifest, with
its own names, and it is complete. Use your group and resource in its place.

```yaml
apiVersion: storagemigration.k8s.io/v1
kind: StorageVersionMigration
metadata:
  name: p11-13-bookstoretenants
spec:
  resource:
    group: lab.p11-13.example
    resource: bookstoretenants
```

Wait for the migration to succeed. The command and its output are the lab's.

```bash
kubectl wait --for=condition=Succeeded storageversionmigration.storagemigration.k8s.io/p11-13-bookstoretenants --timeout=300s
```

<!-- gate: output -->
```text
storageversionmigration.storagemigration.k8s.io/p11-13-bookstoretenants condition met
```

If the migration ends `Failed`, this command runs to its timeout. Also
check for `Failed=True`.

The removal checklist, in the order the lab recommends. Do not skip a step.

1. Move every client and controller to the new version, and confirm it.
2. Make the new version the storage version. Run a migration while the old
   version is still served, and wait for `Succeeded=True`.
3. Confirm that `status.storedVersions` now holds only the new version.
4. Read the objects and confirm that each one reads, and that each is stored
   at the new version.
5. Set `served: false` on the old version. Keep it in the CRD for now. A
   client that still uses the old version now gets an error, so you can revert
   by setting `served: true`.
6. Drop the old version from `spec.versions` and remove any webhook conversion
   that existed only for it.

## Test your understanding

**1. A teammate removes the `self == oldSelf` rule from `tenantName`, because
it blocks a fix. What changes, and what does the CRD still protect?**

<details markdown="1">
<summary>Show the answer</summary>

Any principal that can update a `Tenant` can now change `tenantName`. Other
objects that refer to the old name, such as a controller's state or an access
decision keyed on the name, can then point at the wrong tenant. That is an
integrity risk. The CRD still checks types, lengths and the cross-field rule,
but nothing guards the identity field. The rule is CEL, so it needs no webhook
and cannot be skipped by a webhook that is down. Removing the rule to make one
update pass is the wrong fix. If the field really must change, create a new
object and migrate the references.

</details>

**2. A new CEL rule on the `owner` field, with no `oldSelf`, is added to a
CRD. An object stored before the rule existed has an `owner` that breaks it.
Which updates pass?**

<details markdown="1">
<summary>Show the answer</summary>

An update that leaves `owner` as it is passes, with a `Warning:` line in
the response. An update that changes `owner` to another value that still
breaks the rule is refused. An update that makes the rule true passes. A new
object with the same value is refused. The rule does not use `oldSelf`, so
ratcheting applies to it. The rule sits on the field it guards, so an edit to
a sibling field does not bring it back. A rule written on `spec` itself would
be checked again whenever any field under `spec` changed.

</details>

**3. `status.storedVersions` shows only `v1beta1`. Why is that not enough to
drop `v1alpha1`?**

<details markdown="1">
<summary>Show the answer</summary>

The field is a record of the versions the API server has stored, and it can be
edited by hand. The lab trimmed it on purpose before the objects were
rewritten, then dropped the old version from the CRD (evidence lines 714 to
722). The stored objects then became unreadable. The field also says nothing
about whether each object can be read at the version you are removing. Read
every object at each version you are removing, and confirm that each one
reads, before you remove the version.

</details>

**4. A teammate starts the migration right after setting `served: false` on
the old version. Why does the lab migrate first instead?**

<details markdown="1">
<summary>Show the answer</summary>

Because the migrate-first order passed in both runs where it was used, and the
other order failed in two of four runner runs. In those two runs a migration
applied after `served: false` ended `Failed`, with the message `does not
support discovery operations: [update patch list]`, and two objects were still
stored at `v1alpha1`. The other two runs, with the same timing, passed, so the
failure is intermittent. The trim of `storedVersions` on a failed migration is a known 1.37.x bug,
[kubernetes/kubernetes#143102][svm-issue], fixed in v1.38.0 by
[#143103][svm-pr]. The `Failed` state itself matches a stale REST mapper in
the migrator's source (read in v1.37.0, not reproduced). The v1.37 blog also says you
cannot safely drop serving support until every resource in storage has been
rewritten. The order is the thing to rely on.

</details>

**5. A rule iterates `owners` and has no bound on the list. What happens when
the CRD is applied?**

<details markdown="1">
<summary>Show the answer</summary>

The API server estimates the cost of the rule when the CRD is written. With no
bound it assumes the worst case, and if that estimate is over the budget the
write is refused. The lab showed this with an unbounded `self.all(...)` rule
at `--dry-run=server`. The same rule passed once `maxItems` and `maxLength`
were set (evidence lines 217 to 245). Set `maxItems` on every list and
`maxLength` on every string that a rule reads.

</details>

**6. The `tenantName` rule is `self == oldSelf`, and the field is optional. A
user unsets it and then sets it again. Does the rule run on each step?**

<details markdown="1">
<summary>Show the answer</summary>

No. A transition rule does not run when an optional field goes from unset to
set or from set to unset, and it never runs on create. The rule can be
bypassed through that path. `optionalOldSelf: true` makes the rule always run,
with `oldSelf` treated as optional, and the CRD page also suggests a
transition rule on the parent node to catch a field being added or removed.
Neither was run in the lab. For a field that must not change, make the field
required, or use one of those two and test the path.

</details>

## Further reading

- **Kubernetes, CustomResourceDefinitions** ([page][crd]): the validation
  rules, the cost budget, ratcheting and the status subresource.
- **Kubernetes, CRD versioning** ([page][versioning]): the storage version,
  `storedVersions`, the conversion strategies and the removal sequence.
- **Kubernetes, storage version migration task** ([page][svm]): the
  StorageVersionMigration manifest, how to read its conditions and the integer
  resource version it needs.
- **Kubernetes blog, "Kubernetes v1.37: Storage Version Migration Enabled by
  Default"**, 2026-08-31 ([post][blog]): the GA announcement, the encryption
  and key rotation use, and the note about retrying a migration that
  overlapped a CRD change.
- **kubernetes/kubernetes#143102 and #143103** ([issue][svm-issue], [fix][svm-pr]):
  a failed StorageVersionMigration trimmed `status.storedVersions`. Fixed in
  [v1.38.0][cl-138], not in the v1.37.0 to v1.37.4 changelogs.
- **KEP-4008, CRD validation ratcheting** ([KEP][ratchet-kep]): the design of
  ratcheting and its exceptions.
- **KEP-4192, Move Storage Version Migrator in-tree** ([KEP][kep4192]): the
  alpha, beta and stable steps for the migrator.
- **Kubernetes API conventions** ([document][api-conv]): the spec and status
  split and conditions. For when to use a custom resource rather than a
  ConfigMap, see the [custom resources concept page][cr-concept].
- **OLM v1 documentation** ([operator-controller][olm1]): the ClusterExtension
  model and the upgrade rules, and the note that there is no concrete
  migration path from v0.
- **Rosso et al., _Production Kubernetes_, ch.11, "Building Platform
  Services"**: operators as the building blocks of an internal platform, the
  build-vs-buy boundary, versioning, and operating an operator you ship. It
  is the same book [11.02](02-operator-development.md) cites for the operator
  side.

[crd]: https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definitions/
[versioning]: https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/
[svm]: https://kubernetes.io/docs/tasks/manage-kubernetes-objects/storage-version-migration/
[blog]: https://kubernetes.io/blog/2026/08/31/kubernetes-v1-37-storage-version-migration-ga/
[ratchet-kep]: https://www.kubernetes.dev/resources/keps/4008/
[kep4192]: https://www.kubernetes.dev/resources/keps/4192/
[api-conv]: https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md
[cr-concept]: https://kubernetes.io/docs/concepts/extend-kubernetes/api-extension/custom-resources/
[olm1]: https://operator-framework.github.io/operator-controller/
[olm-upgrade]: https://operator-framework.github.io/operator-controller/concepts/upgrade-support/
[olm-safety]: https://operator-framework.github.io/operator-controller/concepts/crd-upgrade-safety/
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50315977965
[svm-issue]: https://github.com/kubernetes/kubernetes/issues/143102
[svm-pr]: https://github.com/kubernetes/kubernetes/pull/143103
[cl-138]: https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.38.md
[run-2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50303929763
[run-5]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50309499582
[evidence]: ../examples/security-lab/evidence/11-13.txt
[lk-declarative]: ../00-foundations/06-declarative-api-model.md#list-types-and-merge-keys
[lk-status]: ../00-foundations/06-declarative-api-model.md
[crd-pruning]: https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definitions/#field-pruning
[lk-security]: ../05-security/07-admission-control-and-policy-as-code.md
