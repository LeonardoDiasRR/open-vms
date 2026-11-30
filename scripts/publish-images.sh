#!/usr/bin/env bash
set +x
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
die() { printf 'Erro: %s\n' "$*" >&2; exit 1; }
[[ $# == 1 && $1 =~ ^[0-9a-f]{40}$ ]] || die 'uso: publish-images.sh <commit completo>'
sha=$1
[[ $(git -C "$root" rev-parse HEAD) == "$sha" && -z $(git -C "$root" status --porcelain) ]] ||
  die 'use um checkout limpo em HEAD na revisão a publicar'
command -v docker >/dev/null || die 'Docker com buildx é necessário'
if ! command -v curl >/dev/null || ! command -v python3 >/dev/null; then die 'curl e python3 são necessários'; fi
registry=https://ghcr.io
repo=leonardodiasrr/open-vms
if [[ -n ${OPENVMS_TEST_REGISTRY:-} ]]; then
  [[ $OPENVMS_TEST_REGISTRY =~ ^http://127\.0\.0\.1:[0-9]+$ ]] || die 'registry de teste não é loopback'
  registry=$OPENVMS_TEST_REGISTRY
  repo=openvms-test
fi
base="$registry/v2/$repo"
ref=ghcr.io/leonardodiasrr/open-vms
source_url=https://github.com/LeonardoDiasRR/open-vms
tmp=$(mktemp -d)
cleanup() {
  if [[ -e $tmp/tree/.git ]]; then git -C "$root" worktree remove --force "$tmp/tree"; fi
  rm -rf -- "$tmp"
}
trap cleanup EXIT
curl_anon() { curl -q --max-time 30 "$@"; }
push_token() {
  local basic code realm service
  code=$(curl_anon -sS -D "$tmp/challenge" -o /dev/null -w '%{http_code}' "$registry/v2/") || return 1
  [[ $code == 401 ]] || return 1
  read -r realm service < <(python3 - "$tmp/challenge" <<'PY'
import re, sys
with open(sys.argv[1]) as f:
    for line in f:
        match = re.match(r'WWW-Authenticate:\s*Bearer\s+(.*)', line, re.I)
        if match:
            fields = dict(re.findall(r'(\w+)="([^"]*)"', match[1]))
            print(fields.get('realm', ''), fields.get('service', ''))
            break
PY
  ) || return 1
  # Não envie a credencial para um realm externo ou redirecionado.
  [[ $realm == "$registry/token" && $service =~ ^[a-zA-Z0-9._-]+$ ]] || return 1
  basic=$(python3 - "${DOCKER_CONFIG:-$HOME/.docker}/config.json" <<'PY'
import base64, json, re, subprocess, sys
try:
    with open(sys.argv[1]) as f:
        config = json.load(f)
    server = 'ghcr.io'
    helper = config.get('credHelpers', {}).get(server) or config.get('credsStore')
    if helper:
        result = subprocess.run(['docker-credential-' + helper, 'get'], input=server + '\n',
                                text=True, capture_output=True, check=True, timeout=10)
        creds = json.loads(result.stdout)
        if not creds.get('Username') or creds['Username'] == '<token>' or not creds.get('Secret'):
            sys.exit(1)
        basic = base64.b64encode(f"{creds['Username']}:{creds['Secret']}".encode()).decode()
    else:
        basic = config.get('auths', {}).get(server, {}).get('auth', '')
    if not re.fullmatch(r'[A-Za-z0-9+/]+={0,2}', basic):
        sys.exit(1)
    print(basic)
except (OSError, ValueError, subprocess.SubprocessError):
    sys.exit(1)
PY
  ) || return 1
  local push_token_value
  push_token_value=$(curl_anon -fsS -H @- "$realm?service=$service&scope=repository:$repo:push" \
    <<< "Authorization: Basic $basic" |
    python3 -c 'import json, sys; token = json.load(sys.stdin).get("token"); sys.stdout.write(token if isinstance(token, str) else ""); sys.exit(0 if isinstance(token, str) and token.strip() else 1)') || return 1
  [[ -n $push_token_value ]] || return 1
  printf '%s' "$push_token_value"
}
write_authorized() { # prova a ação push: PUT-sonda com payload inválido.
  local token=$1 code
  printf 'openvms-push-probe' > "$tmp/pushprobe"
  # O token do push nunca aparece em argv: o cabeçalho entra via config do curl no stdin (-K -).
  code=$(curl_anon -sS -K - -o "$tmp/pushprobe.out" -w '%{http_code}' -X PUT \
    -H 'Content-Type: application/vnd.oci.image.manifest.v1+json' \
    --data-binary @"$tmp/pushprobe" \
    "$base/manifests/openvms-push-probe" \
    <<< "header = \"Authorization: Bearer $token\"") || return 1
  case $code in
    401|403) return 1 ;; # o token emitido não tem a ação push
    400|422) return 0 ;; # autorizado: o registry aceitou a escrita e rejeitou o payload
    201) printf '[OpenVMS] nota: a sonda criou a tag openvms-push-probe; remova-a no registry se ela aparecer.\n' >&2
         return 0 ;;
    *) return 1 ;; # resposta inconclusiva: sem build e sem pins
  esac
}
push_token_value=$(push_token) ||
  die 'sem autorização de escrita: execute docker login ghcr.io com uma credencial que permita publicar este pacote'
write_authorized "$push_token_value" ||
  die 'o registry emitiu um token sem a ação push; use credenciais com permissão de escrita no pacote'
git -C "$root" worktree add --detach "$tmp/tree" "$sha" >&2
preview=$(sed -n 's/^OPENVMS_IMAGE_PREVIEW=//p' "$tmp/tree/deploy/images.env")
[[ $preview == 0 ]] || die 'OPENVMS_IMAGE_PREVIEW precisa ser 0'
hash=$(git -C "$root" show "$sha:Dockerfile.ghcr" | sha256sum) || die 'Dockerfile.ghcr indisponível'
hash=${hash%% *}
matches_build() {
  local bytes
  bytes=$(sha256sum "$tmp/tree/Dockerfile.ghcr") || return 1
  [[ ${bytes%% *} == "$hash" ]]
}
matches_build || die 'Dockerfile do build difere da revisão'
accept='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
tag_for() { printf '%s-%s\n' "$1" "$sha"; }
lookup() {
  local tag=$1 code digest token
  # O build pode durar mais que a validade do token da consulta inicial.
  token=$(curl_anon -fsS "$registry/token?scope=repository:$repo:pull" |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])') || die 'token anônimo indisponível'
  [[ -n $token ]] || die 'token anônimo vazio'
  # Idem: o token (mesmo anônimo) entra por stdin, nunca por argv.
  code=$(curl_anon -sSI -K - -D "$tmp/headers" -o /dev/null -w '%{http_code}' \
    -H "Accept: $accept" "$base/manifests/$tag" \
    <<< "header = \"Authorization: Bearer $token\"") ||
    die "consulta de $tag inconclusiva; não publique"
  case $code in
    404) observed='' ;;
    200)
      digest=$(awk 'tolower($1)=="docker-content-digest:" {sub(/\r$/, "", $2); print $2}' "$tmp/headers")
      [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || die "digest inválido para $tag"
      observed="$ref@$digest" ;;
    *) die "consulta de $tag inconclusiva (HTTP $code); não publique" ;;
  esac
}
build() {
  local variant=$1 tag=$2 runtime=ffmpeg-nvidia
  local -a encoder=()
  if [[ $variant == cpu ]]; then
    runtime=ffmpeg
    encoder=(--build-arg OPENVMS_TRANSCODE_ENCODER=libx264)
  fi
  matches_build || die 'Dockerfile do build difere da revisão'
  (cd -- "$tmp/tree" && docker buildx build --platform linux/amd64 --file Dockerfile.ghcr --target api \
    --build-arg "OPENVMS_RUNTIME=$runtime" "${encoder[@]}" \
    --build-arg "VITE_ARCHIVE_ADAPTIVE_PREVIEW=$preview" \
    --label "org.opencontainers.image.source=$source_url" \
    --label "org.opencontainers.image.revision=$sha" \
    --label "io.openvms.build.dockerfile-sha256=$hash" --tag "$ref:$tag" --load .) >&2
}
declare -A tags=() pins=()
for variant in cpu gpu; do
  tags[$variant]=$(tag_for "$variant")
  lookup "${tags[$variant]}"
  pins[$variant]=$observed
done
for variant in cpu gpu; do
  [[ -n ${pins[$variant]} ]] || continue
  bash "$root/scripts/verify-images.sh" --revision "$sha" --only "$variant" \
    --cpu "${pins[cpu]}" --gpu "${pins[gpu]}" >&2 ||
    die "tag existente ${tags[$variant]} inválida; não sobrescrevi"
  printf 'Reaproveitando %s\n' "${tags[$variant]}" >&2
done
for variant in cpu gpu; do
  if [[ -z ${pins[$variant]} ]]; then build "$variant" "${tags[$variant]}"; fi
done
for variant in cpu gpu; do
  [[ -z ${pins[$variant]} ]] || continue
  tag=${tags[$variant]}
  # shortcut: janela lookup→push não é atômica no GHCR; publicar apenas um writer por vez e habilitar
  # tag immutability (padrões cpu-*, gpu-*) no GHCR do repositório elimina o risco.
  lookup "$tag"
  [[ -z $observed ]] || die "tag $tag apareceu durante o build; não sobrescrevi"
  docker push "$ref:$tag" >&2 || die "push de $tag falhou; verifique login/permissões e reexecute para retomar"
  lookup "$tag"
  [[ -n $observed ]] || die "publicação de $tag ainda não acessível anonimamente"
  pins[$variant]=$observed
done
mkdir -- "$tmp/anonymous"
printf '{"auths":{"ghcr.io":{}}}\n' > "$tmp/anonymous/config.json"
for variant in cpu gpu; do
  env -u DOCKER_AUTH_CONFIG DOCKER_CONFIG="$tmp/anonymous" docker pull "${pins[$variant]}" >&2 ||
    die "pull anônimo de ${pins[$variant]} falhou"
done
bash "$root/scripts/verify-images.sh" --revision "$sha" --cpu "${pins[cpu]}" --gpu "${pins[gpu]}" >&2
printf 'OPENVMS_IMAGE_SOURCE=%s\nOPENVMS_IMAGE_CPU=%s\nOPENVMS_IMAGE_GPU=%s\n' "$sha" "${pins[cpu]}" "${pins[gpu]}"
