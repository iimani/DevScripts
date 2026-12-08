#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# Author: iimani
# License: MIT | https://github.com/community-scripts/DevScripts/raw/main/LICENSE
# Source: https://github.com/DuarteSantos8/openNutrition

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

PG_VERSION="17" setup_postgresql
PG_DB_NAME="opennutrition" PG_DB_USER="opennutrition" PG_DB_EXTENSIONS="pg_trgm" setup_postgresql_db

NODE_VERSION="22" setup_nodejs
fetch_and_deploy_gh_release "opennutrition" "DuarteSantos8/openNutrition" "tarball" "latest" "/opt/opennutrition" "" "v"

msg_info "Building openNutrition"
cd /opt/opennutrition
$STD npm ci
$STD npm run build
msg_ok "Built openNutrition"

msg_info "Configuring openNutrition"
mkdir -p /opt/opennutrition_data/uploads
cat <<EOF >/opt/opennutrition_data/.env
NODE_ENV=production
NEXT_TELEMETRY_DISABLED=1
PORT=3000
HOSTNAME=0.0.0.0
DATABASE_URL=postgres://opennutrition:${PG_DB_PASS}@localhost:5432/opennutrition
AUTO_MIGRATE=true
UPLOAD_DIR=/opt/opennutrition_data/uploads
# Passkeys, the barcode camera and push need HTTPS on a hostname. Behind a reverse proxy set
# APP_URL to the address in the browser and TRUST_PROXY=true, then: systemctl restart opennutrition
APP_URL=http://${LOCAL_IP}:3000
TRUST_PROXY=false
REGISTRATION_OPEN=true
OFF_USER_AGENT="openNutrition (self-hosted; admin@example.com)"
EOF
chmod 600 /opt/opennutrition_data/.env
DATABASE_URL="postgres://opennutrition:${PG_DB_PASS}@localhost:5432/opennutrition" $STD npm run db:seed
msg_ok "Configured openNutrition"

msg_info "Creating Service"
cat <<EOF >/etc/systemd/system/opennutrition.service
[Unit]
Description=openNutrition
After=network.target postgresql.service
Requires=postgresql.service

[Service]
Type=simple
User=root
WorkingDirectory=/opt/opennutrition
EnvironmentFile=/opt/opennutrition_data/.env
ExecStart=/usr/bin/npm start
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now opennutrition
msg_ok "Created Service"

motd_ssh
customize
cleanup_lxc
