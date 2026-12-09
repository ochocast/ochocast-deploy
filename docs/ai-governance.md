# AI governance

**Draft, not adopted.** It becomes the policy when the owner below is named and has approved it.

It covers two things: the AI agents that work on this repository or deploy from it, and the AI features
of the platform a deployment runs. The rules agents read are in [`AGENTS.md`](../AGENTS.md).

## Who answers for what

| Role | Who | Does |
|---|---|---|
| AI owner | to assign | approves this page, the inventory and any new AI use; reviews it every quarter |
| Approver of a deployment | to assign, per environment | reads the plans, approves each change, holds the budget |
| Secret holder | to assign, per environment | creates and rotates Secrets; gives and withdraws the agent's credentials |
| Data contact | to assign | answers questions on personal data and subtitles |

One person may hold several roles. The approver of a production change is not the person who asked the
agent for it.

## What AI is in use

| AI | Where | Sees | Status |
|---|---|---|---|
| Coding and deployment agents | a developer's machine, this repository | code, configuration, command output. With a cloud-hosted model, all of that goes to the model's provider | allowed under this page |
| Automatic subtitles (speech to text, Whisper) | an application feature, run in the cluster by the `transcript` worker | the audio of videos | **deployed by this template since chart 0.5.0** (`transcription.enabled`: off in the chart, on in the Scaleway and on-prem examples, offered by default in `AGENTS.md`); the conditions below are not checked yet: meet them, or keep it off, before real users |

Nothing else is approved. Add a line here, with the owner's approval, before using another AI service or
sending it any data. Choose a model provider with the owner: where data is processed, how long it is kept,
and whether it trains models.

## What an agent may do

| Action | Agent | Person |
|---|---|---|
| Read code and docs, run tests, lint, plan | does it | |
| Edit files, commit on a branch | does it | reviews |
| Push a branch, open a pull request | does it once approved | approves |
| Apply a saved plan, install or upgrade, change a cluster | does it once approved | reads the plan, approves each one |
| Merge, approve, push to `main` or `production`, publish a release | no | does it |
| Delete infrastructure, data, volumes, backups, releases | prepares the command | runs it |
| Create, read or rotate secrets; change cloud access (IAM) | no | does it |
| Read users' content or personal data | no | only with a reason, recorded |

There is no "full autonomy" mode.

## What enforces it

Strongest first. Only the first layer is a security boundary.

### 1. Credentials

What the agent cannot reach, it cannot break. Before an agent deploys anything:

- **Its own cloud project**, with no production resource or data in it.
- **Its own Scaleway IAM application**, limited to that project, with an API key that expires (a day or
  less) and no IAM permission. `datastores/` and `sfu-support/` create API keys, so a person applies them.
- **A spend limit**: project quotas as the ceiling, plus a budget alert to the approver. Check which limits
  your provider really enforces; an alert does not stop spending.
- **Its own Kubernetes identity**, limited to its namespaces, without `get` on Secrets. Not the
  administrator kubeconfig. Installing the platform needs an administrator, so a person does that step.
- **Its own GitHub identity** that can push branches but not merge; `main` and `production` protected, with
  a review required from someone else.
- **No production credentials on the machine** it runs on: files, environment or a logged-in tool.

Withdraw all of it when the task ends.

### 2. The guard

[`infra/agent/guard.py`](../infra/agent/guard.py) reads each command or file access before it runs, refuses
what the table above keeps for people and asks before what needs approval. `.claude/settings.json` runs it
in Claude Code and blocks the call if the guard fails. `tests/agent-guard.sh` checks its answers.

It prevents accidents. It does not replace the first layer:

- it reads the command, not what a script or program does once started;
- it covers the shell and file tools of Claude Code, not MCP servers or other tools, and other agents only
  if they call it (`--check`);
- where nobody can answer (unattended or scheduled runs), "ask" is a refusal: no push, no apply;
- it lives on the agent's machine. For a deployment, have an administrator install the same settings as
  managed settings.

### 3. Written rules

`AGENTS.md`. An agent may misread them, so nothing important rests on them alone.

## Records

The guard writes each decision to `.agent-audit.jsonl` (not committed): time, session, program, answer and
rule, never the arguments. A file read refused by a permission rule of `.claude/settings.json` does not reach
it. For a deployment, copy it off the machine with the plans, the approvals and the
final report. Cloud and cluster audit logs are the record that counts. Retention: to decide.

## If something goes wrong

1. **Stop:** end the session and revoke the agent's API key, Kubernetes identity and GitHub token.
2. **Protect:** suspend Argo CD synchronisation if a bad change is in Git; keep the logs.
3. **Assume exposure:** rotate any secret the agent could have read.
4. **Tell** the AI owner, and the data contact if personal data may be involved.
5. **Learn:** record what happened, then add the missing case to the guard and its test.

## Before automatic subtitles reach real users

| Requirement | Why |
|---|---|
| The model runs on infrastructure you control, or the provider is approved above | audio is users' voices |
| The worker accepts only authenticated requests, only from your storage, over HTTPS | it fetches files on demand |
| The model is pinned to a version, and that version is recorded | results change with it |
| Viewers see that subtitles are automatic | they contain mistakes |
| The video's owner can correct, replace or remove them, and refuse them for a video | a wrong transcript can harm someone |
| Subtitles have the same access rules as the video, search included | a transcript is the video in text |
| Deleting a video deletes its audio, subtitles and search entries | no orphan copies |
| Speakers are told their speech is transcribed | to check with the data contact |

**To check with someone qualified, not settled here:** the legal basis, information to speakers and
retention under the GDPR, and whether a transparency duty of the EU AI Act applies to these subtitles.

## Status

| Control | State |
|---|---|
| Agent rules (`AGENTS.md`) | drafted |
| Guard, settings, test | drafted |
| Test run in CI | `agent-guard` job in `.github/workflows/ci.yml` |
| Roles | not assigned |
| Agent credentials and project | not created; no infrastructure code for them in this repository yet |
| Branch protection | to confirm on each copy of this repository |
| Spend limit | not set |
| Subtitle requirements | not checked, while the Scaleway and on-prem examples turn subtitles on |
