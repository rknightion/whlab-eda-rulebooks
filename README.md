# whlab-eda-rulebooks - Grafana Alerting and IRM webhooks to Event-Driven Ansible

![Latest tag](https://img.shields.io/github/v/tag/rknightion/whlab-eda-rulebooks?label=tag&color=003f40)
![Red Hat AAP 2.6](https://img.shields.io/badge/Red_Hat_AAP-2.6-003f40)
![Event-Driven Ansible](https://img.shields.io/badge/Event--Driven_Ansible-ansible.eda-003f40)
![Grafana Alerting and IRM](https://img.shields.io/badge/Grafana-Alerting_%26_IRM-003f40)

Reference lab for connecting **Grafana Alerting** and **Grafana IRM** webhooks to **Event-Driven Ansible (EDA)** on **Red Hat Ansible Automation Platform (AAP) 2.6** (RHEL 9). It installs containerised AAP 2.6, applies platform, controller and EDA configuration as code across three delivery paths (Azure Service Bus queue pull, HMAC-verified alerting event stream and token-verified IRM event stream), and runs a policy-gated, episode-idempotent remediation playbook.

**Scope and non-goals:** This repository covers the on-prem AAP and EDA side only. It does not provision Azure, Grafana, Entra or Red Hat accounts, and it is reference lab material rather than a production-hardened product (see [Decisions](#decisions) and [Checks run, and what they do not prove](#checks-run-and-what-they-do-not-prove) for production prerequisites).

## Architecture

```mermaid
flowchart LR
    GA["Grafana Alerting"]
    IRM["Grafana IRM"]

    SB["Azure Service Bus queue (Path A / B-queue)"]
    ESA["EDA Event Stream: HMAC-SHA256 (Path B / C)"]
    ESI["EDA Event Stream: Bearer token (IRM)"]

    RB1["rulebooks/servicebus.yml"]
    RB2["rulebooks/eventstream.yml"]
    RB3["rulebooks/eventstream_irm.yml"]

    POL["Policy allowlist (vars/remediation-policy.yml)"]
    CTL["AAP Controller job template (whlab-remediate)"]
    REM["playbooks/remediate.yml (extra-var guard, unsafe data, episode markers)"]
    TGT["whlab-target (whlab-demo.service)"]

    GA --> SB
    IRM --> SB
    GA --> ESA
    IRM --> ESI

    SB --> RB1
    ESA --> RB2
    ESI --> RB3

    RB1 --> POL
    RB2 --> POL
    RB3 --> POL
    POL --> CTL
    CTL --> REM
    REM --> TGT
```

### Key safeguards

- **Dual-stage authorisation:** Approved remediation labels (`labels.remediation`), targets (`labels.target_host`) and IRM integration IDs are checked in the EDA rulebook and re-checked in `playbooks/remediate.yml` before touching the host.
- **Closed extra-variable contract:** `playbooks/lookup_plugins/whlab_extra_vars.py` rejects any unexpected `-e` launch variable before any state change or target connection.
- **Untrusted event data as unsafe text:** `playbooks/lookup_plugins/whlab_event.py` marks every string from the incoming webhook unsafe so Jinja expressions in alert titles, annotations or timestamps cannot execute.
- **Episode-based idempotency:** Pending and done markers keyed on target, action and episode timestamp (`startsAt` / `created_at`) prevent duplicate restarts across multi-path delivery, enforce age limits and recover stale runs.
- **Pinned supply chain and least privilege:** Both AAP projects are pinned to a Git tag or commit, the decision environment is pinned by tag or `sha256:` digest, and the EDA service user (`whlab-svc`) holds only the JobTemplate Execute role on `whlab-remediate`.

## Quick start (offline validation and event replay)

You can syntax-check every playbook and replay the full sample event suite (valid firing/resolved events, unauthorised rejects, invalid/expired episode refusals, extra-var injection blocks and Jinja template injection tests) locally without an AAP VM or Red Hat subscription:

```bash
# Syntax-check all five playbooks and run the dry-run event replay suite
just test

# Run the full local toolchain gate (yamllint, ansible-lint, just test, decision environment check)
just check
```

To inspect every available task, run `just --list`.

## Repository layout

| Path | What |
| --- | --- |
| `playbooks/install.yml` | Prepares the VM, unpacks the installer, runs the containerized installer (growth topology), fetches the installer CA |
| `playbooks/configure.yml` | Config as code in three plays (tags `platform`, `controller`, `eda`), only for the routes switched on in the inventory |
| `playbooks/check-de.yml` | Proves a decision environment image can import `azure.servicebus` |
| `playbooks/verify.yml` | Read-only: event stream counters, URLs and activation status |
| `playbooks/remediate.yml` | The job template playbook: logs each alert and restarts `whlab-demo.service` (installed by `install.yml`, never by this playbook) |
| `files/whlab-demo.service` | The demo systemd unit that gets restarted |
| `rulebooks/servicebus.yml`, `eventstream.yml`, `eventstream_irm.yml` | The three rulebooks |
| `vars/remediation-policy.yml` | What may start a job: approved remediation labels, target allowlist, the age limit per action. The allowed IRM integration ids are not here, they come from the inventory |
| `playbooks/lookup_plugins/`, `playbooks/filter_plugins/` | Lookup and filter plugins `remediate.yml` needs: the names of the extra variables a job was given, unsafe event extraction, and RFC 3339 to epoch seconds |
| `decision-environment/` | ansible-builder definition, only needed if the supported image lacks `azure-servicebus` |
| `tests/events/*.json` | Sample events in the exact shape the controller job receives (`ansible_eda.event`); `reject/` holds events that must start nothing, `refuse/` authorised alerts with no valid episode time (logged `action=refuse`), `refused-launch/` events with an extra variable outside the event contract (the job must fail), and `inject/` Jinja template injection payloads |
| `inventory/hosts.example.yml`, `inventory/group_vars/all/` | Inventory example, non-secret defaults, and secrets read from the environment |
| `env.example` | The `WHLAB_*` variables to export (keep real secrets in a gitignored `env.local`, never committed) |
| `justfile` | The task surface: `just --list` |

## Full lab deployment

1. Collections. Create an Automation Hub offline token (console.redhat.com, Automation Hub, Connect to Hub) and
   export it as `ANSIBLE_GALAXY_SERVER_AUTOMATION_HUB_CERTIFIED_TOKEN`, then `just setup`.
2. Secrets. `cp env.example env.local`, fill it in with your lab credentials, `set -a; . ./env.local; set +a`.
3. Inventory. `cp inventory/hosts.example.yml inventory/hosts.yml`. Set the SSH key path and switch on the routes this deployment has approved (`whlab_enable_path_a`, `_b`, `_b_queue`, `_c`, `whlab_enable_irm`; all off by default). `configure.yml` creates only the credentials, event streams and activations those routes need: A and B-queue the Service Bus listener and activation, B and C the alerting stream, its HMAC credential and activation, and IRM over B or C the IRM stream, its token and activation. The environment variables of a route that is off need not be set.
4. Tunnels, each in its own terminal: `just tunnel-ssh` (127.0.0.1:2222) and then `just tunnel-https` (127.0.0.1:8443).
   `tunnel-ssh` uses `az network bastion tunnel`, which needs Azure Bastion Standard with native client support.
   `tunnel-https` is an SSH local forward over that tunnel (`ssh -N -L 8443:localhost:443 -p 2222 -i "$WHLAB_SSH_KEY_FILE" azureuser@127.0.0.1`),
   because the native Bastion tunnel to port 443 stalls the TLS handshake.
5. `just install`. Expect 30 to 60 minutes. Then entitle AAP (see "By hand").
6. `just check-de`. If it fails, build `decision-environment/` (instructions in its `execution-environment.yml`),
   push it, and set `eda_de_image`.
7. Host this repository at a Git URL the VM can clone, and set `WHLAB_PROJECT_URL`. AAP projects need Git, so this
   step is unavoidable. Tag the commit and set `whlab_project_revision` to that tag (both AAP projects are pinned to it,
   see "Decisions").
8. Set `eda_de_pin` to the decision environment version tag or digest (see "Decisions"), then `just configure`, then `just verify`.

Outputs for upstream gateways land in `artifacts/` (gitignored): `event-stream-paths.json` (the `es-alerting-path` and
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
  set a timestamp header.
- **IRM uses a Token event stream on `Authorization`.** AAP strips a leading `Bearer ` before comparing, so either form works.
- **Controller job gets the event as `ansible_eda.event`.** `run_job_template` sends it by default, so the job template
  prompts on launch for extra variables, and for nothing else: limit, inventory, credentials, branch, tags and the rest are
  fixed on the template (`limit` is `whlab-target`). `remediate.yml` reads that one shape for all three paths, so you can
  replay any sample event from the command line. AAP cannot restrict *which* extra variables a prompt accepts, so the
  playbook does: its first task fails the job with `remediate: refused extra var <name>` for any extra variable except
  `ansible_eda`, `whlab_source` and the exact names the controller injects (`awx_` and `tower_` plus `job_id`, `job_launch_type`,
  `user_*`, `inventory_*`, `job_template_*` and the rest, listed with their AWX source in the task comment), before any task that
  changes state and before it connects to the target. The check reads only that lookup and literals, so a launch variable such as
  `whlab_refused_extra` or `whlab_under_controller` cannot switch it off: naming it is itself refused. The names come from `playbooks/lookup_plugins/whlab_extra_vars.py`, which reads
  what the run was given with `-e` (the controller passes job extra variables that way); inventory and play variables are
  not in that list. The allowlist is closed, so `ansible_*` connection variables, the test settings (`whlab_dry_run`,
  `whlab_force`, `whlab_log_dir`, `whlab_state_dir`, `whlab_become`, `whlab_replay_now`) and the inventory-only variables
  (`whlab_irm_integration_ids`, `whlab_restart_healthy_unit`) are all refused under the controller. A command-line replay may
  set those test settings. `whlab_source` must be one of four known values, and the unit name is hard-coded.
  What the allowlist does not do: the event itself is data from whoever holds the launch credential, and the job still runs as the
  machine credential's user with privilege escalation on. For production that user must be limited to the approved action (a
  target account that can do that one thing and nothing else); it is a prerequisite, not built here. The Execute-only role below
  is an object permission on this template, not a limit on what the job does once it runs.
- **Authorisation before a job starts.** A rule launches the template only when all of these hold, and the playbook checks the
  same again before it acts (same lists, `vars/remediation-policy.yml` and the inventory):
  - the remediation label (`labels.remediation`, the scheme the Grafana Alerting rules use) is in `whlab_allowed_actions`;
  - the target (`labels.target_host`) is in `whlab_allowed_targets` (and is the inventory host the job runs on);
  - IRM only: `alert_group.integration_id` is in `whlab_irm_integration_ids`, the event type is `alert group created`, and the
    label and target are read from the alert that opened the group, `alert_group.last_alert.payload.commonLabels`.

  `whlab_irm_integration_ids` is an inventory variable (empty by default, so no IRM alert group starts a job). The IRM
  integration is created after AAP is configured, so the order is: `just configure`, create the integration, put its id in the
  inventory, `just configure` again. `configure.yml` passes the list to each activation as extra vars (the rulebooks read
  `vars.*`) and to the playbook as a variable of the `whlab-target` host in the controller inventory, so a launch cannot
  override it. A missing list makes the rulebook refuse to start, so a misconfigured activation fails closed. Anything else
  matches no rule. The Grafana alerting rules must carry both labels (`remediation` and `target_host`), and the IRM
  integration must forward the alert labels in `last_alert.payload`.

  The IRM inbound link is a credential. Whoever holds it can post an alert group, and the integration filter above only shows
  which integration forwarded the event, not who wrote the alert. For production either an independent source check or an
  approval step before unattended execution is a prerequisite, and the link belongs in the credential and rotation tables.
  Neither is built here.
- **Idempotent per firing episode.** The key is target, action and episode: Grafana `startsAt`, or IRM alert group id and
  `created_at`. The same episode arriving over A, B and C restarts the unit once; the same alert firing again later restarts it
  again. The key is not an incident id: the same incident sent as an alert and as an IRM alert group gets two keys, and two
  different alerts with the same target, action and start instant share one. Production needs one authoritative sender per
  action, or one incident id carried through both. State lives under `/var/lib/whlab/handled/`, one `<key>.pending` marker
  written before the restart and a `<key>.done` after it (JSON, with the fingerprint).
  - **Nothing changes the target before the claim.** `remediate.yml` no longer installs or starts `whlab-demo.service`:
    `install.yml` does (tag `demo`). The playbook reads the unit, and fails the job if it is not installed, before it writes the
    pending marker. A duplicate therefore never starts a stopped unit.
  - **Identity and age.** An authorised alert with no episode time, one that is not a valid timestamp (including Grafana's
    `0001-01-01T00:00:00Z`), one more than `whlab_clock_skew_seconds` (300) in the future, or one older than
    `whlab_action_max_age_seconds` for its action (3600 s for `restart_demo_service`; no entry means refused) is not acted on.
    It gets a log line with `action=refuse` and `reason=` (`missing-episode-id`, `missing-episode-time`, `invalid-episode-time`,
    `episode-in-future`, `episode-too-old`). Receipt time is never used as the episode. Keep every age limit below
    `whlab_marker_retention_hours` (24), because a deleted marker no longer stops a replay of the same body. The cost: a long-firing
    alert whose repeat notification arrives after the limit is refused, not restarted again.
  - **Stale work is taken over.** A pending marker younger than `whlab_pending_stale_seconds` (120) means another job is on it:
    `skip-duplicate`, markers untouched. An older one with no done marker is a run that died, and the next delivery of that
    episode (or a replay of it) takes it over: the marker is rewritten, the work runs, and the line says `action=reclaim-stale`.
    If that restart fails, or the unit is not running afterwards, the job fails and the marker stays, so a later delivery can take
    it over again. Nothing reconciles a pending marker unless another delivery of the same episode arrives; the production
    reconciliation owner is a prerequisite and is not built here. The claim is a stat then a write, so one executor at a time is
    the supported setup (`allow_simultaneous` is false on the template); an atomic claim is needed before running several.
  - **Check the fault.** The restart is skipped (`action=skip-recovered`) when the unit is already running, because the fault
    the alert reports is gone. In the lab (`whlab_restart_healthy_unit: true` in the inventory) the alerts are synthetic and
    fire on a healthy unit, so there the unit counts as recovered only if it started at or after the alert began (whole seconds,
    `>=`). A start time that does not parse fails the job instead of being ignored. After a restart the playbook reads the unit
    again and fails if it is not active.
  - **Every outcome is its own line.** The remediation log is appended to and a line is never replaced: two deliveries of the
    same alert give two lines (the `logged=` microseconds keep identical lines apart). Each authorised alert in a notification
    gets exactly one line, with the original fields first (`... action=<x> service=... active_since="..."`) and then
    `episode=`, `job=` (the controller job id, `replay` on a command line), `logged=` and, for `refuse`, `reclaim-stale` and a dry-run
    takeover, `reason=`. The alert name has line breaks and quotes removed and `{`, `}` and `%` replaced by `_` before it is written.
  - Actions: `restart`, `reclaim-stale`, `skip-recovered`, `skip-duplicate`, `refuse` (`dry-run` on a command-line replay).
    Markers older than `whlab_marker_retention_hours` (24) are deleted. Dry runs write to `<state dir>/dry-run/`. `-e whlab_force=true`
    overrides a done marker, on a replay only. One restart per job even when a notification groups several alerts.
- **Event data is data, never template.** The alert name or title, annotations and episode time come from outside the lab.
  `remediate.yml` reads the event through the `whlab_event` lookup (`playbooks/lookup_plugins/whlab_event.py`), which returns it from the
  run's extra variables with every string marked unsafe, and it never refers to `ansible_eda` from Jinja. The free text kept in a record
  (name, starts_at) has `{`, `}` and `%` replaced by `_`, and an episode time that holds a template is refused as
  `invalid-episode-time`. `just test` replays events under `tests/events/inject/` that would create a file if an expression ran. On
  the controller, `ALLOW_JINJA_IN_EXTRA_VARS` must stay at `template` (the default) or `never`, never `always`: the playbook does not
  rely on it, but `always` removes a second layer of protection.
- **IRM alert group fingerprint is `irm-<alert_group.id>`.** IRM has no Grafana fingerprint.
- **Service user `whlab-svc` has the JobTemplate Execute role on `whlab-remediate`, and nothing else** (that role includes
  view). It is not an organisation admin, and `configure.yml` removes the Organization Admin assignment earlier runs gave it.
  Username/password go in the EDA AAP credential; a token would need a non-idempotent create on every run. The activation
  containers reach the gateway as `https://aap.whlab.internal` (podman copies the VM's `/etc/hosts` into containers).
- **Both projects are pinned.** `whlab_project_revision` (a tag or commit, default `v1.0.8`) is the branch of the Controller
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
- **TLS from the activation to the controller.** The EDA credential type "Red Hat Ansible Automation Platform" has a single
  `verify_ssl` boolean and no field for a CA (checked in `create_initial_data.py` of ansible/eda-server and in `consumers.py`,
  which turns it into `yes` or `no` for `ansible-rulebook --controller-ssl-verify`). `eda_aap_verify_ssl` is now `true`. The
  trust comes from the installer: its EDA role bind-mounts the installer's CA trust bundle (`~/aap/tls/extracted`, which holds the
  installer CA that `install.yml` also fetches to `artifacts/aap-ca.crt`) into every activation container as
  `/etc/pki/ca-trust/extracted` (`eda_podman_mounts` in the `ansible.containerized_installer` collection). To trust another CA,
  set `aap_custom_ca_cert` (a PEM path on the VM) before the install; it becomes the installer variable `custom_ca_cert`. The
  gateway certificate must name `aap_fqdn`. This is read from the installer source and not yet shown on a live job: after
  `configure.yml` and an activation restart, check that a job still launches, and flip `eda_aap_verify_ssl` to `false` only as
  a lab fallback if it does not. For production, trust of the gateway CA is a prerequisite for the launch credential.
- **API access through the SSH-forwarded HTTPS tunnel, certificate validation off.** The installer CA does not name 127.0.0.1.
  Lab compromise; it stays inside the SSH tunnel.
- **Credentials as environment variables.** Passed to modules through `environment:` (both `CONTROLLER_*` and `AAP_*`
  families exist because the three collections read different names), never as task arguments, so `-v` does not print them.
- **Growth topology on 16 GB.** `hub_seed_collections=false` because Red Hat says seeding needs 32 GB. Redis standalone, as in
  Red Hat's example inventory. D4s_v5 matches the tested minimum (4 vCPU, 16 GB) and nothing more.
- **Rulebook source for event streams is a placeholder `ansible.eda.webhook`.** AAP replaces it with `pg_listener` through
  the activation's event stream mapping (`source_name`), and the placeholder keeps the rulebook runnable locally.
- **Condition on `commonLabels.remediation` and `commonLabels.target_host`.** `commonLabels` holds a label only when every
  alert in the notification carries it with the same value, so each notification group needs one shared value for each of `target_host` and
  `remediation`. Presence on every alert is not enough: two series from one rule can carry different `target_host` values and the target
  then drops out of the grouped notification, so no job starts. The lab groups by both labels. A shared notification policy that merges rules would need the condition changed to look at `alerts`.

## Checks run, and what they do not prove

| Check | Result |
| --- | --- |
| `ansible-playbook --syntax-check` on all five playbooks | pass |
| `ansible-lint` via `uvx` (production profile, includes rulebook schema) | pass, 0 failures, 0 warnings |
| `yamllint .` | pass |
| Rulebook negative test (typo `ruless:`) | ansible-lint rejects it, so the rulebook check is live |
| `ansible-rulebook` 1.x on JDK 17 with the real rulebooks, source swapped for `eda.builtin.generic`, `run_job_template` swapped for `print_event` | Service Bus: 3 events in, firing and resolved matched, non-JSON suppressed. Alerting stream: firing and resolved matched, foreign payload suppressed. IRM: new and resolved matched, Grafana payload suppressed |
| `just test` (10 Dec 2026): syntax-check of all five playbooks, then every sample event through `remediate.yml` (dry run, pinned clock, temp dirs) | Three handled lines (two episodes of one alert, one IRM alert group); the same episode over Service Bus is `skip-duplicate`, and a repeated delivery appends a second line instead of replacing the first; resolved is ignored; all six `reject/` events start nothing; the three `refuse/` events (no `startsAt`, Go zero time, no IRM `created_at`) each log one `action=refuse` and leave no marker; an episode two hours old is refused with `reason=episode-too-old`; a stale pending marker is taken over (`reason=stale-pending`) and a fresh one gives `skip-duplicate`; the two `refused-launch/` events fail the job with `remediate: refused extra var ansible_user` and `... whlab_dry_run` (the second under controller mode) and write no log. The recipe fails on any deviation |
| The extra-variable check disabled on a scratch copy, then the `refused-launch/extra-var.json` replay | The job succeeds (exit 0), so the test fails for the right reason when the check is missing |
| `ansible-rulebook` 1.x on JDK 17 with the real, current rulebooks (source swapped for `eda.builtin.generic`, `run_job_template` swapped for `debug`), `--vars vars/remediation-policy.yml`, every sample event | Event stream: 2 launches (both episodes), resolved logged, 3 rejects ignored. IRM stream: 1 launch, 3 rejects ignored. Service Bus: 4 launches (3 alerting, 1 IRM), resolved logged, 6 rejects ignored. The previous rulebooks launched on 3 of 3 and 4 of 4 of the reject events they could see |
| Live branch of `remediate.yml` (not dry run) on a scratch copy with `systemd_service` and `date -d` replaced by stubs, seven unit states | Healthy unit, production setting: `skip-recovered`. Healthy unit, lab setting, started before the alert: `restart`, done marker, pending removed; the same event again: `skip-duplicate`. Failed unit, production: `restart`. Unit not installed: job fails before any marker. Restart that leaves the unit failed: job fails, pending marker stays. Stale pending marker: `reclaim-stale`. Unit started after the alert, lab setting: `skip-recovered`. IRM alert group with the id from the inventory variable: `restart` |
| `ansible-lint` (production profile) and `yamllint .` after this change | Pass, 0 failures, 0 warnings |
| `ansible-builder create` on the decision environment | pass, Containerfile generated |

Not proven, because it needs real systems: that the controller passes job extra variables with `-e` so the allowlist sees them and does not refuse a variable the controller adds itself beyond `awx_*` and `tower_*` (check the first job after deploying, the message names the variable; then add it to the allowed list in `remediate.yml`); that activation containers verify the gateway certificate with `eda_aap_verify_ssl: true`; the resolved-event `debug` messages in the three rulebooks (the `ansible-rulebook` rows above were run against the earlier `print_event` rulebooks and have not been repeated); the route switches in `configure.yml` against a live AAP (only syntax-checked and the paths expression evaluated); the new pieces of `configure.yml` (the JobTemplate Execute assignment, removing Organization Admin,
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
- Mirror this repository to a private Git repository if the AAP VM needs authenticated access, and create a read-only token.
- If `check-de.yml` fails: build and push the custom decision environment.
- Feed `artifacts/event-stream-paths.json` into the APIM named values and Application Gateway path rule, and `artifacts/aap-ca.crt` into
  the Application Gateway trusted root.

## Open questions

- Which RHEL image does Terraform use, pay-as-you-go or BYOS? Pay-as-you-go needs no `rhsm_*`; BYOS does. AAP's tested floor is RHEL 9.6.
- Where does the Git project live? It must be reachable from the VM through the NAT gateway.
- The Service Bus plugin has no WebSocket option, so it needs outbound AMQP on 5671. An SSL-inspecting corporate proxy will not
  pass that; the lab proves the pattern, while a proxied environment needs either an open 5671 or a small custom source over AMQP-over-WebSockets.
- AAP 2.7 (third-party migration guide, not checked against Red Hat) moves the source to `azure.azcollection.azure_service_bus`.
- IRM body shape: the rulebooks and `remediate.yml` expect `event.type`, `alert_group.id`, `.state`, `.title`, `.created_at`, `.integration_id` and
  `alert_group.last_alert.payload.commonLabels` (`remediation`, `target_host`). Grafana IRM whole-payload forwarding carries all of them.
- Disk: Red Hat tests 3000 IOPS. A 128 GB Premium SSD (P10) is 500 baseline with burst, fine for a lab, tight during install.
