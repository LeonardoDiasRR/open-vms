#!/usr/bin/env bash
set +x
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
die() { printf 'Erro: %s\n' "$*" >&2; exit 1; }
repo=leonardodiasrr/open-vms
registry=https://ghcr.io
if [[ -n ${OPENVMS_TEST_REGISTRY:-} ]]; then
  [[ $OPENVMS_TEST_REGISTRY =~ ^http://127\.0\.0\.1:[0-9]+$ ]] || die 'registry de teste não é loopback'
  registry=$OPENVMS_TEST_REGISTRY
  repo=openvms-test
fi
base="$registry/v2/$repo"
revision='' cpu='' gpu='' only=''
declare -A fields=()
if (( $# == 0 )); then
  while IFS= read -r line || [[ -n $line ]]; do
    case $line in ''|\#*) continue ;; esac
    key=${line%%=*}
    case $key in
      OPENVMS_IMAGE_SOURCE|OPENVMS_IMAGE_PLATFORM|OPENVMS_IMAGE_PREVIEW|OPENVMS_IMAGE_CPU|OPENVMS_IMAGE_GPU) ;;
      *) die 'campo inválido em deploy/images.env' ;;
    esac
    [[ $line == *=* && ! -v fields[$key] ]] || die "campo inválido ou duplicado: $key"
    fields[$key]=${line#*=}
  done < "$root/deploy/images.env"
  revision=${fields[OPENVMS_IMAGE_SOURCE]:-}
  cpu=${fields[OPENVMS_IMAGE_CPU]:-}
  gpu=${fields[OPENVMS_IMAGE_GPU]:-}
  [[ ${fields[OPENVMS_IMAGE_PLATFORM]:-} == linux/amd64 ]] || die 'plataforma deve ser linux/amd64'
else
  while (( $# >= 2 )); do
    case $1 in
      --revision|--cpu|--gpu|--only)
        key=${1#--}
        [[ ! -v fields[$key] ]] || die "argumento duplicado: $1"
        fields[$key]=$2 ;;
      *) die "argumento não reconhecido: $1" ;;
    esac
    shift 2
  done
  (( $# == 0 )) || die 'argumento sem valor'
  revision=${fields[revision]:-}
  cpu=${fields[cpu]:-}
  gpu=${fields[gpu]:-}
  if [[ -v fields[only] ]]; then
    only=${fields[only]}
    [[ $only == cpu || $only == gpu ]] || die '--only exige cpu ou gpu'
  fi
fi
[[ $revision =~ ^[0-9a-f]{40}$ ]] || die 'revisão deve ser um SHA de commit completo'
ref='^ghcr\.io/leonardodiasrr/open-vms@sha256:[0-9a-f]{64}$'
[[ $only == gpu || $cpu =~ $ref ]] || die 'pin CPU inválido'
[[ $only == cpu || $gpu =~ $ref ]] || die 'pin GPU inválido'
[[ -n $only || $cpu != "$gpu" ]] || die 'os pins devem ser distintos'
[[ $(git -C "$root" cat-file -t "$revision" 2>/dev/null) == commit ]] || die 'commit indisponível'
hash=$(git -C "$root" show "$revision:Dockerfile.ghcr" | sha256sum) || die 'Dockerfile.ghcr indisponível na revisão'
hash=${hash%% *}
curl_anon() { curl -q --max-time 30 "$@"; }
token=$(curl_anon -fsS "$registry/token?scope=repository:$repo:pull" |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])') || die 'token anônimo indisponível'
[[ -n $token ]] || die 'token anônimo vazio'
accept='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
fetch() {
  local resource=$1 digest=$2 level=$3 sum
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || die "digest $level inválido"
  curl_anon -fsSL -H "Authorization: Bearer $token" -H "Accept: $accept" \
    "$base/$resource/$digest" -o "$tmp/$level" || die "digest $level indisponível: $digest"
  sum=$(sha256sum "$tmp/$level")
  [[ ${sum%% *} == "${digest#sha256:}" ]] || die "digest $level não corresponde aos bytes: $digest"
}
verify_pin() {
  local name=$1 digest=${2#*@} manifest="$tmp/root" child config
  fetch manifests "$digest" root
  python3 - "$tmp/root" "$tmp/child_digest" <<'PY' || die "$name: índice sem descritor único linux/amd64 ou manifesto inválido"
import json, sys
with open(sys.argv[1]) as f:
    obj = json.load(f)
kind = obj.get('mediaType')
child = ''
if kind in ('application/vnd.oci.image.index.v1+json', 'application/vnd.docker.distribution.manifest.list.v2+json'):
    matches = [x['digest'] for x in obj['manifests']
               if x.get('platform', {}).get('os') == 'linux' and x.get('platform', {}).get('architecture') == 'amd64']
    if len(matches) != 1:
        sys.exit(1)
    child, = matches
    if not child:
        sys.exit(1)
elif kind not in ('application/vnd.oci.image.manifest.v1+json', 'application/vnd.docker.distribution.manifest.v2+json'):
    sys.exit(1)
with open(sys.argv[2], 'w') as f:
    f.write(child)
PY
  child=$(<"$tmp/child_digest")
  if [[ -n $child ]]; then
    fetch manifests "$child" child
    manifest="$tmp/child"
  fi
  python3 - "$manifest" "$tmp/config_digest" <<'PY' || die "$name: manifesto da imagem inválido"
import json, sys
with open(sys.argv[1]) as f:
    image = json.load(f)
if image.get('mediaType') not in ('application/vnd.oci.image.manifest.v1+json', 'application/vnd.docker.distribution.manifest.v2+json'):
    sys.exit(1)
with open(sys.argv[2], 'w') as f:
    f.write(image['config']['digest'])
PY
  config=$(<"$tmp/config_digest")
  fetch blobs "$config" blob
  python3 - "$tmp/blob" "$revision" "$hash" <<'PY' || die "$name: configuração inválida para linux/amd64 ou labels"
import json, sys
with open(sys.argv[1]) as f:
    config = json.load(f)
expected = {
    'org.opencontainers.image.source': 'https://github.com/LeonardoDiasRR/open-vms',
    'org.opencontainers.image.revision': sys.argv[2],
    'io.openvms.build.dockerfile-sha256': sys.argv[3],
}
labels = (config.get('config') or {}).get('Labels') or {}
sys.exit(0 if (config.get('os'), config.get('architecture')) == ('linux', 'amd64')
         and all(labels.get(k) == v for k, v in expected.items()) else 1)
PY
  printf 'ok %s %s\n' "$name" "$digest"
}
if [[ $only != gpu ]]; then verify_pin cpu "$cpu"; fi
if [[ $only != cpu ]]; then verify_pin gpu "$gpu"; fi
