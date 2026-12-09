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
| `vars/remediation-policy.yml` | What may start a job: approved remediation labels, target allowlist, allowed IRM integration ids |
| `decision-environment/` | ansible-builder definition, only needed if the supported image lacks `azure-servicebus` |
| `tests/events/*.json` | Sample events in the exact shape the controller job receives (`ansible_eda.event`); `reject/` holds events that must start nothing |
| `inventory/hosts.example.yml`, `inventory/group_vars/all/` | Inventory example, non-secret defaults, and secrets read from the environment |
| `env.example` | The `WHLAB_*` variables to export (values live in the credentials tree, never here) |
| `justfile` | The task surface: `just --list` |

## How to run

1. Collections. Create an Automation Hub offline token (console.redhat.com, Automation Hub, Connect to Hub) and
   export it as `ANSIBLE_GALAXY_SERVER_AUTOMATION_HUB_CERTIFIED_TOKEN`, then `just setup`.
2. Secrets. `cp env.example env.local`, fill it in from the credentials tree, `set -a; . ./env.local; set +a`.
3. Inventory. `cp inventory/hosts.example.yml inventory/hosts.yml`. Set the SSH key path.
4. Tunnels, each in its own terminal: `just tunnel-ssh` (127.0.0.1:2222) and then `just tunnel-https` (127.0.0.1:8443).
   `tunnel-ssh` uses `az network bastion tunnel`, which needs Bastion Standard with native client support (PLAN.md has it).
   `tunnel-https` is an SSH local forward over that tunnel (`ssh -N -L 8443:localhost:443 -p 2222 -i "$WHLAB_SSH_KEY_FILE" azureuser@127.0.0.1`),
   because the native Bastion tunnel to port 443 stalls the TLS handshake.
5. `just install`. Expect 30 to 60 minutes. Then entitle AAP (see "By hand").
6. `just check-de`. If it fails, build `decision-environment/` (instructions in its `execution-environment.yml`),
   push it, and set `eda_de_image`.
7. Put the contents of this `ansible/` directory at the root of a Git repository the VM can clone, and set
   `WHLAB_PROJECT_URL`. AAP projects need Git, so this step is unavoidable. Tag the commit and set
   `whlab_project_revision` to that tag (both AAP projects are pinned to it, see "Decisions").
8. Set `eda_de_pin` to the decision environment version tag or digest (see "Decisions"), then `just configure`, then `just verify`.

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
- **Controller job gets the event as `ansible_eda.event`.** `run_job_template` sends it by default, so the job template
  prompts on launch for extra variables, and for nothing else: limit, inventory, credentials, branch, tags and the rest are
  fixed on the template (`limit` is `whlab-target`). `remediate.yml` reads that one shape for all three paths, so you can
  replay any sample event from the command line. AAP cannot restrict *which* extra variables a prompt accepts, so under the
  controller `remediate.yml` fails when the test settings (`whlab_dry_run`, `whlab_force`, `whlab_log_dir`, `whlab_state_dir`,
  `whlab_become`) are present, accepts only the four known `whlab_source` values, and hard-codes the unit name. Anyone holding
  the service credentials can still pass other Ansible variables (for instance `ansible_*` connection variables), so the real
  limits are the fixed inventory, limit, credential and project revision, and the Execute-only role below.
- **Authorisation before a job starts.** A rule launches the template only when all of these hold, and the playbook checks the
  same again before it acts (same lists, `vars/remediation-policy.yml`):
  - the remediation label (`labels.remediation`, the scheme the Grafana Alerting rules use) is in `whlab_allowed_actions`;
  - the target (`labels.target_host`) is in `whlab_allowed_targets` (and is the inventory host the job runs on);
  - IRM only: `alert_group.integration_id` is in `whlab_irm_integration_ids` (lab value: the robk `whlab-irm` integration
    `CSEYEHCA3Q1QG`), the event type is `alert group created`, and the label and target are read from the alert that opened
    the group, `alert_group.last_alert.payload.commonLabels`.

  `configure.yml` passes the lists to each activation as extra vars and the rulebooks read them as `vars.*`; a missing list makes
  the rulebook refuse to start, so a misconfigured activation fails closed. Anything else matches no rule. The Grafana rules
  must carry both labels (`terraform/grafana/rules.tf` already does), and the IRM integration must forward the alert labels
  in `last_alert.payload`.
- **Idempotent per firing episode.** The key is target, action and episode: Grafana `startsAt`, or IRM alert group id and
  `created_at`. The same episode arriving over A, B and C restarts the unit once; the same alert firing again later restarts it
  again. State lives under `/var/lib/whlab/handled/`, one `<key>.pending` marker written before the restart and a `<key>.done`
  after it (JSON, with the fingerprint). A run that dies in between leaves `.pending`; the next delivery reports it and
  re-checks the unit instead of trusting either marker. Markers older than `whlab_marker_retention_hours` (24) are deleted.
  Before restarting, the playbook reads the unit: if it is active and was started after the alert's `startsAt`, the restart is
  skipped and the log line says `action=skip-recovered`. This also covers a buffered Service Bus message that outlived its
  incident. An alert whose episode is already done (or has a pending marker under `whlab_pending_grace_seconds` old, so another job
  is on it) restarts nothing and logs `action=skip-duplicate`, so every authorised alert gets one log line. Dry runs write to `<state dir>/dry-run/`. `-e whlab_force=true` overrides the done marker. One restart per job even
  when a notification groups several alerts. Log lines are written with `lineinfile` keyed on fingerprint and `received`, so a
  forced re-run replaces its line and a later episode adds one. The log line format is unchanged; `action` is one of `restart`, `skip-recovered`, `skip-duplicate` (`dry-run` on a replay).
- **IRM alert group fingerprint is `irm-<alert_group.id>`.** IRM has no Grafana fingerprint.
- **Service user `whlab-svc` has the JobTemplate Execute role on `whlab-remediate`, and nothing else** (that role includes
  view). It is not an organisation admin, and `configure.yml` removes the Organization Admin assignment earlier runs gave it.
  Username/password go in the EDA AAP credential; a token would need a non-idempotent create on every run. The activation
  containers reach the gateway as `https://aap.whlab.internal` (podman copies the VM's `/etc/hosts` into containers).
- **Both projects are pinned.** `whlab_project_revision` (a tag or commit, default `v1.0.0`) is the branch of the Controller
  project and of the EDA project; `configure.yml` refuses `main`, `master` or `HEAD`. The Controller project does not update on
  launch and does not allow a branch override. To ship a change: push, tag, change the variable, run
  `just configure --tags controller,eda`.
- **The decision environment image is pinned.** `eda_de_image` is built from `eda_de_repository` and `eda_de_pin` (a version tag or
  `sha256:` digest, never `latest`, which `configure.yml` and `check-de.yml` refuse). Read the one the VM already runs with
  `podman images --digests | grep de-supported`.
- **Password rotation.** Change `WHLAB_AAP_SVC_PASSWORD` and run `just configure`. The user task has `update_secrets: true` (it
  was false, so a new password was never applied) and the EDA credential is rewritten on every run. Activations read their
  credentials when they start, so restart the three activations afterwards (EDA, Rulebook Activations, Restart), or the old
  password stays in use until they next restart.
- **TLS from the activation to the controller (H5).** The EDA credential type "Red Hat Ansible Automation Platform" has a
  single `verify_ssl` boolean and no field for a CA (checked in `create_initial_data.py` of ansible/eda-server and in
  `consumers.py`, which turns it into `yes` or `no` for `ansible-rulebook --controller-ssl-verify`). `yes` verifies against the
  trust store inside the decision environment container, and the supported image does not contain the installer CA
  (`artifacts/aap-ca.crt`). So `eda_aap_verify_ssl` stays `false` until the CA reaches that trust store, and I have not
  tested either route: build a decision environment that adds the CA (`update-ca-trust`) and then set it to `true`, or, on
  the containerized installer, give the EDA workers a mount and environment for activation containers (EDA settings
  `PODMAN_MOUNTS` and `PODMAN_ENV_VARS`, which I found in the eda-server source but not in Red Hat's 2.6 documentation). The
  gateway certificate must also name `aap.whlab.internal`. The verification is a one-line flip once the trust is in place; test it
  by watching a job launch after the activations restart.
- **API access through the SSH-forwarded HTTPS tunnel, certificate validation off.** The installer CA does not name 127.0.0.1.
  Lab compromise; it stays inside the SSH tunnel.
- **Credentials as environment variables.** Passed to modules through `environment:` (both `CONTROLLER_*` and `AAP_*`
  families exist because the three collections read different names), never as task arguments, so `-v` does not print them.
- **Growth topology on 16 GB.** `hub_seed_collections=false` because Red Hat says seeding needs 32 GB. Redis standalone, as in
  Red Hat's example inventory. D4s_v5 matches the tested minimum (4 vCPU, 16 GB) and nothing more.
- **Rulebook source for event streams is a placeholder `ansible.eda.webhook`.** AAP replaces it with `pg_listener` through
  the activation's event stream mapping (`source_name`), and the placeholder keeps the rulebook runnable locally.
- **Condition on `commonLabels.remediation` and `commonLabels.target_host`, as PLAN.md says.** This only matches when every alert in a notification carries
  the label. Rule-level simplified routing groups by rule, so the lab rules satisfy that. A shared notification policy that merges
  rules would need the condition changed to look at `alerts`.

## Checks run, and what they do not prove

| Check | Result |
| --- | --- |
| `ansible-playbook --syntax-check` on all five playbooks | pass |
| `ansible-lint` via `uvx` (production profile, includes rulebook schema) | pass, 0 failures, 0 warnings |
| `yamllint .` | pass |
| Rulebook negative test (typo `ruless:`) | ansible-lint rejects it, so the rulebook check is live |
| `ansible-rulebook` 1.x on JDK 17 with the real rulebooks, source swapped for `eda.builtin.generic`, `run_job_template` swapped for `print_event` | Service Bus: 3 events in, firing and resolved matched, non-JSON suppressed. Alerting stream: firing and resolved matched, foreign payload suppressed. IRM: new and resolved matched, Grafana payload suppressed |
| `just test`: every sample event through `remediate.yml` (dry run, temp dirs), then assertions | Three log lines: the firing alert (two episodes with the same fingerprint, one line each) and the IRM alert group. The same episode via Service Bus is logged as `skip-duplicate`. Resolved is ignored. All six `tests/events/reject/` events (wrong integration, missing label, unknown target, unapproved action) start nothing. Dry-run state stays under `state/dry-run/`. The recipe fails on any deviation |
| Same replay against the previous `remediate.yml` (git 1d04bfa0) | It accepts four of the six reject events (unknown target, all three IRM ones), so the new check fails for the right reason |
| `ansible-rulebook` 1.x on JDK 17 with the real, current rulebooks (source swapped for `eda.builtin.generic`, `run_job_template` swapped for `debug`), `--vars vars/remediation-policy.yml`, every sample event | Event stream: 2 launches (both episodes), resolved logged, 3 rejects ignored. IRM stream: 1 launch, 3 rejects ignored. Service Bus: 4 launches (3 alerting, 1 IRM), resolved logged, 6 rejects ignored. The previous rulebooks launched on 3 of 3 and 4 of 4 of the reject events they could see |
| `remediate.yml` plan step with a faked unit state | Unit started after an alert's `startsAt` gives `skip-recovered`; started before gives `restart`; an unparsable start time gives `restart` |
| Simulated crash (done marker renamed to pending), replay | Reported as unfinished, completed, one log line, `.done` marker restored |
| `ansible-builder create` on the decision environment | pass, Containerfile generated |

Not proven, because it needs real systems: the new pieces of `configure.yml` (the JobTemplate Execute assignment, removing Organization Admin,
the prompt-on-launch flags, the pinned project and image) and whether `vars.*` reaches the rulebook from the EDA activation extra vars; the live branch of
`remediate.yml` (systemd state, `date -d` on RHEL, the pending and done markers on the VM); that Execute alone lets the rulebook find and launch the
template; and the install itself, every module call in `configure.yml` against a live AAP, the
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
- IRM body shape: the rulebooks and `remediate.yml` expect `event.type`, `alert_group.id`, `.state`, `.title`, `.created_at`, `.integration_id` and
  `alert_group.last_alert.payload.commonLabels` (`remediation`, `target_host`). The whole-payload forward in `terraform/grafana/irm.tf` carries all of them.
- Disk: Red Hat tests 3000 IOPS. A 128 GB Premium SSD (P10) is 500 baseline with burst, fine for a lab, tight during install.
