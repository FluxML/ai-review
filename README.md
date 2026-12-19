# ai-review

Automated, advisory review of pull requests and triage of new issues in the FluxML
organization, run from a maintainer's machine with Claude Code. It comments; it never
approves, merges, pushes or closes.

## How it works

A Julia service polls GitHub every 10 minutes; nothing calls into the host.

- **Pull requests**, from everyone: one review per head commit, 15 minutes after the last
  push. Drafts, bots and PRs labelled `no-ai` are skipped. Each PR gets one comment, updated
  when it is reviewed again (at most 3 times).
- **Issues**: one triage comment on each new issue: possible duplicates, whether it is
  already fixed, a reproduction when allowed, where to look, missing information, labels.
- **Models**: Sonnet by default. Opus for large diffs, sensitive paths (per-repo globs in
  the config), the `breaking` label, or when Sonnet asks for a deeper look.
- **Code execution**: the agent has a `run` tool that executes Julia in a throwaway
  container with the PR head or the merge base installed, for benchmarks and reproductions.
  Members' code runs straight away; outside contributors' code only after a maintainer
  approves the commit's workflow runs (the click that releases Buildkite CI), or adds the
  `ai-run` label to an issue.
- **Budget**: the bot keeps its estimated share under 30% of each 5-hour and weekly window
  of the subscription, and pauses when total use passes 70%. Usage comes from the
  rate-limit events in Claude Code's output; if those disappear, the bot stops.
- **Rules**: package-specific review rules belong in that package's `AGENTS.md`, which the
  bot reads from the base branch.

## Safety

The agent never has a shell next to the token, and nothing it writes is posted unchecked.

- The reviewer container (rootless Podman, `--userns=nomap`, read-only, no capabilities)
  holds Claude Code, the read-only checkout and the token, which arrives as a Podman
  secret. Its tools are Read, Grep, Glob and `run`, under `--restricted`, with no MCP
  servers or settings from the PR. `CLAUDE.md` and `.claude/` in the PR are renamed, and
  symlinks become plain files.
- `run` executes in a second container with no token and no network, capped in cores,
  memory and time; the reviewer reaches it through a Unix socket, not the network.
  Dependencies are installed beforehand through a proxy that allows only the Julia package
  servers and GitHub; the install container has no DNS and no other route out.
- The agent returns JSON; the poller writes the comment, removes @mentions, images, HTML and
  links outside GitHub and Julia sites, and refuses to post anything containing a
  credential-shaped string.
- The GitHub App has contents and actions read, pull requests and issues write. Nothing
  secret is stored on GitHub.

## Setup on the host

Needs Linux, rootless Podman (with NVIDIA's container toolkit for GPU runs), juliaup, git.

```sh
git clone https://github.com/FluxML/ai-review ~/ai-review
cd ~/ai-review && julia +release --project -e 'using Pkg; Pkg.instantiate()'
for c in reviewer runner proxy; do podman build -t ai-review-$c containers/$c; done
claude setup-token                                # then:
printf %s "$TOKEN" | podman secret create claude_token -
mkdir -p ~/.config/ai-review && cp config.example.toml ~/.config/ai-review/config.toml
bin/ai-review setup && bin/ai-review refresh      # proxy, network, shared Julia depot
bin/ai-review review FluxML/Flux.jl#1234          # one shadow review, to check everything
cp systemd/* ~/.config/systemd/user/ && systemctl --user daemon-reload
systemctl --user enable --now ai-review.service ai-review-refresh.timer
```

For GPU runs: `sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml`.

Optional, as root:

- Pin benchmark runs to the cores in `runner.cpuset` (less noisy timings): delegate the
  cpuset controller with `systemctl edit user@.service`, adding `[Service]` and
  `Delegate=cpu cpuset io memory pids`, then log out and back in.
- Ubuntu's AppArmor profile for `pasta` refuses Podman's signal to stop it, so removing the
  last container on the internal network logs `kill network process: permission denied`.
  It is harmless (the proxy keeps that network up), and the packaged profile has no local
  override to fix it in.

## Operating it

- `bin/ai-review status --probe`: usage, the bot's estimated share, whether it is paused.
- `journalctl --user -u ai-review -f`: what it is doing.
- State, logs and shadow reviews live in `~/.local/state/ai-review`.
- With `mode.post = false` (shadow mode) reviews go to files, and to `mode.shadow_repo` if
  set, for grading before anything is posted publicly.
