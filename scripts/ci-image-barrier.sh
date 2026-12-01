#!/usr/bin/env bash
fail() { printf 'Erro: %s\n' "$*" >&2; return 1; }
manifest=deploy/images.env
pin_keys=(OPENVMS_IMAGE_SOURCE OPENVMS_IMAGE_CPU OPENVMS_IMAGE_GPU)
# Lista da spec §3.4; o glob explícito de Dockerfile* não desce em subdiretórios.
source_paths=(client/ server/ conf/ ':(top,glob)Dockerfile*' .dockerignore .gitattributes
  scripts/install-ffmpeg.sh install.sh docker-compose.yml deploy/compose.ghcr.yml
  deploy/compose.nvidia.yml deploy/mediamtx.yml deploy/nginx.conf)
pin_value() {
  sed -n "s/^$2=//p" <<< "$1"
}
# Retorna 1 para linha proibida no commit de pins e 2 para conjunto incompleto
# ou repetido; compara os valores de -/+ por chave, não a ocorrência textual.
validate_pin_patch() {
  local delta=$1 line key value marker
  local -A before=() after=() seen=()
  while IFS= read -r line; do
    case $line in
      '@@ '*) continue ;;
      '--- '*|'+++ '*) continue ;;
      \\*) continue ;;
      +*|-*)
        marker=${line:0:1}
        key=${line:1}; key=${key%%=*}
        case $key in
          OPENVMS_IMAGE_SOURCE|OPENVMS_IMAGE_CPU|OPENVMS_IMAGE_GPU) ;;
          *) return 1 ;;
        esac
        [[ ${line:1} == *=* ]] || return 1
        value=${line:1}; value=${value#*=}
        [[ -n $value ]] || return 2
        if [[ $marker == + ]]; then
          [[ -z ${seen[plus:$key]:-} ]] || return 2
          seen[plus:$key]=1; after[$key]=$value
        else
          [[ -z ${seen[minus:$key]:-} ]] || return 2
          seen[minus:$key]=1; before[$key]=$value
        fi ;;
    esac
  done <<< "$delta"
  for key in "${pin_keys[@]}"; do
    [[ ${seen[minus:$key]:-} == 1 && ${seen[plus:$key]:-} == 1 ]] || return 2
  done
  [[ ${before[OPENVMS_IMAGE_CPU]:-} != "${after[OPENVMS_IMAGE_CPU]:-}" &&
     ${before[OPENVMS_IMAGE_GPU]:-} != "${after[OPENVMS_IMAGE_GPU]:-}" ]] || return 2
}
classify_change() {
  local event=$1 base=$2 head=$3 since paths delta current old base_preview head_preview
  local parent key cpu gpu rc=0
  local -a parents
  mode=none
  candidate=()
  case $event in pull_request|push) ;; *) return 0 ;; esac
  [[ $head =~ ^[0-9a-f]{40}$ && $(git cat-file -t "$head" 2>/dev/null) == commit ]] ||
    { fail 'SHA de ponta indisponível'; return 1; }
  # Sem base (primeiro push do branch), valor diferente de 0 só pode ser introdução.
  base_preview=0
  if [[ $event == push && $base == 0000000000000000000000000000000000000000 ]]; then
    since=$(git hash-object -t tree -w --stdin </dev/null) || return 1
  else
    [[ $base =~ ^[0-9a-f]{40}$ && $(git cat-file -t "$base" 2>/dev/null) == commit ]] ||
      { fail 'SHA de base indisponível'; return 1; }
    since=$base
    if [[ $event == pull_request ]]; then since=$(git merge-base "$base" "$head") || return 1; fi
    old=$(git show "$since:$manifest") || return 1
    base_preview=$(pin_value "$old" OPENVMS_IMAGE_PREVIEW)
  fi
  current=$(git show "$head:$manifest") || return 1
  head_preview=$(pin_value "$current" OPENVMS_IMAGE_PREVIEW)
  # Preview é contexto, não alvo: manifesto já fora de 0 (ou restaurado para 0
  # pelo PR) gera diagnóstico verde; só introduzir valor diferente de 0 falha.
  if [[ $head_preview != 0 || $base_preview != 0 ]]; then
    if [[ $base_preview == 0 ]]; then
      fail 'Alterar OPENVMS_IMAGE_PREVIEW não é suportado (valor fixado em 0).'
      return 1
    fi
    printf 'Diagnóstico image-manifest: OPENVMS_IMAGE_PREVIEW=%s (base %s); preview fora de 0: correção de manifesto fora do escopo desta barreira.\n' \
      "${head_preview:-vazio}" "${base_preview:-vazio}" >&2
    return 0
  fi
  delta=$(git diff --no-ext-diff --no-textconv --no-renames -U0 "$since" "$head" -- "$manifest") || return 1
  if [[ -n $delta ]]; then mode=default; fi
  [[ $event == pull_request ]] || return 0
  paths=$(git diff --no-renames --name-only "$since" "$head" -- "${source_paths[@]}") || return 1
  [[ -n $paths ]] || return 0
  paths=$(git rev-list --parents -n1 "$head") || return 1
  read -r -a parents <<< "$paths"
  [[ ${#parents[@]} == 2 ]] || { fail 'commit final de pins deve ter um único pai'; return 1; }
  parent=${parents[1]}
  git merge-base --is-ancestor "$base" "$parent" ||
    { fail 'revisão entregue deve incluir a base atual'; return 1; }
  paths=$(git diff --no-renames --name-only "$parent" "$head") || return 1
  [[ $paths == "$manifest" ]] || { fail 'commit final deve mudar somente deploy/images.env'; return 1; }
  [[ $(pin_value "$current" OPENVMS_IMAGE_SOURCE) == "$parent" ]] ||
    { fail 'revisão entregue deve ser o pai do commit de pins'; return 1; }
  delta=$(git diff --no-ext-diff --no-textconv --no-renames --text -U0 "$parent" "$head" -- "$manifest") || return 1
  if grep -Eq '^(old mode|new mode|new file mode|deleted file mode) ' <<< "$delta"; then
    fail 'commit final deve mudar apenas SOURCE, CPU e GPU'
    return 1
  fi
  validate_pin_patch "$delta" || rc=$?
  case $rc in
    0) ;;
    2) fail 'commit de pins incompleto: SOURCE, CPU e GPU devem mudar com pino preenchido'
       return 1 ;;
    *) fail 'commit final deve mudar apenas SOURCE, CPU e GPU'
       return 1 ;;
  esac
  for key in OPENVMS_IMAGE_CPU OPENVMS_IMAGE_GPU; do
    [[ $(pin_value "$current" "$key") != "$(pin_value "$old" "$key")" ]] ||
      { fail "pin $key ainda é o da base"; return 1; }
  done
  cpu=$(pin_value "$current" OPENVMS_IMAGE_CPU)
  gpu=$(pin_value "$current" OPENVMS_IMAGE_GPU)
  mode=candidate
  candidate=(--revision "$parent" --cpu "$cpu" --gpu "$gpu")
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  set -euo pipefail
  [[ $# == 3 || $# == 4 ]] || { fail 'uso: ci-image-barrier.sh event base head [verify|classify]'; exit 1; }
  root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
  cd -- "$root"
  classify_change "$1" "$2" "$3"
  case ${4:-verify} in
    classify) printf '%s\n' "$mode" ;;
    verify)
      case $mode in
        candidate) bash scripts/verify-images.sh "${candidate[@]}" ;;
        default) bash scripts/verify-images.sh ;;
        none) printf 'Sem mudança de fonte ou manifesto: sem consulta ao GHCR.\n' ;;
      esac ;;
    *) fail 'ação inválida' ;;
  esac
fi
