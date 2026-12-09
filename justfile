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
# events under tests/events/reject/ (wrong integration, missing label, unknown target, unapproved action) must start nothing
[group('check')]
test:
    for p in install configure check-de verify remediate; do ansible-playbook --syntax-check -i inventory/hosts.example.yml playbooks/$p.yml; done
    tmp="$(mktemp -d)"; \
    replay() { ansible-playbook playbooks/remediate.yml -i whlab-target, -c local \
      -e whlab_become=false -e whlab_dry_run=true \
      -e "whlab_log_dir=$tmp/log" -e "whlab_state_dir=$tmp/state" -e "@$1"; }; \
    for f in tests/events/*.json tests/events/reject/*.json; do echo "== $f"; replay "$f"; done; \
    echo "== replay of a delivered event, must be logged as skip-duplicate and restart nothing"; \
    replay tests/events/alerting-firing-servicebus.json | tee "$tmp/dup.out"; \
    cat "$tmp/log/remediations.log"; \
    grep -q "logging skip-duplicate" "$tmp/dup.out" || { echo "FAIL: duplicate was not skipped"; exit 1; }; \
    test "$(grep -c "action=dry-run " "$tmp/log/remediations.log")" -eq 3 || { echo "FAIL: expected 3 handled lines (2 episodes of one alert, 1 IRM alert group)"; exit 1; }; \
    test "$(grep -c "action=skip-duplicate " "$tmp/log/remediations.log")" -ge 1 || { echo "FAIL: a duplicate delivery must log action=skip-duplicate"; exit 1; }; \
    test "$(grep "fingerprint=c6eadffa33fcdf37 " "$tmp/log/remediations.log" | grep -c "action=dry-run ")" -eq 2 || { echo "FAIL: two firing episodes must each be handled once"; exit 1; }; \
    ! grep -qi reject "$tmp/log/remediations.log" || { echo "FAIL: an unauthorised event started a remediation"; exit 1; }; \
    test -d "$tmp/state/dry-run/handled" && ! test -e "$tmp/state/handled" || { echo "FAIL: dry-run state leaked into the real state dir"; exit 1; }; \
    rm -rf "$tmp"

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
