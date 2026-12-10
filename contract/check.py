#!/usr/bin/env python3
"""Checks an Ochocast application checkout against this template's infrastructure contract.

The template follows the application's main branch instead of pinning a commit: it only has to
change when the application changes what a deployment must provide. This script finds those
changes. It reads, from the application's source:

- every setting (environment variable) each component reads,
- the images it builds (Dockerfiles),
- the PostgreSQL extensions its migrations create,

and compares them with contract/ochocast.toml. Anything the contract does not know fails the check:
a new setting, a new image, a new extension. Each needs a decision, written in the contract:

- "chart": the template provides it (the chart, Compose and on-premises give it a value);
- "default": the application's default fits every deployment, nobody has to set it;
- "dev": only read in local development or tests.

A new setting that deployments must give, a new image or a new extension is an infrastructure
change: the template provides it, and the contract version goes up (docs/versions.md).

usage: contract/check.py <path to the ochocast checkout> [--json]
Exit status: 0 compatible, 1 something the contract does not know, 2 usage error.
"""
import json
import os
import re
import sys

try:
    import tomllib
except ImportError:  # Python < 3.11 (Ubuntu 22.04): the subset of TOML contract/ochocast.toml uses.
    tomllib = None

HERE = os.path.dirname(os.path.abspath(__file__))
STATUSES = {"chart", "default", "dev"}

# Where each component's settings are read, and how.
COMPONENTS = {
    "backend": (["backend/src"], (".ts",)),
    "ffmpeg-worker": (["ffmpegServer/src"], (".ts",)),
    "transcript": (["ffmpegServer/transcript"], (".py",)),
    "sfu": (["sfuServer"], (".go",)),
    "live-recorder": (["liveRecoder"], (".go",)),
    # env.sh writes the settings the browser gets; the code reads them with getEnv('REACT_APP_...').
    "frontend": (["frontend/env.sh", "frontend/src"], (".sh", ".ts", ".tsx")),
}
SKIP_DIRS = {"node_modules", "dist", "test", "tests", "testing", "__tests__", "e2e", "archive", "mocks"}
SKIP_FILE = re.compile(r"(\.spec\.tsx?|\.test\.tsx?|_test\.go|test_[^/]*\.py|\.e2e-spec\.ts|\.stories\.tsx?)$")

PATTERNS = {
    ".ts": [
        r"process\.env\.([A-Z][A-Z0-9_]+)",
        r"process\.env\[\s*['\"]([A-Z][A-Z0-9_]+)['\"]\s*\]",
        # Nest's ConfigService: config.get<number>('X'), configService.getOrThrow('X').
        r"(?i:\w*(?:config|cfg)\w*)\s*\.\s*get(?:OrThrow)?\s*(?:<[^()]*?>)?\s*\(\s*['\"]([A-Z][A-Z0-9_]+)['\"]",
        r"\.getOrThrow\s*(?:<[^()]*?>)?\s*\(\s*['\"]([A-Z][A-Z0-9_]+)['\"]",
    ],
    ".go": [
        r"\bos\.(?:Getenv|LookupEnv)\(\s*\"([A-Z][A-Z0-9_]+)\"",
        r"\b[a-zA-Z]*[eE]nv[A-Za-z]*\(\s*\"([A-Z][A-Z0-9_]+)\"",
    ],
    ".py": [
        r"os\.environ\.get\(\s*\"([A-Z][A-Z0-9_]+)\"",
        r"os\.environ\[\s*\"([A-Z][A-Z0-9_]+)\"\s*\]",
        r"os\.getenv\(\s*\"([A-Z][A-Z0-9_]+)\"",
    ],
    ".sh": [r"\$\{?(REACT_APP_[A-Z0-9_]+)"],
}
PATTERNS[".tsx"] = PATTERNS[".ts"]
# Names read through a helper: required('X'), positiveInteger('X', 7200), envBool("X")... Any call
# whose first argument is an UPPER_CASE string, when a word of the function's name (camelCase or
# snake_case) says it reads a setting: env, int, integer, number, bool, required, optional,
# setting, config (and their plurals or longer forms: environment, boolean, settings...). Whole
# words, so Println("DONE") or endpoint('X') are not settings.
HELPER_CALL = re.compile(r"\b([A-Za-z_$][\w$]*)\s*(?:<[^()]*?>)?\s*\(\s*['\"`]([A-Z][A-Z0-9_]+)['\"`]")
HELPER_WORD = re.compile(r"^(?:env|envs|environment|int|ints|integer|integers|num|number|numbers|"
                         r"bool|boolean|required|optional|setting|settings|config|configs|configuration)$")
HELPER_EXTS = (".ts", ".tsx", ".go")


def reads_setting(function):
    words = re.findall(r"[A-Z]?[a-z0-9]+|[A-Z]+(?![a-z])", function)
    return any(HELPER_WORD.match(word.lower()) for word in words)
# Helpers defined in the file itself whose parameter is the setting's name, whatever they are called:
# const seconds = (name: string, fallback: number) => Number(process.env[name] || fallback);
# function flag(key) { return process.env[key] === 'true' }; func durationEnv(name string) ... os.Getenv(name)
LOCAL_HELPER = re.compile(
    r"(?:\b(?:const|let)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:async\s*)?\(\s*([A-Za-z_$][\w$]*)"
    r"|\bfunction\s+([A-Za-z_$][\w$]*)\s*(?:<[^()]*?>)?\s*\(\s*([A-Za-z_$][\w$]*)"
    r"|\bfunc\s+([A-Za-z_]\w*)\s*\(\s*([A-Za-z_]\w*)\s+string)")


def local_helpers(text):
    """Names of functions in this file that read the setting named by their first parameter."""
    found = set()
    for match in LOCAL_HELPER.finditer(text):
        name, param = next((match.group(i), match.group(i + 1)) for i in (1, 3, 5) if match.group(i))
        body = text[match.end():match.end() + 400]
        reads = (rf"process\.env\[\s*{re.escape(param)}\s*\]", rf"os\.(?:Getenv|LookupEnv)\(\s*{re.escape(param)}\s*\)")
        if any(re.search(r, body) for r in reads):
            found.add(name)
    return found


# String lists of setting names the code then reads with process.env[name].
TS_NAME_LIST = re.compile(r"(?:const|let)\s+[A-Z_]*(?:SETTINGS|VARS|ENV|NAMES)[A-Z_]*\s*=\s*\[([^\]]*)\]", re.S)


def files(app, roots, exts):
    for root in roots:
        path = os.path.join(app, root)
        if os.path.isfile(path):
            yield path
            continue
        for directory, dirs, names in os.walk(path):
            dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
            for name in names:
                full = os.path.join(directory, name)
                if name.endswith(exts) and not SKIP_FILE.search(full):
                    yield full


def names_in(text, ext):
    """{setting name: offset of its first read} in one source file."""
    names = {}
    for pattern in PATTERNS[ext]:
        for match in re.finditer(pattern, text):
            names.setdefault(match.group(1), match.start())
    if ext in HELPER_EXTS:
        helpers = local_helpers(text)
        for match in HELPER_CALL.finditer(text):
            if reads_setting(match.group(1)) or match.group(1) in helpers:
                names.setdefault(match.group(2), match.start())
    if ext in (".ts", ".tsx"):
        for match in TS_NAME_LIST.finditer(text):
            for name in re.findall(r"['\"]([A-Z][A-Z0-9_]+)['\"]", match.group(1)):
                names.setdefault(name, match.start())
    return names


def settings(app):
    found = {}
    for component, (roots, exts) in COMPONENTS.items():
        names = {}
        for path in files(app, roots, exts):
            text = open(path, encoding="utf-8", errors="replace").read()
            for name, offset in names_in(text, os.path.splitext(path)[1]).items():
                line = text.count("\n", 0, offset) + 1
                names.setdefault(name, f"{os.path.relpath(path, app)}:{line}")
        found[component] = names
    return found


def dockerfiles(app):
    out = set()
    for directory, dirs, names in os.walk(app):
        dirs[:] = [d for d in dirs if d not in SKIP_DIRS | {".git", "dev-tools", "build-tools", "docs", "playwright"}]
        for name in names:
            if name == "Dockerfile" or name.startswith("Dockerfile."):
                out.add(os.path.relpath(os.path.join(directory, name), app))
    return out


def extensions(app):
    out = {}
    for path in files(app, ["backend/src"], (".ts",)):
        text = open(path, encoding="utf-8", errors="replace").read()
        for match in re.finditer(r"CREATE EXTENSION(?: IF NOT EXISTS)?\s+\"?([A-Za-z0-9_-]+)\"?", text, re.I):
            out.setdefault(match.group(1), os.path.relpath(path, app))
        # uuid_generate_v4() needs uuid-ossp even though no migration creates it.
        if "uuid_generate_v4" in text:
            out.setdefault("uuid-ossp", os.path.relpath(path, app))
    return out


def load_contract(path):
    if tomllib:
        with open(path, "rb") as f:
            return tomllib.load(f)
    data, table = {}, None
    table = data
    for raw in open(path, encoding="utf-8"):
        line = raw.split(" #")[0].strip() if not raw.lstrip().startswith("#") else ""
        if not line:
            continue
        if line.startswith("["):
            table = data
            for part in line.strip("[]").split("."):
                table = table.setdefault(part, {})
            continue
        key, value = (x.strip() for x in line.split("=", 1))
        table[key] = json.loads(value)
    return data


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) != 1 or not os.path.isdir(os.path.join(args[0], "backend")):
        print(__doc__.strip().splitlines()[-2], file=sys.stderr)
        return 2
    app = args[0]
    contract = load_contract(os.path.join(HERE, "ochocast.toml"))
    problems, stale = [], []

    found = settings(app)
    for component, names in found.items():
        known = contract.get("settings", {}).get(component, {})
        for name, status in known.items():
            if status not in STATUSES:
                problems.append(f"contract: {component}.{name} = {status!r}, expected one of {sorted(STATUSES)}")
        for name, where in sorted(names.items()):
            if name not in known:
                problems.append(f"new setting {name} in {component} ({where})")
        for name, status in sorted(known.items()):
            if name not in names and status == "chart":
                stale.append(f"{component}.{name} is given by the template but the application no longer reads it")

    # Every "chart" setting must appear in the chart (a value, or a key of a Secret read with envFrom).
    chart_text = ""
    for directory, _, names in os.walk(os.path.join(HERE, "..", "charts", "ochocast", "templates")):
        for name in names:
            chart_text += open(os.path.join(directory, name), encoding="utf-8").read()
    from_secret = set(contract.get("chart_from_secret", []))
    for component, known in contract.get("settings", {}).items():
        for name, status in sorted(known.items()):
            if status == "chart" and name not in from_secret and not re.search(rf"\b{name}\b", chart_text):
                problems.append(f"{component}.{name} is marked chart but charts/ochocast/templates never sets it")

    images = set(contract.get("images", {}).values())
    for path in sorted(dockerfiles(app)):
        if path not in images and path not in contract.get("ignored_dockerfiles", []):
            problems.append(f"new image to build: {path}")
    for path in sorted(images - dockerfiles(app)):
        problems.append(f"image source gone: {path} (contract [images])")

    known_ext = set(contract.get("postgres", {}).get("extensions", []))
    for name, where in sorted(extensions(app).items()):
        if name not in known_ext:
            problems.append(f"new PostgreSQL extension {name} ({where})")

    if "--json" in sys.argv:
        print(json.dumps({"contract": contract["contract"], "problems": problems, "stale": stale}, indent=2))
    else:
        print(f"Infrastructure contract {contract['contract']} against {os.path.abspath(app)}")
        for line in stale:
            print(f"  note  {line}")
        for line in problems:
            print(f"  FAIL  {line}")
        if problems:
            print("\nThe application needs something this template does not know. Classify each item in"
                  " contract/ochocast.toml; if deployments must provide it, provide it in the template and"
                  " raise the contract version (docs/versions.md).")
        else:
            print("  ok    the application fits the contract")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
