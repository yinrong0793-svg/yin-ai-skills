#!/usr/bin/env python3
"""Conflict-safe 3-way semantic merger for dotfiles and AI global memory repos.

Resolves git merge conflicts deterministically without ever leaving <<<<<<<
markers in live configuration or AI memory files:
- JSON files: structural 3-way deep merge with SemVer-max rule for plugin versions.
- Line-set files (extensions.txt, .gitignore): deduplicated 3-way set merge.
- Markdown files (GEMINI.md, MEMORY.md, etc.): heading-level 3-way semantic merge.
- Incompatible collisions: keep OURS live, archive THEIRS under ai-memory/conflicts/,
  and append an actionable entry to ai-memory/conflicts/INDEX.md.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

HEADING_RE = re.compile(r"^(#{1,3}\s+.*)$")
SEMVER_RE = re.compile(r"^v?(\d+)\.(\d+)\.(\d+)(?:[-+].*)?$")


def git_run(repo: Path, *args: str, check: bool = False) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        check=check,
    )


def git_stage_text(repo: Path, stage: int, rel_path: str) -> str | None:
    res = git_run(repo, "show", f":{stage}:{rel_path}")
    if res.returncode != 0:
        return None
    return res.stdout


def parse_semver(val: Any) -> tuple[int, int, int] | None:
    if not isinstance(val, str):
        return None
    m = SEMVER_RE.match(val.strip())
    if not m:
        return None
    return (int(m.group(1)), int(m.group(2)), int(m.group(3)))


def safe_name(rel_path: str) -> str:
    return re.sub(r"[^A-Za-z0-9._-]+", "__", rel_path.replace("\\", "/"))


def record_conflict(
    repo: Path,
    hostname: str,
    timestamp: str,
    rel_path: str,
    details: str,
) -> Path:
    conflicts_dir = repo / "ai-memory" / "conflicts"
    conflicts_dir.mkdir(parents=True, exist_ok=True)
    archive_name = f"{timestamp}_{hostname}_{safe_name(rel_path)}.md"
    archive_path = conflicts_dir / archive_name
    content = (
        f"# 同步冲突归档：{rel_path}\n\n"
        f"- **主机**：`{hostname}`\n"
        f"- **时间（UTC）**：`{timestamp}`\n"
        f"- **处理策略**：当前生效文件保留本机版本（无 `<<<<<<<` 标记），远端差异已完整归档至此。\n\n"
        f"{details}\n"
    )
    archive_path.write_text(content, encoding="utf-8")

    index_path = conflicts_dir / "INDEX.md"
    if not index_path.exists():
        index_path.write_text(
            "# 同步冲突归档索引\n\n"
            "> 跨主机同步遇到无法自动无损合并的同位置冲突时，生效文件保持干净（无冲突标记），"
            "远端版本记录于此，供后续人工或 AI 复核吸收。\n\n"
            "| 时间（UTC） | 主机 | 冲突文件 | 归档详情 |\n"
            "| :--- | :--- | :--- | :--- |\n",
            encoding="utf-8",
        )
    with index_path.open("a", encoding="utf-8") as fh:
        fh.write(f"| `{timestamp}` | `{hostname}` | `{rel_path}` | [{archive_name}](./{archive_name}) |\n")
    return archive_path


def merge_json_values(
    base: Any,
    ours: Any,
    theirs: Any,
    path: list[str],
    conflicts: list[str],
) -> Any:
    if ours == theirs:
        return ours
    if base == ours:
        return theirs
    if base == theirs:
        return ours

    # SemVer max rule for plugin versions
    if (
        len(path) >= 2
        and path[-1] == "version"
        and path[-2] == "installedFrom"
    ):
        v_o = parse_semver(ours)
        v_t = parse_semver(theirs)
        if v_o and v_t:
            return ours if v_o >= v_t else theirs

    # Both dicts -> recursive 3-way key merge
    if isinstance(ours, dict) and isinstance(theirs, dict):
        base_d = base if isinstance(base, dict) else {}
        merged: dict[str, Any] = {}
        keys = list(dict.fromkeys(list(ours.keys()) + list(theirs.keys())))
        for k in keys:
            in_b = k in base_d
            in_o = k in ours
            in_t = k in theirs
            if in_o and in_t:
                merged[k] = merge_json_values(
                    base_d.get(k), ours[k], theirs[k], path + [k], conflicts
                )
            elif in_o and not in_t:
                if in_b and base_d[k] == ours[k]:
                    continue  # Deleted by theirs
                merged[k] = ours[k]
            elif in_t and not in_o:
                if in_b and base_d[k] == theirs[k]:
                    continue  # Deleted by ours
                merged[k] = theirs[k]
        return merged

    # Both lists of scalars -> preserve order union
    if (
        isinstance(ours, list)
        and isinstance(theirs, list)
        and all(not isinstance(x, (dict, list)) for x in ours + theirs)
    ):
        out = list(ours)
        for item in theirs:
            if item not in out:
                out.append(item)
        return out

    # Timestamp-based hint for updated_at scalar
    if path and path[-1] in ("updated_at", "last_sync"):
        if isinstance(ours, str) and isinstance(theirs, str):
            return max(ours, theirs)

    # Incompatible scalar/type collision: keep ours & record theirs
    dot_path = ".".join(path) or "<root>"
    conflicts.append(
        f"## JSON 字段冲突：`{dot_path}`\n\n"
        f"- **本机保留值（OURS）**：\n```json\n{json.dumps(ours, ensure_ascii=False, indent=2)}\n```\n\n"
        f"- **远端被归档值（THEIRS）**：\n```json\n{json.dumps(theirs, ensure_ascii=False, indent=2)}\n```\n"
    )
    return ours


def merge_line_set(base: str | None, ours: str, theirs: str) -> str:
    b_set = {ln.strip() for ln in (base or "").splitlines() if ln.strip()}
    o_lines = [ln.strip() for ln in ours.splitlines() if ln.strip()]
    t_lines = [ln.strip() for ln in theirs.splitlines() if ln.strip()]
    o_set, t_set = set(o_lines), set(t_lines)

    result: list[str] = []
    seen: set[str] = set()
    for ln in o_lines + t_lines:
        if ln in seen:
            continue
        in_b, in_o, in_t = ln in b_set, ln in o_set, ln in t_set
        if in_o and in_t:
            result.append(ln)
            seen.add(ln)
        elif in_o and not in_t:
            if not in_b:
                result.append(ln)
                seen.add(ln)
        elif in_t and not in_o:
            if not in_b:
                result.append(ln)
                seen.add(ln)
    result.sort(key=lambda s: s.lower())
    return ("\n".join(result) + "\n") if result else ""


def split_markdown_sections(text: str) -> tuple[str, list[tuple[str, str]]]:
    """Split markdown into (preamble, [(heading_line, body_text), ...])."""
    lines = text.splitlines(keepends=True)
    preamble: list[str] = []
    sections: list[tuple[str, list[str]]] = []
    cur_heading: str | None = None
    cur_body: list[str] = []
    in_fence = False

    for line in lines:
        stripped = line.lstrip()
        if stripped.startswith("```") or stripped.startswith("~~~"):
            in_fence = not in_fence
        if not in_fence and HEADING_RE.match(line.rstrip("\r\n")):
            if cur_heading is None:
                cur_heading = line.rstrip("\r\n")
                cur_body = []
            else:
                sections.append((cur_heading, cur_body))
                cur_heading = line.rstrip("\r\n")
                cur_body = []
        else:
            if cur_heading is None:
                preamble.append(line)
            else:
                cur_body.append(line)
    if cur_heading is not None:
        sections.append((cur_heading, cur_body))

    return "".join(preamble), [(h, "".join(b)) for h, b in sections]


def try_bullet_union(base_body: str, ours_body: str, theirs_body: str) -> str | None:
    """If both sides only appended distinct list items, cleanly merge them."""
    b_lines = [ln.rstrip("\r\n") for ln in base_body.splitlines()]
    o_lines = [ln.rstrip("\r\n") for ln in ours_body.splitlines()]
    t_lines = [ln.rstrip("\r\n") for ln in theirs_body.splitlines()]

    def is_prefix(prefix: list[str], full: list[str]) -> bool:
        return len(full) >= len(prefix) and full[: len(prefix)] == prefix

    if is_prefix(b_lines, o_lines) and is_prefix(b_lines, t_lines):
        o_extra = o_lines[len(b_lines) :]
        t_extra = t_lines[len(b_lines) :]
        merged = list(b_lines) + o_extra
        existing = set(merged)
        for ln in t_extra:
            if not ln.strip() or ln not in existing:
                merged.append(ln)
                existing.add(ln)
        return "\n".join(merged) + ("\n" if (ours_body.endswith("\n") or theirs_body.endswith("\n")) else "")
    return None


def merge_markdown(
    base: str | None,
    ours: str,
    theirs: str,
) -> tuple[str, list[str]]:
    b_pre, b_secs = split_markdown_sections(base or "")
    o_pre, o_secs = split_markdown_sections(ours)
    t_pre, t_secs = split_markdown_sections(theirs)

    b_map = {h: body for h, body in b_secs}
    o_map = {h: body for h, body in o_secs}
    t_map = {h: body for h, body in t_secs}
    conflicts: list[str] = []

    # Preamble 3-way
    if o_pre == t_pre or b_pre == t_pre:
        merged_pre = o_pre
    elif b_pre == o_pre:
        merged_pre = t_pre
    else:
        merged_pre = o_pre
        conflicts.append(
            "## 文档头部冲突（Preamble）\n\n"
            f"### 本机保留\n```markdown\n{o_pre.strip()}\n```\n\n"
            f"### 远端归档\n```markdown\n{t_pre.strip()}\n```\n"
        )

    # Preserve order: all OURS headings first, then new headings from THEIRS
    ordered_headings = list(dict.fromkeys([h for h, _ in o_secs] + [h for h, _ in t_secs]))
    out_parts: list[str] = [merged_pre] if merged_pre else []

    for h in ordered_headings:
        in_b = h in b_map
        in_o = h in o_map
        in_t = h in t_map

        if in_o and in_t:
            bo = b_map.get(h, "")
            oo = o_map[h]
            tt = t_map[h]
            if oo == tt or bo == tt:
                chosen = oo
            elif bo == oo:
                chosen = tt
            else:
                unioned = try_bullet_union(bo, oo, tt)
                if unioned is not None:
                    chosen = unioned
                else:
                    chosen = oo
                    conflicts.append(
                        f"## 章节冲突：`{h}`\n\n"
                        f"### 本机保留（OURS）\n```markdown\n{oo.strip()}\n```\n\n"
                        f"### 远端归档（THEIRS）\n```markdown\n{tt.strip()}\n```\n"
                    )
        elif in_o and not in_t:
            if in_b and b_map[h] == o_map[h]:
                continue  # Removed on remote while unchanged locally
            chosen = o_map[h]
        else:
            if in_b and b_map[h] == t_map[h]:
                continue  # Removed locally while unchanged on remote
            chosen = t_map[h]

        if out_parts and not out_parts[-1].endswith("\n"):
            out_parts.append("\n")
        out_parts.append(f"{h}\n{chosen}")

    return "".join(out_parts), conflicts


def resolve_one(repo: Path, hostname: str, timestamp: str, rel_path: str) -> str:
    abs_path = repo / rel_path
    base_txt = git_stage_text(repo, 1, rel_path)
    ours_txt = git_stage_text(repo, 2, rel_path)
    theirs_txt = git_stage_text(repo, 3, rel_path)

    # Delete/modify edge cases
    if ours_txt is None and theirs_txt is not None:
        abs_path.parent.mkdir(parents=True, exist_ok=True)
        abs_path.write_text(theirs_txt, encoding="utf-8")
        git_run(repo, "add", rel_path, check=True)
        return "restored_theirs"
    if theirs_txt is None and ours_txt is not None:
        abs_path.parent.mkdir(parents=True, exist_ok=True)
        abs_path.write_text(ours_txt, encoding="utf-8")
        git_run(repo, "add", rel_path, check=True)
        return "kept_ours"
    if ours_txt is None and theirs_txt is None:
        git_run(repo, "rm", "-f", rel_path)
        return "both_deleted"

    lower_name = abs_path.name.lower()

    # 1. JSON structural merge
    if lower_name.endswith(".json"):
        try:
            b_obj = json.loads(base_txt) if base_txt else None
            o_obj = json.loads(ours_txt)
            t_obj = json.loads(theirs_txt)
            conflicts: list[str] = []
            merged = merge_json_values(b_obj, o_obj, t_obj, [], conflicts)
            abs_path.write_text(json.dumps(merged, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
            if conflicts:
                record_conflict(repo, hostname, timestamp, rel_path, "\n".join(conflicts))
            git_run(repo, "add", rel_path, check=True)
            return f"json_merged(conflicts={len(conflicts)})"
        except Exception:
            pass  # Fall through to archive fallback

    # 2. Line-set files
    if lower_name in ("extensions.txt", ".gitignore"):
        merged_txt = merge_line_set(base_txt, ours_txt, theirs_txt)
        abs_path.write_text(merged_txt, encoding="utf-8")
        git_run(repo, "add", rel_path, check=True)
        return "lineset_union"

    # 3. Markdown semantic heading merge
    if lower_name.endswith(".md"):
        merged_md, conflicts = merge_markdown(base_txt, ours_txt, theirs_txt)
        abs_path.write_text(merged_md, encoding="utf-8")
        if conflicts:
            record_conflict(repo, hostname, timestamp, rel_path, "\n".join(conflicts))
        git_run(repo, "add", rel_path, check=True)
        return f"md_merged(conflicts={len(conflicts)})"

    # 4. Fallback: keep OURS active, archive THEIRS
    abs_path.write_text(ours_txt, encoding="utf-8")
    record_conflict(
        repo,
        hostname,
        timestamp,
        rel_path,
        f"## 远端版本全文（THEIRS）\n\n```text\n{theirs_txt}\n```\n",
    )
    git_run(repo, "add", rel_path, check=True)
    return "fallback_kept_ours_archived_theirs"


def main() -> int:
    parser = argparse.ArgumentParser(description="Conflict-safe 3-way dotfiles/memory merger")
    parser.add_argument("--repo-dir", required=True)
    parser.add_argument("--hostname", required=True)
    parser.add_argument("--timestamp", required=True)
    args = parser.parse_args()

    repo = Path(args.repo_dir).resolve()
    unmerged = git_run(repo, "diff", "--name-only", "--diff-filter=U")
    files = [ln.strip() for ln in unmerged.stdout.splitlines() if ln.strip()]
    if not files:
        print(json.dumps({"resolved": []}, ensure_ascii=False))
        return 0

    results = []
    for rel in files:
        status = resolve_one(repo, args.hostname, args.timestamp, rel)
        results.append({"file": rel, "resolution": status})

    # Stage any conflict archives created inside ai-memory/conflicts/
    conflicts_dir = repo / "ai-memory" / "conflicts"
    if conflicts_dir.exists():
        git_run(repo, "add", "ai-memory/conflicts")

    # Safety assertion: zero remaining unmerged paths
    still = git_run(repo, "diff", "--name-only", "--diff-filter=U")
    remaining = [ln.strip() for ln in still.stdout.splitlines() if ln.strip()]
    if remaining:
        print(json.dumps({"error": "Unmerged paths remain", "files": remaining}, ensure_ascii=False), file=sys.stderr)
        return 1

    print(json.dumps({"resolved": results}, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
