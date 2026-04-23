# Claw

A Limbo-native coding agent that runs inside the Inferno OS emulator. Claw talks to an LLM through [`llmfs`](https://github.com/caerwynj/llmfs) (mounted at `/n/llm`), reads and writes files in the 9P namespace, and invokes tools by emitting JSON blocks the agent loop parses and executes.

Think of it as a thin, 9P-flavoured cousin of Claude Code: the agent thinks in files, and every external service — chat, auth, secondary LLMs — shows up as a mount somewhere in `/n` or `/mnt`.

## Requirements

- Inferno OS with the emulator built (`inferno64`).
- `llmfs` installed and an `OPENROUTER_API_KEY` (or equivalent) available at `$home/orkey`.

## Build

From an Inferno shell with this directory as the working copy:

```
mk
```

This produces `dis/claw.dis` using the standard Inferno `mkdis` rules in `mkfile`.

## Run

The `setup` script mounts `llmfs` at `/n/llm` and makes the local `lib` and `dis` directories visible as `/lib` and `/dis` (see `namespace`):

```
. setup
claw
```

`claw` will read an active connection id from `/n/llm/clone`, load the system prompt from `/lib/claw/SOUL.md` and tool docs from `/lib/claw/tools.md`, discover skills under `/lib/claw/skills/`, and drop you at a `>` prompt.

Prompt shortcuts:

- Plain text — sent to the model as a user turn.
- `!cmd` — run `cmd` locally via Inferno `sh` (does not go to the model).
- `/skillname [args]` — inject a user-invocable skill's body into the next user turn.
- `exit` or `quit` — leave the loop.

## Tools

The agent invokes tools by emitting a fenced JSON block:

    ```json
    {"name": "shell", "arguments": {"command": "ls /n"}}
    ```

Available tools: `read`, `write`, `edit`, `multi_edit`, `shell`, `ls`, `glob`, `grep`, `skill`. One call per turn; the tool result is fed back as the next user message wrapped in `<tool_result>…</tool_result>`.

See `lib/claw/tools.md` for argument details.

## Skills

Skills are markdown files with YAML frontmatter under `lib/claw/skills/`. Each carries a `name`, `description`, `trigger`, and `user-invocable` flag. The agent sees a one-line index of all skills in the system prompt and pulls a skill's full body into context on demand via the `skill` tool — or the user pulls one in directly with `/name`.

Current skills:

- **shell** — Inferno `sh(1)` idioms: pipelines, redirection, namespace commands.
- **hget** — fetch HTTP/HTTPS pages.
- **llmfs** — open a second LLM connection for sub-queries.
- **ircfs** — drive IRC as a filesystem.
- **factotum** — work with the auth agent without leaking secrets.
- **registry** — service discovery on `/mnt/registry`.

## Layout

```
claw.b              # agent source (Limbo)
mkfile              # build rules
setup               # namespace + llmfs bootstrap
namespace           # binds ./lib -> /lib, ./dis -> /dis
lib/claw/
    SOUL.md         # system prompt: identity and working style
    tools.md        # tool reference included in the prompt
    skills/*.md     # on-demand capability guides
dis/claw.dis        # compiled module (produced by mk)
transcript.log      # every prompt sent to the model (append-only)
```

## Customising the agent

- Edit `lib/claw/SOUL.md` to change identity, tone, or hard limits.
- Add a skill by dropping a new `name.md` into `lib/claw/skills/` with the frontmatter block — it is picked up on next startup.
- `max_context` is read from `/n/llm/info`; older history is dropped when the estimated token count (≈ chars / 3) exceeds the limit.
