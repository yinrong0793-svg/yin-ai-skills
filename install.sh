#!/usr/bin/env bash
set -euo pipefail

DOTFILES_REPO="${YIN_AI_DOTFILES_REPO:-https://github.com/yinrong0793-svg/yin-ai-dotfiles.git}"
DOTFILES_DIR="${HOME}/.yin-ai-dotfiles"
GEMINI_CONFIG_DIR="${HOME}/.gemini/config"
CLAUDE_SKILLS_DIR="${HOME}/.claude/skills"
ZCODE_SKILLS_DIR="${HOME}/.zcode/skills"
SKIP_DOTFILES=0
SKIP_NPM=0
SKIP_PLUGINS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dotfiles-repo) DOTFILES_REPO="$2"; shift 2 ;;
    --dotfiles-dir) DOTFILES_DIR="$2"; shift 2 ;;
    --gemini-config-dir) GEMINI_CONFIG_DIR="$2"; shift 2 ;;
    --claude-skills-dir) CLAUDE_SKILLS_DIR="$2"; shift 2 ;;
    --zcode-skills-dir) ZCODE_SKILLS_DIR="$2"; shift 2 ;;
    --skip-dotfiles) SKIP_DOTFILES=1; shift ;;
    --skip-npm) SKIP_NPM=1; shift ;;
    --skip-plugins) SKIP_PLUGINS=1; shift ;;
    -h|--help)
      echo "Usage: $0 [--dotfiles-repo URL] [--dotfiles-dir DIR] [--gemini-config-dir DIR] [--skip-dotfiles] [--skip-npm] [--skip-plugins]"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GEMINI_SKILLS_DIR="${GEMINI_CONFIG_DIR}/skills"
mkdir -p "${GEMINI_CONFIG_DIR}" "${GEMINI_SKILLS_DIR}"

copy_tree_clean() {
  local src="$1"
  local dst="$2"
  mkdir -p "${dst}"
  if command -v rsync >/dev/null 2>&1; then
    rsync -a --exclude '__pycache__' --exclude '*.pyc' --exclude '*.pyo' --exclude '.git' --exclude 'node_modules' "${src}/" "${dst}/"
  else
    python3 - "${src}" "${dst}" <<'PY'
import shutil, sys
from pathlib import Path
src, dst = Path(sys.argv[1]), Path(sys.argv[2])
shutil.copytree(src, dst, dirs_exist_ok=True, ignore=shutil.ignore_patterns("__pycache__", "*.pyc", "*.pyo", ".git", "node_modules"))
PY
  fi
}

# 1. Backup existing top-level configs
existing_files=()
for f in GEMINI.md mcp_config.json feishu.json superdev-antigravity.json config.json; do
  if [[ -f "${GEMINI_CONFIG_DIR}/${f}" ]]; then
    existing_files+=("${f}")
  fi
done
if [[ ${#existing_files[@]} -gt 0 ]]; then
  backup_dir="${GEMINI_CONFIG_DIR}/.backup-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "${backup_dir}"
  for f in "${existing_files[@]}"; do
    cp -f "${GEMINI_CONFIG_DIR}/${f}" "${backup_dir}/${f}"
  done
  echo "[backup] Saved existing configs to ${backup_dir}"
fi

# 2. Install public skills from yin-ai-skills
public_count=0
install_claude=0
if [[ -d "${CLAUDE_SKILLS_DIR}" || -d "$(dirname "${CLAUDE_SKILLS_DIR}")" ]]; then
  install_claude=1
  mkdir -p "${CLAUDE_SKILLS_DIR}"
fi
for d in "${SCRIPT_DIR}"/*; do
  [[ -d "${d}" ]] || continue
  if [[ -f "${d}/SKILL.md" || -f "${d}/skill.md" ]]; then
    name="$(basename "${d}")"
    if [[ "${name}" == "memory-sync" ]]; then
      echo "[skills] Skipping deprecated skill: ${name} (replaced by personal-ai-hub/mem-sys)"
      continue
    fi
    copy_tree_clean "${d}" "${GEMINI_SKILLS_DIR}/${name}"
    if [[ ${install_claude} -eq 1 ]]; then
      copy_tree_clean "${d}" "${CLAUDE_SKILLS_DIR}/${name}"
    fi
    public_count=$((public_count + 1))
  fi
done
echo "[skills] Installed ${public_count} public skills from yin-ai-skills."

# 3. Restore private global configuration from yin-ai-dotfiles
if [[ ${SKIP_DOTFILES} -eq 0 ]]; then
  if [[ -d "${DOTFILES_DIR}/.git" ]]; then
    if git -C "${DOTFILES_DIR}" remote get-url origin >/dev/null 2>&1; then
      echo "[dotfiles] Updating existing repo at ${DOTFILES_DIR}..."
      git -C "${DOTFILES_DIR}" pull --ff-only
    fi
  elif [[ ! -d "${DOTFILES_DIR}" ]]; then
    echo "[dotfiles] Cloning private global config from ${DOTFILES_REPO}..."
    if ! git clone "${DOTFILES_REPO}" "${DOTFILES_DIR}"; then
      echo "Failed to clone private dotfiles repository: ${DOTFILES_REPO}" >&2
      echo "Authenticate GitHub access or re-run with --skip-dotfiles to install public skills only." >&2
      exit 1
    fi
  fi

  SRC_GEMINI="${DOTFILES_DIR}/gemini-config"
  [[ -d "${SRC_GEMINI}" ]] || { echo "Missing ${SRC_GEMINI}" >&2; exit 1; }

  for f in GEMINI.md superdev-antigravity.json feishu.json; do
    if [[ -f "${SRC_GEMINI}/${f}" ]]; then
      cp -f "${SRC_GEMINI}/${f}" "${GEMINI_CONFIG_DIR}/${f}"
    fi
  done

  FEISHU_MCP_DIR="${GEMINI_CONFIG_DIR}/mcp-servers/feishu"
  if [[ -f "${SRC_GEMINI}/mcp-servers/feishu/package.json" ]]; then
    mkdir -p "${FEISHU_MCP_DIR}"
    cp -f "${SRC_GEMINI}/mcp-servers/feishu/package.json" "${FEISHU_MCP_DIR}/package.json"
    CLI_JS="${FEISHU_MCP_DIR}/node_modules/@larksuiteoapi/lark-mcp/dist/cli.js"
    if [[ ${SKIP_NPM} -eq 0 && ! -f "${CLI_JS}" ]]; then
      if command -v npm >/dev/null 2>&1; then
        echo "[mcp] Installing feishu MCP npm dependencies..."
        (cd "${FEISHU_MCP_DIR}" && npm install --omit=dev) || echo "[warn] npm install failed; install manually in ${FEISHU_MCP_DIR}" >&2
      else
        echo "[warn] npm not found; skipped installing feishu MCP dependencies." >&2
      fi
    fi
  fi

  # Render mcp_config.template.json & merge config.portable.json via python3
  python3 - "${SRC_GEMINI}" "${GEMINI_CONFIG_DIR}" <<'PY'
import json
import os
import platform
import shutil
import sys
from pathlib import Path

src_gemini = Path(sys.argv[1])
dst_gemini = Path(sys.argv[2])

tmpl_path = src_gemini / "mcp_config.template.json"
if tmpl_path.exists():
    feishu_path = dst_gemini / "feishu.json"
    feishu_cfg = json.loads(feishu_path.read_text(encoding="utf-8")) if feishu_path.exists() else {}
    node_bin = shutil.which("node") or "node"
    uvx_bin = shutil.which("uvx") or "uvx"
    feishu_entry = str(dst_gemini / "mcp-servers" / "feishu" / "node_modules" / "@larksuiteoapi" / "lark-mcp" / "dist" / "cli.js")
    tokens = {
        "{{UVX_BIN}}": uvx_bin,
        "{{NODE_BIN}}": node_bin,
        "{{FEISHU_MCP_ENTRY}}": feishu_entry,
        "{{FEISHU_APP_ID}}": feishu_cfg.get("app_id", ""),
        "{{FEISHU_APP_SECRET}}": feishu_cfg.get("app_secret", ""),
        "{{FEISHU_DOMAIN}}": feishu_cfg.get("domain", "https://open.feishu.cn"),
    }

    def subst(v):
        if isinstance(v, str):
            for k, val in tokens.items():
                v = v.replace(k, val)
            return v
        if isinstance(v, list):
            return [subst(i) for i in v]
        if isinstance(v, dict):
            return {k: subst(val) for k, val in v.items()}
        return v

    mcp_obj = json.loads(tmpl_path.read_text(encoding="utf-8"))
    if platform.system().lower() != "windows":
        mcp_obj.get("mcpServers", {}).pop("windows-mcp", None)
    rendered = subst(mcp_obj)
    (dst_gemini / "mcp_config.json").write_text(json.dumps(rendered, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

portable_path = src_gemini / "config.portable.json"
if portable_path.exists():
    portable = json.loads(portable_path.read_text(encoding="utf-8"))
    target_path = dst_gemini / "config.json"
    target = json.loads(target_path.read_text(encoding="utf-8")) if target_path.exists() else {}
    target.setdefault("plugins", {})
    if isinstance(portable.get("plugins"), dict):
        import re as _re
        def _sv(v):
            m = _re.match(r"^v?(\d+)\.(\d+)\.(\d+)", str(v or ""))
            return tuple(int(x) for x in m.groups()) if m else None
        for pk, inc in portable["plugins"].items():
            cur = target["plugins"].get(pk)
            if isinstance(cur, dict) and isinstance(inc, dict):
                cv = _sv((cur.get("installedFrom") or {}).get("version"))
                iv = _sv((inc.get("installedFrom") or {}).get("version"))
                if cv and iv and cv > iv:
                    continue
                if "installProvenance" in cur and "installProvenance" not in inc:
                    inc = dict(inc)
                    inc["installProvenance"] = cur["installProvenance"]
            target["plugins"][pk] = inc
    target.setdefault("userSettings", {})
    machine_only = {"remoteControlHostname", "globalPermissionGrants"}
    if isinstance(portable.get("userSettings"), dict):
        for k, v in portable["userSettings"].items():
            if k not in machine_only:
                target["userSettings"][k] = v
    target_path.write_text(json.dumps(target, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
PY

  if [[ -d "${SRC_GEMINI}/skills" ]]; then
    priv_count=0
    for d in "${SRC_GEMINI}/skills"/*; do
      [[ -d "${d}" ]] || continue
      copy_tree_clean "${d}" "${GEMINI_SKILLS_DIR}/$(basename "${d}")"
      priv_count=$((priv_count + 1))
    done
    echo "[skills] Restored ${priv_count} private global skills."
  fi

  if [[ -d "${DOTFILES_DIR}/zcode-skills" ]]; then
    mkdir -p "${ZCODE_SKILLS_DIR}"
    for d in "${DOTFILES_DIR}/zcode-skills"/*; do
      [[ -d "${d}" ]] || continue
      copy_tree_clean "${d}" "${ZCODE_SKILLS_DIR}/$(basename "${d}")"
    done
  fi

  if [[ -d "${DOTFILES_DIR}/ai-memory/shared" ]]; then
    copy_tree_clean "${DOTFILES_DIR}/ai-memory/shared" "${GEMINI_CONFIG_DIR}/memory"
    if [[ -d "$(dirname "${CLAUDE_SKILLS_DIR}")" ]]; then
      copy_tree_clean "${DOTFILES_DIR}/ai-memory/shared" "$(dirname "${CLAUDE_SKILLS_DIR}")/global-memory"
    fi
    echo "[memory] Restored shared AI global memory."
  fi

  if [[ ${SKIP_PLUGINS} -eq 0 && -f "${SRC_GEMINI}/plugins/manifest.json" ]]; then
    python3 - "${SRC_GEMINI}/plugins/manifest.json" "${GEMINI_CONFIG_DIR}/plugins" <<'PY'
import json, shutil, subprocess, sys, tempfile
from pathlib import Path

manifest = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
plugins_root = Path(sys.argv[2])
plugins_root.mkdir(parents=True, exist_ok=True)
for gp in manifest.get("git_plugins", []):
    dst = plugins_root / gp["name"]
    if (dst / "plugin.json").exists():
        continue
    with tempfile.TemporaryDirectory() as tmp:
        res = subprocess.run(["git", "clone", "--depth", "1", gp["repo"], tmp], check=False)
        if res.returncode != 0:
            print(f"[warn] Failed to clone plugin {gp['name']}", file=sys.stderr)
            continue
        sub = Path(tmp) / gp["plugin_subdir"] if gp.get("plugin_subdir") else Path(tmp)
        shutil.copytree(sub, dst, dirs_exist_ok=True, ignore=shutil.ignore_patterns("__pycache__", "*.pyc", ".git"))
        for ex in gp.get("extra_dirs", []):
            ex_src = Path(tmp) / ex
            if ex_src.exists():
                shutil.copytree(ex_src, dst / ex, dirs_exist_ok=True, ignore=shutil.ignore_patterns("__pycache__", "*.pyc", ".git"))
PY
  fi
fi

# 4. Post-install self-verification
python3 - "${GEMINI_CONFIG_DIR}" "${SKIP_DOTFILES}" "${public_count}" <<'PY'
import json, re, sys
from pathlib import Path

cfg_dir = Path(sys.argv[1])
skip_dot = sys.argv[2] == "1"
min_skills = int(sys.argv[3])
errors = []

if not skip_dot:
    for req in ("GEMINI.md", "superdev-antigravity.json", "feishu.json", "mcp_config.json", "config.json"):
        p = cfg_dir / req
        if not p.exists() or p.stat().st_size == 0:
            errors.append(f"Missing or empty required file: {p}")
        elif req.endswith(".json"):
            try:
                json.loads(p.read_text(encoding="utf-8"))
            except Exception as exc:
                errors.append(f"Invalid JSON in {p}: {exc}")
    mcp_p = cfg_dir / "mcp_config.json"
    if mcp_p.exists() and re.search(r"\{\{[A-Z0-9_]+\}\}", mcp_p.read_text(encoding="utf-8")):
        errors.append(f"Unresolved template placeholder in {mcp_p}")

skill_dirs = [d for d in (cfg_dir / "skills").iterdir() if d.is_dir()]
if len(skill_dirs) < min_skills:
    errors.append(f"Expected >= {min_skills} skills, found {len(skill_dirs)}")

if errors:
    for e in errors:
        print(f"ERROR: {e}", file=sys.stderr)
    sys.exit(1)

print(f"[verify] OK: {len(skill_dirs)} skills installed in {cfg_dir / 'skills'}")
if not skip_dot:
    print("[verify] OK: Global configs restored.")
PY
