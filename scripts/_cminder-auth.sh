# shellcheck shell=bash
# _cminder-auth.sh — sourced helper (issue #1097): keep the corpusminder API key
# out of curl's argv, where `ps` and `systemctl status` would show it.
#
# Use:  curl ... -K <(cminder_auth_config) ...
# printf is a bash builtin, so the key never lands in any process's argument list;
# curl reads the header from the /dev/fd path. (Not `-H @-`: curl would swallow
# the calling loop's stdin.) Needs CMINDER_API_KEY set.
cminder_auth_config() {
    local k="$CMINDER_API_KEY"
    k="${k//\\/\\\\}"; k="${k//\"/\\\"}"
    printf 'header = "Authorization: Bearer %s"\n' "$k"
}
