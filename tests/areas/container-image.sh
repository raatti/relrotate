#!/usr/bin/env bash
# Image= in a quadlet: digests, pins, constant tags, rewriting, rootless owners.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "container image digests"
mkdir -p "$T/quadlet"; multi_recipe
ctr_recipe
d123="$(dig ghcr.io/example/demo:v1.2.3)"
ctr_fresh
check "update records the digest of the image it replaces" \
    bash -c "'$RR' update ctr 2>/dev/null && grep -qx '$d123' '$T/state/ctr'/quadlet.1.2.3.*.digest"
check "rollback points the tag back at that exact image" \
    bash -c "'$RR' rollback ctr 2>/dev/null && grep -qF 'tag ghcr.io/example/demo@$d123 ghcr.io/example/demo:v1.2.3' '$T/log/podman'"
ctr_fresh; "$RR" update ctr >/dev/null 2>&1; touch "$T/image-gone"
rc=0; out="$("$RR" rollback ctr 2>&1)" || rc=$?
check "an image that is gone everywhere: rollback still succeeds" test "$rc" = 0
check "  with a warning" grep -q 'level=warning.*could not point the tag back' <<<"$out"
ctr_fresh; touch "$T/no-digest"
check "no digest available: update still works" "$RR" update ctr
check "  and records none" bash -c "! ls '$T/state/ctr'/quadlet.*.digest 2>/dev/null"
ctr_fresh; echo PIN_DIGEST=yes >> "$T/etc/apps.d/ctr.conf"
check "PIN_DIGEST=yes: update succeeds" "$RR" update ctr
check "  Image= names tag and digest" grep -qx "Image=ghcr.io/example/demo:v1.3.0@$(dig ghcr.io/example/demo:v1.3.0+pulled)" "$T/quadlet/demo.container"
rm -f "$T/state/ctr/installed"
check "  the version is still read from the tag" bash -c "'$RR' check ctr 2>/dev/null | grep -q 'installed *1.3.0'"
ctr_fresh; touch "$T/no-digest"
check "PIN_DIGEST=yes without a digest fails before install" bash -c "! '$RR' update ctr 2>/dev/null && grep -qx 'Image=ghcr.io/example/demo:v1.2.3' '$T/quadlet/demo.container'"
sed -i 's/^PIN_DIGEST=yes/PIN_DIGEST=maybe/' "$T/etc/apps.d/ctr.conf"
check "PIN_DIGEST must be yes or no" test "$(rc_of "$RR" check ctr)" = 2
sed -i '/^PIN_DIGEST=/d' "$T/etc/apps.d/ctr.conf"
ctr_fresh; sed -i 's/^Image=.*/Image=ghcr.io\/example\/demo:latest/' "$T/quadlet/demo.container"
sed "s/^IMAGE=.*/IMAGE='ghcr.io\/example\/demo:latest'/" "$T/etc/apps.d/ctr.conf" > "$T/etc/apps.d/ctrl.conf"
rm -rf "$T/state/ctrl"; "$RR" adopt ctrl 1.2.3 >/dev/null
check "a tag that does not change (latest): the digest is read before the pull" \
    bash -c "'$RR' update ctrl 2>/dev/null && grep -qx '$(dig ghcr.io/example/demo:latest)' '$T/state/ctrl'/quadlet.1.2.3.*.digest"
rm -rf "$T/state/ctrl" "$T/etc/apps.d/ctrl.conf"
repo_of() { bash -c ". '$here/../lib/common.sh'; . '$here/../lib/layout-container.sh'; image_repo '$1'"; }
check "image_repo drops the tag" test "$(repo_of reg.example:5000/a/b:v1)" = reg.example:5000/a/b
check "image_repo keeps a registry port when there is no tag" test "$(repo_of reg.example:5000/a/b)" = reg.example:5000/a/b

section "container: quadlet on another version than recorded (killed after the flip)"
ctr_fresh; "$RR" update ctr >/dev/null 2>&1
echo 1.2.3 > "$T/state/ctr/installed"   # the run died before "installed" was written
cp "$T"/state/ctr/quadlet.1.2.3.*.bak "$T/bak.before"; ls "$T"/state/ctr/quadlet.1.2.3.*.digest > "$T/dig.list"
rm -f "$T/log/podman"
rc=0; out="$("$RR" update ctr 2>&1)" || rc=$?
check "quadlet on v1.3.0, installed 1.2.3: update exits 1" test "$rc" = 1
check "  names the tag found and the recorded version, advises adopt" grep -q 'tag v1.3.0 is not the recorded version 1.2.3.*relrotate adopt ctr 1.3.0' <<<"$out"
check "  says where the backup is to go back" grep -q 'restore .*demo.container from .*quadlet.1.2.3' <<<"$out"
check "  the 1.2.3 backup is unchanged" test "$(sha "$T/bak.before")" = "$(sha "$T"/state/ctr/quadlet.1.2.3.*.bak)"
check "  nothing was pulled" bash -c "! grep -q pull '$T/log/podman' 2>/dev/null"
check "  recorded as failed before install" grep -q 'nothing changed' "$T/state/ctr/last-result"
ctr_fresh; printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3 \r\n' > "$T/quadlet/demo.container"
check "Image= with trailing space and CR: the guard does not refuse" bash -c "'$RR' update ctr 2>/dev/null && grep -q '^Image=ghcr.io/example/demo:v1.3.0\$' '$T/quadlet/demo.container'"
ctr_fresh; printf '[Container]\nImage=ghcr.io/example/demo@sha256:%064d\n' 7 > "$T/quadlet/demo.container"; "$RR" adopt ctr 1.2.3 >/dev/null
check "digest-only Image= (no tag): the guard does not refuse" bash -c "'$RR' update ctr 2>/dev/null && grep -q '^Image=ghcr.io/example/demo:v1.3.0\$' '$T/quadlet/demo.container'"

section "container: how Image= is found and rewritten"
Q="$T/quadlet/demo.container"
q_img() { grep -qxF "$1" "$Q"; }
ctr_fresh; rm -rf "$T/quadlet-real"; mkdir -p "$T/quadlet-real"; printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$T/quadlet-real/demo.container"
chmod 640 "$T/quadlet-real/demo.container"; rm -f "$Q"; ln -s "$T/quadlet-real/demo.container" "$Q"
check "symlinked quadlet: update works" "$RR" update ctr
check "  the link is still a link" test -L "$Q"
check "  the target has the new image" grep -qxF 'Image=ghcr.io/example/demo:v1.3.0' "$T/quadlet-real/demo.container"
check "  and keeps its mode" test "$(stat -c %a "$T/quadlet-real/demo.container")" = 640
rm -f "$Q"; rm -rf "$T/quadlet-real"
ctr_fresh
printf '[Service]\nImage=not-this\n\n[Unit]\n# Image=old\n; Image=old\n\n[Container]\n# Image=old\nImage=second\nImage=ghcr.io/example/demo:v1.2.3\n\n[Install]\nImage=keep\n' > "$Q"
check "update with other Image= lines around" "$RR" update ctr
check "  the last Image= of [Container] is rewritten" q_img 'Image=ghcr.io/example/demo:v1.3.0'
check "  comments, other sections and an earlier Image= are left alone" bash -c "grep -qxF 'Image=not-this' '$Q' && grep -qxF '# Image=old' '$Q' && grep -qxF '; Image=old' '$Q' && grep -qxF 'Image=second' '$Q' && grep -qxF 'Image=keep' '$Q' && test \$(grep -c '^Image=ghcr' '$Q') = 1"
ctr_fresh; printf '[Container]\nImage=ghcr.io/example/other:v9.9.9\n[Container]\nImage=ghcr.io/example/demo:v1.2.3\n' > "$Q"
check "two [Container] sections: the last Image= is read" bash -c "'$RR' check ctr 2>/dev/null | grep -q 'installed *1.2.3'"
check "  and the only one rewritten" bash -c "'$RR' update ctr 2>/dev/null && grep -qxF 'Image=ghcr.io/example/other:v9.9.9' '$Q' && grep -qxF 'Image=ghcr.io/example/demo:v1.3.0' '$Q'"
ctr_fresh; printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3 \\\n  extra\n' > "$Q"; cp "$Q" "$T/q.before"
rc=0; out="$("$RR" update ctr 2>&1)" || rc=$?
check "a continued Image= line (trailing backslash): refused with a clear message, quadlet untouched" bash -c "test $rc != 0 && grep -q 'continued Image= line.*not supported' <<<\"\$1\" && cmp -s '$T/q.before' '$Q'" _ "$out"
out="$("$RR" doctor ctr 2>&1)" || true
check "  doctor reports it" grep -q 'continued Image= line.*not supported' <<<"$out"
if [[ "$(id -u)" != 0 ]]; then
    ctr_fresh; chmod 555 "$T/quadlet"
    rc=0; out="$("$RR" update ctr 2>&1)" || rc=$?
    chmod 755 "$T/quadlet"
    check "a quadlet that cannot be written (read-only directory): its own message, not 'no Image= line'" bash -c "test $rc != 0 && grep -q 'could not write the quadlet' <<<\"\$1\" && ! grep -q 'no Image= line' <<<\"\$1\"" _ "$out"
fi
ctr_fresh; printf '[Container]\nImage = ghcr.io/example/demo:v1.2.3\n' > "$Q"
check "Image = x with blanks around the = : check reads the version" bash -c "'$RR' check ctr 2>/dev/null | grep -q 'installed *1.2.3'"
check "  update works" "$RR" update ctr
check "  and writes Image=<image>" q_img 'Image=ghcr.io/example/demo:v1.3.0'
ctr_fresh; printf '[Container]\n  Image\t=  ghcr.io/example/demo:v1.2.3  \n' > "$Q"; "$RR" adopt ctr 1.2.3 >/dev/null
check "  tab and leading blanks too, the guard does not refuse" bash -c "'$RR' update ctr 2>/dev/null && grep -qxF 'Image=ghcr.io/example/demo:v1.3.0' '$Q'"
sed "s|^IMAGE=.*|IMAGE='ghcr.io/example/de\&mo\\\\1:\${TAG}'|" "$T/etc/apps.d/ctr.conf" > "$T/etc/apps.d/ctrx.conf"
ctr_fresh; rm -rf "$T/state/ctrx"; printf '[Container]\nImage=ghcr.io/example/de&mo\\1:v1.2.3\n' > "$Q"
check "an image with & and a backslash: update works" "$RR" update ctrx
check "  and is written as it is" q_img 'Image=ghcr.io/example/de&mo\1:v1.3.0'
rm -f "$T/etc/apps.d/ctrx.conf"; rm -rf "$T/state/ctrx"
ctr_fresh; printf '[Install]\nImage=x:v1.2.3\n[Container]\nPublishPort=1:1\n' > "$Q"
rc=0; out="$("$RR" update ctr 2>&1)" || rc=$?
check "no Image= in [Container]: refused, the quadlet is untouched" bash -c "test $rc != 0 && grep -qxF 'Image=x:v1.2.3' '$Q' && ! grep -q v1.3.0 '$Q'"

ctr_fresh; sed 's/^POLICY=.*/POLICY=major/' "$T/etc/apps.d/ctr.conf" > "$T/etc/apps.d/ctrp.conf"; echo PIN_DIGEST=yes >> "$T/etc/apps.d/ctrp.conf"
rm -rf "$T/state/ctrp"; "$RR" update ctrp >/dev/null 2>&1; echo 1.2.3 > "$T/state/ctrp/installed"; rm -f "$T/log/podman"
check "PIN_DIGEST=yes, quadlet on v2.0.0@sha256, installed 1.2.3: still refused" bash -c "! '$RR' update ctrp 2>/dev/null && ! grep -q pull '$T/log/podman' 2>/dev/null"
rm -rf "$T/state/ctrp" "$T/etc/apps.d/ctrp.conf"
ctr_fresh; sed -i 's/^Image=.*/Image=ghcr.io\/example\/demo:latest/' "$T/quadlet/demo.container"
sed "s/^IMAGE=.*/IMAGE='ghcr.io\/example\/demo:latest'/" "$T/etc/apps.d/ctr.conf" > "$T/etc/apps.d/ctrl.conf"
rm -rf "$T/state/ctrl"; "$RR" adopt ctrl 1.2.3 >/dev/null
check "constant tag (latest): the guard does not refuse" "$RR" update ctrl
rm -rf "$T/state/ctrl" "$T/etc/apps.d/ctrl.conf"
ctr_fresh; sed 's/^POLICY=.*/POLICY=major/' "$T/etc/apps.d/ctr.conf" > "$T/etc/apps.d/ctrp.conf"; echo PIN_DIGEST=yes >> "$T/etc/apps.d/ctrp.conf"
rm -rf "$T/state/ctrp"
check "PIN_DIGEST=yes: a second update from name:tag@sha256 works" bash -c "'$RR' update ctrp 2>/dev/null && '$RR' update ctrp 2>/dev/null && grep -q '^Image=ghcr.io/example/demo:v2.0.0@sha256:' '$T/quadlet/demo.container'"
rm -rf "$T/state/ctrp" "$T/etc/apps.d/ctrp.conf"
multi_reset; "$RR" adopt multi 1.2.3 >/dev/null
printf '[Container]\nImage=ghcr.io/example/ml:v1.3.0\n' > "$T/quadlet/ml.container"
check "set: the 2nd quadlet on another version refuses the update" bash -c "! '$RR' update multi 2>/dev/null && ! grep -q pull '$T/log/podman' 2>/dev/null && grep -q ':v1.2.3\$' '$T/quadlet/server.container'"
multi_reset; "$RR" adopt multi 1.2.3 >/dev/null
check "set: both quadlets on the recorded version update" "$RR" update multi
ctr_fresh; "$RR" update ctr >/dev/null 2>&1; rm -f "$T/state/ctr"/quadlet.*; "$RR" rollback ctr >/dev/null 2>&1
check "after a manual rollback without backup the next update works" bash -c "rm -f '$T/state/ctr/skip'; '$RR' update ctr 2>/dev/null && grep -q ':v1.3.0\$' '$T/quadlet/demo.container'"

section "constant tag: a failed update puts the tags a pull moved back"
cat > "$T/etc/apps.d/multil.conf" <<EOF
SOURCE=github:example/demo
POLICY=minor
LAYOUT=container
CONTAINERS=(
    '$T/quadlet/server.container|ghcr.io/example/server:latest'
    '$T/quadlet/ml.container|ghcr.io/example/ml:latest'
)
SERVICE="ml.service server.service"
HEALTH_RETRIES=1
HEALTH_DELAY=0
EOF
multil_reset() {
    reset_logs; rm -rf "$T/state/multil"
    printf '[Container]\nImage=ghcr.io/example/server:latest\n' > "$T/quadlet/server.container"
    printf '[Container]\nImage=ghcr.io/example/ml:latest\n' > "$T/quadlet/ml.container"
    "$RR" adopt multil 1.2.3 >/dev/null
}
tagged() { local r="ghcr.io/example/$1"; grep -qF "podman tag $r@$(dig "$r:latest") $r:latest" "$T/log/podman"; }
tagged_both() { tagged server && tagged ml; }
multil_reset; echo "ghcr.io/example/ml:latest" > "$T/fail-pull"
check "latest: 2nd pull fails: the update fails" bash -c "! '$RR' update multil 2>/dev/null"
check "  the 1st image's tag is pointed back at its recorded digest" tagged server
check "  the image whose pull failed is left alone" bash -c "! grep -q 'podman tag ghcr.io/example/ml' '$T/log/podman'"
multil_reset; touch "$T/fail-reload-once"
check "latest: daemon-reload fails in the flip: the update fails" bash -c "! '$RR' update multil 2>/dev/null"
check "  both tags are pointed back" tagged_both
multil_reset; touch "$T/fail-reload"
"$RR" update multil >/dev/null 2>&1 || true
check "latest: daemon-reload keeps failing: both tags are pointed back" tagged_both
multil_reset; echo "ghcr.io/example/ml:latest" > "$T/fail-pull"; touch "$T/fail-tag"
out="$("$RR" update multil 2>&1)" || true
check "latest: a retag that fails is logged as an error with image and digest" grep -q "level=err.*could not point the tag back.*image=ghcr.io/example/server:latest digest=$(dig ghcr.io/example/server:latest)" <<<"$out"
multi_reset; echo "ghcr.io/example/ml:v1.3.0" > "$T/fail-pull"; "$RR" update multi >/dev/null 2>&1 || true
check "version tags: a failed pull logs no tag call" bash -c "! grep -q '^podman tag' '$T/log/podman'"
multi_reset; touch "$T/fail-reload-once"; "$RR" update multi >/dev/null 2>&1 || true
check "version tags: a failed daemon-reload logs no tag call" bash -c "! grep -q '^podman tag' '$T/log/podman'"
rm -rf "$T/state/multil" "$T/etc/apps.d/multil.conf"

section "rootless quadlet: its owner's account does the file work"
reset_logs; rm -rf "$T/state/rl"
printf '[Container]\nImage=ghcr.io/example/demo:v1.2.3\nPublishPort=8080:8080\n' > "$T/quadlet/rl.container"
chmod 600 "$T/quadlet/rl.container"
cat > "$T/etc/apps.d/rl.conf" <<EOF
SOURCE=github:example/demo
POLICY=minor
LAYOUT=container
QUADLET=$T/quadlet/rl.container
QUADLET_USER=tenant
IMAGE='ghcr.io/example/demo:\${TAG}'
SERVICE=rl.service
HEALTH_RETRIES=1
HEALTH_DELAY=0
EOF
check "the version is read" bash -c "'$RR' check rl 2>/dev/null | grep -q '^installed *1.2.3'"
check "  through the owner's account, not by root" grep -qx "runuser -u tenant -- cat -- $T/quadlet/rl.container" "$T/log/runuser"
reset_logs
check "update exits 0" "$RR" update rl
check "  Image= bumped, other lines kept" bash -c "grep -qx 'Image=ghcr.io/example/demo:v1.3.0' '$T/quadlet/rl.container' && grep -qx 'PublishPort=8080:8080' '$T/quadlet/rl.container'"
check "  the quadlet was written by the owner's account" grep -q "^runuser -u tenant -- bash -c .* bash $T/quadlet/rl.container\$" "$T/log/runuser"
check "  its mode is unchanged" test "$(stat -c %a "$T/quadlet/rl.container")" = 600
check "  nothing is left next to it" bash -c "! ls '$T/quadlet' | grep -q 'rl.container.'"
reset_logs
check "rollback puts the old quadlet back" bash -c "'$RR' rollback rl 2>/dev/null && grep -qx 'Image=ghcr.io/example/demo:v1.2.3' '$T/quadlet/rl.container'"
check "  also through the owner's account" grep -q "^runuser -u tenant -- bash -c .* bash $T/quadlet/rl.container\$" "$T/log/runuser"
# a quadlet the owner's account cannot read: reported, not worked around as root
printf '#!/usr/bin/env bash\nexit 1\n' > "$T/bin/runuser.fail"; chmod +x "$T/bin/runuser.fail"
mv "$T/bin/runuser" "$T/bin/runuser.ok"; mv "$T/bin/runuser.fail" "$T/bin/runuser"
rm -f "$T/state/rl/installed"
check "when the owner's account cannot read the quadlet, the version is unknown" \
    bash -c "'$RR' check rl 2>/dev/null | grep -q '^installed *unknown'"
mv "$T/bin/runuser.ok" "$T/bin/runuser"
rm -f "$T/etc/apps.d/rl.conf" "$T/quadlet/rl.container"; rm -rf "$T/state/rl"

harness_report
