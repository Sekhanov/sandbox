# BA-6266 — Migrate Reporting Service to the aks-dev1-data-eastus Kafka

- Ticket: https://intapp.atlassian.net/browse/BA-6266
- Epic: BA-6267
- Related epic: SHS-323
- Slack: #dev1-data-kafka-migration
- Status (2026-12-01): changes are ready locally on branch `ba-6266` in all 4 repos. Nothing is committed or pushed.

---

## 1. Why this change is needed

- The dev Kafka clusters on `alfa`, `bravo` and `charlie` shut down at the **end of January 2027**. All dev services must use the new Kafka on `aks-dev1-data-eastus` by the **end of 2026**. QA, sand and prod follow later with the same steps.
- The new Kafka allows **only mTLS** on `kafka-mtls-eastus-data.aks.dev1.intapp.com:9096`. Each service needs:
  - its **own KafkaUser** (a client certificate);
  - **ACLs** for every topic and consumer group it uses. Anything without an ACL stops working.
- The unauthenticated ports 9093/9094 will be disabled.

### How Reporting Service (RS) uses Kafka today (checked on the dev1 pod)
- RS (`reporting-management-service`) runs on `aks-dev1-alfa-eastus`. **The pod stays on alfa; only its Kafka connection moves.**
- The Kafka settings do **not** come from our repos. They come from the ConfigMap `global-configs-dev`.
  - **Mount:** our chart mounts it at `/app/config`, as a projected volume in [`charts/reporting-management-service/templates/deployment.yaml`](https://dev.azure.com/intappdevops/Reporting/_git/reporting-helm-charts?path=/charts/reporting-management-service/templates/deployment.yaml) (`global-configs-{{ .Values.environment }}`). `environment: dev` comes from [`appsets/dev1/reporting-apps/reporting-management-service-dev1.yaml`](https://dev.azure.com/intappdevops/Reporting/_git/reporting-argo-applications?path=/appsets/dev1/reporting-apps/reporting-management-service-dev1.yaml).
  - **Owner:** unknown. The ConfigMap is not defined in our repos, and ADO code search finds nothing for `global-configs-dev`. It already exists in the `reporting` namespace.
  - **Content:** we read it in the running pod with `kubectl exec ... grep /app/config`. Spring Boot loads `./config/application-msg.properties` from it:
  - `intapp.platform.messaging.kafkaHost=kafka-cluster-kafka-bootstrap.kafka.svc.cluster.local:9093`: the in-cluster **unauthenticated** TLS port, which is going away
  - `spring.cloud.stream.kafka.binder.brokers=${intapp.platform.messaging.kafkaHost}`
  - `spring.kafka.properties.security.protocol=SSL`, `autoCreateTopics=false`
- Truststore: the JVM `cacerts` from the base image. There is no client certificate today.
- All Kafka beans (`TenantListener`, `CdsMessageListener`, `IdmMessageListener`, `SubscriptionMessageListener` and the 2 retry publishers) are enabled by `MessagingBootstrapConfigurer`. It enables them only when `spring.cloud.stream.kafka.binder.brokers` is set.

### RS topics (from `reporting-service/src/main/resources/application-msg.yml`)
| Topic | RS does | Consumer group | Declared on data by |
|---|---|---|---|
| `k8s-dev-us-east-1-tms-tenant` | read | anonymous (one per pod) | TMS (`techfoundation-tms.yaml`) |
| `k8s-dev-us-east-1-production-{user,role,group}-event` | read | `reporting-management-service` | CDS (`techfoundation-cds.yaml`) |
| `k8s-dev-us-east-1-production-reporting-defaultserviceaccount-event` | read + write (retry) | `reporting-management-service` | TMS |
| `k8s-dev-us-east-1-production-reporting-settings-event` | read + write (retry) | anonymous | TMS |

All 6 topics are already **declared** for the data cluster in the messaging repo (`master` @ `29ebe011`), so **we create no topics**. Sources:
- [`kafka-topic/aks/dev1/aks-dev1-data-eastus/techfoundation-tms.yaml`](https://dev.azure.com/intappdevops/DevOps_SharedServices/_git/messaging?path=/kafka-topic/aks/dev1/aks-dev1-data-eastus/techfoundation-tms.yaml), added in PR 153842:
  - line 31: `tms-tenant`
  - line 59: `<scope>-<subscription>-settings-event`
  - line 70: `<scope>-<subscription>-defaultserviceaccount-event`

  `reporting` is in the `$subscriptions` list (line 13), and dev uses the scope `production` (line 7).
- [`kafka-topic/aks/dev1/aks-dev1-data-eastus/techfoundation-cds.yaml`](https://dev.azure.com/intappdevops/DevOps_SharedServices/_git/messaging?path=/kafka-topic/aks/dev1/aks-dev1-data-eastus/techfoundation-cds.yaml): `production-user-event` (line 15), `production-role-event` (line 17) and `production-group-event` (line 21), for env `dev` (line 7).
- Check: `helm template kafka-topic ./kafka-topic --set spec.destination.cluster=aks-dev1-data-eastus` renders all 6 KafkaTopics with the exact RS topic names.
- **Not checked:** whether the topics exist on the cluster. The ArgoCD sync of `kafka-topics-aks-dev1-data-eastus` is manual, so a declared topic may not be created yet. This is now an item in next steps.

---

## 2. Approach

1. Create a KafkaUser for RS on the data cluster, with ACLs for the 6 topics and the consumer groups.
2. Strimzi issues the user certificate. The messaging chart pushes it to the shared Kafka Key Vault. RS runs on alfa, so it can't use reflected secrets: those work only inside the data cluster. **It reads the cert from the Key Vault through the CSI driver.** For that, the RS workload identity needs the `KafkaUsersKeyVaultSecretsUser` role.
3. Point RS at the new broker and add the client cert. **No reporting-service code change is needed:** env vars take precedence over the ConfigMap's `application-msg.properties`, so the chart sets them for dev1 only.
4. Everything sits behind a chart flag, `kafka.mtls.enabled`, so qa1, sand and prod stay unchanged until their own migration.

---

## 3. Repositories and changes (branch `ba-6266` in each)

### 3.1 messaging (DevOps) — KafkaUser
https://dev.azure.com/intappdevops/DevOps_SharedServices/_git/messaging

New file: `kafka-user/users/aks/dev1/aks-dev1-data-eastus/reporting-management-service.yaml`
- `name: reporting-management-service`, `authentication.type: tls`
- ACLs:
  - **Describe + Read** on `tms-tenant` and the `production-{user,role,group}-event` topics (consumer-only).
  - **Describe + Read + Write** on `production-reporting-settings-event` and `production-reporting-defaultserviceaccount-event`. Write is there because RS republishes to them on retry (`Retryable*Publisher`).
  - **Group Read** on `reporting-management-service` (literal).
  - **Group Read** on `anonymous.` (**prefix**). Spring Cloud Stream gives the `tms-tenant` and `settings-event` inputs a random group `anonymous.<uuid>` per pod, so every pod receives every event. A fixed group would break that, so we keep anonymous groups and allow them by prefix.
- The chart creates the PushSecret, which writes `kafka-reporting-management-service-data--user-crt` and `--user-key` to the Kafka Key Vault.
- Checked: `helm template ./kafka-user --set spec.destination.cluster=aks-dev1-data-eastus` renders the KafkaUser with 8 ACLs, plus the PushSecret with the expected keys.

### 3.2 service-catalog-infra (DevOps) — Key Vault access
https://dev.azure.com/intappdevops/DevOps/_git/service-catalog-infra

`src/dev1/subscription.hcl:655`, product `reporting`:
```diff
-        reporting-management-service : ["ReportingKeyVaultSecretsUser", "ReportingStorageBlobDataContributor"],
+        reporting-management-service : ["ReportingKeyVaultSecretsUser", "ReportingStorageBlobDataContributor", "KafkaUsersKeyVaultSecretsUser"],
```
Why: this lets the RS workload identity read its KafkaUser cert from the shared Kafka Key Vault. PR 142959 made the same change for `universal-audit-service`.

### 3.3 reporting-helm-charts — cert mount and Kafka config
https://dev.azure.com/intappdevops/Reporting/_git/reporting-helm-charts

`charts/reporting-management-service/`:
- `values.yaml`: new block `kafka.mtls.enabled: false`, `kafka.mtls.brokers: ~`. Off by default.
- New `templates/kafka-secretproviderclass.yaml`, rendered only when the flag is on:
  - an Azure CSI `SecretProviderClass` that mounts `kafka-reporting-management-service-data--user-crt` as `user.crt` and `--user-key` as `user.key`;
  - vault: `AzureAppConfig.shared.vaults.kafka.name`;
  - identity: `AzureAppConfig.reporting.reporting_management_service.azuread_application.application_id`, the same one `serviceaccount.yaml` already uses.

  The pattern is copied from OPIS `secretproviderclass-kafka.yaml`.
- `templates/deployment.yaml`, only when the flag is on:
  - adds the CSI volume `kafka-cert`, mounted at `/app/kafka-cert/`;
  - adds these env vars:

    | Env var | Purpose |
    |---|---|
    | `INTAPP_PLATFORM_MESSAGING_KAFKAHOST` = `kafka.mtls.brokers` | Overrides the in-cluster host from `global-configs`. The broker list resolves from it. |
    | `SPRING_CONFIG_IMPORT=optional:configtree:/app/kafka-cert/` | Turns the mounted files into Spring properties `user.crt` and `user.key`. |
    | `SPRING_KAFKA_PROPERTIES_SSL_KEYSTORE_TYPE=PEM` | Tells kafka-clients (3.0.2, which supports PEM) to read a PEM keystore. |
    | `SPRING_KAFKA_PROPERTIES_SSL_KEYSTORE_CERTIFICATE_CHAIN=${user.crt}` | The client certificate. |
    | `SPRING_KAFKA_PROPERTIES_SSL_KEYSTORE_KEY=${user.key}` | The private key. |

  `security.protocol=SSL` and the truststore (`cacerts`) stay as they are now.
- Checked: `helm template` renders correctly for dev1. The **qa1 output is identical to `main`**.

### 3.4 reporting-argo-applications — enable for dev1
https://dev.azure.com/intappdevops/Reporting/_git/reporting-argo-applications

`configs/dev1/reporting-management-service/aks-dev1-alfa-eastus.yaml`:
```yaml
kafka:
  mtls:
    enabled: true
    brokers: kafka-mtls-eastus-data.aks.dev1.intapp.com:9096
```
`KAFKA_CLUSTER_NAME` stays `k8s-dev-us-east-1`, because topic names don't change on the data cluster.

### Not changed
- **reporting-service**: no code change (see section 2).
- **sisense-logging / filebeat**: it also uses the old Kafka on `:9094`. That belongs to BA-6265 (Sisense migration).
- **Charlie / `data-sandbox` Kafka**: RS has no charlie deployment in dev1.

---

## 4. Next steps

### 4.1 Before the PRs
- [ ] Confirm that the 6 RS topics **exist on the data cluster**, not only in the repo. Use one of these:
  - check the ArgoCD app `kafka-topics-aks-dev1-data-eastus` (synced, with these KafkaTopics present);
  - ask DevOps.

  PR 153842, which added the TMS topics, merged only recently.
- [ ] Ask in #dev1-data-kafka-migration: **does the CDS mirror sync the offsets of group `reporting-management-service`?** If it doesn't, the group starts with no offsets and the binder default (`earliest`) makes RS replay all mirrored user, role and group history. In that case:
  - either ask DevOps to sync the offsets;
  - or accept the replay (the events are idempotent updates; check this);
  - or set `startOffset: latest` for the cutover.
- [ ] Ask TMS and IDM for their dates to move their producers to data. Until then, RS gets **no tenant, settings or service-account events** on dev1. The CDS user and group sync still works through `SyncCdsScheduler`.

### 4.2 PRs and rollout (in this order)
1. [ ] **messaging** PR to `master`: commit `feat(kafka-user): add reporting-management-service user on dev1 data`. Ask DevOps to review in #dev1-data-kafka-migration. After the merge, ask them to **sync `kafka-users-aks-dev1-data-eastus`**. Check that both `kafka-reporting-management-service-data--user-*` secrets exist in the Kafka Key Vault.
2. [ ] **service-catalog-infra** PR to `main`. After the merge, check that it is applied (Terraform), so the role is active.
3. [ ] **reporting-helm-charts** and **reporting-argo-applications** PRs. Merge them only after steps 1 and 2. Then **sync the ArgoCD app** `reporting-management-service-aks-dev1-alfa-eastus-reporting`.

### 4.3 Verification on dev1
- [ ] The pod starts, the CSI volume mounts, and `/app/kafka-cert/user.crt` and `user.key` exist.
- [ ] In the logs: no `SSLHandshakeException`/PKIX errors, no `TopicAuthorizationException`/`GroupAuthorizationException`, and partitions are assigned for every binding. `/reporting/ready` is green.
- [ ] Grafana (Strimzi, data cluster): the consumer groups `reporting-management-service` and `anonymous.*` exist and their lag is near 0.
- [ ] Functional checks:
  - Change a user in CDS for tenant `alpha` and check that it reaches Sisense.
  - Check that a settings or default-service-account event is consumed, once TMS and IDM produce on data.
- [ ] **If a PKIX/handshake error appears:** the broker cert doesn't chain to the `cacerts` root. Add `kafka-cluster-clients-ca-cert-data--ca-crt` to the `SecretProviderClass` and set a PEM truststore (`SPRING_KAFKA_PROPERTIES_SSL_TRUSTSTORE_TYPE=PEM` + location).
- [ ] **If the env vars don't bind** (for example, the keystore is ignored): move the 3 `ssl.keystore.*` settings into the app config instead, as a fallback.

**Rollback:** set `kafka.mtls.enabled: false` in the dev1 argo config and sync. RS goes back to the old in-cluster Kafka while that still exists.

### 4.4 Later environments (same steps)
- qa1, then sand and prod, when DevOps announces their data clusters. For each one:
  - a KafkaUser in that env's messaging folder (topic prefixes change, for example `k8s-qa-us-east-1-…`);
  - the role in that env's `subscription.hcl`;
  - `kafka.mtls` in that env's argo config.
