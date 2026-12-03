# BA-6266 — Migrate Reporting Service to the aks-dev1-data-eastus Kafka

- Ticket: https://intapp.atlassian.net/browse/BA-6266 (epic BA-6267, related SHS-323)
- Slack: #dev1-data-kafka-migration
- Status (2026-12-03): all 5 repos have a `ba-6266` branch. reporting-helm-charts is not committed yet; the other 4 are pushed.

## Why

- The old dev Kafka clusters (alfa, bravo, charlie) shut down at the end of January 2027. Dev services must move to the Kafka on `aks-dev1-data-eastus` by the end of 2026.
- The new Kafka accepts only mTLS on `kafka-mtls-eastus-data.aks.dev1.intapp.com:9096`. Each service needs its own KafkaUser (client cert) and an ACL for every topic and consumer group it uses.
  - Host: messaging `kafka-cluster/helm/kafka-cluster/values.aks-dev1-data-eastus.yaml:46`. Port: listener `extmtls` in `templates/kafka.yaml:153`.
- RS stays on alfa; only its Kafka connection moves. A pod outside the data cluster reads its cert from the shared Kafka Key Vault through CSI. Yevhen confirmed this in [Slack](https://intappx.slack.com/archives/C0C8P1TS0Q0/p1792673542705689); authz-service and opis-atom-cloud already do it.
- Today RS gets its Kafka address from the ConfigMap `global-configs-dev` (`/app/config/application-msg.properties`, in-cluster port 9093, owner unknown). We override it with an env var instead of editing that file.
- All 6 RS topics are already declared on the data cluster by their owners (TMS: `techfoundation-tms.yaml`, CDS: `techfoundation-cds.yaml`). We create no topics and need no mirroring.

## Changes

| Repo | Change | Why |
|---|---|---|
| [messaging](https://dev.azure.com/intappdevops/DevOps_SharedServices/_git/messaging) | New `kafka-user/users/aks/dev1/aks-dev1-data-eastus/reporting-management-service.yaml`: TLS KafkaUser; Read on the 4 consumed topics, Read+Write on the 2 `reporting-*` topics (retry republish); one prefix group ACL `reporting-management-service` | Creates the RS client cert. The chart's PushSecret writes it to the Kafka Key Vault as `kafka-reporting-management-service-data--user-crt` / `--user-key`. The prefix covers the shared group and the per-pod groups. |
| [service-catalog-infra](https://dev.azure.com/intappdevops/DevOps/_git/service-catalog-infra) | `src/dev1/subscription.hcl:655`: `KafkaUsersKeyVaultSecretsUser` added to `reporting-management-service` | Lets the RS pod identity read its cert from the Kafka Key Vault. That is the identity the pod runs as (`serviceaccount.yaml`). |
| [reporting-service](https://dev.azure.com/intappdevops/Reporting/_git/reporting-service) | `application-msg.yml`: `tms-tenant-input` and `subscription-input` use the group `${spring.application.name}-${HOSTNAME:${random.uuid}}` instead of `anonymous.<uuid>`, plus `startOffset: latest` | The group name is ours (matches the prefix ACL; no team allows `anonymous.`). The pod name keeps the group across container restarts, so no events are missed. `latest` stops a new pod from replaying the topic: the binder starts named groups from `earliest`, anonymous ones from `latest`. |
| [reporting-helm-charts](https://dev.azure.com/intappdevops/Reporting/_git/reporting-helm-charts) | New `templates/kafka-secretproviderclass.yaml` (cert + key from the Kafka Key Vault, workload identity). `deployment.yaml`: CSI volume at `/app/kafka-cert/` and env vars `INTAPP_PLATFORM_MESSAGING_KAFKAHOST` (from required `kafka.brokers`), `SPRING_CONFIG_IMPORT=configtree`, PEM keystore. No on/off flag. | Gives the pod its cert and points Spring at the new broker without a code change. qa1/sand/prod stay on chart tag `v2026.5.0`. |
| [reporting-argo-applications](https://dev.azure.com/intappdevops/Reporting/_git/reporting-argo-applications) | `configs/dev1/reporting-management-service/aks-dev1-alfa-eastus.yaml`: `kafka.brokers: kafka-mtls-eastus-data.aks.dev1.intapp.com:9096` | dev1 uses chart `main` and needs the broker address. |

## Open issues in the branches

- **dev2 is on chart `main`** (`appsets/dev2/.../reporting-management-service-dev2.yaml:42`). After the helm merge its render fails (`kafka.brokers is required`). The dev2 pin to `reporting-management-service-v2026.5.0` is not on the branch.
- **Image tag:** the argo branch has `2026.11.1-dev.11`, but `main` already has `2026.11.1-ba-6266.10`. Merging would roll back the image. Set it to the image with the new groups.
- **Key Vault name may not reach the chart.** authz-service needs `extraAppConfigKeys: shared.vaults.kafka.name` to get it. Our appset has no such annotation. Check on dev1 that `keyvaultName` is not empty.
- **Truststore:** we rely on JVM `cacerts`. Other teams also mount `kafka-cluster-clients-ca-cert-data--ca-crt`. On a PKIX error, add the CA and a PEM truststore.
- Stale comments in the messaging KafkaUser: "anonymous groups" (tms-tenant) and `<uuid>` (should be `<pod-name>`).

## Next steps

1. Fix the open issues above. Commit and push reporting-helm-charts.
2. Open PRs. Merge messaging + service-catalog-infra first, then ask DevOps (Yevhen) to sync `kafka-users-aks-dev1-data-eastus` and check that the 6 topics exist.
3. Merge reporting-service, build the image, then helm + argo. Sync `reporting-management-service-aks-dev1-alfa-eastus-reporting`.
4. Verify on dev1: SSL handshake OK, no `TopicAuthorization`/`GroupAuthorization` errors, `/reporting/ready` green, groups visible with `kafkactl get consumer-groups` (data cluster), a CDS user change reaches Sisense.
5. Ask in Slack: does the CDS mirror sync offsets for group `reporting-management-service` (else it replays from `earliest`)? When do TMS and IDM producers move to data? Until then RS gets no tenant or service-account events.
6. Rollback: pin the dev1 appset to chart `reporting-management-service-v2026.5.0`, set the previous image tag and sync. The old Kafka works until the end of January 2027.
7. Later: qa1/sand/prod repeat the same steps per env.
