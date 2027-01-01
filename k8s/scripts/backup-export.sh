#!/usr/bin/env bash
# Copies the cluster backups, encrypted, to a folder that leaves this disk (OneDrive by default).
#
# Usage: k8s/scripts/backup-export.sh            copy every backup that is not in the folder yet
#        k8s/scripts/backup-export.sh --check    read-only: list what would be copied
#
# Environment (optional):
#   BACKUP_EXPORT_DIR  destination (default: fraud-backups in the only OneDrive folder of this machine)
#   BACKUP_PUBLIC_KEY  OpenPGP public key file (default: ~/.config/fraud-backup/public.asc)
#   BACKUP_KEY_FPR     expected fingerprint of that key (default: the content of k8s/backup/export-key.fpr)
#
# The fingerprint is pinned in the repository, where a change is reviewed: a key file replaced on this
# machine is refused, instead of encrypting the backups for somebody else.
#
# The dumps hold password hashes, so nothing is written in clear: the archive goes from the cluster node
# straight into gpg. Only the public key is needed here; this machine cannot read its own copies back.
# An existing copy is never replaced and nothing is ever deleted. Key and recovery: docs/offsite-backup.md
set -euo pipefail
NS=fraud
CONTEXT=k3d-fraud # never the current context of the user
PIN_FILE="$(cd "$(dirname "$0")/../.." && pwd)/k8s/backup/export-key.fpr"
PUBLIC_KEY="${BACKUP_PUBLIC_KEY:-$HOME/.config/fraud-backup/public.asc}"
MODE=copy
case "${1:-}" in
  "") ;;
  --check) MODE=check ;;
  *) echo "unknown option: $1" >&2; exit 2 ;;
esac

fail() { echo "FAIL  $*" >&2; exit 1; }
k() { kubectl --context "$CONTEXT" "$@"; }
for tool in kubectl docker gpg sha256sum; do command -v "$tool" >/dev/null || fail "$tool not found"; done

DEST="${BACKUP_EXPORT_DIR:-}"
if [[ -z "$DEST" ]]; then
  shopt -s nullglob
  clouds=(/mnt/c/Users/*/OneDrive)
  shopt -u nullglob
  [[ "${#clouds[@]}" -eq 1 ]] || fail "found ${#clouds[@]} OneDrive folders: set BACKUP_EXPORT_DIR"
  DEST="${clouds[0]}/fraud-backups"
fi
# creating a missing parent would put the copies in an ordinary folder that nothing uploads
[[ -d "$(dirname "$DEST")" ]] || fail "$(dirname "$DEST") does not exist"

[[ -f "$PUBLIC_KEY" ]] || fail "no public key at $PUBLIC_KEY (see docs/offsite-backup.md)"

umask 077
WORK="$(mktemp -d)"
PARTIAL=""
trap 'rm -rf -- "${WORK:?}"; [ -z "$PARTIAL" ] || rm -f -- "$PARTIAL"' EXIT
# an empty keyring: no other key of this user can be picked by mistake
export GNUPGHOME="$WORK/gnupg"
mkdir "$GNUPGHOME"
# asking gpg rather than looking for a header also catches a private key in binary form
records="$(gpg --batch --quiet --with-colons --show-keys "$PUBLIC_KEY")" || records=""
! grep -q '^sec:' <<<"$records" || fail "$PUBLIC_KEY holds a PRIVATE key: it must never stay on this machine"
[[ "$(grep -c '^pub:' <<<"$records")" == 1 ]] || fail "$PUBLIC_KEY is not one OpenPGP public key"
fingerprint="$(awk -F: '$1=="fpr" {print $10; exit}' <<<"$records")"
expected="${BACKUP_KEY_FPR:-$(cat "$PIN_FILE" 2>/dev/null || true)}"
[[ -n "$expected" ]] || fail "no expected fingerprint in $PIN_FILE (see docs/offsite-backup.md)"
[[ "$fingerprint" == "$expected" ]] || fail "$PUBLIC_KEY has the fingerprint $fingerprint, expected $expected"
echo "key    $fingerprint (as pinned)"
echo "to     $DEST"

volume="$(k -n "$NS" get pvc pg-backups -o jsonpath='{.spec.volumeName}')"
source_dir="$(k get pv "$volume" -o jsonpath='{.spec.local.path}{.spec.hostPath.path}')"
node="$(k get pv "$volume" -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}')"
[[ -n "$source_dir" ]] && [[ -n "$node" ]] || fail "cannot locate the pg-backups volume"

# an unfinished backup is called <stamp>.partial and does not match
stamps="$(docker exec "$node" ls "$source_dir" | grep -E '^[0-9]{8}T[0-9]{6}Z$' | sort)" || fail "no backup on $node"

copied=0 present=0
while read -r stamp; do
  target="$DEST/$stamp.tar.gpg"
  if [[ -f "$target" ]]; then present=$((present + 1)); continue; fi
  if [[ "$MODE" == check ]]; then echo "WOULD COPY  $stamp"; copied=$((copied + 1)); continue; fi

  # shellcheck disable=SC2016 # expanded by the shell of the node
  docker exec "$node" sh -c 'cd "$1/$2" && sha256sum -c SHA256SUMS >/dev/null 2>&1' sh "$source_dir" "$stamp" \
    || fail "$stamp: its own checksums do not match, not copied"

  # the dumps and the artifacts are compressed already
  docker exec "$node" tar -C "$source_dir" -cf - "$stamp" \
    | gpg --batch --quiet --compress-algo none --recipient-file "$PUBLIC_KEY" --encrypt >"$WORK/archive" \
    || fail "$stamp: encryption failed"
  sum="$(sha256sum <"$WORK/archive" | cut -d' ' -f1)"

  mkdir -p "$DEST"
  PARTIAL="$target.partial"
  cp -- "$WORK/archive" "$PARTIAL" || fail "$stamp: cannot write to $DEST (disk full?)"
  [[ "$(sha256sum <"$PARTIAL" | cut -d' ' -f1)" == "$sum" ]] || fail "$stamp: the copy differs from the original"
  echo "$sum  $stamp.tar.gpg" >"$target.sha256"
  mv -- "$PARTIAL" "$target" # last: a file with its final name is complete
  PARTIAL=""
  echo "OK    $stamp ($(du -h "$WORK/archive" | cut -f1))"
  copied=$((copied + 1))
done <<<"$stamps"

if [[ "$MODE" == check ]]; then
  echo "RESULT: $copied to copy, $present already there, nothing written"
  exit 0
fi
echo "RESULT: $copied copied, $present already there, $(du -sh "$DEST" | cut -f1) in total"
echo "NOTE  the files are in the synchronised folder; this script cannot see whether they were UPLOADED."
echo "      Look for the newest one on the OneDrive web site."
