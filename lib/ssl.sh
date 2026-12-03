#!/bin/bash
# SSL library: Let's Encrypt certificate management via Certbot
#
# Building blocks: certbot checks, cert queries
# High-level ops: setup, delete, renewal, bulk recreation

[[ -n "${_SSL_SOURCED:-}" ]] && return
_SSL_SOURCED=1

source "${BASH_SOURCE%/*}/core.sh"
source "${BASH_SOURCE%/*}/config.sh"
source "${BASH_SOURCE%/*}/security.sh"
source "${BASH_SOURCE%/*}/vhost.sh"

# =============================================================================
# BUILDING BLOCKS
# =============================================================================

# Check if certbot is installed
certbot_installed() {
    command_exists "certbot"
}

# Install certbot via apt-get
install_certbot() {
    log_info "Installing Certbot and Apache plugin..."

    if ! apt-get update -qq; then
        log_error "apt-get update failed"
        return 1
    fi

    if ! apt-get install -y -qq certbot python3-certbot-apache; then
        log_error "Certbot installation failed"
        return 1
    fi

    if ! certbot_installed; then
        log_error "Certbot installed but not available"
        return 1
    fi

    audit_log "INFO" "Installed Certbot"
    log_info "Certbot installed successfully"
}

# Check if a certificate exists for a domain
cert_exists() {
    local domain="$1"
    [[ -d "${ST_LETSENCRYPT_LIVE_DIR:-/etc/letsencrypt/live}/${domain}" ]]
}

# Get certificate expiry date for a domain
get_cert_expiry() {
    local domain="$1"
    local cert="${ST_LETSENCRYPT_LIVE_DIR:-/etc/letsencrypt/live}/${domain}/cert.pem"

    if [[ ! -f "$cert" ]]; then
        return 1
    fi

    openssl x509 -in "$cert" -noout -enddate 2>/dev/null | cut -d= -f2
}

# Fix SSL vhost config: certbot --apache rewrites http://localhost to https://localhost
# in ProxyPass/ProxyPassReverse lines. Internal backends always use plain HTTP —
# SSL terminates at Apache, not at the backend service.
# Covers: localhost, 127.0.0.1, [::1] — with or without explicit port.
fix_ssl_proxy_config() {
    local domain="$1"
    local apache_sites="${ST_APACHE_SITES_AVAILABLE:-/etc/apache2/sites-available}"
    local ssl_conf="${apache_sites}/${domain}-le-ssl.conf"

    [[ -f "$ssl_conf" ]] || return 0
    grep -q "ProxyPass" "$ssl_conf" || return 0

    if ! sed -i -E 's#(ProxyPass(Reverse)?[[:space:]]+[^[:space:]]+[[:space:]]+)https://(localhost|127\.0\.0\.1|\[::1\])([:/])#\1http://\3\4#g' "$ssl_conf"; then
        log_warn "Could not fix proxy passthrough in SSL config: ${ssl_conf}"
        return 1
    fi

    log_info "Fixed SSL vhost proxy passthrough for $domain (http:// restored for localhost)"
}

# Fix SSL vhost config: certbot --apache copies the port 80 vhost into
# <domain>-le-ssl.conf. A www redirect created before the certificate points to
# http://, so in the copy every https request would be sent back to http.
# Rewrites the redirect targets of the www rules written by add_www_redirect.
fix_ssl_redirect_scheme() {
    local domain="$1"
    local apache_sites="${ST_APACHE_SITES_AVAILABLE:-/etc/apache2/sites-available}"
    local ssl_conf="${apache_sites}/${domain}-le-ssl.conf"
    local escaped="${domain//./\\.}"

    [[ -f "$ssl_conf" ]] || return 0
    # The patterns are regular expressions: the single-quoted $ must stay literal
    # shellcheck disable=SC2016
    grep -qE 'RewriteRule \^\(\.\*\)\$ http://(www\.)?'"$escaped"'\$1' "$ssl_conf" || return 0

    # shellcheck disable=SC2016
    if ! sed -i -E 's#(RewriteRule \^\(\.\*\)\$ )http://((www\.)?'"$escaped"')(\$1)#\1https://\2\4#' "$ssl_conf"; then
        log_warn "Could not fix the www redirect in SSL config: ${ssl_conf}"
        return 1
    fi

    log_info "Fixed SSL vhost www redirect for $domain (https:// instead of http://)"
}

# =============================================================================
# HIGH-LEVEL OPERATIONS
# =============================================================================

# Create SSL certificate for a domain
setup_ssl() {
    local domain="$1"
    local email="${2:-}"

    validate_input "$domain" "domain" || return 1

    if [[ "${ST_WEBSERVER:-apache}" != "apache" ]]; then
        log_error "SSL setup currently only supports Apache (ST_WEBSERVER=apache). Nginx SSL support is not yet implemented."
        return 1
    fi

    if ! apache_vhost_exists "$domain"; then
        log_error "Virtual host for '$domain' does not exist. Create it first."
        return 1
    fi

    # Ensure certbot is available
    if ! certbot_installed; then
        install_certbot || return 1
    fi

    # Determine email
    if [[ -z "$email" ]]; then
        if [[ -n "$ST_CERTBOT_EMAIL" ]]; then
            email="$ST_CERTBOT_EMAIL"
        else
            email="webmaster@${domain}"
        fi
    fi

    if ! validate_input "$email" "email"; then
        log_warn "Invalid email, using fallback"
        email="webmaster@${domain}"
    fi

    log_info "Creating SSL certificate for $domain..."
    echo "  Email: $email"
    echo "  Note:  the certificate only covers ${domain}; aliases such as www.${domain} are not included"

    if certbot --apache -d "$domain" --non-interactive --agree-tos --email "$email" 2>&1; then
        fix_ssl_proxy_config "$domain" || log_warn "Failed to fix proxy passthrough in SSL vhost for $domain"
        fix_ssl_redirect_scheme "$domain" || log_warn "Failed to fix the www redirect in SSL vhost for $domain"
        apache_reload || log_warn "Apache reload failed"
        audit_log "INFO" "Created SSL certificate for $domain"
        log_info "SSL certificate created for '$domain'"
        return 0
    else
        log_error "Failed to create SSL certificate for '$domain'"
        audit_log "ERROR" "Failed to create SSL certificate for $domain"
        return 1
    fi
}

# Delete SSL certificate for a domain
delete_ssl() {
    local domain="$1"

    validate_input "$domain" "domain" || return 1

    if [[ "${ST_WEBSERVER:-apache}" != "apache" ]]; then
        log_error "SSL management currently only supports Apache (ST_WEBSERVER=apache). Nginx SSL support is not yet implemented."
        return 1
    fi

    if ! cert_exists "$domain"; then
        log_error "No certificate found for '$domain'"
        return 1
    fi

    echo "WARNING: SSL certificate for '$domain' will be deleted!"
    confirm "Delete certificate?" || {
        echo "Aborted."
        return 1
    }

    if certbot delete --cert-name "$domain" --non-interactive 2>&1; then
        # Disable before removing the file: an enabled site would be left as a
        # dangling symlink in sites-enabled and the reload would fail on it
        apache_disable_site "${domain}-le-ssl" 2>/dev/null || true
        rm -f "${ST_APACHE_SITES_AVAILABLE:-/etc/apache2/sites-available}/${domain}-le-ssl.conf"
        apache_reload || log_warn "Apache reload failed"
        audit_log "INFO" "Deleted SSL certificate for $domain"
        log_info "SSL certificate deleted for '$domain'"
        return 0
    else
        log_error "Failed to delete certificate for '$domain'"
        audit_log "ERROR" "Failed to delete SSL certificate for $domain"
        return 1
    fi
}

# List all certificates with status
list_certificates() {
    print_header "SSL Certificates"

    if ! certbot_installed; then
        echo "Certbot is not installed"
        return 0
    fi

    certbot certificates 2>/dev/null || echo "No certificates found"
}

# Check for certificates expiring within N days
check_expiring_soon() {
    local days="${1:-30}"

    # The value is used in arithmetic, so only plain non-negative integers pass.
    # No leading zeros: bash would read "08" as an invalid octal number.
    if [[ ! "$days" =~ ^(0|[1-9][0-9]{0,5})$ ]]; then
        log_error "Invalid days value: $days (expected a non-negative integer)"
        return 1
    fi

    print_header "Certificates Expiring Within $days Days"

    local live_dir="${ST_LETSENCRYPT_LIVE_DIR:-/etc/letsencrypt/live}"
    if [[ ! -d "$live_dir" ]]; then
        echo "No certificates found"
        return 0
    fi

    local found=0
    for cert_dir in "$live_dir"/*/; do
        if [[ -d "$cert_dir" ]]; then
            local domain cert_file
            domain=$(basename "$cert_dir")
            cert_file="${cert_dir}cert.pem"

            if [[ -f "$cert_file" ]]; then
                local expiry_epoch now_epoch days_left
                expiry_epoch=$(date -d "$(openssl x509 -in "$cert_file" -noout -enddate | cut -d= -f2)" +%s 2>/dev/null)
                now_epoch=$(date +%s)
                days_left=$(((expiry_epoch - now_epoch) / 86400))

                if [[ $expiry_epoch -lt $now_epoch ]]; then
                    # Integer division truncates towards zero, so test the
                    # timestamps: a certificate that expired hours ago has days_left 0
                    local days_ago=$(((now_epoch - expiry_epoch) / 86400))
                    if [[ $days_ago -eq 0 ]]; then
                        echo "  $domain: expired today"
                    elif [[ $days_ago -eq 1 ]]; then
                        echo "  $domain: expired 1 day ago"
                    else
                        echo "  $domain: expired ${days_ago} days ago"
                    fi
                    found=1
                elif [[ $days_left -le $days ]]; then
                    echo "  $domain: expires in $days_left days"
                    found=1
                fi
            fi
        fi
    done

    if [[ $found -eq 0 ]]; then
        echo "  All certificates are valid for more than $days days"
    fi
}

# Setup automatic SSL renewal
setup_ssl_renewal() {
    if [[ "${ST_WEBSERVER:-apache}" != "apache" ]]; then
        log_error "SSL management currently only supports Apache (ST_WEBSERVER=apache). Nginx SSL support is not yet implemented."
        return 1
    fi

    local script_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    local renewal_src="${script_dir}/ssl-renewal.sh"
    local renewal_dest="${ST_SSL_RENEWAL_DEST:-/usr/local/bin/ssl-renewal.sh}"
    local cron_file="${ST_CRON_DIR:-/etc/cron.d}/ssl-renewal"

    # Install renewal script
    if [[ -f "$renewal_src" ]]; then
        install -m 755 "$renewal_src" "$renewal_dest" || return 1
    else
        # Generate inline if source not available
        cat >"$renewal_dest" <<'RENEWEOF' || return 1
#!/bin/bash
set -euo pipefail

# SSL Certificate Renewal Script
# Runs daily via cron, renews certs expiring within 30 days

LOG="/var/log/ssl-renewal.log"
DATE=$(date '+%Y-%m-%d %H:%M:%S')

echo "[$DATE] Starting SSL renewal check..." >> "$LOG"

certbot_exit=0
certbot renew --quiet --no-self-upgrade --apache >> "$LOG" 2>&1 || certbot_exit=$?
if [[ $certbot_exit -eq 0 ]]; then
    echo "[$DATE] Renewal completed successfully" >> "$LOG"
else
    echo "[$DATE] Renewal had issues (exit $certbot_exit), check certbot logs" >> "$LOG"
fi

systemctl reload apache2 >> "$LOG" 2>&1 || echo "[$DATE] Apache reload failed" >> "$LOG"
echo "[$DATE] SSL renewal process finished" >> "$LOG"
RENEWEOF
        chmod 755 "$renewal_dest" || return 1
    fi

    # Create cron job
    cat >"$cron_file" <<EOF || return 1
# SSL Certificate Renewal - daily at 3:30 AM
30 3 * * * root $renewal_dest
EOF
    chmod 644 "$cron_file" || return 1

    # Create log file
    touch /var/log/ssl-renewal.log || return 1
    chmod 644 /var/log/ssl-renewal.log || return 1

    audit_log "INFO" "SSL renewal configured"
    log_info "SSL renewal configured"
    echo "  Script:  $renewal_dest"
    echo "  Cron:    daily at 3:30 AM"
    echo "  Log:     /var/log/ssl-renewal.log"
    echo ""
    echo "Test with: sudo certbot renew --dry-run"
}

# Copy everything that belongs to the certificate of a domain into $2:
# certificate lineage (live, archive, renewal config) and the certbot SSL vhost,
# plus a marker when that vhost was enabled. Missing parts are skipped.
_ssl_snapshot() {
    local domain="$1" dest="$2"
    local live_dir="${ST_LETSENCRYPT_LIVE_DIR:-/etc/letsencrypt/live}"
    local le_root sites
    le_root=$(dirname "$live_dir")
    sites="${ST_APACHE_SITES_AVAILABLE:-/etc/apache2/sites-available}"

    [[ -d "${live_dir}/${domain}" ]] && { cp -a "${live_dir}/${domain}" "${dest}/live" || return 1; }
    [[ -d "${le_root}/archive/${domain}" ]] && { cp -a "${le_root}/archive/${domain}" "${dest}/archive" || return 1; }
    [[ -f "${le_root}/renewal/${domain}.conf" ]] && { cp -a "${le_root}/renewal/${domain}.conf" "${dest}/renewal.conf" || return 1; }
    if [[ -f "${sites}/${domain}-le-ssl.conf" ]]; then
        cp -a "${sites}/${domain}-le-ssl.conf" "${dest}/ssl-vhost.conf" || return 1
        if apache_vhost_enabled "${domain}-le-ssl"; then
            : >"${dest}/ssl-vhost.enabled" || return 1
        fi
    fi
    return 0
}

# Put the SSL vhost saved by _ssl_snapshot back and enable it again if it was
# enabled. Does not touch the certificate lineage and does not reload.
_ssl_restore_vhost() {
    local domain="$1" snapshot="$2"
    local sites="${ST_APACHE_SITES_AVAILABLE:-/etc/apache2/sites-available}"

    [[ -f "${snapshot}/ssl-vhost.conf" ]] || return 0
    cp -a "${snapshot}/ssl-vhost.conf" "${sites}/${domain}-le-ssl.conf" || return 1
    if [[ -f "${snapshot}/ssl-vhost.enabled" ]]; then
        apache_enable_site "${domain}-le-ssl" || return 1
    fi
    return 0
}

# Put back what _ssl_snapshot saved: remove whatever certbot left for the
# domain, copy the old lineage and SSL vhost back and reload. The snapshot is
# removed on success; if anything fails it is kept and the function returns 1.
_ssl_restore() {
    local domain="$1" snapshot="$2"
    local live_dir="${ST_LETSENCRYPT_LIVE_DIR:-/etc/letsencrypt/live}"
    local le_root ok=true
    le_root=$(dirname "$live_dir")

    rm -rf "${live_dir:?}/${domain}" "${le_root:?}/archive/${domain}"
    rm -f "${le_root}/renewal/${domain}.conf"
    if [[ -d "${snapshot}/live" ]]; then
        cp -a "${snapshot}/live" "${live_dir}/${domain}" || ok=false
    fi
    if [[ -d "${snapshot}/archive" ]]; then
        cp -a "${snapshot}/archive" "${le_root}/archive/${domain}" || ok=false
    fi
    if [[ -f "${snapshot}/renewal.conf" ]]; then
        cp -a "${snapshot}/renewal.conf" "${le_root}/renewal/${domain}.conf" || ok=false
    fi
    _ssl_restore_vhost "$domain" "$snapshot" || ok=false
    apache_reload || log_warn "Apache reload failed after restoring $domain"

    if [[ "$ok" == "true" ]]; then
        rm -rf "$snapshot"
        log_warn "Restored the previous certificate and SSL vhost for $domain"
    else
        log_error "Restoring $domain failed. The snapshot is kept in $snapshot"
        return 1
    fi
}

# Bulk recreate all SSL certificates with Apache plugin
recreate_all_ssl() {
    if [[ "${ST_WEBSERVER:-apache}" != "apache" ]]; then
        log_error "SSL management currently only supports Apache (ST_WEBSERVER=apache). Nginx SSL support is not yet implemented."
        return 1
    fi

    print_header "Bulk SSL Certificate Recreation"
    echo "This recreates ALL certificates using the Apache plugin."
    echo "Use this to fix renewal issues caused by mismatched methods."
    echo ""

    # Find all domains with certificates and vhosts
    local domains=()
    local live_dir="${ST_LETSENCRYPT_LIVE_DIR:-/etc/letsencrypt/live}"
    if [[ -d "$live_dir" ]]; then
        for cert_dir in "$live_dir"/*/; do
            if [[ -d "$cert_dir" ]]; then
                local domain
                domain=$(basename "$cert_dir")
                if [[ "$domain" != "*" ]] && apache_vhost_exists "$domain"; then
                    domains+=("$domain")
                fi
            fi
        done
    fi

    if [[ ${#domains[@]} -eq 0 ]]; then
        log_error "No certificates found"
        return 1
    fi

    echo "Found domains:"
    for domain in "${domains[@]}"; do
        echo "  - $domain"
    done
    echo ""

    echo "WARNING: All certificates will be deleted and recreated!"
    confirm "Continue?" || return 1

    local success=0 total=${#domains[@]}
    mkdir -p "$ST_BACKUP_DIR" || return 1

    # One domain at a time. Each domain is snapshotted first, so a failed
    # issuance (rate limit, DNS, network) puts the old certificate and SSL
    # vhost back instead of leaving the domain without TLS.
    for domain in "${domains[@]}"; do
        echo ""
        echo "Processing: $domain"
        local email="${ST_CERTBOT_EMAIL:-webmaster@${domain}}"
        local snapshot
        snapshot=$(mktemp -d "${ST_BACKUP_DIR}/ssl-recreate-XXXXXX") || {
            echo "  FAILED: $domain (could not create a snapshot, nothing was changed)"
            continue
        }
        if ! _ssl_snapshot "$domain" "$snapshot"; then
            echo "  FAILED: $domain (could not snapshot the certificate, nothing was changed)"
            rm -rf "$snapshot"
            continue
        fi

        apache_disable_site "${domain}-le-ssl" 2>/dev/null || true
        rm -f "${ST_APACHE_SITES_AVAILABLE:-/etc/apache2/sites-available}/${domain}-le-ssl.conf"
        if ! apache_reload; then
            log_error "Apache reload failed after removing the SSL vhost of $domain"
            # The certificate has not been touched yet: only the vhost comes back
            if _ssl_restore_vhost "$domain" "$snapshot"; then
                apache_reload || log_warn "Apache reload failed after restoring the SSL vhost of $domain"
                rm -rf "$snapshot"
                echo "  FAILED: $domain (old certificate kept)"
            else
                echo "  FAILED: $domain (restoring the SSL vhost failed, snapshot kept in $snapshot)"
            fi
            continue
        fi

        certbot delete --cert-name "$domain" --non-interactive >/dev/null 2>&1 || true
        if certbot --apache -d "$domain" --non-interactive --agree-tos --email "$email" --quiet; then
            # Same fix-ups as ssl create: certbot rewrites localhost backends to
            # https and copies an http www redirect into the SSL vhost
            fix_ssl_proxy_config "$domain" || log_warn "Failed to fix proxy passthrough in SSL vhost for $domain"
            fix_ssl_redirect_scheme "$domain" || log_warn "Failed to fix the www redirect in SSL vhost for $domain"
            echo "  OK: $domain"
            success=$((success + 1))
            rm -rf "$snapshot"
        elif _ssl_restore "$domain" "$snapshot"; then
            echo "  FAILED: $domain (old certificate restored)"
        else
            echo "  FAILED: $domain (restore failed, snapshot kept in $snapshot)"
        fi
    done

    # Summary
    echo ""
    echo "Results: $success/$total successful"

    if [[ $success -gt 0 ]]; then
        apache_reload || log_warn "Apache reload failed"
    fi

    echo ""
    echo "Verify with: sudo certbot renew --dry-run"
}

# =============================================================================
# WILDCARD SSL - DNS challenge
# =============================================================================

# Check if a DNS plugin is installed for certbot
certbot_dns_plugin_installed() {
    local provider="${1:-$ST_DNS_PROVIDER}"

    if [[ -z "$provider" ]]; then
        return 1
    fi
    validate_dns_provider "$provider" || return 1

    command_exists "certbot" && dpkg -l "python3-certbot-dns-${provider}" &>/dev/null
}

# Supported DNS providers for certbot
readonly _VALID_DNS_PROVIDERS="cloudflare digitalocean route53 google linode ovh"

# Validate DNS provider against whitelist
validate_dns_provider() {
    local provider="$1"
    local p
    for p in $_VALID_DNS_PROVIDERS; do
        [[ "$provider" == "$p" ]] && return 0
    done
    log_error "Unsupported DNS provider: $provider"
    log_error "Supported: $_VALID_DNS_PROVIDERS"
    return 1
}

# Install certbot DNS plugin
install_certbot_dns_plugin() {
    local provider="$1"

    validate_dns_provider "$provider" || return 1

    log_info "Installing certbot DNS plugin for $provider..."
    apt-get update -qq && apt-get install -y -qq "python3-certbot-dns-${provider}" 2>&1
}

# Get DNS credentials file path
get_dns_credentials_path() {
    local provider="${1:-$ST_DNS_PROVIDER}"

    if [[ -n "$ST_DNS_CREDENTIALS_FILE" ]]; then
        echo "$ST_DNS_CREDENTIALS_FILE"
    else
        # The provider becomes part of a file name
        validate_dns_provider "$provider" || return 1
        echo "/root/.certbot-dns-${provider}.ini"
    fi
}

# Setup wildcard SSL certificate via DNS challenge
setup_wildcard_ssl() {
    local domain="$1"
    local provider="${2:-$ST_DNS_PROVIDER}"

    validate_input "$domain" "domain" || return 1

    if [[ -z "$provider" ]]; then
        log_error "DNS provider not configured. Set ST_DNS_PROVIDER in config."
        echo "Supported providers: cloudflare, digitalocean, route53, google, linode, ovh"
        return 1
    fi
    # The provider ends up in certbot options and file names: whitelist it here,
    # not only when a missing plugin is installed
    validate_dns_provider "$provider" || return 1

    # Ensure certbot is installed
    if ! certbot_installed; then
        install_certbot || return 1
    fi

    # Ensure DNS plugin is installed
    if ! certbot_dns_plugin_installed "$provider"; then
        install_certbot_dns_plugin "$provider" || {
            log_error "Failed to install DNS plugin for $provider"
            return 1
        }
    fi

    # route53 has no credentials-file option: certbot-dns-route53 reads the
    # standard AWS credential chain (environment, ~/.aws/credentials, instance role)
    local creds_file=""
    if [[ "$provider" != "route53" ]]; then
        creds_file=$(get_dns_credentials_path "$provider")
    fi
    if [[ "$provider" != "route53" && ! -f "$creds_file" ]]; then
        log_error "DNS credentials file not found: $creds_file"
        echo ""
        echo "Create credentials file with your API key:"
        case "$provider" in
            cloudflare)
                echo "  echo 'dns_cloudflare_api_token = YOUR_TOKEN' >$creds_file"
                ;;
            digitalocean)
                echo "  echo 'dns_digitalocean_token = YOUR_TOKEN' >$creds_file"
                ;;
            *)
                echo "  See certbot-dns-$provider documentation"
                ;;
        esac
        echo "  chmod 600 $creds_file"
        return 1
    fi

    # Determine email
    local email="${ST_CERTBOT_EMAIL:-}"
    if [[ -z "$email" ]]; then
        email="webmaster@${domain}"
    fi

    log_info "Creating wildcard certificate for *.${domain}..."

    local -a dns_args=(--dns-"$provider")
    if [[ "$provider" != "route53" ]]; then
        dns_args+=(--dns-"${provider}"-credentials "$creds_file")
    fi

    certbot certonly \
        "${dns_args[@]}" \
        -d "${domain}" \
        -d "*.${domain}" \
        --email "$email" \
        --agree-tos \
        --non-interactive \
        2>&1 || {
        log_error "Failed to create wildcard certificate"
        return 1
    }

    audit_log "INFO" "Wildcard SSL created: *.${domain} (provider: $provider)"
    log_info "Wildcard certificate for *.${domain} created successfully"
    echo ""
    echo "Certificate covers: ${domain} and *.${domain}"
    echo "Note: You may need to manually configure Apache to use this certificate."
}
