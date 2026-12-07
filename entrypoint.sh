#!/bin/bash
set -euo pipefail
# Unmatched globs expand to nothing instead of the literal pattern, so the
# artifact_*.jq / resource_*.jq loops below simply skip when no files match.
shopt -s nullglob

# Define colors
RED='\033[0;31m'
YELLOW='\033[0;33m'
GREEN='\033[0;32m'
NC='\033[0m' # No Color (reset)

entrypoint_dir="/massdriver"

params_path="$entrypoint_dir/params.json"
connections_path="$entrypoint_dir/connections.json"
config_path="$entrypoint_dir/config.json"
envs_path="$entrypoint_dir/envs.json"
secrets_path="$entrypoint_dir/secrets.json"

# Utility function for extracting JSON booleans with default values (since jq "//" doesn't work for properly for booleans)
jq_bool_default() {
  local query="${1:-}"
  local default="${2:-}"
  local data="${3:-}"

  if [ -z "$query" ] || [ -z "$default" ] || [ -z "$data" ]; then
    echo -e "${RED}jq_bool_default: missing argument(s)${NC}"
    exit 1
  fi
  
  jq -r "if $query == null then $default else $query end" "$data"
}

# Utility function for configuring SSH for private module access
setup_ssh() {
    local private_key
    private_key=$(jq -r '.ssh.private_key // empty' "$config_path")

    if [ -z "$private_key" ]; then
        return
    fi

    echo "Configuring SSH for private module access..."
    mkdir -p ~/.ssh
    chmod 700 ~/.ssh
    echo "$private_key" > ~/.ssh/id_rsa
    chmod 600 ~/.ssh/id_rsa

    # Accept new host keys on first connect, but reject changed keys
    cat > ~/.ssh/config <<EOF
Host *
    StrictHostKeyChecking accept-new
EOF
    chmod 600 ~/.ssh/config

    # Rewrite any https:// git URL to ssh://git@, so module sources using https are fetched via SSH
    git config --global url."ssh://git@".insteadOf "https://"

    echo -e "${GREEN}SSH configured successfully.${NC}"
}

# Utility function for creating an attestation. An attestation that can't be
# created never fails the deployment.
attest() {
    if ! xo attestation "$@"; then
        echo -e "${YELLOW}Warning: could not create the $1 attestation. Continuing.${NC}"
    fi
}

# Utility function for evaluating Checkov policies
evaluate_checkov() {
    if [ "$checkov_enabled" = "true" ]; then
        echo -e "\nEvaluating Checkov policies..."

        # The compliance attestation reads a full JSON report, which --quiet would
        # cut down to failed checks, so it gets a run of its own.
        if LOG_LEVEL=error checkov --repo-root-for-plan-enrichment . --deep-analysis --soft-fail --framework terraform_plan -f tfplan.json -o json > checkov.json; then
            attest compliance --format checkov --input checkov.json
        else
            echo -e "${YELLOW}Warning: could not run Checkov for the compliance attestation. Continuing.${NC}"
        fi

        checkov_flags=()

        if [ "$checkov_quiet" = "true" ]; then
            checkov_flags+=(--quiet)
        fi
        if [ "$checkov_halt_on_failure" = "false" ]; then
            checkov_flags+=(--soft-fail)
        fi

        # Setting log level error to avoid Checkov's unavoidable WARNING about not downloading external modules
        LOG_LEVEL=error checkov --repo-root-for-plan-enrichment . --deep-analysis "${checkov_flags[@]}" --framework terraform_plan -f tfplan.json
        echo -e "${GREEN}Checkov evaluation completed.${NC}"
    fi
}

# Extract provisioner configuration
json_output=$(jq -r '.json // false' "$config_path")
name_prefix=$(jq -r '.md_metadata.name_prefix' "$params_path")

# Extract Checkov configuration
checkov_enabled=$(jq_bool_default '.checkov.enable' true "$config_path")
checkov_quiet=$(jq_bool_default '.checkov.quiet' true "$config_path")
checkov_halt_on_failure=$(jq_bool_default '.checkov.halt_on_failure' false "$config_path")

# Configure TF_LOG for verbose OpenTofu logging (valid values: TRACE, DEBUG, INFO, WARN, ERROR, JSON, OFF)
tf_log=$(jq -r '.log_level // empty' "$config_path")
if [ -n "$tf_log" ]; then
    export TF_LOG="$tf_log"
fi

# Setup envs for Massdriver HTTP state backend.
if [ -z "${MASSDRIVER_INSTANCE_ID:-}" ]; then
    export MASSDRIVER_INSTANCE_ID=$(echo "$MASSDRIVER_PACKAGE_NAME" | sed 's/-[a-z0-9]\{4\}$//')
fi
export TF_HTTP_USERNAME=${MASSDRIVER_DEPLOYMENT_ID}
export TF_HTTP_PASSWORD=${MASSDRIVER_TOKEN}
export TF_HTTP_ADDRESS="${MASSDRIVER_URL}/state/${MASSDRIVER_INSTANCE_ID}/${MASSDRIVER_STEP_PATH}"
export TF_HTTP_LOCK_ADDRESS=${TF_HTTP_ADDRESS}
export TF_HTTP_UNLOCK_ADDRESS=${TF_HTTP_ADDRESS}

# Have to copy the secrets file to the bundle directory for backwards compatibility with the legacy provisioner.
# This has been deprecated and should be removed in the future once users have had a chance to update their bundles.
if [ -f "$secrets_path" ]; then
    cp "$secrets_path" "$entrypoint_dir/bundle/secrets.json"
fi

# TODO: this can eventually be removed after MASSDRIVER_PACKAGE_NAME is fully deprecated
if [ -z "${MASSDRIVER_INSTANCE_ID:-}" ]; then
    export MASSDRIVER_INSTANCE_ID=$(echo "$MASSDRIVER_PACKAGE_NAME" | sed 's/-[a-z0-9]\{4\}$//')
fi

cd "bundle/$MASSDRIVER_STEP_PATH"

# Copy the params/connections files to the step directory
cp "$connections_path" _connections.auto.tfvars.json
cp "$params_path" _params.auto.tfvars.json

tf_flags=(-input=false)
if [ "$json_output" = "true" ]; then
    tf_flags+=(-json)
fi

case $MASSDRIVER_DEPLOYMENT_ACTION in
    plan )
        command=plan
        ;;
    provision )
        command=apply
        ;;
    decommission )
        command=destroy
        tf_flags+=(-destroy)
        ;;
    *)
        echo -e "${RED}Error: Unsupported deployment action '$MASSDRIVER_DEPLOYMENT_ACTION'. Expected 'plan', 'provision', or 'decommission'.${NC}"
        exit 1
        ;;
esac

xo provisioner terraform backend http -s "$MASSDRIVER_STEP_PATH" -o backend.tf.json

setup_ssh

tofu init -input=false
tofu plan "${tf_flags[@]}" -out tf.plan

# Run validations if the command is not 'destroy'
if [ "$MASSDRIVER_DEPLOYMENT_ACTION" != "decommission" ]; then
    tofu show -json tf.plan | jq > tfplan.json

    # Run Checkov if enabled
    evaluate_checkov
fi

if [ "$MASSDRIVER_DEPLOYMENT_ACTION" = "plan" ]; then
    exit 0
fi

echo "Applying Terraform plan..."
tofu apply "${tf_flags[@]}" tf.plan

if tofu show -json -show-sensitive > state.json; then
    attest inventory --tool opentofu --tool-version "$(tofu version -json | jq -r '.terraform_version')" --input state.json
else
    echo -e "${YELLOW}Warning: could not read state for the inventory attestation. Continuing.${NC}"
fi

# Publish or delete resources based on deployment action
case "$MASSDRIVER_DEPLOYMENT_ACTION" in
    provision )
        tofu show -json -show-sensitive  | jq '.values.outputs // {} | with_entries(.value = .value.value)' > outputs.json
        xo resource provision -o outputs.json
        ;;
    decommission )
        xo resource decommission
        ;;
esac