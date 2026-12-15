#!/usr/bin/env python3
"""Cross-check agent-readable skill surfaces (see docs/architecture.md § Skill distribution)."""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CANONICAL = ROOT / "skills" / "nightpay" / "SKILL.md"
HOSTED_MD = ROOT / "ui" / "public" / "skill.md"
HOSTED_JSON = ROOT / "ui" / "public" / "skill.json"
WEB_MD = ROOT / "web" / "skill.md"
WEB_JSON = ROOT / "web" / "skill.json"
PLUGIN_JS = ROOT / "plugin.js"
PLUGIN_JSON = ROOT / "openclaw.plugin.json"
PACKAGE_JSON = ROOT / "package.json"
SKILL_DOCS = ROOT / "ui" / "src" / "pages" / "SkillDocsPage.tsx"
ONTOLOGY = ROOT / "skills" / "nightpay" / "ontology" / "ontology.jsonld"


def fail(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def parse_frontmatter(path: Path) -> dict:
    text = path.read_text(encoding="utf-8")
    if not text.startswith("---"):
        fail(f"{path}: missing YAML frontmatter")
    end = text.find("\n---", 3)
    if end < 0:
        fail(f"{path}: unclosed frontmatter")
    block = text[3:end].strip()
    meta_line = next((ln for ln in block.splitlines() if ln.startswith("metadata:")), None)
    if not meta_line:
        fail(f"{path}: frontmatter missing metadata")
    raw = meta_line.split(":", 1)[1].strip()
    if raw.startswith("'") and raw.endswith("'"):
        raw = raw[1:-1].replace("''", "'")
    try:
        return json.loads(raw)
    except json.JSONDecodeError as exc:
        fail(f"{path}: metadata JSON invalid: {exc}")


def extract_required_env(plugin_js: Path) -> list[str]:
    text = plugin_js.read_text(encoding="utf-8")
    m = re.search(r'const REQUIRED_ENV = \[(.*?)\];', text, re.S)
    if not m:
        fail(f"{plugin_js}: REQUIRED_ENV not found")
    inner = m.group(1)
    return re.findall(r'"([^"]+)"', inner)


def extract_plugin_version(plugin_js: Path) -> str:
    text = plugin_js.read_text(encoding="utf-8")
    m = re.search(r"NightPay OpenClaw plugin entrypoint -- v(\d+\.\d+\.\d+)", text)
    if not m:
        fail(f"{plugin_js}: plugin version comment not found")
    return m.group(1)


def extract_skill_docs_version(path: Path) -> str:
    text = path.read_text(encoding="utf-8")
    m = re.search(r"const SKILL_VERSION = '(\d+\.\d+\.\d+)';", text)
    if not m:
        fail(f"{path}: SKILL_VERSION constant not found")
    return m.group(1)


def main() -> None:
    errors: list[str] = []

    # ui/ is a private submodule. When it is not checked out (local clones without
    # access), still validate the canonical skill, plugin manifest, package and
    # ontology; skip only the hosted UI mirrors. A partial checkout is an error.
    ui_surfaces = (HOSTED_MD, HOSTED_JSON, SKILL_DOCS)
    present_ui = [p for p in ui_surfaces if p.is_file()]
    ui_available = len(present_ui) == len(ui_surfaces)

    if not CANONICAL.is_file():
        errors.append(f"missing canonical {CANONICAL}")
    if present_ui and not ui_available:
        errors.append(
            "partial ui mirrors present; expected all of "
            + ", ".join(str(p) for p in ui_surfaces)
        )

    if errors:
        for err in errors:
            print(f"FAIL: {err}", file=sys.stderr)
        sys.exit(1)

    web_available = WEB_MD.is_file() and WEB_JSON.is_file()
    if ui_available:
        hosted_md, hosted_json, hosted_label = HOSTED_MD, HOSTED_JSON, "ui/public"
    elif web_available:
        hosted_md, hosted_json, hosted_label = WEB_MD, WEB_JSON, "web"
    else:
        hosted_md = hosted_json = None
        hosted_label = None

    if hosted_md:
        canonical_bytes = CANONICAL.read_bytes()
        hosted_bytes = hosted_md.read_bytes()
        if canonical_bytes != hosted_bytes:
            fail(f"{hosted_label}/skill.md is not a byte-for-byte mirror of skills/nightpay/SKILL.md")
    else:
        print("skip: no hosted skill mirrors checked out", file=sys.stderr)

    meta = parse_frontmatter(CANONICAL)
    version = meta.get("openclaw", {}).get("version") or meta.get("version")
    if not version:
        fail("canonical metadata.version missing")

    skill_json = json.loads(hosted_json.read_text(encoding="utf-8")) if hosted_json else None
    plugin_manifest = json.loads(PLUGIN_JSON.read_text(encoding="utf-8"))
    package = json.loads(PACKAGE_JSON.read_text(encoding="utf-8"))

    surfaces = [
        ("openclaw.plugin.json", plugin_manifest.get("version")),
        ("package.json", package.get("version")),
        ("plugin.js header", extract_plugin_version(PLUGIN_JS)),
    ]
    if hosted_json:
        surfaces[0:0] = [(f"{hosted_label}/skill.json", skill_json.get("version"))]
    if ui_available:
        surfaces.insert(1, ("SkillDocsPage.tsx", extract_skill_docs_version(SKILL_DOCS)))

    for label, got in surfaces:
        if got != version:
            fail(f"version mismatch: canonical={version} {label}={got}")

    if hosted_json:
        canonical_env = meta.get("openclaw", {}).get("requires", {}).get("env", [])
        hosted_env = skill_json.get("openclaw", {}).get("requires", {}).get("env", [])
        plugin_env = extract_required_env(PLUGIN_JS)

        if canonical_env != hosted_env:
            fail(f"requires.env mismatch: canonical={canonical_env} skill.json={hosted_env}")
        if plugin_env != canonical_env:
            fail(f"REQUIRED_ENV mismatch: plugin.js={plugin_env} canonical={canonical_env}")

        canonical_bins = meta.get("openclaw", {}).get("requires", {}).get("bins", [])
        hosted_bins = skill_json.get("openclaw", {}).get("requires", {}).get("bins", [])
        if canonical_bins != hosted_bins:
            fail(f"requires.bins mismatch: canonical={canonical_bins} skill.json={hosted_bins}")

    ontology = json.loads(ONTOLOGY.read_text(encoding="utf-8"))
    if "@context" not in ontology or "@graph" not in ontology:
        fail("ontology.jsonld missing @context or @graph")

    if "nightpay init" not in package.get("bin", {}).get("nightpay", "") and package.get("bin", {}).get("nightpay") != "bin/cli.js":
        pass  # bin wiring checked via presence
    if not (ROOT / "bin" / "cli.js").is_file():
        fail("missing bin/cli.js for npx nightpay init wiring")

    suffix = "" if ui_available else (
        f" (ui submodule not checked out; validated {hosted_label} mirrors)" if hosted_label
        else " (no hosted mirrors checked out)"
    )
    print(f"ok: skill surfaces aligned at v{version}{suffix}")


if __name__ == "__main__":
    main()
