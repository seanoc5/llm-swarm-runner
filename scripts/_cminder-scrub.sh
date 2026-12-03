# shellcheck shell=bash
# _cminder-scrub.sh — the one credential filter for text that goes to or comes from
# corpusminder (cminder-events.sh posts, cminder-wake-gate.sh briefs). Sourced, not run.
#
# SECRET_RE matches lines that look like credentials; cminder_scrub drops such lines
# whole (stdin -> stdout), plus any line containing the configured CMINDER_API_KEY.

# Lines that look like credentials. Dropped whole; never sent, never spooled.
SECRET_RE='(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{16,}|AKIA[0-9A-Z]{12,}|xox[abprs]-[A-Za-z0-9-]{10,}|cmapi_[A-Za-z0-9_-]{8,}|-----BEGIN [A-Z ]*PRIVATE KEY|[Bb]earer +[A-Za-z0-9._~+/=-]{12,}|([Tt]oken|[Ss]ecret|[Pp]assword|[Pp]asswd|[Aa]pi[_-]?[Kk]ey|[Aa]uthorization|[Cc]redential)[A-Za-z_]*[ \t]*[:=])'

cminder_scrub() {
    local line key="${CMINDER_API_KEY:-}"
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ $SECRET_RE ]] && continue
        [ "${#key}" -ge 8 ] && [[ "$line" == *"$key"* ]] && continue
        printf '%s\n' "$line"
    done
}
