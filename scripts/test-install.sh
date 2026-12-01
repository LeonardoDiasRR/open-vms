#!/usr/bin/env bash
# Testes isolados: nenhum Docker, sudo, clone remoto ou porta real e usado.
set -euo pipefail
SOURCE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH="${TMPDIR:-$HOME/.cache}"
mkdir -p "$SCRATCH"
ROOT="$(mktemp -d "$SCRATCH/openvms-install-test.XXXXXX")"
mkdir -p "$ROOT/bin"

# Proteção dos ancestrais e sudo real sem tocar no checkout fonte.
if [[ $EUID == 0 ]] || ! /usr/bin/sudo -n true; then
  echo 'Use tester não root com sudo NOPASSWD' >&2
  exit 1
fi
PROTECTED=$(/usr/bin/sudo mktemp -d /opt/openvms-test.XXXXXXXX)
/usr/bin/sudo chmod 755 "$PROTECTED"
trap '/usr/bin/sudo rm -rf -- "$PROTECTED"' EXIT
export PROTECTED

# Use os mesmos artefatos do checkout que o instalador recebe (sem source).
pin() { sed -n "s/^$1=//p" "$SOURCE_DIR/deploy/images.env"; }
CPU_IMAGE=$(pin OPENVMS_IMAGE_CPU)
GPU_IMAGE=$(pin OPENVMS_IMAGE_GPU)
IMAGE_SOURCE=$(pin OPENVMS_IMAGE_SOURCE)
IMAGE_PREVIEW=$(pin OPENVMS_IMAGE_PREVIEW)
[[ -n "$CPU_IMAGE" && -n "$GPU_IMAGE" && -n "$IMAGE_SOURCE" && "$IMAGE_PREVIEW" =~ ^[01]$ ]]
cat > "$ROOT/index.html" <<'HTML'
<!doctype html>
<html lang="pt-BR"><head>
  <script type="module" crossorigin src="/assets/index-fixture.js"></script>
</head><body><div id="root"></div></body></html>
HTML
printf 'console.log("fixture OpenVMS");\n' > "$ROOT/index.js"

cat > "$ROOT/bin/docker" <<'MOCK'
#!/usr/bin/env bash
record() { printf '%s\n' "$*" >> "$MOCK_CALLS"; }
original="$*"
unexpected() { record "unexpected docker $original"; exit 96; }
if [[ ${1:-} == --host ]]; then shift 2; fi
# O ID local da imagem não é o digest do manifesto no registro.
image_id() {
  local hash
  hash=$(printf 'config:%s' "$1" | sha256sum)
  printf 'sha256:%s\n' "${hash%% *}"
}
active="${MOCK_ACTIVE_PATH:-$OPENVMS_INSTALL_DIR/.mock-active-image}"
pulled="$MOCK_CALLS.pulled"
case "$1 $2" in
  'compose version')
    case ${COMPOSE_PLUGIN:-present} in
      broken) echo 'cannot execute Compose plugin' >&2; exit 1 ;;
      absent)
        if [[ ! -e $MOCK_STATE/compose ]]; then echo 'docker: unknown command: docker compose' >&2; exit 1; fi ;;
    esac
    echo 'Docker Compose version v2.39.4'; exit 0 ;;
  'context inspect') printf '%s\n' "${DOCKER_ENDPOINT:-unix:///var/run/docker.sock}"; exit 0 ;;
  'info '|'info --format'|'info -f')
    [[ ${DAEMON_DOWN:-0} == 0 ]] || exit 1
    [[ ( ${INSTALL_ENGINE:-0} == 0 && ${CLI_ONLY:-no} == no ) || -e $MOCK_STATE/docker-started ]] || exit 1
    [[ ! -e $MOCK_STATE/dead ]] || exit 1
    if [[ -e $MOCK_STATE/dead-once ]]; then rm -f "$MOCK_STATE/dead-once"; exit 1; fi
    if [[ ${3:-} == *'.Runtimes'* ]]; then
      count_file="$MOCK_STATE/runtime-query-count"
      count=$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))
      printf '%s' "$count" > "$count_file"
      record "runtime-query $count"
      case ${RUNTIME_QUERY_FAIL:-0} in
        1) exit 1 ;;
        second) (( count == 2 )) && exit 1 ;;
      esac
      if [[ ${RUNTIME_NVIDIA:-present} == present || -e $MOCK_STATE/runtime ]]; then echo 'runc nvidia'; else echo runc; fi
      exit 0
    fi
    printf '%s\n' "${DOCKER_PLATFORM:-linux/x86_64}"
    exit 0 ;;
esac
case "$1" in
  compose)
    shift
    files=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -f|--file) path="${2#"$PWD/"}"; files+=("${path#./}"); shift 2 ;;
        --progress|-p|--project-name|--env-file) shift 2 ;;
        *) break ;;
      esac
    done
    # Capture explicitamente a regressão ao rodar contra o instalador antigo.
    if [[ "$1" == build ]]; then record build; echo 'build proibido no instalador GHCR' >&2; exit 96; fi
    if [[ "$*" == 'config --quiet' && ${#files[@]} == 0 ]]; then
      record 'config legado'
      exit 0
    fi
    case "${OPENVMS_IMAGE:-}" in
      "$CPU_IMAGE") variant=cpu; expected_files='docker-compose.yml deploy/compose.ghcr.yml' ;;
      "$GPU_IMAGE") variant=gpu; expected_files='docker-compose.yml deploy/compose.ghcr.yml deploy/compose.nvidia.yml' ;;
      *) unexpected ;;
    esac
    [[ "${files[*]}" == "$expected_files" && "$PWD" == "$OPENVMS_INSTALL_DIR" ]] || unexpected
    printf '%s\n' "${files[@]}" > "$MOCK_STATE/compose-files"
    case "$1" in
      config)
        case "$2" in
          --quiet|-q)
            record "config $variant"
            if [[ "${CONFIG_FAIL:-0}" == 1 ]]; then echo 'unknown tag !reset' >&2; exit 15; fi ;;
          --environment)
            while IFS='=' read -r key value; do
              case "$key" in
                OVMS_MEDIA_PATH|OPENVMS_PG_PASSWORD|OPENVMS_PG_URL|COMPOSE_*)
                  if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then value=${value:1:${#value}-2}; fi
                  if [[ "$key" == OVMS_MEDIA_PATH && "${MEDIA_DRIFT:-0}" == 1 ]]; then value=/other/media; fi
                  printf '%s=%s\n' "$key" "$value" ;;
              esac
            done < .env
            preview=$(sed -n 's/^OPENVMS_PLAYBACK_PREVIEW=//p' .env)
            printf 'OPENVMS_PLAYBACK_PREVIEW=%s\n' "${OPENVMS_PLAYBACK_PREVIEW:-${preview:-$IMAGE_PREVIEW}}" ;;
          *) unexpected ;;
        esac ;;
      pull)
        case "$*" in
          'pull --policy missing api') record "pull $variant api" ;;
          'pull --policy missing api dist') record "pull $variant"; record 'app-images-only' ;;
          pull) record "pull $variant" ;;
          *) unexpected ;;
        esac
        grep -Fxq "config $variant" "$MOCK_CALLS" || unexpected
        if [[ "${GPU_TWO_PHASE_FAILURE:-0}" == 1 ]]; then
          if [[ "$*" == pull || ! -e "$MOCK_CALLS.retry" ]]; then
            touch "$MOCK_CALLS.retry"
            echo 'connection reset by peer' >&2
            exit 25
          fi
        fi
        if [[ "${SLOW_PULL:-0}" == 1 ]]; then sleep 5; fi
        if [[ "${LEAK_PULL:-0}" == 1 ]]; then
          while IFS= read -r entry; do
            case "$entry" in OPENVMS_PG_*=*) printf 'pull: %s\n' "${entry#*=}" ;; esac
          done < .env
        fi
        if [[ -n "${PULL_FAILURE:-}" ]]; then printf '%s\n' "$PULL_FAILURE" >&2; exit 25; fi
        if [[ "${TRANSIENT_PULL:-0}" == 1 && ! -e "$MOCK_CALLS.retry" ]]; then
          touch "$MOCK_CALLS.retry"
          if [[ -n "${FIRST_PULL_DELAY:-}" ]]; then sleep "$FIRST_PULL_DELAY"; fi
          printf 'Get https://ghcr.io/v2/: net/http: TLS handshake timeout\n' >&2
          exit 28
        fi
        if [[ -n "${RETRY_PULL_DELAY:-}" ]]; then sleep "$RETRY_PULL_DELAY"; fi
        printf '%s\n' "$OPENVMS_IMAGE" >> "$pulled"
        if [[ "$*" != 'pull --policy missing api' ]]; then printf '%s\n' "$OPENVMS_IMAGE" > "$pulled.all"; fi ;;
      up)
        record "up $variant"
        expected_up='up -d --no-build --pull never --remove-orphans=false'
        if [[ -s "$active" ]]; then expected_up+=' --no-recreate'; fi
        [[ "$*" == "$expected_up" ]] || unexpected
        grep -Fxq -- "$OPENVMS_IMAGE" "$pulled.all" || unexpected
        if [[ "${SLOW_UP:-0}" == 1 ]]; then sleep 5; fi
        if [[ "${UP_EXIT:-0}" != 0 ]]; then exit "$UP_EXIT"; fi
        printf '%s\n' "$OPENVMS_IMAGE" > "$active" ;;
      ps)
        case "${*: -1}" in
          dist)
            if [[ "${SLOW_PS:-0}" == 1 ]]; then sleep 12; fi
            [[ ! -s "$active" ]] || printf '%s\n' fake-dist ;;
          api|web|postgres|mediamtx)
            if [[ -s "$active" && "${*: -1}" != "${MISSING_SERVICE:-}" ]]; then printf 'fake-%s\n' "${*: -1}"; fi ;;
        esac ;;
      *) unexpected ;;
    esac ;;
  ps)
    [[ "$*" == 'ps -aq --filter name=^/ovms-(api|dist|pg|rtsp|web)$' ]] || unexpected
    if [[ -s "$active" || "${EXISTING_STACK:-0}" == 1 ]]; then printf 'existing-container\n'; fi ;;
  volume)
    [[ "$*" == 'volume ls -q --filter label=com.docker.compose.volume='* ]] || unexpected
    if [[ "${EXISTING_VOLUME:-0}" == 1 ]]; then printf 'existing-volume\n'; fi ;;
  run)
    record 'probe gpu'
    padded=" $* "
    for arg in '--rm' '--network none' '--gpus 1' '--pull never' '--entrypoint ffmpeg' "$GPU_IMAGE" '-f lavfi -i color=c=black:s=320x240:r=5' h264_nvenc; do
      [[ "$padded" == *" $arg "* ]] || unexpected
    done
    [[ "$padded" != *' -v '* && "$padded" != *' --volume '* && "$padded" != *' --volume='* && "$padded" != *' --mount '* && "$padded" != *' --mount='* ]] || unexpected
    grep -Fxq -- "$GPU_IMAGE" "$pulled" || unexpected
    if [[ -n "${PROBE_ERROR:-}" ]]; then printf '%s\n' "$PROBE_ERROR" >&2; fi
    exit "${PROBE_EXIT:-0}" ;;
  inspect|container)
    [[ -s "$active" ]] || unexpected
    case "${*: -1}" in
      fake-dist|fake-api|fake-web) ;;
      *) unexpected ;;
    esac
    case "$*" in
      *'{{json .Mounts}}'*)
        case ${MOUNT_STATE:-good} in missing) echo '[]'; exit 0 ;; esac
        source=$(python3 - "$OPENVMS_INSTALL_DIR" "$MOCK_STATE/compose-files" \
          "$OPENVMS_INSTALL_DIR/.env" <<'PY'
import os, re, sys

root, files_path, env_path = sys.argv[1:4]
DEST = '/mnt/archive/openvms'
env = {}
if os.path.isfile(env_path):
    with open(env_path, encoding='utf-8') as handle:
        for raw in handle:
            line = raw.strip()
            if not line or line.startswith('#') or '=' not in line:
                continue
            key, value = line.split('=', 1)
            key = key.strip()
            if key.startswith('export '):
                key = key[7:]
            value = value.strip()
            if len(value) > 1 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            env[key] = value

def expand(value):
    def braced(match):
        name, operator, default = match.groups()
        current = env.get(name)
        if operator is not None and operator.startswith('?') and (current is None or current == ''):
            raise ValueError('variavel obrigatoria ausente')
        if current is None:
            return value_default(default, '')
        if current == '' and default is not None:
            return value_default(default, '')
        return current

    def value_default(default, fallback):
        return fallback if default is None else default

    value = re.sub(r'\$\{([^}:]+)(?::([-?]{1,2})([^}]*))?\}', braced, value)
    return re.sub(r'\$([A-Za-z_][A-Za-z0-9_]*)', lambda m: env.get(m.group(1), ''), value)

def parse_file(path):
    with open(path, encoding='utf-8') as handle:
        lines = handle.read().splitlines()
    in_services = in_api = in_volumes = False
    services_indent = api_indent = volumes_indent = None
    entry = None
    found = []
    for raw in lines:
        if not raw.strip() or raw.lstrip().startswith('#'):
            continue
        indent = len(raw) - len(raw.lstrip(' '))
        text = raw.strip()
        if in_volumes and entry is not None and indent <= volumes_indent:
            found.append(entry)
            entry = None
        if in_volumes and indent <= volumes_indent:
            in_volumes = False
        if in_api and indent <= api_indent and not in_volumes:
            in_api = False
        if in_services and indent <= services_indent and not (in_api or in_volumes):
            in_services = False
        if indent == 0 and text == 'services:':
            in_services, services_indent = True, 0
            continue
        if in_services and not in_api and indent == services_indent + 2 and text == 'api:':
            in_api, api_indent = True, indent
            continue
        if in_api and not in_volumes and indent == api_indent + 2 and text == 'volumes:':
            in_volumes, volumes_indent = True, indent
            continue
        if in_volumes:
            if text.startswith('-'):
                if entry is not None:
                    found.append(entry)
                    entry = None
                item = text[1:].strip()
                if re.match(r'^[A-Za-z_][A-Za-z0-9_.-]*:(?:\s|$)', item):
                    key, value = item.split(':', 1)
                    entry = {key.strip(): expand(value.strip())}
                else:
                    found.append(expand(item))
            elif entry is not None and indent > volumes_indent and ':' in text:
                key, value = text.split(':', 1)
                entry[key.strip()] = expand(value.strip())
    if entry is not None:
        found.append(entry)
    return found

entries = []
if not os.path.isfile(files_path):
    raise ValueError('arquivos do Compose desconhecidos')
with open(files_path, encoding='utf-8') as handle:
    for rel in handle:
        rel = rel.strip()
        if rel:
            path = os.path.join(root, rel)
            if not os.path.isfile(path):
                raise ValueError('arquivo do Compose ausente')
            entries.extend(parse_file(path))

source = None
for item in entries:
    candidate = None
    if isinstance(item, str):
        parts = item.split(':', 2)
        if len(parts) >= 2 and parts[1] == DEST:
            candidate = parts[0]
    elif item.get('target', item.get('destination')) == DEST and item.get('type', 'bind') == 'bind':
        candidate = item.get('source', '')
        bind = item.get('bind')
        if isinstance(bind, dict) and 'source' in bind:
            candidate = bind['source']
    if candidate:
        source = candidate if candidate.startswith('/') else os.path.realpath(os.path.join(root, candidate))
if source is None:
    raise ValueError('bind do destino de gravacoes ausente')
print(source)
PY
) || unexpected
        [[ -n "$source" ]] || unexpected
        case ${MOUNT_STATE:-good} in wrong) source=$OPENVMS_INSTALL_DIR ;; esac
        printf 'media-mount %s\n' "$source" >> "$MOCK_CALLS"
        python3 -c '
import json, sys
print(json.dumps([{
    "Type": "bind", "Source": sys.argv[1], "Destination": "/mnt/archive/openvms",
    "RW": sys.argv[2] != "readonly"}]))
' "$source" "${MOUNT_STATE:-good}"
        ;;
      *'{{.Config.Image}}'*) cat "$active" ;;
      *'{{.Image}}'*)
        ref=$(< "$active")
        if [[ "${WRONG_API_IMAGE_ID:-0}" == 1 && "${*: -1}" == fake-api ]]; then
          echo 'sha256:outdated'
        else
          image_id "$ref"
        fi ;;
      *'{{.State.Health.Status}}'*) record health; echo "${API_HEALTH:-healthy}" ;;
      *'{{.State.ExitCode}}'*) echo "${DIST_EXIT:-0}" ;;
      *'{{.State.Status}}'*) [[ "${*: -1}" == fake-dist ]] && echo exited || echo running ;;
      *) unexpected ;;
    esac ;;
  image)
    [[ "$2" == inspect ]] || unexpected
    case "$*" in
      *'{{index .Config.Labels "org.opencontainers.image.revision"}}'*)
        printf '%s\n' "${IMAGE_REVISION:-$(sed -n 's/^OPENVMS_IMAGE_SOURCE=//p' "$OPENVMS_INSTALL_DIR/deploy/images.env")}" ;;
      *org.opencontainers.image.revision*) echo 'template parsing error: invalid revision label format' >&2; exit 64 ;;
      *'{{.Architecture}}'*) echo amd64 ;;
      *'{{.Os}}'*) echo linux ;;
      *'{{.Id}}'*) image_id "${*: -1}" ;;
      *) unexpected ;;
    esac ;;
  exec)
    case "$*" in
      'exec fake-api sh -c '*'.openvms-write.'*)
        [[ $2 == fake-api && $3 == sh && $4 == -c && $# == 5 ]] || unexpected
        record media-write
        [[ ${MOUNT_STATE:-good} != denied ]] ;;
      *' cat /app/client/dist/index.html') cat "$ROOT/index.html" ;;
      *' sha256sum /app/client/dist/assets/index-fixture.js') sha256sum "$ROOT/index.js" ;;
      *' cat /app/client/dist/assets/index-fixture.js') cat "$ROOT/index.js" ;;
      *' test -f /app/client/dist/assets/index-fixture.js') exit 0 ;;
      *) unexpected ;;
    esac ;;
  *) unexpected ;;
esac
MOCK
cat > "$ROOT/bin/git" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
args=("$@")
if [[ ${1:-} == -c && ${2:-} == safe.directory=* ]]; then shift 2; fi
if [[ $1 == clone ]]; then
  target=${*: -1}
  /usr/bin/git init -q "$target"
  mkdir -p "$target"/{deploy,conf,client,server}
  cp "$SOURCE_DIR/docker-compose.yml" "$target/"
  cp "$SOURCE_DIR/conf/config.yaml" "$target/conf/"
  cp "$SOURCE_DIR/deploy/"{images.env,compose.ghcr.yml,compose.nvidia.yml,mediamtx.yml,nginx.conf} "$target/deploy/"
  touch "$target/client/.fixture" "$target/server/.fixture"
  /usr/bin/git -C "$target" remote add origin https://github.com/LeonardoDiasRR/open-vms.git
  /usr/bin/git -C "$target" add .
  /usr/bin/git -C "$target" -c user.name=Test -c user.email=test@example.invalid commit -qm fixture
  revision=$(/usr/bin/git -C "$target" rev-parse HEAD)
  sed -i "s/^OPENVMS_IMAGE_SOURCE=.*/OPENVMS_IMAGE_SOURCE=$revision/" "$target/deploy/images.env"
elif [[ $1 == -C && $3 == diff && $4 == --quiet ]]; then
  if [[ $5 == HEAD ]]; then
    [[ ${DIRTY_DEPLOY:-0} != 1 ]] || exit 1
  else
    [[ ${CHECKOUT_DRIFT:-0} != 1 ]] || exit 1
  fi
  exec /usr/bin/git "${args[@]}"
elif [[ $1 == -C && $3 == remote && $4 == get-url && $5 == origin ]]; then
  exec /usr/bin/git "${args[@]}"
elif [[ $1 == config && ${2:-} == --file ]]; then
  printf 'git %s\n' "$*" >> "$MOCK_CALLS"
  exec /usr/bin/git "${args[@]}"
else
  printf 'unexpected git %s\n' "$*" >> "$MOCK_CALLS"
  exit 96
fi
MOCK
cat > "$ROOT/bin/sudo" <<'MOCK'
#!/usr/bin/env bash
[[ "${FAIL_SUDO:-0}" != 1 ]] || exit 42
[[ "$1" == -v ]] && exit 0
case "$1 ${*: -1}" in
  'git '*"$PROTECTED/"*)
    printf 'sudo git %s\n' "$2" >> "$MOCK_CALLS"
    exec /usr/bin/sudo -n env SOURCE_DIR="$SOURCE_DIR" MOCK_CALLS="$MOCK_CALLS" "$ROOT/bin/git" "${@:2}" ;;
  'chown '*"$PROTECTED/"*|'chmod '*"$PROTECTED/"*|'mkdir '*"$PROTECTED/"*|'mktemp '*"$PROTECTED/"*|\
  'tee '*"$PROTECTED/"*|'ln '*"$PROTECTED/"*|'rm '*"$PROTECTED/"*)
    printf 'sudo %s\n' "$*" >> "$MOCK_CALLS"
    exec /usr/bin/sudo -n "$@" ;;
esac
case "$1 ${*: -1}" in
  'install /etc/apt/sources.list.d/docker.list')
    printf 'repo %s\n' "$(cat "${@: -2:1}")" >> "$MOCK_CALLS"
    touch "$MOCK_STATE/docker-repo"; exit 0 ;;
  'mkdir /etc/apt/keyrings') printf 'mkdir %s\n' "$*" >> "$MOCK_CALLS"; exit 0 ;;
  'chmod /etc/apt/keyrings/docker.gpg') printf '%s\n' "$*" >> "$MOCK_CALLS"; exit 0 ;;
  'mkdir /etc/cdi') printf 'mkdir %s\n' "$*" >> "$MOCK_CALLS"; exit 0 ;;
  'chmod /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg') printf '%s\n' "$*" >> "$MOCK_CALLS"; exit 0 ;;
  'install /etc/apt/sources.list.d/nvidia-container-toolkit.list')
    grep -Fq 'signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg' "${@: -2:1}" || exit 96
    printf 'nvidia-repo\n' >> "$MOCK_CALLS"; exit 0 ;;
esac
case "$*" in
  # As instalações que executam dpkg ("install -y") devem chegar env-prefixed ao
  # lado privilegiado; o registro expõe a forma nua para a regressão falhar.
  # O dry-run legível dispensa env (dpkg não roda) e não é registrado aqui.
  'env DEBIAN_FRONTEND=noninteractive apt-get install '*|'apt-get install -y '*)
    printf 'sudo %s\n' "$*" >> "$MOCK_CALLS" ;;
esac
exec "$@"
MOCK
cat > "$ROOT/bin/ss" <<'MOCK'
#!/usr/bin/env bash
if [[ "${PORT_BUSY:-0}" == 1 ]]; then
  printf 'tcp LISTEN 0 128 0.0.0.0:%s 0.0.0.0:*\n' "${PORT_BUSY_VALUE:-7102}"
fi
MOCK
cat > "$ROOT/bin/nvidia-smi" <<'MOCK'
#!/usr/bin/env bash
printf 'nvidia-smi\n' >> "$MOCK_CALLS"
[[ "${NVIDIA_PRESENT:-0}" == 1 ]] || exit 1
printf 'GPU 0: Test NVIDIA GPU\n'
MOCK
cat > "$ROOT/bin/curl" <<'MOCK'
#!/usr/bin/env bash
out=/dev/stdout
while (($#)); do
  case "$1" in
    -o|--output) out="$2"; shift ;;
    http://*|https://*) url="$1" ;;
  esac
  shift
done
case "${url:-}" in
  https://download.docker.com/linux/*/dists/unsupported/Release)
    printf 'curl %s\n' "$url" >> "$MOCK_CALLS"
    printf 'curl: (22) The requested URL returned error: 404\n' >&2
    exit 22 ;;
  https://download.docker.com/linux/*/dists/*/Release|https://download.docker.com/linux/*/gpg)
    printf 'curl %s\n' "$url" >> "$MOCK_CALLS"
    printf 'fixture\n' > "$out" ;;
  http://127.0.0.1:7101/api/v1/health)
    printf 'http_health\n' >> "$MOCK_CALLS"
    [[ "${API_HTTP_FAIL:-0}" != 1 ]] ;;
  http://127.0.0.1:7102/)
    printf 'web\n' >> "$MOCK_CALLS"
    [[ "${WEB_FAIL:-0}" != 1 ]] && cat "$ROOT/index.html" > "$out" ;;
  http://127.0.0.1:7102/assets/index-fixture.js)
    printf 'asset\n' >> "$MOCK_CALLS"
    if [[ "${JS_SPA_FALLBACK:-0}" == 1 ]]; then cat "$ROOT/index.html" > "$out"; else cat "$ROOT/index.js" > "$out"; fi ;;
  https://nvidia.github.io/libnvidia-container/gpgkey)
    printf 'curl %s\n' "$url" >> "$MOCK_CALLS"
    echo key ;;
  https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list)
    printf 'curl %s\n' "$url" >> "$MOCK_CALLS"
    echo 'deb https://nvidia.github.io/libnvidia-container/stable/deb/$(ARCH) /' ;;
  *) printf 'unexpected curl %s\n' "${url:-}" >> "$MOCK_CALLS"; exit 96 ;;
esac
MOCK
cat > "$ROOT/bin/wget" <<'MOCK'
#!/usr/bin/env bash
printf 'wget %s\n' "$*" >> "$MOCK_CALLS"
case "$*" in
  '-q --spider --timeout=30 --tries=1 https://download.docker.com/linux/'*'/dists/'*'/Release') ;;
  *) printf 'unexpected wget %s\n' "$*" >> "$MOCK_CALLS"; exit 96 ;;
esac
MOCK
cat > "$ROOT/bin/apt-get" <<'MOCK'
#!/usr/bin/env bash
set -eu
printf 'apt-get %s\n' "$*" >> "$MOCK_CALLS"
case "$*" in
  update) ;;
  'install --dry-run docker-compose-plugin')
    printf 'Inst docker-compose-plugin (2.39.4 Docker:jammy [amd64])\n'
    if [[ ${APT_PLUGIN_UPGRADES_ENGINE:-0} == 1 ]]; then printf 'Inst docker-ce [28] (29 Docker:jammy [amd64])\n'; fi ;;
  'install -y ca-certificates curl gnupg') ;;
  'install -y ca-certificates curl')
    # curl é materializado também na falha injetada: o contrato sob teste é o
    # retorno da helper; o restante do fluxo (fallback CPU) segue operacional.
    ln -sf -- "$ROOT/bin/curl" "$MOCK_STATE/bin/curl"
    [[ ${APT_HTTP_TOOLS_FAIL:-0} == 0 ]] || exit 100 ;;
  'install --dry-run docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin')
    printf 'Inst docker-ce (29 Docker:jammy [amd64])\n'
    if [[ ${APT_ENGINE_PLAN_REMOVES:-0} == 1 ]]; then printf 'Remv containerd [1.6.1-0ubuntu1] []\n'; fi ;;
  'install -y --no-remove docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin')
    touch "$MOCK_STATE/docker-ce" "$MOCK_STATE/compose"
    ln -sf -- "$ROOT/bin/docker" "$MOCK_STATE/bin/docker" ;;
  'install -y --no-remove docker-compose-plugin') touch "$MOCK_STATE/compose" ;;
  'install -y gnupg') touch "$MOCK_STATE/gpg" ;;
  'install -y nvidia-container-toolkit')
    [[ ${NVIDIA_APT_FAIL:-0} == 0 ]] || exit 100
    touch "$MOCK_STATE/toolkit" ;;
  *) printf 'unexpected apt-get %s\n' "$*" >> "$MOCK_CALLS"; exit 96 ;;
esac
MOCK
cat > "$ROOT/bin/dpkg" <<'MOCK'
#!/usr/bin/env bash
printf 'dpkg %s\n' "$*" >> "$MOCK_CALLS"
case "$*" in
  '-s docker-ce')
    [[ ${DPKG_ENGINE:-known} == known || -e $MOCK_STATE/docker-ce ]] || exit 1 ;;
  '-s docker-ce-cli')
    [[ ${CLI_ONLY:-no} == official || ${DPKG_ENGINE:-known} == known || -e $MOCK_STATE/docker-ce ]] || exit 1 ;;
  '-s docker.io') [[ ${DPKG_ENGINE:-known} == foreign ]] || exit 1 ;;
  '-s docker-compose-plugin') [[ -e $MOCK_STATE/compose ]] || exit 1 ;;
  '-S '*|'--search '*)
    # Com CLI sombreada no PATH, o binário efetivo não é atribuível ao pacote.
    [[ ${CLI_SHADOW:-0} == 1 ]] && exit 1
    printf 'docker-ce-cli: /usr/bin/docker\n' ;;
  *) exit 1 ;;
esac
printf 'Status: install ok installed\n'
MOCK
cat > "$ROOT/bin/apt-cache" <<'MOCK'
#!/usr/bin/env bash
printf 'apt-cache %s\n' "$*" >> "$MOCK_CALLS"
# Apenas as consultas esperadas; qualquer outra invocação falha como nos mocks docker/curl.
case "$*" in
  'policy docker-ce'|'policy docker-ce-cli'|'policy containerd.io'|'policy docker-buildx-plugin'|'policy docker-compose-plugin') ;;
  *) printf 'unexpected apt-cache %s\n' "$*" >> "$MOCK_CALLS"; exit 96 ;;
esac
if [[ ${DPKG_ENGINE:-known} == absent && ! -e $MOCK_STATE/docker-repo &&
      ! ( $2 == docker-ce-cli && ${CLI_ONLY:-no} == official ) ]]; then
  printf '  Installed: (none)\n  Candidate: (none)\n'
else
  origin=https://download.docker.com/linux/ubuntu
  suite=jammy
  if [[ ${OPENVMS_TEST_OS_RELEASE:-} == "$ROOT/debian" ]]; then
    origin=https://download.docker.com/linux/debian
    suite=bookworm
  fi
  if [[ ${APT_FOREIGN:-0} == 1 ]]; then origin=https://example.invalid/deb; fi
  if [[ -n ${APT_FOREIGN_PKG:-} && $2 == "${APT_FOREIGN_PKG:-}" ]]; then origin=https://example.invalid/deb; fi
  version=2.39.4
  installed='(none)'
  if [[ $2 != docker-compose-plugin ]]; then
    version=29
    if [[ ${DPKG_ENGINE:-known} == known || ( $2 == docker-ce-cli && ${CLI_ONLY:-no} == official ) ]]; then installed=$version; fi
  fi
  printf '  Installed: %s\n  Candidate: %s\n  Version table:\n *** %s 500\n        500 %s %s/stable amd64 Packages\n' \
    "$installed" "$version" "$version" "$origin" "$suite"
fi
MOCK
cat > "$ROOT/bin/uname" <<'MOCK'
#!/usr/bin/env bash
if [[ $* == -m && ${UNSUPPORTED_ARCH:-0} == 1 ]]; then echo aarch64; else exec /usr/bin/uname "$@"; fi
MOCK
cat > "$ROOT/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$MOCK_CALLS"
case "$*" in
  'show --property=Version --value') printf '255\n' ;;
  'show docker.service --property=LoadState --value')
    [[ ${LOAD_QUERY:-ok} == fail ]] && exit 1
    if [[ ${DPKG_ENGINE:-known} == absent && ! -e $MOCK_STATE/docker-ce ]]; then echo not-found; else echo loaded; fi ;;
  'enable --now docker.service') touch "$MOCK_STATE/docker-started" ;;
  'is-active --quiet docker.service') [[ ${DAEMON_DOWN:-0} == 0 ]] ;;
  'restart docker.service')
    [[ -e $MOCK_STATE/runtime-configured ]] || exit 96
    touch "$MOCK_STATE/runtime"
    case ${DIES_ON_RESTART:-0} in
      1) touch "$MOCK_STATE/dead" ;;
      2) touch "$MOCK_STATE/dead-once" ;;
    esac ;;
  'show nvidia-cdi-refresh.service --property=LoadState --value')
    if [[ ${CDI_SERVICE:-none} == none ]]; then echo not-found; else echo loaded; fi ;;
  'is-active --quiet nvidia-cdi-refresh.service') [[ ${CDI_SERVICE:-none} == active ]] ;;
  'start nvidia-cdi-refresh.service'|'restart nvidia-cdi-refresh.service') touch "$MOCK_STATE/cdi" ;;
  # Fail-fechado: toda forma não modelada (ex.: flags antes do subcomando) é falha do caso.
  *) printf 'unexpected systemctl %s\n' "$*" >> "$MOCK_CALLS"; exit 96 ;;
esac
MOCK
cat > "$ROOT/bin/gpg" <<'MOCK'
#!/usr/bin/env bash
if [[ ${1:-} == --version ]]; then
  [[ ${GPG:-present} == present || -e $MOCK_STATE/gpg ]]
  exit
fi
cat >/dev/null
printf 'gpg %s\n' "$*" >> "$MOCK_CALLS"
MOCK
printf 'ID=ubuntu\nVERSION_CODENAME=jammy\n' > "$ROOT/ubuntu"
printf 'ID=alpine\nVERSION_CODENAME=edge\n' > "$ROOT/alpine"
printf 'ID=debian\nVERSION_CODENAME=bookworm\n' > "$ROOT/debian"
printf 'ID=ubuntu\nVERSION_CODENAME=unsupported\n' > "$ROOT/unsupported"
cat > "$ROOT/bin/nvidia-ctk" <<'MOCK'
#!/usr/bin/env bash
printf 'nvidia-ctk %s\n' "$*" >> "$MOCK_CALLS"
if [[ ${TOOLKIT:-present} == absent && ! -e $MOCK_STATE/toolkit ]]; then exit 127; fi
case "$*" in
  --version) echo 'nvidia-ctk 1.18.0' ;;
  'runtime configure --runtime=docker') touch "$MOCK_STATE/runtime-configured" ;;
  'cdi list')
    if [[ -e $MOCK_STATE/cdi ]]; then echo 'nvidia.com/gpu=0'; exit 0; fi
    case ${CDI_STATE:-good} in
      good) echo 'nvidia.com/gpu=0' ;;
      header) echo 'Dispositivos disponíveis:' ;;
      foreign) echo 'example.com/gpu=0' ;;
    esac ;;
  'cdi generate --output=/etc/cdi/nvidia.yaml')
    [[ ${CDI_REPAIR_FAIL:-0} == 0 ]] || exit 1
    touch "$MOCK_STATE/cdi" ;;
  *) exit 96 ;;
esac
MOCK
cat > "$ROOT/bin/nvidia-container-cli" <<'MOCK'
#!/usr/bin/env bash
printf 'nvidia-container-cli %s\n' "$*" >> "$MOCK_CALLS"
[[ $* == --version && ( ${TOOLKIT:-present} == present || -e $MOCK_STATE/toolkit ) ]] || exit 127
echo 'nvidia-container-cli 1.18.0'
MOCK
cat > "$ROOT/bin/df" <<'MOCK'
#!/usr/bin/env bash
path=${*: -1}
[[ $1 == -B1 && $2 == --output=avail && -d "$path" ]] || exit 96
printf 'df %s\n' "$path" >> "$MOCK_CALLS"
printf 'Avail\n %s\n' "${DF_BYTES:-100000000000}"
MOCK
chmod +x "$ROOT/bin/"*
export ROOT SOURCE_DIR CPU_IMAGE GPU_IMAGE IMAGE_SOURCE IMAGE_PREVIEW

failures=0
assert() {
  local name="$1"; shift
  if "$@"; then
    printf 'PASS %s\n' "$name"
  else
    printf 'FAIL %s\n' "$name"; failures=$((failures + 1))
  fi
}
assert_absent() {
  local result=0
  grep -Eq -- "$1" "$2" || result=$?
  [[ $result == 1 ]]
}
calls_are() {
  local name="$1" pattern="$2" expected="$3" actual
  actual=$(grep -E "$pattern" "$ROOT/$name/calls" || true)
  if [[ "$actual" != "$expected" ]]; then
    printf '  %s: chamadas esperadas [%s]; observadas [%s]\n' "$name" "$expected" "$actual"
    return 1
  fi
}
run() {
  local name="$1" expected="$2" reason="$3" install="$ROOT/$1/app" rc=0
  shift 3
  mkdir -p "$(dirname "$install")"
  : > "$ROOT/$name/calls"
  (
    unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_PROFILES COMPOSE_REMOVE_ORPHANS COMPOSE_ENV_FILES COMPOSE_DISABLE_ENV_FILE \
      DOCKER_CONTEXT DOCKER_HOST DOCKER_DEFAULT_PLATFORM OPENVMS_REF OPENVMS_VARIANT OPENVMS_IMAGE OVMS_MEDIA_PATH \
      OPENVMS_PLAYBACK_PREVIEW OPENVMS_RTSP_PORT OPENVMS_PG_URL OPENVMS_PG_PASSWORD
    export PATH="$ROOT/bin:$PATH" OPENVMS_INSTALL_DIR="$install" OPENVMS_MEDIA_DIR="$install/archive"
    export OPENVMS_PULL_TIMEOUT=2 OPENVMS_HEALTH_TIMEOUT=2 OPENVMS_START_TIMEOUT=2
    export XDG_STATE_HOME="$ROOT/$name/state" MOCK_CALLS="$ROOT/$name/calls"
    export MOCK_STATE="$ROOT/$name/mock-state" OPENVMS_TEST_OS_RELEASE="$ROOT/ubuntu"
    export OPENVMS_TEST_DOCKER_SOCKET="$ROOT/$name/docker.sock"
    mkdir -p "$MOCK_STATE/bin"
    for setting in "$@"; do
      if [[ $setting == SOCKET_EVIDENCE=1 ]]; then touch "$OPENVMS_TEST_DOCKER_SOCKET"; fi
      if [[ $setting == REPO_PRESENT=1 ]]; then touch "$MOCK_STATE/docker-repo"; fi
    done
    export OPENVMS_TEST_NVIDIA_DRIVER="$MOCK_STATE/driver"
    for setting in "$@"; do
      if [[ $setting == NVIDIA_PRESENT=1 ]]; then touch "$OPENVMS_TEST_NVIDIA_DRIVER"; fi
      if [[ $setting == DRIVER_KERNEL_MISSING=1 ]]; then rm -f "$OPENVMS_TEST_NVIDIA_DRIVER"; fi
    done
    for setting in "$@"; do
      [[ $setting == INSTALL_ENGINE=1 || $setting == CLI_ONLY=* || $setting == CLI_SHADOW=1 || $setting == NO_SUDO=1 ]] || continue
      # PATH sem o comando omitido inclusive quando o runner o tem instalado.
      for directory in "$ROOT/bin" /usr/bin /bin; do
        for executable in "$directory/"*; do
          [[ -x $executable && ! -d $executable ]] || continue
          case "$setting:${executable##*/}" in INSTALL_ENGINE=1:docker|INSTALL_ENGINE=1:dockerd|CLI_ONLY=*:dockerd|CLI_SHADOW=1:dockerd|NO_SUDO=1:sudo) continue ;; esac
          ln -s -- "$executable" "$MOCK_STATE/bin/${executable##*/}" 2>/dev/null || true
        done
      done
      if [[ $setting == CLI_SHADOW=1 ]]; then
        # Divergência PATH×pacote: "docker" wrapper próprio no PATH; o mock dpkg -S
        # (knob CLI_SHADOW) não o atribui a docker-ce-cli. ln -s não sobrescreve.
        rm -f -- "$MOCK_STATE/bin/docker"
        printf '#!/usr/bin/env bash\nexec "%s/bin/docker" "$@"\n' "$ROOT" > "$MOCK_STATE/bin/docker"
        chmod +x "$MOCK_STATE/bin/docker"
      fi
      export PATH="$MOCK_STATE/bin"
    done
    engine_path=0
    for setting in "$@"; do
      case $setting in
        INSTALL_ENGINE=1|CLI_ONLY=*|CLI_SHADOW=1|NO_SUDO=1) engine_path=1 ;;
      esac
    done
    for setting in "$@"; do
      [[ $setting == NO_CURL=1 ]] || continue
      if (( engine_path )); then
        # PATH já é MOCK_STATE/bin (regras acima): só remove o curl simulado.
        rm -f -- "$MOCK_STATE/bin/curl"
      else
        # PATH sem curl para casos comuns: reconstrói sem o mock, mantendo docker.
        for directory in "$ROOT/bin" /usr/bin /bin; do
          for executable in "$directory/"*; do
            [[ -x $executable && ! -d $executable ]] || continue
            if [[ ${executable##*/} == curl ]]; then continue; fi
            ln -s -- "$executable" "$MOCK_STATE/bin/${executable##*/}" 2>/dev/null || true
          done
        done
        export PATH="$MOCK_STATE/bin"
      fi
    done
    env "$@" setsid -w bash "$SOURCE_DIR/install.sh" </dev/null
  ) > "$ROOT/$name.log" 2>&1 || rc=$?
  case_result "$name" "$expected" "$reason" "$rc"
}
case_result() {
  local name=$1 expected=$2 reason=$3 rc=$4
  if [[ $expected == failure ]]; then reason="^Erro:.*($reason)"; fi
  if [[ $expected == success && $rc != 0 || $expected == failure && $rc == 0 ]] \
    || ! grep -Eiq "$reason" "$ROOT/$name.log" || grep -Eq '^(build$|unexpected )' "$ROOT/$name/calls"; then
    printf 'FAIL %s (exit %s; expected %s; see %s/%s.log)\n' "$name" "$rc" "$reason" "$ROOT" "$name"
    failures=$((failures + 1))
  else
    printf 'PASS %s (exit %s)\n' "$name" "$rc"
  fi
}
run_prompt() {
  local name=$1 expected=$2 reason=$3 cwd=$4 prompt_count=$5 rc=0
  shift 5
  mkdir -p "$ROOT/$name/mock-state"
  : > "$ROOT/$name/calls"
  (
    cd -- "$cwd"
    env -i HOME="$HOME" PATH="$ROOT/bin:/usr/bin:/bin" ROOT="$ROOT" SOURCE_DIR="$SOURCE_DIR" \
      CPU_IMAGE="$CPU_IMAGE" GPU_IMAGE="$GPU_IMAGE" IMAGE_PREVIEW="$IMAGE_PREVIEW" IMAGE_SOURCE="$IMAGE_SOURCE" \
      OPENVMS_INSTALL_DIR="$ROOT/$name/app" XDG_STATE_HOME="$ROOT/$name/state" \
      MOCK_STATE="$ROOT/$name/mock-state" MOCK_CALLS="$ROOT/$name/calls" \
      OPENVMS_VARIANT=cpu OPENVMS_PULL_TIMEOUT=3 OPENVMS_HEALTH_TIMEOUT=3 OPENVMS_START_TIMEOUT=3 \
      "$@" python3 - "$ROOT/$name/answers" "$prompt_count" <<'PY'
import os, pathlib, select, subprocess, sys, time
answers = pathlib.Path(sys.argv[1])
count = int(sys.argv[2])
rows = answers.read_bytes().splitlines() if answers.exists() else []
assert len(rows) == count
command = """bash -o pipefail -c 'cat -- "$SOURCE_DIR/install.sh" | bash'"""
p = subprocess.Popen(['setsid', '-w', 'script', '-qec', command, '/dev/null'],
                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
token = 'Diretório de gravações [padrão:'.encode()
pending = b''
seen = 0
deadline = time.monotonic() + 30
try:
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([p.stdout], [], [], remaining)[0]:
            raise RuntimeError('timeout no PTY')
        chunk = os.read(p.stdout.fileno(), 4096)
        if not chunk:
            break
        sys.stdout.buffer.write(chunk)
        sys.stdout.buffer.flush()
        pending += chunk
        while token in pending:
            _, pending = pending.split(token, 1)
            if seen >= count:
                raise RuntimeError('prompt inesperado')
            env = pathlib.Path(os.environ['OPENVMS_INSTALL_DIR']) / '.env'
            if os.path.lexists(env):
                raise RuntimeError('.env publicado antes do último prompt')
            answer = rows[seen]
            p.stdin.write(b'\x04' if answer == b'<EOF>' else answer + b'\n')
            p.stdin.flush()
            seen += 1
        pending = pending[-len(token):]
    rc = p.wait(timeout=5)
    if count != seen:
        raise RuntimeError(f'esperava {count} prompts, recebi {seen}')
except (OSError, RuntimeError, subprocess.TimeoutExpired) as e:
    print(f'Falha no harness: {e}', file=sys.stderr)
    p.kill()
    p.wait()
    sys.exit(200)
sys.exit(rc)
PY
  ) > "$ROOT/$name.log" 2>&1 || rc=$?
  assert "${name}_pty_protocol" test "$rc" != 200
  case_result "$name" "$expected" "$reason" "$rc"
}
fixture() { "$ROOT/bin/git" clone "$ROOT/$1/app"; }

run fresh_without_sudo success 'Instalação validada' FAIL_SUDO=1
assert fresh_order calls_are fresh_without_sudo '^(config |pull |up |health|http_health|web|asset)' \
  $'config cpu\npull cpu\nup cpu\nhealth\nhttp_health\nweb\nasset'
assert no_driver_skips_container_probe calls_are fresh_without_sudo '^(nvidia-smi|probe )' 'nvidia-smi'
run cpu_without_probe success 'Instalação validada' OPENVMS_VARIANT=cpu NVIDIA_PRESENT=1 DOCKER_PLATFORM=linux/amd64
assert cpu_skips_gpu calls_are cpu_without_probe '^(nvidia-smi|probe |pull |up )' $'pull cpu\nup cpu'
run auto_gpu success 'Instalação validada' NVIDIA_PRESENT=1
assert auto_gpu_order calls_are auto_gpu '^(nvidia-smi|pull |probe |up )' $'nvidia-smi\npull gpu api\nprobe gpu\npull gpu\nup gpu'
run explicit_gpu success 'Instalação validada' OPENVMS_VARIANT=gpu NVIDIA_PRESENT=1
assert explicit_gpu_checks_driver calls_are explicit_gpu '^(nvidia-smi|pull |probe |up )' $'nvidia-smi\npull gpu api\nprobe gpu\npull gpu\nup gpu'
capability_error='NVENC|NVIDIA Container Toolkit|driver NVIDIA'
cdi_error='docker: failed to discover GPU vendor from CDI: no known GPU vendor found'
run auto_cdi success 'Instalação validada' NVIDIA_PRESENT=1 PROBE_EXIT=125 PROBE_ERROR="$cdi_error"
assert auto_cdi_order calls_are auto_cdi '^(pull |probe |up )' $'pull gpu api\nprobe gpu\npull cpu\nup cpu'
run explicit_cdi failure "$capability_error" OPENVMS_VARIANT=gpu NVIDIA_PRESENT=1 PROBE_EXIT=125 PROBE_ERROR="$cdi_error"
assert explicit_cdi_order calls_are explicit_cdi '^(pull |probe |up )' $'pull gpu api\nprobe gpu'
run auto_fallback success 'Instalação validada' NVIDIA_PRESENT=1 PROBE_EXIT=1 PROBE_ERROR='Cannot load libnvidia-encode.so.1'
assert fallback_uses_cpu calls_are auto_fallback '^(pull |probe |up )' $'pull gpu api\nprobe gpu\npull cpu\nup cpu'
assert fallback_has_diagnostic grep -Eiq 'sonda|NVENC|GPU.*CPU' "$ROOT/auto_fallback.log"
run auto_missing_toolkit success 'Instalação validada' NVIDIA_PRESENT=1 PROBE_EXIT=125 \
  PROBE_ERROR='could not select device driver "" with capabilities: [[gpu]]'
assert missing_toolkit_uses_cpu calls_are auto_missing_toolkit '^(pull |probe |up )' $'pull gpu api\nprobe gpu\npull cpu\nup cpu'
run gpu_unavailable failure "$capability_error" OPENVMS_VARIANT=gpu NVIDIA_PRESENT=1 PROBE_EXIT=1 PROBE_ERROR='No NVENC capable devices found'
assert explicit_gpu_never_falls_back calls_are gpu_unavailable '^(pull |probe |up )' $'pull gpu api\nprobe gpu'
run gpu_daemon_error failure 'daemon|infraestrutura|125' NVIDIA_PRESENT=1 PROBE_EXIT=125 \
  PROBE_ERROR='Error response from daemon: open /var/lib/docker/overlay2: input/output error'
assert daemon_error_never_falls_back calls_are gpu_daemon_error '^(pull |probe |up )' $'pull gpu api\nprobe gpu'
run gpu_probe_timeout failure 'timeout|tempo|limite|124' NVIDIA_PRESENT=1 PROBE_EXIT=124
assert probe_timeout_never_falls_back calls_are gpu_probe_timeout '^(pull |probe |up )' $'pull gpu api\nprobe gpu'
run gpu_probe_error failure 'Falha ao executar a sonda NVIDIA' NVIDIA_PRESENT=1 PROBE_EXIT=1 PROBE_ERROR='No such filter: color'
assert generic_probe_failure_never_falls_back calls_are gpu_probe_error '^(pull |probe |up )' $'pull gpu api\nprobe gpu'
run gpu_global_retry failure 'Download das imagens.*código 25' NVIDIA_PRESENT=1 GPU_TWO_PHASE_FAILURE=1 OPENVMS_PULL_TIMEOUT=8
assert gpu_retry_shared calls_are gpu_global_retry '^(pull |probe |up )' $'pull gpu api\npull gpu api\nprobe gpu\npull gpu'
run unsupported_arch failure 'linux/arm64|plataforma|arquitetura' DOCKER_PLATFORM=linux/arm64
assert unsupported_arch_no_pull_or_up calls_are unsupported_arch '^(pull |up )' ''
run remote_daemon failure 'contexto Docker local' DOCKER_ENDPOINT=ssh://mock.invalid
assert remote_daemon_no_pull_or_up calls_are remote_daemon '^(pull |up )' ''
run invalid_variant failure 'OPENVMS_VARIANT' OPENVMS_VARIANT=tpu
assert invalid_variant_no_pull_or_up calls_are invalid_variant '^(pull |up )' ''
run engine_ubuntu success 'Instalação validada' INSTALL_ENGINE=1 DPKG_ENGINE=absent
assert ubuntu_only grep -Eq '^repo .*https://download.docker.com/linux/ubuntu jammy stable$' "$ROOT/engine_ubuntu/calls"
assert docker_keyring_readable calls_are engine_ubuntu \
  '^((chmod .*keyring|systemctl (enable|disable|restart|start|stop|mask|unmask)))' \
  $'chmod 0644 /etc/apt/keyrings/docker.gpg\nsystemctl enable --now docker.service'
assert never_debian assert_absent '/linux/debian' "$ROOT/engine_ubuntu/calls"
assert engine_mutations calls_are engine_ubuntu '^(apt-get |systemctl (enable|disable|restart|start|stop|mask|unmask))' \
  $'apt-get update\napt-get install -y ca-certificates curl gnupg\napt-get update\napt-get install --dry-run docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin\napt-get install -y --no-remove docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin\nsystemctl enable --now docker.service'
# O sudo env_reset descarta o export global: cada instalação que roda dpkg deve
# carregar DEBIAN_FRONTEND no lado privilegiado (forma env-prefixed registrada).
assert ca_install_privileged_env grep -Fxq \
  'sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl gnupg' "$ROOT/engine_ubuntu/calls"
assert engine_apply_privileged_env grep -Fxq \
  'sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin' "$ROOT/engine_ubuntu/calls"
# Repositório oficial já cadastrado sem curl: o bootstrap ainda precisa instalar
# curl + ca-certificates (env-prefixed) antes de usá-lo, sem recadastrar a fonte.
run engine_repo_present_no_curl success 'Instalação validada' INSTALL_ENGINE=1 DPKG_ENGINE=absent REPO_PRESENT=1 NO_CURL=1
assert repo_present_no_registration assert_absent '^(repo |gpg |(mkdir|chmod) .*keyring)' "$ROOT/engine_repo_present_no_curl/calls"
assert repo_present_prereq_privileged_env grep -Fxq \
  'sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl' "$ROOT/engine_repo_present_no_curl/calls"
assert repo_present_mutations calls_are engine_repo_present_no_curl '^(apt-get |systemctl (enable|disable|restart|start|stop|mask|unmask))' \
  $'apt-get update\napt-get install -y ca-certificates curl\napt-get install --dry-run docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin\napt-get install -y --no-remove docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin\nsystemctl enable --now docker.service'
# Candidato estrangeiro sem curl: a validação dos cinco candidatos é read-only e
# rejeita antes de qualquer instalação (o pré-requisito só vem depois dela).
run engine_repo_present_foreign_no_curl failure 'Docker CE|distribuição' \
  INSTALL_ENGINE=1 DPKG_ENGINE=absent REPO_PRESENT=1 NO_CURL=1 APT_FOREIGN_PKG=containerd.io
assert repo_present_foreign_no_curl_no_mutation \
  assert_absent '^(repo |gpg |(mkdir|chmod) .*keyring|apt-get|systemctl (enable|disable|restart|start|stop|mask|unmask))' "$ROOT/engine_repo_present_foreign_no_curl/calls"
run engine_distro failure 'Debian|Ubuntu' INSTALL_ENGINE=1 DPKG_ENGINE=absent OPENVMS_TEST_OS_RELEASE="$ROOT/alpine"
run engine_unsupported_codename failure 'Docker CE|distribuição' INSTALL_ENGINE=1 DPKG_ENGINE=absent OPENVMS_TEST_OS_RELEASE="$ROOT/unsupported"
assert unsupported_release_checked grep -Fxq 'curl https://download.docker.com/linux/ubuntu/dists/unsupported/Release' "$ROOT/engine_unsupported_codename/calls"
assert unsupported_no_bootstrap assert_absent '^(repo |gpg |(mkdir|chmod) .*keyring|apt-get|systemctl (enable|disable|restart|start|stop|mask|unmask))' "$ROOT/engine_unsupported_codename/calls"
run engine_debian success 'Instalação validada' INSTALL_ENGINE=1 DPKG_ENGINE=absent OPENVMS_TEST_OS_RELEASE="$ROOT/debian"
assert debian_repo grep -Eq '^repo .*https://download.docker.com/linux/debian bookworm stable$' "$ROOT/engine_debian/calls"
run engine_unsupported_arch failure 'x86_64' INSTALL_ENGINE=1 DPKG_ENGINE=absent UNSUPPORTED_ARCH=1
run engine_no_sudo failure 'sudo|privilégio' INSTALL_ENGINE=1 DPKG_ENGINE=absent FAIL_SUDO=1
run engine_remote failure 'socket Unix' INSTALL_ENGINE=1 DPKG_ENGINE=absent DOCKER_HOST=tcp://example.invalid:2376
run cli_missing_engine_installed failure '[Rr]epar' INSTALL_ENGINE=1 DPKG_ENGINE=known
run cli_missing_socket_exists failure '[Rr]epar' INSTALL_ENGINE=1 DPKG_ENGINE=absent SOCKET_EVIDENCE=1
run cli_oficial_sem_engine success 'Instalação validada' CLI_ONLY=official DPKG_ENGINE=absent
assert official_cli_bootstrap calls_are cli_oficial_sem_engine '^(apt-get |systemctl (enable|disable|restart|start|stop|mask|unmask))' \
  $'apt-get update\napt-get install -y ca-certificates curl gnupg\napt-get update\napt-get install --dry-run docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin\napt-get install -y --no-remove docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin\nsystemctl enable --now docker.service'
# Cada candidato do conjunto precisa ser oficial: um containerd.io de terceiro
# (origem estranha ao download.docker.com) aborta antes de qualquer mutação do apt.
run engine_foreign_candidate failure 'Docker CE|distribuição' INSTALL_ENGINE=1 DPKG_ENGINE=absent REPO_PRESENT=1 APT_FOREIGN_PKG=containerd.io
assert engine_foreign_candidate_no_mutation \
  assert_absent '^(repo |gpg |(mkdir|chmod) .*keyring|apt-get|systemctl (enable|disable|restart|start|stop|mask|unmask))' "$ROOT/engine_foreign_candidate/calls"
# O plano do apt não pode remover pacotes do host (ex.: containerd de distro em nós Kubernetes);
# o dry-run roda e a instalação real é recusada (sequência exata: sem "install -y").
run engine_plan_removes failure 'Docker CE|distribuição' INSTALL_ENGINE=1 DPKG_ENGINE=absent APT_ENGINE_PLAN_REMOVES=1
assert engine_plan_removes_abort calls_are engine_plan_removes '^(apt-get |systemctl (enable|disable|restart|start|stop|mask|unmask))' \
  $'apt-get update\napt-get install -y ca-certificates curl gnupg\napt-get update\napt-get install --dry-run docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin'
run cli_desconhecida_sem_engine failure 'CLI Docker.*origem.*manualmente' CLI_ONLY=foreign DPKG_ENGINE=absent
assert foreign_cli_no_bootstrap assert_absent '^(repo |gpg |(mkdir|chmod) .*keyring|apt-get|systemctl (enable|disable|restart|start|stop|mask|unmask))' "$ROOT/cli_desconhecida_sem_engine/calls"
# Pacote oficial instalado, mas o "docker" no PATH é de terceiro (divergência PATH×dpkg).
run cli_sombreada_sem_engine failure 'CLI Docker.*origem.*manualmente' CLI_ONLY=official CLI_SHADOW=1 DPKG_ENGINE=absent
assert shadow_cli_no_bootstrap assert_absent '^(repo |gpg |(mkdir|chmod) .*keyring|apt-get|systemctl (enable|disable|restart|start|stop|mask|unmask))' "$ROOT/cli_sombreada_sem_engine/calls"
run engine_evidence_inconclusive failure 'determinar|Repare' INSTALL_ENGINE=1 DPKG_ENGINE=absent LOAD_QUERY=fail
assert inconclusive_no_mutations assert_absent '^(repo |gpg |(mkdir|chmod) .*keyring|apt-get|systemctl (enable|disable|restart|start|stop|mask|unmask))' "$ROOT/engine_evidence_inconclusive/calls"
run existing_dead failure '[Rr]epar|daemon' DAEMON_DOWN=1
run plugin_only success 'Instalação validada' COMPOSE_PLUGIN=absent
assert plugin_only_mutations calls_are plugin_only \
  '^(repo |gpg |(mkdir|chmod) .*keyring|apt-get |systemctl (enable|disable|restart|start|stop|mask|unmask))' \
  $'apt-get install --dry-run docker-compose-plugin\napt-get install -y --no-remove docker-compose-plugin'
assert compose_install_privileged_env grep -Fxq \
  'sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove docker-compose-plugin' "$ROOT/plugin_only/calls"
# Sem curl no caminho isolado do plugin: os pré-requisitos entram após o plano
# read-only e antes da instalação real (o caso saudável plugin_only não muda).
run plugin_only_no_curl success 'Instalação validada' COMPOSE_PLUGIN=absent NO_CURL=1
assert plugin_only_no_curl_mutations calls_are plugin_only_no_curl \
  '^(repo |gpg |(mkdir|chmod) .*keyring|apt-get |systemctl (enable|disable|restart|start|stop|mask|unmask))' \
  $'apt-get install --dry-run docker-compose-plugin\napt-get update\napt-get install -y ca-certificates curl\napt-get install -y --no-remove docker-compose-plugin'
assert plugin_no_curl_prereq_privileged_env grep -Fxq \
  'sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl' "$ROOT/plugin_only_no_curl/calls"
# Forma nua "sudo apt-get install -y" (sem env privilegiado) é regressão: proibida.
for name in engine_ubuntu cli_oficial_sem_engine engine_plan_removes plugin_only engine_repo_present_no_curl plugin_only_no_curl; do
  assert "${name}_no_bare_privileged_install" assert_absent '^sudo apt-get install -y ' "$ROOT/$name/calls"
done
run plugin_broken failure 'plugin|manual' COMPOSE_PLUGIN=broken
run plugin_foreign failure 'plugin|manual' COMPOSE_PLUGIN=absent DPKG_ENGINE=foreign
run plugin_origin failure 'plugin|manual' COMPOSE_PLUGIN=absent APT_FOREIGN=1
run plugin_upgrade failure 'plugin|manual' COMPOSE_PLUGIN=absent APT_PLUGIN_UPGRADES_ENGINE=1
run running_untouched success 'Instalação validada' OPENVMS_TEST_OS_RELEASE="$ROOT/alpine"
# apt-get banido por completo, exceto no plugin_upgrade: sua consulta legítima
# `install --dry-run` (plano 1501-1507) é comparada como sequência exata abaixo.
for name in engine_distro engine_unsupported_arch engine_no_sudo engine_remote cli_missing_engine_installed cli_missing_socket_exists existing_dead \
  plugin_broken plugin_foreign plugin_origin running_untouched; do
  assert "${name}_no_mutation" assert_absent '^(repo |gpg |(mkdir|chmod) .*keyring|apt-get|systemctl (enable|disable|restart|start|stop|mask|unmask))' "$ROOT/$name/calls"
done
assert plugin_upgrade_mutation_sequence calls_are plugin_upgrade \
  '^(repo |gpg |(mkdir|chmod) .*keyring|apt-get|systemctl (enable|disable|restart|start|stop|mask|unmask))' \
  $'apt-get install --dry-run docker-compose-plugin'
assert running_no_policy assert_absent '^apt-cache ' "$ROOT/running_untouched/calls"
run driver_absent_auto success 'driver.*CPU' TOOLKIT=absent
run driver_absent_cpu success 'Instalação validada' OPENVMS_VARIANT=cpu TOOLKIT=absent
run driver_absent_gpu failure 'driver NVIDIA' OPENVMS_VARIANT=gpu TOOLKIT=absent
run driver_smi_only failure 'driver NVIDIA' OPENVMS_VARIANT=gpu NVIDIA_PRESENT=1 DRIVER_KERNEL_MISSING=1
assert explicit_cpu_no_nvidia assert_absent '^nvidia-' "$ROOT/driver_absent_cpu/calls"
run toolkit_install success 'Instalação validada' NVIDIA_PRESENT=1 TOOLKIT=absent GPG=absent
assert correct_packages calls_are toolkit_install '^apt-get install' $'apt-get install -y gnupg\napt-get install -y nvidia-container-toolkit'
# O env_reset do sudo também descarta DEBIAN_FRONTEND nas instalações NVIDIA.
assert toolkit_prereq_privileged_env grep -Fxq \
  'sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y gnupg' "$ROOT/toolkit_install/calls"
assert toolkit_install_privileged_env grep -Fxq \
  'sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-container-toolkit' "$ROOT/toolkit_install/calls"
assert nvidia_keyring_readable calls_are toolkit_install \
  '^(curl https://nvidia\.github\.io/libnvidia-container/(gpgkey|stable/deb/nvidia-container-toolkit\.list)|chmod .*nvidia-container-toolkit-keyring\.gpg|nvidia-repo|apt-get install -y nvidia-container-toolkit)$' \
  $'curl https://nvidia.github.io/libnvidia-container/gpgkey\nchmod 0644 /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg\ncurl https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list\nnvidia-repo\napt-get install -y nvidia-container-toolkit'
assert runtime_already_present assert_absent '^systemctl restart docker' "$ROOT/toolkit_install/calls"
run toolkit_partial success 'Instalação validada' NVIDIA_PRESENT=1 TOOLKIT=partial
assert toolkit_partial_install calls_are toolkit_partial \
  '^(curl https://nvidia\.github\.io/libnvidia-container/(gpgkey|stable/deb/nvidia-container-toolkit\.list)|chmod .*nvidia-container-toolkit-keyring\.gpg|nvidia-repo|apt-get install -y nvidia-container-toolkit)$' \
  $'curl https://nvidia.github.io/libnvidia-container/gpgkey\nchmod 0644 /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg\ncurl https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list\nnvidia-repo\napt-get install -y nvidia-container-toolkit'
assert toolkit_partial_privileged_env grep -Fxq \
  'sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-container-toolkit' "$ROOT/toolkit_partial/calls"
run runtime_restore success 'Instalação validada' NVIDIA_PRESENT=1 RUNTIME_NVIDIA=absent
assert runtime_restarted grep -Fxq 'systemctl restart docker.service' "$ROOT/runtime_restore/calls"
# Toolkit presente sem curl: instala os pré-requisitos (env-prefixed) antes de
# configurar o runtime (mutação privilegiada), em vez de morrer depois no curl.
run runtime_restore_no_curl success 'Instalação validada' NVIDIA_PRESENT=1 NO_CURL=1 RUNTIME_NVIDIA=absent
assert runtime_restore_no_curl_prereq_privileged_env grep -Fxq \
  'sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl' "$ROOT/runtime_restore_no_curl/calls"
runtime_restore_no_curl_order() {
  local calls="$ROOT/runtime_restore_no_curl/calls" prereq configure
  prereq=$(grep -n '^sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl$' "$calls" | head -n 1 | cut -d: -f1)
  configure=$(grep -n '^nvidia-ctk runtime configure --runtime=docker$' "$calls" | head -n 1 | cut -d: -f1)
  [[ -n $prereq && -n $configure && $prereq -lt $configure ]]
}
assert runtime_restore_no_curl_prereq_before_mutation runtime_restore_no_curl_order
assert runtime_restore_no_curl_restarted grep -Fxq 'systemctl restart docker.service' "$ROOT/runtime_restore_no_curl/calls"
run runtime_recheck_transient success 'Instalação validada' NVIDIA_PRESENT=1 RUNTIME_NVIDIA=absent RUNTIME_QUERY_FAIL=second
transient_recheck_evidence() {
  local calls="$ROOT/runtime_recheck_transient/calls" restarts queries restart_line
  restarts=$(grep -c '^systemctl restart docker' "$calls" || true)
  queries=$(grep -c '^runtime-query ' "$calls" || true)
  restart_line=$(grep -n '^systemctl restart docker.service$' "$calls" | head -n 1 | cut -d: -f1 || true)
  [[ $restarts == 1 && $queries -ge 2 && -n $restart_line ]] || return 1
  tail -n +"$((restart_line + 1))" "$calls" | grep -q '^runtime-query '
}
assert transient_recheck_single_restart transient_recheck_evidence
assert transient_recheck_continues_gpu calls_are runtime_recheck_transient '^(pull |up )' $'pull gpu api\npull gpu\nup gpu'
run cdi_generate success 'Instalação validada' NVIDIA_PRESENT=1 CDI_STATE=header
assert generated_cdi grep -Fxq 'nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml' "$ROOT/cdi_generate/calls"
run cdi_start success 'Instalação validada' NVIDIA_PRESENT=1 CDI_STATE=foreign CDI_SERVICE=stopped
assert service_started grep -Fxq 'systemctl start nvidia-cdi-refresh.service' "$ROOT/cdi_start/calls"
run cdi_unrepairable failure 'CDI' OPENVMS_VARIANT=gpu NVIDIA_PRESENT=1 CDI_STATE=foreign CDI_REPAIR_FAIL=1
run new_gpu_sudo_denied failure 'sudo|privilégio' OPENVMS_VARIANT=gpu NVIDIA_PRESENT=1 TOOLKIT=absent NO_SUDO=1
run new_auto_sudo_denied success 'privilégio.*CPU' NVIDIA_PRESENT=1 TOOLKIT=absent NO_SUDO=1
run new_auto_package_fail success 'Usando CPU' NVIDIA_PRESENT=1 TOOLKIT=absent NVIDIA_APT_FAIL=1
run new_auto_daemon_dead failure 'daemon' NVIDIA_PRESENT=1 RUNTIME_NVIDIA=absent DIES_ON_RESTART=1
run new_auto_daemon_recovers failure 'daemon.*reinício' NVIDIA_PRESENT=1 RUNTIME_NVIDIA=absent DIES_ON_RESTART=2
run new_auto_cdi_unrepairable success 'CDI.*CPU' NVIDIA_PRESENT=1 CDI_STATE=foreign CDI_REPAIR_FAIL=1
run new_runtime_query_failed success 'consultar.*runtime.*CPU' NVIDIA_PRESENT=1 RUNTIME_QUERY_FAIL=1
assert query_failed_no_configure assert_absent '^nvidia-ctk runtime configure' "$ROOT/new_runtime_query_failed/calls"
# Helper de curl/CA falhando ANTES de mutar: contrato no call site do runtime.
run new_auto_http_tools_fail success 'Usando CPU' NVIDIA_PRESENT=1 NO_CURL=1 RUNTIME_NVIDIA=absent APT_HTTP_TOOLS_FAIL=1
assert new_auto_http_tools_fail_no_runtime_mutation \
  assert_absent '^(nvidia-ctk runtime configure|systemctl (restart|start) docker\.service)' "$ROOT/new_auto_http_tools_fail/calls"
run new_gpu_http_tools_fail failure 'garantir curl e certificados para configurar o runtime NVIDIA' \
  OPENVMS_VARIANT=gpu NVIDIA_PRESENT=1 NO_CURL=1 RUNTIME_NVIDIA=absent APT_HTTP_TOOLS_FAIL=1
assert new_gpu_http_tools_fail_no_runtime_mutation \
  assert_absent '^(nvidia-ctk runtime configure|systemctl (restart|start) docker\.service)' "$ROOT/new_gpu_http_tools_fail/calls"
# Mesmo contrato no call site do CDI (toolkit/runtime presentes).
run new_auto_cdi_http_tools_fail success 'CDI.*CPU' NVIDIA_PRESENT=1 NO_CURL=1 CDI_STATE=header APT_HTTP_TOOLS_FAIL=1
assert new_auto_cdi_http_tools_fail_no_cdi_mutation \
  assert_absent '^(mkdir( -p)? /etc/cdi|nvidia-ctk cdi generate|systemctl (start|restart) nvidia-cdi-refresh\.service)' "$ROOT/new_auto_cdi_http_tools_fail/calls"
run new_gpu_cdi_http_tools_fail failure 'reparar o CDI NVIDIA' \
  OPENVMS_VARIANT=gpu NVIDIA_PRESENT=1 NO_CURL=1 CDI_STATE=header APT_HTTP_TOOLS_FAIL=1
assert new_gpu_cdi_http_tools_fail_no_cdi_mutation \
  assert_absent '^(mkdir( -p)? /etc/cdi|nvidia-ctk cdi generate|systemctl (start|restart) nvidia-cdi-refresh\.service)' "$ROOT/new_gpu_cdi_http_tools_fail/calls"
for name in driver_absent_auto driver_absent_cpu driver_absent_gpu driver_smi_only new_gpu_sudo_denied new_auto_sudo_denied; do
  assert "${name}_no_nvidia_mutation" assert_absent '^(apt-get |nvidia-repo|nvidia-ctk (runtime|cdi generate)|systemctl (restart|start))' "$ROOT/$name/calls"
done
for name in new_auto_sudo_denied new_auto_package_fail new_auto_cdi_unrepairable new_runtime_query_failed new_auto_http_tools_fail new_auto_cdi_http_tools_fail; do
  assert "${name}_cpu" calls_are "$name" '^(pull |probe |up )' $'pull cpu\nup cpu'
done
# Forma nua "sudo apt-get install -y" (sem env privilegiado) também é regressão
# nas instalações NVIDIA que executam dpkg.
for name in toolkit_install toolkit_partial new_auto_package_fail runtime_restore_no_curl; do
  assert "${name}_no_bare_privileged_install" assert_absent '^sudo apt-get install -y ' "$ROOT/$name/calls"
done
assert new_auto_package_fail_privileged_env grep -Fxq \
  'sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-container-toolkit' "$ROOT/new_auto_package_fail/calls"
assert dead_no_fallback assert_absent '^(pull |up )' "$ROOT/new_auto_daemon_dead/calls"
assert transient_death_no_fallback assert_absent '^(pull |up )' "$ROOT/new_auto_daemon_recovers/calls"
run incompatible_compose failure 'Compose' CONFIG_FAIL=1
assert incompatible_compose_no_pull_or_up calls_are incompatible_compose '^(pull |up )' ''
run unsupported_compose_file failure 'COMPOSE_FILE' COMPOSE_FILE=custom.yml
assert unsupported_compose_file_no_pull_or_up calls_are unsupported_compose_file '^(pull |up )' ''
fixture unsupported_compose_override
printf 'services: {}\n' > "$ROOT/unsupported_compose_override/app/docker-compose.override.yml"
run unsupported_compose_override failure 'Complemento local|override'
assert unsupported_compose_override_no_pull_or_up calls_are unsupported_compose_override '^(pull |up )' ''
fixture missing_manifest
mv "$ROOT/missing_manifest/app/deploy/images.env" "$ROOT/missing_manifest/"
run missing_manifest failure 'deploy/images\.env.*referência compatível'
assert missing_manifest_no_pull_or_up calls_are missing_manifest '^(pull |up )' ''
run preview_drift failure 'OPENVMS_PLAYBACK_PREVIEW' OPENVMS_PLAYBACK_PREVIEW="$((1 - IMAGE_PREVIEW))"
assert preview_drift_no_up calls_are preview_drift '^up ' ''
run platform_override failure 'DOCKER_DEFAULT_PLATFORM' DOCKER_DEFAULT_PLATFORM=linux/arm64
assert platform_override_no_up calls_are platform_override '^(pull |up )' ''
run ambient_media_override failure 'OVMS_MEDIA_PATH' OVMS_MEDIA_PATH=/other/media
assert ambient_media_override_no_up calls_are ambient_media_override '^(pull |up )' ''
run effective_media_drift failure 'destino de gravações' MEDIA_DRIFT=1
assert effective_media_drift_no_up calls_are effective_media_drift '^(pull |up )' ''
run orphan_removal failure 'COMPOSE_REMOVE_ORPHANS' COMPOSE_REMOVE_ORPHANS=1
assert orphan_removal_no_up calls_are orphan_removal '^(pull |up )' ''
run checkout_drift failure 'revisão do checkout' CHECKOUT_DRIFT=1
assert checkout_drift_no_up calls_are checkout_drift '^(pull |up )' ''
run unsafe_config failure 'Configuração Compose.*alterada' DIRTY_DEPLOY=1
assert unsafe_config_no_up calls_are unsafe_config '^(pull |up )' ''
fixture lost_env
run lost_env failure 'Restaure a configuração original' EXISTING_VOLUME=1
assert lost_env_kept_absent test ! -e "$ROOT/lost_env/app/.env"
assert lost_env_no_up calls_are lost_env '^(pull |up )' ''

fixture incomplete_env
printf 'OVMS_MEDIA_PATH=%s\n' "$ROOT/incomplete_env/app/archive" > "$ROOT/incomplete_env/app/.env"
run incomplete_env failure '\.env incompleto'
run dist_failed failure 'publicação da interface \(dist\) terminou com código 1' DIST_EXIT=1
run occupied_port failure 'Porta 7102 já está em uso' PORT_BUSY=1
run custom_rtsp_port failure 'Porta 10554 já está em uso' PORT_BUSY=1 PORT_BUSY_VALUE=10554 OPENVMS_RTSP_PORT=10554
run unhealthy_api failure 'Serviços não ficaram saudáveis' API_HEALTH=unhealthy
run unavailable_api_http failure 'Serviços não ficaram saudáveis' API_HTTP_FAIL=1
run unavailable_web failure 'Serviços não ficaram saudáveis' WEB_FAIL=1
run stale_asset failure 'interface|Estático|asset' JS_SPA_FALLBACK=1
assert stale_asset_was_requested grep -Fxq asset "$ROOT/stale_asset/calls"
run wrong_api_image failure 'API.*(imagem|digest)' WRONG_API_IMAGE_ID=1
assert image_mismatch_checked_after_up calls_are wrong_api_image '^up ' 'up cpu'
run wrong_revision failure 'imagem publicada não carrega os metadados exigidos.*scripts/verify-images\.sh' IMAGE_REVISION=outdated
assert revision_mismatch_blocks_up calls_are wrong_revision '^(pull |up )' 'pull cpu'
run slow_daemon failure 'Timeout ao consultar o serviço dist' SLOW_PS=1
run startup_timeout failure 'Inicialização dos serviços falhou \(código 124\)' SLOW_UP=1
run startup_error failure 'Inicialização dos serviços falhou \(código 27\)' UP_EXIT=27
assert startup_attempted_after_pull calls_are startup_error '^(pull |up )' $'pull cpu\nup cpu'

run slow_pull failure 'Download das imagens.*(124|limite)' SLOW_PULL=1
assert timed_out_pull_no_up calls_are slow_pull '^(pull |up )' 'pull cpu'
run transient_pull success 'Instalação validada' TRANSIENT_PULL=1 OPENVMS_PULL_TIMEOUT=8
assert transient_pull_retries_once calls_are transient_pull '^(pull |up )' $'pull cpu\npull cpu\nup cpu'
run pull_deadline_shared failure 'Download das imagens.*(124|limite)' \
  TRANSIENT_PULL=1 FIRST_PULL_DELAY=2 RETRY_PULL_DELAY=3 OPENVMS_PULL_TIMEOUT=4
assert retry_uses_remaining_time calls_are pull_deadline_shared '^(pull |up )' $'pull cpu\npull cpu'
run transient_pull_exhausted failure 'Download das imagens.*código 25' PULL_FAILURE='connection reset by peer' OPENVMS_PULL_TIMEOUT=8
assert exhausted_pull_no_up calls_are transient_pull_exhausted '^(pull |up )' $'pull cpu\npull cpu'
run pull_error failure 'Download das imagens.*código 25' PULL_FAILURE='denied: requested access to the resource is denied' LEAK_PULL=1
assert permanent_pull_no_retry_or_up calls_are pull_error '^(pull |up )' 'pull cpu'
run gpu_pull_error failure 'Download das imagens.*código 25' NVIDIA_PRESENT=1 PULL_FAILURE='manifest unknown'
assert gpu_registry_error_never_falls_back calls_are gpu_pull_error '^(pull |probe |up )' 'pull gpu api'
run no_disk_space failure 'Download das imagens.*código 25' PULL_FAILURE='failed to register layer: no space left on device'
assert no_space_no_retry_or_up calls_are no_disk_space '^(pull |up )' 'pull cpu'

redacted_log() {
  local log_paths=("$ROOT/pull_error/state/openvms/"*.log) entry secret log_text console_text
  [[ -f "${log_paths[0]}" && -f "$ROOT/pull_error/app/.env" ]] || return 1
  log_text=$(< "${log_paths[0]}")
  console_text=$(< "$ROOT/pull_error.log")
  while IFS= read -r entry; do
    case "$entry" in
      OPENVMS_PG_*=*)
        secret="${entry#*=}"
        [[ -n "$secret" && "$log_text" != *"$secret"* && "$console_text" != *"$secret"* ]] || return 1 ;;
    esac
  done < "$ROOT/pull_error/app/.env"
  [[ "$log_text" == *'[OCULTO]'* && "$log_text" == *'falhou (código 25)'* \
    && "$(stat -c %a "${log_paths[0]}")" == 600 ]]
}
assert pull_log_redacted redacted_log

fixture preserved_media
app="$ROOT/preserved_media/app"
mkdir -p "$app/archive"
chmod 755 "$app/archive"
printf 'keep me\n' > "$app/archive/recording-fixture"
printf '\n# config fixture\n' >> "$app/conf/config.yaml"
cp "$app/conf/config.yaml" "$ROOT/preserved_config.before"
run preserved_media success 'Instalação validada'
assert preserved_media_permissions test "$(stat -c %a "$app/archive")" = 755
if [[ -f "$app/.env" ]]; then
  cp "$app/.env" "$ROOT/preserved_env.before"
  chmod 644 "$app/.env"
  run preserved_env success 'Instalação validada' OPENVMS_INSTALL_DIR="$app" OPENVMS_MEDIA_DIR="$app/archive" NVIDIA_PRESENT=1
  assert existing_cpu_not_switched calls_are preserved_env '^(nvidia-smi|pull |probe |up )' $'pull cpu\nup cpu'
  assert existing_cpu_no_nvidia assert_absent '^(nvidia-|apt-get )' "$ROOT/preserved_env/calls"
  assert existing_pulls_only_immutable_refs grep -Fxq app-images-only "$ROOT/preserved_env/calls"
  run missing_api failure 'API deste projeto não foi encontrada' OPENVMS_INSTALL_DIR="$app" OPENVMS_MEDIA_DIR="$app/archive" MISSING_SERVICE=api
  assert missing_api_no_up calls_are missing_api '^(pull |up )' ''
  run missing_db failure 'serviço postgres falta' OPENVMS_INSTALL_DIR="$app" OPENVMS_MEDIA_DIR="$app/archive" MISSING_SERVICE=postgres
  assert missing_db_no_up calls_are missing_db '^(pull |up )' ''
  assert preserved_env_content cmp -s "$ROOT/preserved_env.before" "$app/.env"
  assert preserved_env_permissions test "$(stat -c %a "$app/.env")" = 600
  while IFS= read -r entry; do
    printf '%s="%s"\n' "${entry%%=*}" "${entry#*=}"
  done < "$ROOT/preserved_env.before" > "$app/.env"
  run quoted_env success 'Instalação validada' OPENVMS_INSTALL_DIR="$app" OPENVMS_MEDIA_DIR="$app/archive"
  cp "$ROOT/preserved_env.before" "$app/.env"
  run existing_pull_error failure 'Download das imagens.*código 25' OPENVMS_INSTALL_DIR="$app" OPENVMS_MEDIA_DIR="$app/archive" \
    PULL_FAILURE='denied: requested access to the resource is denied'
  assert existing_pull_error_no_up calls_are existing_pull_error '^(pull |up )' 'pull cpu'
  assert existing_image_unchanged grep -Fxq "$CPU_IMAGE" "$app/.mock-active-image"
  run retry_after_pull_failure success 'Instalação validada' OPENVMS_INSTALL_DIR="$app" OPENVMS_MEDIA_DIR="$app/archive"
  assert retry_keeps_env cmp -s "$ROOT/preserved_env.before" "$app/.env"
  assert retry_keeps_config cmp -s "$ROOT/preserved_config.before" "$app/conf/config.yaml"
  assert retry_keeps_recording grep -Fxq 'keep me' "$app/archive/recording-fixture"
fi
printf '%s\n' "$GPU_IMAGE" > "$app/.mock-active-image"
run active_gpu_unavailable failure "$capability_error" OPENVMS_INSTALL_DIR="$app" OPENVMS_MEDIA_DIR="$app/archive" \
  NVIDIA_PRESENT=1 PROBE_EXIT=1 PROBE_ERROR='No NVENC capable devices found'
assert active_gpu_never_falls_back calls_are active_gpu_unavailable '^(pull |probe |up )' $'pull gpu api\nprobe gpu'
run active_cdi failure "$capability_error" OPENVMS_INSTALL_DIR="$app" OPENVMS_MEDIA_DIR="$app/archive" \
  NVIDIA_PRESENT=1 PROBE_EXIT=125 PROBE_ERROR="$cdi_error"
assert active_cdi_order calls_are active_cdi '^(pull |probe |up )' $'pull gpu api\nprobe gpu'
run active_no_driver failure 'driver NVIDIA' OPENVMS_INSTALL_DIR="$app" OPENVMS_MEDIA_DIR="$app/archive"
run active_no_toolkit failure 'Toolkit' OPENVMS_INSTALL_DIR="$app" OPENVMS_MEDIA_DIR="$app/archive" NVIDIA_PRESENT=1 TOOLKIT=absent
for name in active_no_driver active_no_toolkit; do
  assert "${name}_no_mutation" assert_absent '^(apt-get |nvidia-repo|nvidia-ctk (runtime|cdi generate)|systemctl (restart|start)|pull |up )' "$ROOT/$name/calls"
done
printf '%s\n' 'openvms-api:local' > "$app/.mock-active-image"
run active_local_build failure 'migra|build local|imagem local' OPENVMS_INSTALL_DIR="$app" OPENVMS_MEDIA_DIR="$app/archive"
assert local_build_never_replaced calls_are active_local_build '^(pull |up )' ''
/usr/bin/git -C "$app" remote set-url origin https://github.com/other/repo.git
run wrong_repo failure 'pertence a outro repositório' OPENVMS_INSTALL_DIR="$app" OPENVMS_MEDIA_DIR="$app/archive"

mkdir "$ROOT/git-home"
outside_config=$(mktemp /tmp/openvms-fora.XXXXXXXX.conf)
trap '/usr/bin/sudo rm -rf -- "$PROTECTED"; rm -f -- "$outside_config"' EXIT
printf '[core]\n\tfilemode = true\n' > "$outside_config"
chmod 0666 "$outside_config"
for name in root_readable root_unreadable root_wrong_origin root_git_include root_git_include_bom root_git_malformed third_owner; do
  fixture "$name"
  if [[ $name == root_wrong_origin ]]; then
    /usr/bin/git -C "$ROOT/$name/app" remote set-url origin https://github.com/other/repo.git
  fi
  if [[ $name == root_git_include ]]; then
    /usr/bin/git -C "$ROOT/$name/app" config --local include.path "$outside_config"
  fi
  if [[ $name == root_git_malformed ]]; then
    # Config malformado: o parser do Git falha; rc≠0 deve recusar o checkout.
    printf '[[[secao quebrada\n' >> "$ROOT/$name/app/.git/config"
  fi
  if [[ $name == root_git_include_bom ]]; then
    # BOM UTF-8 antes da primeira seção: o Git ignora o BOM e veria o include
    # externo; um grep ancorado em ^ não. O parser do Git deve recusar.
    { printf '\xef\xbb\xbf'; cat "$ROOT/$name/app/.git/config";
      printf '[include]\n\tpath = %s\n' "$outside_config";
    } > "$ROOT/$name/app/.git/config.tmp"
    mv "$ROOT/$name/app/.git/config.tmp" "$ROOT/$name/app/.git/config"
  fi
  /usr/bin/sudo mv "$ROOT/$name/app" "$PROTECTED/$name"
  owner=root:root
  if [[ $name == third_owner ]]; then owner=nobody:$(id -gn nobody); fi
  /usr/bin/sudo chown -R "$owner" "$PROTECTED/$name"
done
/usr/bin/sudo chmod 000 "$PROTECTED/root_unreadable/.git"
assert fixture_uid_differs test "$(stat -c %u "$PROTECTED/root_readable/.git/HEAD")" != "$(id -u)"
if HOME="$ROOT/git-home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    /usr/bin/git -C "$PROTECTED/root_readable" rev-parse HEAD >"$ROOT/plain_git.log" 2>&1; then
  printf 'FAIL fixture Git sem exceção\n'
  failures=$((failures + 1))
fi
assert plain_git_dubious grep -qi 'dubious ownership' "$ROOT/plain_git.log"
run sudo_clone success 'Instalação validada' OPENVMS_INSTALL_DIR="$PROTECTED/fresh" OPENVMS_MEDIA_DIR="$PROTECTED/fresh/archive"
assert sudo_clone_owner test "$(stat -c %u:%g "$PROTECTED/fresh")" = "$(id -u):$(id -g)"
assert sudo_clone_chown grep -q "^sudo chown -R $(id -u):$(id -g) " "$ROOT/sudo_clone/calls"
for name in root_readable root_unreadable root_wrong_origin root_git_include root_git_include_bom root_git_malformed third_owner; do
  expected=failure reason='propriedade|permissões|ilegível'
  case $name in
    root_readable) expected=success; reason='Instalação validada' ;;
    root_wrong_origin) reason='outro repositório' ;;
  esac
  run "$name" "$expected" "$reason" OPENVMS_INSTALL_DIR="$PROTECTED/$name" \
    OPENVMS_MEDIA_DIR="$PROTECTED/$name/archive" MOCK_ACTIVE_PATH="$ROOT/$name/active" \
    HOME="$ROOT/git-home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
  assert "${name}_no_recursive_chown" assert_absent '^sudo chown -R ' "$ROOT/$name/calls"
  if [[ $expected == failure ]]; then
    assert "${name}_no_compose" assert_absent '^config ' "$ROOT/$name/calls"
  fi
done
assert root_readable_owner_preserved test "$(stat -c %u "$PROTECTED/root_readable")" = 0
assert git_global_not_written test ! -e "$ROOT/git-home/.gitconfig"
operator_cwd="$ROOT/operator"
mkdir -p "$operator_cwd/blocked"
chmod 555 "$operator_cwd/blocked"
touch "$operator_cwd/file"
mkdir "$operator_cwd/resolved:bad"
ln -s 'resolved:bad' "$operator_cwd/link"
answer_rows() {
  local name=$1
  shift
  mkdir -p "$ROOT/$name"
  printf '%s\n' "$@" > "$ROOT/$name/answers"
}
expect_media() {
  assert "$1_path" grep -Fxq "OVMS_MEDIA_PATH=$2" "$ROOT/$1/app/.env"
  assert "$1_bind" grep -Fxq "media-mount $2" "$ROOT/$1/calls"
}
answer_rows enter ''
answer_rows eof '<EOF>'
answer_rows relative '../relative-archive'
answer_rows spaces 'recordings camera 1'
answer_rows reprompt file file/child blocked/new 'invalid,media' ' leading' link clean
for name in enter eof relative spaces; do run_prompt "$name" success 'Instalação validada' "$operator_cwd" 1; done
run_prompt reprompt success 'Instalação validada' "$operator_cwd" 7
expect_media enter "$ROOT/enter/app/archive"
expect_media eof "$ROOT/eof/app/archive"
expect_media relative "$ROOT/relative-archive"
expect_media spaces "$operator_cwd/recordings camera 1"
expect_media reprompt "$operator_cwd/clean"
assert created_media_mode test "$(stat -c %u:%g:%a "$operator_cwd/clean")" = "$(id -u):$(id -g):700"
run no_tty success 'Instalação validada' -u OPENVMS_MEDIA_DIR
expect_media no_tty "$ROOT/no_tty/app/archive"
assert no_tty_no_prompt assert_absent 'Diretório de gravações \[padrão:' "$ROOT/no_tty.log"
fixture eof_invalid
touch "$ROOT/eof_invalid/app/archive"
answer_rows eof_invalid '<EOF>'
run_prompt eof_invalid failure 'não é um diretório' "$operator_cwd" 1
assert eof_invalid_no_env test ! -e "$ROOT/eof_invalid/app/.env"
run_prompt defined success 'Instalação validada' "$operator_cwd" 0 OPENVMS_MEDIA_DIR="$ROOT/defined/media"
run_prompt empty success 'Instalação validada' "$operator_cwd" 0 OPENVMS_MEDIA_DIR=
expect_media defined "$ROOT/defined/media"
expect_media empty "$ROOT/empty/app/archive"
fixture keep_env
mkdir "$ROOT/keep_env/app/archive"
chmod 751 "$ROOT/keep_env/app/archive"
before=$(stat -c %u:%g:%a "$ROOT/keep_env/app/archive")
printf 'OPENVMS_PG_PASSWORD=fixture\nOPENVMS_PG_URL=postgres://fixture\nOVMS_MEDIA_PATH=%s\n' "$ROOT/keep_env/app/archive" > "$ROOT/keep_env/app/.env"
cp "$ROOT/keep_env/app/.env" "$ROOT/keep_env.before"
run_prompt keep_env success 'Instalação validada' "$operator_cwd" 0
assert old_media_stat test "$(stat -c %u:%g:%a "$ROOT/keep_env/app/archive")" = "$before"
assert old_env_preserved cmp -s "$ROOT/keep_env.before" "$ROOT/keep_env/app/.env"
run_prompt keep_env failure 'OPENVMS_MEDIA_DIR difere' "$operator_cwd" 0 OPENVMS_MEDIA_DIR="$ROOT/other"
run_prompt stack_no_env failure 'Restaure a configuração original' "$operator_cwd" 0 EXISTING_STACK=1
run_prompt volumes_no_env failure 'Restaure a configuração original' "$operator_cwd" 0 EXISTING_VOLUME=1
run newline_path failure 'caminho absoluto|caracter' OPENVMS_MEDIA_DIR=$'/some\npath'
run under_file failure 'diretório' OPENVMS_MEDIA_DIR="$operator_cwd/file/child"
run srv_equivalent success 'Instalação validada' OPENVMS_MEDIA_DIR="$PROTECTED/srv-media"
expect_media srv_equivalent "$PROTECTED/srv-media"
assert managed_owner test "$(stat -c %u:%g:%a "$PROTECTED/srv-media")" = "$(id -u):$(id -g):700"
assert checkout_fs_restored assert_absent '^sudo (mktemp|tee|ln) ' "$ROOT/srv_equivalent/calls"
run below_threshold success 'Instalação validada' DF_BYTES=99999999999
run at_threshold success 'Instalação validada' DF_BYTES=100000000000
assert below_bytes grep -Fq '99999999999 bytes' "$ROOT/below_threshold.log"
assert below_df_path grep -Fxq "df $ROOT/below_threshold/app/archive" "$ROOT/below_threshold/calls"
assert threshold_bytes grep -Fq '100000000000 bytes' "$ROOT/at_threshold.log"
assert threshold_df_path grep -Fxq "df $ROOT/at_threshold/app/archive" "$ROOT/at_threshold/calls"
assert below_warn grep -Fq 'Aviso:' "$ROOT/below_threshold.log"
assert threshold_no_warn assert_absent 'Aviso:' "$ROOT/at_threshold.log"
for mount in missing wrong readonly denied; do
  name="mount_$mount"
  fixture "$name"
  mkdir "$ROOT/$name/app/archive"
  printf 'saved\n' > "$ROOT/$name/app/archive/data"
  printf 'OPENVMS_PG_PASSWORD=fixture\nOPENVMS_PG_URL=postgres://fixture\nOVMS_MEDIA_PATH=%s\n' "$ROOT/$name/app/archive" > "$ROOT/$name/app/.env"
  cp "$ROOT/$name/app/.env" "$ROOT/$name.env"
  run "$name" failure 'montagem.*gravável' MOUNT_STATE="$mount"
  assert "${name}_no_success" assert_absent 'Instalação validada' "$ROOT/$name.log"
  assert "${name}_keeps_env" cmp -s "$ROOT/$name.env" "$ROOT/$name/app/.env"
  assert "${name}_keeps_data" grep -Fxq saved "$ROOT/$name/app/archive/data"
done
assert denied_exercised_service_user grep -Fxq media-write "$ROOT/mount_denied/calls"
if ((failures)); then
  printf '%s teste(s) falharam; logs: %s\n' "$failures" "$ROOT"
  exit 1
fi
printf 'Todos os testes passaram. Logs: %s\n' "$ROOT"
