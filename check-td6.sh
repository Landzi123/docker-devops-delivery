#!/usr/bin/env bash
# Verification TD6 en lecture seule. A lancer depuis la racine du projet, sur l'hote Docker.
cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)" || exit 1
ok=0; ko=0
chk() { local d="$1"; shift
  if "$@" >/dev/null 2>&1; then printf '  [OK]      %s\n' "$d"; ok=$((ok+1)); else printf '  [MANQUE]  %s\n' "$d"; ko=$((ko+1)); fi; }
ne() { [ -s "$1" ]; }
E=evidence/TD06

active_matches_candidate() {
  local active candidate
  [ -s "$E/active-release.txt" ] && [ -s "$E/candidate.txt" ] || return 1
  active="$(sed -n 's/^active_image=//p' "$E/active-release.txt")"
  candidate="$(sed -n 's/^candidate=//p' "$E/candidate.txt")"
  [ -n "$active" ] && [ -n "$candidate" ] && [ "$active" = "$candidate" ]
}
rolled_back_matches_previous() {
  local rolled_back previous
  [ -s "$E/rolled-back-release.txt" ] && [ -s "$E/previous-release.txt" ] || return 1
  rolled_back="$(sed -n 's/^rolled_back_image=//p' "$E/rolled-back-release.txt")"
  previous="$(sed -n 's/^previous_image=//p' "$E/previous-release.txt")"
  [ -n "$rolled_back" ] && [ -n "$previous" ] && [ "$rolled_back" = "$previous" ]
}
state_matches_previous() {
  local current previous
  [ -s deploy/state/current-image ] && [ -s "$E/previous-release.txt" ] || return 1
  current="$(cat deploy/state/current-image)"
  previous="$(sed -n 's/^previous_image=//p' "$E/previous-release.txt")"
  [ -n "$current" ] && [ -n "$previous" ] && [ "$current" = "$previous" ]
}

echo "== Prerequis (TD1-TD5) =="
chk "release.env = digest GHCR"                      grep -Eq '^DELIVERY_API_IMAGE=ghcr\.io/.+@sha256:[0-9a-f]{64}$' release.env
chk "stack en marche (smoke)"                        bash scripts/smoke.sh
chk "regression implementee"                         bash -c '! grep -q "exit 64" scripts/regression.sh'
chk "contrat runtime"                                bash scripts/verify_runtime_contract.sh
chk "TD05 OBSERVATIONS.md"                           ne evidence/TD05/OBSERVATIONS.md
chk "TD05 TRIAGE.md"                                 ne evidence/TD05/TRIAGE.md
chk "gh installe et connecte"                        gh auth status
chk "remote GitHub configure"                        git remote get-url origin
chk "aucun commit local non pousse"                  bash -c '[ -z "$(git log origin/coursework..HEAD --oneline 2>/dev/null)" ]'

echo "== Etape 1 : runbooks =="
chk "deploy.sh implemente"                           bash -c '! grep -q "exit 64" scripts/deploy.sh && bash -n scripts/deploy.sh'
chk "rollback.sh implemente"                         bash -c '! grep -q "exit 64" scripts/rollback.sh && bash -n scripts/rollback.sh'
chk "deploy.sh refuse un tag mutable (code non nul)" bash -c '! bash scripts/deploy.sh delivery-api:mutable-tag'
chk "previous-release.txt"                           ne $E/previous-release.txt
chk "mutable-rejected.txt avec exit_code non nul"    grep -Eq '^exit_code=[1-9]' $E/mutable-rejected.txt
chk "before-smoke / before-regression"               bash -c "[ -s $E/before-smoke.txt ] && [ -s $E/before-regression.txt ]"

echo "== Etape 2 : CI =="
chk "workflow sans STUDENT-TASK"                     bash -c '! grep -q STUDENT-TASK .github/workflows/container-delivery.yml'
chk "actions epinglees par SHA"                      bash -c '! grep -E "uses:" .github/workflows/container-delivery.yml | grep -vE "@[0-9a-f]{40}"'
chk "packages: write limite au job de publication"   bash -c '[ "$(grep -c "packages: write" .github/workflows/container-delivery.yml)" = 1 ]'
chk "pas de deploiement SSH dans le workflow"        bash -c '! grep -qiE "ssh |appleboy|scp " .github/workflows/container-delivery.yml'
chk "release-source.txt"                             ne $E/release-source.txt

echo "== Etape 3 : artefact CI et approbation =="
chk "ci-run.json : succes et SHA = release-source"   python3 - <<'PY'
import json
from pathlib import Path
p = Path('evidence/TD06')
run = json.loads((p/'ci-run.json').read_text())
sha = (p/'release-source.txt').read_text().strip().split('=', 1)[1]
assert run['conclusion'] == 'success' and run['headSha'] == sha
PY
chk "checksums de l'artefact CI"                     bash -c "cd $E/ci && sha256sum --check artifact-checksums.sha256"
chk "SBOM + vulnerabilites JSON valides"             bash -c "python3 -m json.tool $E/ci/sbom.cdx.json >/dev/null && python3 -m json.tool $E/ci/vulnerabilities.json >/dev/null"
chk "candidate.txt"                                  ne $E/candidate.txt
chk "APPROVAL.md : decision=APPROVED"                grep -Fx 'decision=APPROVED' $E/APPROVAL.md
chk "APPROVAL.md : relecteur indique"                grep -Eq '^reviewer=.+' $E/APPROVAL.md
chk "APPROVAL.md : D et P exacts"                    bash -c "grep -Fx \"candidate=\$(sed -n 's/^candidate=//p' $E/candidate.txt)\" $E/APPROVAL.md && grep -Fx \"previous=\$(sed -n 's/^previous_image=//p' $E/previous-release.txt)\" $E/APPROVAL.md"

echo "== Etape 4 : deploiement de D =="
chk "deploy.txt + after-smoke + after-regression"    bash -c "[ -s $E/deploy.txt ] && [ -s $E/after-smoke.txt ] && [ -s $E/after-regression.txt ]"
chk "active-release.txt = D"                         active_matches_candidate

echo "== Etape 5 : regression et rollback =="
chk "regression-before-rollback : exit_code non nul" grep -Eq '^exit_code=[1-9][0-9]*$' $E/regression-before-rollback.txt
chk "rollback.txt + after-rollback-smoke"            bash -c "[ -s $E/rollback.txt ] && [ -s $E/after-rollback-smoke.txt ]"
chk "regression-after-rollback.txt"                  ne $E/regression-after-rollback.txt
chk "rolled-back-release.txt = P"                    rolled_back_matches_previous
chk "etat deploy/state/current-image = P"            state_matches_previous
chk "pas de pending-operation restant"               bash -c '[ ! -e deploy/state/pending-operation ]'
chk "TD06 OBSERVATIONS.md"                           ne $E/OBSERVATIONS.md

echo
echo "Resultat : $ok OK, $ko MANQUE"
