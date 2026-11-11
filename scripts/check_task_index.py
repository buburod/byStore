#!/usr/bin/env python3
"""Check the canonical roadmap task index against its task records."""

import json
import re
import sys
from collections import Counter
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
ROADMAP = ROOT / "docs" / "roadmap"
INDEX_PATH = ROADMAP / "task-index.md"
EXECUTION_PATH = ROADMAP / "execution.md"
BEGIN = "<!-- BEGIN ROADMAP SEQUENCE -->"
END = "<!-- END ROADMAP SEQUENCE -->"
ROW_POSITION = re.compile(r"^\d{3}(?:\s+x)?$")
TASK_LINK = re.compile(r"\[([^]]+)\]\(([^)]+)\)")
RECORD_HEADING = re.compile(r"^####\s+([^—]+)—\s+(.+)$", re.MULTILINE)
RECORD_JSON = re.compile(r"```yaml\s*(\{.*?\})\s*```", re.DOTALL)

# An IMPLEMENTED provider can still have an undelivered named output. These
# phrases are used by the canonical dependency evidence for those cases.
PARTIAL_OUTPUT_MARKERS = (
    "partial —",
    "remains an undelivered implementation input",
    "not the final repaired artifact",
)


def fail(message):
    raise ValueError(message)


def task_record(row, contents):
    filename, anchor = row["task_link"].split("#", 1)
    path = (ROADMAP / filename).resolve()
    try:
        path.relative_to(ROADMAP.resolve())
    except ValueError:
        fail(f"task link escapes roadmap directory: {row['task_link']}")

    source = contents.setdefault(path, path.read_text(encoding="utf-8"))
    marker = f'<a id="{anchor}"></a>'
    if source.count(marker) != 1:
        fail(f"expected one task anchor for {row['task_id']}: {row['task_link']}")
    start = source.index(marker)
    next_anchor = source.find("<a id=\"bst-", start + len(marker))
    section = source[start:next_anchor if next_anchor >= 0 else None]
    heading = RECORD_HEADING.search(section)
    encoded = RECORD_JSON.search(section)
    if not heading or not encoded:
        fail(f"task record is missing a heading or JSON contract: {row['task_id']}")
    try:
        record = json.loads(encoded.group(1))
    except json.JSONDecodeError as error:
        fail(f"invalid task record JSON for {row['task_id']}: {error}")

    if heading.group(1).strip() != row["task_id"]:
        fail(f"task ID mismatch at position {row['position']}")
    if heading.group(2).strip() != row["title"]:
        fail(f"task title mismatch at position {row['position']}")
    if record.get("implementation_status") != row["implementation"]:
        fail(f"implementation status mismatch for {row['task_id']}")
    if record.get("validation_status") != row["validation"]:
        fail(f"validation status mismatch for {row['task_id']}")
    return record


def parse_rows(index):
    if index.count(BEGIN) != 1 or index.count(END) != 1:
        fail("task index must have exactly one sequence marker pair")
    if index.count("| Position | Task") != 1:
        fail("task index must contain exactly one canonical task table")
    block = index.split(BEGIN, 1)[1].split(END, 1)[0]
    lines = [line for line in block.splitlines() if line.strip()]
    if not lines or not lines[0].startswith("| Position"):
        fail("canonical table header is missing or preceded by prose")
    if any(not line.startswith("|") for line in lines):
        fail("non-table content interrupts the canonical task table")

    rows = []
    for line in lines[1:]:
        cells = [cell.strip() for cell in line.strip("|").split("|")]
        if not cells or not ROW_POSITION.fullmatch(cells[0]):
            continue
        if len(cells) != 8:
            fail(f"unexpected column count at position {cells[0]}")
        task = TASK_LINK.search(cells[1])
        batch = TASK_LINK.search(cells[2])
        if not task or not batch:
            fail(f"missing task or batch link at position {cells[0]}")
        try:
            pending = int(cells[7])
        except ValueError:
            fail(f"invalid pending-input count at position {cells[0]}")
        rows.append(
            {
                "position": int(cells[0][:3]),
                "task_id": task.group(1),
                "task_link": task.group(2),
                "batch_link": batch.group(2),
                "title": cells[3],
                "owner": cells[4],
                "implementation": cells[5],
                "validation": cells[6],
                "pending": pending,
            }
        )
    return block, rows


def pending_output_is_undelivered(dependency, records):
    provider = records.get(dependency.get("provider"))
    if provider is None:
        fail(f"dependency provider has no task record: {dependency.get('provider')}")
    if provider.get("implementation_status") != "IMPLEMENTED":
        return True
    evidence = str(dependency.get("evidence", "")).strip().lower()
    return any(marker in evidence for marker in PARTIAL_OUTPUT_MARKERS)


def main():
    index = INDEX_PATH.read_text(encoding="utf-8")
    block, rows = parse_rows(index)
    if len(rows) != 352:
        fail(f"expected 352 canonical task rows, found {len(rows)}")
    if len({row["task_id"] for row in rows}) != 352:
        fail("canonical task IDs are not unique")
    if [row["position"] for row in rows] != list(range(1, 353)):
        fail("canonical positions are not contiguous from 001 through 352")
    if re.search(r"^Position\s+\d+,\s+\[BST-", index, re.MULTILINE):
        fail("task-index contains task narrative outside the canonical table")

    contents = {EXECUTION_PATH: EXECUTION_PATH.read_text(encoding="utf-8")}
    records = {}
    for row in rows:
        records[row["task_id"]] = task_record(row, contents)
        batch_anchor = row["batch_link"].split("#", 1)[1]
        if contents[EXECUTION_PATH].count(f'<a id="{batch_anchor}"></a>') != 1:
            fail(f"batch anchor does not resolve for {row['task_id']}")

    for row in rows:
        dependencies = records[row["task_id"]].get("dependencies", {}).get("implementation", [])
        pending = sum(pending_output_is_undelivered(item, records) for item in dependencies)
        if pending != row["pending"]:
            fail(
                f"pending-input count mismatch for {row['task_id']}: "
                f"index={row['pending']} task-record dependencies={pending}"
            )

    implementations = Counter(row["implementation"] for row in rows)
    validations = Counter(row["validation"] for row in rows)
    if implementations != Counter({"DRAFT": 280, "READY": 20, "IMPLEMENTED": 30, "BLOCKED": 22}):
        fail(f"implementation summary counts disagree with rows: {dict(implementations)}")
    if validations != Counter({"NOT_RUN": 121, "PASS": 2, "BLOCKED": 229}):
        fail(f"validation summary counts disagree with rows: {dict(validations)}")

    print(
        "PASS: 352 unique ordered tasks; task and batch links, titles, statuses, "
        "pending-input counts and summary totals match canonical records; table is continuous."
    )


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        sys.exit(1)
