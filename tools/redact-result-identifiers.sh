#!/usr/bin/env bash
# redact-result-identifiers.sh — replace network and machine identifiers in a result directory,
# and record what was replaced.
#
# Usage: tools/redact-result-identifiers.sh <result-dir> <rules file>
#   <rules file>  kept outside the repository, because it holds the identifiers. One rule a line,
#                 tab-separated: <class> <literal> <replacement>. Lines starting with # are skipped.
#                 <class> is one of: network-address, machine-id, boot-id, host-name.
#
# Every occurrence of a literal is replaced in every file of the directory. Two files are written
# into it:
#   redaction-manifest.json  classes, replacements, and per class the files and occurrences changed.
#                            The literals themselves are not written.
#   post-redaction.sha256    SHA-256 of every file as it stands after redaction. Checksum files made
#                            before redaction stay as they are and describe the files before it.
# A file is never changed in any other way. A compressed file (.gz) that holds a literal is
# refused, and so is a literal that is left anywhere after the run.
# Exit: 0 done (also when nothing matched), 1 refused, 2 usage.
set -euo pipefail
[[ $# -eq 2 && -d "$1" && -r "$2" ]] || { echo "usage: $0 <result-dir> <rules file>" >&2; exit 2; }

"$(command -v python3 || command -v python)" - "$1" "$2" <<'PY'
import datetime, gzip, hashlib, json, os, sys

root, rules_path = sys.argv[1:3]
CLASSES = ("network-address", "machine-id", "boot-id", "host-name")
OWN = ("redaction-manifest.json", "post-redaction.sha256")
rules = []
with open(rules_path, encoding="utf-8") as handle:
    for number, line in enumerate(handle, 1):
        line = line.rstrip("\r\n")
        if not line or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) != 3 or fields[0] not in CLASSES or not fields[1] or fields[1] == fields[2]:
            sys.exit(f"ERROR: rule {number} is not '<class>\\t<literal>\\t<replacement>' with a class of {', '.join(CLASSES)}")
        if fields[1].encode() in fields[2].encode():
            sys.exit(f"ERROR: the replacement of rule {number} holds its own literal")
        rules.append((fields[0], fields[1].encode(), fields[2].encode()))
if not rules:
    sys.exit("ERROR: no rule in " + rules_path)
# Longest literal first, so a literal that contains another is replaced whole.
rules.sort(key=lambda rule: -len(rule[1]))

def files():
    for folder, _, names in os.walk(root):
        for name in sorted(names):
            path = os.path.join(folder, name)
            if os.path.relpath(path, root) not in OWN and os.path.isfile(path) and not os.path.islink(path):
                yield path

paths = sorted(files())
for path in paths:
    if path.endswith(".gz"):
        try:
            with gzip.open(path, "rb") as handle:
                content = handle.read()
        except OSError:
            continue
        for _, literal, _ in rules:
            if literal in content:
                sys.exit(f"ERROR: {os.path.relpath(path, root)} is compressed and holds an identifier; nothing was changed")

counts = {name: {"files": 0, "occurrences": 0} for name in CLASSES}
replacements = {name: set() for name in CLASSES}
changed = 0
for path in paths:
    with open(path, "rb") as handle:
        content = handle.read()
    new, touched = content, set()
    for name, literal, replacement in rules:
        found = new.count(literal)
        if found:
            new = new.replace(literal, replacement)
            counts[name]["occurrences"] += found
            replacements[name].add(replacement.decode())
            touched.add(name)
    if new != content:
        with open(path, "wb") as handle:
            handle.write(new)
        changed += 1
        for name in touched:
            counts[name]["files"] += 1

left = 0
sums = []
for path in paths:
    with open(path, "rb") as handle:
        content = handle.read()
    left += any(literal in content for _, literal, _ in rules)
    sums.append(f"{hashlib.sha256(content).hexdigest()}  {os.path.relpath(path, root).replace(os.sep, '/')}")
if left:
    sys.exit(f"ERROR: {left} file(s) still hold an identifier")

manifest = {
    "schema_version": "1",
    "redacted_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "files_checked": len(paths), "files_changed": changed,
    "classes": [{"class": name, "replacements": sorted(replacements[name]), **counts[name]}
                for name in CLASSES if counts[name]["occurrences"]],
    "checksums_after_redaction": "post-redaction.sha256",
    "note": "Only the listed identifiers were replaced; no other byte differs from the tool output. "
            "Checksum files made before redaction describe the files before it.",
}
with open(os.path.join(root, OWN[0]), "w", encoding="utf-8", newline="\n") as handle:
    json.dump(manifest, handle, indent=2)
    handle.write("\n")
with open(os.path.join(root, OWN[0]), "rb") as handle:
    sums.append(f"{hashlib.sha256(handle.read()).hexdigest()}  {OWN[0]}")
with open(os.path.join(root, OWN[1]), "w", encoding="utf-8", newline="\n") as handle:
    handle.write("\n".join(sorted(sums, key=lambda row: row.split('  ', 1)[1])) + "\n")
print(f"{changed} of {len(paths)} file(s) changed; " + ", ".join(
    f"{c['class']}: {c['occurrences']}" for c in manifest["classes"]) if changed else f"nothing matched in {len(paths)} file(s)")
PY
