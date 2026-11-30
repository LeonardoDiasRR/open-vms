#!/usr/bin/env bash
set -euo pipefail
src=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
tmp=$(mktemp -d)
pid=''
trap 'if [[ -n $pid ]]; then kill "$pid"; wait "$pid" || true; fi; rm -rf -- "$tmp"' EXIT
repo="$tmp/repo"
mkdir -p "$repo/deploy" "$repo/scripts"
git init -q "$repo"
git -C "$repo" config user.name Test
git -C "$repo" config user.email test@example.invalid
printf 'FROM scratch\n' > "$repo/Dockerfile.ghcr"
printf 'OPENVMS_IMAGE_PREVIEW=0\n' > "$repo/deploy/images.env"
git -C "$repo" add deploy/images.env
git -C "$repo" add Dockerfile.ghcr
git -C "$repo" commit -qm source
sha=$(git -C "$repo" rev-parse HEAD)
hash=$(sha256sum "$repo/Dockerfile.ghcr")
hash=${hash%% *}

python3 - "$tmp" "$sha" "$hash" <<'PY' &
import hashlib, http.server, json, pathlib, re, sys
directory, revision, dockerfile = pathlib.Path(sys.argv[1]), *sys.argv[2:]
root = '/v2/openvms-test'
index_type = 'application/vnd.oci.image.index.v1+json'
manifest_type = 'application/vnd.oci.image.manifest.v1+json'
objects, tags = {}, {}

def store(path, obj, level):
    raw = json.dumps(obj, sort_keys=True).encode()
    digest = 'sha256:' + hashlib.sha256(raw).hexdigest()
    objects[f'{root}/{path}/{digest}'] = raw, level
    return digest

def release(name, arch='amd64', direct=False, **changes):
    labels = {
        'org.opencontainers.image.source': changes.get('source', 'https://github.com/LeonardoDiasRR/open-vms'),
        'org.opencontainers.image.revision': changes.get('revision', revision),
        'io.openvms.build.dockerfile-sha256': changes.get('dockerfile', dockerfile),
    }
    cfg = store('blobs', {'architecture': arch, 'os': 'linux', 'fixture': name,
                         'config': {'Labels': None if changes.get('missing') else labels}}, 'blob')
    child = store('manifests', {'mediaType': manifest_type,
                               'config': {'digest': cfg}, 'layers': []}, 'root' if direct else 'child')
    if direct:
        return child
    return store('manifests', {'mediaType': index_type, 'manifests': [{
        'platform': {'os': 'linux', 'architecture': arch}, 'digest': child,
        'mediaType': manifest_type}]}, 'root')

variants = dict(cpu=release('cpu'), gpu=release('gpu', direct=True),
                missing=release('missing', missing=True),
                source=release('source', source='https://example.invalid/repo'),
                revision=release('revision', revision='0'*40),
                dockerfile=release('dockerfile', dockerfile='0'*64),
                index_arm=release('index_arm', arch='arm64'),
                direct_arm=release('direct_arm', arch='arm64', direct=True))
cpu_root = variants['cpu']
cpu_child = json.loads(objects[f'{root}/manifests/{cpu_root}'][0])['manifests'][0]['digest']
cpu_blob = json.loads(objects[f'{root}/manifests/{cpu_child}'][0])['config']['digest']
corruption_targets = {'root': cpu_root, 'child': cpu_child, 'blob': cpu_blob}

class Registry(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, status, content=b'', digest=None):
        self.send_response(status)
        self.send_header('Content-Length', str(len(content)))
        if digest:
            self.send_header('Docker-Content-Digest', digest)
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(content)

    def serve(self):
        if self.path == '/v2/':
            self.send_response(401)
            self.send_header('WWW-Authenticate',
                             f'Bearer realm="http://127.0.0.1:{self.server.server_port}/token",service="fixture"')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        if self.path == '/token?service=fixture&scope=repository:openvms-test:push':
            if self.headers.get('Authorization') != 'Basic ZmFrZTpmYWtl' or (directory/'INJECT_DENY_PUSH').exists():
                return self.reply(403)
            if (directory/'INJECT_TOKEN_NO_PUSH').exists():
                # HTTP 200 com um token que NÃO carrega a ação push.
                return self.reply(200, b'{"token":"fake-readonly"}')
            return self.reply(200, b'{"token":"fake-write"}')
        if self.path == '/token?scope=repository:openvms-test:pull':
            return self.reply(401 if (directory/'INJECT_DENY').exists() else 200, b'{"token":"fake"}')
        if self.headers.get('Authorization') != 'Bearer fake':
            return self.reply(401)
        digest = self.path.rsplit('/', 1)[-1]
        path = self.path
        if path.startswith(f'{root}/manifests/') and not digest.startswith('sha256:'):
            digest = tags.get(digest)
            path = f'{root}/manifests/{digest}'
        if path not in objects:
            return self.reply(404)
        raw, level = objects[path]
        if digest == corruption_targets[level] and (directory/f'INJECT_{level}').exists():
            if level == 'blob':
                raw = raw.replace(b'"linux"', b'"linuz"', 1)
            else:
                raw = re.sub(rb'(sha256:)([0-9a-f])', lambda m: m[1]+(b'1' if m[2]==b'0' else b'0'), raw, count=1)
        self.reply(200, raw, digest)

    do_GET = do_HEAD = serve

    def do_PUT(self):
        if not self.path.startswith(f'{root}/manifests/'):
            return self.reply(404)
        if self.headers.get('Authorization') == 'Bearer fake-readonly':
            return self.reply(403)  # token 200 sem a ação push
        if self.headers.get('Authorization') != 'Bearer fake-write':
            return self.reply(401)
        tag = self.path.rsplit('/', 1)[-1]
        if tag == 'openvms-push-probe':
            return self.reply(400)  # escrita autorizada; payload da sonda é inválido
        if tag.startswith('gpu-') and (directory/'INJECT_GPU_PUSH').exists():
            return self.reply(503)
        digest = self.rfile.read(int(self.headers['Content-Length'])).decode()
        if f'{root}/manifests/{digest}' not in objects or tag in tags:
            return self.reply(409)
        tags[tag] = digest
        self.reply(201, digest=digest)

with http.server.HTTPServer(('127.0.0.1', 0), Registry) as server:
    (directory/'fixture.tmp').write_text(str(server.server_port)+'\n' +
        ''.join(f'{k}={v}\n' for k, v in variants.items()))
    (directory/'fixture.tmp').rename(directory/'fixture')
    server.serve_forever()
PY
pid=$!
for ((i=0; i<100; i++)); do
  [[ ! -f $tmp/fixture ]] || break
  kill -0 "$pid"
  sleep .05
done
[[ -s $tmp/fixture ]]
declare -A refs=()
{
  IFS= read -r port
  while IFS='=' read -r k v; do refs[$k]="ghcr.io/leonardodiasrr/open-vms@$v"; done
} < "$tmp/fixture"
export OPENVMS_TEST_REGISTRY="http://127.0.0.1:$port"
write_pins() {
  printf 'OPENVMS_IMAGE_SOURCE=%s\nOPENVMS_IMAGE_PLATFORM=linux/amd64\nOPENVMS_IMAGE_PREVIEW=0\nOPENVMS_IMAGE_CPU=%s\nOPENVMS_IMAGE_GPU=%s\n' \
    "$sha" "$1" "$2" > "$repo/deploy/images.env"
}
write_pins "${refs[cpu]}" "${refs[gpu]}"
printf '# diferente da revisão entregue\n' >> "$repo/Dockerfile.ghcr"
git -C "$repo" add Dockerfile.ghcr deploy/images.env
git -C "$repo" commit -qm current
cp -- "$src/scripts/verify-images.sh" "$repo/scripts/"
printf '/scripts/\n' >> "$repo/.git/info/exclude"
cd -- "$tmp"
verify() { bash "$repo/scripts/verify-images.sh" "$@"; }
candidate() { verify --revision "$sha" --cpu "$1" --gpu "${2:-${refs[gpu]}}"; }
reject() {
  local reason=$1
  shift
  if "$@" >"$tmp/error" 2>&1 || ! grep -Fq -- "$reason" "$tmp/error"; then
    cat "$tmp/error" >&2
    printf 'FAIL: esperava %s\n' "$reason" >&2
    exit 1
  fi
}
verify
candidate "${refs[cpu]}"
printf '\nOPENVMS_IMAGE_CPU=%s\n' "${refs[cpu]}" >> "$repo/deploy/images.env"
reject duplicad verify
write_pins "${refs[revision]}" "${refs[missing]}"
candidate "${refs[cpu]}"
verify --revision "$sha" --only cpu --cpu "${refs[cpu]}" --gpu ''
for variant in missing source revision dockerfile; do
  reject labels candidate "${refs[$variant]}"
done
reject distintos candidate "${refs[gpu]}"
reject linux/amd64 candidate "${refs[index_arm]}"
reject linux/amd64 candidate "${refs[direct_arm]}"
for level in root child blob; do
  touch "$tmp/INJECT_$level"
  reject "digest $level" candidate "${refs[cpu]}"
  rm -- "$tmp/INJECT_$level"
done
touch "$tmp/INJECT_DENY"
reject 'token anônimo' candidate "${refs[cpu]}"
rm -- "$tmp/INJECT_DENY"
printf 'Verificação: casos passaram.\n'
cp "$src/scripts/publish-images.sh" "$repo/scripts/"
git -C "$repo" restore deploy/images.env
git -C "$repo" checkout -q --detach "$sha"
export PUBLISH_TRACE="$tmp/docker.calls"
export PUBLISH_TAG_URL="$OPENVMS_TEST_REGISTRY/v2/openvms-test/manifests"
export PUBLISH_CPU="${refs[cpu]#*@}" PUBLISH_GPU="${refs[gpu]#*@}"
export DOCKER_CONFIG="$tmp/dockercfg"
mkdir -p "$DOCKER_CONFIG" "$tmp/bin"
printf '{"auths":{"ghcr.io":{"auth":"ZmFrZTpmYWtl"}}}\n' > "$DOCKER_CONFIG/config.json"
export PATH="$tmp/bin:$PATH"
cat > "$tmp/bin/docker" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "$1 $2" in
  'buildx build')
    variant=''
    for arg in "$@"; do
      case $arg in
        OPENVMS_RUNTIME=ffmpeg) variant=cpu ;;
        OPENVMS_RUNTIME=ffmpeg-nvidia) variant=gpu ;;
      esac
    done
    [[ -n $variant ]]
    printf 'build %s\n' "$variant" >> "$PUBLISH_TRACE" ;;
  'push ghcr.io/leonardodiasrr/open-vms:'*)
    tag=${2##*:}
    printf 'push %s\n' "$tag" >> "$PUBLISH_TRACE"
    case $tag in cpu-*) digest=$PUBLISH_CPU ;; gpu-*) digest=$PUBLISH_GPU ;; *) exit 99 ;; esac
    basic=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["auths"]["ghcr.io"]["auth"])' "$DOCKER_CONFIG/config.json")
    token=$(curl -qfsS -H "Authorization: Basic $basic" \
      "$OPENVMS_TEST_REGISTRY/token?service=fixture&scope=repository:openvms-test:push" |
      python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')
    curl -qfsS -X PUT -H "Authorization: Bearer $token" --data-binary "$digest" "$PUBLISH_TAG_URL/$tag" ;;
  'pull ghcr.io/leonardodiasrr/open-vms@sha256:'*)
    [[ $(<"$DOCKER_CONFIG/config.json") == '{"auths":{"ghcr.io":{}}}' ]]
    printf 'pull %s\n' "${2#*@}" >> "$PUBLISH_TRACE" ;;
  *) exit 99 ;;
esac
MOCK
chmod +x "$tmp/bin/docker"
publish() { bash "$repo/scripts/publish-images.sh" "$sha"; }
tag_cpu="cpu-$sha"
tag_gpu="gpu-$sha"
cp "$repo/deploy/images.env" "$tmp/manifest.before"
reject_push_denied() {
  touch "$tmp/INJECT_DENY_PUSH"
  : > "$PUBLISH_TRACE"
  reject 'sem autorização de escrita' publish
  [[ ! -s $PUBLISH_TRACE ]]
  ! grep -q '^OPENVMS_IMAGE_' "$tmp/error" || exit 1
  rm -- "$tmp/INJECT_DENY_PUSH"
}
reject_push_denied
touch "$tmp/INJECT_TOKEN_NO_PUSH"
: > "$PUBLISH_TRACE"
reject 'token sem a ação push' publish
[[ ! -s $PUBLISH_TRACE ]]
! grep -q '^OPENVMS_IMAGE_' "$tmp/error" || exit 1
rm -- "$tmp/INJECT_TOKEN_NO_PUSH"
touch "$tmp/INJECT_GPU_PUSH"
: > "$PUBLISH_TRACE"
reject "push de $tag_gpu" publish
! grep -q '^OPENVMS_IMAGE_' "$tmp/error" || exit 1
[[ $(<"$PUBLISH_TRACE") == "$(printf 'build cpu\nbuild gpu\npush %s\npush %s' "$tag_cpu" "$tag_gpu")" ]]
cmp "$tmp/manifest.before" "$repo/deploy/images.env"
rm -- "$tmp/INJECT_GPU_PUSH"
: > "$PUBLISH_TRACE"
publish > "$tmp/resume"
[[ $(<"$PUBLISH_TRACE") == "$(printf 'build gpu\npush %s\npull %s\npull %s' "$tag_gpu" "$PUBLISH_CPU" "$PUBLISH_GPU")" ]]
printf 'OPENVMS_IMAGE_SOURCE=%s\nOPENVMS_IMAGE_CPU=%s\nOPENVMS_IMAGE_GPU=%s\n' \
  "$sha" "${refs[cpu]}" "${refs[gpu]}" > "$tmp/pins"
cmp "$tmp/pins" "$tmp/resume"
cmp "$tmp/manifest.before" "$repo/deploy/images.env"
reject_push_denied # Também falha se ambos os pins já existem.
touch "$tmp/INJECT_root"
: > "$PUBLISH_TRACE"
reject "tag existente $tag_cpu inválida" publish
[[ ! -s $PUBLISH_TRACE ]]
! grep -q '^OPENVMS_IMAGE_' "$tmp/error" || exit 1
rm -- "$tmp/INJECT_root"
printf 'Publicação: parcial, retomada e tag inválida verificadas.\n'
