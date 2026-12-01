# OpenVMS contributor instructions

## Read the code graph at the start of every session

Before touching code, load the `code-review-graph` knowledge graph (stored in `.code-review-graph/`, gitignored):

1. `code-review-graph status` — confirm the graph exists and note the build commit.
2. If the build commit differs from `git rev-parse HEAD`, run `code-review-graph update` first (incremental re-parse of changed files).
3. Use the graph instead of blind grep when exploring:
   - `code-review-graph architecture` — module/community overview.
   - `code-review-graph search "<symbol>"` / `query` — find symbols and call relationships.
   - `code-review-graph impact <file-or-symbol>` — blast radius before changing anything.
   - `code-review-graph detect-changes` — change-impact report for the working tree.

## Publish both Docker images for each source change

1. Commit and push the source changes on the PR branch. Leave HEAD at the
   complete, clean source revision to be delivered, including the current
   base of `main`.
2. Log in with `docker login ghcr.io`. Run
   `bash scripts/publish-images.sh "$(git rev-parse HEAD)"` as the release
   operator before merging. The publisher builds both `linux/amd64` variants
   from `Dockerfile.ghcr` target `api` with the pinned preview setting, sets
   source/revision/Dockerfile SHA-256 labels, publishes version tags without
   overwriting them, and verifies both public digests. A retry reuses any
   existing tag only after verifying it. Serialize runs for the same revision.
3. On the same branch, add one final commit that updates only
   `OPENVMS_IMAGE_SOURCE`, `OPENVMS_IMAGE_CPU`, and `OPENVMS_IMAGE_GPU` in
   `deploy/images.env` with the output of the publisher. Never change the
   source between builds and the pins commit.
4. Before merging, require `image-manifest` and `recovery` on `main` in GitHub
   branch protection and require the branch to be up to date. Wait for candidate verification and the disposable
   Docker CPU installation/recovery plus NVIDIA Compose checks. Report NVENC
   as untested unless verified on NVIDIA hardware.
5. Merge without squash or rebase so the delivered source commit remains
   reachable from `main`. The post-push check verifies the merged manifest.

See [Installation](README.md#installation) for the installer commands.
