#!/usr/bin/env bash
# Não exponha credenciais se o operador executar bash -x.
set +x
set -Eeuo pipefail
# O apt do instalador nunca abre prompt interativo (o humano interage via sudo//dev/tty).
export DEBIAN_FRONTEND=noninteractive
REPO_URL="https://github.com/LeonardoDiasRR/open-vms.git"
INSTALL_DIR="${OPENVMS_INSTALL_DIR:-/opt/openvms}"
MEDIA_DIR="${OPENVMS_MEDIA_DIR:-$INSTALL_DIR/archive}"
BRANCH="${OPENVMS_REF:-main}"
VARIANT="${OPENVMS_VARIANT:-auto}"
PULL_TIMEOUT="${OPENVMS_PULL_TIMEOUT:-900}"
START_TIMEOUT="${OPENVMS_START_TIMEOUT:-300}"
HEALTH_TIMEOUT="${OPENVMS_HEALTH_TIMEOUT:-180}"
RTSP_PORT="${OPENVMS_RTSP_PORT:-8554}"
log_dir="${XDG_STATE_HOME:-$HOME/.local/state}/openvms"
log_file=''
say() {
  printf '[OpenVMS] %s\n' "$*"
  if [ -n "$log_file" ]; then printf '[OpenVMS] %s\n' "$*" >> "$log_file"; fi
}
die() {
  local message="$1" rc="${2:-1}"
  printf 'Erro: %s\n' "$message" >&2
  if [ -n "$log_file" ]; then
    printf 'Erro: %s\n' "$message" >> "$log_file" || true
    printf 'Log: %s\n' "$log_file" >&2
  fi
  exit "$rc"
}
# Não registre a configuração renderizada nem o ambiente. O filtro também
# protege os valores do PostgreSQL antes de exibir e gravar a saída do Compose.
redact_compose() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line//"$pg_url"/[OCULTO]}
    line=${line//"$pg_password"/[OCULTO]}
    if [ -n "${OPENVMS_PG_URL:-}" ]; then line=${line//"$OPENVMS_PG_URL"/[OCULTO]}; fi
    if [ -n "${OPENVMS_PG_PASSWORD:-}" ]; then line=${line//"$OPENVMS_PG_PASSWORD"/[OCULTO]}; fi
    printf '%s\n' "$line"
  done
}
select_compose() {
  local variant="$1"
  image="$cpu_image"
  FILES=(-f docker-compose.yml -f deploy/compose.ghcr.yml)
  if [[ "$variant" == gpu ]]; then
    image="$gpu_image"
    FILES+=(-f deploy/compose.nvidia.yml)
  fi
  if [[ "${DOCKER[0]}" == sudo ]]; then
    COMPOSE=(sudo env "OPENVMS_IMAGE=$image" "${DOCKER[@]:1}" compose)
  else
    COMPOSE=(env "OPENVMS_IMAGE=$image" docker compose)
  fi
  if [[ -n "${COMPOSE_PROJECT_NAME:-}" ]]; then
    COMPOSE+=(--project-name "$COMPOSE_PROJECT_NAME")
  fi
  COMPOSE+=(--env-file .env "${FILES[@]}")
}
compose_probe() {
  (cd "$INSTALL_DIR" && timeout --signal=TERM --kill-after=3s 8s "${COMPOSE[@]}" "$@")
}
run_compose() {
  local limit="$1" rc
  local -a statuses
  shift
  if (cd "$INSTALL_DIR" && timeout --signal=TERM --kill-after=3s "${limit}s" \
    "${COMPOSE[@]}" --progress plain "$@") 2>&1 | redact_compose | tee -a "$log_file"; then
    return 0
  else
    statuses=("${PIPESTATUS[@]}")
  fi
  rc="${statuses[0]}"
  if (( statuses[1] != 0 || statuses[2] != 0 )); then
    die "Não foi possível registrar a saída do Compose."
  fi
  return "$rc"
}
pull_images() {
  local remaining first_line rc output
  while :; do
    remaining=$((pull_deadline - SECONDS))
    (( remaining > 0 )) || die "Download das imagens excedeu o limite de ${PULL_TIMEOUT}s." 124
    first_line=$(( $(wc -l < "$log_file") + 1 ))
    say "Download das imagens (limite restante: ${remaining}s)..."
    if run_compose "$remaining" pull "$@"; then return 0; else rc=$?; fi
    output="$(tail -n "+$first_line" "$log_file")"
    if (( pull_retried == 0 && SECONDS < pull_deadline )) && \
      ! grep -Eqi 'denied|unauthorized|manifest unknown|not found|no matching manifest|no space left|certificate' <<< "$output" && \
      { [[ "$rc" == 124 ]] || grep -Eqi 'timeout|timed out|connection (reset|refused)|temporary failure|TLS handshake|unexpected EOF|service unavailable|bad gateway|HTTP[^[:digit:]]*(502|503|504)' <<< "$output"; }; then
      pull_retried=1
      say "Falha transitória no download. Nova tentativa."
      continue
    fi
    die "Download das imagens falhou (código $rc). Nenhum serviço foi iniciado ou recriado. Corrija a causa e execute novamente neste diretório." "$rc"
  done
}
require_sudo() {
  command -v sudo >/dev/null 2>&1 || die "Sem permissão de escrita; instale sudo ou escolha um diretório gravável."
  sudo -v || die "Não foi possível obter permissão via sudo."
}
# Escolha a permissão pelo diretório existente mais próximo, sem usar sudo quando desnecessário.
fs_for_path() {
  local ancestor="$1"
  while [ ! -e "$ancestor" ]; do ancestor="$(dirname "$ancestor")"; done
  FS=()
  if [ ! -w "$ancestor" ]; then require_sudo; FS=(sudo); fi
}
valid_dir() {
  [[ "$1" == /* && "$1" != *$'\n'* && "$1" != *$'\r'* ]] || die "$2 deve ser um caminho absoluto sem quebras de linha."
}
checkout_trusted() {
  local canonical uid owner git_owner ancestor mode wrong gitdir probe
  [[ -d $1 && ! -L $1 ]] || return 1
  canonical=$(realpath -e -- "$1") || return 1
  gitdir="$canonical/.git"
  [[ -d $gitdir && ! -L $gitdir && -r $gitdir && -x $gitdir ]] || return 1
  uid=$(id -u) || return 1
  owner=$(stat -c %u -- "$canonical") || return 1
  git_owner=$(stat -c %u -- "$gitdir") || return 1
  for probe in HEAD config; do
    [[ -f $gitdir/$probe && ! -L $gitdir/$probe && -r $gitdir/$probe ]] || return 1
  done
  for probe in refs objects; do
    [[ -d $gitdir/$probe && ! -L $gitdir/$probe && -r $gitdir/$probe && -x $gitdir/$probe ]] || return 1
  done
  for probe in commondir objects/info/alternates objects/info/http-alternates; do
    [[ ! -e $gitdir/$probe && ! -L $gitdir/$probe ]] || return 1
  done
  [[ ! -L $gitdir/objects/info ]] || return 1
  GIT=(git)
  if [[ $owner != "$uid" || $git_owner != "$uid" ]]; then
    ancestor=$canonical
    while :; do
      read -r owner mode < <(stat -c '%u %a' -- "$ancestor") || return 1
      [[ $owner == 0 || $owner == "$uid" ]] || return 1
      [[ $mode =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 8#022) == 0 )) || return 1
      [[ $ancestor == / ]] && break
      ancestor=$(dirname -- "$ancestor") || return 1
    done
    wrong=$(find "$canonical" \( \( ! -user root ! -user "$uid" \) -o -type l -o -perm /022 \) -print -quit) || return 1
    [[ -z $wrong ]] || return 1
    wrong=$(find "$gitdir" \( ! -readable -o \( -type d ! -executable \) \) -print -quit) || return 1
    [[ -z $wrong ]] || return 1
    GIT=(git -c "safe.directory=$canonical")
  fi
  # Git não pode seguir includes para fora da árvore já validada. A leitura é
  # feita pelo parser do próprio Git (com --no-includes), que também vê chaves
  # ofuscadas por BOM, espaços e variações de caixa que um grep perderia; erro
  # de leitura/parsing recusa o checkout. A saída vai a um arquivo: a substituição
  # de comando descartaria os NULs e o rc do parser não chegaria ao ||.
  local cfg_key cfg_list
  cfg_list=$(mktemp) || return 1
  if ! git config --file "$gitdir/config" --no-includes --name-only -z --list > "$cfg_list"; then
    rm -f -- "$cfg_list"; return 1
  fi
  # shellcheck disable=SC2094  # o rm só roda no retorno antecipado; nunca relê o arquivo
  while IFS= read -r -d '' cfg_key; do
    case ${cfg_key,,} in include.*|includeif.*) rm -f -- "$cfg_list"; return 1 ;; esac
  done < "$cfg_list"
  rm -f -- "$cfg_list"
  INSTALL_DIR=$canonical
}
check_checkout_origin() {
  local origin
  checkout_trusted "$INSTALL_DIR" ||
    die "$INSTALL_DIR: checkout Git de propriedade não confiável ou ilegível. Recupere as permissões sem liberar confiança global."
  origin=$("${GIT[@]}" -C "$INSTALL_DIR" remote get-url origin 2>/dev/null) || die 'Checkout existente sem remote origin.'
  case $origin in
    "$REPO_URL"|https://github.com/LeonardoDiasRR/open-vms|git@github.com:LeonardoDiasRR/open-vms.git) ;;
    *) die "Checkout em $INSTALL_DIR pertence a outro repositório. Não executarei seu Compose." ;;
  esac
}
priv_prefix() {
  PRIV=()
  if (( EUID == 0 )); then return 0; fi
  command -v sudo >/dev/null && sudo -v || return 1
  PRIV=(sudo)
}
# Garante curl e a cadeia de CAs antes de qualquer mutação que os use depois:
# host saudável não chama o apt (sem custo); exige PRIV já resolvido.
ensure_http_tools() {
  if command -v curl >/dev/null && [[ -r /etc/ssl/certs/ca-certificates.crt ]]; then return 0; fi
  "${PRIV[@]}" apt-get update &&
    "${PRIV[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl || return 1
  command -v curl >/dev/null && [[ -r /etc/ssl/certs/ca-certificates.crt ]]
}
bootstrap_host() {
  local id='' like='' version='' ubuntu='' debian='' key value token
  [[ $(uname -m) == x86_64 ]] || return 1
  for key in apt-get apt-cache dpkg systemctl; do command -v "$key" >/dev/null || return 1; done
  while IFS='=' read -r key value; do
    value=${value#\"}; value=${value%\"}
    case $key in
      ID) id=$value ;; ID_LIKE) like=$value ;; VERSION_CODENAME) version=$value ;;
      UBUNTU_CODENAME) ubuntu=$value ;; DEBIAN_CODENAME) debian=$value ;;
    esac
  done < "${OPENVMS_TEST_OS_RELEASE:-/etc/os-release}" || return 1
  case $id in
    ubuntu|debian) docker_family=$id; docker_codename=$version ;;
    *)
      local -a families
      read -r -a families <<< "$like"
      docker_family='' docker_codename=''
      for token in "${families[@]}"; do
        case $token in
          ubuntu) docker_family=$token; docker_codename=$ubuntu; break ;;
          debian) docker_family=$token; docker_codename=$debian; break ;;
        esac
      done ;;
  esac
  [[ -n $docker_family && $docker_codename =~ ^[a-z][a-z0-9-]*$ ]]
}
pkg_installed() {
  LC_ALL=C dpkg -s "$1" 2>/dev/null | grep -Fx 'Status: install ok installed' >/dev/null
}
# Retorna: 0 evidência de Engine (reparar, não reinstalar); 1 ausência confirmada
# (bootstrap); 2 consulta inconclusiva (orientar reparo sem mutar o host).
engine_evidence() {
  local pkg load
  for pkg in docker-ce docker.io moby-engine; do
    if pkg_installed "$pkg"; then return 0; fi
  done
  if command -v dockerd >/dev/null || [[ -e ${OPENVMS_TEST_DOCKER_SOCKET:-/var/run/docker.sock} ]]; then return 0; fi
  load=$(systemctl show docker.service --property=LoadState --value 2>/dev/null) || return 2
  [[ -n $load ]] || return 2
  [[ $load != not-found ]]
}
default_docker_context() {
  [[ -z ${DOCKER_HOST:-}${DOCKER_CONTEXT:-} ]] || return 1
  local config="${DOCKER_CONFIG:-$HOME/.docker}/config.json"
  [[ -e $config ]] || return 0
  python3 - "$config" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    config = json.load(f)
sys.exit(0 if config.get('currentContext') in (None, '', 'default') else 1)
PY
}
official_policy() {
  # Usar a seção da versão selecionada, não a mera ocorrência do domínio.
  local policy=$1 kind=$2 url=$3
  awk -v kind="$kind:" -v url="$url" -v suite="$docker_codename/stable" '
    $1 == kind { version=$2 }
    $1 == "***" && NF == 3 { selected=($2==version); next }
    NF == 2 && $2 ~ /^[0-9]+$/ { selected=($1==version); next }
    selected && $1 ~ /^[0-9]+$/ && $2 ~ /^https?:/ {
      if ($2==url && $3==suite && $4=="amd64") ok=1; else foreign=1
    }
    END { exit ! (version!="" && version!="(none)" && ok && !foreign) }
  ' <<< "$policy"
}
docker_cli_official_ce() {
  local policy binary
  pkg_installed docker-ce-cli || return 1
  # A política do apt prova o pacote, não o binário escolhido pelo PATH:
  # o executável efetivo precisa pertencer ao docker-ce-cli oficial.
  binary=$(readlink -f -- "$(command -v docker)") || return 1
  dpkg -S "$binary" 2>/dev/null | grep -Eq '^docker-ce-cli:' || return 1
  policy=$(LC_ALL=C apt-cache policy docker-ce-cli) || return 1
  official_policy "$policy" Installed "https://download.docker.com/linux/$docker_family"
}
bootstrap_engine() (
  local policy url tmp_list pkg plan
  local -a FS_BOOT=("${PRIV[@]}")
  url="https://download.docker.com/linux/$docker_family"
  if command -v curl >/dev/null; then
    curl -qfsSI --max-time 30 "$url/dists/$docker_codename/Release" >/dev/null || return 1
  else
    wget -q --spider --timeout=30 --tries=1 "$url/dists/$docker_codename/Release" || return 1
  fi
  policy=$(LC_ALL=C apt-cache policy docker-ce) || return 1
  if official_policy "$policy" Candidate "$url"; then
    : # Já há um candidato oficial; não recadastrar a fonte.
  else
    if grep -Eq 'Candidate: [^(]' <<< "$policy"; then return 1; fi
    # Só agora (suporte do codename confirmado por HEAD, sem mutação) o apt toca o host.
    # sudo env_reset não preserva o export global: as instalações que rodam dpkg
    # carregam DEBIAN_FRONTEND no lado privilegiado.
    "${PRIV[@]}" apt-get update &&
      "${PRIV[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl gnupg || return 1
    command -v curl >/dev/null && command -v gpg >/dev/null || return 1
    tmp_list=$(mktemp) || return 1
    trap 'rm -f -- "$tmp_list"' EXIT
    printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.gpg] %s %s stable\n' "$url" "$docker_codename" > "$tmp_list" || return 1
    "${PRIV[@]}" mkdir -p /etc/apt/keyrings || return 1
    curl -qfsSL --max-time 30 "$url/gpg" | "${PRIV[@]}" gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg || return 1
    "${FS_BOOT[@]}" chmod 0644 /etc/apt/keyrings/docker.gpg || return 1
    "${PRIV[@]}" install -m 0644 "$tmp_list" /etc/apt/sources.list.d/docker.list || return 1
    "${PRIV[@]}" apt-get update || return 1
    policy=$(LC_ALL=C apt-cache policy docker-ce) || return 1
    official_policy "$policy" Candidate "$url" || return 1
  fi
  # A política do docker-ce não prova os outros quatro: cada candidato selecionado
  # precisa vir do mesmo repositório oficial antes de qualquer instalação.
  for pkg in docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; do
    policy=$(LC_ALL=C apt-cache policy "$pkg") || return 1
    official_policy "$policy" Candidate "$url" || return 1
  done
  # Só depois de validar todos os candidatos (sem mutação) garantimos curl+CA:
  # um host com candidato estrangeiro rejeita antes de tocar no apt.
  ensure_http_tools || return 1
  # O plano não pode remover pacotes do host (ex.: containerd/runc de distro em nós Kubernetes).
  plan=$(LC_ALL=C "${PRIV[@]}" apt-get install --dry-run docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin) || return 1
  if grep -Eq '^(Remv|Purg)' <<< "$plan"; then return 1; fi
  "${PRIV[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin &&
    "${PRIV[@]}" systemctl enable --now docker.service
)
daemon_admin() {
  [[ $endpoint == unix:///var/run/docker.sock ]] &&
    systemctl is-active --quiet docker.service
}
bootstrap_compose_plugin() {
  local url pkg policy plan
  bootstrap_host && daemon_admin && priv_prefix || return 1
  url="https://download.docker.com/linux/$docker_family"
  for pkg in docker-ce docker-ce-cli; do
    pkg_installed "$pkg" || return 1
    policy=$(LC_ALL=C apt-cache policy "$pkg") || return 1
    official_policy "$policy" Installed "$url" || return 1
  done
  policy=$(LC_ALL=C apt-cache policy docker-compose-plugin) || return 1
  official_policy "$policy" Candidate "$url" || return 1
  plan=$(LC_ALL=C "${PRIV[@]}" apt-get install --dry-run docker-compose-plugin) || return 1
  awk '
    $1=="Inst" { if ($2=="docker-compose-plugin" && $3 !~ /^\[/) plugin++; else bad=1 }
    $1=="Conf" && $2!="docker-compose-plugin" { bad=1 }
    $1=="Remv" || $1=="Purg" { bad=1 }
    END { exit !(plugin==1 && !bad) }
  ' <<< "$plan" || return 1
  ensure_http_tools || return 1
  "${PRIV[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove docker-compose-plugin
}
nvidia_driver() {
  command -v nvidia-smi >/dev/null && timeout --kill-after=3s 8s nvidia-smi -L >/dev/null 2>&1 || return 1
  if [[ -n ${OPENVMS_TEST_NVIDIA_DRIVER:-} ]]; then
    [[ -r $OPENVMS_TEST_NVIDIA_DRIVER ]]
  else
    [[ -d /sys/bus/pci/drivers/nvidia || -r /proc/driver/nvidia/version ]]
  fi
}
nvidia_toolkit() {
  timeout 8s nvidia-ctk --version >/dev/null 2>&1 &&
    timeout 8s nvidia-container-cli --version >/dev/null 2>&1
}
nvidia_has_runtime() {
  local runtimes
  # shellcheck disable=SC2016 # Template do Docker, não expansão Bash.
  runtimes=$(docker_probe info --format '{{range $k, $v := .Runtimes}}{{$k}} {{end}}' 2>/dev/null) || return 2
  [[ " $runtimes " == *' nvidia '* ]]
}
nvidia_cdi() {
  local devices
  devices=$(timeout 8s nvidia-ctk cdi list 2>/dev/null) || return 1
  grep -Eq '^[[:space:]]*nvidia\.com/gpu=[[:alnum:]_.:/-]+[[:space:]]*$' <<< "$devices"
}
nvidia_apt() (
  local list
  local -a missing=()
  local -a FS_BOOT=("${PRIV[@]}")
  command -v curl >/dev/null || missing+=(curl)
  [[ -r /etc/ssl/certs/ca-certificates.crt ]] || missing+=(ca-certificates)
  gpg --version >/dev/null 2>&1 || missing+=(gnupg)
  if (( ${#missing[@]} )); then
    "${PRIV[@]}" apt-get update &&
      "${PRIV[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}" || return 1
  fi
  command -v curl >/dev/null && gpg --version >/dev/null 2>&1 &&
    [[ -r /etc/ssl/certs/ca-certificates.crt ]] || return 1
  list=$(mktemp) || return 1
  trap 'rm -f -- "$list"' EXIT
  curl -qfsSL --max-time 30 https://nvidia.github.io/libnvidia-container/gpgkey |
    "${PRIV[@]}" gpg --dearmor --yes -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg || return 1
  "${FS_BOOT[@]}" chmod 0644 /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg || return 1
  curl -qfsSL --max-time 30 https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list |
    sed 's|^deb https://|deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://|' > "$list" || return 1
  grep -Eq '^deb \[signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg\] https://nvidia\.github\.io/libnvidia-container/' "$list" || return 1
  "${PRIV[@]}" install -m 0644 "$list" /etc/apt/sources.list.d/nvidia-container-toolkit.list &&
    "${PRIV[@]}" apt-get update &&
    "${PRIV[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-container-toolkit
)
nvidia_privilege() {
  nvidia_error='Preparação NVIDIA exige root ou privilégio via sudo'
  priv_prefix
}
prepare_nvidia() {
  local load runtime_rc=0 restart_rc=0
  if ! nvidia_toolkit; then
    nvidia_privilege || return 1
    nvidia_error='Instalação do NVIDIA Container Toolkit exige Debian/Ubuntu compatível e apt'
    bootstrap_host || return 1
    nvidia_error='Falha ao instalar ou validar o NVIDIA Container Toolkit'
    say 'Preparando NVIDIA Container Toolkit do repositório oficial.'
    nvidia_apt && nvidia_toolkit || return 1
  fi
  # Erro no daemon não é evidência de runtime ausente.
  nvidia_error='Falha ao consultar os runtimes do daemon Docker durante a preparação NVIDIA'
  nvidia_has_runtime || runtime_rc=$?
  if (( runtime_rc == 2 )); then return 1; fi
  if (( runtime_rc == 1 )); then
    nvidia_privilege || return 1
    nvidia_error='Para configurar o runtime NVIDIA é necessário o daemon Docker local administrável'
    daemon_admin || return 1
    nvidia_error='Falha ao garantir curl e certificados para configurar o runtime NVIDIA'
    ensure_http_tools || return 1
    say 'Configurando runtime NVIDIA e reiniciando Docker; outros contêineres podem ser afetados.'
    nvidia_error='Falha no runtime NVIDIA ou ao revalidar o daemon após reinício'
    "${PRIV[@]}" nvidia-ctk runtime configure --runtime=docker || return 1
    "${PRIV[@]}" systemctl restart docker.service || restart_rc=$?
    docker_probe info >/dev/null 2>&1 ||
      die 'O daemon Docker não respondeu após reinício; nenhum serviço foi iniciado.'
    (( restart_rc == 0 )) || return 1
    # Recheck comum: uma falha transitória só da consulta formatada, com o daemon
    # saudável, é reconsultada; a decisão (segue / ausente) vem do recheck.
    runtime_rc=0
    nvidia_has_runtime || runtime_rc=$?
    if (( runtime_rc == 2 )); then
      docker_probe info >/dev/null 2>&1 ||
        die 'O daemon Docker não respondeu após reinício; nenhum serviço foi iniciado.'
      runtime_rc=0
      nvidia_has_runtime || runtime_rc=$?
    fi
    if (( runtime_rc == 2 )); then
      # Persiste com daemon saudável: erro recuperável; o chamador decide o fallback.
      nvidia_error='Falha ao consultar os runtimes do daemon Docker após reinício'
      return 1
    fi
    (( runtime_rc == 0 )) || return 1
  fi
  if ! nvidia_cdi; then
    nvidia_privilege || return 1
    nvidia_error='Para reparar CDI é necessário o daemon Docker local administrável'
    daemon_admin || return 1
    nvidia_error='Falha ao garantir curl e certificados para reparar o CDI NVIDIA'
    ensure_http_tools || return 1
    say 'Reparando enumeração CDI NVIDIA.'
    nvidia_error='Falha preparando ou validando dispositivos CDI NVIDIA'
    load=$(systemctl show nvidia-cdi-refresh.service --property=LoadState --value 2>/dev/null) || return 1
    case $load in
      loaded)
        if systemctl is-active --quiet nvidia-cdi-refresh.service; then
          "${PRIV[@]}" systemctl restart nvidia-cdi-refresh.service || return 1
        else
          "${PRIV[@]}" systemctl start nvidia-cdi-refresh.service || return 1
        fi ;;
      not-found)
        "${PRIV[@]}" mkdir -p /etc/cdi &&
          "${PRIV[@]}" nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml || return 1 ;;
      *) return 1 ;;
    esac
    nvidia_cdi && docker_probe info >/dev/null 2>&1 || return 1
  fi
  return 0
}
media_chars() {
  local forbidden='[,:$#"'"'"'\\[:cntrl:]]'
  [[ -n $1 && ! $1 =~ $forbidden && $1 != ' '* && $1 != *' ' ]]
}
media_path() {
  local raw=$1 probe
  reason='caracteres não aceitos no caminho de gravações'
  media_chars "$raw" || return 1
  [[ $raw == /* ]] || raw="$PWD/$raw"
  reason='o destino ou um componente existente não é um diretório'
  probe=$raw
  while [[ $probe != / ]]; do
    if [[ ( -e $probe || -L $probe ) && ! -d $probe ]]; then return 1; fi
    probe=$(dirname -- "$probe") || return 1
  done
  reason='não foi possível resolver o caminho de gravações'
  IFS= read -r -d '' resolved_media < <(realpath -mz -- "$raw") || return 1
  reason='caracteres não aceitos no caminho resolvido de gravações'
  media_chars "$resolved_media" || return 1
  reason='o destino ou um componente existente não é um diretório'
  media_ancestor=$resolved_media
  while [[ ! -d $media_ancestor ]]; do
    [[ ! -e $media_ancestor && ! -L $media_ancestor ]] || return 1
    media_ancestor=$(dirname -- "$media_ancestor") || return 1
  done
  reason=''
}
create_media() {
  local prompted=$1
  if [[ -d $MEDIA_DIR ]]; then
    say 'Preservando proprietário e permissões do destino de gravações existente.'
    return 0
  fi
  if (( prompted )); then FS=(); else fs_for_path "$MEDIA_DIR"; fi
  "${FS[@]}" mkdir -p -- "$(dirname -- "$MEDIA_DIR")" &&
    "${FS[@]}" mkdir -m 700 -- "$MEDIA_DIR" &&
    "${FS[@]}" chown --no-dereference "$(id -u):$(id -g)" "$MEDIA_DIR"
}
choose_media() {
  local default_dir="$INSTALL_DIR/archive" answer raw eof reason resolved_media media_ancestor prompted tty_fd free
  local interactive=0
  if [[ ! -v OPENVMS_MEDIA_DIR ]] && { exec {tty_fd}<>/dev/tty; } 2>/dev/null; then
    # read -n 0 valida o descritor de leitura sem consumir uma resposta.
    if IFS= read -r -n 0 -u "$tty_fd"; then interactive=1; else exec {tty_fd}>&-; fi
  fi
  while :; do
    reason='' eof=0 prompted=0 answer=''
    if (( interactive )); then
      printf 'Diretório de gravações [padrão: ./archive em %s]: ' "$INSTALL_DIR" >&"$tty_fd" ||
        die 'Não foi possível escrever no terminal.'
      if ! IFS= read -r -u "$tty_fd" answer; then
        answer=''; eof=1
        printf '\n' >&"$tty_fd"
      fi
      if [[ -n $answer ]]; then prompted=1; fi
    fi
    raw=${answer:-${OPENVMS_MEDIA_DIR:-$default_dir}}
    if media_path "$raw"; then
      if (( ! prompted )) && [[ -z ${OPENVMS_MEDIA_DIR:-} && $resolved_media != "$default_dir" ]]; then
        reason='o padrão ./archive não pode redirecionar para fora do destino gerenciado'
      elif (( prompted )) && [[ ! -d $resolved_media && ( ! -w $media_ancestor || ! -x $media_ancestor ) ]]; then
        reason='sem permissão de escrita ou travessia no ancestral do destino'
      else
        MEDIA_DIR=$resolved_media
        create_media "$prompted" && break
        reason='não foi possível criar o destino com as permissões exigidas'
      fi
    fi
    if (( ! interactive || eof )); then
      die "$reason. Corrija o destino ou informe OPENVMS_MEDIA_DIR."
    fi
    printf '%s. Informe outro caminho.\n' "$reason" >&"$tty_fd"
  done
  if (( interactive )); then exec {tty_fd}>&-; fi
  free=$(df -B1 --output=avail -- "$MEDIA_DIR" | awk 'NR==2 {print $1}') ||
    die 'Não foi possível consultar espaço livre no destino de gravações.'
  [[ $free =~ ^[0-9]+$ ]] || die 'Não foi possível determinar os bytes livres no destino de gravações.'
  say "Destino das gravações: $MEDIA_DIR; $free bytes livres."
  if (( 10#$free < 100000000000 )); then say 'Aviso: menos de 100 GB livres no volume de gravações.'; fi
  fs_for_path "$INSTALL_DIR"
}
check_media_mount_writable() {
  local id=$1 mounts
  mounts=$(docker_probe inspect --format '{{json .Mounts}}' "$id" 2>/dev/null) || return 1
  python3 -c '
import json, sys
mounts = json.load(sys.stdin)
sys.exit(0 if any(m.get("Type") == "bind" and m.get("Source") == sys.argv[1]
                  and m.get("Destination") == "/mnt/archive/openvms" and m.get("RW") is True
                  for m in mounts) else 1)
' "$MEDIA_DIR" <<< "$mounts" || return 1
  # shellcheck disable=SC2016 # Expansão acontece no shell do serviço.
  timeout --signal=TERM --kill-after=3s 10s "${DOCKER[@]}" exec "$id" sh -c \
    'f=$(mktemp /mnt/archive/openvms/.openvms-write.XXXXXXXX) && rm -f -- "$f"' >/dev/null 2>&1
}
[ "$(uname -s)" = Linux ] || die "Somente Linux é suportado."
(umask 077; mkdir -p -- "$log_dir") || die "Não foi possível criar o diretório de logs em $log_dir."
log_file="$(mktemp "$log_dir/install.XXXXXXXX.log")" || die "Não foi possível criar o log em $log_dir."
say "Log: $log_file"
valid_dir "$INSTALL_DIR" OPENVMS_INSTALL_DIR
if [[ -n ${OPENVMS_MEDIA_DIR:-} ]]; then valid_dir "$OPENVMS_MEDIA_DIR" OPENVMS_MEDIA_DIR; fi
case "$VARIANT" in auto|cpu|gpu) ;; *) die "OPENVMS_VARIANT deve ser auto, cpu ou gpu." ;; esac
for limit in "$PULL_TIMEOUT" "$START_TIMEOUT" "$HEALTH_TIMEOUT"; do
  [[ "$limit" =~ ^[1-9][0-9]{0,5}$ ]] || die "Timeouts devem ser inteiros positivos em segundos, com até seis dígitos."
done
if [[ ! "$RTSP_PORT" =~ ^[1-9][0-9]{0,4}$ ]] || (( 10#$RTSP_PORT > 65535 )); then
  die "OPENVMS_RTSP_PORT deve estar entre 1 e 65535."
fi
for cmd in git timeout; do command -v "$cmd" >/dev/null || die "Instale $cmd primeiro."; done
docker_probe() { timeout --signal=TERM --kill-after=3s 8s "${DOCKER[@]}" "$@"; }
case ${DOCKER_HOST:-} in ''|unix://*) ;; *) die 'Use um daemon Docker local com socket Unix.' ;; esac
has_docker_cli=0
if command -v docker >/dev/null; then has_docker_cli=1; fi
if (( ! has_docker_cli )) || { default_docker_context && ! engine_evidence; }; then
  if ! default_docker_context; then
    die 'Repare a instalação ou o contexto Docker selecionado; não reinstalarei o Engine.'
  fi
  engine_evidence_code=0
  engine_evidence || engine_evidence_code=$?
  if (( engine_evidence_code == 2 )); then
    die 'Não foi possível determinar se existe um Engine Docker neste host. Repare a instalação manualmente; não instalarei por cima.'
  fi
  if (( engine_evidence_code == 0 )); then
    die 'Repare a instalação ou o contexto Docker selecionado; não reinstalarei o Engine.'
  fi
  if ! bootstrap_host || ! systemctl show --property=Version --value >/dev/null 2>&1; then
    die 'Bootstrap exige Debian/Ubuntu compatível x86_64, apt e systemd; instale Docker manualmente.'
  fi
  if (( has_docker_cli )) && ! docker_cli_official_ce; then
    die 'CLI Docker de origem desconhecida e Engine ausente; verifique a origem e instale ou repare o Docker manualmente.'
  fi
  command -v curl >/dev/null || command -v wget >/dev/null ||
    die 'Instale curl ou wget para verificar o suporte da distribuição antes de preparar Docker CE.'
  priv_prefix || die 'Bootstrap do Docker exige root ou privilégio via sudo.'
  say 'Preparando Docker Engine e Compose do repositório oficial.'
  bootstrap_engine || die 'Falha preparando Docker CE; confira a distribuição e o apt ou instale manualmente.'
  hash -r
  command -v docker >/dev/null || die 'CLI Docker indisponível após o bootstrap.'
fi
if [[ -n ${DOCKER_CONTEXT:-} || -z ${DOCKER_HOST:-} ]]; then
  endpoint=$(timeout 8s docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null) ||
    die 'Não foi possível consultar o contexto Docker. Repare-o antes de continuar.'
  [[ $endpoint == unix:///* ]] || die 'Use um contexto Docker local com socket Unix.'
else
  endpoint=$DOCKER_HOST
  [[ $endpoint == unix:///* ]] || die 'Use um daemon Docker local com socket Unix.'
fi
DOCKER=(docker)
if ! docker_probe info >/dev/null 2>&1; then
  if [[ -n ${DOCKER_CONTEXT:-}${DOCKER_HOST:-} || $endpoint != unix:///var/run/docker.sock ]] ||
     ! priv_prefix || (( ${#PRIV[@]} == 0 )); then
    die 'O daemon Docker selecionado não está acessível. Repare-o; não reinstalarei o Engine.'
  fi
  DOCKER=("${PRIV[@]}" docker --host "$endpoint")
fi
docker_platform="$(docker_probe info --format '{{.OSType}}/{{.Architecture}}' 2>/dev/null)" ||
  die 'O daemon Docker não está acessível. Repare-o; não reinstalarei o Engine.'
case $docker_platform in linux/x86_64) docker_platform=linux/amd64 ;; esac
[[ $docker_platform == linux/amd64 ]] || die "Plataforma Docker sem imagem publicada: $docker_platform (é necessário linux/amd64)."
[[ -z ${DOCKER_DEFAULT_PLATFORM:-} || $DOCKER_DEFAULT_PLATFORM == "$docker_platform" ]] ||
  die "DOCKER_DEFAULT_PLATFORM difere da plataforma publicada ($docker_platform)."
for key in COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_DISABLE_ENV_FILE COMPOSE_REMOVE_ORPHANS \
    OPENVMS_PG_PASSWORD OPENVMS_PG_URL OVMS_MEDIA_PATH; do
  [[ -z "${!key:-}" ]] || die "$key não pode ser definido no ambiente do instalador. Use apenas a configuração indicada no README."
done
if ! compose_version=$(docker_probe compose version 2>&1); then
  if ! grep -Eqi "unknown command: docker compose|'compose' is not a docker command" <<< "$compose_version" ||
     pkg_installed docker-compose-plugin; then
    die 'Falha no plugin Docker Compose do contexto selecionado; repare-o manualmente.'
  fi
  say 'Plugin Docker Compose ausente; verificando instalação isolada do mesmo repositório.'
  bootstrap_compose_plugin || die 'Não há instalação isolada e compatível do plugin Compose; instale-o manualmente.'
  docker_probe compose version >/dev/null 2>&1 || die 'Plugin Docker Compose indisponível após a instalação.'
fi
if [[ -e $INSTALL_DIR/.git || -L $INSTALL_DIR/.git ]]; then
  check_checkout_origin
  say "Instalação existente em $INSTALL_DIR; não alterarei o código automaticamente."
elif [ -e "$INSTALL_DIR" ]; then
  die "$INSTALL_DIR já existe e não é um checkout Git."
else
  # Preflight antes de criar arquivos. Uma porta ocupada não deve deixar instalação parcial.
  if command -v ss >/dev/null 2>&1; then
    listeners="$(ss -H -ltnu)" || die "Não foi possível inspecionar as portas locais."
    for port in 7101 7102 55433 "$RTSP_PORT" 8890 9997 8189; do
      if grep -Eq "[.:]${port}[[:space:]]" <<< "$listeners"; then
        die "Porta $port já está em uso; libere-a antes da instalação."
      fi
    done
  else
    say "Aviso: ss ausente; não foi possível verificar conflitos de porta antes da instalação."
  fi
  fs_for_path "$INSTALL_DIR"
  say "Clonando o OpenVMS..."
  "${FS[@]}" mkdir -p "$(dirname "$INSTALL_DIR")"
  "${FS[@]}" git clone --branch "$BRANCH" --single-branch "$REPO_URL" "$INSTALL_DIR"
  if [[ ${FS[0]:-} == sudo ]]; then
    "${FS[@]}" chown -R "$(id -u):$(id -g)" "$INSTALL_DIR" || die 'Não foi possível normalizar o dono do checkout novo.'
  fi
  check_checkout_origin
fi
for file in docker-compose.yml deploy/compose.ghcr.yml deploy/compose.nvidia.yml deploy/images.env; do
  [ -r "$INSTALL_DIR/$file" ] || die "Checkout sem $file. Selecione uma referência compatível com imagens do GHCR. O instalador não atualiza checkouts existentes."
done
for file in compose.override.yaml compose.override.yml docker-compose.override.yaml docker-compose.override.yml; do
  [[ ! -e "$INSTALL_DIR/$file" && ! -L "$INSTALL_DIR/$file" ]] || die "Complemento local $file encontrado. Valide a configuração personalizada antes de migrar para imagens do GHCR."
done
# O manifesto declara dados, não comandos. Aceite somente os campos publicados.
declare -A release=()
while IFS= read -r line || [[ -n "$line" ]]; do
  case "$line" in ''|'#'*) continue ;; esac
  key=${line%%=*}
  case "$key" in
    OPENVMS_IMAGE_SOURCE|OPENVMS_IMAGE_PLATFORM|OPENVMS_IMAGE_PREVIEW|OPENVMS_IMAGE_CPU|OPENVMS_IMAGE_GPU) ;;
    *) die "Campo inválido em deploy/images.env." ;;
  esac
  [[ "$line" == *=* && ! -v release[$key] ]] || die "Campo inválido ou duplicado em deploy/images.env."
  release[$key]=${line#*=}
done < "$INSTALL_DIR/deploy/images.env"
source_revision="${release[OPENVMS_IMAGE_SOURCE]:-}"
image_preview="${release[OPENVMS_IMAGE_PREVIEW]:-}"
cpu_image="${release[OPENVMS_IMAGE_CPU]:-}"
gpu_image="${release[OPENVMS_IMAGE_GPU]:-}"
image_pattern='^ghcr\.io/leonardodiasrr/open-vms@sha256:[0-9a-f]{64}$'
[[ "$source_revision" =~ ^[0-9a-f]{40}$ && "$image_preview" =~ ^[01]$ && \
   "${release[OPENVMS_IMAGE_PLATFORM]:-}" == "$docker_platform" && \
   "$cpu_image" =~ $image_pattern && "$gpu_image" =~ $image_pattern && "$cpu_image" != "$gpu_image" ]] || die "Manifesto de imagens inválido para $docker_platform."
# Um manifesto antigo não torna um checkout novo compatível com a imagem.
"${GIT[@]}" -C "$INSTALL_DIR" diff --quiet "$source_revision" HEAD -- client server conf/config.yaml \
  docker-compose.yml deploy/mediamtx.yml deploy/nginx.conf || \
  die "A revisão do checkout é incompatível com o manifesto GHCR ou seu histórico está incompleto. Use uma referência publicada compatível."
"${GIT[@]}" -C "$INSTALL_DIR" diff --quiet HEAD -- docker-compose.yml deploy/mediamtx.yml deploy/nginx.conf || \
  die "Configuração Compose, Nginx ou MediaMTX alterada no checkout. Valide a migração manualmente."
existing_stack="$(docker_probe ps -aq --filter 'name=^/ovms-(api|dist|pg|rtsp|web)$' 2>/dev/null)" || \
  die "Não foi possível identificar contêineres OpenVMS no Docker."
known_data=''
for volume in ovms-pg-data ovms-data; do
  ids="$(docker_probe volume ls -q --filter "label=com.docker.compose.volume=$volume" 2>/dev/null)" || \
    die "Não foi possível identificar volumes OpenVMS no Docker."
  known_data+="$ids"
done
fs_for_path "$INSTALL_DIR"
[ ! -L "$INSTALL_DIR/.env" ] || die ".env não pode ser um link simbólico."
[ ! -e "$INSTALL_DIR/.env" ] || [ -f "$INSTALL_DIR/.env" ] || die ".env não é um arquivo regular."
if [ ! -f "$INSTALL_DIR/.env" ]; then
  [[ -z "$existing_stack$known_data" ]] || die "Há contêineres ou volumes OpenVMS sem .env. Restaure a configuração original. Não gere novas credenciais."
  choose_media
  command -v openssl >/dev/null || die "openssl é necessário para criar um segredo."
  password="$(openssl rand -hex 32)"
  env_tmp="$("${FS[@]}" mktemp "$INSTALL_DIR/.env.tmp.XXXXXXXX")" || die "Não foi possível criar o .env temporário."
  trap 'if [ -n "${env_tmp:-}" ]; then "${FS[@]}" rm -f -- "$env_tmp"; fi' EXIT
  printf 'OPENVMS_PG_PASSWORD=%s\nOPENVMS_PG_URL=postgres://postgres:%s@127.0.0.1:55433/openvms\nOVMS_MEDIA_PATH=%s\n' "$password" "$password" "$MEDIA_DIR" | "${FS[@]}" tee "$env_tmp" >/dev/null
  unset password
  "${FS[@]}" chown "$(id -u):$(id -g)" "$env_tmp"
  "${FS[@]}" ln -T -- "$env_tmp" "$INSTALL_DIR/.env" || die "Não foi possível publicar .env sem sobrescrever um arquivo existente."
  "${FS[@]}" rm -f -- "$env_tmp"
  env_tmp=''
  say "Credenciais geradas em $INSTALL_DIR/.env (permissão restrita)."
else
  MEDIA_DIR="${OPENVMS_MEDIA_DIR:-$INSTALL_DIR/archive}"
  say "Preservando $INSTALL_DIR/.env."
fi
# Nunca interprete .env como shell: ela pode conter texto que executaria comandos.
# O Compose aceita valores entre aspas; remova apenas as aspas externas.
unquote_env() {
  REPLY="$1"
  case "$REPLY" in
    \"*\"|\'*\') REPLY="${REPLY:1:${#REPLY}-2}" ;;
  esac
}
if [ -r "$INSTALL_DIR/.env" ]; then
  env_text="$(< "$INSTALL_DIR/.env")"
else
  require_sudo
  env_text="$(sudo cat "$INSTALL_DIR/.env")" || die "Não foi possível ler .env."
fi
pg_password='' pg_url='' env_media=''
while IFS= read -r entry; do
  case "$entry" in
    OPENVMS_PG_PASSWORD=*) unquote_env "${entry#*=}"; pg_password="$REPLY" ;;
    OPENVMS_PG_URL=*) unquote_env "${entry#*=}"; pg_url="$REPLY" ;;
    OVMS_MEDIA_PATH=*) unquote_env "${entry#*=}"; env_media="$REPLY" ;;
  esac
done <<< "$env_text"
unset env_text
[[ -n "$pg_password" && -n "$pg_url" && -n "$env_media" ]] || die ".env incompleto: configure OPENVMS_PG_PASSWORD, OPENVMS_PG_URL e OVMS_MEDIA_PATH."
[[ "$pg_url" == postgres://* || "$pg_url" == postgresql://* ]] || die "OPENVMS_PG_URL inválida."
valid_dir "$env_media" OVMS_MEDIA_PATH
if [ "${OPENVMS_MEDIA_DIR+x}" ] && [ "$MEDIA_DIR" != "$env_media" ]; then
  if ! IFS= read -r -d '' normalized_media < <(realpath -mz -- "$MEDIA_DIR") ||
    [[ $normalized_media != "$env_media" ]]; then
    die "OPENVMS_MEDIA_DIR difere de OVMS_MEDIA_PATH existente; ajuste .env explicitamente."
  fi
fi
MEDIA_DIR="$env_media"
unset env_media REPLY
say "Validando Compose..."
select_compose cpu
compose_probe config --quiet >/dev/null 2>&1 || \
  die "Validação do Compose falhou. Use Docker Compose v2 com suporte a !reset. Confira os arquivos e .env sem expor credenciais."
# Leia do Compose o valor efetivo, inclusive aspas e precedência de .env.
effective_env="$(compose_probe config --environment 2>/dev/null)" || die "Não foi possível consultar o ambiente do Compose."
if grep -Eq '^COMPOSE_FILE=.+' <<< "$effective_env"; then
  die "COMPOSE_FILE personalizado não é suportado pelo instalador do GHCR."
fi
if grep -Eq '^COMPOSE_(ENV_FILES|DISABLE_ENV_FILE|REMOVE_ORPHANS)=.+' <<< "$effective_env"; then
  die "Configuração Compose de ambiente ou remoção de órfãos não aceita no .env."
fi
compose_value() {
  local entry
  entry="$(grep "^$1=" <<< "$effective_env" || true)"
  [[ "$entry" != *$'\n'* ]] || return 1
  printf '%s' "${entry#*=}"
}
[[ "$(compose_value OVMS_MEDIA_PATH)" == "$MEDIA_DIR" && \
   "$(compose_value OPENVMS_PG_PASSWORD)" == "$pg_password" && \
   "$(compose_value OPENVMS_PG_URL)" == "$pg_url" ]] || \
  die "O Compose não resolveu as credenciais ou o destino de gravações declarados no .env. Corrija o arquivo sem expor seus valores."
preview="$(compose_value OPENVMS_PLAYBACK_PREVIEW)" || die "OPENVMS_PLAYBACK_PREVIEW duplicado."
unset effective_env
[[ "${preview:-0}" == "$image_preview" ]] || die "OPENVMS_PLAYBACK_PREVIEW é incompatível com a imagem publicada. A interface usa o valor fixado no build ($image_preview)."
existing_api="$(compose_probe ps -a -q api 2>/dev/null)" || die "Timeout ou falha ao consultar o serviço api."
[[ -n "$existing_api" || -z "$existing_stack$known_data" ]] || \
  die "Há contêineres ou volumes OpenVMS, mas a API deste projeto não foi encontrada. Recupere a API original antes de reinstalar."
selected="$VARIANT"
if [[ -n "$existing_api" ]]; then
  installed_image="$(docker_probe inspect --format '{{.Config.Image}}' "$existing_api" 2>/dev/null)" || die "Não foi possível identificar a imagem da API existente."
  case "$installed_image" in
    "$cpu_image") installed_variant=cpu ;;
    "$gpu_image") installed_variant=gpu ;;
    *) die "A instalação usa outra versão ou uma imagem local. Planeje a migração antes de substituir a imagem da API." ;;
  esac
  [[ "$VARIANT" == auto || "$VARIANT" == "$installed_variant" ]] || die "A instalação usa $installed_variant. Planeje a troca de variante antes de recriar a API."
  selected="$installed_variant"
elif [[ $VARIANT == auto ]]; then
  if nvidia_driver; then
    selected=gpu
  else
    selected=cpu
    say 'GPU NVIDIA não detectada pelo driver. Usando CPU.'
  fi
elif [[ $VARIANT == gpu ]]; then
  nvidia_driver || die 'Instale ou repare o driver NVIDIA antes de solicitar GPU.'
fi
if [[ $selected == gpu ]]; then
  if [[ -n $existing_api ]]; then
    nvidia_driver || die 'A stack GPU perdeu o driver NVIDIA. Repare o host; não trocarei a variante.'
    nvidia_toolkit || die 'A stack GPU perdeu o NVIDIA Container Toolkit. Repare o host manualmente.'
    runtime_rc=0
    nvidia_has_runtime || runtime_rc=$?
    if (( runtime_rc == 2 )); then die 'Falha ao consultar os runtimes do daemon Docker da stack GPU.'; fi
    if (( runtime_rc == 1 )) || ! nvidia_cdi; then
      die 'A stack GPU perdeu o runtime NVIDIA ou CDI. Repare o host manualmente.'
    fi
  elif ! prepare_nvidia; then
    if ! docker_probe info >/dev/null 2>&1; then
      die "$nvidia_error. O daemon Docker não está acessível; nenhum serviço foi iniciado."
    elif [[ $VARIANT == auto ]]; then
      selected=cpu
      say "$nvidia_error. Usando CPU."
    else
      die "$nvidia_error. Corrija o host e execute novamente; nenhum serviço foi iniciado."
    fi
  fi
fi
mode="$(stat -c %a "$INSTALL_DIR/.env")" || die "Não foi possível ler permissões de .env."
if [ "$mode" != 600 ]; then
  if [ ! -O "$INSTALL_DIR/.env" ]; then
    require_sudo
    sudo chmod 600 "$INSTALL_DIR/.env"
  else
    "${FS[@]}" chmod 600 "$INSTALL_DIR/.env"
  fi
  say "Permissões de .env corrigidas para 600."
fi
if [[ -e $MEDIA_DIR && ! -d $MEDIA_DIR ]]; then die "$MEDIA_DIR existe e não é um diretório."; fi
if [[ ! -d $MEDIA_DIR ]]; then
  create_media 0 || die 'Não foi possível criar o destino de gravações; preserve .env e confira as permissões.'
fi
fs_for_path "$INSTALL_DIR"
if [ ! -e "$INSTALL_DIR/conf/config.yaml" ]; then
  if [ -e "$INSTALL_DIR/config.yaml" ]; then
    say "Instalação antiga: movendo config.yaml para conf/config.yaml."
    "${FS[@]}" mkdir -p "$INSTALL_DIR/conf"
    "${FS[@]}" mv "$INSTALL_DIR/config.yaml" "$INSTALL_DIR/conf/config.yaml"
  else
    die "Arquivo conf/config.yaml ausente."
  fi
fi
command -v curl >/dev/null || die 'Instale curl e execute novamente; a verificação HTTP depende dele.'
command -v python3 >/dev/null || die 'Instale python3 para validar a montagem de gravações.'
pull_deadline=$((SECONDS + PULL_TIMEOUT))
pull_retried=0
select_compose "$selected"
if [[ "$selected" == gpu ]]; then
  compose_probe config --quiet >/dev/null 2>&1 || die "Validação do Compose NVIDIA falhou."
  pull_images --policy missing api
  if nvenc_log="$(timeout --signal=TERM --kill-after=3s 30s "${DOCKER[@]}" run \
    --rm --network none --gpus 1 --pull never --entrypoint ffmpeg "$image" \
    -nostdin -hide_banner -loglevel error -f lavfi -i color=c=black:s=320x240:r=5 \
    -frames:v 2 -c:v h264_nvenc -f null - 2>&1)"; then
    say "Codificação NVIDIA NVENC verificada."
  else
    rc=$?
    if { [[ "$rc" == 1 ]] && grep -Eqi 'Cannot load lib(cuda|nvidia-encode)|No NVENC capable devices|No capable devices found|driver does not support.*nvenc|minimum required.*driver|OpenEncodeSessionEx failed|Cannot init CUDA' <<< "$nvenc_log"; } || \
      { [[ "$rc" == 125 ]] && grep -Eqi 'could not select device driver|nvidia-container-(cli|runtime)|unresolvable CDI devices|failed to discover GPU vendor from CDI' <<< "$nvenc_log"; }; then
      printf '%s\n' "$nvenc_log" | redact_compose | tee -a "$log_file" >&2
      if [[ "$VARIANT" != auto || -n "$existing_api" ]]; then
        die "NVENC indisponível. Confira a GPU, o driver e o NVIDIA Container Toolkit." "$rc"
      fi
      say "NVENC indisponível no contêiner. Usando CPU."
      selected=cpu
      select_compose cpu
    else
      printf '%s\n' "$nvenc_log" | redact_compose | tee -a "$log_file" >&2
      die "Falha ao executar a sonda NVIDIA no Docker (código $rc). Nenhum serviço foi iniciado." "$rc"
    fi
  fi
fi
say "Variante: $selected. Imagem: $image"
up_args=(-d --no-build --pull never --remove-orphans=false)
if [[ -n "$existing_api" ]]; then
  for service in postgres mediamtx web; do
    service_id="$(compose_probe ps -a -q "$service" 2>/dev/null)" || die "Não foi possível consultar o serviço $service."
    [[ -n "$service_id" ]] || die "O serviço $service falta na instalação existente. Recupere-o antes de reinstalar."
  done
  # Não baixe tags auxiliares nem recrie contêineres nesta reexecução.
  pull_images --policy missing api dist
  up_args+=(--no-recreate)
else
  pull_images
fi
expected_image_id="$(docker_probe image inspect --format '{{.Id}}' "$image" 2>/dev/null)" || die "Imagem selecionada indisponível após o download."
actual_revision="$(docker_probe image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image" 2>/dev/null)" || die "Não foi possível consultar a revisão da imagem."
[[ "$actual_revision" == "$source_revision" ]] || \
  die 'A imagem publicada não carrega os metadados exigidos para a revisão em deploy/images.env. Confira-a com scripts/verify-images.sh.'
say "Inicialização dos serviços (limite: ${START_TIMEOUT}s)..."
run_compose "$START_TIMEOUT" up "${up_args[@]}" || \
  die "Inicialização dos serviços falhou (código $?). Contêineres podem ter sido criados ou alterados. Preserve .env, banco e gravações." "$?"
say "Verificando a publicação da interface e a saúde dos serviços..."
# O Compose em modo detached não espera o dist copiar a UI nem a API ficar saudável.
deadline=$((SECONDS + HEALTH_TIMEOUT))
while (( SECONDS < deadline )); do
  dist_id="$(compose_probe ps -a -q dist)" || die "Timeout ao consultar o serviço dist."
  if [ -n "$dist_id" ]; then
    dist_state="$(docker_probe inspect --format '{{.State.Status}}' "$dist_id")" || die "Timeout ao consultar o serviço dist."
    if [ "$dist_state" = exited ]; then
      dist_exit="$(docker_probe inspect --format '{{.State.ExitCode}}' "$dist_id")" || die "Timeout ao consultar o serviço dist."
      [ "$dist_exit" = 0 ] || die "A publicação da interface (dist) terminou com código $dist_exit."
      [[ "$(docker_probe inspect --format '{{.Image}}' "$dist_id")" == "$expected_image_id" ]] || die "O serviço dist não publicou a interface da imagem selecionada."
      break
    fi
  fi
  sleep 1
done
[ "${dist_state:-}" = exited ] || die "A publicação da interface não terminou em ${HEALTH_TIMEOUT}s."
web_matches_image() {
  local index expected_index asset served_sha expected_sha
  local asset_pattern='src="(/assets/[A-Za-z0-9_.-]+\.js)"'
  index="$(curl -fsS --max-time 3 http://127.0.0.1:7102/)" || return 1
  expected_index="$(docker_probe exec "$api_id" cat /app/client/dist/index.html)" || return 1
  [[ "$index" == "$expected_index" && "$index" =~ $asset_pattern ]] || return 1
  asset="${BASH_REMATCH[1]}"
  expected_sha="$(docker_probe exec "$api_id" sha256sum "/app/client/dist$asset")" || return 1
  served_sha="$(curl -fsS --max-time 5 "http://127.0.0.1:7102$asset" | sha256sum)" || return 1
  [[ "${served_sha%% *}" == "${expected_sha%% *}" ]]
}
while (( SECONDS < deadline )); do
  api_id="$(compose_probe ps -a -q api)" || die "Timeout ao consultar o serviço api."
  web_id="$(compose_probe ps -a -q web)" || die "Timeout ao consultar o serviço web."
  if [ -n "$api_id" ] && [ -n "$web_id" ] \
    && [ "$(docker_probe inspect --format '{{.State.Health.Status}}' "$api_id")" = healthy ] \
    && [ "$(docker_probe inspect --format '{{.State.Status}}' "$web_id")" = running ] \
    && curl -fsS --max-time 3 -o /dev/null http://127.0.0.1:7101/api/v1/health; then
    [[ "$(docker_probe inspect --format '{{.Image}}' "$api_id")" == "$expected_image_id" ]] || die "A API não está executando a imagem selecionada."
    if web_matches_image; then
      check_media_mount_writable "$api_id" ||
        die 'A montagem de gravações não está ativa ou não é gravável pela API. Os serviços podem estar ativos; preserve .env e os dados, corrija o acesso e execute novamente.'
      say "Instalação validada: API saudável e interface da imagem selecionada acessível."
      say "Interface web: http://IP_DO_SERVIDOR:7102"
      say "Altere a senha inicial do administrador no primeiro acesso."
      exit 0
    fi
  fi
  sleep 1
done
compose_probe ps >&2 || true
die "Serviços não ficaram saudáveis ou a interface não corresponde à imagem em ${HEALTH_TIMEOUT}s. Confira o status e os logs em $INSTALL_DIR."
