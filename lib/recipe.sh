# shellcheck shell=bash
# shellcheck disable=SC2034,SC2153  # recipe variables are read by the other libs and the script
# relrotate: load and validate an app's recipe, and say whether the app can update.
#
#   valid_app_name NAME      is NAME a safe app name
#   load_recipe APP          set the defaults, source the recipe, validate it; dies
#                            (exit 2, or 1 for the state directory) on a bad recipe
#   recipe_probe APP         load_recipe in a subshell: a recipe may call exit, and
#                            layout validate dies, so a caller that must go on
#                            (doctor, adopt) asks here; prints the reason, returns 1
#   installed_version        print the installed version; returns 1 or 2 when it cannot
#   recipe_update_blocker    can this app update; sets RECIPE_CUR, RECIPE_VERSION_STATE
#                            and RECIPE_BLOCKED, returns the exit code update would use
#
# The callers word the findings themselves (die in update, doctor_bad in doctor).

# Must not start with a dot: "." and ".." would make STATE_DIR the parent.
valid_app_name() { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; }

load_recipe() {
    APP="$1"
    valid_app_name "$APP" || die 2 "invalid app name: $APP"
    local recipe="$CONF_DIR/apps.d/$APP.conf"
    [[ -r "$recipe" ]] || die 2 "no recipe: $recipe"

    # Defaults a recipe may override. Layout-specific ones (QUADLET, CONTAINERS,
    # LINKS, ...) stay here: the layout is only known after the recipe is
    # sourced, and a recipe may append to them (LINKS+=(...)) or its hooks read
    # them under set -u whatever the layout.
    SOURCE="" TAG_PREFIX="v" VERSION_REGEX="" ALLOW_PRERELEASE="no"
    ASSET="" VERIFY="" CHECKSUM_ASSET="" GPG_SIG_ASSET="" GPG_KEYRING=""
    POLICY="@global" MAJOR_ACTION="mail"
    LAYOUT="" TARGET="" RELEASES_DIR="" STRIP_COMPONENTS="" EXTRACT="auto"
    ARCHIVE_MEMBER="" OWNER="" MODE="0755" KEEP="3"
    QUADLET="" QUADLET_USER="" IMAGE="" CONTAINERS=() PIN_DIGEST="no" CHECKSUM_SIG_ASSET=""
    BACKUP_DIR="" BACKUP_KEEP="5"
    SERVICE="" RESTART="yes" HEALTH_URL="" HEALTH_RETRIES="5" HEALTH_DELAY="3"
    ROLLBACK="yes" ON_SECURITY_FAILURE="rollback" SECURITY_REGEX='(?i)\bsecurity\b|CVE-[0-9]{4}-[0-9]+'
    LINKS=() COPY=()
    unset -f pre_update post_extract post_flip healthcheck on_rollback current_version 2>/dev/null || true

    # The status of the recipe's last command ends up here; without the die, errexit
    # would stop the run silently with rc 1, and doctor would call the recipe loaded.
    # shellcheck disable=SC1090
    . "$recipe" || die 2 "$APP: the recipe $recipe ended with a failing command (status $?)"

    # The sentinel tells a recipe that sets POLICY from one that does not.
    if [[ "$POLICY" == "@global" ]]; then POLICY="$POLICY_DEFAULT" RECIPE_POLICY_SOURCE="$POLICY_SOURCE"
    else RECIPE_POLICY_SOURCE=recipe; fi

    STATE_DIR="$STATE_ROOT/$APP"
    mkdir -p "$STATE_DIR" || die 1 "$APP: cannot create the state directory $STATE_DIR"
    # Not fatal: on a read-only filesystem the run must get far enough to alert.
    chmod 0750 "$STATE_DIR" || log err msg="$APP: cannot set the mode of the state directory $STATE_DIR"

    [[ -n "$SOURCE" ]] || die 2 "$APP: SOURCE is not set"
    [[ -n "$LAYOUT" ]] || die 2 "$APP: LAYOUT is not set"
    case "$POLICY" in patch|minor|major) ;; *) die 2 "$APP: POLICY must be patch|minor|major" ;; esac
    # --policy (update, check): this run only, nothing is written to the recipe.
    if [[ -n "${POLICY_OPT:-}" ]]; then
        log info event=policy-override policy="$POLICY_OPT" recipe_policy="$POLICY"
        POLICY="$POLICY_OPT"
    fi
    [[ "$HEALTH_RETRIES" =~ ^[1-9][0-9]*$ ]] || die 2 "$APP: HEALTH_RETRIES must be a whole number, 1 or more"
    [[ "$HEALTH_DELAY" =~ ^[0-9]+(\.[0-9]+)?[smhd]?$ ]] || die 2 "$APP: HEALTH_DELAY must be a sleep duration (5, 2.5, 30s, 1m)"
    [[ "$KEEP" =~ ^[1-9][0-9]*$ ]] || die 2 "$APP: KEEP must be a whole number, 1 or more"
    [[ "$MIN_AGE_DAYS" =~ ^(0|[1-9][0-9]*)$ ]] || die 2 "$APP: MIN_AGE_DAYS must be a whole number of days"
    case "$PIN_DIGEST" in yes|no) ;; *) die 2 "$APP: PIN_DIGEST must be yes or no" ;; esac
    [[ "$BACKUP_KEEP" =~ ^[1-9][0-9]*$ ]] || die 2 "$APP: BACKUP_KEEP must be a whole number, 1 or more"
    [[ -z "$BACKUP_DIR" || "$BACKUP_DIR" == /* ]] || die 2 "$APP: BACKUP_DIR must be an absolute path"
    case "$ROLLBACK" in yes|no) ;; *) die 2 "$APP: ROLLBACK must be yes or no" ;; esac
    layout_known || die 2 "$APP: LAYOUT must be symlink|binary|container"
    case "$ON_SECURITY_FAILURE" in
        rollback) ;;
        maintenance) layout_supports maintenance || die 2 "$APP: ON_SECURITY_FAILURE=maintenance needs LAYOUT=symlink" ;;
        *) die 2 "$APP: ON_SECURITY_FAILURE must be rollback|maintenance" ;;
    esac
    jq -n --arg r "$SECURITY_REGEX" '"" | test($r)' >/dev/null 2>&1 || die 2 "$APP: SECURITY_REGEX is not a valid regex: $SECURITY_REGEX"
    layout validate
    ARCH="$(detect_arch)"
    return 0
}

# installed_version: print the installed version, cleaned (clean_version);
# nothing when unknown. Returns 1 when current_version fails, 2 when what it
# or the state says is not a version; both log why. While the maintenance
# page is up, it is the recorded version (maint_recorded).
installed_version() {
    local v
    if v="$(maint_recorded)"; then
        :
    elif declare -F current_version >/dev/null; then
        v="$(current_version 9>&-)" || { log err msg="current_version failed; cannot tell what is installed"; return 1; }
    elif state_has installed; then
        v="$(state_get installed)"
    else
        v="$(layout detect || true)"
    fi
    [[ -n "${v//[[:space:]]/}" ]] || return 0
    clean_version "$v" || { log err msg="installed version is not a version: $v"; return 2; }
}

# recipe_probe APP: load_recipe in a subshell, so a die or exit in the recipe or
# the layout check cannot end the caller's shell. On failure prints the reason
# (what follows the last msg= of the log line) and returns 1.
recipe_probe() {
    local err
    err="$( (load_recipe "$1") 2>&1 >/dev/null)" && return 0
    printf '%s\n' "${err##*msg=}"
    return 1
}

# recipe_update_blocker: can the loaded app update, and if not, why. Sets
#   RECIPE_CUR            the installed version ("" when unknown or unreadable)
#   RECIPE_VERSION_STATE  ok | unknown | unreadable (current_version failed) | invalid (not a version)
#   RECIPE_BLOCKED        the version of an incomplete rollback, "" when none
# and returns what update exits with: 0 when it can, 1 for unreadable or a
# blocking rollback, 2 for unknown or invalid; the first problem in that order.
# installed_version has logged the unreadable and invalid reasons already.
recipe_update_blocker() {
    local rc=0
    RECIPE_CUR="$(installed_version)" || rc=$?
    case "$rc" in
        0) RECIPE_VERSION_STATE=ok; [[ -n "$RECIPE_CUR" ]] || { RECIPE_VERSION_STATE=unknown; rc=2; } ;;
        1) RECIPE_VERSION_STATE=unreadable; RECIPE_CUR="" ;;
        *) RECIPE_VERSION_STATE=invalid; RECIPE_CUR="" ;;
    esac
    RECIPE_BLOCKED="$(state_blocked)" || RECIPE_BLOCKED=""
    if (( ! rc )) && [[ -n "$RECIPE_BLOCKED" ]]; then rc=1; fi
    return "$rc"
}
