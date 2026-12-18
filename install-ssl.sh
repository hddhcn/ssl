#!/usr/bin/env bash
# Ubuntu SSL 证书交互式安装/管理脚本（Let's Encrypt）
# 用法: sudo bash install-ssl.sh
#
# 功能:
#   1) 安装证书（域名手动输入，邮箱自动随机生成 Gmail，默认自动续期）
#   2) 手动续期证书
#   3) 手动删除证书
#   4) 查看证书信息
#   0) 退出
#
# 证书生成方式: 1=Certbot, 2=acme.sh（均为 standalone HTTP 验证）
# 安装/续期前自动释放 80 端口，完成后恢复被停止的服务。
#
# 输出:
#   公钥/证书链: /root/ygkkkca/cert.crt
#   私钥:        /root/ygkkkca/private.key
#
# 前提:
#   1. 域名 DNS 已解析到本服务器公网 IP
#   2. 云服务器安全组/防火墙已放行 80 端口
#   3. 不支持泛域名（*.example.com 需 DNS 验证）
#
# 注意: 随机生成的 Gmail 仅作注册联系邮箱，大概率不是你的真实邮箱，
#       收不到到期提醒；请依赖自动续期，并定期用菜单 4 查看到期日。

set -Eeuo pipefail

CERT_DIR="/root/ygkkkca"
CERT_FILE="${CERT_DIR}/cert.crt"
KEY_FILE="${CERT_DIR}/private.key"
STATE_FILE="${CERT_DIR}/.ssl-install.conf"
STOPPED_FILE="${CERT_DIR}/.renew-stopped-services"
PRE_HOOK="${CERT_DIR}/renew-pre.sh"
POST_HOOK="${CERT_DIR}/renew-post.sh"

DOMAIN=""
EMAIL=""
METHOD=""
STOPPED_SERVICES=()
DEPS_READY=0

log()  { echo "[$(date '+%F %T')] $*"; }
warn() { echo "警告: $*" >&2; }
die()  { echo "错误: $*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || die "请用 root 运行: sudo bash $0"

# ---------------- 状态保存/读取 ----------------
save_state() {
  mkdir -p "${CERT_DIR}"; chmod 700 "${CERT_DIR}"
  {
    printf 'DOMAIN=%q\n' "${DOMAIN}"
    printf 'EMAIL=%q\n'  "${EMAIL}"
    printf 'METHOD=%q\n' "${METHOD}"
  } > "${STATE_FILE}"
  chmod 600 "${STATE_FILE}"
}

load_state() {
  DOMAIN=""; EMAIL=""; METHOD=""
  if [[ -f "${STATE_FILE}" ]]; then
    # shellcheck disable=SC1090
    source "${STATE_FILE}"
  fi
}

# ---------------- 随机 Gmail ----------------
random_gmail() {
  # 不要用 `tr < /dev/urandom | head -c 16`：在 set -o pipefail 下
  # tr 会收到 SIGPIPE（退出码 141），导致脚本在生成邮箱时直接退出。
  local rand
  rand="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  echo "ssl${rand}@gmail.com"
}

# ---------------- 依赖 ----------------
ensure_deps() {
  [[ "${DEPS_READY}" -eq 1 ]] && return 0
  log "安装依赖..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y ca-certificates curl openssl iproute2 psmisc socat
  DEPS_READY=1
}

# ---------------- 80 端口释放/恢复 ----------------
port80_in_use() {
  ss -H -ltn 'sport = :80' 2>/dev/null | grep -q .
}

restore_services() {
  local svc
  for svc in "${STOPPED_SERVICES[@]:-}"; do
    [[ -n "${svc}" ]] || continue
    log "恢复启动服务: ${svc}"
    systemctl start "${svc}" || warn "${svc} 启动失败，请手动检查: systemctl status ${svc}"
  done
  STOPPED_SERVICES=()
  rm -f "${STOPPED_FILE}"
}
trap restore_services EXIT

release_port80() {
  local svc ans
  mkdir -p "${CERT_DIR}"; chmod 700 "${CERT_DIR}"
  : > "${STOPPED_FILE}"
  log "检查并释放 80 端口..."
  for svc in nginx apache2 httpd caddy lighttpd; do
    if systemctl is-active --quiet "${svc}" 2>/dev/null; then
      log "停止占用 80 端口的服务: ${svc}"
      systemctl stop "${svc}"
      STOPPED_SERVICES+=("${svc}")
      echo "${svc}" >> "${STOPPED_FILE}"
    fi
  done
  sleep 2

  if port80_in_use; then
    echo "80 端口仍被占用，当前监听进程如下:"
    ss -ltnp 'sport = :80' || true
    read -r -p "是否强制结束占用 80 端口的进程？[y/N] " ans
    if [[ "${ans}" =~ ^[Yy]$ ]]; then
      fuser -k 80/tcp || true
      sleep 2
    fi
  fi

  if port80_in_use; then
    ss -ltnp 'sport = :80' || true
    die "80 端口仍被占用，无法用 standalone 方式申请/续期证书"
  fi
  log "80 端口已释放"
}

# ---------------- 自动续期钩子（续期时自动释放/恢复 80） ----------------
ensure_renew_hooks() {
  mkdir -p "${CERT_DIR}"; chmod 700 "${CERT_DIR}"
  cat > "${PRE_HOOK}" <<EOF
#!/usr/bin/env bash
# 续期前: 停止占用 80 端口的 Web 服务并记录
mkdir -p "${CERT_DIR}"
touch "${STOPPED_FILE}"
for svc in nginx apache2 httpd caddy lighttpd; do
  if systemctl is-active --quiet "\$svc" 2>/dev/null; then
    echo "\$svc" >> "${STOPPED_FILE}"
    systemctl stop "\$svc" || true
  fi
done
sleep 2
EOF
  cat > "${POST_HOOK}" <<EOF
#!/usr/bin/env bash
# 续期后: 恢复续期前被停止的服务
if [[ -f "${STOPPED_FILE}" ]]; then
  while read -r svc; do
    [[ -n "\$svc" ]] && systemctl start "\$svc" || true
  done < "${STOPPED_FILE}"
  rm -f "${STOPPED_FILE}"
fi
EOF
  chmod +x "${PRE_HOOK}" "${POST_HOOK}"
}

# 把续期钩子写入 acme.sh 域名配置（已有证书跳过签发时，--issue 的钩子参数不会保存）
set_acme_renew_hooks() {
  local conf
  for conf in "${HOME}/.acme.sh/${DOMAIN}/${DOMAIN}.conf" \
              "${HOME}/.acme.sh/${DOMAIN}_ecc/${DOMAIN}.conf"; do
    [[ -f "${conf}" ]] || continue
    sed -i '/^Le_PreHook=/d;/^Le_PostHook=/d' "${conf}"
    printf "Le_PreHook='%s'\nLe_PostHook='%s'\n" "${PRE_HOOK}" "${POST_HOOK}" >> "${conf}"
    log "已写入 acme.sh 自动续期钩子: ${conf}"
    return 0
  done
  warn "未找到 acme.sh 域名配置文件，自动续期时可能无法自动释放 80 端口"
}

# ---------------- 输入校验 ----------------
valid_domain() {
  [[ "$1" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]
}

prompt_domain() {
  local input=""
  while true; do
    if [[ -n "${DOMAIN}" ]]; then
      read -r -p "请输入域名 [${DOMAIN}]: " input
      input="${input:-${DOMAIN}}"
    else
      read -r -p "请输入域名（例如 example.com）: " input
    fi
    if valid_domain "${input}"; then
      DOMAIN="${input}"
      break
    fi
    echo "域名格式不正确，请重新输入（不支持泛域名 *.example.com）"
  done
}

prompt_method() {
  local input=""
  echo "请选择证书生成方式:"
  echo "  1) Certbot（Ubuntu 官方源，certbot.timer 自动续期）"
  echo "  2) acme.sh（轻量脚本，cron 自动续期）"
  while true; do
    read -r -p "请输入 1 或 2 [1]: " input
    input="${input:-1}"
    if [[ "${input}" == "1" || "${input}" == "2" ]]; then
      METHOD="${input}"
      break
    fi
    echo "只能输入 1 或 2"
  done
}

# ---------------- 证书验证 ----------------
verify_cert() {
  [[ -f "${CERT_FILE}" && -f "${KEY_FILE}" ]] || die "证书文件不存在: ${CERT_FILE} / ${KEY_FILE}"
  log "验证证书..."
  openssl x509 -noout -subject -issuer -dates -in "${CERT_FILE}"
  # 用公钥比对，RSA 和 ECDSA（Certbot 2.x 默认）证书都适用；
  # modulus 检查只适用于 RSA，EC 证书会误报。
  local cert_pub key_pub
  cert_pub="$(openssl x509 -noout -pubkey -in "${CERT_FILE}" 2>/dev/null || true)"
  key_pub="$(openssl pkey -pubout -in "${KEY_FILE}" 2>/dev/null || true)"
  if [[ -n "${cert_pub}" && -n "${key_pub}" && "${cert_pub}" == "${key_pub}" ]]; then
    log "证书与私钥匹配"
  else
    warn "未能确认证书与私钥匹配，请检查 ${CERT_FILE} 与 ${KEY_FILE}"
  fi
  ls -l "${CERT_FILE}" "${KEY_FILE}"
}

# ---------------- 安装 ----------------
install_cert() {
  ensure_deps
  load_state
  echo "=== 安装 SSL 证书 ==="
  prompt_domain
  prompt_method
  EMAIL="$(random_gmail)"

  echo
  echo "域名:     ${DOMAIN}"
  echo "邮箱:     ${EMAIL}（自动随机生成，仅作注册联系邮箱，收不到到期提醒）"
  echo "方式:     $([[ "${METHOD}" == "1" ]] && echo Certbot || echo acme.sh)"
  echo "证书路径: ${CERT_FILE}"
  echo "私钥路径: ${KEY_FILE}"
  echo "自动续期: 开启（默认）"
  local ans=""
  read -r -p "确认开始安装？安装前会临时停止占用 80 端口的 Web 服务 [y/N] " ans
  [[ "${ans}" =~ ^[Yy]$ ]] || { echo "已取消"; return 0; }

  mkdir -p "${CERT_DIR}"; chmod 700 "${CERT_DIR}"
  ensure_renew_hooks
  release_port80

  if [[ "${METHOD}" == "1" ]]; then
    log "使用 Certbot 申请证书..."
    apt-get install -y certbot
    certbot certonly --standalone --preferred-challenges http \
      -d "${DOMAIN}" --agree-tos --non-interactive --email "${EMAIL}"

    local src_dir="/etc/letsencrypt/live/${DOMAIN}"
    [[ -f "${src_dir}/fullchain.pem" && -f "${src_dir}/privkey.pem" ]] \
      || die "Certbot 未生成预期文件: ${src_dir}"
    install -m 644 "${src_dir}/fullchain.pem" "${CERT_FILE}"
    install -m 600 "${src_dir}/privkey.pem" "${KEY_FILE}"

    # 自动续期: timer + 续期前后释放/恢复 80 + 续期后同步到目标路径
    mkdir -p /etc/letsencrypt/renewal-hooks/pre \
             /etc/letsencrypt/renewal-hooks/post \
             /etc/letsencrypt/renewal-hooks/deploy
    cp -f "${PRE_HOOK}"  /etc/letsencrypt/renewal-hooks/pre/ygkkkca-release-80.sh
    cp -f "${POST_HOOK}" /etc/letsencrypt/renewal-hooks/post/ygkkkca-restore-80.sh
    cat > /etc/letsencrypt/renewal-hooks/deploy/ygkkkca-copy-cert.sh <<EOF
#!/usr/bin/env bash
set -e
mkdir -p "${CERT_DIR}"
install -m 644 "\${RENEWED_LINEAGE}/fullchain.pem" "${CERT_FILE}"
install -m 600 "\${RENEWED_LINEAGE}/privkey.pem" "${KEY_FILE}"
EOF
    chmod +x /etc/letsencrypt/renewal-hooks/pre/ygkkkca-release-80.sh \
             /etc/letsencrypt/renewal-hooks/post/ygkkkca-restore-80.sh \
             /etc/letsencrypt/renewal-hooks/deploy/ygkkkca-copy-cert.sh
    systemctl enable --now certbot.timer 2>/dev/null || warn "certbot.timer 启用失败，请手动检查"
    log "自动续期已开启（certbot.timer，续期时自动释放/恢复 80 端口并同步证书）"
  else
    log "使用 acme.sh 申请证书..."
    local acme="${HOME}/.acme.sh/acme.sh"
    if [[ ! -x "${acme}" ]]; then
      curl -fsSL https://get.acme.sh | sh -s "email=${EMAIL}"
    fi
    [[ -x "${acme}" ]] || die "acme.sh 安装失败"
    "${acme}" --set-default-ca --server letsencrypt
    # pre/post hook 随证书保存，cron 自动续期时自动释放/恢复 80 端口
    # 若该域名已有未到期证书，acme.sh 会提示 Skipping 并以非零状态退出；
    # 此时不算失败，继续把已有证书安装到目标路径。
    if ! "${acme}" --issue --standalone --httpport 80 -d "${DOMAIN}" \
      --pre-hook "${PRE_HOOK}" --post-hook "${POST_HOOK}"; then
      local existing_cer=""
      for existing_cer in "${HOME}/.acme.sh/${DOMAIN}/${DOMAIN}.cer" \
                          "${HOME}/.acme.sh/${DOMAIN}_ecc/${DOMAIN}.cer"; do
        if [[ -f "${existing_cer}" ]] && openssl x509 -checkend 0 -noout -in "${existing_cer}" >/dev/null 2>&1; then
          log "该域名已有未到期证书，跳过重新签发，直接安装已有证书到目标路径"
          break
        fi
        existing_cer=""
      done
      [[ -n "${existing_cer}" ]] || die "acme.sh 申请证书失败，且未找到可用的已有证书"
    fi
    "${acme}" --install-cert -d "${DOMAIN}" \
      --key-file "${KEY_FILE}" \
      --fullchain-file "${CERT_FILE}" \
      --reloadcmd "chmod 600 ${KEY_FILE}; chmod 644 ${CERT_FILE}"
    chmod 600 "${KEY_FILE}"; chmod 644 "${CERT_FILE}"
    set_acme_renew_hooks
    log "自动续期已开启（acme.sh cron，续期时自动释放/恢复 80 端口并同步证书）"
  fi

  save_state
  verify_cert
  restore_services
  echo
  echo "安装完成。Nginx 配置示例:"
  echo "  ssl_certificate     ${CERT_FILE};"
  echo "  ssl_certificate_key ${KEY_FILE};"
  echo "注意: /root 目录权限为 700，非 root 运行的程序可能读不到私钥。"
}

# ---------------- 手动续期 ----------------
renew_cert() {
  ensure_deps
  load_state
  echo "=== 手动续期证书 ==="
  if [[ -z "${DOMAIN}" || -z "${METHOD}" ]]; then
    echo "未找到已保存的安装记录，请手动输入。"
    prompt_domain
    prompt_method
  else
    echo "已保存记录: 域名=${DOMAIN}，方式=$([[ "${METHOD}" == "1" ]] && echo Certbot || echo acme.sh)"
    local ans=""
    read -r -p "续期该证书？[Y/n] " ans
    if [[ "${ans}" =~ ^[Nn]$ ]]; then
      prompt_domain
      prompt_method
    fi
  fi

  ensure_renew_hooks
  release_port80

  if [[ "${METHOD}" == "1" ]]; then
    command -v certbot >/dev/null 2>&1 || apt-get install -y certbot
    log "Certbot 强制续期 ${DOMAIN}..."
    certbot renew --cert-name "${DOMAIN}" --force-renewal
    local src_dir="/etc/letsencrypt/live/${DOMAIN}"
    [[ -f "${src_dir}/fullchain.pem" && -f "${src_dir}/privkey.pem" ]] \
      || die "续期后未找到证书文件: ${src_dir}"
    install -m 644 "${src_dir}/fullchain.pem" "${CERT_FILE}"
    install -m 600 "${src_dir}/privkey.pem" "${KEY_FILE}"
  else
    local acme="${HOME}/.acme.sh/acme.sh"
    [[ -x "${acme}" ]] || die "未找到 acme.sh: ${acme}"
    log "acme.sh 强制续期 ${DOMAIN}..."
    "${acme}" --renew -d "${DOMAIN}" --force
    "${acme}" --install-cert -d "${DOMAIN}" \
      --key-file "${KEY_FILE}" \
      --fullchain-file "${CERT_FILE}" \
      --reloadcmd "chmod 600 ${KEY_FILE}; chmod 644 ${CERT_FILE}"
    chmod 600 "${KEY_FILE}"; chmod 644 "${CERT_FILE}"
    set_acme_renew_hooks
  fi

  [[ -n "${EMAIL}" ]] || EMAIL="$(random_gmail)"
  save_state
  verify_cert
  restore_services
  echo "手动续期完成。"
}

# ---------------- 手动删除 ----------------
delete_cert() {
  load_state
  echo "=== 手动删除证书 ==="
  if [[ -z "${DOMAIN}" || -z "${METHOD}" ]]; then
    echo "未找到已保存的安装记录，请手动输入要删除的域名和方式。"
    prompt_domain
    prompt_method
  else
    echo "已保存记录: 域名=${DOMAIN}，方式=$([[ "${METHOD}" == "1" ]] && echo Certbot || echo acme.sh)"
  fi
  echo "将删除:"
  echo "  ${CERT_FILE}"
  echo "  ${KEY_FILE}"
  echo "  本地签发记录（$([[ "${METHOD}" == "1" ]] && echo Certbot || echo acme.sh)）及自动续期钩子"
  warn "删除后，引用该证书的网站在重载/重启时会启动失败；此操作只删本地证书，不向 CA 吊销。"
  local confirm=""
  read -r -p "确认删除吗？输入 Y 确认删除，输入 N 或直接回车放弃删除 [y/N] " confirm
  [[ "${confirm}" =~ ^[Yy]$ ]] || { echo "已放弃删除"; return 0; }

  if [[ "${METHOD}" == "1" ]]; then
    if command -v certbot >/dev/null 2>&1; then
      certbot delete --cert-name "${DOMAIN}" --non-interactive || warn "Certbot 删除记录失败或记录不存在"
    fi
    rm -f /etc/letsencrypt/renewal-hooks/pre/ygkkkca-release-80.sh \
          /etc/letsencrypt/renewal-hooks/post/ygkkkca-restore-80.sh \
          /etc/letsencrypt/renewal-hooks/deploy/ygkkkca-copy-cert.sh
  else
    local acme="${HOME}/.acme.sh/acme.sh"
    if [[ -x "${acme}" ]]; then
      "${acme}" --remove -d "${DOMAIN}" || warn "acme.sh 删除记录失败或记录不存在"
    fi
    rm -rf "${HOME}/.acme.sh/${DOMAIN}" "${HOME}/.acme.sh/${DOMAIN}_ecc"
  fi

  rm -f "${CERT_FILE}" "${KEY_FILE}" "${STATE_FILE}" "${STOPPED_FILE}" \
        "${PRE_HOOK}" "${POST_HOOK}"
  echo "证书已删除。如网站仍引用 ${CERT_FILE}，请先改配置再重载 Web 服务。"
}

# ---------------- 查看信息 ----------------
show_info() {
  load_state
  echo "=== 证书信息 ==="
  if [[ -n "${DOMAIN}" ]]; then
    echo "域名: ${DOMAIN}"
    echo "邮箱: ${EMAIL:-未知}"
    echo "方式: $([[ "${METHOD}" == "1" ]] && echo Certbot || echo acme.sh)"
  else
    echo "未找到已保存的安装记录。"
  fi
  if [[ -f "${CERT_FILE}" ]]; then
    openssl x509 -noout -subject -issuer -dates -in "${CERT_FILE}" || warn "证书文件无法解析"
    ls -l "${CERT_FILE}" "${KEY_FILE}" 2>/dev/null || true
  else
    echo "证书文件不存在: ${CERT_FILE}"
  fi
  if [[ "${METHOD}" == "1" ]]; then
    systemctl is-enabled certbot.timer 2>/dev/null | sed 's/^/certbot.timer: /' || true
    systemctl is-active  certbot.timer 2>/dev/null | sed 's/^/certbot.timer 状态: /' || true
  elif [[ "${METHOD}" == "2" ]]; then
    crontab -l 2>/dev/null | grep -i acme || echo "未在 crontab 中找到 acme.sh 自动续期任务"
  fi
}

# ---------------- 主菜单 ----------------
while true; do
  echo
  echo "========== SSL 证书管理 =========="
  echo "  1) 安装证书（域名手动输入，邮箱自动随机生成，默认自动续期）"
  echo "  2) 手动续期证书"
  echo "  3) 手动删除证书"
  echo "  4) 查看证书信息"
  echo "  0) 退出"
  echo "=================================="
  read -r -p "请选择 [0-4]: " choice
  case "${choice}" in
    1) install_cert ;;
    2) renew_cert ;;
    3) delete_cert ;;
    4) show_info ;;
    0) echo "已退出"; break ;;
    *) echo "无效选择，请输入 0-4" ;;
  esac
done
