# whlab Ansible lane: AAP 2.6 install, config as code, rulebooks, remediation

Everything on the on-prem side of the webhook reference lab. It installs Red Hat Ansible Automation
Platform (AAP) 2.6 on the single RHEL 9 VM `vm-whlab-aap`, configures Event-Driven Ansible (EDA) so
Grafana alerting and IRM webhooks can reach it three ways, and ships the playbook that acts on them.
The frozen design is `../PLAN.md`. Nothing here touches Azure, Grafana, Entra or Red Hat accounts.

| Path | What |
| --- | --- |
| `playbooks/install.yml` | Prepares the VM, unpacks the installer, runs the containerized installer (growth topology), fetches the installer CA |
| `playbooks/configure.yml` | Config as code in three plays (tags `platform`, `controller`, `eda`) |
| `playbooks/check-de.yml` | Proves a decision environment image can import `azure.servicebus` |
| `playbooks/verify.yml` | Read-only: event stream counters, URLs and activation status |
| `playbooks/remediate.yml` | The job template playbook: logs each alert and restarts `whlab-demo.service` |
| `files/whlab-demo.service` | The demo systemd unit that gets restarted |
| `rulebooks/servicebus.yml`, `eventstream.yml`, `eventstream_irm.yml` | The three rulebooks |
| `decision-environment/` | ansible-builder definition, only needed if the supported image lacks `azure-servicebus` |
| `tests/events/*.json` | Sample events in the exact shape the controller job receives (`ansible_eda.event`) |
| `inventory/hosts.example.yml`, `inventory/group_vars/all/` | Inventory example, non-secret defaults, and secrets read from the environment |
| `env.example` | The `WHLAB_*` variables to export (values live in the credentials tree, never here) |
| `justfile` | The task surface: `just --list` |

## How to run

1. Collections. Create an Automation Hub offline token (console.redhat.com, Automation Hub, Connect to Hub) and
   export it as `ANSIBLE_GALAXY_SERVER_AUTOMATION_HUB_CERTIFIED_TOKEN`, then `just setup`.
2. Secrets. `cp env.example env.local`, fill it in from the credentials tree, `set -a; . ./env.local; set +a`.
3. Inventory. `cp inventory/hosts.example.yml inventory/hosts.yml`. Set the SSH key path.
4. Tunnels, each in its own terminal: `just tunnel-ssh` (127.0.0.1:2222) and `just tunnel-https` (127.0.0.1:8443).
   They use `az network bastion tunnel`, which needs Bastion Standard with native client support (PLAN.md has it).
5. `just install`. Expect 30 to 60 minutes. Then entitle AAP (see "By hand").
6. `just check-de`. If it fails, build `decision-environment/` (instructions in its `execution-environment.yml`),
   push it, and set `eda_de_image`.
7. Put the contents of this `ansible/` directory at the root of a Git repository the VM can clone, and set
   `WHLAB_PROJECT_URL`. AAP projects need Git, so this step is unavoidable.
8. `just configure`, then `just verify`.

Outputs for the other lanes land in `artifacts/` (gitignored): `event-stream-paths.json` (the `es-alerting-path` and
`es-irm-path` values for APIM and Application Gateway) and `aap-ca.crt` (the trusted root for the Application Gateway
backend pool).

## Inputs

All read from the environment (see `env.example`): Red Hat registry service account, AAP admin, database and service
user passwords (12+ characters), installer tarball path or URL, optional subscription manifest, SSH key for the controller
job, Git project URL (and a token if private), the Service Bus listen connection string, the HMAC secret and the IRM token.
The HMAC secret must equal Grafana's `alerting_hmac_secret`. The IRM token must equal the value IRM sends in
`Authorization` for `whlab-irm-c`.

## What the event looks like (looked up in source, not assumed)

| Path | Source | Grafana JSON lives at | Other fields |
| --- | --- | --- | --- |
| A and B-queue | `ansible.eda.azure_service_bus` (ansible/event-driven-ansible v2.13) | `event.body` | `event.meta.message_id` only |
| B and C alerting | event stream (aap_eda `ExternalEventStreamViewSet`) | `event.payload` | `event.meta.endpoint`, `eda_event_stream_name`, `headers` |
| IRM | event stream | `event.payload.alert_group.*` | same |

The Service Bus plugin tries `json.loads` on the message body and falls back to a string, so a non-JSON message gives
`event.body` as text and no rule matches (tested: it is suppressed, not an error). It also completes the message straight
after queuing the event, before any rule runs.

## Decisions

- **Supported decision environment first, custom one as a prepared fallback.** The collection's `requirements.txt` lists
  `azure-servicebus`, so the supported image should carry it, but I could not pull the image (no registry login). `check-de.yml`
  answers it on the VM in one command. The fallback layers `azure-servicebus` and `aiohttp` on the supported image rather
  than starting from `de-minimal`, so nothing else changes. The ansible-builder definition validates (`just de-validate`).
- **Event stream UUIDs are fixed in group_vars.** The `ansible.eda.event_stream` module accepts `uuid`, so the URL path
  `/eda-event-streams/api/eda/v1/external_event_stream/<uuid>/post/` is known before AAP exists and the APIM and Application
  Gateway work does not have to wait. A UUID identifies, the credential authenticates.
- **`forward_events: true` is set explicitly.** The module default is false, which leaves the stream in test mode: AAP receives
  and shows events but never forwards them to the activation. It is the first thing to check if nothing fires.
- **HMAC credential: sha256, hex, header `x-grafana-alerting-signature`, no prefix.** Matches Grafana's documented scheme
  (hex HMAC-SHA256 of the raw body when no timestamp header is set). AAP's HMAC check signs the body only, so Grafana must not
  set a timestamp header (PLAN.md already says this).
- **IRM uses a Token event stream on `Authorization`.** AAP strips a leading `Bearer ` before comparing, so either form works.
- **Controller job gets the event as `ansible_eda.event`.** `run_job_template` sends it by default, and the job template has
  prompt on launch for variables and limit, which the action needs. `remediate.yml` reads that one shape for all three
  paths, so you can replay any sample event from the command line.
- **Idempotent per fingerprint.** A marker file per fingerprint under `/var/lib/whlab/handled/` stops a repeat notification
  restarting the unit again; the controller job still runs and says so. `-e whlab_force=true` overrides. One restart per job
  even when a notification groups several alerts. Log lines are written with `lineinfile`, so a forced re-run replaces the
  line instead of appending.
- **IRM alert group fingerprint is `irm-<alert_group.id>`.** IRM has no Grafana fingerprint.
- **Service user `whlab-svc` with Organization Admin on `whlab`**, and username/password in the EDA AAP credential. A token
  would need a non-idempotent create on every run. The activation containers reach the gateway as `https://aap.whlab.internal`
  (podman copies the VM's `/etc/hosts` into containers), with certificate verification off for that internal hop.
- **API access through the Bastion HTTPS tunnel, certificate validation off.** The installer CA does not name 127.0.0.1.
  Lab compromise; it stays inside the Bastion tunnel.
- **Credentials as environment variables.** Passed to modules through `environment:` (both `CONTROLLER_*` and `AAP_*`
  families exist because the three collections read different names), never as task arguments, so `-v` does not print them.
- **Growth topology on 16 GB.** `hub_seed_collections=false` because Red Hat says seeding needs 32 GB. Redis standalone, as in
  Red Hat's example inventory. D4s_v5 matches the tested minimum (4 vCPU, 16 GB) and nothing more.
- **Rulebook source for event streams is a placeholder `ansible.eda.webhook`.** AAP replaces it with `pg_listener` through
  the activation's event stream mapping (`source_name`), and the placeholder keeps the rulebook runnable locally.
- **Condition on `commonLabels.remediation`, as PLAN.md says.** This only matches when every alert in a notification carries the
  label. Rule-level simplified routing groups by rule, so the lab rules satisfy that. A shared notification policy that merges
  rules would need the condition changed to look at `alerts`.

## Checks run, and what they do not prove

| Check | Result |
| --- | --- |
| `ansible-playbook --syntax-check` on all five playbooks | pass |
| `ansible-lint` via `uvx` (production profile, includes rulebook schema) | pass, 0 failures, 0 warnings |
| `yamllint .` | pass |
| Rulebook negative test (typo `ruless:`) | ansible-lint rejects it, so the rulebook check is live |
| `ansible-rulebook` 1.x on JDK 17 with the real rulebooks, source swapped for `eda.builtin.generic`, `run_job_template` swapped for `print_event` | Service Bus: 3 events in, firing and resolved matched, non-JSON suppressed. Alerting stream: firing and resolved matched, foreign payload suppressed. IRM: new and resolved matched, Grafana payload suppressed |
| `just test`: every sample event through `remediate.yml` (dry run, temp dirs) | Firing from event stream and IRM write a log line and marker. Same firing event via Service Bus is skipped as a duplicate. Resolved is ignored |
| `ansible-builder create` on the decision environment | pass, Containerfile generated |

Not proven, because it needs real systems: the install itself, every module call in `configure.yml` against a live AAP, the
supported DE contents, systemd restart on the VM, SSH from the execution environment container to the host's own IP, and the
actual Grafana, APIM and Application Gateway paths. The `ansible.controller` collection is only on Automation Hub, so linting
used `awx.awx` 24.6.1 relabelled as `ansible.controller` (same module code upstream); `ansible.eda` 2.13.0 from Galaxy and
`ansible.platform` v2.6.20260930 from GitHub were used as released. A local `ansible.eda.webhook` listener did not bind in my
test (port 5000 is taken by macOS AirPlay, and 5055 never opened either), so the stream rulebooks were tested with the generic
source instead; AAP replaces that source anyway.

## By hand

- Download the containerized installer tarball (Customer Portal) and a subscription manifest, or entitle in the UI at first sign-in.
- Create the registry service account at access.redhat.com (Registry Service Accounts). Its token is `rh_registry_password`.
- Create the private Git repository for the project, push this directory to its root, create a read-only token.
- If `check-de.yml` fails: build and push the custom decision environment.
- Feed `artifacts/event-stream-paths.json` into the APIM named values and Application Gateway path rule, and `artifacts/aap-ca.crt` into
  the Application Gateway trusted root.

## Open questions

- Which RHEL image does Terraform use, pay-as-you-go or BYOS? Pay-as-you-go needs no `rhsm_*`; BYOS does. AAP's tested floor is RHEL 9.6.
- Where does the Git project live? It must be reachable from the VM through the NAT gateway.
- The Service Bus plugin has no WebSocket option, so it needs outbound AMQP on 5671. The customer's SSL-inspecting proxy will not
  pass that; the lab proves the pattern, the customer path needs either an open 5671 or a small custom source over AMQP-over-WebSockets.
- AAP 2.7 (third-party migration guide, not checked against Red Hat) moves the source to `azure.azcollection.azure_service_bus`.
- IRM body shape: the rulebook expects `alert_group.id`, `alert_group.state` and `alert_group.title` (the documented template fields).
  The Grafana lane must either forward the whole payload or template those fields.
- Disk: Red Hat tests 3000 IOPS. A 128 GB Premium SSD (P10) is 500 baseline with burst, fine for a lab, tight during install.
