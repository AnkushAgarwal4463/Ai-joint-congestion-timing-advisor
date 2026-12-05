#!/usr/bin/env python3
"""Check that the AI advisor is wired into a repository checkout, and test it.

Run it from anywhere:

    python3 check_ai_advisor.py --repo-root .

It finds the project folder (the one holding scripts/flow_fir.tcl and rtl/),
then checks, and prints a PASS / WARN / FAIL line with a fix for each:

  1. the project folder and where the workflow expects it,
  2. that the scripts are the versions that contain the advisor,
  3. that the FIR RTL supports 4 to 32 taps,
  4. that the shell, Python and Tcl files are syntactically sound,
  5. that the generated advice files exist,
  6. a real test: every advice file is loaded by the Tcl advisor in tclsh and
     the decisions for a ZERO and an OVERFLOW case are checked.

Exit code 1 if anything FAILs, so it can also run in CI.
"""

from __future__ import annotations

import argparse
import csv
import py_compile
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

rows: list[tuple[str, str, str, str]] = []


def add(status: str, name: str, detail: str = "", fix: str = "") -> None:
    rows.append((status, name, detail, fix))


def read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return ""


def find_projects(repo: Path) -> list[Path]:
    found = []

    for flow in sorted(repo.rglob("flow_fir.tcl")):
        project = flow.parent.parent

        if flow.parent.name == "scripts" and (project / "rtl").is_dir():
            found.append(project)

    return found


def run_tcl(tclsh: str, script: str) -> tuple[str, str]:
    with tempfile.NamedTemporaryFile("w", suffix=".tcl", delete=False) as handle:
        handle.write(script)

    out = subprocess.run([tclsh, handle.name], capture_output=True,
                         text=True, timeout=300)
    Path(handle.name).unlink(missing_ok=True)
    return out.stdout, out.stderr


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo-root", default=".",
                        help="the folder that contains .github/ (repository root)")
    parser.add_argument("--project-dir", default=None,
                        help="the project folder, if it cannot be found automatically")
    parser.add_argument("--advice-dir", default="ai_advice",
                        help="folder of generated advice files, relative to the project")
    args = parser.parse_args()

    repo = Path(args.repo_root).resolve()

    # ------------------------------------------------------------ 1. layout
    if args.project_dir:
        project = Path(args.project_dir).resolve()
        candidates = [project]
    else:
        candidates = find_projects(repo)
        project = candidates[0] if candidates else None

    if project is None or not (project / "scripts" / "flow_fir.tcl").is_file():
        add("FAIL", "project folder found", f"no folder with scripts/flow_fir.tcl and rtl/ under {repo}",
            "run this from the repository root, or pass --project-dir")
        return report()

    project_rel = project.relative_to(repo).as_posix() if project != repo else "."
    add("PASS", "project folder found", project_rel)

    if len(candidates) > 1:
        others = ", ".join(c.relative_to(repo).as_posix() for c in candidates[1:])
        add("WARN", "more than one project copy in the repository",
            f"also found: {others}",
            "keep one copy; duplicates make it easy to edit the wrong one")

    workflows = sorted((repo / ".github" / "workflows").glob("*.y*ml")) \
        if (repo / ".github" / "workflows").is_dir() else []

    if not workflows:
        add("FAIL", "workflow at <repo>/.github/workflows/",
            f"no workflow file found under {repo}/.github/workflows",
            "GitHub only runs workflows from the repository root; add fir-physical-design.yml there")
    else:
        text = "\n".join(read(w) for w in workflows)
        wd = re.search(r"working-directory:\s*([^\s#]+)", text)
        expected = project_rel

        if wd and wd.group(1).strip("'\"") == expected:
            add("PASS", "workflow working-directory matches the project folder", expected)
        else:
            add("FAIL", "workflow working-directory matches the project folder",
                f"workflow says '{wd.group(1) if wd else 'not set'}', the project is at '{expected}'",
                f"use the workflow variant for this layout, or move the project to the repository root")

        if "AI_ADVICE_DIR" in text:
            add("PASS", "workflow can switch the AI advisor on (AI_ADVICE_DIR)")
        else:
            add("WARN", "workflow can switch the AI advisor on (AI_ADVICE_DIR)",
                "the variable is not mentioned in any workflow",
                "use the workflow with the use_ai_advice input")

    # ------------------------------------------------------------ 2. versions
    scripts = project / "scripts"
    fingerprints = {
        "run_fir_flow.sh": ["GRT_ADJ", "FLOORPLAN_MODE"],
        "flow_fir.tcl": ["AI_ADVICE_DIR", "fir_ai_advise_auto"],
        "extract_fir_features.py": ["parse_def_geometry"],
        "ai_congestion_advisor.tcl": ["fir_ai_advise_auto", "fir_ai_validate_advice"],
        "run_grt_sweep.sh": ["SWEEP_PARAMS"],
        "build_fir_dataset.py": ["congestion_class"],
    }

    for name, needles in fingerprints.items():
        path = scripts / name
        body = read(path)

        if not path.is_file():
            add("FAIL", f"scripts/{name} present", "missing", "copy it from the project package")
        elif all(n in body for n in needles):
            add("PASS", f"scripts/{name} is the current version")
        else:
            missing = [n for n in needles if n not in body]
            add("FAIL", f"scripts/{name} is the current version",
                f"an older version: missing {missing}",
                "replace it with the file from the project package")

    # ------------------------------------------------------------ 3. RTL
    rtl = read(project / "rtl" / "fir_filter.v")

    if not rtl:
        add("FAIL", "rtl/fir_filter.v present")
    elif "31:" in rtl and "ifndef SYNTHESIS" in rtl:
        add("PASS", "FIR RTL supports 4 to 32 taps (32 coefficients)")
    else:
        add("FAIL", "FIR RTL supports 4 to 32 taps (32 coefficients)",
            "the coefficient table stops early or the $error check is visible to synthesis",
            "taps above 12 fail in Yosys or silently repeat the same netlist; use rtl/fir_filter.v from the package")

    # ------------------------------------------------------------ 4. syntax
    for name in ("run_fir_flow.sh", "run_grt_sweep.sh"):
        path = scripts / name

        if path.is_file():
            ok = subprocess.run(["bash", "-n", str(path)], capture_output=True).returncode == 0
            add("PASS" if ok else "FAIL", f"bash syntax: {name}")

    for name in ("extract_fir_features.py", "build_fir_dataset.py"):
        path = scripts / name

        if path.is_file():
            try:
                py_compile.compile(str(path), cfile=str(Path(tempfile.gettempdir()) / (name + "c")), doraise=True)
                add("PASS", f"python syntax: {name}")
            except py_compile.PyCompileError as exc:
                add("FAIL", f"python syntax: {name}", str(exc).splitlines()[-1])

    tclsh = shutil.which("tclsh") or shutil.which("tclsh8.6")

    if tclsh is None:
        add("WARN", "tclsh available for Tcl checks", "not found",
            "install it (Ubuntu: sudo apt-get install tcl; Colab: !apt-get install -y tcl) and run again")
    else:
        for name in ("flow_fir.tcl", "ai_congestion_advisor.tcl"):
            path = scripts / name

            if path.is_file():
                out, _ = run_tcl(tclsh, f"set fd [open {{{path}}}]\nset c [read $fd]\nclose $fd\n"
                                        "puts [expr {[info complete $c] ? \"COMPLETE\" : \"INCOMPLETE\"}]\n")
                add("PASS" if "COMPLETE" in out and "INCOMPLETE" not in out else "FAIL",
                    f"Tcl syntax (balanced): {name}")

    # ------------------------------------------------------------ 5. advice files
    advice_dir = project / args.advice_dir
    advice_files = sorted(advice_dir.glob("advice_*.tcl")) if advice_dir.is_dir() else []

    if not advice_files:
        add("FAIL", f"advice files in {project_rel}/{args.advice_dir}/",
            "folder missing or empty",
            f"unzip ai_advice_files.zip into {project_rel}/{args.advice_dir}/ and commit it")
    else:
        add("PASS", f"advice files in {project_rel}/{args.advice_dir}/", f"{len(advice_files)} files")

    # ------------------------------------------------------------ 6. real Tcl test
    lib = scripts / "ai_congestion_advisor.tcl"

    if tclsh and lib.is_file() and advice_files:
        out, err = run_tcl(tclsh, f"""
source {{{lib}}}
set ok 0
set bad 0
foreach f [glob {{{advice_dir}}}/advice_*.tcl] {{
    if {{[catch {{fir_ai_load_advice $f}} msg]}} {{ incr bad; puts "BADFILE|$f|$msg" }} else {{ incr ok }}
}}
puts "LOADED|$ok|$bad"
""")
        loaded = [l for l in out.splitlines() if l.startswith("LOADED|")]

        if loaded:
            good, bad = (int(x) for x in loaded[0].split("|")[1:])
            add("PASS" if bad == 0 and good > 0 else "FAIL",
                "Tcl advisor loads and validates every advice file",
                f"{good} valid, {bad} rejected",
                "regenerate the advice files with the notebook" if bad else "")
        else:
            add("FAIL", "Tcl advisor loads and validates every advice file",
                (err or out)[:200])

        # decisions on one ZERO and one OVERFLOW file (from the index, if present)
        index = advice_dir / "index.csv"
        picks = {}

        if index.is_file():
            with index.open(newline="", encoding="utf-8") as handle:
                for row in csv.DictReader(handle):
                    picks.setdefault(row["verdict"], row["file"])

        script = f"source {{{lib}}}\n"

        for verdict in ("ZERO", "OVERFLOW"):
            if verdict in picks:
                script += (f"set a [fir_ai_advise_from_tcl {{{advice_dir / picks[verdict]}}} 0.80 0.62]\n"
                           f"puts \"DECISION|{verdict}|[dict get $a level]|[dict get $a verdict]|"
                           f"[format %.2f [dict get $a density]]|[dict get $a routability]\"\n")

        out, err = run_tcl(tclsh, script)
        got = {l.split("|")[1]: l.split("|")[2:] for l in out.splitlines() if l.startswith("DECISION|")}

        if "ZERO" in picks:
            ok = got.get("ZERO") == ["ok", "ZERO", "0.80", "0"]
            add("PASS" if ok else "FAIL", "decision for a ZERO case: settings unchanged",
                f"level, verdict, density, routability = {got.get('ZERO')}")

        if "OVERFLOW" in picks:
            level, verdict, density, routability = (got.get("OVERFLOW") or ["", "", "9", "0"])
            ok = level == "high" and verdict == "OVERFLOW" and routability == "1" and float(density) <= 0.80
            add("PASS" if ok else "FAIL",
                "decision for an OVERFLOW case: routability-driven placement on, density not raised",
                f"level, verdict, density, routability = {got.get('OVERFLOW')}")

        if not picks:
            add("WARN", "decision tests", "index.csv missing, so no ZERO / OVERFLOW file could be chosen")

    # ------------------------------------------------------------ 7. extras
    extras = [p for p in ("tcl/ai_joint_advisor.tcl", "models") if (repo / p).exists()]

    if extras:
        add("INFO", "other advisor material in the repository",
            ", ".join(extras),
            "flow_fir.tcl uses scripts/ai_congestion_advisor.tcl only; the joint (timing) advisor is not called by the flow")

    if (project / "fir_project" / "runs").is_dir() and any((project / "fir_project" / "runs").iterdir()):
        add("WARN", "generated run folders are committed", f"{project_rel}/fir_project/runs",
            f"git rm -r --cached {project_rel}/fir_project and add it to .gitignore")

    return report()


def report() -> int:
    width = max((len(r[1]) for r in rows), default=10)
    print()

    for status, name, detail, fix in rows:
        line = f"[{status:4}] {name}"
        line += f"  - {detail}" if detail else ""
        print(line)

        if fix and status in ("FAIL", "WARN", "INFO"):
            print(f"         fix: {fix}")

    count = {s: sum(1 for r in rows if r[0] == s) for s in ("PASS", "WARN", "FAIL", "INFO")}
    print(f"\n{count['PASS']} passed, {count['WARN']} warnings, {count['FAIL']} failed")

    if count["FAIL"]:
        print("NOT READY: fix the FAIL items first.")
        return 1

    print("READY: the advisor is wired in and its Tcl logic works. "
          "Next: run the workflow with use_ai_advice and check the log (see RUNBOOK.md).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
