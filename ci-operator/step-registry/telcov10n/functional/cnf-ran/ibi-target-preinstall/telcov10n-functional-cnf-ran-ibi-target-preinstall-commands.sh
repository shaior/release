#!/bin/bash
set +x
set -euo pipefail
umask 077

cleanup() {
  rm -rf -- "${TEMP_DIR}"
}

validate_inputs() {
  : "${TARGET_CLUSTER_NAME:?TARGET_CLUSTER_NAME is required}"
  if [[ ${IBU_ARM_IBX:-false} == true ]]; then
    SEED_VERSION=$(jq -er '.seed.version | strings | select(length > 0)' "${SHARED_DIR}/arm-ibx-releases.json")
    local tagged_image
    tagged_image=$(<"${SHARED_DIR}/arm-ibx-seed-image")
    [[ "${tagged_image}" == "${MIRROR_REGISTRY}/arm-ibx/seed:${VERSION}" ]]
    # The disconnected registry is reachable from the bastion. Use the hub pull
    # secret there and return only the digest to the CI container.
    local hub_config="/home/telcov10n/project/generated/${TARGET_CLUSTER_NAME}/auth/kubeconfig"
    local remote_args
    printf -v remote_args ' %q' "${hub_config}" "${tagged_image}"
    SEED_DIGEST=$(ssh -o BatchMode=yes -o StrictHostKeyChecking=no -i "${ANSIBLE_PRIVATE_KEY_FILE}" \
      "${BASTION_USER}@${BASTION_IP}" "bash -s --${remote_args}" <<'REMOTE'
set -euo pipefail
umask 077
authfile=$(mktemp)
trap 'rm -f -- "$authfile"' EXIT
oc --kubeconfig "$1" -n openshift-config get secret pull-secret -o 'jsonpath={.data.\.dockerconfigjson}' |
  base64 -d > "$authfile"
skopeo --override-arch arm64 inspect --tls-verify=false --authfile "$authfile" --format '{{.Digest}}' "docker://$2"
REMOTE
)
    : "${ZTP_TARGET_CLUSTERS_PATH:?Missing ARM target ClusterInstance directory}"
    GIT_REVISION=$(git ls-remote --exit-code "${ZTP_GIT_REPO}" "refs/heads/${ZTP_GIT_BRANCH:?}" | cut -f1)
    SEED_IMAGE="${tagged_image%:*}@${SEED_DIGEST}"
  else
    SEED_VERSION=$(<"${SHARED_DIR}/ibi-seed-version")
    SEED_DIGEST=$(<"${SHARED_DIR}/ibi-seed-digest")
    GIT_REVISION=$(<"${SHARED_DIR}/ibi-seed-git-revision")
    SEED_IMAGE="${MIRROR_REGISTRY}/ibu/seed@${SEED_DIGEST}"
  fi

  # The playbook validates the full version, registry and generated URLs.
  [[ "${VERSION}" =~ ^[0-9]+\.[0-9]+$ ]]
  if [[ "${SEED_VERSION}" != "${VERSION}."* ]]; then
    echo "Recorded seed version must belong to the ${VERSION} release family." >&2
    return 1
  fi
  [[ "$SEED_DIGEST" =~ ^sha256:[a-f0-9]{64}$ ]]
  [[ "$GIT_REVISION" =~ ^[a-f0-9]{40}$ ]]
  TARGET_SPOKE_NAME=$(printf '%s' "${TARGET_SPOKE_CLUSTER}" | tr -d "[]'\" ")
  [[ "${TARGET_SPOKE_NAME}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]
}

restore_target_inventory() {
  local name prefix=target-
  if [[ ${IBU_ARM_IBX:-false} == true ]]; then prefix=""; fi
  INVENTORY_PATH=/eco-ci-cd/inventories/ocp-deployment
  mkdir -p "${INVENTORY_PATH}/group_vars" "${INVENTORY_PATH}/host_vars"
  for name in all bastions; do
    cp "${SHARED_DIR}/${prefix}${name}" "${INVENTORY_PATH}/group_vars/${name}"
  done
  cp "${SHARED_DIR}/${prefix}bastion" "${INVENTORY_PATH}/host_vars/bastion"
}

create_work_directories() {
  TEMP_DIR=$(mktemp -d /tmp/ibi-preinstall.XXXXXX)
  trap cleanup EXIT
  WORK_DIR="/tmp/eco_gotests_ibi_preinstall/${TEMP_DIR##*/}"
  REPORT_DIR="${ARTIFACT_DIR}/ibi-preinstall"
  mkdir -p "${REPORT_DIR}"
  printf '%s\n' "${WORK_DIR}/report" > "${SHARED_DIR}/ibi-rp-preinstall-dir"
}

configure_ansible() {
  install -m 600 /var/group_variables/common/all/ansible_ssh_private_key "${TEMP_DIR}/ssh-key"
  export ANSIBLE_PRIVATE_KEY_FILE="${TEMP_DIR}/ssh-key"
  export ANSIBLE_HOST_KEY_CHECKING=False
  export ANSIBLE_SSH_RETRIES=3
  export ANSIBLE_TIMEOUT=600
  export ANSIBLE_REMOTE_TEMP=/tmp

  # Match hub deployment: read connection fields from the generated inventory.
  if ! BASTION_IP=$(grep -oP '(?<=ansible_host: ).*' "${INVENTORY_PATH}/host_vars/bastion" | sed "s/'//g") ||
     ! BASTION_USER=$(grep -oP '(?<=ansible_user: ).*' "${INVENTORY_PATH}/group_vars/all" | sed "s/'//g"); then
    echo "Could not read target bastion address and user from inventory." >&2
    return 1
  fi
  if [[ ! "${BASTION_IP} ${BASTION_USER}" =~ ^[^[:space:]]+[[:blank:]][^[:space:]]+$ ]]; then
    echo "Target bastion inventory must provide one address and one user." >&2
    return 1
  fi
}

redact_bastion() {
  local line
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line//${BASTION_USER}@${BASTION_IP}/<bastion>}"
    line="${line//${BASTION_IP}/<bastion>}"
    printf '%s\n' "${line}"
  done
}

prepare_launcher() {
  local site_path="${ZTP_TARGET_CLUSTERS_PATH:-${VERSION}/${TARGET_SPOKE_NAME}/clusterinstance}"
  local bmc_vars=()
  if [[ ${IBU_ARM_IBX:-false} == true ]]; then
    # Supply the spoke credentials privately to the bastion play.
    local spoke_dir="/var/host_variables/${TARGET_CLUSTER_NAME}/spoke-master0"
    jq -n --rawfile user "${spoke_dir}/bmc_user" --rawfile password "${spoke_dir}/bmc_password" \
      '{bmc_user: ($user | rtrimstr("\n")), bmc_password: ($password | rtrimstr("\n"))}' > "${TEMP_DIR}/bmc.json"
    bmc_vars=(--extra-vars "@${TEMP_DIR}/bmc.json")
  fi
  local site_config_url="${ZTP_GIT_REPO%.git}/-/raw/${GIT_REVISION}/${site_path}"
  cd /eco-ci-cd
  ansible-playbook ./playbooks/ran/ibi-preinstall-stage.yml \
    -i "${INVENTORY_PATH}/build-inventory.py" \
    --limit bastion \
    "${bmc_vars[@]}" \
    --extra-vars ibi_preinstall_phase=prepare \
    --extra-vars "ibi_hub_kubeconfig=/home/telcov10n/project/generated/${TARGET_CLUSTER_NAME}/auth/kubeconfig" \
    --extra-vars "ibi_seed_image=${SEED_IMAGE}" \
    --extra-vars "ibi_seed_version=${SEED_VERSION}" \
    --extra-vars "ibi_preinstall_registry=${MIRROR_REGISTRY}" \
    --extra-vars "ibi_site_config_url=${site_config_url}" \
    --extra-vars "ibi_work_dir=${WORK_DIR}" \
    --extra-vars '{"ibi_skip_tls_verify":true}' \
    2>&1 | redact_bastion | tee "${REPORT_DIR}/setup.log"
}

run_preinstall() {
  local playbook_rc=0 console_rc=0 test_rc
  local console_log="${REPORT_DIR}/report/console.log"
  ansible-playbook ./playbooks/ran/ibi-preinstall-stage.yml \
    -i "${INVENTORY_PATH}/build-inventory.py" --limit bastion \
    --extra-vars ibi_preinstall_phase=run \
    --extra-vars "ibi_work_dir=${WORK_DIR} ibi_report_dir=${REPORT_DIR}" \
    2>&1 | redact_bastion | tee "${REPORT_DIR}/execution.log" || playbook_rc=$?

  # The playbook collects artifacts even on failure; retain the full console in Prow.
  if [[ ! -f "$console_log" ]]; then console_log="${REPORT_DIR}/runner.log"; fi
  if [[ -f "$console_log" ]]; then
    redact_bastion < "$console_log" || console_rc=$?
  fi
  test -s "${REPORT_DIR}/execution-exit-code" || return 1
  test_rc=$(<"${REPORT_DIR}/execution-exit-code")
  [[ "$test_rc" =~ ^[0-9]+$ && "$test_rc" -le 255 ]] || return 1
  if (( test_rc != 0 )); then return "$test_rc"; fi
  if (( playbook_rc != 0 )); then return "$playbook_rc"; fi
  return "$console_rc"
}

main() {
  if [[ -f "${SHARED_DIR}/skip.txt" ]]; then
    echo "Skipping IBI target preinstall."
    return 0
  fi

  cd /eco-ci-cd
  restore_target_inventory
  create_work_directories
  configure_ansible
  validate_inputs
  prepare_launcher
  run_preinstall

  echo "IBI preinstall execution and report collection completed."
}

main "$@"
