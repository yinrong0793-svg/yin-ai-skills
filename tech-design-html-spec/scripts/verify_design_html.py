#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Generic deterministic verifier for presentation-grade technical design HTML.

Checks:
  1. Zero external <script>/<link> resources and size <= --max-kb.
  2. Unique element IDs and valid #anchor links.
  3. Zero <table> inside --main-sections when --strict-no-main-tables is set.
  4. Speaker script IDs (--required-scripts), .cue[data-focus] targets, and data-scene keys.
  5. Evidence cards (article.ev): valid A/B/C/D data-grade and verbatim blockquote match
     against discovered source files (--sources-dir / --extra-file).
  6. Main blocks (<p>, <li>, <tbody><tr> inside <main>): at least one [data-ev],
     C-only blocks mention 待核实/底稿口径, D-cited blocks mention 参考/推论,
     TR-/ST- row IDs mention 拟定.
  7. Popups (article.pop) and Glossary cards (article.term-card) contain ①②③ (or ①②③④⑤
     with <code>/<pre> anchor when --layers 5, default 5); Glossary cards have valid visible
     5-class data-owner badge and are referenced inline by .term.
  8. Optional --required-terms, --required (strings), and --forbidden (strings).
"""
from __future__ import annotations

import argparse
import html
import pathlib
import re
from html.parser import HTMLParser

VALID_OWNERS = {"我方自建", "公司既有", "开源/商用选型", "外部对标", "学术/通用概念"}
TEXT_SUFFIXES = {".md", ".txt", ".markdown", ".rst"}


def norm(s: str) -> str:
    s = html.unescape(s)
    s = s.replace("`", "")
    return re.sub(r"\s+", "", s)


def split_csv_args(values: list[str] | None) -> list[str]:
    out: list[str] = []
    for v in values or []:
        for part in v.split(","):
            item = part.strip()
            if item:
                out.append(item)
    return out


class DesignHTMLParser(HTMLParser):
    def __init__(self, main_sections: set[str]):
        super().__init__(convert_charrefs=True)
        self.main_sections = main_sections
        self.ids: list[str] = []
        self.rev_evs: list[str] = []
        self.pop_refs: list[str] = []
        self.cue_focus: list[str] = []
        self.cue_scenes: list[str] = []
        self.term_refs: list[str] = []
        self.hash_hrefs: list[str] = []
        self.ext_resources: list[str] = []
        self.tables_in_main_secs: list[str] = []
        self.articles: dict[str, dict] = {}
        self.main_blocks: list[dict] = []
        self.stack: list[dict] = []
        self.in_script_or_style = False
        self.in_main = 0
        self.in_thead = 0
        self.in_tbody = 0
        self.art_has_code: dict[str, bool] = {}
        self.svg_in_main_secs: int = 0
        self.raw_parr_in_main_secs: int = 0

    def handle_starttag(self, tag, attrs):
        ad = dict(attrs)
        if tag in ("script", "style"):
            self.in_script_or_style = True
            if re.match(r"^https?://", ad.get("src") or "", re.I):
                self.ext_resources.append(f"<{tag} src={ad['src']}>")
        if tag == "link" and re.match(r"^https?://", ad.get("href") or "", re.I):
            self.ext_resources.append(f"<link href={ad['href']}>")
        if tag == "main":
            self.in_main += 1
        if tag == "thead":
            self.in_thead += 1
        if tag == "tbody":
            self.in_tbody += 1
        if tag == "a":
            href = ad.get("href") or ""
            if href.startswith("#") and len(href) > 1:
                self.hash_hrefs.append(href[1:])
        el_id = ad.get("id")
        if el_id:
            self.ids.append(el_id)
        cls = (ad.get("class") or "").split()
        if "cue" in cls:
            if ad.get("data-focus"):
                self.cue_focus.append(ad["data-focus"])
            if ad.get("data-scene"):
                self.cue_scenes.append(ad["data-scene"])
        if "term" in cls and ad.get("data-term"):
            self.term_refs.append(ad["data-term"])
        ev_ref = ad.get("data-ev")
        if "rev" in cls and ev_ref:
            self.rev_evs.append(ev_ref)
            for anc in self.stack:
                anc["evs"].append(ev_ref)
        if ad.get("data-pop"):
            self.pop_refs.append(ad["data-pop"])
        if tag in ("code", "pre"):
            for anc in reversed(self.stack):
                if anc["tag"] == "article" and anc["attrs"].get("id"):
                    self.art_has_code[anc["attrs"]["id"]] = True
                    break
        if tag == "svg" and self.main_sections:
            for anc in self.stack:
                sec_id = anc["attrs"].get("id") or ""
                if anc["tag"] == "section" and sec_id in self.main_sections:
                    self.svg_in_main_secs += 1
                    break
        if tag == "div" and "parr" in cls and self.main_sections:
            for anc in self.stack:
                sec_id = anc["attrs"].get("id") or ""
                if anc["tag"] == "section" and sec_id in self.main_sections:
                    self.raw_parr_in_main_secs += 1
                    break
        if tag == "table" and self.main_sections:
            for anc in self.stack:
                sec_id = anc["attrs"].get("id") or ""
                if anc["tag"] == "section" and sec_id in self.main_sections:
                    self.tables_in_main_secs.append(sec_id)
                    break
        node = {
            "tag": tag,
            "attrs": ad,
            "cls": cls,
            "text": [],
            "bq": [],
            "evs": [ev_ref] if ("rev" in cls and ev_ref) else [],
            "in_main": self.in_main > 0,
            "in_tbody": self.in_tbody > 0,
            "in_thead": self.in_thead > 0,
        }
        if tag == "article" and el_id:
            self.articles[el_id] = node
        self.stack.append(node)

    def handle_endtag(self, tag):
        if tag in ("script", "style"):
            self.in_script_or_style = False
        while self.stack:
            node = self.stack.pop()
            txt = "".join(node["text"])
            if node["tag"] == "blockquote":
                for anc in reversed(self.stack):
                    if anc["tag"] == "article":
                        anc["bq"].append(txt)
                        break
            if node["in_main"] and not self.in_script_or_style:
                if node["tag"] in ("p", "li") or (
                    node["tag"] == "tr" and node["in_tbody"] and not node["in_thead"]
                ):
                    self.main_blocks.append(
                        {
                            "tag": node["tag"],
                            "id": node["attrs"].get("id") or "",
                            "text": txt,
                            "evs": list(node["evs"]),
                        }
                    )
            if self.stack:
                self.stack[-1]["text"].append(txt)
            if node["tag"] == "main":
                self.in_main = max(0, self.in_main - 1)
            if node["tag"] == "thead":
                self.in_thead = max(0, self.in_thead - 1)
            if node["tag"] == "tbody":
                self.in_tbody = max(0, self.in_tbody - 1)
            if node["tag"] == tag:
                break

    def handle_data(self, data):
        if not self.in_script_or_style and self.stack:
            self.stack[-1]["text"].append(data)


def load_sources(
    sources_dirs: list[str], extra_files: list[str], errors: list[str]
) -> dict[str, str]:
    cache: dict[str, str] = {}
    for d_str in sources_dirs:
        d = pathlib.Path(d_str)
        if not d.exists():
            errors.append(f"Sources directory not found: {d}")
            continue
        for p in sorted(d.rglob("*")):
            if p.is_file() and p.suffix.lower() in TEXT_SUFFIXES:
                cache.setdefault(p.name, norm(p.read_text(encoding="utf-8", errors="ignore")))
    for spec in extra_files:
        # Allow optional "alias=path" mapping so data-file aliases work cleanly.
        if "=" in spec and not pathlib.Path(spec).exists():
            alias, path_str = spec.split("=", 1)
            alias = alias.strip()
            p = pathlib.Path(path_str.strip())
        else:
            p = pathlib.Path(spec)
            alias = p.name
        if not p.exists():
            errors.append(f"Extra source file not found: {p}")
            continue
        cache[alias] = norm(p.read_text(encoding="utf-8", errors="ignore"))
    return cache


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description="Verify presentation-grade technical design HTML")
    ap.add_argument("--html", required=True, help="Target HTML file to verify")
    ap.add_argument(
        "--sources-dir",
        action="append",
        default=[],
        help="Directory scanned recursively for .md/.txt source files (repeatable)",
    )
    ap.add_argument(
        "--extra-file",
        action="append",
        default=[],
        help="Extra source file, or alias=path (repeatable)",
    )
    ap.add_argument(
        "--main-sections",
        action="append",
        default=[],
        help="Comma-separated IDs of main visual sections",
    )
    ap.add_argument(
        "--strict-no-main-tables",
        action="store_true",
        help="Fail if any <table> exists inside --main-sections",
    )
    ap.add_argument(
        "--required-scripts",
        action="append",
        default=[],
        help="Comma-separated IDs of required speaker script blocks",
    )
    ap.add_argument(
        "--required-terms",
        action="append",
        default=[],
        help="Comma-separated term IDs that must appear as clickable .term",
    )
    ap.add_argument(
        "--required",
        action="append",
        default=[],
        help="Required literal string that must appear in decoded HTML (repeatable)",
    )
    ap.add_argument(
        "--forbidden",
        action="append",
        default=[],
        help="Forbidden literal string that must not appear in decoded HTML (repeatable)",
    )
    ap.add_argument(
        "--scene-pattern",
        default=r"['\"]([A-Za-z][A-Za-z0-9_-]*)['\"]\s*:\s*\{",
        help="Regex capturing valid data-scene keys in JS source",
    )
    ap.add_argument(
        "--max-kb",
        type=float,
        default=300.0,
        help="Maximum allowed HTML file size in KB (default: 300)",
    )
    ap.add_argument(
        "--layers",
        type=int,
        choices=(3, 5),
        default=5,
        help="Required drill-down layers for popups/glossary cards (default: 5)",
    )
    ap.add_argument(
        "--require-code-anchor",
        action="store_true",
        help="Require every popup and term-card to include high-level abstraction marker (高层抽象/本质/核心) and code anchor marker (代码落点/代码落位/契约与配置)",
    )
    ap.add_argument(
        "--strict-svg-arrows",
        action="store_true",
        help="Require vector <svg> visuals inside --main-sections and forbid raw text .parr arrow divs",
    )
    ap.add_argument(
        "--min-main-svgs",
        type=int,
        default=0,
        help="Minimum inline <svg> count inside --main-sections when --strict-svg-arrows is set (default: len(--main-sections) or 1)",
    )
    return ap.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    errors: list[str] = []
    target = pathlib.Path(args.html)
    if not target.exists():
        print(f"ERROR: missing {target}")
        return 1

    main_secs = set(split_csv_args(args.main_sections))
    req_scripts = split_csv_args(args.required_scripts)
    req_terms = split_csv_args(args.required_terms)

    raw = target.read_text(encoding="utf-8")
    p = DesignHTMLParser(main_secs if (args.strict_no_main_tables or args.strict_svg_arrows) else set())
    p.feed(raw)

    # 1. External resources, unique IDs, anchors
    for ext in p.ext_resources:
        errors.append(f"External resource forbidden: {ext}")
    seen: set[str] = set()
    for el_id in p.ids:
        if el_id in seen:
            errors.append(f"Duplicate id: {el_id}")
        seen.add(el_id)
    for tid in p.hash_hrefs:
        if tid not in seen:
            errors.append(f"Broken href=#{tid}")

    # 2. Pure-diagram canvas gate
    if args.strict_no_main_tables:
        for sec in p.tables_in_main_secs:
            errors.append(
                f"Table forbidden inside main visual section #{sec} (move to appendix)"
            )

    # 2b. Vector SVG diagram gate
    if args.strict_svg_arrows:
        min_svgs = args.min_main_svgs or max(len(main_secs), 1)
        if p.svg_in_main_secs < min_svgs:
            errors.append(
                f"Expected >= {min_svgs} inline <svg> visuals in main sections, found {p.svg_in_main_secs}"
            )
        if p.raw_parr_in_main_secs > 0:
            errors.append(
                f"Forbidden raw text .parr arrow divs in main sections: {p.raw_parr_in_main_secs}"
            )

    # 3. Speaker scripts & cue gates
    for sc in req_scripts:
        if sc not in seen:
            errors.append(f"Missing speaker script block: {sc}")
    for fid in p.cue_focus:
        if fid not in seen:
            errors.append(f"Cue data-focus target missing id: {fid}")
    scene_keys = set(re.findall(args.scene_pattern, raw))
    for sid in p.cue_scenes:
        if sid not in scene_keys:
            errors.append(f"Cue data-scene not found in JS map: {sid}")

    # 4. EV articles: grade + verbatim match
    ev_articles = {k: v for k, v in p.articles.items() if "ev" in v["cls"]}
    src_cache = load_sources(args.sources_dir, args.extra_file, errors)
    ev_grades: dict[str, str] = {}
    for ev_id, node in sorted(ev_articles.items()):
        grade = node["attrs"].get("data-grade") or ""
        if grade not in ("A", "B", "C", "D"):
            errors.append(f"{ev_id} invalid data-grade: {grade!r}")
        ev_grades[ev_id] = grade
        df = node["attrs"].get("data-file") or ""
        if df not in src_cache:
            errors.append(f"{ev_id} unknown/missing data-file: {df}")
            continue
        if not node["bq"]:
            errors.append(f"{ev_id} missing blockquote")
            continue
        q = norm("".join(node["bq"]))
        if q not in src_cache[df]:
            errors.append(f"{ev_id} blockquote NOT found verbatim in {df}: {q[:80]}...")

    for ev_id in p.rev_evs:
        if ev_id not in ev_articles:
            errors.append(f".rev references missing EV: {ev_id}")

    # 5. Main block evidence rules
    for blk in p.main_blocks:
        txt = blk["text"].strip()
        if not txt:
            continue
        evs = blk["evs"]
        if not evs:
            errors.append(
                f"Block <{blk['tag']} id={blk['id']}> missing [data-ev]: {txt[:60]}"
            )
            continue
        grades = {ev_grades.get(e, "") for e in evs}
        if grades == {"C"} and not ("待核实" in txt or "底稿口径" in txt):
            errors.append(
                f"C-only block <{blk['tag']} id={blk['id']}> missing 待核实/底稿口径: {txt[:60]}"
            )
        if "D" in grades and not ("参考" in txt or "推论" in txt):
            errors.append(
                f"D-cited block <{blk['tag']} id={blk['id']}> missing 参考/推论: {txt[:60]}"
            )
        if blk["id"].startswith(("TR-", "ST-")) and "拟定" not in txt:
            errors.append(f"{blk['id']} row missing 拟定: {txt[:60]}")

    # 6. Popups
    req_marks = ("①", "②", "③", "④", "⑤") if args.layers == 5 else ("①", "②", "③")
    pop_articles = {k: v for k, v in p.articles.items() if "pop" in v["cls"]}
    for pid in sorted(set(p.pop_refs)):
        if pid not in pop_articles:
            errors.append(f"data-pop missing article: {pid}")
            continue
        txt = "".join(pop_articles[pid]["text"])
        for mark in req_marks:
            if mark not in txt:
                errors.append(f"Popup {pid} missing {mark}")
        if args.layers == 5 and not p.art_has_code.get(pid):
            errors.append(f"Popup {pid} layer ④ missing <code>/<pre> code anchor")
        if args.require_code_anchor:
            if not any(m in txt for m in ("高层抽象", "本质", "核心")):
                errors.append(f"Popup {pid} missing high-level abstraction marker (高层抽象/本质/核心)")
            if not any(m in txt for m in ("代码落点", "代码落位", "契约与配置")):
                errors.append(f"Popup {pid} missing code anchor marker (代码落点/代码落位/契约与配置)")
            concrete_re = re.compile(
                r"(?:<=|>=|!=|==|->|=|\d+\s*(?:ms|s|d|天|条|字|MB|KB|B|表|态|项|%|pp)\b|"
                r"\b(?:SELECT|UPDATE|WHERE|LIMIT|IS NULL|assert\(|REGEX)\b|\bIN\s*\(|\[a-z\]|"
                r"\b[A-Z]{2,}_[A-Z0-9_]+\b|\b(?:UPSERT|DELETE|CURRENT|RETIRED|ALLOWED|FILTERED|REJECT|QUEUE)\b|"
                r"未建|未启用|未分流|未拆|未引入|无代码|零依赖|待补建|拟定|fail-open|只读|联调收口)"
            )
            raw_art = re.search(rf'<article[^>]*id="{re.escape(pid)}"[^>]*>.*?</article>', raw, re.S)
            if raw_art:
                for pre_m in re.finditer(r"<pre[^>]*>(.*?)</pre>", raw_art.group(0), re.S):
                    pre_txt = html.unescape(pre_m.group(1))
                    if re.search(r"@(?:Post|Get|Put|Delete|Patch|Request)Mapping\s*\(", pre_txt):
                        errors.append(f"Popup {pid} <pre> contains low-entropy HTTP mapping shell (write real discriminator/enum/default/branch)")
                    if re.search(r"@RequestBody\s+String\s+payload\b", pre_txt):
                        errors.append(f"Popup {pid} <pre> contains opaque @RequestBody String payload shell")
                    if re.search(r"\([^)]*,\s*\.\.\.\s*\)", pre_txt):
                        errors.append(f"Popup {pid} <pre> contains truncated parameter ellipsis ', ...)' shell")
                    if not concrete_re.search(pre_txt):
                        errors.append(f"Popup {pid} <pre> lacks concrete high-entropy fact (threshold/enum/SQL/boundary)")

    # 6b. Glossary / term-card gates
    term_articles = {k: v for k, v in p.articles.items() if "term-card" in v["cls"]}
    used_terms = set(p.term_refs)
    for tid in sorted(used_terms):
        if tid not in term_articles:
            errors.append(f"Inline .term references missing glossary card: {tid}")
    for tid, node in sorted(term_articles.items()):
        txt = "".join(node["text"])
        for mark in req_marks:
            if mark not in txt:
                errors.append(f"Glossary card {tid} missing layer {mark}")
        if args.layers == 5 and not p.art_has_code.get(tid):
            errors.append(f"Glossary card {tid} layer ④ missing <code>/<pre> code anchor")
        if args.require_code_anchor:
            if not any(m in txt for m in ("高层抽象", "本质", "核心")):
                errors.append(f"Glossary card {tid} missing high-level abstraction marker (高层抽象/本质/核心)")
            if not any(m in txt for m in ("代码落点", "代码落位", "契约与配置")):
                errors.append(f"Glossary card {tid} missing code anchor marker (代码落点/代码落位/契约与配置)")
            raw_t = re.search(rf'<article[^>]*id="{re.escape(tid)}"[^>]*>.*?</article>', raw, re.S)
            if raw_t:
                m_s4 = re.search(r"<s4>(.*?)</s4>", raw_t.group(0), re.S)
                if m_s4:
                    s4_txt = html.unescape(re.sub(r"<[^>]+>", " ", m_s4.group(1)))
                    if not re.search(
                        r"(?:<=|>=|!=|==|->|=|\d+\s*(?:ms|s|d|天|条|字|MB|KB|B|表|态|项|%|pp)\b|"
                        r"\b(?:SELECT|UPDATE|WHERE|LIMIT|IS NULL|assert\(|REGEX)\b|\bIN\s*\(|\[a-z\]|"
                        r"\b[A-Z]{2,}_[A-Z0-9_]+\b|\b(?:UPSERT|DELETE|CURRENT|RETIRED|ALLOWED|FILTERED|REJECT|QUEUE)\b|"
                        r"未建|未启用|未分流|未拆|未引入|无代码|零依赖|待补建|拟定|fail-open|只读|联调收口)",
                        s4_txt,
                    ):
                        errors.append(f"Glossary card {tid} layer ④ lacks concrete high-entropy fact")
        owner = node["attrs"].get("data-owner") or ""
        if owner not in VALID_OWNERS:
            errors.append(f"Glossary card {tid} invalid/missing data-owner: {owner!r}")
        if owner not in txt:
            errors.append(
                f"Glossary card {tid} missing visible ownership badge text: {owner}"
            )
        if tid not in used_terms:
            errors.append(f"Unused glossary card (not referenced in body/popups): {tid}")
    for must_term in req_terms:
        if must_term not in used_terms:
            errors.append(f"Core concept not wrapped as clickable .term: {must_term}")

    # 7. Required & forbidden strings
    decoded_raw = html.unescape(raw)
    for s in args.required:
        if s not in decoded_raw:
            errors.append(f"Missing required string: {s}")
    for s in args.forbidden:
        if s in decoded_raw:
            errors.append(f"Forbidden string found: {s}")

    size_kb = target.stat().st_size / 1024
    print(f"File: {target} ({size_kb:.1f} KB)")
    print(
        f"IDs: {len(p.ids)} (unique: {len(seen)}) | EVs: {len(ev_articles)} | "
        f"Terms: {len(term_articles)} ({len(p.term_refs)} inline refs) | "
        f"Cues: {len(p.cue_focus)} | SVGs in main: {p.svg_in_main_secs} | raw .parr: {p.raw_parr_in_main_secs} | "
        f"Tables in main sections: {len(p.tables_in_main_secs)} | "
        f"Popups: {len(set(p.pop_refs))}"
    )
    if size_kb > args.max_kb:
        errors.append(f"HTML too large: {size_kb:.1f} KB > {args.max_kb:.0f} KB")
    if errors:
        print(f"\nFAILED with {len(errors)} error(s):")
        for e in errors:
            print("  -", e)
        return 1
    print("PASSED: 0 errors")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
