#!/usr/bin/env python3
"""Checks a command or a file access before an AI agent runs it.

Three answers: deny (a human does it), ask (a human approves it), pass (no opinion: the agent's
own permission rules still apply). It stops accidents. It is not a security boundary: a script can
hide anything from it. The boundary is the credentials the agent holds (docs/ai-governance.md).

Claude Code calls it as a PreToolUse hook (.claude/settings.json), with the call as JSON on stdin.
Any other agent or wrapper: guard.py --check '<command>'   exits 0 pass, 3 ask, 2 deny.

Every decision goes to $OCHOCAST_AGENT_LOG (default .agent-audit.jsonl at the repository root):
the program and the rule, never the arguments, which may hold secrets.
"""
import datetime
import json
import os
import re
import shlex
import subprocess
import sys

ROOT = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
PASS, ASK, DENY = 0, 1, 2
NAMES = {PASS: "pass", ASK: "ask", DENY: "deny"}

# Same files as .gitignore, plus where the tools keep their credentials. tfvars hold no secret here.
SECRET = re.compile(
    r"(^|/)(\.env|[^/]*\.env|[^/]*\.tfstate(\.[^/]*)?|[^/]*tfplan|kubeconfig[^/]*|talosconfig[^/]*"
    r"|secrets-raw[^/]*|sealed-secrets-key[^/]*|id_(rsa|ed25519|ecdsa)|\.netrc|\.pgpass)$"
    r"|(^|/)\.(kube|ssh|talos)/|(^|/)\.config/(scw|gh|rclone)/|(^|/)\.aws/credentials"
    r"|(^|/)\.local/share/ochocast-onprem/|(^|/)compose/backups(/|$)")
PROTECTED = re.compile(r"(^|/)\.claude(/|$)|(^|/)infra/agent(/|$)|(^|/)tests/agent-guard\.sh$|(^|/)\.agent-audit\.jsonl$")
SECRET_OUTPUT = re.compile(r"kubeconfig|talosconfig|password|secret|token|storage_keys|access_key", re.I)
SECRET_VAR = re.compile(r"\$\{?!?[A-Z_]*(SECRET|TOKEN|PASSWORD|ACCESS_KEY|API_KEY|DSN)[A-Z_]*", re.I)

# Programs that may name a secret file without showing what is in it.
NO_CONTENT = {"ls", "test", "[", "[[", "chmod", "stat", "mkdir", "touch", "tofu", "terraform", "kubectl", "helm",
              "talosctl", "docker", "export", "cd"}
READERS = {"cat", "less", "more", "head", "tail", "grep", "rg", "ls", "stat", "wc", "diff", "test", "[", "cd", "find", "jq"}
WRAPPERS = {"command", "exec", "!", "then", "do", "else", "elif", "if", "while",
            "until", "{", "builtin"}
RUNNERS = {"env", "timeout", "gtimeout", "sudo", "doas", "xargs", "nice", "stdbuf", "time", "nohup", "setsid", "caffeinate", "watch", "flock"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "fish"}
INTERPRETERS = {"python", "python3", "node", "perl", "ruby"}
KNOWN = SHELLS | INTERPRETERS | {"cat", "printenv", "echo", "printf", "curl", "wget", "psql", "pg_dump", "pg_dumpall", "pg_restore",
                                 "redis-cli", "valkey-cli", "rclone", "aws", "rm", "argocd", "kubeseal", "ssh", "eval", "source"}


class Findings:
    def __init__(self):
        self.level, self.reason, self.programs = PASS, "", []

    def add(self, level, reason):
        if level > self.level:
            self.level, self.reason = level, reason


def positionals(args, valued=()):
    """Arguments without options. `valued` options take the next argument as their value."""
    out, skip = [], False
    for a in args:
        if skip:
            skip = False
        elif a.startswith("-") and a != "-":
            skip = a in valued
        else:
            out.append(a)
    return out


def has(args, *flags):
    return any(a == f or a.startswith(f + "=") for a in args for f in flags)


def tofu(args, f, redirected):
    pos = positionals(args, ("-var", "-var-file", "-target", "-replace", "-exclude", "-parallelism", "-lock-timeout", "-state",
                             "-out", "-backend-config"))
    sub, rest = (pos[0], pos[1:]) if pos else ("", [])
    norm = [re.sub("^--", "-", a) for a in args]
    if sub == "destroy" or (sub == "apply" and has(norm, "-destroy")):
        f.add(DENY, "destroying infrastructure is done by a human")
    elif sub == "apply":
        if has(norm, "-auto-approve") or not rest:
            f.add(DENY, "apply only a saved plan a human has read: tofu plan -out=<file>.tfplan, then tofu apply <file>.tfplan")
        else:
            f.add(ASK, "applies an infrastructure plan (billable)")
    elif sub == "state":
        verb = rest[0] if rest else ""
        if verb == "pull":
            f.add(DENY, "the state holds passwords and keys")
        elif verb not in ("list", ""):
            f.add(ASK if verb == "show" else DENY, "state " + verb + " reads or rewrites the state")
    elif sub == "output":
        shown = [r for r in rest if SECRET_OUTPUT.search(r)]
        if shown and redirected:
            f.add(ASK, "writes a secret output to a file")
        elif shown or (has(norm, "-json") and not rest):
            f.add(DENY, "prints secret outputs; redirect one to a file outside the repository")
    elif sub == "show" and has(norm, "-json"):
        f.add(DENY, "show -json prints secret values")
    elif sub == "force-unlock" or (sub == "workspace" and rest[:1] == ["delete"]):
        f.add(DENY, sub + " is done by a human")
    elif sub in ("import", "taint", "untaint", "console", "refresh") or (sub == "workspace" and rest[:1] in (["new"], ["select"])) \
            or (sub == "init" and has(norm, "-migrate-state", "-reconfigure", "-force-copy")):
        f.add(ASK, sub + " changes or reads the state")


def kubectl(args, f):
    valued = ("-n", "--namespace", "--context", "--kubeconfig", "--cluster", "--user", "-s", "--server", "-l", "--selector",
              "-f", "--filename", "-o", "--output", "-c", "--container", "--as")
    pos = positionals(args, valued)
    verb, rest = (pos[0], pos[1:]) if pos else ("", [])
    if any(a.startswith("--as") for a in args):
        f.add(ASK, "acts as another user")
    kinds = [k.split("/")[0].split(".")[0] for r in rest for k in r.split(",")]
    if verb == "get":
        fmt = next((a for i, a in enumerate(args) if a.startswith(("-o", "--output"))), None)
        if any(k in ("secret", "secrets") for k in kinds) and fmt and not re.search(r"(name|wide)$", " ".join(args[args.index(fmt):][:2])):
            f.add(DENY, "prints the content of a Secret; list names only")
        if has(args, "--raw"):
            f.add(ASK, "raw API request")
    elif verb == "config":
        if "--raw" in args:
            f.add(DENY, "prints cluster credentials")
        elif rest[:1] and rest[0] not in ("view", "current-context", "get-contexts", "get-clusters"):
            f.add(ASK, "changes which cluster commands act on")
    elif verb == "create" and kinds[:1] == ["secret"]:
        f.add(DENY, "a human creates Secrets: the agent does not handle their values")
    elif verb == "create" and kinds[:1] == ["token"]:
        f.add(DENY, "prints a cluster token")
    elif verb == "delete" and (has(args, "--all", "-A", "--all-namespaces", "-f", "--filename", "-k", "--kustomize") or any(
            k in ("ns", "namespace", "namespaces", "pvc", "persistentvolumeclaim", "persistentvolumeclaims", "pv", "persistentvolume",
                  "persistentvolumes", "secret", "secrets", "crd", "customresourcedefinition", "customresourcedefinitions",
                  "statefulset", "statefulsets", "sts", "application", "applications", "node", "nodes") for k in kinds)):
        f.add(DENY, "deleting data, Secrets or whole resources is done by a human")
    elif verb == "rollout" and rest[:1] in (["status"], ["history"]):
        pass
    elif any(a.startswith("--dry-run") and a not in ("--dry-run=none",) for a in args):
        pass
    elif verb not in ("", "describe", "logs", "top", "version", "explain", "api-resources", "api-versions", "wait", "diff",
                      "cluster-info", "kustomize", "auth", "events", "help", "completion"):
        f.add(ASK, "kubectl " + verb + " changes or enters the cluster")


def helm(args, f):
    pos = positionals(args, ("-n", "--namespace", "--kube-context", "--kubeconfig", "-f", "--values", "--set", "--set-string", "--version"))
    sub, rest = (pos[0], pos[1:]) if pos else ("", [])
    if sub in ("uninstall", "delete", "un", "del"):
        f.add(DENY, "uninstalling a release is done by a human")
    elif sub == "get" and rest[:1] and rest[0] in ("values", "manifest", "all"):
        f.add(DENY, "prints the release's Secrets and values")
    elif sub in ("install", "upgrade", "rollback", "test", "push", "registry", "plugin"):
        f.add(ASK, "helm " + sub + " changes a cluster or a registry")


def scw(args, f):
    pos = [a for a in positionals(args, ("-p", "--profile", "-o", "--output", "-c", "--config")) if "=" not in a]
    reads = any(p in ("list", "get", "wait", "version", "help", "info") for p in pos)
    if pos[:1] in (["config"], ["init"], ["login"]) or "kubeconfig" in pos or pos[:3] == ["object", "config", "get"] \
            or (pos[:1] == ["secret"] and "access" in pos):
        f.add(DENY, "shows or changes Scaleway credentials")
    elif any(p in ("delete", "terminate", "purge", "reset", "revoke") for p in pos):
        f.add(DENY, "deleting cloud resources is done by a human")
    elif pos[:1] == ["iam"] and not reads:
        f.add(DENY, "changing cloud access is done by a human")
    elif pos and not reads:
        f.add(ASK, "changes a cloud resource (billable)")


def docker(args, f):
    pos = positionals(args, ("-f", "--file", "-p", "--project-name", "--env-file", "--profile", "--context", "-H", "--host"))
    if pos[:1] == ["compose"]:
        sub = pos[1] if len(pos) > 1 else ""
        if sub in ("down", "rm") and any(re.fullmatch(r"--volumes(=true)?|-[a-z]*v[a-z]*", a) for a in args):
            f.add(DENY, "deletes the data volumes")
        elif sub == "config" and not has(args, "--quiet", "-q", "--services", "--images", "--volumes"):
            f.add(DENY, "prints the passwords of compose/.env; use --quiet")
        elif sub in ("exec", "run", "push"):
            f.add(ASK, "enters a container or publishes an image")
    elif pos[:2] in (["volume", "rm"], ["volume", "prune"], ["system", "prune"]):
        f.add(DENY, "deletes data volumes")
    elif pos[:1] in (["inspect"], ["exec"], ["push"], ["login"], ["context"]) or pos[:2] == ["container", "inspect"]:
        f.add(ASK, "docker " + pos[0] + " may show secrets, enter a container or publish an image")


def current_branch(args):
    where = next((args[i + 1] for i, a in enumerate(args[:-1]) if a == "-C"), ".")
    done = subprocess.run(["git", "-C", where, "symbolic-ref", "--short", "-q", "HEAD"], capture_output=True, text=True, timeout=5)
    return done.stdout.strip()


def git(args, f):
    pos = positionals(args, ("-C", "-c", "--git-dir", "--work-tree"))
    if pos[:1] != ["push"]:
        return
    refs = [r for p in pos[2:] for r in [p.lstrip("+").split(":")[-1].replace("refs/heads/", "")]]
    if has(args, "--force", "-f", "--force-with-lease", "--delete", "-d", "--mirror", "--all") or any(p.startswith(("+", ":")) for p in pos[2:]):
        f.add(DENY, "rewriting or deleting remote branches is done by a human")
    elif has(args, "--tags", "--follow-tags") or any(re.match(r"(refs/tags/|v[0-9])", r) for r in refs) or "tag" in pos[2:3]:
        f.add(DENY, "pushing a tag publishes a release: done by a human")
    elif any(r in ("main", "master", "production") for r in refs) or (
            (not refs or "HEAD" in refs) and current_branch(args) in ("main", "master", "production")):
        f.add(DENY, "main and production change through a reviewed pull request")
    else:
        f.add(ASK, "publishes commits")


def gh(args, f):
    pos = positionals(args, ("-R", "--repo", "-X", "--method", "-f", "-F", "--field", "--raw-field", "-q", "--jq", "-H", "--header",
                             "--json", "-L", "--limit"))
    a, b = (pos + ["", ""])[:2]
    if (a, b) in (("pr", "merge"), ("repo", "delete"), ("auth", "token")) or (a == "release" and b not in ("list", "view", "download", "")) \
            or (a == "api" and any(re.search(r"/(merge|merges|reviews|releases|secrets)(/|$)", x) for x in pos[1:]) and len(args) > 2
                and any(re.match("-X|--method|-f|-F|--field|--raw-field|--input", x) for x in args)) or a in ("secret", "ssh-key", "gpg-key") \
            or (a == "pr" and b == "review" and has(args, "--approve", "-a")):
        f.add(DENY, "gh " + a + " " + b + " is done by a human: an agent does not merge, approve or handle credentials")
    elif a == "api":
        method = next((args[i + 1].upper() for i, x in enumerate(args[:-1]) if x in ("-X", "--method")), None)
        method = method or next((re.sub("^(-X|--method=)", "", x).upper() for x in args if re.match("-X.|--method=", x)), None)
        sends = any(re.match("-f|-F|--field|--raw-field|--input", x) for x in args)
        if method not in (None, "GET") or (sends and method is None):
            f.add(ASK, "changes something on GitHub")
    elif a and b not in ("list", "view", "checks", "diff", "status", "watch", "download", "checkout", "clone", ""):
        f.add(ASK, "changes something on GitHub")


def talosctl(args, f):
    sub = (positionals(args, ("-n", "--nodes", "-e", "--endpoints", "--talosconfig", "--context")) + [""])[0]
    if sub in ("reset", "kubeconfig", "gen", "config", "wipe"):
        f.add(DENY, "talosctl " + sub + " erases nodes or handles credentials")
    elif sub not in ("", "version", "health", "services", "service", "logs", "dmesg", "members", "memory", "stats", "time"):
        f.add(ASK, "talosctl " + sub + " reads or changes the nodes")


def check_words(words, f, redirected, depth):
    """One simple command, as words without its redirections."""
    while words:
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*\+?=.*", words[0], re.S):
            words = words[1:]
        elif words[0] in WRAPPERS:
            words = words[1:]
            while words and words[0].startswith("-"):
                words = words[1:]
        elif os.path.basename(words[0]) in RUNNERS and len(words) > 1:
            if words[0] in ("sudo", "doas"):
                f.add(ASK, "runs as root")
            # Their options may take a value, so jump to the first program the guard knows.
            rest = words[1:]
            for w in rest:
                if re.search(r"\s", w):  # env -S 'tofu destroy', watch 'kubectl ...'
                    check_command(w, f, depth + 1)
            known = next((i for i, w in enumerate(rest) if os.path.basename(w) in DISPATCH or os.path.basename(w) in KNOWN), None)
            if known is not None:
                words = rest[known:]
            else:
                while rest and (rest[0].startswith("-") or re.fullmatch(r"[0-9.]+[smhd]?", rest[0])):
                    rest = rest[1:]
                words = rest
        else:
            break
    if not words:
        return
    if words[0].startswith(("$", "`")):
        f.add(ASK, "the program is hidden in a variable")
    prog, args = os.path.basename(words[0]), words[1:]
    sub = next((a for a in args if re.fullmatch(r"[a-z][a-z-]*", a)), "")
    f.programs.append((prog + " " + sub).strip() if prog in DISPATCH or prog in ("gh", "git") else prog)

    if prog in SHELLS:
        for i, a in enumerate(args):
            if re.fullmatch(r"-[a-z]*c", a) and i + 1 < len(args):
                return check_command(args[i + 1], f, depth + 1)
        rest = positionals(args, ("-o", "-O"))
        if rest:
            return check_words(rest, f, redirected, depth)
        return f.add(ASK, "a shell reads its commands from somewhere the guard cannot see")
    if prog == "eval":
        return check_command(" ".join(args), f, depth + 1)
    if prog in ("source", "."):
        return check_words(args, f, redirected, depth) if args and not SECRET.search(args[0]) else f.add(DENY, "loads a secret file")
    if prog in INTERPRETERS and any(a in ("-c", "-e", "-") for a in args) \
            and re.search(r"tofu|terraform|kubectl|helm|\bscw\b|talosctl|environ|getenv|process\.env|tfstate|kubeconfig|subprocess|os\.system",
                          " ".join(args)):
        f.add(ASK, "inline code that may run guarded commands or read credentials")
    if prog == "ssh":
        f.add(ASK, "runs commands on another machine")
    if prog in ("printenv",) or (prog in ("env", "set", "export", "declare") and not [a for a in args if a not in ("-p", "-x", "-px")]):
        f.add(DENY, "prints environment variables, credentials included")
    if prog in ("echo", "printf") and any(SECRET_VAR.search(a) for a in args):
        f.add(DENY, "prints a credential")
    if prog in ("curl", "wget") and any(re.search(r"api\.scaleway\.com|:6443|:50000", a) for a in args):
        f.add(ASK, "calls a cloud or cluster API directly")
    if prog in ("psql", "pg_dump", "pg_dumpall", "pg_restore", "mysql", "redis-cli", "valkey-cli"):
        f.add(ASK, "reads or changes application data")
    if (prog == "rclone" and args[:1] and args[0] in ("delete", "purge", "deletefile", "cleanup", "rmdirs")) \
            or (prog == "aws" and ({"rm", "rb"} & set(args) or any(a.startswith("delete-") for a in args))):
        f.add(DENY, "deletes stored objects")
    elif prog in ("rclone", "aws"):
        f.add(ASK, "reads or changes stored objects")
    if prog == "rm" and any(re.fullmatch(r"-[a-zA-Z]*[rR][a-zA-Z]*|--recursive", a) for a in args) \
            and any(a.startswith(("/", "~", "..", "$")) or a in (".", "*") for a in args):
        f.add(ASK, "deletes a directory outside the current one")
    if re.search(r"(^|/)(platform/install|onprem/(install-k3s|deploy|load))\.sh$", words[0]) or (
            prog in ("install-k3s.sh",)) or re.fullmatch(r"(\./)?(install|deploy|load)\.sh", words[0]):
        f.add(ASK, "installs or changes a cluster")
    if prog == "argocd":
        verbs = positionals(args)
        f.add(DENY if "delete" in verbs else PASS if {"get", "list", "diff", "history"} & set(verbs) else ASK, "argocd changes what is deployed")
    if prog == "kubeseal" and has(args, "--recovery-unseal"):
        f.add(DENY, "decrypts sealed Secrets")

    handler = DISPATCH.get(prog)
    if handler is tofu:
        tofu(args, f, redirected)
    elif handler:
        handler(args, f)


DISPATCH = {"tofu": tofu, "terraform": tofu, "kubectl": kubectl, "helm": helm, "scw": scw, "docker": docker, "podman": docker,
            "git": git, "gh": gh, "talosctl": talosctl}


def program_of(words):
    for w in words:
        if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", w, re.S) and w not in WRAPPERS and w not in ("sudo", "env"):
            return os.path.basename(w)
    return ""


def check_paths(words, targets, f):
    prog = program_of(words)
    before = True
    for word in words:
        if before and (re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", word, re.S) or os.path.basename(word) == prog):
            before = os.path.basename(word) != prog
            # An assignment, or the program itself: running the guard is not changing it.
            continue
        path = re.sub(r"^(-{1,2})?[A-Za-z_-]*(=@?|@)", "", word)
        if SECRET.search(path) and not path.endswith(".example") and prog not in NO_CONTENT:
            f.add(DENY, "reads, copies or publishes a secret file")
        # Running the guard or its tests is fine, changing them is not.
        runs = prog in ("python3", "bash", "sh", "guard.py", "agent-guard.sh") or (prog == "git" and {"diff", "log", "show", "status", "blame"} & set(words))
        if PROTECTED.search(path) and prog not in READERS and not runs:
            f.add(DENY, "the agent does not change its own guard, settings or audit log")
    for op, path in targets:
        if PROTECTED.search(path) and ">" in op:
            f.add(DENY, "the agent does not change its own guard, settings or audit log")
        if SECRET.search(path) and not path.endswith(".example") and "<" in op:
            f.add(DENY, "reads a secret file")


def check_command(command, f, depth=0):
    if depth > 5:
        return f.add(ASK, "nested too deep to check")
    text = command.replace("\\\n", " ")
    for inner in re.findall(r"`([^`]*)`", text):
        check_command(inner, f, depth + 1)
    lexer = shlex.shlex(text.replace("\n", " ; "), posix=True, punctuation_chars=True)
    lexer.whitespace_split, lexer.commenters = True, ""
    try:
        tokens = list(lexer)
    except ValueError:
        return f.add(ASK, "the guard cannot parse this command")
    words, targets, pending = [], [], None
    for t in tokens + [";"]:
        if pending:
            targets.append((pending, t))
            pending = None
        elif t and set(t) <= set("<>&|") and ("<" in t or ">" in t):
            if words and words[-1].isdigit():
                words.pop()
            pending = t
        elif t and set(t) <= set("();&|"):
            if words or targets:
                # Copied to a file, not shown: stdout only, and not to the terminal.
                redirected = any(op in (">", ">>") and not p.startswith(("/dev/", "&")) for op, p in targets)
                check_paths(words, targets, f)
                check_words(words, f, redirected, depth)
            words, targets = [], []
        else:
            for inner in re.findall(r"\$\((.*)\)", t, re.S):
                check_command(inner, f, depth + 1)
            words.append(t)


def check_file(tool, path, f):
    real = os.path.realpath(os.path.join(ROOT, os.path.expanduser(path)))
    if any(SECRET.search(p) for p in (path, real)) and not path.endswith(".example"):
        f.add(DENY, "secret file")
    if tool != "Read" and any(PROTECTED.search(p) for p in (path, real)):
        f.add(DENY, "the agent does not change its own guard, settings or audit log")


def audit(call, f):
    line = {"time": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
            "session": call.get("session_id", ""), "tool": call.get("tool_name", ""),
            "programs": f.programs, "decision": NAMES[f.level], "reason": f.reason}
    with open(os.environ.get("OCHOCAST_AGENT_LOG") or os.path.join(ROOT, ".agent-audit.jsonl"), "a") as log:
        log.write(json.dumps(line) + "\n")


def decide(call):
    f, tool, data = Findings(), call["tool_name"], call["tool_input"]
    if tool == "Bash":
        check_command(data["command"], f)
    elif tool in ("Read", "Edit", "Write", "NotebookEdit"):
        check_file(tool, data.get("file_path") or data["notebook_path"], f)
    audit(call, f)
    return f


def main():
    if sys.argv[1:2] == ["--check"] and len(sys.argv) == 3:
        f = decide({"tool_name": "Bash", "tool_input": {"command": sys.argv[2]}})
        print((NAMES[f.level] + ": " + f.reason) if f.reason else NAMES[f.level])
        return {PASS: 0, ASK: 3, DENY: 2}[f.level]
    f = decide(json.load(sys.stdin))
    if f.level != PASS:
        print(json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse", "permissionDecision": NAMES[f.level],
            "permissionDecisionReason": "Agent guard: " + f.reason + " (docs/ai-governance.md)"}}))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as error:  # Anything unexpected blocks the call (exit 2) instead of letting it through.
        print("Agent guard failed, so the call is blocked: " + type(error).__name__, file=sys.stderr)
        sys.exit(2)
