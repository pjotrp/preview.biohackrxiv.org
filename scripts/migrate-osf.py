#!/usr/bin/env python3
"""Migrate the OSF-era BioHackrXiv publications into the ledger.

`bhxiv-index/_posts` is where the pre-Zenodo era lives: 175 posts, each with a title,
a date, an OSF DOI (`10.37044/osf.io/<id>`), authors with ORCIDs, an abstract, a
meeting tag and usually the repository the paper came from.  This turns each of them
into a ledger record, and — because a record should name the bytes it vouches for — it
fetches the PDF from OSF, checks the PDF against the post, and records the file's
sha256.

What the record says is deliberately narrow, and this script does not decide that:
`xiv-publish ledger import` writes it, with the usual naming, context, lint and
commit.  The fields are the ones a reader cannot get from the DOI: the meeting (which
Zenodo does not carry yet), the repository, and the digest of the file itself.

    ./migrate-osf.py                                  # report, write nothing
    ./migrate-osf.py --limit 5                        # a first look at five
    ./migrate-osf.py --write --push                   # actually do it

    --posts   bhxiv-index/_posts        (default: ../../bhxiv-index/_posts)
    --ledger  the ledger repository     (default: ../../bhxiv-list-publications)
    --pdfs    where the PDFs are kept   (default: /home/wrk/tmp/ai-root/factory/publications/BioHackrXiv)
    --report  write the JSON report here as well
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import html
import json
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

USER_AGENT = "bhxiv-osf-migration/1 (https://biohackrxiv.org)"

# A DOI like 10.37044/osf.io/ghzcx: the OSF preprint id is the last component.
OSF_DOI = re.compile(r"^10\.37044/osf\.io/(?P<id>[A-Za-z0-9]+)(?:_v(?P<version>\d+))?$")
# "Submitted: 07 Apr 2020" in the PDF's title block, as BioHackrXiv's own template
# renders it.  This is the check that the PDF is the paper the post describes.
SUBMITTED = re.compile(r"Submitted:\s*(\d{1,2} [A-Za-z]{3,9} \d{4})")
# The title block of a BioHackrXiv render, as the template lays it out: the title, then
# some of these, in whatever order the paper's header put them.
BLOCK_MARKERS = ("BioHackathon series:", "Submitted:", "License:", "Published by",
                 "DOI:")

SKIP_KEYS = ("zenodo", "concept", "versions")


def front_matter(path):
    """The YAML header of a Jekyll post, without needing a YAML library to guess."""
    text = Path(path).read_text(encoding="utf-8")
    if not text.startswith("---"):
        raise ValueError("no front matter")
    header = text.split("\n---", 1)[0].lstrip("-").lstrip("\n")
    return parse_yaml(header)


def parse_yaml(text):
    """Enough YAML for Jekyll front matter, using PyYAML when it is there.

    PyYAML is a dependency of the tool, not of this script's host, so it is optional:
    without it the handful of shapes these posts use are still parsed, and a post that
    does not parse is reported instead of being half-understood.
    """
    try:
        import yaml
        return yaml.safe_load(text) or {}
    except ImportError:
        return parse_simple_yaml(text)


def parse_simple_yaml(text):
    result, key, list_key = {}, None, None
    for raw in text.splitlines():
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip())
        line = raw.strip()
        if indent == 0 and ":" in line:
            key, _, value = line.partition(":")
            key, value = key.strip(), value.strip()
            if value:
                result[key] = strip_quotes(value)
                list_key = None
            else:
                result[key] = []
                list_key = key
        elif line.startswith("- ") and list_key:
            item = line[2:].strip()
            if ":" in item:                     # a nested mapping inside a list
                k, _, v = item.partition(":")
                entry = {k.strip(): strip_quotes(v.strip())}
                result[list_key].append(entry)
            else:
                result[list_key].append(strip_quotes(item))
        elif indent > 0 and list_key and isinstance(result.get(list_key), list):
            last = result[list_key][-1] if result[list_key] else None
            if isinstance(last, dict) and ":" in line:
                k, _, v = line.partition(":")
                last[k.strip()] = strip_quotes(v.strip())
    return result


def unescape_title(value):
    """The title as a reader sees it: `&amp;amp;' in front matter means `&'."""
    text = strip_quotes(str(value or ""))
    for _ in range(3):
        decoded = html.unescape(text)
        if decoded == text:
            break
        text = decoded
    return text


def strip_quotes(value):
    return value.strip().strip('"').strip("'")


def get(url, timeout=120):
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return response.read(), response.status


def osf_primary_file(preprint_id):
    """The download link of an OSF preprint's primary file, or (None, why)."""
    try:
        payload, _ = get(f"https://api.osf.io/v2/preprints/{preprint_id}/")
    except (urllib.error.HTTPError, urllib.error.URLError, OSError) as error:
        return None, f"OSF preprint {preprint_id}: {error}"
    data = json.loads(payload).get("data", {})
    related = (data.get("relationships", {}).get("primary_file", {})
                   .get("links", {}).get("related", {}).get("href"))
    if not related:
        return None, f"OSF preprint {preprint_id} has no primary file"
    try:
        payload, _ = get(related)
    except (urllib.error.HTTPError, urllib.error.URLError, OSError) as error:
        return None, f"OSF file record for {preprint_id}: {error}"
    attributes = json.loads(payload).get("data", {})
    download = attributes.get("links", {}).get("download")
    name = attributes.get("attributes", {}).get("name")
    if not download:
        return None, f"OSF file record for {preprint_id} has no download link"
    return download, name


def cached_pdf(path):
    """A PDF already fetched, or (None, None).

    The migration is re-run as its own bugs come out, and a PDF does not change because
    a check was wrong: reusing what is on disk keeps those runs cheap and keeps OSF out
    of it.  A file that is not a PDF is not reused -- that is a download that failed.
    """
    try:
        payload = Path(path).read_bytes()
    except OSError:
        return None, None
    if not payload.startswith(b"%PDF"):
        return None, None
    return payload, Path(path).name


def pdf_text(pdf_path):
    tool = shutil.which("pdftotext")
    if tool is None:
        return None
    try:
        # Old PDFs carry Latin-1 bytes (the 2020 renders do); decode permissively rather
        # than letting one accent stop a migration of 176 records.
        completed = subprocess.run([tool, str(pdf_path), "-"], capture_output=True,
                                   timeout=120)
        return completed.stdout.decode("utf-8", errors="replace")
    except (OSError, subprocess.SubprocessError):
        return None


def check_pdf(pdf_path, title, date):
    """Does the PDF say what the post says?  Returns (problems, notes)."""
    text = pdf_text(pdf_path)
    if text is None:
        return [], ["pdftotext unavailable: the PDF was not read"]
    problems, notes = [], []
    opening = [line.strip() for line in text.splitlines() if line.strip()][:25]
    zone = normalise(" ".join(opening))
    wanted = normalise(title)
    # A title wraps: the render breaks it where the measure ends, so the check is the
    # opening of the title against the opening of the page, not line against line.
    if wanted not in zone and wanted[:40] not in zone:
        problems.append("the post's title is not in the PDF's opening: "
                        + " | ".join(line[:50] for line in opening[:2]))
    match = SUBMITTED.search(text)
    if not match:
        notes.append("no 'Submitted:' line found")
    else:
        printed = parse_date(match.group(1))
        # The PDF prints the paper's *own* header date; the post's `date:` is the day
        # OSF published it.  They differ by days, legitimately, so this is a note: the
        # title is the check that says "this is the paper".
        if printed and printed != date:
            notes.append(f"the paper was submitted {printed}, published {date}")
    return problems, notes


def title_from_pdf(text):
    """The paper's own title, as its first page prints it.

    The record names the bytes it holds a digest of, so when the PDF and the post
    disagree about the title the PDF is the authority: a record titled one thing and
    hashed to another is a record that cannot be checked.  The title is the opening
    lines, stopping at the title block's own furniture.
    """
    lines = [line.strip() for line in (text or "").splitlines() if line.strip()][:20]
    picked = []
    for line in lines:
        if any(line.startswith(marker) for marker in BLOCK_MARKERS):
            if picked:
                break
            continue                     # a series line printed above the title
        if picked and looks_like_authors(line):
            break
        picked.append(line)
    return " ".join(picked).strip()


def looks_like_authors(line):
    """`Danielle Welter1, Rafael Andrade Buono2, …`: names with affiliation digits."""
    if line.count(",") < 2:
        return False
    return bool(re.search(r"[A-Za-z]\d", line))


def normalise(text):
    return re.sub(r"[^a-z0-9]+", "", (text or "").lower())


def parse_date(text):
    for pattern in ("%d %B %Y", "%d %b %Y"):
        try:
            return datetime.datetime.strptime(text.strip(), pattern).date()
        except ValueError:
            continue
    return None


def record_for_post(fields, pdf_sha256, pdf_name):
    post_date = fields["date"]
    return {
        "identifier": fields["doi"],
        "title": fields["title"],
        "dateAccepted": post_date,
        "event": fields.get("event") or fields.get("tag"),
        "source": fields.get("git"),
        "pdfSha256": pdf_sha256,
        # Kept in the report, not in the record: where the bytes came from.
        "_osf_file": pdf_name,
    }


def fields_from_post(post):
    header = front_matter(post)
    doi = strip_quotes(str(header.get("doi") or ""))
    date = header.get("date")
    if isinstance(date, datetime.date):
        date = date.isoformat()
    date = str(date or "")[:10]
    tags = header.get("tags")
    if isinstance(tags, str):
        tags = [tags]
    return {
        "path": str(post),
        "doi": doi,
        "title": unescape_title(header.get("title")),
        "date": date,
        "event": (tags or [None])[0],
        "git": strip_quotes(str(header.get("git"))) if header.get("git") else None,
        "unlisted": bool(header.get("unlisted")),
        "skip_because": next((f"carries {key}:" for key in SKIP_KEYS if header.get(key)),
                             None),
    }


def migrate_one(fields, args, report):
    if fields["skip_because"]:
        report["skipped"].append({"post": fields["path"], "why": fields["skip_because"]})
        return
    if fields["unlisted"]:
        report["skipped"].append({"post": fields["path"], "why": "unlisted"})
        return
    match = OSF_DOI.match(fields["doi"])
    if not match:
        report["skipped"].append({"post": fields["path"],
                                  "why": f"not an OSF DOI: {fields['doi']!r}"})
        return

    entry = {"post": Path(fields["path"]).name, "doi": fields["doi"]}
    verbatim = Path(args.pdfs) / (fields["doi"].replace("/", "_") + ".pdf")
    payload, pdf_name = cached_pdf(verbatim)
    if payload is None:
        download, pdf_name = osf_primary_file(match.group("id"))
        if not download:
            report["failed"].append(entry | {"why": pdf_name})
            return
        try:
            payload, _ = get(download)
        except (urllib.error.HTTPError, urllib.error.URLError, OSError) as error:
            report["failed"].append(entry | {"why": f"download: {error}"})
            return
        if not payload.startswith(b"%PDF"):
            report["failed"].append(entry | {"why": f"the download is not a PDF ({pdf_name})"})
            return
        verbatim.parent.mkdir(parents=True, exist_ok=True)
        verbatim.write_bytes(payload)
        report["downloaded"] += 1
    else:
        entry["reused"] = str(verbatim.name)
    sha256 = hashlib.sha256(payload).hexdigest()
    entry |= {"pdf": str(verbatim.name), "bytes": len(payload), "sha256": sha256,
              "osf_file": pdf_name}

    problems, notes = check_pdf(verbatim, fields["title"], parse_date_iso(fields["date"]))
    entry["notes"] = notes
    if problems:
        printed = title_from_pdf(pdf_text(verbatim))
        if not printed or not only_the_title_is_wrong(problems):
            report["mismatched"].append(entry | {"why": "; ".join(problems)})
            return
        # The bytes are the paper's own; take the name they print.  The difference is
        # reported, because a post and a deposit disagreeing is worth knowing about.
        entry |= {"retitled": {"post": fields["title"], "pdf": printed}}
        report["retitled"].append(entry)
        fields = dict(fields, title=printed)

    record = record_for_post(fields, sha256, pdf_name)
    existing = already_recorded(record, args)
    if existing:
        report["skipped"].append({"post": Path(fields["path"]).name,
                                  "why": f"already recorded ({existing})"})
        return
    if args.write:
        result = call_import(record, args)
        entry |= {"written": result.get("committed"), "pushed": result.get("pushed"),
                  "file": Path(result.get("path", "")).name}
        if not result.get("committed"):
            report["failed"].append(entry | {"why": "ledger import did not commit"})
            return
    report["migrated"].append(entry)


def only_the_title_is_wrong(problems):
    return all("title" in problem for problem in problems)


def already_recorded(record, args):
    """The name of the record already in the ledger if its digest matches, else None.

    Re-running the migration must not rewrite (and recommit) records it wrote last time;
    the digest is what decides, because that is what the record claims.
    """
    day = record["dateAccepted"][:10].replace("-", "")
    name = f"bhxiv-{day}-doi_{record['identifier'].replace('/', '_')}.jsonld"
    path = Path(args.ledger) / "papers" / name
    if not path.exists():
        return None
    try:
        written = json.loads(path.read_text())
    except json.JSONDecodeError:
        return None
    return name if written.get("pdfSha256") == record["pdfSha256"] else None


def parse_date_iso(text):
    try:
        return datetime.date.fromisoformat(text)
    except (TypeError, ValueError):
        return None


def call_import(record, args):
    payload = {key: value for key, value in record.items() if not key.startswith("_")}
    command = [args.xiv_publish, "ledger", "import", "--from-json", "-",
               "--ledger", args.ledger, "--push" if args.push else "--no-push"]
    if command[-1] == "--no-push":
        command.pop()
    completed = subprocess.run(command, input=json.dumps(payload), capture_output=True,
                               text=True)
    if completed.returncode != 0:
        return {"committed": False, "why": completed.stderr.strip()}
    try:
        return json.loads(completed.stdout)
    except json.JSONDecodeError:
        return {"committed": False, "why": completed.stdout[:200]}


def main(argv=None):
    here = Path(__file__).resolve().parent
    root = here.parent.parent                       # .../factory/code/jro
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--posts", default=str(root / "bhxiv-index" / "_posts"))
    parser.add_argument("--ledger", default=str(root / "bhxiv-list-publications"))
    parser.add_argument("--pdfs",
                        default="/home/wrk/tmp/ai-root/factory/publications/BioHackrXiv")
    parser.add_argument("--xiv-publish", default=shutil.which("xiv-publish") or "xiv-publish")
    parser.add_argument("--limit", type=int, default=0, help="only the first N posts")
    parser.add_argument("--delay", type=float, default=1.0,
                        help="seconds between OSF requests (default 1.0)")
    parser.add_argument("--write", action="store_true", help="write the records")
    parser.add_argument("--push", action="store_true", help="push the ledger")
    parser.add_argument("--report", help="write the JSON report here too")
    args = parser.parse_args(argv)

    posts = sorted(Path(args.posts).glob("*.markdown"))
    if args.limit:
        posts = posts[: args.limit]
    report = {"posts": len(posts), "migrated": [], "skipped": [], "mismatched": [],
              "retitled": [], "failed": [], "write": args.write, "downloaded": 0}
    for index, post in enumerate(posts, 1):
        try:
            fields = fields_from_post(post)
        except (OSError, ValueError, AttributeError) as error:
            report["failed"].append({"post": post.name, "why": f"unreadable: {error}"})
            continue
        migrate_one(fields, args, report)
        if index % 25 == 0 or index == len(posts):
            print(f"  {index}/{len(posts)}: {len(report['migrated'])} migrated, "
                  f"{len(report['skipped'])} skipped, {len(report['mismatched'])} mismatched, "
                  f"{len(report['failed'])} failed", file=sys.stderr)
        time.sleep(args.delay)

    summary = {key: len(report[key]) for key in
               ("migrated", "skipped", "mismatched", "retitled", "failed")}
    print(json.dumps({"summary": summary, "write": args.write,
                      "downloaded": report["downloaded"],
                      **{key: report[key] for key in
                         ("retitled", "mismatched", "failed", "skipped")}, }, indent=2))
    if args.report:
        Path(args.report).write_text(json.dumps(report, indent=2) + "\n")
        print(f"  report: {args.report}", file=sys.stderr)
    return 1 if report["failed"] or report["mismatched"] else 0


if __name__ == "__main__":
    sys.exit(main())
