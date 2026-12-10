# Task surface for the ansible/ lane. Run from this directory: just <recipe>
set shell := ["bash", "-euo", "pipefail", "-c"]

rg := "rg-whlab-westeurope"
bastion := "bas-whlab"
vm := "vm-whlab-aap"

default:
    @just --list

# Install the collections (Automation Hub token must be in the environment, see README.md)
setup:
    ansible-galaxy collection install -r requirements.yml -p collections

# YAML formatting is checked by yamllint, there is no formatter to run
[group('check')]
fmt:
    @echo "no formatter: yamllint is the style gate, see fmt-check"

# Check YAML style
[group('check')]
fmt-check:
    yamllint .

# Lint playbooks and rulebooks
[group('check')]
lint:
    uvx ansible-lint

# Syntax-check every playbook, replay every sample event through remediate.yml in dry-run mode, then check the outcome:
# events under tests/events/reject/ (wrong integration, missing label, unknown target, unapproved action) must start nothing,
# events under tests/events/refuse/ (no valid episode time) must log action=refuse, an old episode and a stale or fresh
# pending marker must give refuse, reclaim-stale and skip-duplicate, an action whose age limit is missing or a Boolean must
# log action=refuse reason=no-valid-age-limit for both senders (a limit that is a YAML literal block holding 3600, which is the string '3600' plus a newline, is refused too; explicit integer and digit-string limits are the controls),
# and events under tests/events/refused-launch/
# (an extra variable outside the event contract) must fail the job with "remediate: refused extra var <name>" before any log or state
# Events under tests/events/inject/ carry Jinja lookups in the alert name or title, an annotation and the episode time: none may run (no marker
# file appears), a handled one keeps an inert name and a templated episode time is refused as invalid-episode-time.
[group('check')]
test:
    #!/usr/bin/env bash
    set -euo pipefail
    for p in install configure check-de verify remediate; do ansible-playbook --syntax-check -i inventory/hosts.example.yml playbooks/$p.yml; done
    now=2026-12-09T16:30:00Z
    ids='{"whlab_irm_integration_ids": ["CEXAMPLEINTEG1"]}'
    key=whlab-target__restart_demo_service__2026-12-09T16_00_00Z
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    # replay <event> <dir> [clock]: dry run against the temp log and state directories <dir>/log and <dir>/state
    replay() { ansible-playbook playbooks/remediate.yml -i whlab-target, -c local \
      -e whlab_become=false -e whlab_dry_run=true -e "whlab_replay_now=${3:-$now}" -e "$ids" \
      -e "whlab_log_dir=$2/log" -e "whlab_state_dir=$2/state" -e "@$1"; }
    lines() { grep -c "$1" "$tmp/$2/log/remediations.log" || true; }
    for f in tests/events/*.json tests/events/reject/*.json; do echo "== $f"; replay "$f" "$tmp/all"; done
    echo "== replay of a delivered event, must be logged as skip-duplicate and restart nothing"
    replay tests/events/alerting-firing-servicebus.json "$tmp/all" | tee "$tmp/dup.out"
    cat "$tmp/all/log/remediations.log"
    grep -q "logging skip-duplicate" "$tmp/dup.out" || { echo "FAIL: duplicate was not skipped"; exit 1; }
    test "$(lines 'action=dry-run ' all)" -eq 3 || { echo "FAIL: expected 3 handled lines (2 episodes of one alert, 1 IRM alert group)"; exit 1; }
    test "$(lines 'action=skip-duplicate ' all)" -ge 1 || { echo "FAIL: a duplicate delivery must log action=skip-duplicate"; exit 1; }
    test "$(grep 'fingerprint=c6eadffa33fcdf37 ' "$tmp/all/log/remediations.log" | grep -c 'action=dry-run ')" -eq 2 || { echo "FAIL: two firing episodes must each be handled once"; exit 1; }
    ! grep -Eq 'action=refuse|reject' "$tmp/all/log/remediations.log" || { echo "FAIL: an unauthorised event started or was refused wrongly"; exit 1; }
    test -d "$tmp/all/state/dry-run/handled" && ! test -e "$tmp/all/state/handled" || { echo "FAIL: dry-run state leaked into the real state dir"; exit 1; }
    echo "== the same delivery twice appends two lines, the second never replaces the first"
    replay tests/events/alerting-firing-servicebus.json "$tmp/all" >/dev/null
    test "$(lines 'action=skip-duplicate ' all)" -ge 2 || { echo "FAIL: a repeated skip-duplicate replaced an earlier line"; exit 1; }
    for f in tests/events/refuse/*.json; do
      echo "== $f must log action=refuse and leave no marker"
      n="refuse-$(basename "$f" .json)"; replay "$f" "$tmp/$n" >/dev/null
      test "$(lines 'action=refuse ' "$n")" -eq 1 || { echo "FAIL: $f was not refused"; exit 1; }
      ! ls "$tmp/$n/state/dry-run/handled/"* >/dev/null 2>&1 || { echo "FAIL: a refused alert left a marker"; exit 1; }
    done
    echo "== an episode older than the action limit is refused"
    replay tests/events/alerting-firing-eventstream.json "$tmp/old" 2026-12-09T18:00:00Z >/dev/null
    grep -q 'action=refuse .*reason=episode-too-old' "$tmp/old/log/remediations.log" || { echo "FAIL: an old episode was not refused"; exit 1; }
    echo "== an action whose age limit is missing, a Boolean, a block scalar or not a positive whole number of seconds is refused, at age zero and 10 s ahead of the clock"
    # The supported limit is a positive integer number of seconds (an integer, or a string of digits). Each variant runs the real
    # playbook from a temp copy of playbooks/ and vars/ whose policy file carries the variant limit; the checked-in policy is untouched.
    here="$PWD"
    polroot="$tmp/policyroot"
    mkdir -p "$polroot"
    cp -R playbooks vars ansible.cfg "$polroot/"
    if test -d collections; then ln -s "$here/collections" "$polroot/collections"; fi
    grep -q '^  restart_demo_service: 3600$' vars/remediation-policy.yml || { echo "FAIL: the policy limit line changed, update the age-limit replay"; exit 1; }
    # policy_variant <name> <sed arguments>: write the variant policy into the temp copy and prove it differs from the real one
    policy_variant() { local name="$1"; shift
      sed "$@" vars/remediation-policy.yml >"$polroot/vars/remediation-policy.yml"
      ! cmp -s vars/remediation-policy.yml "$polroot/vars/remediation-policy.yml" || { echo "FAIL: policy variant $name did not change the policy"; exit 1; }; }
    # age_replay <variant> <sender> <event> <clock>: dry run of the event under the current variant, log in $tmp/$age_name
    age_replay() { local n="age-$1-$2-$4"; age_name="$n"
      ( cd "$polroot" && ansible-playbook playbooks/remediate.yml -i whlab-target, -c local \
          -e whlab_become=false -e whlab_dry_run=true -e "whlab_replay_now=$4" -e "$ids" \
          -e "whlab_log_dir=$tmp/$n/log" -e "whlab_state_dir=$tmp/$n/state" -e "@$here/$3" ) >"$tmp/$n.out" 2>&1 || { echo "FAIL: replay $n"; cat "$tmp/$n.out"; exit 1; }
      }
    # sender|event|clock at age zero|clock 10 s ahead of the clock (the episode starts 10 s after the clock)
    senders="alerting|tests/events/alerting-firing-eventstream.json|2026-12-09T16:00:00Z|2026-12-09T15:59:50Z irm|tests/events/irm-alert-group-created.json|2026-12-09T16:00:05Z|2026-12-09T15:59:55Z"
    for variant in missing true false block; do
      case "$variant" in
        missing) policy_variant missing -e 's/^whlab_action_max_age_seconds:.*/whlab_action_max_age_seconds: {}/' -e '/^  restart_demo_service: 3600$/d' ;;
        true) policy_variant true -e 's/^  restart_demo_service: 3600$/  restart_demo_service: true/' ;;
        false) policy_variant false -e 's/^  restart_demo_service: 3600$/  restart_demo_service: false/' ;;
        # a YAML literal block scalar holding 3600 is the string '3600\n': a trailing newline is not a plain digits string
        block) policy_variant block -e $'s/^  restart_demo_service: 3600$/  restart_demo_service: |\\\n    3600/' ;;
      esac
      for s in $senders; do
        IFS='|' read -r sender event c0 c1 <<<"$s"
        for clock in "$c0" "$c1"; do
          age_replay "$variant" "$sender" "$event" "$clock"; n="$age_name"
          grep -q 'action=refuse .*reason=no-valid-age-limit' "$tmp/$n/log/remediations.log" || { echo "FAIL: limit $variant, $sender at $clock was not refused with no-valid-age-limit"; cat "$tmp/$n/log/remediations.log"; exit 1; }
          test "$(grep -c 'action=refuse ' "$tmp/$n/log/remediations.log")" -eq 1 || { echo "FAIL: limit $variant, $sender at $clock: expected exactly one refuse line"; exit 1; }
          ! grep -q 'action=dry-run ' "$tmp/$n/log/remediations.log" || { echo "FAIL: limit $variant, $sender at $clock was authorised"; exit 1; }
          ! ls "$tmp/$n/state/dry-run/handled/"* >/dev/null 2>&1 || { echo "FAIL: limit $variant, $sender at $clock left a marker"; exit 1; }
        done
      done
    done
    echo "== controls: an explicit limit (an integer, and a string of digits) authorises the same events at the same clocks"
    for variant in integer digits; do
      case "$variant" in
        integer) policy_variant integer -e 's/^  restart_demo_service: 3600$/  restart_demo_service: 3601/' ;;
        digits) policy_variant digits -e 's/^  restart_demo_service: 3600$/  restart_demo_service: "3600"/' ;;
      esac
      for s in $senders; do
        IFS='|' read -r sender event c0 c1 <<<"$s"
        for clock in "$c0" "$c1"; do
          age_replay "$variant" "$sender" "$event" "$clock"; n="$age_name"
          test "$(grep -c 'action=dry-run ' "$tmp/$n/log/remediations.log")" -eq 1 || { echo "FAIL: limit $variant, $sender at $clock was not authorised"; cat "$tmp/$n/log/remediations.log"; exit 1; }
          ! grep -q 'action=refuse ' "$tmp/$n/log/remediations.log" || { echo "FAIL: limit $variant, $sender at $clock was refused"; exit 1; }
        done
      done
    done
    echo "== a stale pending marker is taken over, a fresh one is a duplicate"
    mkdir -p "$tmp/stale/state/dry-run/handled" "$tmp/fresh/state/dry-run/handled"
    # 10 minutes old by the wall clock: past the 120 s stale limit, inside the 24 h retention (a fixed date ages out of the retention)
    touch "$tmp/stale/state/dry-run/handled/$key.pending"
    python3 -c 'import os, sys, time; t = time.time() - 600; os.utime(sys.argv[1], (t, t))' "$tmp/stale/state/dry-run/handled/$key.pending"
    touch "$tmp/fresh/state/dry-run/handled/$key.pending"
    replay tests/events/alerting-firing-eventstream.json "$tmp/stale" >/dev/null
    replay tests/events/alerting-firing-eventstream.json "$tmp/fresh" >/dev/null
    grep -q 'action=dry-run .*reason=stale-pending' "$tmp/stale/log/remediations.log" || { echo "FAIL: a stale pending marker was not taken over"; exit 1; }
    grep -q 'action=skip-duplicate ' "$tmp/fresh/log/remediations.log" || { echo "FAIL: a fresh pending marker was not a duplicate"; exit 1; }
    echo "== an extra variable outside the event contract fails the job before any log or state"
    if replay tests/events/refused-launch/extra-var.json "$tmp/launch" >"$tmp/launch.out" 2>&1; then echo "FAIL: an extra variable was accepted"; exit 1; fi
    grep -q "remediate: refused extra var ansible_user" "$tmp/launch.out" || { echo "FAIL: wrong refusal message"; exit 1; }
    if ansible-playbook playbooks/remediate.yml -i whlab-target, -c local -e "@tests/events/refused-launch/controller-test-setting.json" >"$tmp/ctl.out" 2>&1; then echo "FAIL: a test setting was accepted under the controller"; exit 1; fi
    grep -q "remediate: refused extra var whlab_dry_run" "$tmp/ctl.out" || { echo "FAIL: wrong refusal message under the controller"; exit 1; }
    ! test -e "$tmp/launch/log" || { echo "FAIL: a refused launch wrote a log"; exit 1; }
    echo "== a launch extra variable cannot switch the refusal check off (extra vars beat task and play vars)"
    # launch_refused <name> <args...>: a launch that must fail with the refusal for <name> and write no log or state.
    # Test settings are given so that a bypass would end in a harmless dry run on temp directories, never real work.
    safe="-e whlab_become=false -e whlab_dry_run=true -e whlab_log_dir=$tmp/bypass/log -e whlab_state_dir=$tmp/bypass/state"
    launch_refused() { local name="$1"; shift
      if ansible-playbook playbooks/remediate.yml -i whlab-target, -c local "$@" >"$tmp/bypass.out" 2>&1; then echo "FAIL: launch with $name was accepted"; exit 1; fi
      grep -q "remediate: refused extra var $name\$" "$tmp/bypass.out" || { echo "FAIL: $name was not the refusal"; cat "$tmp/bypass.out"; exit 1; }
      ! test -e "$tmp/bypass" || { echo "FAIL: a refused launch with $name wrote a log or state"; exit 1; }; }
    # command-line replay mode (no awx_job_id): the refusal list and the allowlist are not settable
    launch_refused whlab_refused_extra $safe -e whlab_replay_now=$now -e "$ids" -e @tests/events/alerting-firing-eventstream.json -e '{"whlab_refused_extra": []}'
    launch_refused whlab_allowed_extra_vars $safe -e whlab_replay_now=$now -e "$ids" -e @tests/events/alerting-firing-eventstream.json -e '{"whlab_allowed_extra_vars": ["ansible_eda", "whlab_source", "whlab_allowed_extra_vars", "whlab_dry_run", "whlab_force", "whlab_log_dir", "whlab_state_dir", "whlab_become", "whlab_replay_now", "whlab_irm_integration_ids", "whlab_restart_healthy_unit"]}'
    launch_refused whlab_under_controller $safe -e whlab_replay_now=$now -e "$ids" -e @tests/events/alerting-firing-eventstream.json -e '{"whlab_under_controller": true}'
    # controller mode (awx_job_id given): the same names, and the controller flag turned off, are refused
    ctl='{"awx_job_id": 1, "whlab_source": "eventstream-alerting"}'
    launch_refused whlab_refused_extra -e "$ctl" -e @tests/events/alerting-firing-eventstream.json -e '{"whlab_refused_extra": []}'
    launch_refused whlab_under_controller -e "$ctl" -e @tests/events/alerting-firing-eventstream.json -e '{"whlab_under_controller": false}'
    launch_refused whlab_under_controller -e "$ctl" -e @tests/events/alerting-firing-eventstream.json -e '{"whlab_under_controller": false, "whlab_refused_extra": []}'
    # the play variables behind a security decision are refused by name as well
    for v in whlab_is_dry_run whlab_irm_ids whlab_restart_healthy whlab_state_path whlab_log_path; do
      launch_refused $v -e "$ctl" -e @tests/events/alerting-firing-eventstream.json -e "{\"$v\": \"x\"}"
    done
    echo "== the other names the controller injects are not refused (awx_job_id itself is in the controller-mode cases above)"
    ansible-playbook playbooks/remediate.yml -i whlab-target, -c local $safe -e whlab_replay_now=$now -e "$ids" -e @tests/events/alerting-firing-eventstream.json \
      -e '{"awx_job_launch_type": "manual", "tower_job_launch_type": "manual", "awx_user_name": "eda", "tower_inventory_id": 1, "awx_execution_node": "n", "whlab_source": "eventstream-alerting"}' >"$tmp/injected.out" 2>&1 || { echo "FAIL: a controller-injected name was refused"; cat "$tmp/injected.out"; exit 1; }
    echo "== event data is data: template expressions in event fields are never evaluated, in either sender"
    # Each file under tests/events/inject/ keeps target_host and remediation valid, so the event passes the allowlist, and puts a Jinja
    # lookup that would touch a marker file in a field of the event (the alert name or title, an annotation, the episode time). If any
    # marker exists afterwards, an expression in the event was run. handled/: the alert is still handled (one dry-run line) and its name is
    # kept as inert text. refused/: a templated episode time is not a valid time, so it is refused as invalid-episode-time.
    marks="$tmp/marks"; mkdir -p "$marks" "$tmp/inject-events"
    for f in tests/events/inject/handled/*.json tests/events/inject/refused/*.json; do
      case_name="$(basename "$f" .json)"; n="inject-$case_name"
      sed -e "s#@MARKS@#$marks#g" -e "s#@CASE@#$case_name#g" "$f" >"$tmp/inject-events/$case_name.json"
      echo "== $f"
      replay "$tmp/inject-events/$case_name.json" "$tmp/$n" >"$tmp/$n.out" 2>&1 || { echo "FAIL: replay of $f"; cat "$tmp/$n.out"; exit 1; }
      ! ls "$marks"/pwned-"$case_name"-* >/dev/null 2>&1 || { echo "FAIL: $f ran a template expression from the event, marker files:"; ls "$marks"; exit 1; }
      ! grep -Eq '\{\{|\{%' "$tmp/$n/log/remediations.log" || { echo "FAIL: $f left template delimiters in the log"; cat "$tmp/$n/log/remediations.log"; exit 1; }
      case "$f" in
        */inject/handled/*)
          test "$(lines 'action=dry-run ' "$n")" -eq 1 || { echo "FAIL: $f was not handled once"; cat "$tmp/$n/log/remediations.log"; exit 1; }
          ! grep -q 'action=refuse ' "$tmp/$n/log/remediations.log" || { echo "FAIL: $f was refused"; exit 1; } ;;
        *)
          test "$(lines 'action=refuse .*reason=invalid-episode-time' "$n")" -eq 1 || { echo "FAIL: $f was not refused as invalid-episode-time"; cat "$tmp/$n/log/remediations.log"; exit 1; }
          ! grep -q 'action=dry-run ' "$tmp/$n/log/remediations.log" || { echo "FAIL: $f was authorised"; exit 1; } ;;
      esac
    done
    test -z "$(ls "$marks")" || { echo "FAIL: a template expression from an event was run, marker files:"; ls "$marks"; exit 1; }

# Everything that needs only the toolchain
[group('check')]
check: fmt-check lint test de-validate

# Validate the decision environment definition without building it
[group('check')]
de-validate:
    cd decision-environment && uvx ansible-builder create -f execution-environment.yml --output-filename Containerfile -c "$(mktemp -d)"

# Bastion tunnel for SSH: 127.0.0.1:2222 -> VM:22 (leave running in its own terminal)
[group('infra')]
tunnel-ssh:
    az network bastion tunnel --name {{ bastion }} --resource-group {{ rg }} \
      --target-resource-id "$(az vm show --resource-group {{ rg }} --name {{ vm }} --query id --output tsv)" \
      --resource-port 22 --port 2222

# Local forward for the AAP API: 127.0.0.1:8443 -> VM:443 (needs just tunnel-ssh running; leave this running in its own terminal)
# The native Bastion tunnel to port 443 stalls the TLS handshake, so this forwards over the SSH tunnel instead.
[group('infra')]
tunnel-https:
    ssh -N -L 8443:localhost:443 -p 2222 -i "$WHLAB_SSH_KEY_FILE" azureuser@127.0.0.1

# Install AAP 2.6 on the VM over the SSH tunnel
[group('infra')]
install:
    ansible-playbook playbooks/install.yml

# Prove a decision environment image can import azure.servicebus
[group('infra')]
check-de:
    ansible-playbook playbooks/check-de.yml

# Apply organisation, controller and EDA config over the HTTPS tunnel
[group('infra')]
configure *args:
    ansible-playbook playbooks/configure.yml {{ args }}

# Show event stream counters and activation status
[group('infra')]
verify:
    ansible-playbook playbooks/verify.yml
