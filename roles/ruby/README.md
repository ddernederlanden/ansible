# ruby

Role that downloads the model files the `ruby` compose project serves, using
the ruby-gfx906 image's own `ruby pull` (resumable, sha256-verified) so large
GGUF downloads stay idempotent. The compose project
(`roles/docker_compose/templates/ruby/`) only serves what this role has placed
in the models dir; run this role before `docker_compose` on a host that does
not have the files yet.

## What it does

1. Ensures the models dir (`ruby_models_dir`) exists, owned by
   `ruby_uid:ruby_gid` (the uid the container runs as, so downloads land with
   the right ownership). No-op when `ruby_models` is empty.
2. For each model in `ruby_models`, runs `docker run --rm <image> pull <model>
   --dry-run`, which reports what is missing without downloading anything.
3. Only when a dry-run does not report "nothing downloaded", runs the real
   `pull` (as `ruby_uid:ruby_gid`) to download the files and record them in
   `ruby-models.json`. When the files are already present and verified the
   dry-run says "nothing downloaded" and the pull is skipped, so re-runs are
   no-ops.

`ruby pull` is the image's own downloader: it resumes partial downloads,
verifies sha256, and for a card-aware model also fetches the vision projector
and MTP head. The role hand-rolls none of that.

## Usage

```
ansible-playbook -i inventories/production/ playbooks/ruby.yml -l franky
```

Run it before `playbooks/docker_compose.yml` on a fresh host; on a host that
already has the model files it is a fast no-op.

| Variable | Default | Purpose |
| --- | --- | --- |
| `ruby_image` | `ghcr.io/g0ldd1/ruby-gfx906:2.2.4` | Image used for the model downloads; renovate-tracked. The compose server pins the same image in its template. |
| `ruby_models` | `[]` | `ruby pull` aliases to manage (e.g. `qwen4`); empty means no downloads. |
| `ruby_models_dir` | `/opt/compose/ruby/models` | Where model files live; bind-mounted at `/models` in the container. Keep in sync with the compose project's models volume. |
| `ruby_uid` | `2002` | uid the container and the download run as; matches the `ai-agent` account. |
| `ruby_gid` | `2002` | gid the container and the download run as. |

The model files are large (tens of GB); the first run downloads them and later
runs are no-ops. `ruby pull` verifies sha256, so a corrupted or partial file is
re-fetched rather than trusted.

## Tested

### 2026-12-28: franky (bare metal, gfx906)

- Inventory: `franky` resolves from the static `baremetal.yml` when `-i` points
  at the `inventories/production/` directory; host vars (models, uid/gid,
  compose project) resolve as declared.
- Model download idempotency: `ruby pull qwen4 --dry-run` on franky reports
  "nothing downloaded" when the files are present and sha256-verified (an
  earlier real `pull qwen4` was a 0s no-op, exit 0, trusting the record). The
  role skips the real pull on that signal, so re-runs download nothing.
- Image pin: `ghcr.io/g0ldd1/ruby-gfx906:2.2.3` resolves to the same digest as
  the `:latest` image already running on franky, so the pin introduces no
  version drift.
- Compose template: renders with the pinned defaults and passes
  `docker compose config`.

Live deployment confirmed on franky (2026-12-28): the stack comes up as
`ai-agent` (uid/gid 2002) with the video/render GIDs, `g9-server` finds the
gfx906 card over ROCm, loads Qwen4-35B-A3B (ctx 230000, vision projector, MTP
head) and answers `/v1/models` on :8080.

Gotcha this surfaced: Docker resolves `group_add` names against the image's
group file, not the host's, and the ruby image has no `render` group, so the
container failed to start on the name. The template passes host GIDs via the
`ruby_group_add` hook (default `44`, `992`).
