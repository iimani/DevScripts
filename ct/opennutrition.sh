#!/usr/bin/env bash
_CS_DEFAULT_URL="https://raw.githubusercontent.com/community-scripts/DevScripts/main"
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Copyright (c) 2021-2026 community-scripts ORG
# Author: iimani
# License: MIT | https://github.com/community-scripts/DevScripts/raw/main/LICENSE
# Source: https://github.com/DuarteSantos8/openNutrition

APP="openNutrition"
var_tags="${var_tags:-health;nutrition}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-4096}"
var_disk="${var_disk:-8}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
#var_arm64="${var_arm64:-no}" # unset = ask the user; set yes/no only when verified
var_unprivileged="${var_unprivileged:-1}"

header_info "$APP"
variables
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/opennutrition ]]; then
    msg_error "No openNutrition Installation Found!"
    exit
  fi

  if check_for_gh_release "opennutrition" "DuarteSantos8/openNutrition" "" "" "v"; then
    msg_info "Stopping openNutrition"
    systemctl stop opennutrition
    msg_ok "Stopped openNutrition"

    NODE_VERSION="22" setup_nodejs
    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "opennutrition" "DuarteSantos8/openNutrition" "tarball" "latest" "/opt/opennutrition" "" "v"

    msg_info "Building openNutrition"
    cd /opt/opennutrition
    $STD npm ci
    $STD npm run build
    msg_ok "Built openNutrition"

    msg_info "Starting openNutrition"
    systemctl start opennutrition
    msg_ok "Started openNutrition"
    msg_ok "Updated successfully!"
  fi
  exit
}

start
build_container
description

msg_ok "Completed Successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Access it using the following URL:${CL}"
echo -e "${GATEWAY}${BGN}http://${IP}:3000${CL}"
