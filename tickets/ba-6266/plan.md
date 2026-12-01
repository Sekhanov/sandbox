# BA-6266 — Migrate Reporting Service Kafka to aks-dev1-data-eastus (dev1)

## Context
- Epic BA-6267: the old dev Kafka clusters on alfa, bravo and charlie shut down at the end of January 2027. All dev services must use the new Kafka on `aks-dev1-data-eastus` by the end of 2026.
- New rules: use the mTLS port only (`kafka-mtls-eastus-data.aks.dev1.intapp.com:9096`) with our own `KafkaUser`. Every topic and consumer group needs an ACL. The unauthenticated ports 9093/9094 will be disabled.
- Scope (decided):
  - Only `reporting-management-service` on `aks-dev1-alfa-eastus`. The pod stays on alfa; only its Kafka connection moves.
  - sisense-logging/filebeat (`:9094`) is out of scope. It belongs to BA-6265.
  - No mirroring was requested for reporting topics. They start empty.
  - dev1 has no charlie (sandbox) deployment of RS, so the `data-sandbox` Kafka is not needed.
- Facts from Slack #dev1-data-kafka-migration:
  - Topic names stay the same on the data cluster. `KAFKA_CLUSTER_NAME=k8s-dev-us-east-1` does not change.
  - Pods outside the data cluster cannot use reflected secrets. They read the KafkaUser cert from the shared Kafka Key Vault (App Config key `shared.vaults.kafka.name`) through CSI. This needs the `KafkaUsersKeyVaultSecretsUser` role via service-catalog-infra (example: PR 142959 for universal-audit-service).
  - The data cluster has Strimzi `kafka.strimzi.io/v1`. `v1beta2` manifests fail.
  - After a messaging PR merges, DevOps (Yevhen Kunnykov) must sync `kafka-users-aks-dev1-data-eastus` and `kafka-topics-aks-dev1-data-eastus`.
  - Producers that RS depends on have not moved yet: CDS (still alfa only as of Nov 13, mirrored with offsets), IDM (topics declared in PR 151590, producer date open) and TMS.

## RS Kafka surface (from `src/main/resources/application-msg.yml`)
| Binding | Topic | Dir | Group |
|---|---|---|---|
| tms-tenant-input | `k8s-dev-us-east-1-tms-tenant` | read | **anonymous** |
| user/role/group-input-spring2 | `…-production-{user,role,group}-event` | read | `reporting-management-service` |
| idm-service-account-input/output | `…-production-reporting-defaultserviceaccount-event` | read + write (retry) | `reporting-management-service` |
| subscription-input/output | `…-production-reporting-settings-event` | read (anonymous) + write (retry) | anonymous on input |

Pitfall: anonymous bindings make Spring create `anonymous.<uuid>` groups, so that every pod receives every message. The ACL must be a **prefix** ACL on group `anonymous.`. Do not add a fixed group, because that would change the broadcast behaviour.

## Steps

### 0. Discovery (read-only, before any PR)
- Find where the broker list and Kafka SSL settings come from today. They are not in our 3 repos. Check the running pod's env vars and volumes (`kubectl -n reporting get pod <rms-pod> -o yaml`, look for `SPRING_CLOUD_STREAM_KAFKA*`, `KAFKA*`, `ssl`) and the Azure App Config / Key Vault values. The result decides where the new broker address and cert settings go.
- Check the truststore. Yevhen says the mTLS CA is the same root CA that is in the base image. Confirm that `openjdk17-alpine:1.0.0` trusts it. If it does not, also mount the CA from the Key Vault.
- In the `DevOps_SharedServices/messaging` repo:
  - Check whether the alfa folders declare `reporting-*` topics or a reporting KafkaUser.
  - Check whether IDM PR 151590 already declares `…-reporting-defaultserviceaccount-event` on data.
  - Find who produces `…-reporting-settings-event`.
  - Find the exact Key Vault secret names that the KafkaUser PushSecret creates (pattern `kafka-<user>-<cluster>--user-crt/--user-key`).
- Ask in the channel whether the CDS mirror also syncs offsets for group `reporting-management-service`. If it does not, the group starts with no offsets and Spring's default for a named group is `earliest`. RS would then replay all mirrored user/role/group history.

### 1. messaging repo (DevOps_SharedServices) — PR
- `kafka-user/users/aks-dev1-data-eastus/reporting-management-service.yaml` (copy the structure of an existing user, for example `authz-service`). Set PushSecret to the Kafka Key Vault. ACLs:
  - Read + Describe on the 6 topics in the table above.
  - Write on the 2 `reporting-*` topics.
  - Read on group `reporting-management-service` (literal) and on group `anonymous.` (prefix).
- `kafka-topic/aks-dev1-data-eastus/`: add the `reporting-defaultserviceaccount-event` and `reporting-settings-event` KafkaTopics (`kafka.strimzi.io/v1`) unless their producer team already declared them. Copy partitions and retention from alfa.
- After the merge, ask DevOps to sync users and topics.

### 2. service-catalog-infra (DevOps) — PR
- Grant `KafkaUsersKeyVaultSecretsUser` in dev1 to the RS workload identity. The pod already has the label `azure.workload.identity/use: "true"`. Use PR 142959 as the pattern.

### 3. reporting-helm-charts — `charts/reporting-management-service`
- New `templates/kafka-secretproviderclass.yaml`. It is rendered only when `kafka.mtls.enabled` is set. It uses the CSI Azure KV provider with the vault from `AzureAppConfig.shared.vaults.kafka.name` (check that the key exists in the injected values) and the workload identity. It mounts the user cert and key, plus the CA if step 0 shows that it is needed.
- `templates/deployment.yaml`: add the CSI volume and its volumeMount, both behind the same flag. qa1/sand/prod stay unchanged until their migration.

### 4. reporting-service — Kafka mTLS client config
- kafka-clients 3.0.x (Spring Boot 2.6.15) accepts PEM keystores. Add these binder settings to `application-k8s.yml`, enabled only when the cert is mounted:
  - `ssl.keystore.type: PEM`, `ssl.keystore.certificate.chain` / `ssl.keystore.key` (read from the mounted files or from a synced secret's env vars, depending on how step 3 mounts them)
  - `security.protocol: SSL`
- Keep `ssl.endpoint.identification.algorithm` empty, as it is now (see the comment in `application.yml:152`).
- Where the broker address goes depends on step 0. If it comes from App Config or env, override it only for dev1 to `kafka-mtls-eastus-data.aks.dev1.intapp.com:9096`.
- Gate the offset start for CDS bindings on the step 0 answer. If no offsets are synced, set `startOffset: latest` for the `reporting-management-service` group bindings during cutover. The SyncCdsScheduler batch sync fills any gap.

### 5. reporting-argo-applications — `configs/dev1/reporting-management-service/aks-dev1-alfa-eastus.yaml`
- Set `kafka.mtls.enabled: true`, the broker override (if it is env-based) and the image tag that has the step 4 change.

### 6. Cutover (dev1)
- Order: steps 1 → 2 → sync by DevOps → 3/4/5 merged → ArgoCD sync of `reporting-management-service-aks-dev1-alfa-eastus-reporting`.
- RS is a consumer of the CDS, IDM and TMS topics. CDS data is mirrored, so RS can switch before CDS moves its producer. For the IDM and TMS topics there is no mirror: RS receives events on data only after those producers move. Post the RS switch date in the channel and keep track of the IDM and TMS dates. Until those producers move, `SyncCdsScheduler` still covers user/group sync, but tenant provisioning and service-account events from TMS and IDM will not reach RS.

## Verification
- Unit and integration tests: `! ./gradlew test` (the user runs it; per CLAUDE.md, not through the Bash tool).
- Run `helm template` for the chart with the dev1 values, and with the qa1 values to confirm their output does not change.
- After the dev1 sync:
  - RS logs show `SSL handshake` with no errors and partitions assigned for every binding.
  - No `TopicAuthorizationException` or `GroupAuthorizationException`.
  - The `/reporting/ready` endpoint is green.
- Grafana Strimzi dashboard (data cluster): consumer groups `reporting-management-service` and `anonymous.*` are present and their lag is near 0.
- Functional checks:
  - Change a user in CDS for tenant `alpha` and check that it reaches Sisense.
  - Trigger a reporting-settings event (or the retry publish path) and confirm that RS consumes it.
- Hubble is not needed, because RS stays on alfa. If the connection is refused, check alfa egress to `:9096`.

## Open items to raise in #dev1-data-kafka-migration
- Owner of the `reporting-settings-event` producer, and whether `reporting-defaultserviceaccount-event` is declared on data.
- Whether the CDS mirror syncs offsets for `reporting-management-service`.
- Cutover dates for the IDM and TMS producers.

---

## Step 0 findings (2026-12-01)

**messaging repo** (`DevOps_SharedServices/messaging`, read via `az rest`)
- None of the repo's files mention `reporting`. RS never had a KafkaUser or KafkaTopic on alfa.
- **All 6 RS topics are already declared on data** by other teams. Step 1 shrinks to **only the KafkaUser**:
  - `kafka-topic/aks/dev1/aks-dev1-data-eastus/techfoundation-tms.yaml` declares:
    - `k8s-dev-us-east-1-tms-tenant`
    - `k8s-dev-us-east-1-production-reporting-settings-event`
    - `k8s-dev-us-east-1-production-reporting-defaultserviceaccount-event`

    It does this through a `$subscriptions` list that includes `reporting`. **TMS** produces the settings events too.
  - `kafka-topic/aks/dev1/aks-dev1-data-eastus/techfoundation-cds.yaml` declares `k8s-dev-us-east-1-production-{user,role,group}-event`.
- Path of the user file: `kafka-user/users/aks/dev1/aks-dev1-data-eastus/reporting-management-service.yaml`. Format: `name`, `authentication.type: tls`, `acls: |` (see `authz-service.yaml`).
- The chart creates the PushSecret automatically. Key Vault secret names:
  - `kafka-reporting-management-service-data--user-crt`
  - `kafka-reporting-management-service-data--user-key`
  - CA: `kafka-cluster-clients-ca-cert-data--ca-crt`
- Vault: `AzureAppConfig.shared.vaults.kafka.name`.

**service-catalog-infra** (`DevOps/service-catalog-infra`)
- `/src/dev1/subscription.hcl:655`: add `"KafkaUsersKeyVaultSecretsUser"` to `reporting-management-service`. PR 142959 made the same one-line change for `universal-audit-service`.

**Helm pattern to copy**
- `Integrate_OPIS/integrate-opis-argo-applications:/helm/opis-atom-cloud/templates/secretproviderclass-kafka.yaml` is a `SecretProviderClass` (provider azure, `usePodIdentity: "false"`). It has:
  - objects `user.crt`, `user.key` and `ca.crt` (via `objectAlias`)
  - `clientID` from AzureAppConfig and `keyvaultName: AzureAppConfig.shared.vaults.kafka.name`
- For RS, `clientID` = `AzureAppConfig.reporting.reporting_management_service.azuread_application.application_id`. It is already used in `serviceaccount.yaml`.

**Still open**
- Where the current broker list and SSL settings come from: the pod spec has no Kafka env vars or volumes. This needs the `kubectl exec ... env` output.

## Step 0 — final findings (2026-12-01)

- The current Kafka config comes from the platform `global-configs-dev` ConfigMap, mounted at `/app/config`. Spring loads `./config/application-msg.properties` from it:
  - `intapp.platform.messaging.kafkaHost=kafka-cluster-kafka-bootstrap.kafka.svc.cluster.local:9093` (in-cluster unauthenticated TLS port)
  - `spring.cloud.stream.kafka.binder.brokers=${intapp.platform.messaging.kafkaHost}`
  - `spring.kafka.properties.security.protocol=SSL`
  - `autoCreateTopics=false`
- Truststore: JVM `cacerts` from the base image (`KEYSTORE` env).
- kafka-clients 3.0.2 supports PEM keystores.

## Revised approach — no reporting-service code change
The env vars below take precedence over the ConfigMap. The chart sets them only when `kafka.mtls.enabled` is true:
- `INTAPP_PLATFORM_MESSAGING_KAFKAHOST` = `kafka.mtls.brokers`
- `SPRING_CONFIG_IMPORT=optional:configtree:/app/kafka-cert/`: the mounted `user.crt` / `user.key` files become properties
- `SPRING_KAFKA_PROPERTIES_SSL_KEYSTORE_TYPE=PEM`, `..._CERTIFICATE_CHAIN=${user.crt}`, `..._KEY=${user.key}`

## Changes prepared
| Repo | Change | Status |
|---|---|---|
| reporting-helm-charts (`ba-6266`) | `values.yaml` `kafka.mtls`; new `templates/kafka-secretproviderclass.yaml`; CSI volume, mount and env in `deployment.yaml` | done locally; dev1 render OK, qa1 render identical to main |
| reporting-argo-applications (`ba-6266`) | `configs/dev1/.../aks-dev1-alfa-eastus.yaml`: `kafka.mtls.enabled: true`, `brokers: kafka-mtls-eastus-data.aks.dev1.intapp.com:9096` | done locally |
| messaging | `kafka-user/users/aks/dev1/aks-dev1-data-eastus/reporting-management-service.yaml` | done locally on `ba-6266`; kafka-user chart render OK |
| service-catalog-infra | add `KafkaUsersKeyVaultSecretsUser` | done locally on `ba-6266` (`src/dev1/subscription.hcl:655`) |

## Rollout order
1. messaging PR merged, then DevOps syncs `kafka-users-aks-dev1-data-eastus`. Check that both secrets exist in the Kafka KV.
2. service-catalog-infra PR merged and applied.
3. Merge helm + argo, then sync the ArgoCD app `reporting-management-service-aks-dev1-alfa-eastus-reporting`.

Rollback: set `kafka.mtls.enabled: false` in the argo config.

## Risks to check on the first deploy
- TLS handshake: does the broker cert on `:9096` chain to the root CA in `cacerts`? If you see PKIX errors, mount `kafka-cluster-clients-ca-cert-data--ca-crt` and set the truststore to PEM.
- Offsets: group `reporting-management-service` starts with no offsets. On topics that CDS mirrors with history, the binder default for a named group is `earliest`, so RS may replay old user/role/group events. Ask DevOps whether the CDS mirror syncs this group's offsets.
- TMS / IDM producers: until they move to data, RS gets no tenant, settings or service-account events on dev1.
