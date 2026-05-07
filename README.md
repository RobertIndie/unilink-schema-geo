# Build Schema Registry Geo Replication with SN UniLink Schema

This guide shows how to use **SN UniLink Schema** to build **active-standby, asynchronous geo replication** for Kafka Schema Registry across two StreamNative KSN/UFK clusters.

The examples use placeholders instead of environment-specific values. Replace every `<...>` value before running the commands.

## Placeholder Reference

| Placeholder | Meaning |
| --- | --- |
| `<org-namespace>` | The StreamNative organization namespace where the clusters, secrets, and UniLinkSchema resources live. |
| `<cluster-a-schema-registry-url>` | Schema Registry URL for cluster A, usually `https://<cluster-a-dns-name>/kafka`. |
| `<cluster-b-schema-registry-url>` | Schema Registry URL for cluster B, usually `https://<cluster-b-dns-name>/kafka`. |
| `<cluster-a-ref>` | Cluster resource name or reference for cluster A, used as `destClusterRef` when cluster A is the standby destination. |
| `<cluster-b-ref>` | Cluster resource name or reference for cluster B, used as `destClusterRef` when cluster B is the standby destination. |
| `<schema-sync-secret-name>` | Kubernetes Secret name used by UniLinkSchema to authenticate to the source Schema Registry. |
| `<schema-registry-admin-token>` | Admin API key token that can read and register schemas in the source Schema Registry. |
| `<pool-member-of-standby-cluster>` | Pool member where the standby cluster runs. Required when creating the UniLink Schema credential Secret. |

## Architecture

UniLinkSchema replicates schemas from the current **active** Schema Registry to one or more **standby** Schema Registries.

Key behavior:

- Replication is **asynchronous** and runs incrementally, typically once per minute.
- Only one Schema Registry should accept writes at a time.
- Standby registries are intended for reads. When UniLinkSchema manages a destination, the destination Schema Registry is put into import mode, so producer auto-registration should not be used there.
- Active-active schema writes are not supported.
- Schema deletions are not replicated.

For a production setup, expose a stable Schema Registry endpoint through a proxy or traffic switch. During failover, move that endpoint from the old active cluster to the promoted standby cluster.

## Prerequisites

- Two KSN/UFK clusters in different regions or availability zones.
- SNCloud clusters and `snctl` configured. Follow the [StreamNative Cloud Quick Start](https://docs.streamnative.io/cloud/get-started/quickstart-console) to create the required StreamNative Cloud instances and clusters, service account/API key, tenants, namespaces, and CLI setup.
- Control plane access to create `UniLinkSchema`.
- Data plane access to create credential `Secret` resources and inspect sync pods/logs.
- An admin API key token for the active cluster Schema Registry.
- `snctl`, `curl`, and `jq` installed locally.

## Get Schema Registry URLs

Build each Schema Registry URL from the cluster service DNS:

```bash
https://<cluster-dns-name>/kafka
```

Set local variables for the walkthrough:

```bash
export CLUSTER_A="<cluster-a-schema-registry-url>"
export CLUSTER_B="<cluster-b-schema-registry-url>"
export TOKEN="<schema-registry-admin-token>"

export AUTH_HEADER="Authorization: Bearer $TOKEN"
export JSON_HEADER="Content-Type: application/vnd.schemaregistry.v1+json"
```

## Create the UniLink Schema Credential Secret

Create a Secret that UniLinkSchema can use to authenticate to the **source** Schema Registry. The Secret belongs to the same organization namespace and points to the pool member of the **standby** cluster where the sync workload will run.

```yaml
apiVersion: cloud.streamnative.io/v1alpha1
kind: Secret
metadata:
  name: <schema-sync-secret-name>
  namespace: "<org-namespace>"
data:
  apiKey: public
  apiSecret: "<schema-registry-admin-token>"
poolMemberRef:
  name: "<pool-member-of-standby-cluster>"
  namespace: "<org-namespace>"
```

Apply it:

```bash
snctl apply -f <schema-sync-secret-file>
```

## Configure Active to Standby Replication

Start with cluster A as the active Schema Registry and cluster B as standby.

The root [schema-a2b.yaml](/Volumes/rbt/code/sn/schema-geo/schema-a2b.yaml) file is the reusable template:

```yaml
apiVersion: cloud.streamnative.io/v1alpha1
kind: UniLinkSchema
metadata:
  name: schema-a2b
  namespace: "<org-namespace>"
spec:
  destClusterRef: "<cluster-b-ref>"
  sourceSchemaRegistry:
    url: "<cluster-a-schema-registry-url>"
    secretRef: "<schema-sync-secret-name>"
  subjectMappings:
    - subjects: ".*"
      destinationPrefix: ""
```

Apply it:

```bash
snctl apply -f schema-a2b.yaml
```

After it is created, UniLinkSchema starts a sync workload in the standby cluster data plane. The pod name uses this shape:

```text
<unilink-schema-name>-unilinkschemas-<suffix>
```

## Register Test Schemas on the Active Cluster

These subjects and schemas are safe examples for validating replication:

```bash
export SUBJECT_A="public.default.subject-a"
export SUBJECT_B="subject-b"
export SUBJECT_C="subject-c"
export SUBJECT_D="abc.def.subject-d"

export SCHEMA_A_V1='{"type":"record","name":"SubjectA","fields":[{"name":"id","type":"string"}]}'
export SCHEMA_A_V2='{"type":"record","name":"SubjectA","fields":[{"name":"id","type":"string"},{"name":"name","type":"string","default":""}]}'
export SCHEMA_A_V3='{"type":"record","name":"SubjectA","fields":[{"name":"id","type":"string"},{"name":"name","type":"string","default":""},{"name":"age","type":"int","default":0}]}'
export SCHEMA_A_V4='{"type":"record","name":"SubjectA","fields":[{"name":"id","type":"string"},{"name":"name","type":"string","default":""},{"name":"age","type":"int","default":0},{"name":"email","type":"string","default":""}]}'
export SCHEMA_B_V1='{"type":"record","name":"SubjectB","fields":[{"name":"id","type":"string"}]}'
export SCHEMA_C_V1='{"type":"record","name":"SubjectC","fields":[{"name":"id","type":"string"}]}'
export SCHEMA_D_V1='{"type":"record","name":"SubjectD","fields":[{"name":"id","type":"string"}]}'
```

Create schemas on cluster A:

```bash
curl -X POST "$CLUSTER_A/subjects/$SUBJECT_A/versions" \
  -H "$AUTH_HEADER" \
  -H "$JSON_HEADER" \
  --data "{\"schema\":$(jq -Rs . <<<"$SCHEMA_A_V1")}"

curl -X POST "$CLUSTER_A/subjects/$SUBJECT_A/versions" \
  -H "$AUTH_HEADER" \
  -H "$JSON_HEADER" \
  --data "{\"schema\":$(jq -Rs . <<<"$SCHEMA_A_V2")}"

curl -X POST "$CLUSTER_A/subjects/$SUBJECT_A/versions" \
  -H "$AUTH_HEADER" \
  -H "$JSON_HEADER" \
  --data "{\"schema\":$(jq -Rs . <<<"$SCHEMA_A_V3")}"

curl -X POST "$CLUSTER_A/subjects/$SUBJECT_B/versions" \
  -H "$AUTH_HEADER" \
  -H "$JSON_HEADER" \
  --data "{\"schema\":$(jq -Rs . <<<"$SCHEMA_B_V1")}"

curl -X POST "$CLUSTER_A/subjects/$SUBJECT_C/versions" \
  -H "$AUTH_HEADER" \
  -H "$JSON_HEADER" \
  --data "{\"schema\":$(jq -Rs . <<<"$SCHEMA_C_V1")}"
```

Wait at least one sync interval(1 minute), then compare the two registries:

```bash
./dump-schema-registry-md.sh "$CLUSTER_A" cluster-a-schemas.yaml "$TOKEN"
./dump-schema-registry-md.sh "$CLUSTER_B" cluster-b-schemas.yaml "$TOKEN"
diff -u <(sed '1,2d' cluster-a-schemas.yaml) <(sed '1,2d' cluster-b-schemas.yaml)
```

An empty diff means the schemas visible in both registries match.

## Fail Over from Cluster A to Cluster B

When cluster A is unavailable, promote cluster B to active:

1. Move the stable Schema Registry endpoint or proxy from cluster A to cluster B.
2. Stop replication from the failed active cluster.
3. Start replication from the new active cluster to the standby cluster.

Switch UniLinkSchema direction:

```bash
snctl delete -f schema-a2b.yaml
snctl apply -f schema-b2a.yaml
```

The root [schema-b2a.yaml](/Volumes/rbt/code/sn/schema-geo/schema-b2a.yaml) file mirrors the direction:

```yaml
apiVersion: cloud.streamnative.io/v1alpha1
kind: UniLinkSchema
metadata:
  name: schema-b2a
  namespace: "<org-namespace>"
spec:
  destClusterRef: "<cluster-a-ref>"
  sourceSchemaRegistry:
    url: "<cluster-b-schema-registry-url>"
    secretRef: "<schema-sync-secret-name>"
  subjectMappings:
    - subjects: ".*"
      destinationPrefix: ""
```

Register additional schemas on the new active cluster B:

```bash
curl -X POST "$CLUSTER_B/subjects/$SUBJECT_A/versions" \
  -H "$AUTH_HEADER" \
  -H "$JSON_HEADER" \
  --data "{\"schema\":$(jq -Rs . <<<"$SCHEMA_A_V4")}"

curl -X POST "$CLUSTER_B/subjects/$SUBJECT_D/versions" \
  -H "$AUTH_HEADER" \
  -H "$JSON_HEADER" \
  --data "{\"schema\":$(jq -Rs . <<<"$SCHEMA_D_V1")}"
```

Wait at least one sync interval, then verify again:

```bash
./dump-schema-registry-md.sh "$CLUSTER_A" cluster-a-schemas-failover.yaml "$TOKEN"
./dump-schema-registry-md.sh "$CLUSTER_B" cluster-b-schemas-failover.yaml "$TOKEN"
diff -u <(sed '1,2d' cluster-a-schemas-failover.yaml) <(sed '1,2d' cluster-b-schemas-failover.yaml)
```

## Recover Back to Cluster A

After cluster A is healthy and should become active again:

1. Make sure schemas written to cluster B have replicated back to cluster A.
2. Move the stable Schema Registry endpoint or proxy back to cluster A.
3. Switch UniLinkSchema back to A to B.

```bash
snctl delete -f schema-b2a.yaml
snctl apply -f schema-a2b.yaml
```

## Operational Notes

- Create one UniLinkSchema per standby cluster if you have more than one standby.
- Use a separate credential Secret per source cluster if the promoted active cluster uses a different API key.
- Do not write schemas to both clusters at the same time. UniLinkSchema is for active-standby replication, not conflict resolution.
- Deleting subjects or schema versions on the active cluster does not delete them from standby clusters.
- Keep generated verification files such as `cluster-a-schemas.yaml` and `cluster-b-schemas.yaml` free of secrets before sharing them.
