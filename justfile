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

# Syntax-check every playbook, then replay every sample event through remediate.yml in dry-run mode
[group('check')]
test:
    for p in install configure check-de verify remediate; do ansible-playbook --syntax-check -i inventory/hosts.example.yml playbooks/$p.yml; done
    tmp="$(mktemp -d)"; \
    for f in tests/events/*.json; do \
      echo "== $f"; \
      ansible-playbook playbooks/remediate.yml -i whlab-target, -c local \
        -e whlab_become=false -e whlab_dry_run=true \
        -e "whlab_log_dir=$tmp/log" -e "whlab_state_dir=$tmp/state" -e "@$f"; \
    done; \
    cat "$tmp/log/remediations.log"; rm -rf "$tmp"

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

# Bastion tunnel for the AAP API: 127.0.0.1:8443 -> VM:443 (leave running in its own terminal)
[group('infra')]
tunnel-https:
    az network bastion tunnel --name {{ bastion }} --resource-group {{ rg }} \
      --target-resource-id "$(az vm show --resource-group {{ rg }} --name {{ vm }} --query id --output tsv)" \
      --resource-port 443 --port 8443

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
