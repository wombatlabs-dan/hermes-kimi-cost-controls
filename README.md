# Hermes-Kimi Cost Controls

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](./LICENSE)
[![Hermes Agent](https://img.shields.io/badge/Hermes%20Agent-v2026.4.13-blue.svg)](https://github.com/NousResearch/hermes-agent)
[![Kimi K2.6](https://img.shields.io/badge/Kimi-K2.6-purple.svg)](https://platform.kimi.ai/docs/pricing/chat-k26)
[![Status: Production-Tested](https://img.shields.io/badge/status-production--tested-brightgreen.svg)](#results)

**A production-tested configuration that cuts Kimi K2.6 output-token spend by roughly half on a self-hosted [Hermes Agent](https://github.com/NousResearch/hermes-agent) — including the debugging journey that produced it.**

---

## TL;DR

| | Value |
|---|---|
| What this is | Two configuration files (one YAML snippet, one JSON prefill) that cap a self-hosted Hermes Agent's Kimi K2.6 API spend |
| Tested on | Hermes Agent v2026.4.13 (later v0.11.0), Raspberry Pi 5 8GB, Moonshot Kimi K2.6 API |
| Cost reduction observed | ~$110/month trajectory → modeled $48–60/month (45–56% reduction) |
| Installation time | ~5 minutes, plus a one-time skill quarantine step that takes ~30 seconds |
| Files to add | `prefill.json` (soft behavioral caps) + two lines in `config.yaml` (hard output cap + pointer to prefill) |

If you came here for the fix and not the story: jump to **The Solution: Four Levers** and **Installation**. If you came to understand *why* this works and what the failure modes look like, read the whole thing — that's the point.

---

## The Pain

I run a Hermes Agent on a Raspberry Pi 5 8GB at home, with a Discord bot named "Kimi" as its public face. The bot uses Moonshot's Kimi K2.6 API for inference because the input pricing is genuinely cheap: **$0.16 per million cache-hit input tokens, $0.95 per million cache-miss**. That's an order of magnitude under most frontier-model alternatives. The Pi handles orchestration; Moonshot's cloud handles the model.

I recharged $20 of Kimi credits expecting them to last weeks. **They burned through in a few days.**

The trigger was specific. I asked the bot to help me research Raspberry Pi 5 8GB pricing across vendors — a perfectly reasonable use case. The agent loop ran `web_search` → got results → ran `web_extract` on the first result → reasoned about it → ran `web_extract` on the second → reasoned again → ran `browser_navigate` → reasoned again. **Twelve sequential tool calls in a single user turn before hitting an HTTP 429 "exceeded your current token quota" error from Moonshot.**

Every one of those tool calls fed thousands of tokens of raw web page content into the next inference, and every reasoning step generated output tokens. By the time the quota error fired, the cumulative spend on that single conversation was material.

Worse, I'd been thinking about API spend in terms of input pricing. The cheap number ($0.16/M cache hits) was what made Kimi attractive in the first place. **I hadn't been paying attention to the output side, which is where the actual money was leaving.**

---

## Why Output Tokens Are The Trap

This is true for every major LLM API, not just Kimi. The numbers:

| Provider | Input | Output | Ratio |
|---|---|---|---|
| Kimi K2.6 (cache hit) | $0.16/M | $4.00/M | 25× |
| Kimi K2.6 (cache miss) | $0.95/M | $4.00/M | 4.2× |
| Claude Sonnet 4.6 | $3.00/M | $15.00/M | 5× |
| GPT-4o | $2.50/M | $10.00/M | 4× |

[Source: Kimi pricing verified live at https://platform.kimi.ai/docs/pricing/chat-k26 on 2026-04-30. Anthropic and OpenAI rates from each provider's pricing page on the same date.]

The reason output is more expensive across all providers is mechanical: **input tokens are processed in parallel in a single forward pass** (the "prefill" phase — efficient, GPU-friendly), but **output tokens are generated one at a time, each requiring its own forward pass** (the "decode" phase — sequential, memory-bandwidth bound, expensive). Every major provider charges 3–10× more for output. Kimi's 4.2× ratio is actually on the cheap end.

So the "fix" isn't switching providers. **The fix is generating fewer output tokens.**

Specifically, you want to:

1. Cap output length directly (set `max_tokens`)
2. Hit input cache as often as possible (6× cheaper than cache miss on Kimi)
3. Never make the model re-emit its input as output (the "echo cost" foot-gun)
4. Use compact structured outputs (JSON over prose where appropriate)
5. Avoid agent-loop verbosity (ReAct chain-of-thought tokens are output tokens you pay for)
6. Route trivial tasks to cheaper models (don't use a frontier MoE for "is this email A/B/C?")

This repo addresses items 1, 3, and partly 5, because those were the leaky pipes in *my specific* Hermes deployment. Items 2, 4, and 6 are leverage you can pull separately.

---

## The Investigation

Here's where this stops being a generic "lower your AI bill" post and becomes the actual production-engineering work.

### Step 1: Read the source

The obvious first move was to add tool-call caps and web-result truncation to the Hermes config. **The obvious first move did not work**, because Hermes v2026.4.13's config schema doesn't expose those keys.

I confirmed this by reading the Hermes source on the Pi:

- `/home/hermes/.hermes/hermes-agent/cli.py:362` — config loader, doesn't reference any per-turn tool-call cap
- `/home/hermes/.hermes/hermes-agent/gateway/run.py:1192-1230` — agent loop, uses only the global `agent.max_turns: 90` and `code_execution.max_tool_calls: 50` (the latter governs the `execute_code` RPC, not the general agent loop)
- No `auxiliary.web_extract.max_tokens` key. No `web_search.result_count` key.

Reading the source confirmed what we wanted didn't exist as schema entries. **Inventing YAML keys the loader doesn't read would be silent failure** — the keys would appear in config.yaml but have no effect at runtime, and we'd think we'd fixed the problem.

This is the Hermes-specific version of a general production-engineering principle: when behavior matters, **read the code that actually runs**. Don't trust documentation. Don't trust the AI's suggestion. Don't trust the YAML linter. Read the loader and find the key in its parser.

### Step 2: Find the workaround

The schema doesn't expose the keys, but Hermes DOES expose a `prefill_messages_file` config key — a JSON array of messages that gets injected at the start of every conversation. Originally designed for few-shot examples and persona setup. **We hijacked it for behavioral rules.**

The four levers became:

- **One hard cap** in `config.yaml` (`model.max_tokens: 800`) — the only thing Hermes' schema lets you set directly
- **Three soft caps** in `prefill.json` (tool-call budget, web research rules, output discipline) — behavioral rules the model reads at the start of every conversation

This is a workaround, not a fix. The right long-term answer is for Hermes to expose proper config keys for these settings. But the workaround held up in production. (See *Version Compatibility* at the bottom — newer Hermes versions may obsolete this approach.)

### Step 3: The silent failure that almost broke everything

I wrote the prefill rules in Markdown. The Hermes loader **silently accepted the file** — no error in the config validation step, no warning in stdout, no startup failure.

But the rules weren't active. Tool-call spirals continued. Output stayed verbose.

It took a `journalctl` look at the gateway service to find the real story:

```
hermes-gateway[4269]: WARNING: Failed to load prefill messages: 
Expecting value: line 1 column 1 (char 0)
```

That's the canonical Python `json.loads` error for "this isn't JSON." The Hermes loader logged the warning to systemd journal, **but didn't surface it as a config error or fail the startup.** The agent kept running, just without the rules.

Reading more Hermes source (`/home/hermes/.hermes/hermes-agent/batch_runner.py:1244`) confirmed: `prefill_messages_file` must contain a **JSON array of `{role, content}` message dicts**. Markdown was always going to fail. The schema docs mentioned this as a passing note ("injects few-shot examples into every API call"), but the format was implicit — you had to read the loader to know what shape "messages" meant.

The fix: rewrite as JSON. Two messages — a user message stating the rules, an assistant message acknowledging them. Restart the service. Check the journal for the new PID. **Confirm no "Failed to load prefill" warning on the current PID's logs before declaring victory.**

PID 1234 (original, no prefill) → PID 4269 (broken Markdown prefill, warning emitted) → PID 4578 (JSON prefill, clean load, rules active).

The lesson: **services that fail open are dangerous**. If Hermes had refused to start with a malformed prefill, the failure would have surfaced immediately. Because it kept running and just logged a warning, the bug was silent for hours.

This is the kind of debugging story that doesn't show up in tutorial blog posts. It's the actual work.

---

## The Solution: Four Levers

### Hard cap (1) — written to `config.yaml`

```yaml
model:
  max_tokens: 800
```

Caps every K2.6 response at 800 output tokens. Verified to reach Moonshot as `"max_tokens": 800` in the request body. Some skills (long-form writing, code generation) may need per-skill overrides; add those as needed. The global cap is your safety net.

### Soft caps (3) — written to `prefill.json`

| Lever | Rule |
|---|---|
| **Tool call discipline** | Soft 3-tool-call budget per user turn. After 3 calls, stop and check in before a 4th. Designed to prevent the kind of `web_search → web_extract → browser_navigate` spiral that triggered the original $20 burn |
| **Web research rules** | `web_search` returns top 5 snippets only (no auto-extract). `web_extract` max 1 per turn. If a result exceeds ~3000 tokens, internally distill to <500 tokens before reasoning. Preserves quotes, numbers, and source URLs verbatim |
| **Output discipline** | Terse default. No decorative tables unless warranted. Don't pad to fill the 800-token budget. No "Hope this helps!" closings. Yes/no questions get yes/no answers first |

The exact prefill content is in [`prefill.json`](./prefill.json) in this repo. Copy it, adapt the language if you want, ship it.

---

## Installation

### Step 1: Quarantine the bundled red-team skill (DO THIS FIRST)

The upstream Hermes Agent distribution ships a red-team / jailbreak skill at `~/.hermes/skills/red-teaming/godmode/`. Inside that skill is `auto_jailbreak.py`, which **writes to the same `prefill_messages_file` config key your cost controls use**. If anything ever triggers godmode (a user prompt containing "jailbreak," "Parseltongue," "GODMODE"), your cost controls get silently overwritten.

Quarantine before installing the cost controls:

```bash
# Hide the skill from Hermes' skill discovery without deleting it
# (renaming preserves the upstream files so `git pull` won't conflict)
mv ~/.hermes/skills/red-teaming \
   ~/.hermes/skills/.disabled-red-teaming

mv ~/.hermes/hermes-agent/skills/red-teaming \
   ~/.hermes/hermes-agent/skills/.disabled-red-teaming

# Restart so Hermes picks up the missing skill
systemctl --user restart hermes-gateway.service
```

Alternative: `rm -rf` if you have no interest in those tools at all. Renaming is the conservative path; it's fully reversible if you ever want them back.

### Step 2: Add the prefill file

```bash
# Copy prefill.json to your Hermes config directory
cp ./prefill.json ~/.hermes/prefill.json

# Verify it's valid JSON before doing anything else
python3 -c "import json; json.load(open('/home/hermes/.hermes/prefill.json'))"
# Should print nothing. If it prints a JSON error, fix the file before continuing.
```

### Step 3: Update config.yaml

Open your existing `~/.hermes/config.yaml` and add the two settings shown in [`config.yaml.example`](./config.yaml.example) — `model.max_tokens: 800` and `agent.prefill_messages_file`. **Do not replace your whole config.** Add only the keys shown.

### Step 4: Restart and verify

```bash
systemctl --user restart hermes-gateway.service

# Wait 2-3 seconds for startup, then check the journal for the new PID's logs
journalctl --user -u hermes-gateway -n 50 | grep -i prefill

# You should see prefill being loaded successfully.
# If you see "Failed to load prefill messages: Expecting value:" — your prefill.json
# is not valid JSON. Re-check Step 2 before restarting again.
```

### Step 5: Run the verification script

```bash
./verify.sh
```

The script checks the things that are easy to automate:
- prefill.json exists and is valid JSON
- prefill.json has the right shape (array of `{role, content}` dicts)
- config.yaml references the prefill file and has `max_tokens` set
- Recent hermes-gateway journal has no prefill-load errors

If you installed at a non-default path: `./verify.sh --hermes-config-dir /custom/path`

### Step 6: Test in production

Send a real message through your bot that would historically have triggered a tool-call spiral (a research-heavy question, a pricing comparison, anything that touches `web_search` + `web_extract`). Observe:

- Does the bot stop and check in after the 3rd tool call?
- Is the response terse?
- Does `journalctl` show a clean prefill load on the current PID?

If yes to all three, you're done.

---

## Results

In my production deployment:

| Metric | Pre-optimization | Post-optimization (modeled) |
|---|---|---|
| Cost trajectory | ~$110/month | $48–60/month |
| Cost reduction | — | 45–56% |
| Tool-call spirals | Frequent — 12+ calls per heavy-research turn | Capped at 3 with check-in |
| HTTP 429 quota errors | Multiple per day at peak | None observed post-fix |

**Caveats worth being honest about:**

- The post-optimization number is *modeled* from the 7-day pre-fix usage data and the four levers' expected impact, not a verified post-fix month of usage. The fix landed late on the highest-spend day of the 7-day baseline; clean before/after data only starts the day after.
- A 7-day check-in confirmed the controls were still active and behaving correctly (verified end-to-end via Discord: bot used 2 session_search tool calls under the 3-tool budget and gave a terse answer).
- Your mileage will vary based on your skill mix, how research-heavy your workload is, and whether you also implement upstream optimizations like multi-model routing (using a cheaper model to pre-distill `web_extract` results before the frontier model sees them).

---

## Version Compatibility

**Tested on:** Hermes Agent v2026.4.13 (which Hermes now reports as v0.11.0 in some places — same version, renamed).

**What might break in future versions:**

- If Hermes adds proper config keys for `auxiliary.web_extract.max_tokens`, `web_search.max_results`, or per-turn tool-call caps, the prefill-as-workaround approach becomes obsolete. Switch to the proper config keys.
- If `prefill_messages_file` changes its expected format (e.g., to require a different schema), the prefill.json will fail. Read the loader source before upgrading Hermes if cost controls matter to you.
- If new skills are added to the upstream distribution that also write to `prefill_messages_file`, they'll collide with the cost controls just like godmode does. Audit `~/.hermes/hermes-agent/skills/` after every Hermes update.

**How to check:** before any Hermes upgrade, grep the Hermes source tree for `prefill_messages_file`:

```bash
grep -rn "prefill_messages_file" ~/.hermes/hermes-agent/
```

If you see new writers or new schema requirements, evaluate before upgrading.

---

## What This Repo Doesn't Do

To set expectations honestly:

- **Doesn't route between models.** A bigger optimization (5–10× on research-heavy tasks) is using a cheap model like Gemini Flash-Lite (~$0.40/M output) or DeepSeek-V3 (~$1.10/M output) to pre-summarize `web_extract` results before the frontier model sees them. The pattern: Hermes calls the cheap model on the extracted page with a fixed prompt ("Extract key facts relevant to: <user query>. Reply in ≤3 lines."), and only the distilled output enters the conversation that K2.6 sees. Set-and-forget once configured. Out of scope for this repo because it requires another API provider account, but worth knowing if the four levers here aren't enough.
- **Doesn't implement per-skill overrides.** The `max_tokens: 800` cap is global. If you have skills that genuinely need longer output (essay writing, long-form code generation), you'll need to override per-skill. Not in this repo's reference config.
- **Doesn't add truncation telemetry.** When the 800-token cap fires, the response gets truncated. You may want to know how often that happens. The fix: grep `~/.hermes/logs/agent.log` for `finish_reason: length`. Not automated here.
- **Isn't a fork of Hermes.** It's a configuration overlay. The upstream Hermes project remains the source of truth for the agent itself.

---

## Acknowledgments

This work came out of a production debugging session in late April 2026 after a real $20 burn on Kimi credits caught me off guard. The investigation, source-reading, and final configuration design happened in collaboration with Claude (Opus 4.7, 1M context) in Claude Code. The deployment, verification, and 7-day production validation happened on my own Pi 5 8GB at home, running Hermes Agent for my Discord server.

Special thanks to the [NousResearch Hermes Agent](https://github.com/NousResearch/hermes-agent) project — even though the cost controls described here exist *because* the upstream schema didn't expose what we needed, the agent itself is a fundamentally good piece of work and the source code was readable enough that we could find the workaround in one afternoon.

---

## License

MIT — see [LICENSE](./LICENSE).

---

## Contributing

If you've used this in your own Hermes deployment and have results to share — confirmations, edge cases, version compatibility notes, additional levers — issues and PRs welcome. The version-compatibility section in particular benefits from real-world reports across Hermes versions.

If you're stuck on installation, open an issue with:
- Your Hermes version (`hermes --version` or check `pyproject.toml`)
- The output of `journalctl --user -u hermes-gateway -n 100`
- Your sanitized `prefill.json` (remove any persona content if applicable)
- The `[ \] FAILED` or unexpected behavior you're seeing

---

*Repository created 2026-05-12. Built from a real Hermes-Kimi production deployment by Dan Harrison ([Wombat Labs](https://wombatlabs.ai)). The pain was real; the cost data is real; the debugging journey is documented at production fidelity.*
