# ai-review

Automated, advisory review of pull requests and triage of new issues in the FluxML
organization, run from a maintainer's machine with their Claude subscription. It comments;
it never approves, merges, pushes or closes. Comments go out under the maintainer's own
account (or a GitHub App), and each starts with a banner saying it is AI-generated and not
necessarily checked by a human.

## How it works

A Julia service polls GitHub every 10 minutes; nothing calls into the host. It watches every
non-archived FluxML repository except this one, plus JuliaML/MLUtils.jl, JuliaML/MLCore.jl and
JuliaGraphs/GraphNeuralNetworks.jl.

- **Pull requests**, from everyone: the bot reviews the latest state of a PR once it has
  had no pushes for 30 minutes, never individual commits. Drafts and bots' PRs are
  skipped. Each PR gets one comment, updated when a later state is reviewed;
  re-reviews wait 1, 2, 4, … hours after the previous one, at most a day, up to 10 per PR.
- **Issues**: one triage comment on each new issue: possible duplicates, whether it is
  already fixed, a reproduction when allowed, where to look, missing information, labels.
- **Models**: Sonnet by default. Opus for large diffs, sensitive paths (per-repo globs in
  the config), the `breaking` label, or when Sonnet asks for a deeper look. Both run at
  `xhigh` effort (`models.effort` in the config).
- **Code execution**: the agent has a `run` tool that executes Julia in a throwaway
  container with the PR head or the merge base installed, for benchmarks and reproductions.
  GPU runs use the package and CUDA resolved together in one environment.
  Between polls the service keeps these fresh: it updates the package registry hourly, so a
  review resolves the newest releases allowed by the PR's compat bounds; refreshes the shared
  depot nightly, updating the tools environment (CUDA, cuDNN, BenchmarkTools, Chairmarks); and
  rebuilds the images weekly on fresh base images. The Julia minor version and the Claude CLI
  version are pinned in the Containerfiles.
  Every author's code runs, on CPU and on the GPU when it is free; set
  `runner.run_code_for = "members"` to run only code by members of the repository's
  organization.
- **Budget**: the bot keeps its estimated share under 30% of each 5-hour and weekly window
  of the subscription, and pauses when total use passes 70%. Usage comes from the
  rate-limit events in Claude Code's output; if those disappear, the bot stops.
- **Rules**: package-specific review rules belong in that package's `AGENTS.md`, which the
  bot reads from the base branch.

## Asking for a review

To have a PR reviewed or an issue triaged now, for example one open before the bot started,
a draft, or a PR you want looked at again:

- comment `/ai-review review` on it, or
- on the bot's machine, run `bin/ai-review trigger FluxML/Flux.jl#2887` (or the link of the
  PR or issue; several at once are fine).

The running service picks up a comment at its next poll (within 10 minutes) and reacts 👀;
`trigger` starts within 15 seconds, or after the reviews already running. A requested review
skips the quiet period and the other selection rules, but not the budget gate or the security
check of outsiders' code. It is not run for closed threads or repositories the bot does not
watch, nor when the same commit was reviewed after the request; the comment then gets a 😕.
If GitHub is unavailable, the request stays queued and is tried again at the next polls, up
to 5 times.
As with feedback, only the instance owner's comments count.

## Feedback on a review

When a review or triage gets something wrong, reply on the PR or issue with a comment that
starts with the command:

```
/ai-review feedback The second finding is wrong: `foo` is defined in src/bar.jl.
```

The bot opens an issue here, labelled `review-feedback`, with your text and the AI comment as
it was, and reacts 🚀 to your comment. The issue's link to the thread also shows up in the
thread's timeline. Only the instance owner's comments count, since the bot posts under their
account (when it posts as the App, list the maintainers in `feedback.from`).

## Several maintainers

Any maintainer can run an instance with their own subscription, posting under their own
account. Instances share no server and no credentials; they coordinate through GitHub, so
that each PR state is reviewed and each issue triaged once:

- `instances.toml` lists the instances. Add yourself to it in a pull request.
- Every comment carries a hidden marker naming the instance, the commit it reviewed and how
  many reviews that instance has posted on the PR. Only markers from listed accounts count,
  so nobody can block a review by posting a fake one.
- For each PR or issue, every instance computes the same order of the instances that cover
  the repo. The first one goes after the quiet period, and each next one waits 20 minutes
  longer. The others take over only if it is down or out of budget, and a PR stays with one
  instance, so its comment is updated in place.
- An instance skips a PR state another instance has reviewed and an issue it has triaged,
  and counts their reviews towards the cap and the wait between reviews. It checks again
  before starting and before posting.

## Safety

The agent never has a shell next to the token, and nothing it writes is posted unchecked.

- The reviewer container (rootless Podman, `--userns=nomap`, read-only, no capabilities)
  holds Claude Code, the read-only checkout and the token, which arrives as a Podman
  secret. Its tools are Read, Grep, Glob and `run`, under `--restricted`, with no MCP
  servers or settings from the PR. `CLAUDE.md` and `.claude/` in the PR are renamed, and
  symlinks become plain files.
- `run` executes in a second container with no token and no network, capped in cores,
  memory and time; the reviewer reaches it through a Unix socket, not the network.
  A seccomp profile stricter than Podman's default refuses namespaces, mounts and the
  kernel keyring, and a sandbox is stopped when its review's files pass `runner.max_job_gb`.
  Anyone's PR code can run there, so the remaining risk is a container escape through a
  kernel, Podman or NVIDIA driver bug; GPU runs are more exposed, since NVIDIA's hooks need a
  writable root and the driver is reachable.
  Dependencies are installed beforehand through a proxy that allows only the Julia package
  servers and GitHub; the install container has no DNS and no other route out.
- The agent returns JSON; the poller writes the comment, removes @mentions, images, HTML and
  links outside GitHub and Julia sites, and refuses to post anything containing a
  credential-shaped string.
- Posting as the maintainer uses a fine-grained token that can only read code and CI
  results and write comments and labels on the reviewed repos; the agent never sees it. The
  bot restores the maintainer's subscription to each thread after commenting, so their
  notifications don't change. Posting as the App needs the same permissions on the App.
  Nothing secret is stored on GitHub.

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
systemctl --user enable --now ai-review.service
```

To post as yourself, create a fine-grained token at
https://github.com/settings/personal-access-tokens/new: resource owner FluxML, all
repositories (or, if `github.repos` lists some, those plus FluxML/ai-review for feedback
issues), permissions **Issues** and **Pull requests** read and write, **Contents**,
**Commit statuses** and **Actions** read-only (fine-grained tokens can't read check runs, so
the bot reads workflow runs instead). Save it with
`(umask 077; cat > ~/.config/ai-review/github-token)`, paste, Ctrl-D. The organization must
allow fine-grained tokens (organization settings, Personal access tokens). A fine-grained
token belongs to one organization, so make one more for each other organization in
`github.repos` (JuliaML, JuliaGraphs: the repos listed, same permissions) and list their
files in `github.token_files`.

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
- `bin/ai-review trigger REF...`: review or triage these now, through the running service
  (see [Asking for a review](#asking-for-a-review)). `bin/ai-review review REF` instead runs
  one review in the foreground, in shadow mode.
- State, logs and shadow reviews live in `~/.local/state/ai-review`.
- With `mode.post = false` (shadow mode) reviews go to files, and to `mode.shadow_repo` if
  set, for grading before anything is posted publicly.
