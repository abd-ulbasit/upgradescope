# Security policy

## No version is supported

upgradescope is archived (December 2026). v0.3.1 is the last release. There
will be no security fixes, for any version.

| Version | Supported |
|---|---|
| all, including 0.3.1 | no |

The binary and the image keep the Go toolchain and libraries they were built
with. Advisories published later stay unfixed. The knowledge base is frozen
too.

## Reporting a vulnerability

There is nowhere to report one. GitHub's private vulnerability reporting is
not available on an archived repository, and issues and pull requests are
read-only.

**What to do:** stop using upgradescope, or fork it (Apache-2.0) and fix it in
your fork. [pluto](https://github.com/FairwindsOps/pluto) and
[kube-upgrade-check](https://github.com/runtimez-com/kube-upgrade-check) are alternatives.

If you run the in-cluster agent, uninstall it, or set
`rbac.helmSecrets=false`
([uninstall](docs/operations/uninstall.md)).

## What the in-cluster agent can access

The chart's ClusterRole
(`deploy/chart/templates/rbac.yaml`, every rule explained in the
[security model](https://abd-ulbasit.github.io/upgradescope/operations/security-model-and-rbac/))
grants the agent's ServiceAccount:
- `get`/`list` on namespaces, nodes and pods, on `persistentvolumes` and
  `storageclasses` (the in-tree volume plugins, one paged list of each per
  collection), and on each group/resource the embedded knowledge base
  flags as deprecated or removed (generated into
  `files/kb-rbac-rules.yaml`; its `networking.k8s.io` rule also covers the
  `ingressclasses` list that add-on detection reads); no wildcards and no
  `watch`;
- `get` on the `/version` and `/metrics` endpoints;
- with `rbac.helmSecrets=true` (the default), cluster-wide `get`/`list` on
  Secrets and ConfigMaps, for Helm release detection. RBAC cannot filter
  them by label or type, so the agent can read **every** Secret and
  ConfigMap; treat its token as privileged. `rbac.helmSecretsNamespaces`
  replaces both rules with a Role (`get`/`list` on Secrets and
  ConfigMaps) and a RoleBinding in each namespace it lists, so the agent
  reads every Secret and ConfigMap of those namespaces only, and Helm
  releases elsewhere are not assessed. `rbac.helmSecrets=false` removes
  both rules;
- with `agent.manageCRD=true` (the default), `get`/`update`/`patch` on the
  one CRD `clusterreadinesses.upgradescope.basit.engineer` (by `resourceNames`; no
  `create`);
- `get`/`list`/`create` on `clusterreadinesses`, and `update`/`patch` on
  the object named `agent.crName` and its `status` (by `resourceNames`).

The agent writes only its own `ClusterReadiness` object and, with
`manageCRD`, that CRD, except that `create` on `clusterreadinesses` cannot
be limited by name, so it can create a ClusterReadiness under any name (it
never deletes one).

## The server

`serve` without a read credential leaves the read API open. Its request limits,
and what they do not cover, are described in
[docs/operations.md](docs/operations.md#memory-and-request-limits).
