#!/usr/bin/env bash
set -euo pipefail
src=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
cd -- "$root"
git init -q
git config user.name Test
git config user.email test@example.invalid
mkdir -p deploy scripts
printf 'original\n' > install.sh
pin() { printf 'ghcr.io/leonardodiasrr/open-vms@sha256:%064d' "$1"; }
manifest() {
  printf '# fixture\nOPENVMS_IMAGE_PLATFORM=linux/amd64\nOPENVMS_IMAGE_PREVIEW=%s\nOPENVMS_IMAGE_SOURCE=%s\nOPENVMS_IMAGE_CPU=%s\nOPENVMS_IMAGE_GPU=%s\n' \
    "${4:-0}" "$1" "$(pin "$2")" "$(pin "$3")" > deploy/images.env
}
manifest "$(printf '%040d' 1)" 1 2
git add .
git commit -qm base
base=$(git rev-parse HEAD)
cp "$src/scripts/ci-image-barrier.sh" scripts/
export TRACE="$root/trace"
cat > scripts/verify-images.sh <<'MOCK'
#!/usr/bin/env bash
printf 'verify %s\n' "$*" >> "$TRACE"
# Transição de disponibilidade: a tag candidata responde 404 enquanto não é
# publicada; publicada, a consulta anônima (401 tratado pelo token) passa.
[[ -e ${TRACE}.published ]] && exit 0
printf 'curl: (22) The requested URL returned error: 404\n' >&2
exit 1
MOCK
touch "$TRACE.published"
recovery() {
  printf 'recovery\n' >> "$TRACE"
  [[ ${RECOVERY_FAIL:-0} == 0 ]]
}
required_checks() {
  local mode
  bash scripts/ci-image-barrier.sh "$1" "$2" "$3" verify || return
  mode=$(bash scripts/ci-image-barrier.sh "$1" "$2" "$3" classify) || return
  if [[ $mode != none ]]; then recovery || return; fi
}
expect() {
  local expected=$1 event=$2 ancestor=$3 head=$4 count=$5 status=0
  : > "$TRACE"
  required_checks "$event" "$ancestor" "$head" > "$root/log" 2>&1 || status=$?
  if [[ $expected == success && $status != 0 || $expected != success && $status == 0 ||
        $(wc -l < "$TRACE") != "$count" ]]; then
    cat "$root/log" "$TRACE" >&2
    return 1
  fi
}
commit_manifest() {
  manifest "$@"
  git add deploy/images.env
  git commit -qm pins
}
printf 'source\n' >> install.sh
git commit -qam source
delivered=$(git rev-parse HEAD)
expect failure pull_request "$base" "$delivered" 0
# Pino de GPU idêntico antes/depois: o commit de pins está incompleto.
commit_manifest "$delivered" 3 2
expect failure pull_request "$base" "$(git rev-parse HEAD)" 0
grep -Fq 'commit de pins incompleto' "$root/log"
git reset -q --hard "$delivered"
# Pino de GPU presente, porém vazio: também é commit de pins incompleto.
manifest "$delivered" 3 4
sed -i 's|^OPENVMS_IMAGE_GPU=.*|OPENVMS_IMAGE_GPU=|' deploy/images.env
git add deploy/images.env
git commit -qm pins
expect failure pull_request "$base" "$(git rev-parse HEAD)" 0
grep -Fq 'commit de pins incompleto' "$root/log"
git reset -q --hard "$delivered"
commit_manifest "$base" 3 4
expect failure pull_request "$base" "$(git rev-parse HEAD)" 0
git reset -q --hard "$delivered"
# SOURCE, CPU e GPU presentes e distintos: o par candidato é verificado.
commit_manifest "$delivered" 3 4
valid=$(git rev-parse HEAD)
expect success pull_request "$base" "$valid" 2
[[ $(<"$TRACE") == "$(printf 'verify --revision %s --cpu %s --gpu %s\nrecovery' "$delivered" "$(pin 3)" "$(pin 4)")" ]]
RECOVERY_FAIL=1 expect failure pull_request "$base" "$valid" 2
git reset -q --hard "$delivered"
# Preview introduzido pelo PR partindo de 0: falha documentada.
commit_manifest "$delivered" 3 4 1
expect failure pull_request "$base" "$(git rev-parse HEAD)" 0
grep -Fq 'OPENVMS_IMAGE_PREVIEW' "$root/log"
git reset -q --hard "$delivered"
# Preview já fora de 0 na base: diagnóstico verde, nunca aborto do job.
manifest "$delivered" 3 4 1
git commit -qam 'manifesto quebrado'
broken=$(git rev-parse HEAD)
printf '# nota\n' >> deploy/images.env
git commit -qam 'ajuste fora do escopo'
expect success pull_request "$broken" "$(git rev-parse HEAD)" 0
grep -Fq 'preview fora de 0' "$root/log"
git reset -q --hard "$broken"
# PR restaura o preview para 0: correção fora do escopo, também verde.
manifest "$delivered" 3 4
git commit -qam 'restaura preview'
expect success pull_request "$broken" "$(git rev-parse HEAD)" 0
grep -Fq 'preview fora de 0' "$root/log"
git reset -q --hard "$base"
commit_manifest "$delivered" 5 6
manifest_only=$(git rev-parse HEAD)
expect success pull_request "$base" "$manifest_only" 2
[[ $(<"$TRACE") == $'verify \nrecovery' ]]
# HEAD não é a ponta do PR/push inspecionado. No push, o último commit não toca pins.
printf 'docs\n' > README.md
git add README.md
git commit -qm docs
after=$(git rev-parse HEAD)
expect failure pull_request "$after" "$valid" 0
expect success push "$base" "$after" 2
[[ $(<"$TRACE") == $'verify \nrecovery' ]]
expect success pull_request "$manifest_only" "$after" 0
expect success push "$manifest_only" "$after" 0
# Tag candidata ausente (404) entre a base e a ponta: vermelho; publicada
# (401 tratado pelo token anônimo), modo candidato e o par verificado.
rm -f "$TRACE.published"
expect failure pull_request "$base" "$valid" 1
touch "$TRACE.published"
expect success pull_request "$base" "$valid" 2
[[ $(bash scripts/ci-image-barrier.sh pull_request "$base" "$valid" classify) == candidate ]]
[[ $(sed -n 1p "$TRACE") == "$(printf 'verify --revision %s --cpu %s --gpu %s' "$delivered" "$(pin 3)" "$(pin 4)")" ]]
printf 'Matriz CI: todos os casos passaram.\n'
