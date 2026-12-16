set quiet
set shell := ['bash', '-euo', 'pipefail', '-c']
set script-interpreter := ['bash', '-euo', 'pipefail']
set default-list
set default-script

# Recipes run in this directory (kubernetes/apps/external-secrets).

[doc("Write a store's 1Password service account token as a SOPS Secret (homelab or homelab-apps) using 1Password CLI access")]
[group('external-secrets')]
token-secret store="homelab":
    case "{{ store }}" in
        homelab)
            tpl=stores/app/secret.yaml.tpl
            out=stores/app/onepassword-service-account.sops.yaml ;;
        homelab-apps)
            tpl=stores-apps/app/secret.yaml.tpl
            out=stores-apps/app/onepassword-apps-service-account.sops.yaml ;;
        *)
            just log error "Unknown store: use homelab or homelab-apps" store "{{ store }}"
            exit 1 ;;
    esac
    # Same directory, so the final mv is an atomic rename; the committed file
    # is only replaced once a complete, fully encrypted copy exists. Plaintext
    # only ever flows through the pipe and is never printed or written.
    tmp="$(mktemp "$out.tmp.XXXXXX")"
    trap 'rm -f "$tmp"' EXIT
    op inject --in-file "$tpl" \
        | sops encrypt --filename-override "kubernetes/apps/external-secrets/$out" \
            --input-type yaml --output-type yaml /dev/stdin > "$tmp"
    # Round trip: catches a bad MAC or a file our key cannot decrypt. Prints nothing.
    sops decrypt --input-type yaml --output-type yaml "$tmp" >/dev/null
    if ! grep -Eq "^  token: ENC\[" "$tmp"; then
        just log error "Refusing to replace the token Secret: missing encrypted value" key token
        exit 1
    fi
    mv "$tmp" "$out"
    just log info "Regenerated $out"

# Copies each SOPS Secret listed in migration.yaml into a 1Password item (one
# concealed field per key), then reads every field back and compares its hash
# with the SOPS value. Never overwrites an item that already exists: it only
# checks it. Plaintext only flows through pipes (sops -> jq -> op), never into
# arguments, variables or files, and only MATCH or DIFF is printed.
# Needs: sops with the age key, and op signed in to an account that can write
# the vaults (OP_ACCOUNT selects one if you have several).
[doc('Copy the SOPS Secrets in migration.yaml into 1Password items and check every field')]
[group('external-secrets')]
seed only="":
    root="$(git rev-parse --show-toplevel)"
    map=migration.yaml
    for tool in op sops jq yq; do
        command -v "$tool" >/dev/null || { just log error "Missing tool" tool "$tool"; exit 1; }
    done
    mapfile -t all_vaults < <(yq -r '[.secrets[].vaults[]] | unique | .[]' "$map")
    for vault in "${all_vaults[@]}"; do
        op vault get "$vault" --format json >/dev/null \
            || { echo "ERROR  cannot open the vault \"$vault\" (create it, or sign op in)" >&2; exit 1; }
    done
    failed=0
    declare -A seen=()
    n="$(yq '.secrets | length' "$map")"
    for ((i = 0; i < n; i++)); do
        file="$(yq -r ".secrets[$i].file" "$map")"
        ns="$(yq -r ".secrets[$i].namespace" "$map")"
        [[ -z "{{ only }}" || "{{ only }}" == "$ns" ]] || continue
        name="$(yq -r '.metadata.name' "$root/$file")"
        item="$(yq -r ".secrets[$i].item // \"\"" "$map")"
        [[ -n "$item" ]] || item="$name"
        # Key names are plain text in the SOPS file; only the values are encrypted.
        mapfile -t keys < <(yq -r ".secrets[$i].keys // [] | .[]" "$map")
        [[ ${#keys[@]} -gt 0 ]] || mapfile -t keys < <(yq -r '.stringData | keys | .[]' "$root/$file")
        keys_json="$(printf '%s\n' "${keys[@]}" | jq -R . | jq -cs .)"
        if [[ "$ns" == "*" ]]; then
            note="Kubernetes Secrets <app>-volsync (every VolSync app), from $file. Copied by External Secrets; edit here, not in Git. Never change it: the restic repositories are encrypted with it."
        else
            note="Kubernetes Secret $ns/$name, from $file. Copied by External Secrets; edit here, not in Git."
        fi
        mapfile -t vaults < <(yq -r ".secrets[$i].vaults[]" "$map")
        for vault in "${vaults[@]}"; do
            if [[ -n "${seen["$vault/$item"]:-}" ]]; then
                echo "ERROR  two entries use the item title $vault/$item" >&2
                exit 1
            fi
            seen["$vault/$item"]=1
            if op item get "$item" --vault "$vault" --format json >/dev/null 2>&1; then
                echo "EXISTS $vault/$item (left as it is; checking it)"
            else
                # The template is built from the decrypted JSON on stdin; jq
                # reads it as `.`, so the values never leave the pipe.
                sops decrypt --output-type json "$root/$file" \
                    | jq --arg title "$item" --arg note "$note" --argjson keys "$keys_json" '
                        . as $s
                        | if ($keys | all(. as $k | $s.stringData | has($k))) | not
                          then error("a key in migration.yaml is not in the Secret") else . end
                        | {title: $title, category: "SECURE_NOTE",
                           fields: ([{id: "notesPlain", type: "STRING", purpose: "NOTES", label: "notesPlain", value: $note}]
                                    + [$keys | to_entries[]
                                       | {id: ("k8s" + (.key | tostring)), type: "CONCEALED", label: .value, value: $s.stringData[.value]}])}' \
                    | op item create --vault "$vault" --tags kubernetes - >/dev/null
                echo "NEW    $vault/$item"
            fi
            for key in "${keys[@]}"; do
                want="$(sops decrypt --output-type json "$root/$file" | jq -j --arg k "$key" '.stringData[$k]' | sha256sum)"
                if have="$(op read --no-newline "op://$vault/$item/$key" | sha256sum)" && [[ "$have" == "$want" ]]; then
                    echo "MATCH  $vault/$item/$key"
                else
                    echo "DIFF   $vault/$item/$key"
                    failed=1
                fi
            done
        done
        if [[ "$ns" == "*" ]]; then
            # The ExternalSecret renders RESTIC_REPOSITORY; check the form it must have.
            if sops decrypt --output-type json "$root/$file" | jq -e '.stringData.RESTIC_REPOSITORY == "/mnt/repo/${APP}"' >/dev/null; then
                echo "MATCH  RESTIC_REPOSITORY is /mnt/repo/\${APP}"
            else
                echo "DIFF   RESTIC_REPOSITORY is not /mnt/repo/\${APP}"
                failed=1
            fi
        fi
    done
    if [[ "$failed" != 0 ]]; then
        just log error "Some fields differ from SOPS: fix them before any ExternalSecret reads them"
        exit 1
    fi
    just log info "Every field matches its SOPS value"

# Compares each Secret in migration.yaml with the copy External Secrets wrote
# from 1Password (<name>-1p in the same namespace) and prints MATCH, DIFF,
# PENDING (no copy yet) or MISSING. Reads the live Secrets with your kubectl
# context; prints only key names and the verdict, never a value or a hash.
# wait=yes repeats every minute (up to 6 hours) until no copy is PENDING
# (VolSync's may stay PENDING). post=<PR number> also posts the result as a
# comment on that pull request with gh: Secret names and verdicts only.
[doc('Check that each 1Password copy (<name>-1p) equals the live SOPS Secret')]
[group('external-secrets')]
gate wait="no" post="":
    root="$(git rev-parse --show-toplevel)"
    map=migration.yaml
    compare() {
        local ns="$1" name="$2" a b k
        if ! kubectl get secret -n "$ns" "$name-1p" -o name >/dev/null 2>&1; then
            echo "PENDING $ns/$name (no $name-1p yet)"; return
        fi
        if ! kubectl get secret -n "$ns" "$name" -o name >/dev/null 2>&1; then
            echo "MISSING $ns/$name"; return
        fi
        a="$(kubectl get secret -n "$ns" "$name" -o json | jq -r '.data // {} | keys | join(",")')"
        b="$(kubectl get secret -n "$ns" "$name-1p" -o json | jq -r '.data // {} | keys | join(",")')"
        if [[ "$a" != "$b" ]]; then
            echo "DIFF    $ns/$name keys [$a] vs [$b]"; return
        fi
        for k in ${a//,/ }; do
            if [[ "$(kubectl get secret -n "$ns" "$name" -o json | jq -r --arg k "$k" '.data[$k]' | sha256sum)" \
               != "$(kubectl get secret -n "$ns" "$name-1p" -o json | jq -r --arg k "$k" '.data[$k]' | sha256sum)" ]]; then
                echo "DIFF    $ns/$name key $k"; return
            fi
        done
        echo "MATCH   $ns/$name"
    }
    run() {
        local n i file ns p
        n="$(yq '.secrets | length' "$map")"
        for ((i = 0; i < n; i++)); do
            file="$(yq -r ".secrets[$i].file" "$map")"
            ns="$(yq -r ".secrets[$i].namespace" "$map")"
            if [[ "$ns" == "*" ]]; then
                # Names only: custom-columns never fetches the values.
                mapfile -t pairs < <(kubectl get secret -A --no-headers -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name \
                    | awk '$2 ~ /-volsync-1p$/ { sub(/-1p$/, "", $2); print $1, $2 }')
                [[ ${#pairs[@]} -gt 0 ]] || echo "PENDING */<app>-volsync (no <app>-volsync-1p yet)"
                for p in "${pairs[@]}"; do compare ${p}; done
            else
                compare "$ns" "$(yq -r '.metadata.name' "$root/$file")"
            fi
        done
    }
    deadline=$(( $(date +%s) + 6 * 3600 ))
    while :; do
        out="$(run)"
        [[ "{{ wait }}" == "yes" ]] || break
        grep -v '^PENDING \*/' <<<"$out" | grep -q '^PENDING' || break
        if (( $(date +%s) > deadline )); then
            echo "Still PENDING after 6 hours; reporting what there is" >&2; break
        fi
        sleep 60
    done
    printf '%s\n' "$out"
    if [[ -n "{{ post }}" ]]; then
        { echo "\`just external-secrets gate\` at $(date -u +%FT%TZ): Secret names and verdicts only."
          echo; echo '```'; printf '%s\n' "$out"; echo '```'; } | gh pr comment "{{ post }}" --body-file -
    fi
    if grep -Eq '^(DIFF|MISSING)' <<<"$out"; then
        just log error "Some 1Password copies differ: do not switch those Secrets"
        exit 1
    fi
