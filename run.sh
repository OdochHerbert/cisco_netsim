#!/usr/bin/env bash
#
#  run.sh — start the whole CCNP NetSim project in one command.
#
#  What "the whole project" means here, concretely:
#    · a virtual environment with the three dependencies installed
#    · the database created (library.db) and reported on
#    · the source files checked to be present
#    · the Flask app running on a free port, with its URL printed
#
#  Everything is idempotent: run it twice, nothing breaks. Run it a hundred
#  times. It only reinstalls when requirements.txt actually changed.
#
#    ./run.sh                 start (sets everything up on first run)
#    ./run.sh --reset-db      back up and empty the database, then start
#    ./run.sh --test          run the test suite (403 tests) and exit
#    ./run.sh --docs          rebuild the source documentation and exit
#    ./run.sh --check         set everything up, verify it, do not serve
#    ./run.sh --stop          stop a server started by this script
#    ./run.sh --force-files   overwrite project files with the embedded copies
#
#  NOTE on the database
#  --------------------
#  Everything is stored in SQLite — one file, library.db, next to this script.
#  It is created automatically: no database server, nothing extra to install.
#  Add your own topics, chapters, quizzes and labs by importing Markdown (.md)
#  files from the app; they are saved into library.db. Back it up by copying
#  that one file.
#
set -Eeuo pipefail

# ----------------------------------------------------------------- setup vars
APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$APP_DIR"

APP_FILE="app.py"
REQS="requirements.txt"
VENV="$APP_DIR/.venv"
DB_FILE="$APP_DIR/library.db"
RUN_DIR="$APP_DIR/.run"
PID_FILE="$RUN_DIR/app.pid"
LOG_FILE="$RUN_DIR/app.log"
STAMP_FILE="$VENV/.deps-installed"

PORT="${PORT:-5000}"
MODE="serve"          # serve | test | docs | check | stop
RESET_DB=0
FORCE_FILES=0
REINSTALL=0

# ------------------------------------------------------------------- output
if [ -t 1 ]; then
  B=$'\033[1m'; DIM=$'\033[2m'; RED=$'\033[31m'; GRN=$'\033[32m'
  YEL=$'\033[33m'; BLU=$'\033[36m'; OFF=$'\033[0m'
else
  B=; DIM=; RED=; GRN=; YEL=; BLU=; OFF=
fi

step()  { printf '\n%s▸ %s%s\n' "$BLU$B" "$*" "$OFF"; }
ok()    { printf '%s  ✓%s %s\n' "$GRN" "$OFF" "$*"; }
info()  { printf '%s  ·%s %s\n' "$DIM" "$OFF" "$*"; }
warn()  { printf '%s  !%s %s\n' "$YEL" "$OFF" "$*"; }
die()   { printf '\n%s✗ %s%s\n\n' "$RED$B" "$*" "$OFF" >&2; exit 1; }

trap 'die "failed at line $LINENO — nothing was left half-started"' ERR

# ------------------------------------------------------------------- args
usage() {
  sed -n '3,/^set -Eeuo/{/^set -Eeuo/!p}' "${BASH_SOURCE[0]}" \
    | sed 's/^#//; s/^ //' \
    | sed '/^$/N;/^\n$/D'
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    --port)      PORT="${2:?--port needs a number}"; shift 2 ;;
    --port=*)    PORT="${1#*=}"; shift ;;
    --reset-db)  RESET_DB=1; shift ;;
    --test)      MODE="test"; shift ;;
    --docs)      MODE="docs"; shift ;;
    --check)     MODE="check"; shift ;;
    --stop)      MODE="stop"; shift ;;
    --mongo)     echo "  (MongoDB is no longer used — everything is stored in library.db)"; shift ;;
    --reinstall) REINSTALL=1; shift ;;
    --force-files) FORCE_FILES=1; shift ;;
    -h|--help)   usage ;;
    *)           die "unknown option: $1   (try ./run.sh --help)" ;;
  esac
done

mkdir -p "$RUN_DIR"

# ------------------------------------------------------------------- stop
if [ "$MODE" = "stop" ]; then
  step "Stopping"
  stopped=0
  for f in "$PID_FILE"; do
    [ -f "$f" ] || continue
    pid="$(cat "$f" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.2; done
      kill -9 "$pid" 2>/dev/null || true
      ok "stopped $(basename "$f" .pid) (pid $pid)"
      stopped=1
    fi
    rm -f "$f"
  done
  [ "$stopped" = 1 ] || info "nothing was running"
  exit 0
fi

# ------------------------------------------------------------------- files
# Every project file is embedded below. Missing ones are written; existing
# ones are never touched (use --force-files to overwrite them all).
step "Project files"
mkdir -p engine templates static tests examples
CREATED=0; KEPT=0
write_file() {
  if [ -e "$1" ] && [ "$FORCE_FILES" = 0 ]; then
    cat >/dev/null; KEPT=$((KEPT+1))
  else
    mkdir -p "$(dirname "$1")"; cat > "$1"; CREATED=$((CREATED+1)); info "wrote $1"
  fi
}
write_file 'app.py' <<'__KC_EOF_7f3a91__'
"""
CCNP NetSim — ENARSI CLI trainer, Flask edition.

The Python engine keeps topology + session state on the server; the browser is a
thin terminal client. Every command is POSTed, executed server-side, and the
resulting `show` output is returned as JSON.

    python app.py            # http://0.0.0.0:5000
"""
from __future__ import annotations

import os
import json
import secrets
import threading

from flask import Flask, jsonify, render_template, request, session

from engine import chapters, cli, genlabs, labs, model as M
from engine import net as N
from engine.net import MASK32
from engine import library, mdimport, pdfimport, questions as Q

app = Flask(__name__)
app.secret_key = os.environ.get("CCNP_SECRET", secrets.token_hex(24))

# Always pick up template edits, even with debug off. Without this Jinja caches
# the first render and the server silently keeps serving stale HTML.
app.config["TEMPLATES_AUTO_RELOAD"] = True
app.jinja_env.auto_reload = True

# --------------------------------------------------------------------- state
# One in-memory lab instance per browser session id.
_STATE: dict[str, dict] = {}
_LOCK = threading.Lock()

LAB_BY_ID = {lab["id"]: lab for lab in labs.LABS}


def _sid() -> str:
    """Stable per-browser id even if cookies are disabled/unavailable."""
    if "sid" not in session:
        session["sid"] = secrets.token_hex(8)
    return session["sid"]


def _custom_lab(lab_id: str):
    """A lab written in Markdown, rebuilt from its stored spec."""
    from engine import labmd
    row = library.get_lab(lab_id)
    if not row:
        return None
    return labmd.to_lab(row["spec"], chapter=row["chapter"], lab_id=row["id"])


def _load_state(lab_id: str | None = None) -> dict:
    sid = _sid()
    with _LOCK:
        st = _STATE.get(sid)
        if st is None or (lab_id and st["lab"]["id"] != lab_id):
            target = LAB_BY_ID.get(lab_id) if lab_id else labs.LABS[0]
            if target is None and lab_id and lab_id.startswith("my-"):
                target = _custom_lab(lab_id)
            if target is None:
                target = labs.LABS[0]
            topo = labs.build_lab(target)
            st = {
                "lab": target,
                "topo": topo,
                "active": topo["devices"][0]["hostname"],
                "sessions": {},
            }
            _STATE[sid] = st
        return st


def _sess(st: dict, host: str) -> dict:
    if host not in st["sessions"]:
        st["sessions"][host] = cli.new_session(host)
    return st["sessions"][host]


def _shared_ifaces(a: dict, b: dict):
    """Find the interface pair two devices share a subnet on, if any.

    Always returns a pair of (name, config) tuples so callers can unpack.
    """
    for na, ca in a["intf"].items():
        if not ca.get("ip") or not ca.get("adminUp"):
            continue
        for nb, cb in b["intf"].items():
            if not cb.get("ip") or not cb.get("adminUp"):
                continue
            if M.in_subnet(cb["ip"], ca["ip"], ca["pref"]) or \
               M.in_subnet(ca["ip"], cb["ip"], cb["pref"]):
                return (na, ca), (nb, cb)
    return (None, None), (None, None)


def _topology_links(topo: dict) -> list[dict]:
    """Derived links (shared subnet) carrying the interfaces and IPs at each end.

    The canvas used to draw a bare line between two boxes, which told a student
    nothing about which cable to configure. Each link now reports the interface
    name and address on both sides so it can be labelled on the diagram.
    """
    links = []
    devs = topo["devices"]
    for i, a in enumerate(devs):
        for b in devs[i + 1:]:
            (na, ca), (nb, cb) = _shared_ifaces(a, b)
            if not na:
                continue
            links.append({
                "a": a["hostname"], "b": b["hostname"],
                "state": _link_state(topo, a, b),
                "a_intf": na, "b_intf": nb,
                "a_ip": f"{ca['ip']}/{ca['pref']}" if ca.get("ip") else None,
                "b_ip": f"{cb['ip']}/{cb['pref']}" if cb.get("ip") else None,
                "a_ip_only": ca.get("ip"), "b_ip_only": cb.get("ip"),
                "net": _net_of(ca, cb),
            })
    return links


def _net_of(ca: dict, cb: dict) -> str | None:
    """The shared subnet in CIDR form, for a caption under the link."""
    c = ca if ca.get("ip") else cb
    if not c.get("ip") or c.get("pref") is None:
        return None
    bits = (MASK32 << (32 - c["pref"])) & MASK32
    return f"{N.int_to_ip(N.ip_to_int(c['ip']) & bits)}/{c['pref']}"


def _link_state(topo: dict, a: dict, b: dict) -> str | None:
    """'up', 'down', or None when no protocol session was ever attempted."""
    decided = None
    for d, other in ((a, b), (b, a)):
        if d.get("ospf"):
            for adj in M.ospf_adj(topo, d, d["ospf"]["pid"]):
                if adj["nbrDev"]["hostname"] == other["hostname"]:
                    return "up" if adj["state"] == "FULL" else "down"
        if d.get("eigrp"):
            for adj in M.eigrp_adj(topo, d, d["eigrp"]["as"]):
                if adj["nbrDev"]["hostname"] == other["hostname"]:
                    return "up"
        if d.get("bgp"):
            for n in d["bgp"]["neighbors"]:
                sess = M.bgp_session_up(topo, d, n)
                if sess and sess["peer"]["hostname"] == other["hostname"]:
                    return "up"
                decided = decided or "down"
    return decided


def _grade(st: dict) -> list[dict]:
    out = []
    for chk in st["lab"]["checks"]:
        try:
            passed = bool(chk["test"](st["topo"]))
        except Exception:  # noqa: BLE001 - a broken check must not kill grading
            passed = False
        out.append({"id": chk["id"], "desc": chk["desc"], "pass": passed})
    return out


def _serialise(dev: dict) -> dict:
    """Device view for the UI (no callables / no neighbour objects)."""
    return {
        "hostname": dev["hostname"],
        "role": dev.get("role", "router"),
        "x": dev["x"], "y": dev["y"],
        "protocols": [
            *([f"OSPF {dev['ospf']['pid']}"] if dev.get("ospf") else []),
            *([f"EIGRP {dev['eigrp']['as']}"] if dev.get("eigrp") else []),
            *([f"BGP {dev['bgp']['as']}"] if dev.get("bgp") else []),
        ],
        "interfaces": [
            {"name": n, "ip": c.get("ip"), "pref": c.get("pref"),
             "up": bool(c.get("adminUp")), "mask": c.get("mask")}
            for n, c in dev["intf"].items()
        ],
    }


# ----------------------------------------------------------------------- API
@app.get("/")
def index():
    return render_template("index.html")


@app.get("/api/labs")
def api_labs():
    return jsonify({"labs": [labs.public_lab(l) for l in labs.LABS]})


@app.post("/api/lab")
def api_select_lab():
    body = request.get_json(silent=True) or {}
    st = _load_state(body.get("lab_id"))
    _sess(st, st["active"])
    return jsonify(_lab_payload(st))


@app.post("/api/reset")
def api_reset():
    body = request.get_json(silent=True) or {}
    st = _load_state(body.get("lab_id") or _current_lab_id())
    # force a rebuild of the current lab
    sid = _sid()
    with _LOCK:
        _STATE.pop(sid, None)
    st = _load_state(st["lab"]["id"])
    _sess(st, st["active"])
    return jsonify(_lab_payload(st))


@app.post("/api/switch")
def api_switch():
    body = request.get_json(silent=True) or {}
    st = _load_state()
    host = body.get("host")
    dev = M.by_name(st["topo"], host)
    if not dev:
        return jsonify({"error": f"unknown device {host}"}), 404
    st["active"] = host
    sess = _sess(st, host)
    return jsonify({
        "active": host,
        "prompt": cli.full_prompt(st["topo"], host, sess),
        "mode": sess["mode"],
        "submode": sess["submode"],
        "hostname": host,
        "interfaces": _serialise(dev)["interfaces"],
        "protocols": _serialise(dev)["protocols"],
        "banner": [
            "CCNP NetSim — virtual IOS console",
            f"Console connection established to {host}.",
            "Press ENTER to get started.",
        ],
    })


@app.post("/api/exec")
def api_exec():
    body = request.get_json(silent=True) or {}
    st = _load_state()
    host = body.get("host") or st["active"]
    line = body.get("line", "")
    if not M.by_name(st["topo"], host):
        return jsonify({"error": f"unknown device {host}"}), 404
    st["active"] = host
    sess = _sess(st, host)

    before = cli.full_prompt(st["topo"], host, sess)
    result = cli.run_command(st["topo"], host, sess, line)
    if "mode" in result:
        sess["mode"] = result["mode"]
        sess["submode"] = result.get("submode")
        sess["submodeId"] = result.get("submodeId", sess.get("submodeId"))
    if line.strip():
        sess["history"].append(line)

    return jsonify({
        "echo": {"prompt": before, "line": line},
        "out": result.get("out", []),
        "err": bool(result.get("err")),
        "caret": result.get("caret"),
        "prompt": cli.full_prompt(st["topo"], host, sess),
        "mode": sess["mode"],
        "submode": sess["submode"],
        "hostname": host,
        "links": _topology_links(st["topo"]),
        "devices": [_serialise(d) for d in st["topo"]["devices"]],
        "checks": _grade(st),
    })


@app.get("/api/grade")
def api_grade():
    st = _load_state()
    checks = _grade(st)
    return jsonify({
        "checks": checks,
        "passed": sum(1 for c in checks if c["pass"]),
        "total": len(checks),
        "links": _topology_links(st["topo"]),
    })


# --------------------------------------------------------------- curriculum
@app.get("/api/chapters")
def api_chapters():
    out = []
    for c in chapters.all_chapters():
        item = {"id": c["id"], "number": c["number"], "title": c["title"],
                "part": c["part"], "source": c["source"],
                "exam_topics": c.get("exam_topics") or [],
                "lab_ids": c.get("lab_ids") or [], "tab": c["tab"],
                "sections": len(c.get("summary") or []),
                "labs": genlabs.labs_for_chapter(c["id"])}
        if c.get("imported"):
            item["imported"] = True
            item["editable"] = bool(c.get("editable"))
        out.append(item)
    return jsonify({"chapters": out, "library": _library_stats()})


# ------------------------------------------------- topics & chapters (my library)
@app.get("/api/topics")
def api_topics():
    """Every topic: the built-in OSPF one plus anything you created."""
    mine = library.list_topics()
    builtin = [{"name": t, "chapters": sum(1 for c in chapters.CHAPTERS if c["tab"] == t),
                "builtin": True}
               for t in {c["tab"] for c in chapters.CHAPTERS}]
    return jsonify({"topics": builtin + mine, "library": _library_stats()})


@app.post("/api/topic")
def api_create_topic():
    body = request.get_json(silent=True) or {}
    try:
        topic = library.create_topic(body.get("name"))
    except ValueError as exc:
        return jsonify({"error": str(exc)}), 400
    return jsonify({"ok": True, "topic": topic}), 201


@app.patch("/api/topic/<path:name>")
def api_rename_topic(name):
    body = request.get_json(silent=True) or {}
    try:
        got = library.rename_topic(name, body.get("name"))
    except KeyError as exc:
        return jsonify({"error": str(exc).strip("'")}), 404
    except ValueError as exc:
        return jsonify({"error": str(exc)}), 400
    _rekey_chapter_state(got["renamed_from"], got["name"])
    return jsonify({"ok": True, **got})


@app.post("/api/chapter")
def api_create_chapter():
    """Create a chapter inside one of your topics from Markdown you type."""
    body = request.get_json(silent=True) or {}
    topic = body.get("topic")
    title = (body.get("title") or "").strip()
    md = body.get("markdown") or ""
    if not topic:
        return jsonify({"error": "Choose a topic for this chapter."}), 400
    if not title:
        return jsonify({"error": "Give the chapter a title."}), 400
    try:
        row = library.add_chapter(topic, title, md, mdimport.build_one)
    except KeyError as exc:
        return jsonify({"error": str(exc).strip("'"),
                        "hint": "Create the topic first."}), 404
    except ValueError as exc:
        return jsonify({"error": str(exc)}), 400
    _refresh_chapter_scope(row["id"])
    return jsonify({"ok": True, "chapter": _chapter_summary(row),
                    "report": _parse_report(row)}), 201


@app.patch("/api/chapter/<cid>")
def api_update_chapter(cid):
    """Edit a chapter's title, text or position in the topic."""
    if not chapters.is_library_chapter(cid):
        return jsonify({"error": "That chapter is built in and cannot be edited.",
                        "hint": "The shipped OSPF chapters are read-only."}), 403
    body = request.get_json(silent=True) or {}
    try:
        row = library.update_chapter(
            cid, title=body.get("title"),
            markdown=body.get("markdown"),
            number=body.get("number"), build=mdimport.build_one)
    except KeyError as exc:
        return jsonify({"error": str(exc).strip("'")}), 404
    except ValueError as exc:
        return jsonify({"error": str(exc)}), 400
    _refresh_chapter_scope(cid)
    return jsonify({"ok": True, "chapter": _chapter_summary(row),
                    "report": _parse_report(row)})


@app.delete("/api/chapter/<cid>")
def api_delete_chapter(cid):
    """Delete one chapter and forget its questions and lab plan."""
    if not chapters.is_library_chapter(cid):
        return jsonify({"error": "That chapter is built in and cannot be deleted.",
                        "hint": "The shipped OSPF chapters are read-only."}), 403
    try:
        row = library.delete_chapter(cid)
    except KeyError as exc:
        return jsonify({"error": str(exc).strip("'")}), 404
    Q.INJECT.get("chapters", {}).pop(cid, None)
    genlabs.CHAPTER_LABS.pop(cid, None)
    genlabs.CHAPTER_PROTOCOL.pop(cid, None)
    return jsonify({"ok": True, "removed": cid, "topic": row["topic"],
                    "remaining": [c["id"] for c in chapters.all_chapters()]})


@app.get("/api/chapter/<cid>/questions")
def api_list_questions(cid):
    """Every question you wrote for this chapter, plus the pool size."""
    ch = chapters.by_id(cid)
    if not ch:
        return jsonify({"error": f"unknown chapter {cid}"}), 404
    mine = library.list_questions(cid)
    pool_size = len(Q.pool(cid, seed=1, generated=Q.TARGET_POOL))
    return jsonify({"chapter": cid, "mine": mine, "pool": pool_size,
                    "generated": max(0, pool_size - len(mine))})


@app.post("/api/chapter/<cid>/questions")
def api_add_question(cid):
    """Add a hand-written question to a chapter's bank."""
    ch = chapters.by_id(cid)
    if not ch:
        return jsonify({"error": f"unknown chapter {cid}"}), 404
    body = request.get_json(silent=True) or {}
    try:
        q = library.add_question(
            cid, body.get("q"), body.get("options"),
            body.get("answers") or [body.get("answer")],
            why=body.get("why") or "", topic=body.get("topic") or "")
    except ValueError as exc:
        return jsonify({"error": str(exc)}), 400
    except KeyError:
        return jsonify({"error": "That chapter no longer exists."}), 404
    # the pool grew, so a draw can now include it
    _refresh_chapter_scope(cid)
    return jsonify({"ok": True, "question": q,
                    "pool": len(Q.pool(cid, seed=1, generated=Q.TARGET_POOL))}), 201


@app.post("/api/chapter/<cid>/questions/import")
def api_import_questions(cid):
    """Add a whole question bank from one file.

    ``dry_run`` is the default for a first look: it parses and reports without
    writing anything, so 200 questions can be proof-read — how many parsed, what
    was rejected and why — before any of it is committed.
    """
    ch = chapters.by_id(cid)
    if not ch:
        return jsonify({"error": f"unknown chapter {cid}"}), 404

    from engine import qbank

    body = request.get_json(silent=True) or {}
    upload = request.files.get("file")
    if upload is not None and request.form.get("dry_run") in ("1", "true", "True"):
        body["dry_run"] = True      # multipart sends it as a form field

    # Two ways in, one parser: a pasted body, or an uploaded .md/.txt/.docx.
    if upload is not None:
        name = (upload.filename or "").lower()
        raw = upload.read()
        if not raw:
            return jsonify({"error": "The file was empty."}), 400
        if name.endswith(".docx"):
            import tempfile, os
            handle, path = tempfile.mkstemp(suffix=".docx")
            try:
                with os.fdopen(handle, "wb") as fh:
                    fh.write(raw)
                questions, problems = qbank.parse_docx(path)
            except RuntimeError as exc:          # python-docx not installed
                return jsonify({"error": str(exc)}), 400
            finally:
                try:
                    os.unlink(path)
                except OSError:
                    pass
        else:
            questions, problems = qbank.parse(
                raw.decode("utf-8-sig", errors="replace"))
    else:
        text = body.get("text")
        if text is None:
            return jsonify({"error": "Send the bank as `text` or upload a file."}), 400
        if not text.strip():
            return jsonify({"error": "The file was empty."}), 400
        questions, problems = qbank.parse(text)

    if body.get("dry_run"):
        return jsonify({"ok": True, "dry_run": True,
                        "parsed": len(questions), "problems": problems,
                        "sample": questions[:5],
                        "titles": [q["q"][:90] for q in questions[:50]]})

    result = library.add_questions(cid, questions,
                                   skip_duplicates=bool(body.get("skip_duplicates", True)))
    # the pool changed, so a draw can now include them
    _refresh_chapter_scope(cid)
    return jsonify({
        "ok": True,
        "parsed": len(questions),
        "added": len(result["added"]),
        "skipped": len(result["skipped"]),
        "failed": len(result["errors"]) + len(problems),
        "problems": problems,
        "errors": result["errors"],
        "skipped_items": result["skipped"][:20],
        "pool": len(Q.pool(cid, seed=1, generated=Q.TARGET_POOL)),
    })


@app.patch("/api/question/<qid>")
def api_update_question(qid):
    body = request.get_json(silent=True) or {}
    try:
        q = library.update_question(qid, **{k: body[k] for k in
                                            ("q", "options", "answers", "why", "topic")
                                            if k in body})
    except KeyError as exc:
        return jsonify({"error": str(exc).strip("'")}), 404
    except ValueError as exc:
        return jsonify({"error": str(exc)}), 400
    _refresh_chapter_scope(q["chapter"])
    return jsonify({"ok": True, "question": q})


@app.delete("/api/question/<qid>")
def api_delete_question(qid):
    try:
        q = library.delete_question(qid)
    except KeyError as exc:
        return jsonify({"error": str(exc).strip("'")}), 404
    _refresh_chapter_scope(q["chapter"])
    return jsonify({"ok": True, "removed": qid})


@app.get("/api/chapter/<cid>/source")
def api_chapter_source(cid):
    """The Markdown behind a chapter, for the editor to reopen."""
    row = library.get_chapter(cid) if chapters.is_library_chapter(cid) else None
    if not row:
        return jsonify({"error": "That chapter is built in and has no editable source."}), 404
    ch = chapters.by_id(cid) or {}
    return jsonify({"id": cid, "title": row["title"], "topic": row["topic"],
                    "number": row["number"], "markdown": row["source_md"] or "",
                    "editable": row["source_md"] is not None,
                    "summary": ch.get("summary") or []})


def _chapter_summary(row):
    ch = chapters.by_id(row["id"]) or {}
    return {"id": row["id"], "number": row["number"], "title": row["title"],
            "topic": row["topic"], "sections": len(ch.get("summary") or []),
            "questions": len(Q.INJECT.get("chapters", {}).get(row["id"], [])),
            "labs": len(genlabs.labs_for_chapter(row["id"])),
            "editable": row["source_md"] is not None}


def _parse_report(row):
    """What the parser made of the stored Markdown, shown under the editor."""
    if not row["source_md"]:
        return {}
    try:
        from engine.mdimport import build_one
        from engine.chapters import all_headings
        ch = build_one(row["title"], row["source_md"])
        heads = all_headings({"summary": ch["summary"]})
        # "sections" counts the ## level only; a chapter written with ### and
        # #### below them holds most of its material in the subsections, so
        # report the whole tree or the number looks wrong next to the question
        # count it produced.
        return {"sections": len(ch["summary"]), "headings": len(heads),
                "words": len(row["source_md"].split()),
                "questions": len(Q.INJECT.get("chapters", {}).get(row["id"], []))}
    except Exception:                                    # noqa: BLE001
        return {}


def _library_stats():
    try:
        return library.stats()
    except Exception:                                    # noqa: BLE001
        return {}


def _refresh_chapter_scope(cid):
    """Re-derive this chapter's quiz bank and lab menu after an edit."""
    ch = chapters.by_id(cid)
    if not ch:
        return
    from engine.pdfimport import _lab_templates_for, questions_from_nodes
    from engine.mdimport import build_question_bank, draft_questions

    # Merge every source so a draw is not limited to a handful: the drafted
    # questions (best wording), then the fact-level bank (breadth), then the
    # generic section draft. Dedupe by question text — a bank that repeats
    # itself would make every quiz feel the same.
    # Ask for the whole bank, not the default cut: a chapter added by hand should
    # start with everything its text can support (~100+), not the first 40.
    qs = []
    for make in (draft_questions,
                 lambda c: build_question_bank(c, max_q=250),
                 lambda c: questions_from_nodes([c])):
        try:
            qs.extend(make(ch))
        except Exception:                                # noqa: BLE001
            continue
    seen, merged = set(), []
    for q in qs:
        text = (q.get("q") or "").strip()
        if text and text not in seen:
            seen.add(text)
            merged.append(q)
    qs = merged
    Q.INJECT.setdefault("chapters", {})[cid] = qs
    plan = _lab_templates_for(ch, qs)
    if plan:
        genlabs.CHAPTER_LABS[cid] = list(plan)
    else:
        genlabs.CHAPTER_LABS.pop(cid, None)
    proto = genlabs.detect_protocol(ch)
    if proto:
        genlabs.CHAPTER_PROTOCOL[cid] = proto
    else:
        genlabs.CHAPTER_PROTOCOL.pop(cid, None)
    return qs


def _rekey_chapter_state(old_topic, new_topic):
    """A renamed topic does not change chapter ids, but stored state may."""
    for c in chapters.CHAPTERS:
        if c.get("tab") == old_topic:
            c["tab"] = new_topic


@app.get("/api/chapter/<cid>")
def api_chapter(cid):
    ch = chapters.by_id(cid)
    if not ch:
        return jsonify({"error": f"unknown chapter {cid}"}), 404
    payload = dict(ch)
    # The chapter's menu is the only place labs are launched from now: fixed
    # hand-written labs first, then the generated ones.
    fixed = [{"id": l["id"], "label": l["title"].replace("Lab ", ""),
              "title": l["title"], "fixed": True}
             for l in labs.labs_for_chapter(cid)]
    mine = [{"id": r["id"], "label": r["title"], "title": r["title"], "fixed": True,
             "mine": True} for r in library.list_labs(cid)]
    payload["labs"] = fixed + mine + [dict(l, fixed=False) for l in genlabs.labs_for_chapter(cid)]
    return jsonify(payload)


@app.post("/api/chapter/<cid>/labs/import")
def api_import_labs(cid):
    """Add labs written in Markdown to a chapter.

    Send ``text`` (JSON) or upload ``file``. ``dry_run`` parses, builds and
    reports without saving, so a file can be proof-read first.
    """
    from engine import labmd
    if not chapters.by_id(cid):
        return jsonify({"error": f"unknown chapter {cid}"}), 404
    upload = request.files.get("file")
    body = request.get_json(silent=True) or {}
    if upload is not None:
        raw = upload.read()
        if not raw:
            return jsonify({"error": "The file was empty."}), 400
        text = raw.decode("utf-8-sig", errors="replace")
        dry = request.form.get("dry_run") in ("1", "true", "True")
    else:
        text = body.get("text")
        if not text or not text.strip():
            return jsonify({"error": "Send the lab as `text` or upload a file."}), 400
        dry = bool(body.get("dry_run"))
    specs, problems = labmd.parse(text)
    summary = [{"title": s["title"], "devices": len(s["devices"]),
                "tasks": len(s["tasks"]), "checks": len(s["checks"])} for s in specs]
    if dry:
        return jsonify({"ok": True, "dry_run": True, "parsed": len(specs),
                        "labs": summary, "problems": problems})
    res = library.add_labs(cid, specs) if specs else {"added": [], "updated": []}
    return jsonify({"ok": True, "parsed": len(specs), "added": len(res["added"]),
                    "updated": len(res["updated"]), "failed": len(problems),
                    "problems": problems, "labs": summary})


@app.delete("/api/lab/custom/<lab_id>")
def api_delete_custom_lab(lab_id):
    try:
        row = library.delete_lab(lab_id)
    except KeyError as exc:
        return jsonify({"error": str(exc).strip("'")}), 404
    with _LOCK:
        for sid, st in list(_STATE.items()):
            if isinstance(st, dict) and st.get("lab", {}).get("id") == lab_id:
                _STATE.pop(sid, None)
    return jsonify({"ok": True, "removed": row})


@app.get("/api/quiz/<cid>")
def api_quiz(cid):
    """Draw a fresh random quiz. `count` and `seed` are optional."""
    ch = chapters.by_id(cid)
    if not ch:
        return jsonify({"error": f"unknown chapter {cid}"}), 404
    count = min(max(int(request.args.get("count", 10)), 1), 40)
    seed = request.args.get("seed")
    seed = int(seed) if seed not in (None, "") else None
    # A chapter restored from the database has no bank in memory after a
    # restart; rebuild it from its own notes rather than serving an empty quiz.
    if cid not in Q.INJECT.get("chapters", {}) and chapters.is_library_chapter(cid):
        _refresh_chapter_scope(cid)
    qs = Q.serve(cid, count=count, seed=seed)
    # never ship the answer key to the browser
    public = []
    for q in qs:
        want = q.get("answers") or [q["answer"]]
        item = {k: v for k, v in q.items() if k not in ("answer", "answers", "why")}
        # The UI needs to know HOW MANY to pick, never WHICH ones.
        item["multi"] = len(want) > 1
        item["picks"] = len(want)
        public.append(item)
    _STATE.setdefault(_sid(), {})["quiz"] = {q["id"]: q for q in qs}
    return jsonify({"chapter": cid, "count": len(public), "questions": public})


@app.post("/api/quiz/check")
def api_quiz_check():
    """Grade against the server-side copy of the quiz that was served."""
    body = request.get_json(silent=True) or {}
    answers = body.get("answers") or {}
    st = _STATE.get(_sid()) or {}
    served = st.get("quiz") or {}
    if not served:
        return jsonify({"error": "no quiz in progress"}), 409

    results, correct = [], 0
    for qid, spec in served.items():
        chosen = answers.get(qid)
        want = spec.get("answers") or [spec["answer"]]
        ok = isinstance(chosen, list) and sorted(chosen) == sorted(want)
        correct += bool(ok)
        results.append({
            "id": qid, "correct": bool(ok), "want": want,
            "chose": chosen, "why": spec["why"], "q": spec["q"],
            "options": spec["options"],
        })
    return jsonify({"correct": correct, "total": len(served),
                    "pct": round(100 * correct / max(1, len(served))),
                    "results": results})


@app.post("/api/lab/generate")
def api_lab_generate():
    """Build a random lab from a template and load it as the active lab."""
    body = request.get_json(silent=True) or {}
    template = body.get("template")
    chapter = body.get("chapter")
    avoid = body.get("avoid")

    # A chapter may only hand out the labs it teaches. Silently substituting a
    # different template is how a Ch21 student ends up looking at a Ch19 lab.
    if chapter:
        offered = genlabs.lab_pool(chapter)
        if not offered:
            return jsonify({"error": f"chapter {chapter} offers no generated labs"}), 400
        if template is not None and template not in offered:
            return jsonify({"error": f"{template!r} is not a lab in {chapter}"}), 400
        if template is None:
            choices = [t for t in offered if t != avoid] or list(offered)
            template = secrets.choice(choices)
    template = template or "gen-ospf-single-area"
    seed = body.get("seed")
    if seed in ("", None):
        seed = secrets.randbelow(10**6)
    try:
        seed = int(seed)
    except (TypeError, ValueError):
        return jsonify({"error": "seed must be an integer"}), 400

    try:
        lab = genlabs.generate(template, seed=seed)
    except KeyError as exc:
        return jsonify({"error": str(exc)}), 404

    sid = _sid()
    topo = labs.build_lab(lab)
    with _LOCK:
        _STATE[sid] = {
            "lab": lab, "topo": topo,
            "active": topo["devices"][0]["hostname"], "sessions": {},
        }
    _sess(_STATE[sid], _STATE[sid]["active"])
    payload = _lab_payload(_STATE[sid])
    payload["seed"] = seed
    payload["template"] = template
    payload["generated"] = True
    return jsonify(payload)


# ------------------------------------------------------------------- import
IMPORT_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "imports")
MAX_PDF_BYTES = 40 * 1024 * 1024


@app.get("/api/import/info")
def api_import_info():
    """What the uploader tells the student before they pick a file."""
    try:
        pdfimport._load_engine()
        reader = True
        reader_name = pdfimport._load_engine().__name__
    except pdfimport.PDFEngineMissing:
        reader = False
        reader_name = None
    return jsonify({
        "reader_ready": reader,
        "reader": reader_name,
        "max_mb": MAX_PDF_BYTES // (1024 * 1024),
        "accepts": ".md,.markdown,.txt,application/pdf,.pdf",
        "preferred": "markdown",
        "tips": [
            "Recommended: Markdown. # = chapter, ## = section, ### = sub-section. "
            "Structure is explicit, so nothing has to be guessed.",
            "Put ASCII topology diagrams and command output in fenced ``` blocks "
            "so they are kept as diagrams instead of read as headings.",
            "Best: export the PDF with bookmarks/outline (Word: Heading 1/2/3 then "
            "Export as PDF with \u201cCreate bookmarks using: Headings\u201d).",
            "Good: consistent font sizes, headings at least ~20% larger than body "
            "text and on their own line.",
            "Workable: numbered headings such as 1.2.3 when every heading uses the "
            "same font size.",
            "Contents pages and part dividers are detected and skipped automatically.",
            "Scanned PDFs (images with no text layer) cannot be read \u2014 run OCR first.",
        ],
        "imported": [c["id"] for c in chapters.CHAPTERS if c.get("imported")],
    })


ACCEPTS = (".md", ".markdown", ".mdown", ".txt", ".pdf")
MD_EXT = (".md", ".markdown", ".mdown", ".txt")


@app.post("/api/import")
def api_import():
    """Upload Markdown or a PDF and turn it into chapters + quizzes + labs.

    Markdown is the recommended format: its structure is explicit, so nothing
    has to be guessed and ASCII topology art stays in a code block instead of
    being mistaken for headings.
    """
    f = request.files.get("file")
    name = (f.filename or "") if f else ""
    low = name.lower()
    if not f:
        return jsonify({"error": "Choose a file to upload."}), 400
    if not low.endswith(ACCEPTS):
        return jsonify({"error": "Upload a Markdown file (.md) or a PDF (.pdf)."}), 400

    raw = f.read()
    if not raw:
        return jsonify({"error": "That file is empty."}), 400
    is_pdf = low.endswith(".pdf")
    limit = MAX_PDF_BYTES if is_pdf else 8 * 1024 * 1024
    if len(raw) > limit:
        return jsonify({"error": f"That file is larger than {limit // (1024 * 1024)} MB."}), 413
    if is_pdf and not raw[:5].startswith(b"%PDF"):
        return jsonify({"error": "That does not look like a PDF (missing %PDF header)."}), 400

    title = (request.form.get("title") or "").strip() or \
        os.path.splitext(os.path.basename(name))[0]
    try:
        if is_pdf:
            result = pdfimport.import_pdf(raw, fallback_title=title)
        else:
            result = mdimport.import_markdown(raw, fallback_title=title)
    except pdfimport.PDFEngineMissing as exc:
        return jsonify({
            "error": "The PDF reader is not installed on the server.",
            "howto": "Run:  pip install -r requirements.txt",
            "detail": exc.detail or str(exc),
            "missing_dependency": "pymupdf",
        }), 503
    except Exception as exc:                              # noqa: BLE001
        return jsonify({"error": f"Could not read that file: {exc}"}), 422

    made = result["chapters"]
    if not made:
        return jsonify({
            "error": "No chapters or headings were found in that file.",
            "report": result["report"],
        }), 422

    with _LOCK:
        Q.INJECT.setdefault("chapters", {})
        for cid, qs in result["questions"].items():
            Q.INJECT["chapters"][cid] = qs
        replaced = {c["id"] for c in made}
        chapters.CHAPTERS[:] = [c for c in chapters.CHAPTERS if c["id"] not in replaced]
        chapters.CHAPTERS.extend(made)
        for cid in result["lab_plan"]:
            genlabs.CHAPTER_LABS[cid] = list(result["lab_plan"][cid])
            proto = genlabs.detect_protocol(next(c for c in made if c["id"] == cid))
            if proto:
                genlabs.CHAPTER_PROTOCOL[cid] = proto
        # keep the parsed chapters in the database so they survive a restart
        for c in made:
            try:
                library.import_payload(title, c)
            except Exception:                            # noqa: BLE001
                pass                                     # never fail the upload on this
        try:
            os.makedirs(IMPORT_DIR, exist_ok=True)
            with open(os.path.join(IMPORT_DIR, f"{result['token']}.json"), "w") as fh:
                json.dump({"chapters": _strip_callables(made),
                           "questions": result["questions"],
                           "lab_plan": result["lab_plan"],
                           "protocol": {cid: genlabs.chapter_protocol(cid)
                                        for cid in result["lab_plan"]},
                           "report": result["report"]}, fh, indent=1)
        except Exception:                                 # noqa: BLE001
            pass                                          # best effort only

    return jsonify({
        "ok": True,
        "token": result["token"],
        "format": "pdf" if is_pdf else "markdown",
        "report": result["report"],
        "chapters": [
            {"id": c["id"], "number": c["number"], "title": c["title"],
             "sections": len(c["summary"]),
             "headings": len(list(chapters.all_headings(c))),
             "questions": len(result["questions"].get(c["id"], [])),
             "labs": len(result["lab_plan"].get(c["id"], []))}
            for c in made
        ],
    })


@app.delete("/api/topic/<path:name>")
def api_delete_topic(name):
    """Delete a topic and everything in it.

    Two kinds of topic exist: the built-in OSPF one (protected) and any topic
    you created, whether you wrote its chapters by hand or imported them.
    """
    name = (name or "").strip()
    if not name:
        return jsonify({"error": "Which topic?"}), 400

    with _LOCK:
        doomed = [c for c in chapters.CHAPTERS
                  if (c.get("tab") or "OSPF") == name and c.get("imported")]
        removed = [c["id"] for c in doomed]
        chapters.CHAPTERS[:] = [c for c in chapters.CHAPTERS if c["id"] not in removed]

        mine = False
        try:
            removed += library.delete_topic(name)
            mine = True
        except KeyError:
            pass
        except Exception:                                # noqa: BLE001
            pass

        if not removed and not mine:
            builtin = any((c.get("tab") or "OSPF") == name for c in chapters.CHAPTERS)
            return jsonify({
                "error": f"\u201c{name}\u201d is not a topic you can delete.",
                "hint": ("The built-in OSPF chapters cannot be deleted."
                         if builtin else f"There is no topic called \u201c{name}\u201d."),
            }), 404

        for cid in removed:
            Q.INJECT.get("chapters", {}).pop(cid, None)
            genlabs.CHAPTER_LABS.pop(cid, None)
            genlabs.CHAPTER_PROTOCOL.pop(cid, None)
        # delete any saved parse too, so a restart does not resurrect it
        for token in {cid.split("-")[0].removeprefix("imp") for cid in removed}:
            path = os.path.join(IMPORT_DIR, f"{token}.json")
            try:
                os.remove(path)
            except OSError:
                pass

    return jsonify({"ok": True, "removed": sorted(removed),
                    "remaining": [c["id"] for c in chapters.all_chapters()]})


def _strip_callables(obj):
    """Chapters hold only data today; guard the JSON write anyway."""
    if isinstance(obj, dict):
        return {k: _strip_callables(v) for k, v in obj.items() if not callable(v)}
    if isinstance(obj, list):
        return [_strip_callables(v) for v in obj]
    return obj


@app.post("/api/complete")
def api_complete():
    """IOS-style Tab completion for the current word, context aware."""
    body = request.get_json(silent=True) or {}
    st = _load_state()
    host = body.get("host") or st["active"]
    line = body.get("line", "")
    sess = _sess(st, host)

    words = line.split()
    partial = words[-1].lower() if words and not line.endswith(" ") else ""
    prefix_words = [w.lower() for w in (words[:-1] if partial else words)]

    mode = sess["mode"]
    sub = None
    if mode == "config":
        sub = {
            "interface": "interface", "router-ospf": "router-ospf",
            "router-eigrp": "router-eigrp", "router-bgp": "router-bgp",
            "line": "line", "vlan": "vlan", "ip": "ip",
            "acl-std": "acl", "acl-ext": "acl",
        }.get(sess.get("submode"))

    options: list[str] = []
    for pat, _handler in cli.cmds_for("config" if mode == "config" else mode, sub):
        # the pattern must be compatible with everything typed so far
        if len(pat) < (len(prefix_words) + 1):
            continue
        ok = True
        for i, w in enumerate(prefix_words):
            lit = pat[i].strip("{}")
            if lit.startswith(":"):
                continue
            if not (cli.expand(w) == lit.lower() or lit.lower().startswith(cli.expand(w))):
                ok = False
                break
        if not ok:
            continue
        lit = pat[len(prefix_words)].strip("{}")
        if lit.startswith(":"):
            continue
        if lit.lower().startswith(partial) and lit not in options:
            options.append(lit)

    options.sort()
    completion = None
    if len(options) == 1:
        head = line[: len(line) - len(partial)].rstrip()
        completion = (head + " " if head else "") + options[0]
    return jsonify({"options": options, "completion": completion})


@app.get("/api/state")
def api_state():
    st = _load_state()
    return jsonify(_lab_payload(st))


def _current_lab_id():
    sid = _sid()
    st = _STATE.get(sid)
    return st["lab"]["id"] if st else None


def _lab_payload(st: dict) -> dict:
    topo = st["topo"]
    host = st["active"]
    sess = _sess(st, host)
    return {
        "lab": labs.public_lab(st["lab"]),
        "active": host,
        "devices": [_serialise(d) for d in topo["devices"]],
        "links": _topology_links(topo),
        "checks": _grade(st),
        "prompt": cli.full_prompt(topo, host, sess),
        "mode": sess["mode"],
        "banner": [
            "CCNP NetSim — virtual IOS console",
            f"Console connection established to {host}.",
            "Press ENTER to get started.",
        ],
    }


@app.after_request
def _no_cache(resp):
    """This is a dev tool under active editing: never let the browser cache the
    page, or a fix can appear not to have landed."""
    if resp.mimetype == "text/html":
        resp.headers["Cache-Control"] = "no-store, no-cache, must-revalidate, max-age=0"
        resp.headers["Pragma"] = "no-cache"
        resp.headers["Expires"] = "0"
    return resp


@app.errorhandler(404)
def _nf(_):
    return jsonify({"error": "not found"}), 404


def _startup_check():
    """Warn once, at boot, if PDF import will not work.

    A missing reader used to surface only when a student picked a file, as a
    generic "could not read that PDF". Saying it on the console is kinder.
    """
    try:
        mod = pdfimport._load_engine()
        print(f" * PDF import: ready ({mod.__name__})", flush=True)
    except pdfimport.PDFEngineMissing:
        print(" * PDF import: DISABLED - the PyMuPDF package is missing.",
              flush=True)
        print("   Fix with:  pip install -r requirements.txt", flush=True)
        print("   (the package is 'pymupdf'; 'pip install fitz' cannot work -",
              flush=True)
        print("    that PyPI name was deactivated by its author)", flush=True)


if __name__ == "__main__":
    _startup_check()
    port = int(os.environ.get("PORT", 5000))
    app.run(host="0.0.0.0", port=port, debug=bool(os.environ.get("DEBUG")))
__KC_EOF_7f3a91__
write_file 'requirements.txt' <<'__KC_EOF_7f3a91__'
# CCNP NetSim — Python dependencies
#
#   python3 -m venv .venv
#   source .venv/bin/activate        # Windows: .venv\Scripts\activate
#   pip install -r requirements.txt
#   python app.py

flask>=3.0

# PDF text extraction for "＋ Import PDF".
#
# IMPORTANT: the package is called **pymupdf**. Do NOT run `pip install fitz`:
# the author deactivated that name and pip refuses it outright with
#   "ERROR: Package 'fitz' has been deactivated and cannot be installed.
#    Please install 'pymupdf' instead."
# Installing pymupdf still provides an importable `fitz` module, so older
# examples that say `import fitz` keep working.
pymupdf>=1.24
python-docx>=1.1     # .docx question banks and the source-documentation build
__KC_EOF_7f3a91__
write_file 'templates/index.html' <<'__KC_EOF_7f3a91__'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700&family=Source+Serif+4:opsz,wght@8..60,400;8..60,500;8..60,600&display=swap">
<title>CCNP NetSim — Flask Edition</title>
<style>
  :root{
    --bg:#22211e; --panel:#2c2a26; --panel2:#34322d; --line:#423f39;
    --ink:#eae8e4; --dim:#9b968b; --accent:#dd8a6e; --good:#3ddc97; --bad:#ff6b6b;
    --term-bg:#1f1d1b; --term-ink:#c8e6c9;
    --mono:"SFMono-Regular",Consolas,"Liberation Mono",Menlo,monospace;
  }
  *{box-sizing:border-box}
  html,body{height:100%;margin:0}
  body{
    background:radial-gradient(1200px 600px at 20% -10%, #32302b 0%, #22211e 60%) fixed;
    color:var(--ink);font-family:ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;
    display:flex;flex-direction:column;overflow:hidden;
  }
  header{display:flex;align-items:center;gap:14px;padding:10px 16px;
    background:linear-gradient(180deg,#2d2b27,#272622);border-bottom:1px solid var(--line);flex:0 0 auto}
  .brand{display:flex;align-items:center;gap:10px;font-weight:700;letter-spacing:.3px;white-space:nowrap}
  .brand small{display:block;font-weight:500;color:var(--dim);font-size:11px;letter-spacing:.6px}
  .brand small b{color:#3ddc97;font-weight:600}
  .labs{display:flex;gap:6px;flex:1;overflow-x:auto;scrollbar-width:thin}
  .lab-btn{background:var(--panel2);border:1px solid var(--line);color:var(--dim);
    padding:6px 11px;border-radius:8px;font-size:12px;cursor:pointer;white-space:nowrap;
    transition:.15s;display:flex;align-items:center;gap:7px}
  .lab-btn:hover{color:var(--ink);border-color:#59554d}
  .lab-btn.active{background:#3f3d37;border-color:var(--accent);color:#f6f5f3}
  .lab-btn .dot{width:7px;height:7px;border-radius:50%;background:#4c4942}
  .lab-btn.done .dot{background:var(--good);box-shadow:0 0 8px #3ddc9788}
  .hdr-actions{display:flex;gap:8px;align-items:center}
  .btn{background:#383631;border:1px solid #514e46;color:var(--ink);border-radius:8px;
    padding:7px 13px;font-size:12.5px;cursor:pointer;transition:.15s}
  .btn:hover{border-color:var(--accent);color:#fff}
  .layer.hidden{display:none}
  .topicbar.inner{margin:10px 0 14px}
  .bd-card{border:1px solid var(--line);border-radius:9px;padding:13px 15px;margin:0 0 12px;
    background:#2c2a26}
  .bd-card h3{margin:0 0 7px;font-size:14px;color:#edc0b1}
  .bd-card p{margin:0 0 9px;line-height:1.55;color:#dfdcd6}
  .btn.ghost.dive{margin-top:9px;font-size:11.5px;border-color:#c06445;color:#e3a591}
  .deepbar{display:flex;gap:9px;align-items:center;margin:0 0 12px;flex-wrap:wrap}
  .dnode{border-left:2px solid var(--line);margin:0 0 6px;padding-left:11px}
  .dnode.d1{border-left-color:#c06445}
  .dnode.d2{border-left-color:#67635a}
  .dnode.done>.dhead .dh{color:#3ddc97}
  .dhead{display:flex;align-items:center;gap:7px;cursor:pointer;padding:6px 4px;border-radius:6px}
  .dhead:hover{background:#32302b}
  .dtoggle{width:12px;color:#817c71;font-size:11px}
  .dh{font-size:13px;color:#e9e7e3;font-weight:600}
  .dnode.d2 .dh{font-size:12.3px;font-weight:500}
  .dnode.d3 .dh{font-size:11.8px;font-weight:400;color:#d1cdc5}
  .dtag{font-size:9px;letter-spacing:1px;color:#706c62;border:1px solid var(--line);
    border-radius:4px;padding:1px 4px}
  .dmark{margin-left:auto;background:transparent;border:1px solid var(--line);color:#6f6a60;
    border-radius:5px;font-size:10px;padding:2px 6px;cursor:pointer}
  .dmark.on{color:#292824;background:#3ddc97;border-color:#3ddc97}
  .dbody{display:none;padding:2px 0 8px 19px}
  .dnode.open>.dbody{display:block}
  .dbody p{margin:0 0 8px;line-height:1.55;color:#cfcbc2;font-size:12.5px}
  .dbody ul.detail{margin:0 0 8px}
  h5.sec.sub{margin:14px 0 6px;font-size:10.5px;letter-spacing:1.3px;text-transform:uppercase;
    color:var(--dim);border-bottom:1px dashed var(--line);padding-bottom:5px}
  .btn.primary{background:linear-gradient(180deg,#ab5336,#90452c);border-color:#c06445;font-weight:600}
  .btn.primary:hover{background:linear-gradient(180deg,#bd5e3f,#a04d32)}
  .btn.ghost{background:transparent}
  /* Split screen: chapter details on the left half, topic + topology on the
     right half. In a lab the right half holds the console instead. */
  main{display:grid;grid-template-columns:1fr 1fr;grid-template-rows:minmax(0,1fr);
    flex:1;min-height:0}
  #taskPane{grid-column:1;grid-row:1}
  #topoPane{grid-column:2;grid-row:1;border-left:1px solid var(--line)}
  #termPane{grid-column:2;grid-row:1}
  /* study mode keeps the topology beside the notes rather than hiding it */
  main.single{grid-template-columns:1fr 1fr}
  main.single #termPane{display:none}
  main.single #topoPane{display:flex}
  main.single #taskPane{grid-column:1;grid-row:1}
  /* a lab puts the console under the topology rather than beside it */
  main.lab{grid-template-columns:1fr 1fr;grid-template-rows:minmax(220px,42vh) minmax(0,1fr)}
  main.lab #topoPane{grid-column:1 / -1;grid-row:1;border-left:0;
    border-bottom:1px solid var(--line)}
  main.lab #termPane{grid-column:1;grid-row:2}
  main.lab #taskPane{grid-column:2;grid-row:2}
  @media (max-width:1100px){
    main,main.lab{grid-template-columns:minmax(0,1fr) minmax(0,1fr)}
  }
  #topoPane{background:var(--panel);display:flex;flex-direction:column;min-height:0;
    min-width:0}
  .topo-tools{display:flex;align-items:center;gap:14px}
  .topo-tools .addrtoggle{margin:0;text-transform:none;letter-spacing:0;font-size:11px}
  .pane-h{padding:11px 14px;font-size:11px;letter-spacing:1.2px;text-transform:uppercase;color:var(--dim);
    border-bottom:1px solid var(--line);display:flex;justify-content:space-between;align-items:center}
  #topoWrap{flex:1;position:relative;min-height:180px;overflow:hidden;background:
    linear-gradient(#292824 1px,transparent 1px) 0 0/22px 22px,
    linear-gradient(90deg,#292824 1px,transparent 1px) 0 0/22px 22px}
  #topo{width:100%;height:100%;display:block;cursor:grab;touch-action:none}
  #topo.panning{cursor:grabbing}
  .zoomctl{position:absolute;right:10px;bottom:10px;display:flex;align-items:center;gap:2px;
    background:rgba(31,30,29,.92);border:1px solid #4f4c44;border-radius:9px;padding:3px 4px;
    font-family:var(--mono);font-size:10.5px;color:#c7c3b8;user-select:none}
  .zoomctl span{min-width:38px;text-align:center;color:#b5afa0}
  .zoomctl .icon-btn{width:22px;height:22px;font-size:13px;line-height:1}
  #legend{padding:10px 12px;border-top:1px solid var(--line);font-size:11px;color:var(--dim);
    display:flex;flex-wrap:wrap;gap:10px}
  .lg{display:flex;align-items:center;gap:5px}
  .lg i{width:16px;height:3px;border-radius:2px;display:inline-block}
  #ifaceList{padding:6px 12px;border-top:1px solid var(--line);font-size:11px;
    font-family:var(--mono);color:var(--dim);max-height:76px;overflow:auto;
    line-height:1.5;white-space:pre-wrap}
  #ifaceList b{color:#c7c3b8}
  .hintline{margin-left:auto;color:#767166;font-size:10.5px}
  .topo-hint{padding:8px 12px;font-size:11px;color:var(--dim);border-top:1px solid var(--line);line-height:1.45}
  .addrtoggle{display:inline-flex;align-items:center;gap:6px;color:#c7c3b8;
    font-size:11px;margin-bottom:5px;cursor:pointer;user-select:none}
  .addrtoggle input{accent-color:var(--accent);cursor:pointer}
  #termPane{display:flex;flex-direction:column;min-width:0;min-height:0;background:var(--term-bg)}
  .term-bar{display:flex;align-items:center;gap:10px;padding:8px 12px;background:#262421;
    border-bottom:1px solid var(--line);flex:0 0 auto}
  .dev-tabs{display:flex;gap:5px;overflow-x:auto;scrollbar-width:thin}
  .dev-tab{font-family:var(--mono);font-size:12px;padding:6px 12px;border-radius:7px 7px 0 0;
    border:1px solid transparent;border-bottom:none;background:transparent;color:var(--dim);
    cursor:pointer;display:flex;align-items:center;gap:6px}
  .dev-tab:hover{color:var(--ink);background:#2d2b27}
  .dev-tab.active{background:var(--term-bg);border-color:var(--line);color:#edc0b1}
  .status-led{width:8px;height:8px;border-radius:50%;background:#4b4841}
  .status-led.up{background:var(--good);box-shadow:0 0 6px #3ddc9799}
  .term-tools{margin-left:auto;display:flex;gap:6px}
  .icon-btn{background:#2d2b27;border:1px solid var(--line);color:var(--dim);border-radius:6px;
    width:28px;height:26px;cursor:pointer;font-size:12px}
  .icon-btn:hover{color:#fff;border-color:var(--accent)}
  #term{flex:1;overflow:auto;padding:12px 14px;font-family:var(--mono);font-size:13px;
    line-height:1.42;color:var(--term-ink);white-space:pre-wrap;word-break:break-word;cursor:text;min-height:0}
  #term .echo{color:#aea899}
  #term .prompt-user,#term .prompt-priv{color:#ffd479}
  #term .prompt-cfg{color:#ffb3f0}
  #term .err{color:#ff7b72}
  #term .caret{color:#ff7b72}
  #term .boot{color:#aaa393}
  .inputline{display:flex;align-items:center;padding:0 14px 12px;font-family:var(--mono);font-size:13px;
    background:var(--term-bg);flex:0 0 auto}
  #promptLabel{color:#ffd479;white-space:pre;font-weight:600}
  #cmdInput{flex:1;background:transparent;border:0;outline:0;color:#f5f4f2;
    font-family:var(--mono);font-size:13px;caret-color:#dd8a6e;padding:2px 0}
  .cmd-hint{font-size:10.5px;color:#726d63;padding:0 14px 8px;font-family:var(--mono)}
  #taskPane{background:var(--panel);border-left:1px solid var(--line);display:flex;flex-direction:column;min-height:0}
  .task-body{flex:1;overflow:auto;padding:14px}
  .lab-title{font-size:15px;font-weight:700;line-height:1.35;margin:0 0 4px}
  .lab-meta{display:flex;gap:8px;flex-wrap:wrap;margin:8px 0 14px}
  .chip{font-size:10.5px;padding:3px 8px;border-radius:99px;background:#3b3833;border:1px solid #504d46;
    color:#c7c3b8;letter-spacing:.3px}
  .chip.diff{background:#2a2113;border-color:#5a4620;color:#ffcc66}
  .brief{font-size:12.5px;line-height:1.6;color:#c9c4ba;margin:0 0 16px}
  h4.sec{font-size:10.5px;letter-spacing:1.3px;text-transform:uppercase;color:var(--dim);
    margin:16px 0 8px;font-weight:600}
  ol.tasks{margin:0;padding-left:18px;font-size:12.5px;line-height:1.65;color:#dad7cf}
  ol.tasks li{margin-bottom:7px}
  .checks{display:flex;flex-direction:column;gap:6px}
  .check{display:flex;gap:9px;align-items:flex-start;font-size:12.3px;line-height:1.4;
    padding:7px 9px;border-radius:8px;background:#2a2824;border:1px solid #3d3a35;color:#b2ac9e}
  .check.pass{background:#0d211b;border-color:#1d4d3a;color:#a8f0cd}
  .check .mark{flex:0 0 auto;width:15px;height:15px;border-radius:50%;border:1.5px solid #59564e;
    margin-top:1px;display:grid;place-items:center;font-size:10px}
  .check.pass .mark{background:var(--good);border-color:var(--good);color:#04231a}
  .progress{height:5px;background:#34322d;border-radius:99px;overflow:hidden;margin:6px 0 12px}
  .progress i{display:block;height:100%;background:linear-gradient(90deg,#c06445,#3ddc97);width:0;transition:.35s}
  .hintbox{background:#1a1508;border:1px solid #4a3a12;border-radius:8px;padding:10px 12px;
    font-size:12px;line-height:1.55;color:#e5cf94;margin-top:10px;display:none}
  .hintbox.show{display:block}
  .sol{background:#272622;border:1px solid #43413a;border-radius:8px;padding:10px 12px;
    font-family:var(--mono);font-size:11.5px;line-height:1.6;color:#eab6a4;white-space:pre-wrap;
    margin-top:10px;display:none;max-height:220px;overflow:auto}
  .sol.show{display:block}
  .pane-foot{padding:12px 14px;border-top:1px solid var(--line);display:flex;gap:8px;flex-wrap:wrap}
  .score{font-size:11px;color:var(--dim);margin-left:auto;align-self:center;font-family:var(--mono)}
  .toast{position:fixed;left:50%;bottom:26px;transform:translate(-50%,20px);opacity:0;transition:.3s;
    background:#10261d;border:1px solid #2f7a5a;color:#b7f5d8;padding:11px 20px;border-radius:10px;
    font-size:13px;box-shadow:0 10px 40px #000a;pointer-events:none;z-index:50;font-weight:600}
  .toast.show{opacity:1;transform:translate(-50%,0)}
  .toast.bad{background:#2a1213;border-color:#7a2f35;color:#ffc4c8}
  /* Routers are small circles: the diagram is about the wiring, not the boxes. */
  .node circle.body{fill:#36342f;stroke:#69655b;stroke-width:1.6;transition:.2s}
  .node:hover circle.body{stroke:var(--accent)}
  .node.sel circle.body{stroke:var(--accent);stroke-width:2.6;filter:url(#glow)}
  .node text{fill:#edebe8;font-family:var(--mono);font-size:11px;font-weight:600;
    pointer-events:none}
  .node .hname{font-size:10.5px;letter-spacing:-.3px}
  .node .sub{fill:#918c81;font-size:8px;font-weight:400}
  .link{stroke:#57544c;stroke-width:1.6}
  .link.up{stroke:#3ddc97}
  .link.broken{stroke:#c0392b;stroke-dasharray:5 4}
  /* per-end interface + address captions */
  .lnk-intf{fill:#b5afa0;font-family:var(--mono);font-size:8px;letter-spacing:.2px}
  .lnk-ip{fill:#d9c98a;font-family:var(--mono);font-size:8.5px;font-weight:600}
  .lnk-net{fill:#6f6b61;font-family:var(--mono);font-size:8px}
  main.single #topoPane #topoWrap{display:none}
  .pulse{animation:pulse 2.2s infinite}
  @keyframes pulse{0%,100%{opacity:.45}50%{opacity:1}}
  .boot-wait{color:#aaa393;font-style:italic}

  /* ---- import modal ---- */
  .modal{position:fixed;inset:0;background:rgba(20,19,18,.72);display:flex;
    align-items:center;justify-content:center;z-index:80;padding:20px;backdrop-filter:blur(3px)}
  .modal[hidden]{display:none}
  .modal-card{background:#292824;border:1px solid #4f4c44;border-radius:14px;width:min(620px,100%);
    max-height:88vh;display:flex;flex-direction:column;box-shadow:0 24px 70px rgba(0,0,0,.6)}
  .modal-h{display:flex;align-items:center;justify-content:space-between;padding:14px 18px;
    border-bottom:1px solid var(--line);font-size:14px;color:#edebe8}
  .modal-b{padding:18px;overflow:auto;font-size:12.5px;color:#d2cec6;line-height:1.55}
  .modal-f{display:flex;justify-content:flex-end;gap:9px;padding:13px 18px;border-top:1px solid var(--line)}
  .mlead{margin:0 0 14px}
  .drop{border:1.5px dashed #5d5951;border-radius:11px;padding:22px 16px;text-align:center;
    cursor:pointer;transition:.15s;background:#24231f}
  .drop:hover,.drop.over{border-color:var(--accent);background:#2e2c28}
  .drop-ico{font-size:26px;color:#dd8a6e;line-height:1;margin-bottom:7px}
  .drop-sub{font-size:11px;color:#918c81;margin-top:5px}
  .drop.has{border-style:solid;border-color:#3ddc97}
  .linkish{color:#dd8a6e;text-decoration:underline}
  .pickedrow{display:flex;justify-content:flex-end;margin-top:8px}
  .pickedrow .btn.tiny{font-size:11px;padding:4px 10px;color:#e08a90;border-color:#4a2a2e}
  .pickedrow .btn.tiny:hover{background:#2a1214;border-color:#7a2f35;color:#ffb4ba}
  .drop.bad{border-color:#7a2f35;background:#1c0f11}
  .field{display:block;margin:14px 0 0}
  .field span{display:block;font-size:11px;color:#9f9a90;margin-bottom:5px;
    text-transform:uppercase;letter-spacing:.8px}
  .field input{width:100%;background:#24231f;border:1px solid #504d45;border-radius:8px;
    color:#edebe8;padding:9px 11px;font-family:var(--mono);font-size:12.5px}
  .field input:focus{outline:none;border-color:var(--accent)}
  .tips{margin-top:14px;border:1px solid #43403a;border-radius:9px;padding:10px 13px;background:#24231f}
  .tips summary{cursor:pointer;color:#bbb5a8;font-weight:600;font-size:12px}
  .tips ul{margin:9px 0 0;padding-left:18px;color:#bbb5a8;font-size:12px}
  .tips li{margin:5px 0}
  .istatus{margin-top:14px;padding:10px 13px;border-radius:9px;background:#35332e;
    border:1px solid #57544c;color:#ccc8bf;font-size:12.5px}
  .istatus.err{background:#2a1214;border-color:#6d2b2f;color:#f0b4b4}
  .istatus code.cmd{display:inline-block;margin:7px 0 2px;background:#24231f;
    border:1px solid #69655b;border-radius:6px;padding:5px 9px;color:#e5e3df;
    font-family:var(--mono);font-size:12px}
  .istatus-sub{margin-top:7px;font-size:11.5px;color:#d69ea4;line-height:1.5}
  .istatus-sub code{background:#24231f;border:1px solid #4a2a2e;border-radius:4px;
    padding:1px 5px;font-family:var(--mono);font-size:11px;color:#f0c6ca}
  .iresult{margin-top:12px;border:1px solid #43403a;border-radius:9px;overflow:hidden}
  .iresult .row{display:flex;justify-content:space-between;gap:10px;padding:9px 13px;
    border-bottom:1px solid #3a3732;font-size:12.5px}
  .iresult .row:last-child{border-bottom:0}
  .iresult .row b{color:#edebe8}
  .iresult .pill{font-family:var(--mono);font-size:11px;color:#7fe0b4;white-space:nowrap}

  /* ---- curriculum ---- */
  .topicbar{display:none;gap:6px;padding:7px 16px;border-bottom:1px solid var(--line);
    background:#272522;flex:0 0 auto;align-items:center}
  .topicbar.show{display:flex}
  .topicbar .tlabel{font-size:10.5px;letter-spacing:1.2px;text-transform:uppercase;
    color:#827d71;margin-right:4px}
  .topic{background:#32302b;border:1px solid var(--line);color:var(--dim);font-size:12px;
    padding:5px 14px;border-radius:7px;cursor:pointer;font-weight:600}
  .topic:hover{color:var(--ink);border-color:#605c53}
  .topic.on{background:#3f3d37;border-color:var(--accent);color:#eeece9}
  .topicwrap{display:inline-flex;align-items:center}
  .topicdel{background:transparent;border:1px solid transparent;color:#827d71;
    font-size:11px;line-height:1;padding:4px 6px;border-radius:6px;cursor:pointer;margin-left:-3px}
  .topicdel:hover{color:#ff9aa2;border-color:#5a2a30;background:#251216}
  .topicadd{background:transparent;border:1px dashed #5e5a51;color:#b5afa0;font-size:11.5px;
    padding:5px 9px;border-radius:7px;cursor:pointer;white-space:nowrap}
  .topicadd:hover{color:#eeece9;border-color:var(--accent);background:#32302c}
  .chapbtn{position:relative}
  .chapbtn .chapdel{position:absolute;top:-6px;right:-6px;width:17px;height:17px;
    border-radius:50%;background:#1b1014;border:1px solid #5a2a30;color:#ff9aa2;
    font-size:9px;line-height:1;display:none;cursor:pointer;padding:0}
  .chapbtn:hover .chapdel{display:block}
  .chapbtn .chapdel:hover{background:#33161c;border-color:#8c3a44}
  /* ---- editor ---- */
  .ed-card{width:min(860px,100%)}
  .ed-row{display:flex;gap:10px}
  .ed-row>*{flex:1}
  .field{display:block;margin:0 0 12px}
  .field>span{display:block;font-size:10.5px;letter-spacing:1.1px;text-transform:uppercase;
    color:#959085;margin-bottom:5px}
  .field input,.field select,.field textarea{width:100%;background:#262421;border:1px solid #4f4c44;
    border-radius:8px;color:#ebeae6;font-family:inherit;font-size:12.5px;padding:8px 10px}
  .field textarea{min-height:290px;resize:vertical;font-family:ui-monospace,Menlo,Consolas,monospace;
    line-height:1.55;font-size:12px}
  .field input:focus,.field select:focus,.field textarea:focus{outline:none;border-color:var(--accent)}
  .ed-hint{font-size:11.5px;color:#a09b91;line-height:1.6;margin:0 0 12px}
  .ed-hint code{background:#262421;border:1px solid #48453e;border-radius:4px;padding:1px 4px;
    font-size:11px;color:#e6baab}
  .ed-count{font-size:11px;color:#827d71;text-align:right;margin-top:4px}
  .ed-err{background:#251216;border:1px solid #5a2a30;color:#ffb3b9;border-radius:8px;
    padding:8px 11px;font-size:12px;margin-bottom:10px}
  .ed-ok{background:#0f2419;border:1px solid #2a5a3a;color:#9fe3b4;border-radius:8px;
    padding:8px 11px;font-size:12px;margin-bottom:10px}
  .libstat{font-size:10.5px;color:#827d71;letter-spacing:.4px}
  .lab-meta .btn.tiny{font-size:10.5px;padding:3px 8px;border-radius:6px}
  #paneDelBtn{color:#e08a90;border-color:#4a2a2e}
  #paneDelBtn:hover{background:#2a1214;border-color:#7a2f35;color:#ffb4ba}
  .chapbtn.add{opacity:.85}
  .quizbar .qlen{display:flex;align-items:center;gap:6px;font-size:11px;color:#a09b91}
  .quizbar .qlen select{background:#262421;border:1px solid #4f4c44;color:#ebeae6;
    border-radius:6px;font-size:11.5px;padding:3px 6px}
  .quizstart{gap:10px}
  .chapbtn.add .n{font-size:13px}
  .chapbtn{background:transparent;border:0;text-align:left;width:100%;color:#e5e3df;
    font-size:12.5px;padding:9px 11px;border-radius:8px;cursor:pointer;display:flex;
    gap:8px;align-items:flex-start;line-height:1.35;margin-bottom:3px}
  .chapbtn:hover{background:#34322d}
  .chapbtn.on{background:#3f3d37;color:#f6f5f3}
  .chapbtn .n{flex:0 0 auto;width:20px;height:20px;border-radius:6px;background:#43403a;
    color:#dda390;font-size:10.5px;font-weight:700;display:grid;place-items:center}
  .chapbtn.done .n{background:#1d5c42;color:#a8f0cd}
  .summary h3{font-size:13px;margin:18px 0 6px;color:#eab6a4;letter-spacing:.2px}
  .summary h3:first-child{margin-top:0}
  .summary p{font-size:12.6px;line-height:1.68;color:#d0cdc4;margin:0 0 8px}
  .keys{display:flex;flex-wrap:wrap;gap:5px;margin:0 0 14px}
  .detail{margin:0 0 9px;padding-left:17px;font-size:12.2px;line-height:1.62;color:#beb9ac}
  pre.diagram{margin:9px 0 10px;padding:10px 12px;background:#22201d;border:1px solid #43403a;
    border-radius:8px;overflow-x:auto;font-family:var(--mono);font-size:11px;line-height:1.35;
    color:#c8c3b9;white-space:pre;tab-size:2}
  .detail li{margin-bottom:4px}
  .key{font-family:var(--mono);font-size:10.5px;padding:3px 7px;border-radius:5px;
    background:#0f2a22;border:1px solid #1d5540;color:#8fe0bb}
  /* --- my own questions ------------------------------------------------ */
  .myqhead{display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin:10px 0 12px}
  .myqhead .btn{margin-left:auto}
  .myqhead #myQImportBtn{margin-left:0}
  .myqhead #myQHideBtn{margin-left:6px}
  /* The rows hide; the toolbar (counts, Add, Import) never does, so a
     four-hundred-question chapter can be out of the way while you still work. */
  .myqbody[hidden]{display:none}
  .myqfilter{display:flex;align-items:center;gap:10px;margin-bottom:10px}
  .myqfilter input{flex:1;max-width:340px;background:#262421;border:1px solid #4f4c44;
    border-radius:7px;color:#ebeae6;padding:7px 10px;font:inherit;font-size:12px}
  .myqfilter input:focus{outline:none;border-color:#7f7a6e}
  .myqmore{margin:2px 0 12px}
  .myqlist{list-style:none;margin:0 0 12px;padding:0;display:flex;flex-direction:column;gap:8px}
  .myqlist li{background:#2a2824;border:1px solid #3d3a35;border-radius:9px;padding:10px 12px;
    display:grid;grid-template-columns:1fr auto;gap:3px 12px;align-items:start}
  .myqtext{font-size:13px;line-height:1.5;color:#ebeae6}
  .myqmeta{grid-column:1;font-size:10px;letter-spacing:.6px;text-transform:uppercase;color:#827d71}
  .myqacts{grid-column:2;grid-row:1/span 2;display:flex;gap:6px;align-items:center}
  .myqform{background:#2a2824;border:1px solid #514e46;border-radius:10px;padding:14px;margin-top:8px}
  .myqform .fld{display:block;margin-bottom:12px;font-size:11px;letter-spacing:.7px;
    text-transform:uppercase;color:#a09b91}
  .myqform .fld > span{display:block;margin-bottom:6px}
  .myqform input[type=text]{width:100%;box-sizing:border-box;margin-top:5px;background:#262421;
    border:1px solid #4f4c44;border-radius:7px;color:#ebeae6;padding:8px 10px;font:inherit;
    font-size:13px;letter-spacing:0;text-transform:none}
  .myqform input[type=text]:focus{outline:none;border-color:#7f7a6e;box-shadow:0 0 0 2px #3d7fb022}
  .optrow{display:flex;align-items:center;gap:8px;margin-bottom:6px}
  .optrow input[type=radio],.optrow input[type=checkbox]{flex:0 0 auto;margin:0;cursor:pointer}
  .optrow .opttext{margin-top:0!important}
  .optrow .btn{flex:0 0 auto}
  .optbar{display:flex;align-items:center;gap:14px;margin-top:2px}
  .myqmulti{display:flex;align-items:center;gap:6px;font-size:11px;letter-spacing:.4px;
    text-transform:none;color:#a09b91;cursor:pointer}
  .myqbar{display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin-top:4px}
  .myqerr{color:#ff9c9c;font-size:12px;letter-spacing:0;text-transform:none}
  .myqok{color:#8ce0a8;font-size:12px;letter-spacing:0;text-transform:none;margin-top:8px}
  .myqfile{font-size:11px;color:#827d71;letter-spacing:0;text-transform:none}
  .myqfmt{background:#262421;border:1px solid #3d3a35;border-radius:7px;padding:9px 11px;
    margin:0;font-size:11px;line-height:1.5;color:#c5c1b6;overflow-x:auto;
    letter-spacing:0;text-transform:none;font-family:ui-monospace,Menlo,monospace}
  .myqprobs{margin-top:10px;font-size:11px;letter-spacing:0;text-transform:none;color:#c6c1b6}
  .myqprobs ul{margin:5px 0 0;padding-left:18px}
  .myqprobs li{margin-bottom:3px;line-height:1.45}
  #myQImportPanel textarea{width:100%;box-sizing:border-box;margin-top:5px;background:#262421;
    border:1px solid #4f4c44;border-radius:7px;color:#ebeae6;padding:9px 10px;
    font-family:ui-monospace,Menlo,monospace;font-size:12px;line-height:1.5;resize:vertical}
  #myQImportPanel textarea:focus{outline:none;border-color:#7f7a6e}
  .qcard{background:#2a2824;border:1px solid #3d3a35;border-radius:10px;padding:14px;margin-bottom:12px}
  .qcard .qn{font-size:10px;color:#827d71;letter-spacing:1.1px;text-transform:uppercase;
    margin-bottom:7px;display:flex;justify-content:space-between;gap:8px}
  .qcard .qt{font-size:13px;line-height:1.55;color:#ebeae6;margin-bottom:11px;font-weight:500}
  .opt{display:flex;gap:9px;align-items:flex-start;padding:8px 10px;border-radius:8px;
    border:1px solid #403e38;background:#282623;margin-bottom:6px;cursor:pointer;
    font-size:12.5px;line-height:1.45;color:#cecac1;transition:.13s}
  .opt:hover{border-color:#605c53;color:#f0efed}
  .opt input{margin:2px 0 0;accent-color:#c06445}
  .opt.sel{border-color:#c06445;background:#33312d;color:#f5f4f2}
  .opt.right{border-color:#2f7a5a;background:#0d211b;color:#a8f0cd}
  .opt.wrong{border-color:#7a2f35;background:#221114;color:#ffc4c8}
  .opt .ltr{font-family:var(--mono);font-size:10.5px;color:#827d71;flex:0 0 12px}
  .quizbar{display:flex;gap:8px;align-items:center;margin-top:10px}
  .scorebox{background:#0d211b;border:1px solid #1d4d3a;border-radius:10px;padding:14px;
    margin-bottom:12px;font-size:13px;color:#a8f0cd}
  .scorebox b{font-size:20px}
  .why{font-size:11.5px;line-height:1.55;color:#b8b2a4;margin-top:8px;
    border-left:2px solid #605c53;padding-left:9px}
  .hidden{display:none !important}
  .labpick{display:flex;align-items:center;gap:10px;margin-bottom:7px;flex-wrap:wrap}
  .labpick .labpick-desc{font-family:var(--mono);font-size:10.5px;color:#726d63}
  ::-webkit-scrollbar{width:9px;height:9px}
  ::-webkit-scrollbar-thumb{background:#423f39;border-radius:9px}
</style>
</head>
<body>
<header>
  <div class="brand">
    <svg width="30" height="30" viewBox="0 0 32 32" fill="none">
      <rect x="2" y="2" width="28" height="28" rx="7" fill="#33312c" stroke="#c06445" stroke-width="1.5"/>
      <circle cx="10" cy="10" r="2.6" fill="#dd8a6e"/><circle cx="22" cy="10" r="2.6" fill="#dd8a6e"/>
      <circle cx="16" cy="22" r="2.6" fill="#3ddc97"/>
      <path d="M10 10h12M10 10l5 10M22 10l-5 10" stroke="#c06445" stroke-width="1.3"/>
    </svg>
    <div>CCNP NetSim<small>ENARSI · FLASK EDITION · <b id="buildStamp">build 2026-11-30c</b></small></div>
  </div>
  <nav class="labs" id="chapNav"></nav>
  <div class="hdr-actions">
    <button class="btn ghost" id="newTopicBtn" title="Create a topic, then add chapters to it">＋ Topic</button>
    <button class="btn ghost" id="importBtn" title="Turn a PDF into chapters, quizzes and labs">＋ Import PDF</button>
    <button class="btn ghost hidden" id="backToChapterBtn" title="Return to the chapter notes">← Chapter</button>
    <button class="btn ghost hidden" id="resetBtn" title="Reload the lab from scratch">Reset lab</button>
    <button class="btn primary hidden" id="gradeBtn">Check work</button>
  </div>
</header>

<div class="topicbar" id="topicBar"></div>

<main>
  <!-- Topology across the full width, above the console: the diagram is the
       thing you look at while typing, so it gets the top band and the room to
       label every interface. -->
  <section id="topoPane">
    <div class="pane-h">
      <span>Topology</span>
      <span class="topo-tools">
        <label class="addrtoggle"><input type="checkbox" id="addrToggle" checked>
          interface names &amp; IPs</label>
        <span id="topoLab">—</span>
      </span>
    </div>
    <div id="topoWrap">
      <svg id="topo" viewBox="0 0 900 300" preserveAspectRatio="xMidYMid meet"></svg>
      <div class="zoomctl">
        <button class="icon-btn" id="zoomOut" title="Zoom out">−</button>
        <span id="zoomLabel">100%</span>
        <button class="icon-btn" id="zoomIn" title="Zoom in">+</button>
        <button class="icon-btn" id="zoomFit" title="Fit to window">⤢</button>
      </div>
    </div>
    <div id="legend">
      <span class="lg"><i style="background:#3ddc97"></i>adjacency up</span>
      <span class="lg"><i style="background:#c0392b"></i>down / broken</span>
      <span class="lg"><i style="background:#57544c"></i>no session</span>
      <span class="lg hintline">Click a router to open its console · every cable is labelled with
        the interface and address at both ends</span>
    </div>
    <div id="ifaceList"></div>
  </section>

  <section id="termPane">
    <div class="term-bar">
      <div class="dev-tabs" id="devTabs"></div>
      <div class="term-tools">
        <button class="icon-btn" id="clearBtn" title="Clear screen">⌫</button>
        <button class="icon-btn" id="helpBtn" title="Show available commands">?</button>
      </div>
    </div>
    <div id="term" tabindex="0"></div>
    <div class="inputline">
      <span id="promptLabel">…</span>
      <input id="cmdInput" autocomplete="off" spellcheck="false" autocapitalize="off"
             placeholder="type a command, ↑ for history, Tab completes">
    </div>
    <div class="cmd-hint">Commands run server-side over HTTP · real IOS syntax · conf t, int g0/0, sh ip int br</div>
  </section>

  <section id="taskPane">
    <div class="pane-h"><span id="paneTitle">Lab brief</span><span id="labN">—</span></div>
    <div class="task-body" id="taskBody"></div>
    <div class="pane-foot" id="paneFoot">
      <button class="btn" id="hintBtn">Hint</button>
      <button class="btn ghost" id="solBtn">Solution</button>
      <span class="score" id="scoreLabel">0/0</span>
    </div>
  </section>
</main>
<div class="modal" id="importModal" hidden>
  <div class="modal-card">
    <div class="modal-h">
      <b>Import a PDF</b>
      <button class="icon-btn" id="importClose" title="Close">✕</button>
    </div>
    <div class="modal-b">
      <p class="mlead"><b>Markdown is the best input.</b> Drop a <code>.md</code> file and
        the app turns it into <b>chapters with notes, a quiz and a lab menu</b> — every
        heading, sub-heading and diagram preserved exactly as written. A PDF also works,
        but its structure has to be guessed from fonts and margins, so the result is
        rougher.</p>

      <input type="file" id="pdfInput"
             accept=".md,.markdown,.mdown,.txt,text/markdown,application/pdf,.pdf" hidden>
      <div class="drop" id="dropZone">
        <div class="drop-ico">⤒</div>
        <div><b>Drop a .md file here</b> or <span class="linkish">choose a file</span></div>
        <div class="drop-sub">Markdown (.md) preferred · PDF up to
          <span id="maxMb">40</span> MB · text-based only</div>
      </div>

      <div class="pickedrow">
        <button class="btn ghost tiny" id="importRemove" hidden>✕ Remove this file</button>
      </div>

      <label class="field"><span>Tab name (optional)</span>
        <input id="importTitle" placeholder="e.g. CCNA vol 1 — OSPF part" maxlength="40">
      </label>

      <details class="tips" id="tipBox">
        <summary>What PDF layout works best?</summary>
        <ul id="tipList"></ul>
      </details>

      <div id="importStatus" class="istatus" hidden></div>
      <div id="importResult" class="iresult" hidden></div>
    </div>
    <div class="modal-f">
      <button class="btn ghost" id="importCancel">Cancel</button>
      <button class="btn primary" id="importGo" disabled>Build chapters</button>
    </div>
  </div>
</div>

<div class="modal" id="editorModal" hidden>
  <div class="modal-card ed-card">
    <div class="modal-h">
      <b id="edTitle">New chapter</b>
      <button class="icon-btn" id="edClose" title="Close">✕</button>
    </div>
    <div class="modal-b">
      <p class="ed-hint">
        Write in <b>Markdown</b>. Each <code>##</code> heading becomes a section card;
        <code>###</code> nests underneath it. Blank lines separate paragraphs, <code>-</code>
        makes a bullet, and anything in a <code>```</code> fence is kept as a diagram.
        The quiz and the lab menu are drafted from what you write.
      </p>
      <div class="ed-row">
        <label class="field"><span>Topic</span>
          <select id="edTopic"></select>
        </label>
        <label class="field"><span>Chapter title</span>
          <input id="edName" maxlength="120" placeholder="e.g. BGP route selection">
        </label>
      </div>
      <label class="field"><span>Chapter text</span>
        <textarea id="edBody" spellcheck="true"
          placeholder="## eBGP basics&#10;&#10;eBGP runs between autonomous systems and prepends the AS number.&#10;&#10;- TTL of 1 by default&#10;- Peers must be directly connected"></textarea>
      </label>
      <div class="ed-count" id="edCount">0 words</div>
      <div id="edMsg"></div>
    </div>
    <div class="modal-f">
      <button class="btn ghost" id="edCancel">Cancel</button>
      <button class="btn primary" id="edSave">Save chapter</button>
    </div>
  </div>
</div>

<div class="modal" id="topicModal" hidden>
  <div class="modal-card" style="width:min(460px,100%)">
    <div class="modal-h">
      <b id="tpTitle">New topic</b>
      <button class="icon-btn" id="tpClose" title="Close">✕</button>
    </div>
    <div class="modal-b">
      <p class="ed-hint">A topic groups chapters — one tab across the top. You can add
        chapters to it next, and rename or delete it at any time.</p>
      <label class="field"><span>Topic name</span>
        <input id="tpName" maxlength="60" placeholder="e.g. ENARSI vol 2 — BGP">
      </label>
      <div id="tpMsg"></div>
    </div>
    <div class="modal-f">
      <button class="btn ghost" id="tpCancel">Cancel</button>
      <button class="btn primary" id="tpSave">Create topic</button>
    </div>
  </div>
</div>

<div class="toast" id="toast"></div>

<script>
"use strict";
const $ = s => document.querySelector(s);
const esc = s => String(s).replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));

const S = {
  labs: [], lab: null, devices: [], links: [], checks: [],
  chapters: [], topics: [], chapter: null, topic: 'OSPF', quizLen: 10,
  active: null, prompt: '', mode: 'user',
  history: [], histIdx: 0, showHint: false, showSol: false,
  solved: JSON.parse(localStorage.getItem('ccnp-flask-solved') || '{}'),
  busy: false,
  mode: 'lab',
  topic: 'OSPF',
  chapters: [], chapter: null, quiz: [], quizAnswers: {}, quizResult: null,
  labTemplate: null,
  studyMode: localStorage.getItem('ccnp-study-mode') || 'brief',
  deepDone: JSON.parse(localStorage.getItem('ccnp-deep-done') || '{}'),
  deepOpen: {},
  showAddr: localStorage.getItem('ccnp-show-addr') !== '0',
  quizProgress: JSON.parse(localStorage.getItem('ccnp-quiz-progress') || '{}')
};

/* ------------------------------------------------------------------ api */
async function api(path, body, method) {
  // A body and a verb are independent: DELETE/PATCH/POST all carry JSON when
  // one is supplied. (Sending a verb used to silently drop the body.)
  let opt;
  if (body !== undefined && body !== null) {
    opt = { method: method || 'POST',
            headers: { 'Content-Type': 'application/json', 'Accept': 'application/json' },
            body: JSON.stringify(body) };
  } else {
    opt = { method: method || 'GET', headers: { 'Accept': 'application/json' } };
  }
  const res = await fetch(path, opt);
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `${path} → ${res.status}`);
  return data;
}

function toast(msg) {
  const el = $('#toast');
  if (!el) return;
  el.className = 'toast show';
  el.textContent = msg;
  clearTimeout(toast._t);
  toast._t = setTimeout(() => el.classList.remove('show'), 3200);
}

/* --------------------------------------------------------------- terminal */
const term = () => $('#term');
function write(text, cls) {
  if (text === undefined || text === null) return;
  const span = document.createElement('span');
  if (cls) span.className = cls;
  span.textContent = String(text).endsWith('\n') ? text : text + '\n';
  term().appendChild(span);
  term().scrollTop = term().scrollHeight;
}
function writeHTML(html) {
  const d = document.createElement('div');
  d.innerHTML = html;
  term().appendChild(d);
  term().scrollTop = term().scrollHeight;
}
function clearTerm() { term().innerHTML = ''; }
function focusInput() { const i = $('#cmdInput'); if (i) i.focus(); }
function promptClass(mode) {
  return mode === 'user' ? 'prompt-user' : mode === 'privileged' ? 'prompt-priv' : 'prompt-cfg';
}
function setPrompt(p, mode) {
  S.prompt = p; S.mode = mode;
  $('#promptLabel').textContent = p;
  $('#promptLabel').className = promptClass(mode);
}

/* -------------------------------------------------------------------- boot */
async function loadChapters(keepTopic) {
  const chapData = await api('/api/chapters');
  S.chapters = chapData.chapters;
  // A topic with no chapters yet does not appear in the chapter list, but it is
  // still a real place to add a chapter to — so keep the topic list separately.
  try {
    const t = await api('/api/topics');
    S.topics = (t.topics || []).filter(x => !x.builtin).map(x => x.name);
  } catch (e) { /* fall back to topics derived from chapters */ }
  const tabs = [...new Set(S.chapters.map(c => c.tab || 'OSPF'))];
  if (!keepTopic || !tabs.includes(S.topic)) S.topic = S.chapters[0]?.tab || 'OSPF';
  return S.chapters;
}

async function boot() {
  await loadChapters(false);
  wire();
  setMode('learn');           // open on a chapter, not on a lab
}

function applyLabPayload(data) {
  S.lab = data.lab;
  S.devices = data.devices;
  S.links = data.links;
  S.checks = data.checks;
  S.active = data.active;
  S.showHint = false; S.showSol = false;
  S.history = []; S.histIdx = 0;
  clearTerm();
  data.banner.forEach(l => write(l, 'boot'));
  setPrompt(data.prompt, data.mode);
  renderTabs(); renderTopo(); renderTasks();
  $('#topoLab').textContent = S.lab.id;
  $('#labN').textContent = S.chapter ? S.chapter.title : 'LAB';
  focusInput();
}

function renderTabs() {
  const tabs = $('#devTabs');
  tabs.innerHTML = '';
  S.devices.forEach(d => {
    const t = document.createElement('button');
    t.className = 'dev-tab' + (d.hostname === S.active ? ' active' : '');
    const up = d.interfaces.some(i => i.up && i.ip);
    t.innerHTML = `<span class="status-led${up ? ' up' : ''}"></span>${esc(d.hostname)}`;
    t.onclick = () => switchDevice(d.hostname);
    tabs.appendChild(t);
  });
}

async function switchDevice(host) {
  if (host === S.active || S.busy) return;
  S.busy = true;
  try {
    const data = await api('/api/switch', { host });
    S.active = host;
    clearTerm();
    data.banner.forEach(l => write(l, 'boot'));
    setPrompt(data.prompt, data.mode);
    renderTabs(); renderTopo(); renderIfaces(host); renderPromptOnly();
    focusInput();
  } finally { S.busy = false; }
}

/* ---------------------------------------------------------------- topology */
function shortProto(p) {
  return p.replace(/OSPF /g, 'O').replace(/EIGRP /g, 'E').replace(/BGP /g, 'B');
}

function shortIntf(n) {
  return (n || '').replace('GigabitEthernet', 'Gi').replace('Loopback', 'Lo')
                  .replace('FastEthernet', 'Fa').replace('Ethernet', 'Eth');
}

/* Place a label beside one end of a link, offset back along the cable so it
   never sits under the router box. `away` pushes it clear of the line. */
const NODE_R = 16;                                    // router circle radius

/* Which side of each cable a caption goes on.
 *
 * Deciding per link is not enough: in a diamond, two links leave the same router
 * heading the same way, and their captions land on top of each other. So the
 * side is decided per ROUTER — a router with two or more cables alternates its
 * captions between the two sides, ordered by where the cables point. */
function labelSides(links, pos) {
  const perHost = {};
  links.forEach(l => {
    const a = pos[l.a], b = pos[l.b];
    if (!a || !b) return;
    (perHost[l.a] = perHost[l.a] || []).push(
      { key: l.a + '|' + l.b, dx: b.x - a.x, dy: b.y - a.y, host: l.a, side: 'a' });
    (perHost[l.b] = perHost[l.b] || []).push(
      { key: l.b + '|' + l.a, dx: a.x - b.x, dy: a.y - b.y, host: l.b, side: 'b' });
  });
  const sides = {};
  Object.values(perHost).forEach(list => {
    // one cable: below the line. several: alternate starting from the cable that
    // points most steeply upward, so stacked links get opposite sides.
    const sorted = list.slice().sort((p, q) => p.dy - q.dy);
    sorted.forEach((c, i) => { sides[c.key] = (i % 2 === 1) ? -1 : 1; });
  });
  return sides;
}

/* Where one end's caption goes: just past its own circle, pushed off the cable
   by the side `labelSides` chose, with the interface name above the address. */
function linkLabel(x1, y1, x2, y2, side, dir /* +1 or -1 */) {
  const dx = x2 - x1, dy = y2 - y1;
  const len = Math.hypot(dx, dy) || 1;
  const ux = dx / len, uy = dy / len;
  const sx = side === 'a' ? 1 : -1;                   // outward, away from the peer
  const cx = side === 'a' ? x1 : x2;
  const cy = side === 'a' ? y1 : y2;
  const px = -uy * sx * dir, py = ux * sx * dir;      // unit normal, side-flipped
  const bx = cx + ux * sx * (NODE_R + 9);             // clear of the circle
  const by = cy + uy * sx * (NODE_R + 9);
  return {
    x: bx + px * 7, y: by + py * 7,
    intfY: by + py * 8, ipY: by + py * 19,            // stacked away from the cable
    anchor: (ux * sx) >= 0 ? 'start' : 'end',
  };
}

/* Zoom / pan state for the topology canvas. Kept in one place so a re-render
   (which replaces svg.innerHTML) restores the same view. */
const ZOOM = { k: 1, x: 0, y: 0 };

function applyZoom() {
  const svg = $('#topo');
  if (!svg) return;
  const layer = svg.querySelector('#topoLayer');
  if (layer) {
    const t = `translate(${ZOOM.x} ${ZOOM.y}) scale(${ZOOM.k})`;
    layer.setAttribute('transform', t);
  }
  const lbl = $('#zoomLabel');
  if (lbl) lbl.textContent = Math.round(ZOOM.k * 100) + '%';
}

function zoomBy(factor, cx, cy) {
  const next = Math.min(4, Math.max(0.6, ZOOM.k * factor));
  if (next === ZOOM.k) return;
  // zoom about the pointer so the part you are looking at stays put
  const px = cx == null ? 450 : cx;
  const py = cy == null ? 150 : cy;
  ZOOM.x = px - (px - ZOOM.x) * (next / ZOOM.k);
  ZOOM.y = py - (py - ZOOM.y) * (next / ZOOM.k);
  ZOOM.k = next;
  applyZoom();
}

function zoomFit() {
  ZOOM.k = 1; ZOOM.x = 0; ZOOM.y = 0;
  applyZoom();
}

function renderTopo() {
  const svg = $('#topo');
  if (!svg) return;
  const showAddr = S.showAddr !== false;              // toggleable in the pane header
  const W = 900, H = 300;

  /* Labs store router positions on a 700x420 grid; stretch them onto the wider,
     shorter canvas so the diagram fills the band it now owns. */
  const sx = x => 80 + (x / 700) * (W - 160);
  // leave room above the top row for the name + protocol line (34px), and below
  // the bottom row for a caption, while still using the full height
  const sy = y => 78 + (y / 420) * (H - 150);
  const pos = {};
  S.devices.forEach(d => { pos[d.hostname] = { x: sx(d.x), y: sy(d.y) }; });

  let html = '<defs><filter id="glow"><feGaussianBlur stdDeviation="2.6" result="b"/>' +
             '<feMerge><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge></filter></defs>';

  const sides = labelSides(S.links, pos);

  /* The protocol line under a circle is the first thing to go when space is
     tight: test the spot it would occupy against every circle and every caption
     already placed, and only draw it where it fits. The device tabs above the
     console already say which protocol each router runs. */
  const drawn = [];                                  // boxes already placed
  const free = (b) => drawn.every(o =>
    b.x1 <= o.x0 || o.x1 <= b.x0 || b.y1 <= o.y0 || o.y1 <= b.y0);
  const circleFree = (b) => S.devices.every(d => {
    const p = pos[d.hostname];
    const nx = Math.max(b.x0, Math.min(p.x, b.x1));
    const ny = Math.max(b.y0, Math.min(p.y, b.y1));
    return (nx - p.x) ** 2 + (ny - p.y) ** 2 >= (NODE_R - 1) ** 2;
  });
  const textBox = (text, x, y, anchor, size) => {
    const w = String(text).length * size * 0.56;
    return {
      x0: anchor === 'middle' ? x - w / 2 : anchor === 'end' ? x - w : x,
      x1: anchor === 'middle' ? x + w / 2 : anchor === 'end' ? x : x + w,
      y0: y - size, y1: y + 2,
    };
  };

  S.links.forEach(l => {
    const a = pos[l.a], b = pos[l.b];
    if (!a || !b) return;
    const cls = l.state === 'up' ? 'link up pulse' : l.state === 'down' ? 'link broken' : 'link';
    html += `<line class="${cls}" x1="${a.x}" y1="${a.y}" x2="${b.x}" y2="${b.y}"/>`;

    if (!showAddr) return;
    [['a', a], ['b', b]].forEach(([side, p0]) => {
      const dir = sides[side === 'a' ? l.a + '|' + l.b : l.b + '|' + l.a] || 1;
      const p = linkLabel(a.x, a.y, b.x, b.y, side, dir);
      const intf = side === 'a' ? l.a_intf : l.b_intf;
      const ip = side === 'a' ? l.a_ip : l.b_ip;
      if (!intf && !ip) return;
      const tIntf = shortIntf(intf), tIp = ip || 'no ip';
      drawn.push(textBox(tIntf, p.x, p.intfY, p.anchor, 8),
                 textBox(tIp, p.x, p.ipY, p.anchor, 8.5));
      html += `<text class="lnk-intf" x="${p.x}" y="${p.intfY}" text-anchor="${p.anchor}">`
            + `${esc(tIntf)}</text>`;
      html += `<text class="lnk-ip" x="${p.x}" y="${p.ipY}" text-anchor="${p.anchor}">`
            + `${esc(tIp)}</text>`;
    });
    if (l.net) {
      const mx = (a.x + b.x) / 2, my = (a.y + b.y) / 2;
      drawn.push(textBox(l.net, mx, my + 40, 'middle', 8));
      html += `<text class="lnk-net" x="${esc(mx)}" y="${esc(my + 40)}" text-anchor="middle">`
            + `${esc(l.net)}</text>`;
    }
  });

  /* Small circles with the hostname underneath: the interface labels need the
     space the old 92x48 boxes were taking. */
  S.devices.forEach(d => {
    const p = pos[d.hostname];
    const sel = d.hostname === S.active;
    const proto = d.protocols.length ? d.protocols.join(' · ')
                : (d.role === 'switch' ? 'L2 switch' : 'no routing');
    html += `<g class="node${sel ? ' sel' : ''}" data-h="${esc(d.hostname)}" style="cursor:pointer">
      <circle class="body" cx="${p.x}" cy="${p.y}" r="${NODE_R}"/>
      <circle cx="${p.x}" cy="${p.y}" r="2.6" fill="${d.role === 'switch' ? '#ffcc66' : '#dd8a6e'}"/>
      <text class="hname" x="${p.x}" y="${p.y + 4}" text-anchor="middle">${esc(d.hostname)}</text>
      ${(() => {
        if (d.role === 'switch') return '';
        const label = shortProto(proto);
        const by = p.y + NODE_R + 26;
        const box = textBox(label, p.x, by, 'middle', 8);
        if (!free(box) || !circleFree(box)) return '';   // no room: drop it
        drawn.push(box);
        return `<text class="sub" x="${p.x}" y="${by}" text-anchor="middle">${esc(label)}</text>`;
      })()}
    </g>`;
  });
  svg.innerHTML = `<g id="topoLayer">${html}</g>`;
  svg.querySelectorAll('.node').forEach(g => { g.onclick = () => switchDevice(g.dataset.h); });
  applyZoom();
  renderIfaces(S.active);
}

function renderIfaces(host) {
  const dev = S.devices.find(d => d.hostname === host);
  if (!dev) return;
  const rows = dev.interfaces.map(i => {
    const name = i.name.replace('GigabitEthernet', 'Gi').replace('Loopback', 'Lo');
    const ip = i.ip ? `${i.ip}/${i.pref}` : 'unassigned';
    return `${name.padEnd(9)} ${ip.padEnd(18)} ${i.up ? '' : '(shut)'}`;
  });
  $('#ifaceList').innerHTML = `<b style="color:#c7c3b8">${esc(dev.hostname)}</b><br>` +
    rows.map(esc).join('<br>');
}

/* ------------------------------------------------------------------- tasks */
function renderTasks() {
  if (!S.lab) return;
  const done = S.checks.filter(c => c.pass).length;
  const pct = S.checks.length ? Math.round(done / S.checks.length * 100) : 0;
  if (done === S.checks.length && S.checks.length) {
    if (!S.solved[S.lab.id]) {
      S.solved[S.lab.id] = true;
      localStorage.setItem('ccnp-flask-solved', JSON.stringify(S.solved));
      renderChapNav();   // refresh the per-chapter lab ticks
    }
  }
  $('#scoreLabel').textContent = `${done}/${S.checks.length}`;
  $('#taskBody').innerHTML = `
    <h3 class="lab-title">${esc(S.lab.title)}</h3>
    <div class="lab-meta">
      <span class="chip diff">${esc(S.lab.difficulty)}</span>
      <span class="chip">${esc(S.lab.blueprint)}</span>
      <span class="chip">~${S.lab.minutes} min</span>
    </div>
    <p class="brief">${esc(S.lab.brief)}</p>
    <h4 class="sec">Your tasks</h4>
    <ol class="tasks">${S.lab.tasks.map(t => `<li>${esc(t)}</li>`).join('')}</ol>
    <h4 class="sec">Pass conditions — ${done}/${S.checks.length}</h4>
    <div class="progress"><i style="width:${pct}%"></i></div>
    <div class="checks">
      ${S.checks.map(c => `<div class="check${c.pass ? ' pass' : ''}">
        <span class="mark">${c.pass ? '✓' : ''}</span><span>${esc(c.desc)}</span>
      </div>`).join('')}
    </div>
    <div class="hintbox${S.showHint ? ' show' : ''}"><b>Hint.</b> ${esc(S.lab.hint)}</div>
    <div class="sol${S.showSol ? ' show' : ''}">${esc(S.lab.solution.join('\n'))}</div>`;
  $('#hintBtn').textContent = S.showHint ? 'Hide hint' : 'Hint';
  $('#solBtn').textContent = S.showSol ? 'Hide solution' : 'Solution';
}

function renderPromptOnly() { setPrompt(S.prompt, S.mode); }

/* -------------------------------------------------------------- curriculum */
function renderTopicBar() {
  const bar = $('#topicBar');
  const topics = [...new Set([...S.chapters.map(c => c.tab || 'OSPF'),
                              ...(S.topics || [])])];
  bar.innerHTML = '<span class="tlabel">Topic</span>' + topics.map(t => {
    const removable = (S.topics || []).includes(t) ||
      S.chapters.some(c => (c.tab || 'OSPF') === t && c.imported);
    return `<span class="topicwrap">
      <button class="topic${t === S.topic ? ' on' : ''}" data-topic="${esc(t)}"
        title="${removable ? 'Double-click to rename this topic' : 'Built-in topic'}"
        ${removable ? 'data-renamable="1"' : ''}>${esc(t)}</button>
      ${removable ? `<button class="topicdel" data-del="${esc(t)}"
        title="Delete this topic and everything in it">✕</button>` : ''}
    </span>`;
  }).join('') + `<button class="topicadd" id="topicAddInline"
      title="Create a topic, then add chapters to it">＋ New topic</button>`;
  bar.classList.toggle('show', S.mode === 'learn');
  bar.querySelectorAll('.topic').forEach(b => {
    b.onclick = () => { S.topic = b.dataset.topic; renderTopicBar(); renderChapNav();
                        const first = S.chapters.find(c => (c.tab||'OSPF') === S.topic);
                        if (first) openChapter(first.id); };
  });
  const addBtn = $('#topicAddInline');
  if (addBtn) addBtn.onclick = () => tpOpen();
  bar.querySelectorAll('.topic[data-renamable]').forEach(b => {
    b.ondblclick = async e => {
      e.stopPropagation();
      const old = b.dataset.topic;
      const name = prompt(`Rename the topic “${old}” to:`, old);
      if (!name || name.trim() === old) return;
      try {
        await api('/api/topic/' + encodeURIComponent(old), { name: name.trim() }, 'PATCH');
        if (S.topic === old) S.topic = name.trim();
        await loadChapters(true);
        renderTopicBar(); renderChapNav();
        toast(`Renamed to “${name.trim()}”.`);
      } catch (err) { toast('Could not rename: ' + err.message); }
    };
  });
  bar.querySelectorAll('.topicdel').forEach(b => {
    b.onclick = async e => {
      e.stopPropagation();
      const name = b.dataset.del;
      const n = S.chapters.filter(c => (c.tab || 'OSPF') === name).length;
      if (!confirm(`Delete the topic “${name}”?\n\nThis removes ${n} chapter`
                   + `${n === 1 ? '' : 's'} with all their notes, quizzes and labs. `
                   + `The built-in OSPF chapters are unaffected.`)) return;
      try {
        await api('/api/topic/' + encodeURIComponent(name), undefined, 'DELETE');
      } catch (err) {
        toast('Could not delete that topic: ' + err.message);
        return;
      }
      await loadChapters(false);
      if (S.topic === name) S.topic = S.chapters[0]?.tab || 'OSPF';
      renderTopicBar();
      renderChapNav();
      const first = chaptersInTopic()[0] || S.chapters[0];
      if (first) openChapter(first.id);
      toast(`Deleted “${name}”.`);
    };
  });
}

function chaptersInTopic() {
  return S.chapters.filter(c => (c.tab || 'OSPF') === S.topic);
}

function renderChapNav() {
  const nav = $('#chapNav');
  nav.innerHTML = '';
  chaptersInTopic().forEach(c => {
    const done = S.quizProgress[c.id] && S.quizProgress[c.id].best >= 80;
    const b = document.createElement('button');
    b.className = 'chapbtn' + (S.chapter && S.chapter.id === c.id ? ' on' : '') + (done ? ' done' : '');
    b.innerHTML = `<span class="n">${c.number}</span><span>${esc(c.title)}</span>` +
      (c.imported ? `<span class="chapdel" data-chdel="${esc(c.id)}"
        data-name="${esc(c.title)}" title="Delete this chapter">✕</span>` : '');
    b.onclick = e => {
      if (e.target.dataset.chdel) { deleteChapterFor(e.target); return; }
      openChapter(c.id);
    };
    b.oncontextmenu = e => {                 // right-click edits your own chapters
      if (!c.imported) return;
      e.preventDefault();
      edOpen(c.id);
    };
    nav.appendChild(b);
  });
  // adding a chapter only makes sense inside a topic you own
  // You can add a chapter to a topic you own, even while it is still empty;
  // the built-in OSPF topic is read-only.
  const writable = (S.topics || []).includes(S.topic) ||
                   chaptersInTopic().some(c => c.imported);
  if (writable) {
    const add = document.createElement('button');
    add.className = 'chapbtn add';
    add.id = 'chapAddBtn';
    add.innerHTML = '<span class="n">＋</span><span>Add chapter</span>';
    add.onclick = () => edOpen(null, S.topic);
    nav.appendChild(add);
  }
}

async function deleteChapterFor(el) {
  const cid = el.dataset.chdel, name = el.dataset.name, keep = S.topic;
  if (!confirm(`Delete the chapter “${name}”?\n\nIts notes, quiz and lab menu go with it. ` +
               `The rest of the topic is untouched.`)) return;
  try {
    await api('/api/chapter/' + cid, undefined, 'DELETE');
  } catch (err) { toast('Could not delete that chapter: ' + err.message); return; }
  await loadChapters(true);
  // loadChapters falls back to the first chapter when the current topic is
  // unknown, so restore the topic we were working in — it may now be empty.
  S.topic = keep;
  renderTopicBar();
  renderChapNav();
  const next = chaptersInTopic()[0];
  if (next) await openChapter(next.id);
  else {
    S.chapter = null;
    $('#paneTitle').textContent = 'Topic';
    $('#taskBody').innerHTML =
      `<h3 class="lab-title">${esc(keep)}</h3>
       <p class="brief">This topic has no chapters yet. Use <b>＋ Add chapter</b> in the
       chapter bar above — or the <b>Add chapter</b> button — to write the first one.</p>`;
  }
  toast(`Deleted “${name}”.`);
}

/* Two views: a chapter (notes + quiz + lab menu) and an active lab. There is no
   top-level Labs tab any more — every lab is launched from its chapter. */
function setMode(m) {
  S.mode = m;
  // NOTE: never hide #taskPane — #taskBody lives inside it and is where the
  // chapter summary and quiz render. Only the lab-only panes get hidden.
  $('#topoPane').classList.toggle('hidden', m !== 'lab');
  $('#termPane').classList.toggle('hidden', m !== 'lab');
  // Hint / Solution / score belong to the lab brief — they must not sit under a
  // chapter, where clicking them would overwrite the quiz with lab content.
  $('#paneFoot').classList.toggle('hidden', m !== 'lab');
  const main = document.querySelector('main');
  main.classList.toggle('single', m !== 'lab');
  main.classList.toggle('lab', m === 'lab');
  const gb = $('#gradeBtn');
  if (gb) {
    gb.textContent = 'Check work';
    gb.classList.toggle('hidden', m !== 'lab');
  }
  const rb = $('#resetBtn');
  if (rb) rb.classList.toggle('hidden', m !== 'lab');
  const bl = $('#backToChapterBtn');
  if (bl) bl.classList.toggle('hidden', m !== 'lab');
  renderTopicBar();
  if (m === 'learn') {
    renderChapNav();
    // pickChapter() is the *low level* opener: it does not call setMode, so
    // setMode('learn') -> openChapter -> setMode('learn') cannot recurse.
    if (S.chapter) renderChapterPane();
    else {
      const first = chaptersInTopic()[0] || S.chapters[0];
      if (first) pickChapter(first.id);
    }
  } else {
    renderTasks();
  }
}

/* Fetch a chapter and show it. Assumes chapter mode is already being entered. */
async function pickChapter(cid) {
  const ch = await api('/api/chapter/' + cid);
  S.chapter = ch;
  S.topic = ch.tab || 'OSPF';
  S.quiz = []; S.quizAnswers = {}; S.quizResult = null;
  renderChapNav();
  renderChapterPane();
}

/* User-facing: clicking a chapter always leaves lab view. */
async function openChapter(cid) {
  if (S.mode !== 'learn') setMode('learn');
  await pickChapter(cid);
}

/* Count every heading at every depth — shown on the deep-dive button. */
function countHeadings(nodes) {
  return (nodes || []).reduce((n, x) => n + 1 + countHeadings(x.deep), 0);
}

/* BRIEF card: one per top-level heading, plus a shortcut into the deep dive. */
/* Verbatim blocks (ASCII topology diagrams, tables, config output). Rendered
   in a <pre> so alignment survives; the container scrolls instead of wrapping. */
function renderBlocks(node) {
  const blocks = node.blocks || [];
  if (!blocks.length) return '';
  return blocks.map(b => `<pre class="diagram">${esc(b)}</pre>`).join('');
}

function renderBrief(sec, i) {
  const n = countHeadings(sec.deep);
  return `
    <div class="bd-card">
      <h3>${esc(sec.heading)}</h3>
      <p>${esc(sec.body)}</p>
      ${renderBlocks(sec)}
      ${(sec.detail && sec.detail.length) ? `<ul class="detail">${
          sec.detail.map(d => `<li>${esc(d)}</li>`).join('')}</ul>` : ''}
      <div class="keys">${(sec.keys || []).map(k => `<span class="key">${esc(k)}</span>`).join('')}</div>
      ${n ? `<button class="btn ghost dive" data-dive="${i}">
        Dive deeper — ${n} sub-heading${n === 1 ? '' : 's'} →</button>` : ''}
    </div>`;
}

/* DEEP node: collapsible, recursively nested, every heading in the book. */
function renderDeep(node, path, depth) {
  const kids = node.deep || [];
  const done = !!S.deepDone[nodeKey(path, node.heading)];
  // A leaf has no children to hide, so it opens by default: its explanation is
  // visible the moment you reach it rather than sitting behind a click.
  const open = !kids.length || !!S.deepOpen[nodeKey(path, node.heading)];
  return `
    <div class="dnode d${depth}${done ? ' done' : ''}${open ? ' open' : ''}" data-heading="${esc(node.heading)}" data-path="${esc(path)}">
      <div class="dhead" role="button" tabindex="0" aria-expanded="${open}">
        <span class="dtoggle">${open ? '▾' : '▸'}</span>
        <span class="dh">${esc(node.heading)}</span>
        ${depth > 1 ? `<span class="dtag">H${depth}</span>` : ''}
        <button class="dmark${done ? ' on' : ''}" title="Mark this heading as covered">✓</button>
      </div>
      <div class="dbody">
        <p>${esc(node.body)}</p>
        ${renderBlocks(node)}
        ${(node.detail && node.detail.length) ? `<ul class="detail">${
            node.detail.map(d => `<li>${esc(d)}</li>`).join('')}</ul>` : ''}
        ${(node.keys && node.keys.length) ? `<div class="keys">${
            node.keys.map(k => `<span class="key">${esc(k)}</span>`).join('')}</div>` : ''}
        ${kids.map((k, j) => renderDeep(k, path + '-' + j, depth + 1)).join('')}
      </div>
    </div>`;
}

function nodeKey(path, heading) { return path + '|' + heading; }

/* The path scheme must match renderDeep() exactly or marks and the counter
   disagree about which heading is which. Both sides use this helper. */
function rootPath(chapterId, i) { return chapterId + '-' + i; }

function updateDeepProgress() {
  const el = document.getElementById('deepProgress');
  if (!el || !S.chapter) return;
  const all = [];
  const collect = (nodes, path) => nodes.forEach((n, i) => {
    all.push(nodeKey(path + '-' + i, n.heading));
    if (n.deep) collect(n.deep, path + '-' + i);
  });
  S.chapter.summary.forEach((n, i) => {
    const p = rootPath(S.chapter.id, i);
    all.push(nodeKey(p, n.heading));
    if (n.deep) collect(n.deep, p);
  });
  const done = all.filter(k => S.deepDone[k]).length;
  el.textContent = `${done} / ${all.length} headings covered`;
  el.className = 'chip' + (done === all.length ? ' diff' : '');
}

function wireStudyLayer() {
  const mb = document.getElementById('modeBriefBtn');
  const md = document.getElementById('modeDeepBtn');
  if (mb) mb.onclick = () => setStudyMode('brief');
  if (md) md.onclick = () => setStudyMode('deep');

  document.querySelectorAll('[data-dive]').forEach(b => {
    b.onclick = () => {
      setStudyMode('deep');
      const idx = b.dataset.dive;
      const path = rootPath(S.chapter.id, idx);
      const first = document.querySelector(`#deepLayer .dnode.d1[data-path="${path}"]`);
      if (first) {
        first.classList.add('open');
        const t = first.querySelector('.dtoggle');
        if (t) t.textContent = '▾';
        if (typeof first.scrollIntoView === 'function') {
          first.scrollIntoView({ block: 'start', behavior: 'smooth' });
        }
      }
    };
  });

  document.querySelectorAll('#deepLayer .dnode').forEach(n => {
    const head = n.querySelector('.dhead');
    const toggle = () => {
      // Every node has content — a leaf sub-heading included — so every node
      // must open. Returning early for leaves made them look empty.
      n.classList.toggle('open');
      const nowOpen = n.classList.contains('open');
      const t = n.querySelector('.dtoggle');
      if (t) t.textContent = nowOpen ? '▾' : '▸';
      n.querySelector('.dhead').setAttribute('aria-expanded', String(nowOpen));
      const k = nodeKey(n.dataset.path, n.dataset.heading);
      if (nowOpen) S.deepOpen[k] = true; else delete S.deepOpen[k];
    };
    head.onclick = ev => { if (ev.target.classList.contains('dmark')) return; toggle(); };
    head.onkeydown = ev => { if (ev.key === 'Enter' || ev.key === ' ') { ev.preventDefault(); toggle(); } };
    const mark = n.querySelector('.dmark');
    if (mark) mark.onclick = ev => {
      ev.stopPropagation();
      const k = nodeKey(n.dataset.path, n.dataset.heading);
      if (S.deepDone[k]) delete S.deepDone[k]; else S.deepDone[k] = true;
      n.classList.toggle('done', !!S.deepDone[k]);
      mark.classList.toggle('on', !!S.deepDone[k]);
      localStorage.setItem('ccnp-deep-done', JSON.stringify(S.deepDone));
      updateDeepProgress();
    };
  });

  const ea = document.getElementById('expandAllBtn');
  if (ea) ea.onclick = () => document.querySelectorAll('#deepLayer .dnode').forEach(n => {
    n.classList.add('open');
    const t = n.querySelector('.dtoggle'); if (t) t.textContent = '▾';
    S.deepOpen[nodeKey(n.dataset.path, n.dataset.heading)] = true;
  });
  const ca = document.getElementById('collapseAllBtn');
  if (ca) ca.onclick = () => document.querySelectorAll('#deepLayer .dnode').forEach(n => {
    n.classList.remove('open');
    const t = n.querySelector('.dtoggle'); if (t) t.textContent = '▸';
    delete S.deepOpen[nodeKey(n.dataset.path, n.dataset.heading)];
  });
  updateDeepProgress();
}

function setStudyMode(mode) {
  S.studyMode = mode;
  localStorage.setItem('ccnp-study-mode', mode);
  const b = document.getElementById('briefLayer');
  const d = document.getElementById('deepLayer');
  if (b) b.classList.toggle('hidden', mode !== 'brief');
  if (d) d.classList.toggle('hidden', mode !== 'deep');
  const mb = document.getElementById('modeBriefBtn');
  const md = document.getElementById('modeDeepBtn');
  if (mb) mb.classList.toggle('on', mode === 'brief');
  if (md) md.classList.toggle('on', mode === 'deep');
  if (mode === 'deep') updateDeepProgress();
}

function renderChapterPane() {
  const ch = S.chapter;
  if (!ch) return;
  const allLabs = ch.labs || [];
  const fixedLabs = allLabs.filter(l => l.fixed);
  const genLabs = allLabs.filter(l => !l.fixed);
  const nFixed = fixedLabs.length, nGen = genLabs.length;
  const nHeadings = countHeadings(ch.summary);
  $('#paneTitle').textContent = 'Chapter ' + ch.number;
  $('#labN').textContent = ch.part;
  const prog = S.quizProgress[ch.id];
  $('#taskBody').innerHTML = `
    <h3 class="lab-title">Chapter ${ch.number} — ${esc(ch.title)}</h3>
    <div class="lab-meta">
      <span class="chip">${esc(ch.source)}</span>
      ${prog ? `<span class="chip diff">best quiz ${prog.best}%</span>` : ''}
      ${S.chapters.find(c => c.id === ch.id && c.imported) ? `
        <button class="btn ghost tiny" id="paneEditBtn" title="Edit this chapter">✎ Edit</button>
        <button class="btn ghost tiny" id="paneDelBtn" title="Delete this chapter">✕ Delete</button>` : ''}
    </div>

    <h4 class="sec">What the exam asks for</h4>
    <ol class="tasks">${ch.exam_topics.map(t => `<li>${esc(t)}</li>`).join('')}</ol>

    <h4 class="sec">Brief</h4>
    <p class="brief">The short version: every top-level heading in the chapter, explained
    plainly. When you want the full book coverage — every sub-heading, with the detail and the
    commands — open the deep dive.</p>
    <div class="topicbar inner">
      <span class="tlabel">Study mode</span>
      <button class="topic${S.studyMode === 'brief' ? ' on' : ''}" id="modeBriefBtn">Brief</button>
      <button class="topic${S.studyMode === 'deep' ? ' on' : ''}" id="modeDeepBtn">Deep dive — all ${nHeadings} headings</button>
    </div>
    <div id="briefLayer" class="layer${S.studyMode === 'brief' ? '' : ' hidden'}">
      <div class="summary">
        ${ch.summary.map((sec, i) => renderBrief(sec, i)).join('')}
      </div>
    </div>
    <div id="deepLayer" class="layer${S.studyMode === 'deep' ? '' : ' hidden'}">
      <div class="deepbar">
        <span id="deepProgress" class="chip"></span>
        <button class="btn ghost" id="expandAllBtn">Expand all</button>
        <button class="btn ghost" id="collapseAllBtn">Collapse all</button>
      </div>
      ${ch.summary.map((sec, i) => renderDeep(sec, rootPath(ch.id, i), 1)).join('')}
    </div>

    <h4 class="sec">Check your knowledge</h4>
    <div id="quizArea">${quizPlaceholder()}</div>

    <h4 class="sec">My questions</h4>
    <p class="brief">Write your own question for this chapter. It joins the pool
    immediately, is drawn alongside the built-in ones, and is marked as yours.</p>
    <div id="myQArea"></div>

    <h4 class="sec">Labs for this chapter</h4>
    <div id="genLabArea">
      ${nGen ? `<p class="brief">${nGen} generated labs and ${nFixed} fixed walk-through${nFixed === 1 ? '' : 's'}
      for this chapter. Generated labs come fresh each time — different addressing, process IDs
      and, for the troubleshooting labs, a different injected fault every attempt.</p>
      <div class="labpick surprise">
        <button class="btn primary" id="surpriseLabBtn" data-tmpl="">Surprise me — any generated lab from this chapter</button>
      </div>` : `<p class="brief">No generated lab is written for this chapter's subject yet, so
      nothing here would match it. The fixed walk-throughs below still work.</p>`}
      ${fixedLabs.length ? `<h5 class="sec sub">Fixed labs</h5>` + fixedLabs.map(l => `
        <div class="labpick">
          <button class="btn" data-fixed="${esc(l.id)}">${esc(l.label)}</button>
          <span class="labpick-desc">${l.mine ? 'my lab' : esc(l.id)}</span>
        </div>`).join('') : ''}
      ${genLabs.length ? `<h5 class="sec sub">Generated</h5>` + genLabs.map(l => `
        <div class="labpick">
          <button class="btn" data-tmpl="${esc(l.id)}">${esc(l.label)}</button>
          <span class="labpick-desc">${esc(l.id)}</span>
        </div>`).join('') : ''}
      <div class="sol" id="genLabOut"></div>
    </div>

    <h4 class="sec" id="myLabHead" role="button" tabindex="0" aria-expanded="true">
      <span class="chev">▼</span> My labs <span class="cnt" id="myLabCnt"></span></h4>
    <div id="myLabBody">
      <p class="brief">Write your own lab in a <b>.md</b> file — devices, starting
      configuration, tasks and automatic checks — and it appears in the list above.</p>
      <div id="myLabArea"></div>
    </div>`;
  wireChapterPane();
  wireStudyLayer();
}

function quizPlaceholder() {
  if (S.quiz.length === 0) {
    const n = S.quizLen || 10;
    return `<p class="brief">A random set of questions drawn from this chapter — some written,
      some generated from the chapter's own text. Every draw is different.</p>
      <div class="quizbar quizstart">
        <label class="qlen">Questions
          <select id="quizLenPick">
            ${[10, 15, 20, 30, 40].map(k =>
              `<option value="${k}"${k === n ? ' selected' : ''}>${k}</option>`).join('')}
          </select>
        </label>
        <button class="btn primary" id="startQuizBtn">Start ${S.chapter ? 'quiz' : ''}</button>
      </div>`;
  }
  return `<div id="quizList">${S.quiz.map(renderQuestion).join('')}</div>
    <div class="quizbar">
      <button class="btn primary" id="submitQuizBtn">Submit answers</button>
      <button class="btn ghost" id="newQuizBtn">New set</button>
      <label class="qlen" title="How many questions the next draw gets">Next
        <select id="quizLenPick">
          ${[10, 15, 20, 30, 40].map(k =>
            `<option value="${k}"${k === (S.quizLen || 10) ? ' selected' : ''}>${k}</option>`).join('')}
        </select>
      </label>
      <span class="score" id="quizScore"></span>
    </div>
    <div id="quizFeedback"></div>`;
}

function renderQuestion(q, i) {
  const chosen = S.quizAnswers[q.id] || [];
  const multi = !!q.multi;
  const picks = q.picks || 1;
  return `<div class="qcard" data-q="${esc(q.id)}">
    <div class="qn"><span>Q${i + 1} · ${esc(q.topic)}</span>
      <span>${esc(q.kind)}${multi ? ' · SELECT ' + picks : ''}</span></div>
    <div class="qt">${esc(q.q)}</div>
    ${q.options.map((o, oi) => `
      <label class="opt${chosen.includes(oi) ? ' sel' : ''}" data-q="${esc(q.id)}" data-o="${oi}">
        <input type="${multi ? 'checkbox' : 'radio'}" name="${esc(q.id)}" ${chosen.includes(oi) ? 'checked' : ''}>
        <span class="ltr">${'ABCDEF'[oi]}</span><span>${esc(o)}</span>
      </label>`).join('')}
  </div>`;
}

async function startQuiz() {
  // `count` decides how many questions this draw asks; the server returns
  // fewer only when the chapter genuinely cannot support that many.
  const pick = $('#quizLenPick');
  S.quizLen = pick ? parseInt(pick.value, 10) : (S.quizLen || 10);
  const data = await api('/api/quiz/' + S.chapter.id + '?count=' + S.quizLen);
  S.quiz = data.questions;
  S.quizAnswers = {}; S.quizResult = null;
  $('#quizArea').innerHTML = quizPlaceholder();
  wireQuiz();
  // Be honest when the chapter cannot support the requested length: silently
  // serving 14 of 20 looks like a bug rather than a limit of the source text.
  if (data.count < S.quizLen) {
    const note = document.createElement('p');
    note.className = 'brief quiznote';
    note.textContent = `This chapter's text supports ${data.count} distinct questions, so the ` +
      `draw is ${data.count} rather than ${S.quizLen}. Add more detail to the chapter — or ` +
      `write another — and longer papers become possible.`;
    $('#quizArea').prepend(note);
  }
}

async function submitQuiz() {
  const btn = $('#submitQuizBtn');
  if (btn) btn.disabled = true;
  const data = await api('/api/quiz/check', { answers: S.quizAnswers });
  S.quizResult = data;
  const byId = Object.fromEntries(data.results.map(r => [r.id, r]));

  $('#quizList').innerHTML = S.quiz.map((q, i) => {
    const r = byId[q.id];
    return `<div class="qcard" data-q="${esc(q.id)}">
      <div class="qn"><span>Q${i + 1} · ${esc(q.topic)}</span>
        <span>${r && r.correct ? '✓ correct' : '✗ review'}</span></div>
      <div class="qt">${esc(q.q)}</div>
      ${q.options.map((o, oi) => {
        const isWant = r && r.want.includes(oi);
        const isChose = r && (r.chose || []).includes(oi);
        const cls = isWant ? ' right' : (isChose ? ' wrong' : '');
        return `<div class="opt${cls}">
          <span class="ltr">${'ABCDEF'[oi]}</span><span>${esc(o)}</span></div>`;
      }).join('')}
      ${r ? `<div class="why"><b>Why:</b> ${esc(r.why)}</div>` : ''}
    </div>`;
  }).join('');

  const prev = S.quizProgress[S.chapter.id] || {best: 0, attempts: 0};
  S.quizProgress[S.chapter.id] = {
    best: Math.max(prev.best, data.pct), attempts: prev.attempts + 1, last: data.pct
  };
  localStorage.setItem('ccnp-quiz-progress', JSON.stringify(S.quizProgress));
  renderChapNav();

  $('#quizFeedback').innerHTML = `<div class="scorebox">
    <b>${data.correct}/${data.total}</b> correct — ${data.pct}%
    ${data.pct >= 80 ? ' · chapter passed ✅' : ' · aim for 80% before moving on'}
  </div>`;
  const nb = $('#newQuizBtn');
  if (nb) nb.onclick = startQuiz;
}

/* Adding or deleting one of my questions changes the draw, so a quiz already
   on screen would otherwise keep showing the old set. Refresh it in place. */
async function refreshQuizPool() {
  if (!S.quiz || !S.quiz.length) return;
  try {
    const data = await api('/api/quiz/' + S.chapter.id + '?count=' + (S.quizLen || 10));
    S.quiz = data.questions;
    S.quizAnswers = {}; S.quizResult = null;
    const area = $('#quizArea');
    if (area) { area.innerHTML = quizPlaceholder(); wireQuiz(); }
  } catch (e) { /* the next draw will pick it up */ }
}

/* One delegated listener per #quizArea element.
   #quizArea is re-created every time a chapter pane is rendered, so we track the
   element itself rather than a boolean — otherwise the handler is either lost
   with the old node, or attached twice and toggles each answer back off. */
let _quizWiredTo = null;
function wireQuiz() {
  const pick = $('#quizLenPick');
  if (pick) pick.onchange = () => { S.quizLen = parseInt(pick.value, 10) || 10; };
  const area = $('#quizArea');
  if (area && area !== _quizWiredTo) {
    _quizWiredTo = area;
    area.addEventListener('click', ev => {
      const el = ev.target.closest('.opt');
      if (!el || !el.dataset.q) return;
      // The .opt is a <label> wrapping an <input>; without this the label
      // re-dispatches the click to the input and the handler runs twice,
      // toggling a multi-select answer straight back off.
      ev.preventDefault();
      if (!S.quiz.length) return;
      const q = S.quiz.find(x => x.id === el.dataset.q);
      if (!q) return;
      const qid = el.dataset.q, oi = +el.dataset.o;
      if (q.multi) {
        const cur = new Set(S.quizAnswers[qid] || []);
        if (cur.has(oi)) {
          cur.delete(oi);
        } else {
          if (cur.size >= (q.picks || 2)) {
            const n = el.closest('.qcard').querySelector('.qn span:last-child');
            if (n) { n.textContent = `pick only ${q.picks}`; n.style.color = '#ffb3b3'; }
            return;
          }
          cur.add(oi);
        }
        S.quizAnswers[qid] = [...cur];
      } else {
        S.quizAnswers[qid] = [oi];
      }
      repaintAnswers();
    });
  }
  const sb = $('#startQuizBtn'); if (sb) sb.onclick = startQuiz;
  const sub = $('#submitQuizBtn'); if (sub) sub.onclick = submitQuiz;
  const nq = $('#newQuizBtn'); if (nq) nq.onclick = startQuiz;
}

/* Update only the classes/checkbox states — no innerHTML rebuild, so the node
   the user just clicked keeps its identity and focus. */
function repaintAnswers() {
  document.querySelectorAll('#quizArea .qcard').forEach(card => {
    const qid = card.dataset.q;
    const chosen = S.quizAnswers[qid] || [];
    card.querySelectorAll('.opt').forEach(opt => {
      const oi = +opt.dataset.o;
      const on = chosen.includes(oi);
      opt.classList.toggle('sel', on);
      const input = opt.querySelector('input');
      if (input) input.checked = on;
    });
  });
}

async function generateLab(template) {
  // `avoid` stops "Surprise me" handing back the lab that is already open
  const avoid = template ? null : (S.labTemplate || null);
  const data = await api('/api/lab/generate', {
    template, chapter: S.chapter && S.chapter.id, avoid,
  });
  if (data.error) { write(data.error, 'err'); return; }
  S.labTemplate = data.template || template || null;
  // switch to lab mode with the generated lab loaded
  applyLabPayload(data);
  setMode('lab');
  write(`Generated lab loaded (seed ${data.seed}) — check the brief on the right.`, 'boot');
}

/* ------------------------------------------------------- my own questions */
/* The editor is a list plus one inline form. Editing reuses the same form,
   pre-filled from the server's own copy of the question, so there is exactly
   one place that builds a question payload — and the server is the only place
   that validates it; the form does not try to guess what the API will reject. */

let _myQs = { mine: [], pool: 0, generated: 0 };
let _myQEditId = null;   // null = adding, an id = editing that question
let _myQOpen = false;    // is the form on screen at all
let _myQDraft = null;    // transient copy kept across an option add/remove

function myQForm(draft, editingId) {
  const editing = !!editingId;
  const opts = draft.options.length ? draft.options : ['', '', ''];
  const answers = draft.answers || [];
  const multi = answers.length > 1 || draft.forceMulti;
  // One correct answer uses radios, several use checkboxes. The input type is
  // decided when the form is drawn; flipping it in place would throw away the
  // picks, so the "several" toggle redraws the form and carries the draft.
  return `<form class="myqform" id="myQForm" data-id="${editing ? esc(editingId) : ''}" data-multi="${multi ? 1 : 0}">
    <label class="fld">Question
      <input type="text" name="q" maxlength="400" autocomplete="off"
             placeholder="Which attribute is checked first by BGP?"
             value="${esc(draft.q || '')}">
    </label>
    <div class="fld"><span>Options — mark the correct one${multi ? 's' : ''}</span>
      <div id="myQOpts">
        ${opts.map((o, i) => `
          <div class="optrow" data-i="${i}">
            <input type="${multi ? 'checkbox' : 'radio'}" name="ans" value="${i}"
                   title="Mark as correct" ${answers.includes(i) ? 'checked' : ''}>
            <input type="text" class="opttext" maxlength="200" autocomplete="off"
                   placeholder="Option ${'ABCDEF'[i]}" value="${esc(o)}">
            <button type="button" class="btn ghost tiny" data-delopt="${i}"
                    title="Remove this option"${opts.length <= 2 ? ' disabled' : ''}>✕</button>
          </div>`).join('')}
      </div>
      <div class="optbar">
        <button type="button" class="btn ghost tiny" id="myQAddOpt"
                ${opts.length >= 6 ? 'disabled' : ''}>+ option</button>
        <label class="myqmulti">
          <input type="checkbox" id="myQMulti" ${draft.forceMulti || answers.length > 1 ? 'checked' : ''}>
          several correct answers
        </label>
      </div>
    </div>
    <label class="fld">Why — optional, shown when the answer is revealed
      <input type="text" name="why" maxlength="300" autocomplete="off"
             placeholder="Weight is checked before every other attribute."
             value="${esc(draft.why || '')}">
    </label>
    <label class="fld">Topic — optional, the label on the question card
      <input type="text" name="topic" maxlength="80" autocomplete="off"
             placeholder="Path selection"
             value="${esc(draft.topic || '')}">
    </label>
    <div class="myqbar">
      <button type="submit" class="btn primary" id="myQSave">${editing ? 'Save changes' : 'Add question'}</button>
      <button type="button" class="btn ghost" id="myQCancel">Cancel</button>
      <span class="myqerr" id="myQErr"></span>
    </div>
  </form>`;
}

let _myQCollapsed = localStorage.getItem('ccnp-myq-collapsed') === '1';
let _myQFilter = '';          // text filter over your questions
let _myQLimit = 50;           // how many of a big list to show at a time
let _myQImport = null;        // null, or the result once a check/import finished
let _myQImportDraft = '';     // the pasted text, kept across a re-render

function myQImportPanel(draftText) {
  const r = _myQImport;
  return `<div class="myqform" id="myQImportPanel">
    <div class="fld"><span>Import a question bank</span>
      <p class="brief" style="margin:0 0 8px">One question per block. Paste the text,
      or choose a <b>.md</b> or <b>.docx</b> file.</p>
      <pre class="myqfmt">
## Q: Which attribute does BGP check first?
- [x] Weight
- [ ] Local preference
- [ ] MED
&gt; Weight is local to the router.
Topic: Path selection</pre>
      <p class="brief" style="margin:8px 0 0">Mark the answer with <b>[x]</b>, or use one
      <b>Answer: B</b> line per question. Two or more <b>[x]</b> makes it multi-answer.
      Separators, numbering and <b>A)</b> prefixes all work.</p>
    </div>
    <label class="fld">Paste the bank
      <textarea id="myQImportText" rows="7" spellcheck="false"
        placeholder="## Q: ...">${esc(draftText || '')}</textarea>
    </label>
    <div class="myqbar">
      <input type="file" id="myQImportFile" accept=".md,.txt,.docx" hidden>
      <button type="button" class="btn ghost" id="myQPickFile">Choose file…</button>
      <span class="myqfile" id="myQFileName">no file chosen</span>
    </div>
    <div class="myqbar" style="margin-top:10px">
      <button type="button" class="btn" id="myQCheck">Check</button>
      <button type="button" class="btn primary" id="myQDoImport">Import</button>
      <button type="button" class="btn ghost" id="myQImportCancel">Cancel</button>
      <span class="myqerr" id="myQImportMsg"></span>
    </div>
    ${r ? myQImportResult(r) : ''}
  </div>`;
}

function myQImportResult(r) {
  const bits = [];
  if (r.dry_run) {
    bits.push(`<div class="myqok">Read ${r.parsed} question${r.parsed === 1 ? '' : 's'}` +
      ` — nothing saved yet.</div>`);
  } else {
    bits.push(`<div class="myqok">Added ${r.added} question${r.added === 1 ? '' : 's'}` +
      (r.skipped ? `, skipped ${r.skipped} already present` : '') +
      (r.failed ? `, ${r.failed} could not be used` : '') +
      `. This chapter's pool is now ${r.pool}.</div>`);
  }
  const problems = (r.problems || []).concat(r.errors || []);
  if (problems.length) {
    bits.push(`<div class="myqprobs"><b>${problems.length} skipped:</b><ul>` +
      problems.slice(0, 15).map(p =>
        `<li>${p.line ? 'line ' + p.line + ': ' : ''}${esc(p.error)}` +
        `${p.q ? ' — “' + esc(p.q) + '”' : ''}</li>`).join('') +
      (problems.length > 15 ? `<li>…and ${problems.length - 15} more</li>` : '') +
      `</ul></div>`);
  }
  if (r.dry_run && r.titles && r.titles.length) {
    bits.push(`<div class="myqprobs"><b>First questions read:</b><ul>` +
      r.titles.slice(0, 8).map(t => `<li>${esc(t)}</li>`).join('') + `</ul></div>`);
  }
  return bits.join('');
}

async function myQSend(dryRun, btn) {
  const msg = $('#myQImportMsg');
  const text = ($('#myQImportText') || {}).value || '';
  // Check re-renders the panel, so the draft has to survive the redraw —
  // otherwise the Import click that follows finds an empty box and gives up.
  _myQImportDraft = text;
  const file = ($('#myQImportFile') || {}).files && $('#myQImportFile').files[0];
  if (!text.trim() && !file) {
    if (msg) msg.textContent = 'Paste the bank, or choose a file.';
    return;
  }
  if (btn) btn.disabled = true;
  if (msg) msg.textContent = dryRun ? 'Checking…' : 'Importing…';
  try {
    let data;
    if (file) {
      const body = new FormData();
      body.append('file', file);
      body.append('dry_run', dryRun ? '1' : '');
      const res = await fetch('/api/chapter/' + S.chapter.id + '/questions/import',
                              { method: 'POST', body });
      data = await res.json();
      if (!res.ok) throw new Error(data.error || `import → ${res.status}`);
    } else {
      data = await api('/api/chapter/' + S.chapter.id + '/questions/import',
                       { text, dry_run: dryRun });
    }
    _myQImport = data;
    if (!dryRun) _myQImportDraft = '';       // imported: the draft is spent
    await renderMyQuestions();
    if (!dryRun) await refreshQuizPool();
  } catch (e) {
    if (msg) msg.textContent = e.message;
  } finally {
    if (btn) btn.disabled = false;
  }
}

function myQMatches(q, needle) {
  if (!needle) return true;
  const hay = (q.q + ' ' + (q.topic || '') + ' ' + (q.why || '')).toLowerCase();
  return needle.toLowerCase().split(/\s+/).filter(Boolean).every(w => {
    // A number has to end where the word does, so "77" finds question 77 and
    // not question 177 — otherwise filtering by number is useless at 200 rows.
    if (/^\d+$/.test(w)) {
      return new RegExp(`(^|\\D)${w}(?!\\d)`).test(hay);
    }
    return hay.includes(w);
  });
}

function myQList(mine) {
  if (!mine.length) return '';
  const shown = mine.filter(q => myQMatches(q, _myQFilter));
  const slice = shown.slice(0, _myQLimit);
  const more = shown.length - slice.length;

  const bar = `<div class="myqbar myqfilter">
    <input type="search" id="myQFilter" placeholder="Filter your questions…"
           value="${esc(_myQFilter)}">
    ${_myQFilter ? `<span class="myqmeta">${shown.length} of ${mine.length} match</span>` : ''}
  </div>`;

  if (!shown.length) {
    return bar + `<p class="brief">No question you wrote matches
      “${esc(_myQFilter)}”.</p>`;
  }

  return bar + `<ul class="myqlist">${slice.map(q => `
    <li data-id="${esc(q.id)}">
      <div class="myqtext">${esc(q.q)}</div>
      <div class="myqmeta">${esc(q.topic || 'my questions')} · ${
        q.multi ? q.answers.length + ' answers marked' : 'one answer'} · ${
        q.options.length} options</div>
      <div class="myqacts">
        <button class="btn ghost tiny" data-editq="${esc(q.id)}">Edit</button>
        <button class="btn ghost tiny" data-delq="${esc(q.id)}">Delete</button>
      </div>
    </li>`).join('')}</ul>` +
    (more > 0
      ? `<div class="myqmore"><button class="btn ghost" id="myQMoreBtn">
           Show ${Math.min(50, more)} more of ${shown.length}</button></div>`
      : '');
}

async function renderMyQuestions() {
  const area = $('#myQArea');
  if (!area || !S.chapter) return;
  let data;
  try {
    data = await api('/api/chapter/' + S.chapter.id + '/questions');
  } catch (e) {
    area.innerHTML = `<p class="brief">Could not load your questions: ${esc(e.message)}</p>`;
    return;
  }
  _myQs = data;
  const editing = _myQEditId ? data.mine.find(q => q.id === _myQEditId) : null;
  if (_myQEditId && !editing) _myQEditId = null;   // it was deleted elsewhere
  const draft = (_myQDraft && _myQOpen)
    ? _myQDraft
    : (editing
        ? { q: editing.q, options: editing.options.slice(), answers: editing.answers.slice(),
            why: editing.why, topic: editing.topic, forceMulti: editing.answers.length > 1 }
        : { q: '', options: ['', '', ''], answers: [0], why: '', topic: '', forceMulti: false });
  _myQDraft = null;
  area.innerHTML = `
    <div class="myqhead">
      <span class="chip">${data.pool} questions in this chapter's pool</span>
      <span class="chip">${data.mine.length} written by you</span>
      <button class="btn primary" id="myQNewBtn"${_myQOpen ? ' disabled' : ''}>+ Add question</button>
      <button class="btn ghost" id="myQImportBtn">⇪ Import a bank</button>
      ${data.mine.length ? `<button class="btn ghost" id="myQHideBtn">${
        _myQCollapsed ? '▾ Show list' : '▴ Hide list'}</button>` : ''}
    </div>
    <div class="myqbody"${_myQCollapsed ? ' hidden' : ''}>
      ${myQList(data.mine)}
      ${_myQOpen ? myQForm(draft, _myQEditId) : ''}
      ${_myQImport ? myQImportPanel(_myQImportDraft) : ''}
    </div>`;
  wireMyQuestions();
}

/* Read the form back into a plain object. Also used when an option row is
   added or removed, so nothing typed is lost on a redraw. */
function readMyQForm() {
  const f = $('#myQForm');
  if (!f) return { q: '', options: ['', ''], answers: [], why: '', topic: '' };
  const rows = [...f.querySelectorAll('.optrow')];
  return {
    q: f.querySelector('input[name="q"]').value,
    options: rows.map(r => r.querySelector('.opttext').value),
    answers: rows.map((r, i) => r.querySelector('input[name="ans"]').checked ? i : -1)
                  .filter(i => i >= 0),
    forceMulti: f.querySelector('#myQMulti').checked,
    why: f.querySelector('input[name="why"]').value,
    topic: f.querySelector('input[name="topic"]').value
  };
}

function wireMyQuestions() {
  const area = $('#myQArea');
  if (!area) return;

  // Hiding the list leaves the toolbar in place, so questions can still be
  // added while four hundred rows are out of the way. Remembered per browser.
  const hide = $('#myQHideBtn');
  if (hide) hide.onclick = () => {
    _myQCollapsed = !_myQCollapsed;
    localStorage.setItem('ccnp-myq-collapsed', _myQCollapsed ? '1' : '0');
    const body = area.querySelector('.myqbody');
    if (body) body.hidden = _myQCollapsed;
    hide.textContent = _myQCollapsed ? '▾ Show list' : '▴ Hide list';
  };

  const filt = $('#myQFilter');
  if (filt) {
    let t;
    filt.oninput = () => {
      clearTimeout(t);
      const v = filt.value;
      t = setTimeout(() => {
        _myQFilter = v; _myQLimit = 50; renderMyQuestions();
        const f2 = $('#myQFilter');
        if (f2) { f2.focus(); f2.setSelectionRange(f2.value.length, f2.value.length); }
      }, 220);
    };
  }
  const more = $('#myQMoreBtn');
  if (more) more.onclick = () => { _myQLimit += 50; renderMyQuestions(); };

  const nb = $('#myQNewBtn');
  if (nb) nb.onclick = () => {
    _myQOpen = true; _myQEditId = null; _myQDraft = null;
    _myQCollapsed = false;                 // never open a form inside a hidden list
    localStorage.setItem('ccnp-myq-collapsed', '0');
    renderMyQuestions();
  };

  area.querySelectorAll('[data-editq]').forEach(b => {
    b.onclick = () => {
      _myQOpen = true; _myQEditId = b.dataset.editq; _myQDraft = null;
      _myQCollapsed = false;
      localStorage.setItem('ccnp-myq-collapsed', '0');
      renderMyQuestions();
    };
  });

  area.querySelectorAll('[data-delq]').forEach(b => {
    b.onclick = async () => {
      const q = _myQs.mine.find(x => x.id === b.dataset.delq);
      if (!confirm(`Delete this question?\n\n${q ? q.q : b.dataset.delq}`)) return;
      try {
        await api('/api/question/' + b.dataset.delq, null, 'DELETE');
        toast('Question deleted');
        if (_myQEditId === b.dataset.delq) { _myQEditId = null; _myQOpen = false; }
        renderMyQuestions();
        await refreshQuizPool();
      } catch (e) { toast('Could not delete: ' + e.message); }
    };
  });

  const cancel = $('#myQCancel');
  if (cancel) cancel.onclick = () => {
    _myQOpen = false; _myQEditId = null; _myQDraft = null; renderMyQuestions();
  };

  const redraw = draft => { _myQDraft = draft; renderMyQuestions(); };

  const impBtn = $('#myQImportBtn');
  if (impBtn) impBtn.onclick = () => {
    _myQOpen = false; _myQEditId = null; _myQDraft = null;
    _myQImport = _myQImport === null ? {} : null;    // toggle the panel
    _myQCollapsed = false;
    localStorage.setItem('ccnp-myq-collapsed', '0');
    _myQImportDraft = '';
    renderMyQuestions();
  };
  const impCancel = $('#myQImportCancel');
  if (impCancel) impCancel.onclick = () => {
    _myQImport = null; _myQImportDraft = ''; renderMyQuestions();
  };
  const pick = $('#myQPickFile');
  if (pick) pick.onclick = () => $('#myQImportFile').click();
  const fileInput = $('#myQImportFile');
  if (fileInput) fileInput.onchange = () => {
    const f = fileInput.files[0];
    const label = $('#myQFileName');
    if (label) label.textContent = f ? f.name : 'no file chosen';
    if (f) { $('#myQImportText').value = ''; }
  };
  const check = $('#myQCheck');
  if (check) check.onclick = () => myQSend(true, check);
  const go = $('#myQDoImport');
  if (go) go.onclick = () => myQSend(false, go);

  const addOpt = $('#myQAddOpt');
  if (addOpt) addOpt.onclick = () => {
    const draft = readMyQForm();
    if (draft.options.length >= 6) return;
    draft.options.push('');
    redraw(draft);
  };

  area.querySelectorAll('[data-delopt]').forEach(b => {
    b.onclick = () => {
      const draft = readMyQForm();
      if (draft.options.length <= 2) return;
      const i = +b.dataset.delopt;
      draft.options.splice(i, 1);
      // Answer indices shift when an earlier option goes: drop a pick that
      // pointed at the removed row and slide the ones after it down by one.
      draft.answers = draft.answers.filter(a => a !== i).map(a => (a > i ? a - 1 : a));
      redraw(draft);
    };
  });

  const multiBox = $('#myQMulti');
  if (multiBox) multiBox.onchange = () => {
    const draft = readMyQForm();
    draft.forceMulti = multiBox.checked;
    if (!draft.forceMulti) draft.answers = draft.answers.slice(0, 1);
    redraw(draft);
  };

  const form = $('#myQForm');
  if (form) form.onsubmit = async ev => {
    ev.preventDefault();
    const draft = readMyQForm();
    const err = $('#myQErr'), save = $('#myQSave');
    if (save) save.disabled = true;
    const editingId = form.dataset.id || null;
    try {
      // Blank option rows are dropped, so their indices move. Remap the marked
      // answers through that same filter or a pick silently lands on the wrong
      // option — the sort of bug that marks a right answer wrong.
      const keep = draft.options.map((o, i) => o.trim() ? i : -1).filter(i => i >= 0);
      const body = {
        q: draft.q.trim(),
        options: keep.map(i => draft.options[i].trim()),
        answers: draft.answers.map(a => keep.indexOf(a)).filter(a => a >= 0),
        why: draft.why.trim(),
        topic: draft.topic.trim()
      };
      if (!body.q) throw new Error('Write the question first.');
      if (body.options.length < 2) throw new Error('Give the question at least two options.');
      if (!body.answers.length) throw new Error('Mark which option is correct.');
      if (editingId) {
        await api('/api/question/' + editingId, body, 'PATCH');
        toast('Question updated');
      } else {
        await api('/api/chapter/' + S.chapter.id + '/questions', body);
        toast('Question added to this chapter');
      }
      _myQOpen = false; _myQEditId = null; _myQDraft = null;
      renderMyQuestions();
      await refreshQuizPool();
    } catch (e) {
      if (err) err.textContent = e.message;
      if (save) save.disabled = false;
    }
  };
}


/* ------------------------------------------------------- my labs (.md) */
const MYLAB_SAMPLE = `# Lab: Fix the area mismatch
Difficulty: Core skill
Minutes: 15

## Brief
R2 and R3 will not become neighbors. Fix it.

## Topology
R2: router @ 120,90
  GigabitEthernet0/1: 10.23.0.2/24
R3: router @ 340,90
  GigabitEthernet0/1: 10.23.0.3/24

## Preconfig
### R2
router ospf 1
 network 10.23.0.0 0.0.0.255 area 1
### R3
router ospf 1
 network 10.23.0.0 0.0.0.255 area 0

## Tasks
- Make R2 and R3 FULL neighbors.

## Hint
Compare the area on both ends.

## Solution
! R2
conf t
router ospf 1
 no network 10.23.0.0 0.0.0.255 area 1
 network 10.23.0.0 0.0.0.255 area 0

## Checks
- R2 has a FULL neighbor :: ospf-neighbors R2 >= 1
- R2 can reach R3 :: reach R2 10.23.0.3`;
let _myLabResult = null, _myLabDraft = '';

function renderMyLabs() {
  const area = $('#myLabArea');
  if (!area || !S.chapter) return;
  const mine = (S.chapter.labs || []).filter(l => l.mine);
  const r = _myLabResult;
  area.innerHTML = `
    ${mine.length ? `<div class="mylab-list">` + mine.map(l => `<div class="mylab-row">
        <span class="t">${esc(l.title)}</span>
        <button class="btn tiny" data-mylabopen="${esc(l.id)}">Open</button>
        <button class="btn ghost tiny" data-mylabdel="${esc(l.id)}" title="Delete this lab">✕ Delete</button>
      </div>`).join('') + `</div>` : '<p class="brief">You have no labs of your own in this chapter yet.</p>'}
    <details class="myqhelp"><summary>Lab file format</summary>
      <pre class="myqfmt">${esc(MYLAB_SAMPLE)}</pre>
      <p class="brief">Checks: <b>ospf-neighbors R1 &gt;= 1</b>, <b>reach R1 10.0.0.1</b>,
      <b>route R1 10.0.0.1/32 ospf</b>, <b>output R1: show ip route =&gt; regex</b>,
      <b>no-output</b>, <b>config R1 =&gt; regex</b>, <b>no-config</b>.
      Several labs can share one file: start each with <b>#</b>.</p>
    </details>
    <label class="fld">Paste the lab
      <textarea id="myLabText" rows="7" spellcheck="false" placeholder="# Lab: ...">${esc(_myLabDraft)}</textarea>
    </label>
    <div class="myqbar">
      <input type="file" id="myLabFile" accept=".md,.markdown,.txt" hidden>
      <button type="button" class="btn ghost" id="myLabPick">Choose file…</button>
      <span class="myqfile" id="myLabFileName">no file chosen</span>
    </div>
    <div class="myqbar" style="margin-top:10px">
      <button type="button" class="btn" id="myLabCheck">Check</button>
      <button type="button" class="btn primary" id="myLabImport">Import</button>
      <span class="myqfile" id="myLabMsg"></span>
    </div>
    ${r ? `<div class="sol" style="display:block;margin-top:8px">
      <b>${r.dry_run ? 'Check' : 'Imported'}:</b> ${r.parsed} lab(s) OK${r.dry_run ? '' :
        ` · ${r.added} added · ${r.updated} updated`}
      ${(r.labs || []).map(l => `<div>• ${esc(l.title)} — ${l.devices} devices, ${l.tasks} tasks, ${l.checks} checks</div>`).join('')}
      ${(r.problems || []).length ? `<div style="color:#ffc4c8;margin-top:6px"><b>${r.problems.length} problem(s):</b>
        ${r.problems.map(p => `<div>• ${esc(p)}</div>`).join('')}</div>` : ''}
    </div>` : ''}`;
  const ta = $('#myLabText'), fi = $('#myLabFile');
  ta.oninput = () => { _myLabDraft = ta.value; };
  $('#myLabPick').onclick = () => fi.click();
  fi.onchange = () => { $('#myLabFileName').textContent = fi.files[0] ? fi.files[0].name : 'no file chosen'; };
  $('#myLabCheck').onclick = () => myLabSubmit(true);
  $('#myLabImport').onclick = () => myLabSubmit(false);
  area.querySelectorAll('[data-mylabopen]').forEach(b => {
    b.onclick = () => loadFixedLab(b.dataset.mylabopen);
  });
  wireMyLabToggle(mine.length);
  area.querySelectorAll('[data-mylabdel]').forEach(b => {
    b.onclick = async () => {
      if (!confirm('Delete this lab?')) return;
      try {
        await api('/api/lab/custom/' + b.dataset.mylabdel, null, 'DELETE');
        await reloadChapterLabs();
        toast('Lab deleted');
      } catch (e) { toast(e.message); }
    };
  });
}

function wireMyLabToggle(n) {
  const head = $('#myLabHead'), body = $('#myLabBody'), cnt = $('#myLabCnt');
  if (!head || !body) return;
  if (cnt) cnt.textContent = n ? String(n) : '';
  let pref = null;
  try { pref = localStorage.getItem('ccnp-mylabs-open'); } catch (e) {}
  const open0 = pref === null ? n <= 5 : pref === '1';
  const apply = open => {
    body.classList.toggle('hidden', !open);
    head.classList.toggle('closed', !open);
    head.setAttribute('aria-expanded', open ? 'true' : 'false');
  };
  apply(open0);
  const flip = () => {
    const open = body.classList.contains('hidden');
    apply(open);
    try { localStorage.setItem('ccnp-mylabs-open', open ? '1' : '0'); } catch (e) {}
  };
  head.onclick = flip;
  head.onkeydown = e => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); flip(); } };
}

async function reloadChapterLabs() {
  const fresh = await api('/api/chapter/' + S.chapter.id);
  S.chapter.labs = fresh.labs;
  const c = S.chapters.find(x => x.id === S.chapter.id);
  if (c) c.labs = fresh.labs;
  renderChapterPane();
}

async function myLabSubmit(dry) {
  const text = $('#myLabText').value, file = $('#myLabFile').files[0], msg = $('#myLabMsg');
  if (!text.trim() && !file) { msg.textContent = 'Paste a lab, or choose a file.'; return; }
  msg.textContent = dry ? 'Checking…' : 'Importing…';
  try {
    let data;
    const url = '/api/chapter/' + S.chapter.id + '/labs/import';
    if (file) {
      const body = new FormData();
      body.append('file', file); body.append('dry_run', dry ? '1' : '');
      const res = await fetch(url, { method: 'POST', body });
      data = await res.json();
      if (!res.ok) throw new Error(data.error || `import → ${res.status}`);
    } else {
      data = await api(url, { text, dry_run: dry });
    }
    _myLabResult = data;
    if (!dry && data.parsed) { _myLabDraft = ''; await reloadChapterLabs(); }
    else renderMyLabs();
  } catch (e) { msg.textContent = e.message; }
}

function wireChapterPane() {
  renderMyQuestions();
  renderMyLabs();
  const eb = $('#paneEditBtn');
  if (eb) eb.onclick = () => window.__edOpen(S.chapter.id);
  const db = $('#paneDelBtn');
  if (db) db.onclick = () => deleteChapterFor(
    { dataset: { chdel: S.chapter.id, name: S.chapter.title } });
  const sb = $('#startQuizBtn'); if (sb) sb.onclick = startQuiz;
  document.querySelectorAll('#genLabArea [data-tmpl]').forEach(b => {
    b.onclick = () => generateLab(b.dataset.tmpl || null);
  });
  document.querySelectorAll('#genLabArea [data-fixed]').forEach(b => {
    b.onclick = () => loadFixedLab(b.dataset.fixed);
  });
  wireQuiz();
}

/* A hand-written lab, still launched from its chapter. */
async function loadFixedLab(labId) {
  const data = await api('/api/lab', { lab_id: labId });
  S.labTemplate = null;
  applyLabPayload(data);
  setMode('lab');
  write(`Loaded ${data.lab.title} — check the brief on the right.`, 'boot');
}

/* ------------------------------------------------------------------- exec */
async function submitLine(line) {
  if (S.busy) return;
  S.busy = true;
  try {
    const data = await api('/api/exec', { host: S.active, line });
    const { prompt, line: echoed } = data.echo;
    writeHTML(`<span class="${promptClass(S.mode)}">${esc(prompt)}</span> ` +
              `<span class="echo">${esc(echoed)}</span>\n`);
    (data.out || []).forEach(l => write(l, data.err ? 'err' : ''));
    if (data.err && data.caret !== null && data.caret !== undefined) {
      write(' '.repeat(Math.max(0, data.caret)) + '^', 'caret');
    }
    setPrompt(data.prompt, data.mode);
    S.devices = data.devices;
    S.links = data.links;
    S.checks = data.checks;
    if (line.trim()) { S.history.push(line); S.histIdx = S.history.length; }
    renderTabs(); renderTopo(); renderTasks();
  } catch (e) {
    write(`[error] ${e.message}`, 'err');
  } finally {
    S.busy = false;
    focusInput();
  }
}

async function grade() {
  const data = await api('/api/grade');
  S.checks = data.checks;
  S.links = data.links;
  renderTopo(); renderTasks();
  const toast = $('#toast');
  if (data.passed === data.total) {
    toast.className = 'toast';
    toast.textContent = `🎉 Lab complete — ${data.passed}/${data.total} pass conditions met`;
  } else {
    toast.className = 'toast bad';
    const next = data.checks.find(c => !c.pass);
    toast.textContent = `${data.passed}/${data.total} passing — next: ${next ? next.desc : ''}`;
  }
  toast.classList.add('show');
  setTimeout(() => toast.classList.remove('show'), 3600);
}

/* ------------------------------------------------------------------- wire */
function wire() {
  libraryWire();                 // header "＋ Topic" button and modal handlers
  const back = $('#backToChapterBtn');
  if (back) back.onclick = () => { if (S.chapter) openChapter(S.chapter.id); };
  $('#gradeBtn').onclick = () => {
    if (S.mode === 'learn') return;          // learn mode has its own actions
    grade();
  };
  $('#resetBtn').onclick = async () => {
    await loadLab(S.lab.id);
    write('Lab reset — fresh topology loaded.', 'boot');
  };
  $('#hintBtn').onclick = () => {
    if (S.mode !== 'lab') return;            // never overwrite a chapter pane
    S.showHint = !S.showHint; renderTasks();
  };
  $('#solBtn').onclick = () => {
    if (S.mode !== 'lab') return;
    S.showSol = !S.showSol; renderTasks();
  };
  $('#clearBtn').onclick = () => { clearTerm(); focusInput(); };
  $('#helpBtn').onclick = () => {
    write('Type a command and press Enter. Try:', 'boot');
    write('  enable → conf t → interface g0/0 → ip ospf 1 area 0', 'boot');
    write('  show ip ospf neighbor | show ip route | show run', 'boot');
    focusInput();
  };

  const input = $('#cmdInput');
  input.addEventListener('keydown', e => {
    if (e.key === 'Enter') {
      const v = input.value;
      input.value = '';
      if (/^(clear|cls)$/i.test(v.trim())) { clearTerm(); e.preventDefault(); return; }
      submitLine(v);
      e.preventDefault();
    } else if (e.key === 'ArrowUp') {
      if (S.histIdx > 0) { S.histIdx--; input.value = S.history[S.histIdx] || ''; }
      e.preventDefault();
    } else if (e.key === 'ArrowDown') {
      if (S.histIdx < S.history.length - 1) { S.histIdx++; input.value = S.history[S.histIdx] || ''; }
      else { S.histIdx = S.history.length; input.value = ''; }
      e.preventDefault();
    } else if (e.key === 'Tab') {
      e.preventDefault();
      complete(input);
    }
  });
  /* ---------------------------------------------------------- PDF import */
  const IMP = { file: null, busy: false, maxMb: 40 };

  function impOpen() {
    $('#importModal').hidden = false;
    IMP.readerMissing = false;
    $('#pdfInput').disabled = false;
    $('#importStatus').hidden = true;
    $('#importResult').hidden = true;
    $('#importResult').innerHTML = '';
    // Re-picking the SAME file fires no `change` event, so the input has to be
    // cleared every time the dialog opens or the Go button stays disabled.
    $('#pdfInput').value = '';
    $('#importGo').disabled = !IMP.file;
    fetch('/api/import/info').then(r => r.json()).then(d => {
      IMP.maxMb = d.max_mb;
      const mb = $('#maxMb');
      if (mb) mb.textContent = d.max_mb;
      if (d.reader_ready === false) impNoReader();
      $('#tipList').innerHTML = d.tips.map(t => `<li>${esc(t)}</li>`).join('');
    }).catch(() => {});
  }
  function impClose() { $('#importModal').hidden = true; }

  function impPick(file) {
    if (!file) return;
    const isDoc = /\.(md|markdown|mdown|txt)$/i.test(file.name);
    const isPdf = /\.pdf$/i.test(file.name);
    if (!isDoc && !isPdf) {
      impWrong(file.name, 'Choose a Markdown file (.md) or a PDF (.pdf).');
      return;
    }
    const capMb = isDoc ? 8 : IMP.maxMb;
    if (file.size > capMb * 1048576) {
      impWrong(file.name,
        `That file is ${(file.size / 1048576).toFixed(0)} MB. The limit is ${capMb} MB.`);
      return;
    }
    IMP.file = file;
    const kb = file.size / 1048576;
    const zone = $('#dropZone');
    zone.classList.remove('bad');
    zone.classList.add('has');
    zone.innerHTML = `<div class="drop-ico">📄</div>
      <div><b>${esc(file.name)}</b></div>
      <div class="drop-sub">${kb < 1 ? (file.size / 1024).toFixed(0) + ' KB' : kb.toFixed(2) + ' MB'}
        · click to replace, or drag another file in</div>`;
    zone.onclick = () => $('#pdfInput').click();
    $('#importGo').disabled = false;
    $('#importTitle').disabled = false;
    $('#importRemove').hidden = false;
    $('#importStatus').hidden = true;
    if (!$('#importTitle').value.trim()) {
      $('#importTitle').value = file.name.replace(/\.pdf$/i, '').slice(0, 40);
    }
  }

  /* A rejected file must be obvious AND removable: showing the name with a red
     border explains *which* file was wrong. */
  function impWrong(name, why) {
    IMP.file = null;
    $('#importGo').disabled = true;
    const zone = $('#dropZone');
    zone.classList.add('has', 'bad');
    zone.innerHTML = `<div class="drop-ico">⚠</div>
      <div><b>${esc(name)}</b></div>
      <div class="drop-sub">${esc(why)} Click to choose a different file.</div>`;
    zone.onclick = () => $('#pdfInput').click();
    $('#pdfInput').value = '';
    $('#importRemove').hidden = false;
    $('#importTitle').disabled = false;
    impStatus(esc(why), true);
  }

  /* No PDF engine on the server: say so before the student wastes an upload. */
  function impNoReader() {
    IMP.file = null;
    IMP.readerMissing = true;
    $('#importGo').disabled = true;
    $('#pdfInput').disabled = true;
    const zone = $('#dropZone');
    zone.classList.add('has', 'bad');
    zone.onclick = null;
    zone.innerHTML = `<div class="drop-ico">⚙</div>
      <div><b>PDF reader not installed</b></div>
      <div class="drop-sub">The server cannot read PDFs yet.</div>`;
    $('#importRemove').hidden = true;
    impStatus('Install the PDF reader on the server, then restart the app:<br>'
      + '<code class="cmd">pip install -r requirements.txt</code>'
      + '<div class="istatus-sub">The package is <b>pymupdf</b> — do not install '
      + '<code>fitz</code>, that name was deactivated by its author and '
      + '<code>pip install fitz</code> always fails.</div>', true);
  }

  function impReset() {
    IMP.file = null;
    IMP.busy = false;
    $('#importGo').disabled = true;
    $('#importGo').textContent = 'Build chapters';
    $('#importTitle').disabled = false;
    $('#importRemove').hidden = true;
    $('#pdfInput').value = '';
    $('#importStatus').hidden = true;
    $('#importResult').hidden = true;
    const zone = $('#dropZone');
    zone.classList.remove('has', 'bad');
    zone.innerHTML = `<div class="drop-ico">⤒</div>
      <div><b>Drop a .md file here</b> or <span class="linkish">choose a file</span></div>
      <div class="drop-sub">Markdown (.md) preferred · PDF up to ${IMP.maxMb} MB</div>`;
    zone.onclick = () => $('#pdfInput').click();
  }

  function impStatus(msg, isErr) {
    const el = $('#importStatus');
    el.hidden = false;
    el.className = 'istatus' + (isErr ? ' err' : '');
    el.innerHTML = msg;
  }

  async function impGo() {
    if (!IMP.file || IMP.busy) return;
    IMP.busy = true;
    const btn = $('#importGo');
    btn.disabled = true;
    btn.textContent = 'Reading PDF…';
    $('#importTitle').disabled = true;
    impStatus('Reading headings, prose and diagrams, then drafting the quiz and lab menu…');
    const fd = new FormData();
    fd.append('file', IMP.file);
    fd.append('title', $('#importTitle').value.trim() || IMP.file.name.replace(/\.pdf$/i, ''));
    let data;
    try {
      const res = await fetch('/api/import', { method: 'POST', body: fd });
      data = await res.json();
      if (!res.ok || data.error) throw new Error(data.error || `HTTP ${res.status}`);
    } catch (err) {
      if (data && data.missing_dependency) {
        impNoReader();
        btn.textContent = 'Build chapters'; IMP.busy = false;
        return;
      }
      const why = /no chapters or headings/i.test(err.message)
        ? 'Nothing in that PDF looked like a heading. It is probably a scan (images '
          + 'with no text layer) — run OCR first (ocrmypdf in.pdf out.pdf) — or the '
          + 'headings are not styled larger than the body text. Open “What PDF layout '
          + 'works best?” above for the three layouts that always work.'
        : err.message;
      impStatus(esc(why), true);
      btn.disabled = false; btn.textContent = 'Build chapters'; IMP.busy = false;
      $('#importTitle').disabled = false;
      return;
    }
    const rep = data.report || {};
    $('#importResult').hidden = false;
    $('#importResult').innerHTML =
      data.chapters.map(c => `<div class="row"><span><b>${esc(String(c.number))}. ${esc(c.title)}</b></span>
        <span class="pill">${c.headings} headings · ${c.questions} questions · ${c.labs} labs</span></div>`).join('') +
      `<div class="row"><span>Method</span><span class="pill">${esc(rep.method || '—')} · ${rep.words || 0} words</span></div>`;
    const warn = (rep.warnings || []).map(w => `<div>${esc(w)}</div>`).join('');
    impStatus(`Built <b>${data.chapters.length}</b> chapter${data.chapters.length === 1 ? '' : 's'}
      into the <b>${esc($('#importTitle').value.trim() || 'Imported')}</b> tab.` + warn);
    btn.textContent = 'Done';
    IMP.busy = false;
    await loadChapters(true);
    const first = data.chapters[0];
    S.topic = $('#importTitle').value.trim() || 'Imported';
    renderTopicBar(); renderChapNav();
    if (first) openChapter(first.id);
    setTimeout(impClose, 900);
  }

  $('#importBtn').onclick = impOpen;
  $('#importClose').onclick = impClose;
  $('#importCancel').onclick = impClose;
  $('#importModal').addEventListener('click', e => { if (e.target.id === 'importModal') impClose(); });
  $('#dropZone').onclick = () => $('#pdfInput').click();
  $('#pdfInput').onchange = e => impPick(e.target.files[0]);
  $('#importGo').onclick = impGo;
  $('#importRemove').onclick = e => { e.stopPropagation(); impReset(); };
  const dz = $('#dropZone');
  ['dragenter', 'dragover'].forEach(ev => dz.addEventListener(ev, e => {
    e.preventDefault(); dz.classList.add('over');
  }));
  ['dragleave', 'drop'].forEach(ev => dz.addEventListener(ev, e => {
    e.preventDefault(); dz.classList.remove('over');
  }));
  dz.addEventListener('drop', e => {
    const f = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0];
    impPick(f);
  });
  document.addEventListener('keydown', e => {
    if (e.key === 'Escape' && !$('#importModal').hidden) impClose();
  });
}

/* --------------------------------------------------- my library (editor) */
// Create a topic, add chapters to it, edit one, delete one. Every call goes
// through the API so the database stays the single source of truth.
//
// These are deliberately top-level functions: renderChapNav and the chapter
// pane call them, and when they were nested inside wire() the "Add chapter"
// button threw ReferenceError: edOpen is not defined.
function libraryWire() {
  $('#newTopicBtn').onclick = () => tpOpen();
}

function tpOpen() {
  $('#tpName').value = '';
  $('#tpMsg').innerHTML = '';
  $('#tpTitle').textContent = 'New topic';
  $('#topicModal').hidden = false;
  setTimeout(() => $('#tpName').focus(), 30);
}
function tpClose() { $('#topicModal').hidden = true; }
$('#tpClose').onclick = tpClose;
$('#tpCancel').onclick = tpClose;
$('#topicModal').addEventListener('click', e => {
  if (e.target.id === 'topicModal') tpClose();
});
$('#tpSave').onclick = async () => {
  const name = $('#tpName').value.trim();
  if (!name) { $('#tpMsg').innerHTML = '<div class="ed-err">Give the topic a name.</div>'; return; }
  try {
    const data = await api('/api/topic', { name }, 'POST');
    tpClose();
    await loadChapters(false);
    S.topic = data.topic.name;
    renderTopicBar(); renderChapNav();
    toast(`Created “${data.topic.name}” — add its first chapter.`);
    edOpen(null, data.topic.name);
  } catch (err) {
    $('#tpMsg').innerHTML = `<div class="ed-err">${esc(err.message)}</div>`;
  }
};
$('#tpName').addEventListener('keydown', e => {
  if (e.key === 'Enter') { e.preventDefault(); $('#tpSave').click(); }
});

/* --- chapter editor ------------------------------------------------- */
const ED = { id: null, topic: null };

async function edOpen(cid, topic) {
  ED.id = cid || null;
  ED.topic = topic || S.topic || 'OSPF';
  $('#edMsg').innerHTML = '';
  $('#edTitle').textContent = cid ? 'Edit chapter' : 'New chapter';
  $('#edSave').textContent = cid ? 'Save changes' : 'Add chapter';
  // topic list: built-in OSPF is not a writable target
  const mine = [...new Set([...(S.topics || []),
                            ...S.chapters.filter(c => c.imported).map(c => c.tab)])];
  const sel = $('#edTopic');
  sel.innerHTML = mine.map(t => `<option>${esc(t)}</option>`).join('') ||
    '<option value="">Create a topic first</option>';
  if (mine.includes(ED.topic)) sel.value = ED.topic;
  $('#edName').value = '';
  $('#edBody').value = '';
  edCount();
  if (cid) {
    try {
      const src = await api('/api/chapter/' + cid + '/source');
      $('#edName').value = src.title;
      $('#edBody').value = src.markdown || '';
      sel.value = src.topic;
      ED.topic = src.topic;
      if (!src.editable) {
        $('#edBody').value = '';
        $('#edBody').disabled = true;
        $('#edMsg').innerHTML = '<div class="ed-hint">This chapter came from a PDF, so ' +
          'its text is fixed — you can still change its title.</div>';
      } else {
        $('#edBody').disabled = false;
      }
      edCount();
    } catch (err) { toast('Could not load that chapter: ' + err.message); return; }
  } else {
    $('#edBody').disabled = false;
  }
  $('#editorModal').hidden = false;
  setTimeout(() => $(cid ? '#edBody' : '#edName').focus(), 30);
}
function edClose() { $('#editorModal').hidden = true; }
function edCount() {
  const w = ($('#edBody').value.trim().match(/\S+/g) || []).length;
  $('#edCount').textContent = `${w} word${w === 1 ? '' : 's'}`;
}
$('#edBody').addEventListener('input', edCount);
$('#edClose').onclick = edClose;
$('#edCancel').onclick = edClose;
$('#editorModal').addEventListener('click', e => {
  if (e.target.id === 'editorModal') edClose();
});
$('#edSave').onclick = async () => {
  const target = $('#edTopic').value;
  const title = $('#edName').value.trim();
  const markdown = $('#edBody').value;
  if (!target) { $('#edMsg').innerHTML = '<div class="ed-err">Create a topic first.</div>'; return; }
  if (!title) { $('#edMsg').innerHTML = '<div class="ed-err">Give the chapter a title.</div>'; return; }
  if (!markdown.trim() && !ED.id) {
    $('#edMsg').innerHTML = '<div class="ed-err">A chapter needs some text to turn into notes.</div>';
    return;
  }
  const btn = $('#edSave');
  btn.disabled = true;
  try {
    const data = ED.id
      ? await api('/api/chapter/' + ED.id, { title, markdown: $('#edBody').disabled ? null : markdown }, 'PATCH')
      : await api('/api/chapter', { topic: target, title, markdown }, 'POST');
    edClose();
    await loadChapters(true);
    S.topic = data.chapter.topic;
    renderTopicBar(); renderChapNav();
    await openChapter(data.chapter.id);
    const r = data.report || {};
    // A chapter written as ## -> ### -> #### has most of its content below the
    // top level, so show both counts rather than a "4 sections" that sits oddly
    // beside 150 questions.
    const secs = `${r.sections || 0} section${r.sections === 1 ? '' : 's'}` +
      (r.headings > r.sections ? ` (${r.headings} headings)` : '');
    toast(`${ED.id ? 'Saved' : 'Added'} “${data.chapter.title}” — ` +
          `${secs}, ` +
          `${data.chapter.questions} quiz question${data.chapter.questions === 1 ? '' : 's'}, ` +
          `${data.chapter.labs} labs.`);
    ED.id = null;
  } catch (err) {
    $('#edMsg').innerHTML = `<div class="ed-err">${esc(err.message)}</div>`;
  } finally { btn.disabled = false; }
};

document.addEventListener('keydown', e => {
  if (e.key === 'Escape') {
    if (!$('#editorModal').hidden) edClose();
    if (!$('#topicModal').hidden) tpClose();
  }
  // Ctrl/Cmd+Enter saves the chapter without leaving the keyboard
  if ((e.ctrlKey || e.metaKey) && e.key === 'Enter' && !$('#editorModal').hidden) {
    e.preventDefault(); $('#edSave').click();
  }
});

window.__edOpen = edOpen;

/* ------------------------------------------------- topology zoom and pan */
  (() => {
    const wrap = $('#topoWrap');
    const svg = $('#topo');
    if (!wrap || !svg) return;
    $('#zoomIn').onclick = () => zoomBy(1.25);
    $('#zoomOut').onclick = () => zoomBy(0.8);
    $('#zoomFit').onclick = zoomFit;

    wrap.addEventListener('wheel', e => {
      // only intercept scrolling that is meant for the diagram
      if (!svg.querySelector('#topoLayer')) return;
      e.preventDefault();
      const box = svg.getBoundingClientRect();
      // map the pointer into the 900x300 viewBox
      const cx = (e.clientX - box.left) / box.width * 900;
      const cy = (e.clientY - box.top) / box.height * 300;
      zoomBy(e.deltaY < 0 ? 1.12 : 1 / 1.12, cx, cy);
    }, { passive: false });

    let drag = null;
    svg.addEventListener('pointerdown', e => {
      if (e.target.closest('.node')) return;        // clicking a router opens it
      drag = { x: e.clientX, y: e.clientY, ox: ZOOM.x, oy: ZOOM.y };
      svg.classList.add('panning');
      svg.setPointerCapture(e.pointerId);
    });
    svg.addEventListener('pointermove', e => {
      if (!drag) return;
      const box = svg.getBoundingClientRect();
      ZOOM.x = drag.ox + (e.clientX - drag.x) / box.width * 900;
      ZOOM.y = drag.oy + (e.clientY - drag.y) / box.height * 300;
      applyZoom();
    });
    const endDrag = e => {
      if (!drag) return;
      drag = null;
      svg.classList.remove('panning');
      try { svg.releasePointerCapture(e.pointerId); } catch (_) {}
    };
    svg.addEventListener('pointerup', endDrag);
    svg.addEventListener('pointercancel', endDrag);
    svg.addEventListener('dblclick', zoomFit);
  })();

  const addrToggle = $('#addrToggle');
  if (addrToggle) {
    addrToggle.checked = S.showAddr;
    addrToggle.addEventListener('change', () => {
      S.showAddr = addrToggle.checked;
      localStorage.setItem('ccnp-show-addr', S.showAddr ? '1' : '0');
      renderTopo();
    });
  }

  document.addEventListener('click', e => {
    if (e.target.closest('#term') || e.target.closest('#topoWrap')) focusInput();
  });
  document.addEventListener('keydown', e => { if (e.key === 'Escape') focusInput(); });

/* Tab completion — asks the server which tokens fit the current context. */
async function complete(input) {
  const value = input.value;
  try {
    const data = await api('/api/complete', { host: S.active, line: value });
    if (data.completion && data.completion !== value) {
      input.value = data.completion;
    } else if (data.options && data.options.length) {
      writeHTML(`<span class="boot">${esc(data.options.join('  '))}</span>\n`);
    }
  } catch (_) { /* completion is best-effort */ }
}

document.addEventListener('DOMContentLoaded', () => {
  boot().catch(err => {
    term().innerHTML = `<span class="err">Failed to reach the Flask server: ${esc(err.message)}</span>\n`;
  });
});
</script>
<!-- KC-THEME:BEGIN -->
<style id="kc-style">
/* ===================== Killercoda-style layout ===================== */
:root{
  --bg:#292824; --panel:#302e29; --panel2:#393631; --line:#47443e;
  --ink:#edece9; --dim:#a7a090; --accent:#da7f60; --good:#2fbf71;
  --term-bg:#201f1c;
  --kc-c1:40fr; --kc-c2:60fr; --kc-r1:38fr; --kc-r2:62fr; --kc-gut:6px;
}
body{background:var(--bg);height:100vh;height:100dvh}
body.kc-dragging{user-select:none;-webkit-user-select:none}

/* ---- header ---- */
header{background:#262521;border-bottom:1px solid var(--line);padding:7px 14px;gap:12px}
.labs{padding-top:7px}
.labs .chapbtn{width:auto;flex:0 0 auto;margin:0;white-space:nowrap;background:var(--panel2);
  border:1px solid var(--line);border-radius:7px;padding:6px 10px;color:var(--dim)}
.labs .chapbtn:hover{color:var(--ink);border-color:#59564e}
.labs .chapbtn.on{background:#524e47;border-color:var(--accent);color:#fff}
.labs .chapbtn>span:nth-child(2){max-width:220px;overflow:hidden;text-overflow:ellipsis}
.btn{background:var(--panel2);border:1px solid #545049;border-radius:6px}
.btn:hover{border-color:var(--accent)}
.btn.primary{background:var(--accent);border-color:var(--accent);color:#fff}
.btn.primary:hover{background:#de8e74}
.btn.ghost{background:transparent}
#gradeBtn{background:#1f9d5c;border-color:#2fbf71}
#gradeBtn:hover{background:#25b56b}

/* thin step-progress line under the header, driven by the pass conditions */
#kcProgress{display:none;height:3px;background:#34322d;flex:0 0 auto}
#kcProgress i{display:block;height:100%;width:0;
  background:linear-gradient(90deg,var(--accent),var(--good));transition:width .35s}
body.kc-lab #kcProgress{display:block}

/* ---- panes ---- */
.pane-h{background:#282723;color:var(--dim);padding:9px 14px}
#taskPane,#topoPane{background:var(--panel)}
#termPane{background:var(--term-bg)}
.term-bar{background:#272522}
.pane-foot{background:#282723}
#topoPane{overflow:hidden}
#topoWrap{min-height:80px}
#ifaceList{max-height:60px}
@media (max-height:760px){ #legend{display:none} }

/* the Brief / Deep-dive switch was hidden by .topicbar{display:none}; show it */
.topicbar.inner{display:flex;flex-wrap:wrap;padding:0;border:0;background:transparent;margin:10px 0 14px}

/* ---- dividers ---- */
.kc-gutter{display:none;background:var(--line);position:relative;z-index:5;touch-action:none}
.kc-gutter.v{cursor:col-resize}
.kc-gutter.h{cursor:row-resize}
.kc-gutter.v::after{content:"";position:absolute;top:0;bottom:0;left:-4px;right:-4px}
.kc-gutter.h::after{content:"";position:absolute;left:0;right:0;top:-4px;bottom:-4px}
.kc-gutter:hover,.kc-gutter.drag,.kc-gutter:focus-visible{background:var(--accent);outline:0}

/* ---- lab: instructions left, topology over console right ---- */
body main.lab{
  display:grid;
  grid-template-columns:minmax(0,var(--kc-c1)) var(--kc-gut) minmax(0,var(--kc-c2));
  grid-template-rows:minmax(0,var(--kc-r1)) var(--kc-gut) minmax(0,var(--kc-r2));
}
body main.lab #taskPane{grid-column:1;grid-row:1 / 4;border:0}
body main.lab #kcVGutter{grid-column:2;grid-row:1 / 4}
body main.lab #topoPane{grid-column:3;grid-row:1;border:0}
body main.lab #kcHGutter{grid-column:3;grid-row:2}
body main.lab #termPane{grid-column:3;grid-row:3}
body main.lab .kc-gutter{display:block}

/* ---- study: one readable column, centred ---- */
body main.single{display:flex;justify-content:center}
body main.single #taskPane{flex:0 1 940px;width:100%;border:0;background:transparent}
body main.single .task-body{padding:22px 28px}

/* ---- mobile tab bar ---- */
#kcTabs{display:none;flex:0 0 auto;background:#262521;border-top:1px solid var(--line);
  padding-bottom:env(safe-area-inset-bottom)}
#kcTabs button{flex:1;background:none;border:0;border-top:2px solid transparent;color:var(--dim);
  padding:9px 4px 8px;font:600 11.5px ui-sans-serif,system-ui,sans-serif;
  display:flex;flex-direction:column;align-items:center;gap:3px;cursor:pointer}
#kcTabs button .ic{font-size:16px;line-height:1}
#kcTabs button.on{color:#fff;border-top-color:var(--accent);background:#2d2b27}

@media (pointer:coarse){
  .icon-btn{width:34px;height:32px}
  .dev-tab{padding:9px 14px}
  .dmark{padding:5px 9px}
}

/* ---- tablets and phones ---- */
@media (max-width:860px){
  header{flex-wrap:wrap;padding:6px 10px;gap:8px}
  .brand small{display:none}
  .brand svg{width:24px;height:24px}
  .labs{order:3;flex:1 0 100%;padding-top:7px}
  .hdr-actions{margin-left:auto;gap:6px;flex-wrap:wrap}
  .btn{padding:7px 10px}
  .topicbar{overflow-x:auto;padding:6px 10px}
  .topicbar .topic{white-space:nowrap}

  body main.lab{display:flex;flex-direction:column}
  body main.lab .kc-gutter{display:none}
  body main.lab #taskPane,body main.lab #topoPane,body main.lab #termPane{
    grid-column:auto;grid-row:auto;flex:1 1 0;min-height:0;width:100%}
  body main.lab[data-tab="task"] #topoPane,
  body main.lab[data-tab="task"] #termPane{display:none}
  body main.lab[data-tab="term"] #taskPane,
  body main.lab[data-tab="term"] #topoPane{display:none}
  body main.lab[data-tab="topo"] #taskPane,
  body main.lab[data-tab="topo"] #termPane{display:none}
  body.kc-lab #kcTabs{display:flex}

  body main.single #taskPane{flex:1 1 auto}
  body main.single .task-body,.task-body{padding:14px}
  #term{font-size:12.5px;padding:10px 12px}
  #cmdInput{font-size:16px}
  .cmd-hint{display:none}
  .toast{bottom:72px;max-width:92vw}

  .myqlist li{grid-template-columns:1fr}
  .myqacts{grid-column:1;grid-row:auto}
  .ed-row{flex-direction:column;gap:0}
  .modal{padding:0;align-items:flex-end}
  .modal-card,.ed-card{width:100% !important;max-height:94vh;max-height:94dvh;
    border-radius:14px 14px 0 0}
}
</style>

<script id="kc-script">
(function () {
  "use strict";
  var main = document.querySelector('main');
  if (!main) return;
  var root = document.documentElement, KEY = 'kc-layout-v1';
  var L = { c: 40, r: 38 };
  try {
    var s = JSON.parse(localStorage.getItem(KEY) || 'null');
    if (s && s.c && s.r) L = s;
  } catch (e) {}
  function clamp(v, a, b) { return Math.min(b, Math.max(a, v)); }
  function apply() {
    root.style.setProperty('--kc-c1', L.c + 'fr');
    root.style.setProperty('--kc-c2', (100 - L.c) + 'fr');
    root.style.setProperty('--kc-r1', L.r + 'fr');
    root.style.setProperty('--kc-r2', (100 - L.r) + 'fr');
  }
  function save() { try { localStorage.setItem(KEY, JSON.stringify(L)); } catch (e) {} }
  apply();

  /* ---- draggable dividers ---- */
  function mk(id, cls, label) {
    var g = document.createElement('div');
    g.id = id; g.className = 'kc-gutter ' + cls;
    g.setAttribute('role', 'separator');
    g.setAttribute('aria-orientation', cls === 'v' ? 'vertical' : 'horizontal');
    g.setAttribute('aria-label', label);
    g.tabIndex = 0;
    main.appendChild(g);
    return g;
  }
  function wireGutter(g, axis) {
    g.addEventListener('pointerdown', function (e) {
      e.preventDefault();
      try { g.setPointerCapture(e.pointerId); } catch (x) {}
      g.classList.add('drag');
      document.body.classList.add('kc-dragging');
      var r = main.getBoundingClientRect();
      function mv(ev) {
        if (axis === 'x') L.c = clamp((ev.clientX - r.left) / r.width * 100, 20, 70);
        else L.r = clamp((ev.clientY - r.top) / r.height * 100, 15, 70);
        apply();
      }
      function up(ev) {
        g.removeEventListener('pointermove', mv);
        g.removeEventListener('pointerup', up);
        g.removeEventListener('pointercancel', up);
        g.classList.remove('drag');
        document.body.classList.remove('kc-dragging');
        try { g.releasePointerCapture(ev.pointerId); } catch (x) {}
        save();
      }
      g.addEventListener('pointermove', mv);
      g.addEventListener('pointerup', up);
      g.addEventListener('pointercancel', up);
    });
    g.addEventListener('dblclick', function () {
      if (axis === 'x') L.c = 40; else L.r = 38;
      apply(); save();
    });
    g.addEventListener('keydown', function (e) {
      var d = (e.key === 'ArrowLeft' || e.key === 'ArrowUp') ? -2
            : (e.key === 'ArrowRight' || e.key === 'ArrowDown') ? 2 : 0;
      if (!d) return;
      e.preventDefault();
      if (axis === 'x') L.c = clamp(L.c + d, 20, 70);
      else L.r = clamp(L.r + d, 15, 70);
      apply(); save();
    });
  }
  wireGutter(mk('kcVGutter', 'v', 'Resize the instructions panel'), 'x');
  wireGutter(mk('kcHGutter', 'h', 'Resize the topology panel'), 'y');

  /* ---- mobile tab bar ---- */
  var tabs = document.createElement('nav');
  tabs.id = 'kcTabs';
  tabs.setAttribute('aria-label', 'Lab panels');
  tabs.innerHTML =
    '<button data-tab="task" class="on"><span class="ic">📖</span>Instructions</button>' +
    '<button data-tab="term"><span class="ic">⌨️</span>Terminal</button>' +
    '<button data-tab="topo"><span class="ic">🕸️</span>Topology</button>';
  main.insertAdjacentElement('afterend', tabs);
  function setTab(t) {
    main.setAttribute('data-tab', t);
    var bs = tabs.querySelectorAll('button');
    for (var i = 0; i < bs.length; i++) bs[i].classList.toggle('on', bs[i].getAttribute('data-tab') === t);
  }
  tabs.addEventListener('click', function (e) {
    var b = e.target.closest('button[data-tab]');
    if (b) setTab(b.getAttribute('data-tab'));
  });
  setTab('task');

  /* tapping a router on the phone jumps to its console */
  var tw = document.getElementById('topoWrap');
  if (tw) tw.addEventListener('click', function (e) {
    if (e.target.closest('.node') && window.matchMedia('(max-width:860px)').matches) setTab('term');
  });

  /* ---- follow the app's own lab / study switch ---- */
  var wasLab = false;
  function sync() {
    var lab = main.classList.contains('lab');
    document.body.classList.toggle('kc-lab', lab);
    if (lab && !wasLab) setTab('task');
    wasLab = lab;
  }
  new MutationObserver(sync).observe(main, { attributes: true, attributeFilter: ['class'] });
  sync();

  /* ---- progress line under the header ---- */
  var hdr = document.querySelector('header');
  var bar = document.createElement('div');
  bar.id = 'kcProgress';
  bar.innerHTML = '<i></i>';
  if (hdr) hdr.insertAdjacentElement('afterend', bar);
  function prog() {
    var all = document.querySelectorAll('#taskBody .check').length;
    var ok = document.querySelectorAll('#taskBody .check.pass').length;
    bar.firstChild.style.width = (all ? ok / all * 100 : 0) + '%';
  }
  var tb = document.getElementById('taskBody');
  if (tb) new MutationObserver(prog).observe(tb, { childList: true, subtree: true });

  /* "Reset lab" calls loadLab(), which the page never defines. Provide it. */
  if (typeof window.loadLab === 'undefined') {
    window.loadLab = async function (id) {
      try {
        if (S.labTemplate) await generateLab(S.labTemplate);
        else await loadFixedLab(id);
      } catch (err) { toast('Could not reset the lab: ' + err.message); }
    };
  }
})();
</script>
<style id="kc-quizfix">
/* quiz text must wrap fully on every screen width: no clipping, no "..." */
#taskBody .qcard,#quizArea .qcard{min-width:0;max-width:100%;overflow:visible}
.qcard .qt,.qcard .qt *,.opt,.opt>span,.opt>span:last-child{
  white-space:normal!important;overflow:visible!important;text-overflow:clip!important;
  -webkit-line-clamp:unset!important;display:revert-layer;max-height:none!important;
  overflow-wrap:anywhere;word-break:normal;min-width:0}
.qcard .qt{display:block}
.opt{display:flex;min-width:0}
.opt>span:last-child{flex:1 1 auto}
.opt .ltr{flex:0 0 14px}
.opt input{flex:0 0 auto}
@media(max-width:860px){.qcard{padding:12px}.qcard .qt{font-size:14px}.opt{font-size:13.5px}}
</style>
<style id="kc-claude">
/* ============ Claude-style look: warm dark palette, serif reading text ============ */
:root{
  --bg:#262624; --panel:#2b2a28; --panel2:#33322f; --line:#3d3c38;
  --ink:#f0eee6; --dim:#a39f94; --accent:#d97757; --accent-2:#e8896a;
  --good:#7fbf8e; --bad:#e5766c; --term-bg:#1c1b19; --term-ink:#cfe3c8;
  --sans:"Inter","Styrene B",ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;
  --serif:"Source Serif 4","Tiempos Text","Iowan Old Style","Palatino Linotype",Georgia,serif;
}
body{background:var(--bg)!important;font-family:var(--sans);-webkit-font-smoothing:antialiased}
header{background:#1f1e1d!important}
.pane-h,.pane-foot,.term-bar{background:#222120!important}
#taskPane,#topoPane{background:var(--panel)!important}
#termPane{background:var(--term-bg)!important}
.btn.primary,.btn.primary:hover{background:var(--accent)!important;border-color:var(--accent)!important;color:#fff}
.btn.primary:hover{background:var(--accent-2)!important}
.btn{font-family:var(--sans)}
.labs .chapbtn.on{background:#4a2f25!important;border-color:var(--accent)!important}
::selection{background:#d9775755}
/* serif for reading text, sans stays for controls and labels */
.brand b,.brand strong{font-family:var(--serif);font-weight:600;letter-spacing:.1px}
.lab-title,#taskBody h3{font-family:var(--serif);font-weight:500;font-size:22px;letter-spacing:-.1px}
#taskBody .brief,#taskBody .summary p,#taskBody .dbody p,#taskBody .qt,
#taskBody .tasks li,#taskBody .detail li,#taskBody .opt>span:last-child{font-family:var(--serif)}
#taskBody .brief,#taskBody .dbody p{font-size:15px;line-height:1.65;color:#d9d6cc}
#taskBody .qt{font-size:16px;line-height:1.55}
#taskBody .opt{font-size:15px}
h4.sec,.pane-h{font-family:var(--sans)}

/* ============ study view: use the whole width, not a centred column ============ */
body main.single{display:flex;justify-content:stretch}
body main.single #taskPane{flex:1 1 auto!important;width:100%;max-width:none!important}
body main.single .task-body{padding:22px clamp(16px,3vw,44px)}
@media(min-width:1500px){
  body main.single #taskBody .summary,body main.single #taskBody #deepLayer{columns:1}
}

/* ============ My labs section ============ */
#myLabHead{display:flex;align-items:center;gap:8px;cursor:pointer;user-select:none}
#myLabHead .chev{display:inline-block;transition:transform .15s;font-size:10px}
#myLabHead.closed .chev{transform:rotate(-90deg)}
#myLabHead .cnt{font-weight:500;letter-spacing:0;text-transform:none;color:var(--dim);
  background:var(--panel2);border:1px solid var(--line);border-radius:999px;padding:1px 8px;font-size:11px}
#myLabBody.hidden{display:none}
#myLabArea .mylab-row{display:flex;align-items:center;gap:10px;padding:8px 10px;margin-bottom:6px;
  background:var(--panel2);border:1px solid var(--line);border-radius:8px}
#myLabArea .mylab-row .t{flex:1;min-width:0;font-family:var(--serif);font-size:14.5px;line-height:1.4;
  overflow-wrap:anywhere}
#myLabArea .mylab-list{max-height:340px;overflow:auto;margin-bottom:10px;padding-right:2px}
#myLabArea .fld{display:block;margin:10px 0;font-size:11px;letter-spacing:.7px;text-transform:uppercase;
  color:var(--dim)}
#myLabArea textarea{display:block;width:100%;margin-top:6px;min-height:150px;resize:vertical;
  background:#1f1e1d;color:var(--ink);border:1px solid var(--line);border-radius:8px;padding:10px 12px;
  font-family:var(--mono);font-size:12.5px;line-height:1.5;text-transform:none;letter-spacing:0}
#myLabArea textarea:focus{outline:none;border-color:var(--accent)}
#myLabArea .myqbar{display:flex;align-items:center;gap:10px;flex-wrap:wrap}
#myLabArea details.myqhelp{margin:8px 0}
#myLabArea details.myqhelp summary{cursor:pointer;color:var(--dim);font-size:12.5px}
#myLabArea .myqfmt{white-space:pre-wrap;overflow-wrap:anywhere}
@media(max-width:860px){
  body main.single .task-body{padding:14px}
  #myLabArea .mylab-row{flex-wrap:wrap}
}
/* ============ bigger text: the base sizes were tuned for a small laptop ============ */
:root{--kc-zoom:1.3}
@media(max-width:1500px){:root{--kc-zoom:1.2}}
@media(max-width:1100px){:root{--kc-zoom:1.12}}
@media(max-width:860px){:root{--kc-zoom:1.08}}
body main.single .task-body{zoom:var(--kc-zoom)}
header,.topicbar:not(.inner){zoom:calc(1 + (var(--kc-zoom) - 1) * .6)}
body main.single .pane-h{zoom:calc(1 + (var(--kc-zoom) - 1) * .6)}
/* long lines are hard to read on a wide screen: cap prose, let cards stay full width */
#taskBody .brief,#taskBody .dbody p,#taskBody .summary p{max-width:100ch}
</style>
<!-- KC-THEME:END -->
</body>
</html>
__KC_EOF_7f3a91__
write_file 'engine/__init__.py' <<'__KC_EOF_7f3a91__'
"""CCNP NetSim engine — mock IOS command interpreter + ENARSI lab graders."""
from . import cli, labs, model, net, render  # noqa: F401

# model
from .model import (  # noqa: F401
    advertised_prefixes, bgp_routes, bgp_session_up,
    can_reach, connected_routes, eigrp_neighbors, eigrp_routes,
    init_lab, learnt_routes, lookup_route, new_device, ospf_neighbors,
    ospf_routes, rid_of, routing_table, static_routes,
    by_name, norm_if, abbrev_if, canon_if,
)
# cli
from .cli import full_prompt, new_session, run_command  # noqa: F401
# render
from .render import render_running  # noqa: F401
# labs
from .labs import LABS, public_lab  # noqa: F401

__all__ = [
    "by_name", "can_reach", "routing_table", "ospf_neighbors",
    "eigrp_neighbors", "bgp_session_up", "ospf_routes", "eigrp_routes",
    "bgp_routes", "render_running", "LABS", "build_lab", "public_lab",
    "run_command", "new_session", "full_prompt", "init_lab",
]
__KC_EOF_7f3a91__
write_file 'engine/net.py' <<'__KC_EOF_7f3a91__'
"""IPv4 helpers — 32-bit math mirroring the original JS engine semantics."""
from __future__ import annotations

MASK32 = 0xFFFFFFFF


def ip_to_int(ip: str) -> int:
    p = [int(x) for x in str(ip).strip().split('.')]
    return ((p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3]) & MASK32


def int_to_ip(n: int) -> str:
    n &= MASK32
    return f"{(n >> 24) & 255}.{(n >> 16) & 255}.{(n >> 8) & 255}.{n & 255}"


def to_int(x) -> int:
    return (x & MASK32) if isinstance(x, int) else ip_to_int(x)


def is_valid_ip(ip: str) -> bool:
    parts = str(ip).strip().split('.')
    return len(parts) == 4 and all(p.isdigit() and int(p) <= 255 for p in parts)


def mask_to_prefix(mask: str) -> int:
    """Return prefix length for a contiguous subnet mask, else -1."""
    if not is_valid_ip(mask):
        return -1
    bits = 0
    seen_zero = False
    for octet in [int(o) for o in str(mask).strip().split('.')]:
        for bit in (128, 64, 32, 16, 8, 4, 2, 1):
            if octet & bit:
                if seen_zero:
                    return -1
                bits += 1
            else:
                seen_zero = True
    return bits


def wild_to_prefix(mask: str) -> int:
    """Prefix length for a network-statement wildcard mask.

    Wildcard semantics must win over subnet-mask semantics, because the two only
    disagree on the all-zeros and all-ones masks — and `network 1.1.1.1
    0.0.0.0 area 0` (advertise one host) is by far the more common case. Reading
    0.0.0.0 as a /0 subnet mask silently turned every host statement into a
    default route.

    A subnet mask is still accepted as a fallback, so `network 10.0.0.0
    255.255.255.0 area 0` keeps working.
    """
    if not is_valid_ip(mask):
        return -1
    as_wildcard = mask_to_prefix(int_to_ip((~ip_to_int(mask)) & MASK32))
    if as_wildcard >= 0:
        return as_wildcard
    return mask_to_prefix(mask)


def prefix_to_mask(pref: int) -> str:
    n = 0 if pref == 0 else ((MASK32 << (32 - pref)) & MASK32)
    return int_to_ip(n)


def pref_to_wild(pref: int) -> str:
    host = MASK32 if pref == 0 else ((1 << (32 - pref)) - 1)
    return int_to_ip(host)


def net_of(ip, pref: int) -> int:
    n = 0 if pref == 0 else ((MASK32 << (32 - pref)) & MASK32)
    return (to_int(ip) & n) & MASK32


def net_addr(ip: str, pref: int) -> str:
    return int_to_ip(net_of(ip, pref))


def in_subnet(ip: str, subnet: str, pref: int) -> bool:
    return net_of(ip_to_int(ip), pref) == net_of(ip_to_int(subnet), pref)


def infer_prefix(ip: str) -> int:
    first = int(str(ip).split('.')[0])
    if first < 128:
        return 8
    if first < 192:
        return 16
    return 24


def parse_ip(ip: str):
    """Classful parse: returns (ip, pref) or None."""
    if not is_valid_ip(ip):
        return None
    return ip, infer_prefix(ip)


def parse_ip_mask(args: list[str]):
    """Accept ``a.b.c.d m.m.m.m`` or ``a.b.c.d/len``."""
    if len(args) == 1 and '/' in args[0]:
        ip, _, p = args[0].partition('/')
        try:
            pref = int(p)
        except ValueError:
            return None
        if not is_valid_ip(ip) or not 0 <= pref <= 32:
            return None
        return ip, pref, prefix_to_mask(pref)
    if len(args) >= 2 and is_valid_ip(args[0]) and is_valid_ip(args[1]):
        pref = mask_to_prefix(args[1])
        if pref < 0:
            return None
        return args[0], pref, args[1]
    return None


def is_summary(ip: str, pref: int) -> bool:
    return pref < infer_prefix(ip)
__KC_EOF_7f3a91__
write_file 'engine/model.py' <<'__KC_EOF_7f3a91__'
"""Device model + protocol simulation (adjacency -> reachability -> routes)."""
from __future__ import annotations

import copy
from typing import Any

from .net import (
    in_subnet, int_to_ip, ip_to_int, is_valid_ip, mask_to_prefix,
    net_addr, net_of, prefix_to_mask, infer_prefix,
)

# ---------------------------------------------------------------- interfaces
IF_ABBREV = [
    ("gigabitethernet", "GigabitEthernet"), ("gigabit", "GigabitEthernet"),
    ("gi", "GigabitEthernet"), ("g", "GigabitEthernet"),
    ("fstethernet", "FastEthernet"), ("fastethernet", "FastEthernet"),
    ("fa", "FastEthernet"), ("f", "FastEthernet"),
    ("ethernet", "Ethernet"), ("et", "Ethernet"), ("e", "Ethernet"),
    ("loopback", "Loopback"), ("lo", "Loopback"), ("l", "Loopback"),
    ("serial", "Serial"), ("se", "Serial"), ("s", "Serial"),
    ("vlan", "VLAN"), ("vl", "VLAN"),
    ("tunnel", "Tunnel"), ("tu", "Tunnel"), ("tun", "Tunnel"),
]


def canon_if(token: str):
    """Expand an abbreviated interface name to its canonical form."""
    low = str(token).lower()
    for prefix, base in IF_ABBREV:
        if not low.startswith(prefix):
            continue
        rest = token[len(prefix):]
        if base in ("Loopback", "VLAN", "Tunnel"):
            if rest.isdigit():
                return base + rest
            continue
        if rest.startswith(("0", "1", "2", "3", "4", "5", "6", "7", "8", "9")):
            return base + rest
    return None


def norm_if(dev: dict, name: str) -> str:
    want = canon_if(name) or name
    for known in dev["intf"]:
        if known.lower() == want.lower():
            return known
    return want


def abbrev_if(name: str) -> str:
    if "GigabitEthernet" in name:
        return "Gi" + name.replace("GigabitEthernet", "")
    if "FastEthernet" in name:
        return "Fa" + name.replace("FastEthernet", "")
    return name


# ------------------------------------------------------------------- devices
def new_device(spec: dict) -> dict:
    dev = {
        "hostname": spec["hostname"],
        "_id": spec["hostname"],          # stable identity for session lookup
        "role": spec.get("role", "router"),
        "x": spec.get("x", 0), "y": spec.get("y", 0),
        "intf": {}, "hosts": [], "ospf": None, "eigrp": None, "bgp": None,
        "statics": [], "vlans": [], "vlanPorts": {}, "dhcp": None,
        "aclStandard": [], "aclExtended": [],
        "lineVty": {"transport": "telnet", "password": None},
        "users": [], "ntpServer": None, "svcPwd": False, "banner": None,
    }
    for name, cfg in (spec.get("intf") or {}).items():
        kind = ("loopback" if name.startswith("Lo")
                else "mgmt" if name.startswith("e")
                else "physical")
        entry = {
            "ip": None, "mask": None, "pref": None,
            "adminUp": not cfg.get("shut", False),
            "desc": cfg.get("desc"),
            "kind": kind,
            "mtu": cfg.get("mtu", 1500),
        }
        if cfg.get("ip"):
            ip = cfg["ip"]
            if "/" in ip:
                addr, _, p = ip.partition("/")
                entry.update(ip=addr, pref=int(p), mask=prefix_to_mask(int(p)))
            else:
                entry.update(ip=ip, pref=infer_prefix(ip), mask=prefix_to_mask(infer_prefix(ip)))
        for key in ("ospfIf", "ospfIfArea", "ospfCost", "ospfHello", "ospfPrio",
                    "ospfNet", "ospfPassive", "mtuIgnore", "summary", "helper",
                    "aclIn", "aclOut"):
            if key in cfg:
                entry[key] = cfg[key]
        dev["intf"][name] = entry

    # seed any pre-existing config
    if spec.get("ospf"):
        dev["ospf"] = normalize_ospf(copy.deepcopy(spec["ospf"]))
    if spec.get("eigrp"):
        dev["eigrp"] = normalize_eigrp(copy.deepcopy(spec["eigrp"]))
    if spec.get("bgp"):
        dev["bgp"] = copy.deepcopy(spec["bgp"])
    for key in ("statics", "vlans", "vlanPorts", "dhcp", "hosts", "users"):
        if spec.get(key):
            dev[key] = copy.deepcopy(spec[key])
    if spec.get("lineVty"):
        dev["lineVty"].update(spec["lineVty"])
    if spec.get("acls"):
        dev["aclStandard"] = copy.deepcopy(spec["acls"].get("standard", []))
        dev["aclExtended"] = copy.deepcopy(spec["acls"].get("extended", []))
    return dev


OSPF_DEFAULTS = {
    "pid": 1, "area": 0, "routers": [], "rid": None, "passive": [],
    "defaultOriginate": False, "distance": 110, "enabled": [], "autoCost": 100,
}
EIGRP_DEFAULTS = {"as": 1, "networks": [], "rid": None, "passive": [], "variance": 1}


def normalize_ospf(raw: dict | None) -> dict:
    """Fill in every key the handlers expect (preconfigs are often partial)."""
    out = dict(OSPF_DEFAULTS)
    out.update(raw or {})
    out["enabled"] = list(out.get("enabled") or [])
    out["passive"] = list(out.get("passive") or [])
    out["routers"] = list(out.get("routers") or [])
    return out


def normalize_eigrp(raw: dict | None) -> dict:
    out = dict(EIGRP_DEFAULTS)
    out.update(raw or {})
    out["networks"] = list(out.get("networks") or [])
    out["passive"] = list(out.get("passive") or [])
    return out


def init_lab(lab: dict) -> dict:
    topo = {"devices": [new_device(d) for d in lab["devices"]]}
    pre = lab.get("preconfig")
    if pre:
        pre(topo["devices"])
    return topo


def by_name(topo: dict, host: str):
    """Resolve a device by its original OR current hostname (IOS sessions
    survive a `hostname` change, so the console must keep working)."""
    for d in topo["devices"]:
        if d.get("hostname") == host or d.get("_id") == host:
            return d
    return None


# --------------------------------------------------------------- addressing
def up_ifs(dev: dict) -> list[dict]:
    out = []
    for name, c in dev["intf"].items():
        if c.get("ip") and c.get("adminUp") and not name.startswith(("Lo", "vlan", "Vlan")):
            out.append({"name": name, "ip": c["ip"], "pref": c["pref"], "mask": c["mask"]})
    return out


def all_addressed(dev: dict) -> list[dict]:
    out = []
    for name, c in dev["intf"].items():
        if c.get("ip") and not name.startswith("e"):
            out.append({"name": name, "ip": c["ip"], "pref": c["pref"]})
    for h in dev.get("hosts") or []:
        ip, _, p = h.partition("/")
        out.append({"name": "host", "ip": ip, "pref": int(p) if p else 32})
    return out


def find_neighbor(topo: dict, dev: dict, subnet_ip: str, pref: int):
    """Who sits on-link with dev for this subnet?"""
    for other in topo["devices"]:
        if other["hostname"] == dev["hostname"]:
            continue
        for n, c in other["intf"].items():
            if c.get("ip") and not n.startswith(("Lo", "vlan", "Vlan")):
                if in_subnet(c["ip"], subnet_ip, pref):
                    return {"dev": other, "ifname": n, "ip": c["ip"]}
        for h in other.get("hosts") or []:
            ip, _, p = h.partition("/")
            if int(p or 32) == pref and in_subnet(ip, subnet_ip, pref):
                return {"dev": other, "ifname": "host", "ip": ip}
    return None


def iface_cost(c: dict) -> int:
    """OSPF cost of an interface: explicit `ip ospf cost`, else
    reference-bandwidth / bandwidth with a 100 Mbps default reference."""
    if c.get("ospfCost"):
        return int(c["ospfCost"])
    bw = int(c.get("bw") or c.get("bandwidth") or 100_000)   # kbps
    return max(1, int(100_000 / bw)) if bw else 1


# ------------------------------------------------------------------ router-id
def rid_of(dev: dict):
    if dev.get("ospf") and dev["ospf"].get("rid"):
        return dev["ospf"]["rid"]
    loops = [(n, c) for n, c in dev["intf"].items() if c.get("ip") and n.startswith("Lo")]
    if loops:
        loops.sort(key=lambda kv: kv[0])
        return loops[0][1]["ip"]
    phys = up_ifs(dev)
    if phys:
        phys.sort(key=lambda i: ip_to_int(i["ip"]))
        return phys[0]["ip"]
    return None


# ---------------------------------------------------------------------- OSPF
def iface_area(dev: dict, name: str):
    """OSPF area this interface belongs to, or None."""
    c = dev["intf"].get(name)
    if not c or not c.get("ip") or not dev.get("ospf"):
        return None
    if name.startswith("e") and c.get("kind") == "mgmt":
        return None
    # A network statement is the authoritative source when present: it is what
    # `show running-config` shows and what the exam asks you to change.
    best = None
    for r in dev["ospf"]["routers"]:
        if in_subnet(c["ip"], r["net"], r["pref"]):
            if best is None or r["pref"] > best["pref"]:
                best = r
    if best is not None:
        return best["area"]
    if c.get("ospfIfArea") is not None:
        return c["ospfIfArea"]
    if c.get("ospfIf") and name.startswith("Lo"):
        return dev["ospf"].get("area", 0)
    if name in (dev["ospf"].get("enabled") or []):
        return dev["ospf"].get("area", 0)
    return None


def ospf_rid_conflict(topo: dict) -> bool:
    seen = set()
    for d in topo["devices"]:
        if not d.get("ospf"):
            continue
        rid = rid_of(d)
        if not rid:
            continue
        if rid in seen:
            return True
        seen.add(rid)
    return False


def ospf_adj(topo: dict, dev: dict, pid=None) -> list[dict]:
    if not dev.get("ospf"):
        return []
    if pid is not None and int(pid) != dev["ospf"]["pid"]:
        return []
    o = dev["ospf"]
    out = []
    rid_conflict = ospf_rid_conflict(topo)

    for name, c in dev["intf"].items():
        if not c.get("ip") or not c.get("adminUp"):
            continue
        if name.startswith(("Lo", "vlan", "Vlan")):
            continue
        my_area = iface_area(dev, name)
        if my_area is None:
            continue
        passive = name in (o.get("passive") or []) or c.get("ospfPassive")
        nbr = find_neighbor(topo, dev, c["ip"], c["pref"])
        if not nbr:
            continue
        nd = nbr["dev"]
        n_if = nd["intf"].get(nbr["ifname"])
        n_area = iface_area(nd, nbr["ifname"]) if n_if else None

        rec = {
            "name": name, "myIp": c["ip"], "myPref": c["pref"],
            "nbrDev": nd, "nbrIf": nbr["ifname"],
            "nbrIp": nbr["ip"] if nbr["ifname"] == "host" else (n_if or {}).get("ip"),
            "nbrRid": rid_of(nd), "state": "FULL", "reason": None,
            "passive": passive, "area": my_area, "nArea": n_area,
        }

        if not nd.get("ospf") or n_area is None:
            rec.update(state="DOWN", reason="NO_OSPF")
        elif passive:
            rec.update(state="DOWN", reason="PASSIVE")
        elif nbr["ifname"] in (nd["ospf"].get("passive") or []) or (n_if or {}).get("ospfPassive"):
            rec.update(state="DOWN", reason="PASSIVE")
        elif int(my_area) != int(n_area):
            rec.update(state="DOWN", reason="AREA")
        elif ((c.get("mtu") or 1500) != (n_if.get("mtu") if n_if else 1500)
              and not c.get("mtuIgnore") and not (n_if or {}).get("mtuIgnore")):
            rec.update(state="DOWN", reason="MTU")
        elif rid_conflict or not rid_of(dev) or not rid_of(nd):
            rec.update(state="DOWN", reason="RID")
        elif c["ip"] == rec["nbrIp"]:
            rec.update(state="DOWN", reason="DUP_IP")
        elif c.get("ospfHello") and (n_if or {}).get("ospfHello") and c["ospfHello"] != n_if["ospfHello"]:
            rec.update(state="DOWN", reason="HELLO")
        out.append(rec)
    return out


def _ospf_prio(c: dict) -> int:
    return int(c.get("ospfPrio", 1) or 0)


def _is_p2p(c: dict) -> bool:
    return c.get("ospfNet") == "point-to-point"


def ospf_dr(topo: dict, dev: dict, ifname: str):
    """Who is DR/BDR on this broadcast segment?

    Election rules (Ch21): highest `ip ospf priority` wins (default 1, 0 = never),
    ties broken by highest router-id. Not preemptive — this simulator recomputes
    on demand, which matches what a student sees after a reload.
    """
    c = dev["intf"].get(ifname)
    if not c or not c.get("ip"):
        return None
    if _is_p2p(c):
        return None                       # point-to-point elects nobody
    area = iface_area(dev, ifname)
    if area is None:
        return None

    candidates = [{"rid": rid_of(dev), "prio": _ospf_prio(c),
                   "host": dev["hostname"], "ip": c["ip"]}]
    for other in topo["devices"]:
        if other["hostname"] == dev["hostname"]:
            continue
        for n, oc in other["intf"].items():
            if not oc.get("ip") or n.startswith(("Lo", "vlan", "Vlan")):
                continue
            if not in_subnet(oc["ip"], c["ip"], c["pref"]):
                continue
            if iface_area(other, n) != area:
                continue
            if (other.get("ospf") or {}) and n in (other["ospf"].get("passive") or []):
                continue
            candidates.append({"rid": rid_of(other), "prio": _ospf_prio(oc),
                               "host": other["hostname"], "ip": oc["ip"]})

    # priority 0 never becomes DR or BDR
    pool = [x for x in candidates if x["prio"] > 0 and x["rid"]]
    pool.sort(key=lambda x: (x["prio"], x["rid"]), reverse=True)
    dr = pool[0]["host"] if pool else None
    bdr = pool[1]["host"] if len(pool) > 1 else None
    return {"dr": dr, "bdr": bdr}


def ospf_role(topo: dict, dev: dict, ifname: str) -> str:
    """DR / BDR / DROTHER, or '-' on a point-to-point link."""
    c = dev["intf"].get(ifname) or {}
    if _is_p2p(c):
        return "-"
    d = ospf_dr(topo, dev, ifname)
    if not d:
        return "DROTHER"
    if d["dr"] == dev["hostname"]:
        return "DR"
    if d["bdr"] == dev["hostname"]:
        return "BDR"
    return "DROTHER"


def ospf_neighbors(topo: dict, dev: dict, pid=None) -> list[dict]:
    rows = []
    for a in ospf_adj(topo, dev, pid):
        full = a["state"] == "FULL"
        rows.append({
            "iface": a["name"],
            "myIp": a["myIp"],
            "nbrIp": a["nbrIp"] or "0.0.0.0",
            "nbrRid": a["nbrRid"] or "0.0.0.0",
            "state": a["state"],
            "reason": a["reason"],
            "dead": "00:00:3" + ("5" if full else "9"),
            "role": ospf_role(topo, a["nbrDev"], a["nbrIf"])
                    if a["nbrIf"] != "host" else "-",
            "prio": _ospf_prio((a["nbrDev"]["intf"].get(a["nbrIf"]) or {})),
            "nbrHost": a["nbrDev"]["hostname"],
        })
    return rows


# --------------------------------------------------------------------- EIGRP
def eigrp_adj(topo: dict, dev: dict, asn=None) -> list[dict]:
    e = dev.get("eigrp")
    if not e:
        return []
    if asn is not None and e["as"] != int(asn):
        return []
    out = []
    for name, c in dev["intf"].items():
        if not c.get("ip") or not c.get("adminUp") or name.startswith(("Lo", "vlan", "Vlan")):
            continue
        if not any(in_subnet(c["ip"], n["net"], n["pref"]) for n in e["networks"]):
            continue
        if name in (e.get("passive") or []):
            continue
        nbr = find_neighbor(topo, dev, c["ip"], c["pref"])
        if not nbr:
            continue
        nd = nbr["dev"]
        if not nd.get("eigrp") or nd["eigrp"]["as"] != e["as"]:
            continue
        n_if = nd["intf"].get(nbr["ifname"])
        if not n_if:
            continue
        if not any(in_subnet(n_if["ip"], n["net"], n["pref"]) for n in nd["eigrp"]["networks"]):
            continue
        if nbr["ifname"] in (nd["eigrp"].get("passive") or []):
            continue
        if (n_if.get("mtu") or 1500) != (c.get("mtu") or 1500):
            continue
        out.append({
            "iface": name, "nbrIp": n_if["ip"], "nbrRid": rid_of(nd),
            "nbrDev": nd, "hold": " 14", "uptime": " 00:04:31",
            "srtt": "   3", "rto": " 200", "q": "0", "seq": "42",
        })
    return out


def eigrp_neighbors(topo: dict, dev: dict, asn=None) -> list[dict]:
    return eigrp_adj(topo, dev, asn)


# ----------------------------------------------------------------------- BGP
def bgp_session_up(topo: dict, dev: dict, neighbor: dict):
    """Return {peer, remoteAs, viaIp} when the configured session is established."""
    if not dev.get("bgp"):
        return None
    for nd in topo["devices"]:
        if nd is dev or not nd.get("bgp"):
            continue
        addrs = [i["ip"] for i in up_ifs(nd)] + [a["ip"] for a in all_addressed(nd)]
        if nd["bgp"].get("routerId"):
            addrs.append(nd["bgp"]["routerId"])
        if neighbor["ip"] not in addrs:
            continue
        connected = any(
            (find_neighbor(topo, dev, i["ip"], i["pref"]) or {}).get("dev") is nd
            for i in up_ifs(dev)
        )
        if not connected:
            continue
        my_addrs = [i["ip"] for i in up_ifs(dev)] + [a["ip"] for a in all_addressed(dev)]
        if dev["bgp"].get("routerId"):
            my_addrs.append(dev["bgp"]["routerId"])
        reverse = any(rn["ip"] in my_addrs for rn in nd["bgp"]["neighbors"])
        if not reverse:
            continue
        if int(nd["bgp"]["as"]) != int(neighbor["remoteAs"]):
            continue
        return {"peer": nd, "remoteAs": int(neighbor["remoteAs"]), "viaIp": neighbor["ip"]}
    return None


# ------------------------------------------------------- advertised prefixes
def advertised_prefixes(dev: dict, proto: str) -> list[dict]:
    out, seen = [], set()

    def push(ip, pref, **extra):
        key = f"{ip}/{pref}"
        if key in seen:
            return
        seen.add(key)
        out.append({"ip": ip, "pref": pref, **extra})

    if proto == "ospf" and dev.get("ospf"):
        for name, c in dev["intf"].items():
            if not c.get("ip") or not c.get("adminUp"):
                continue
            if name.startswith("e") and c.get("kind") == "mgmt":
                continue
            matched = any(in_subnet(c["ip"], r["net"], r["pref"]) for r in dev["ospf"]["routers"])
            enabled = (matched or name in (dev["ospf"].get("enabled") or [])
                       or c.get("ospfIf") or c.get("ospfIfArea") is not None)
            if not enabled:
                continue
            if name.startswith("Lo"):
                push(c["ip"], 32, loop=True)
            else:
                push(net_addr(c["ip"], c["pref"]), c["pref"])
        if dev["ospf"].get("defaultOriginate"):
            push("0.0.0.0", 0)

    if proto == "eigrp" and dev.get("eigrp"):
        for name, c in dev["intf"].items():
            if not c.get("ip") or not c.get("adminUp"):
                continue
            if not any(in_subnet(c["ip"], n["net"], n["pref"]) for n in dev["eigrp"]["networks"]):
                continue
            if name.startswith("Lo"):
                push(c["ip"], 32, loop=True)
            else:
                push(net_addr(c["ip"], c["pref"]), c["pref"])

    if proto == "bgp" and dev.get("bgp"):
        for n in dev["bgp"]["networks"]:
            push(net_addr(n["net"], n["pref"]), n["pref"])

    return out


# ------------------------------------------------------------- route learning
def connected_routes(dev: dict) -> list[dict]:
    out = []
    for name, c in dev["intf"].items():
        if not c.get("ip") or not c.get("adminUp"):
            continue
        if name.startswith("e") and c.get("kind") == "mgmt":
            continue
        if name.startswith("Lo"):
            out.append({"code": "C", "net": c["ip"], "pref": c["pref"], "source": "connected",
                        "iface": name, "ad": "0", "metric": "0", "viaNh": None})
            continue
        out.append({"code": "C", "net": net_addr(c["ip"], c["pref"]), "pref": c["pref"],
                    "source": "connected", "iface": name, "ad": "0", "metric": "0", "viaNh": None})
    return out


def static_routes(dev: dict) -> list[dict]:
    out = []
    for s in dev.get("statics") or []:
        out.append({
            "code": "S*" if s["pref"] == 0 else "S",
            "net": s["net"], "pref": s["pref"], "source": "static",
            "iface": s.get("iface"), "viaNh": s.get("nh"),
            "ad": str(s.get("ad", 1)), "metric": "0",
        })
    return out


def reach_graph(topo: dict, proto: str, arg) -> dict[str, set]:
    adj: dict[str, set] = {}

    def add(a, b):
        adj.setdefault(a, set()).add(b)
        adj.setdefault(b, set()).add(a)

    for d in topo["devices"]:
        if proto == "ospf" and d.get("ospf"):
            for a in ospf_adj(topo, d, arg):
                if a["state"] == "FULL":
                    add(d["hostname"], a["nbrDev"]["hostname"])
        elif proto == "eigrp" and d.get("eigrp") and d["eigrp"]["as"] == int(arg):
            for a in eigrp_adj(topo, d, arg):
                add(d["hostname"], a["nbrDev"]["hostname"])
        elif proto == "bgp" and d.get("bgp"):
            for n in d["bgp"]["neighbors"]:
                sess = bgp_session_up(topo, d, n)
                if sess:
                    add(d["hostname"], sess["peer"]["hostname"])
    return adj


def reachable_set(adj: dict[str, set], start: str) -> set:
    seen, queue = {start}, [start]
    while queue:
        cur = queue.pop(0)
        for nxt in adj.get(cur, ()):
            if nxt not in seen:
                seen.add(nxt)
                queue.append(nxt)
    return seen


def learnt_routes(topo: dict, dev: dict, proto: str, arg) -> list[dict]:
    """BFS over formed adjacencies, then collect what each reachable router advertises.

    Used for the IGP protocols; BGP has its own path walk in ``_bgp_best_paths``
    because it needs AS_PATH loop checks and NEXT_HOP handling.
    """
    adj = reach_graph(topo, proto, arg)
    seen = reachable_set(adj, dev["hostname"])
    out = []
    for host in seen:
        if host == dev["hostname"]:
            continue
        nd = by_name(topo, host)
        if not nd:
            continue
        for p in advertised_prefixes(nd, proto):
            if proto == "eigrp" and dev.get("eigrp") and any(
                    n["pref"] == p["pref"] and n["net"] == p["ip"] for n in dev["eigrp"]["networks"]):
                continue
            via = None
            hops = ospf_adj(topo, dev, arg) if proto == "ospf" else eigrp_adj(topo, dev, arg)
            for a in hops:
                if host in reachable_set(adj, a["nbrDev"]["hostname"]):
                    via = {"ip": a["nbrIp"], "iface": a["iface"]}
                    break
            if not via:
                continue
            code = "O" if p["pref"] else "O*E2" if proto == "ospf" else "D"
            ad = 110 if proto == "ospf" else 90
            out.append({"code": code, "net": p["ip"], "pref": p["pref"], "source": proto,
                        "iface": via["iface"], "viaNh": via["ip"], "ad": str(ad), "metric": "2"})

    uniq, keys = [], set()
    for r in out:
        key = f"{r['net']}/{r['pref']}"
        if key not in keys:
            keys.add(key)
            uniq.append(r)
    return uniq


def _bgp_next_hop_ok(topo: dict, dev: dict, nh: str) -> bool:
    """IOS only installs a BGP route when the NEXT_HOP is resolvable.

    Resolution may come from a connected, static or IGP route — but never from
    BGP itself, or every session would bootstrap itself.
    """
    if not nh:
        return False
    if any(c.get("ip") and c.get("adminUp")
           and in_subnet(nh, c["ip"], c["pref"]) for c in dev["intf"].values()):
        return True
    for st in dev.get("statics") or []:
        if in_subnet(nh, st["net"], st["pref"]):
            return True
    for r in eigrp_routes(topo, dev) + ospf_routes(topo, dev):
        if in_subnet(nh, r["net"], r["pref"]):
            return True
    return False


def _bgp_best_paths(topo: dict, dev: dict, _path=None) -> list[dict]:
    """Walk the BGP topology keeping to the rules a CCNP student must learn.

    * a session must be Established (``bgp_session_up`` checks both sides),
    * split horizon: an iBGP-learned prefix is never re-advertised to another
      iBGP peer, so transit across an AS needs a full mesh,
    * a prefix whose AS_PATH already contains our AS is a loop and is dropped,
    * NEXT_HOP is carried unchanged through the AS; ``neighbor x next-hop-self``
      on the advertising peer rewrites it to that peer's address,
    * a route only enters the RIB when its NEXT_HOP is resolvable.
    """
    path = list(_path or [])
    me = dev["hostname"]
    if me in path:                      # path loop guard
        return []
    my_as = int(dev["bgp"]["as"]) if dev.get("bgp") else None
    out = []

    # prefixes this router originates itself (empty AS_PATH, as in IOS)
    for p in advertised_prefixes(dev, "bgp"):
        out.append({"ip": p["ip"], "pref": p["pref"], "local": True, "via": "local",
                    "asPath": [], "origin": me, "nh": None})

    if not dev.get("bgp"):
        return out

    for n in dev["bgp"]["neighbors"]:
        sess = bgp_session_up(topo, dev, n)
        if not sess:
            continue
        peer = sess["peer"]
        ebgp = int(sess["remoteAs"]) != my_as
        for r in _bgp_best_paths(topo, peer, path + [me]):
            if not ebgp and r["via"] == "ibgp":
                continue                        # iBGP split horizon
            if my_as in (r["asPath"] or []):
                continue                        # AS_PATH loop
            if r["local"]:
                nh = sess["viaIp"]              # first hop is the peer itself
            elif not ebgp and peer["bgp"].get("nextHopSelf"):
                nh = sess["viaIp"]              # peer rewrote the next hop to itself
            else:
                nh = r["nh"]
            as_path = ([int(sess["remoteAs"])] + r["asPath"]) if ebgp else list(r["asPath"])
            out.append({"ip": r["ip"], "pref": r["pref"], "local": False,
                        "via": "ebgp" if ebgp else "ibgp", "asPath": as_path,
                        "origin": r["origin"], "nh": nh})
    return out


def bgp_routes(topo: dict, dev: dict) -> list[dict]:
    """Best BGP paths installed in this router's RIB."""
    if not dev.get("bgp"):
        return []
    best = {}
    for r in _bgp_best_paths(topo, dev):
        if r.get("local") or not _bgp_next_hop_ok(topo, dev, r["nh"]):
            continue
        key = f"{r['ip']}/{r['pref']}"
        # shorter AS_PATH wins, then eBGP (AD 20) over iBGP (AD 200)
        rank = (len(r["asPath"]), 200 if r["via"] == "ibgp" else 20)
        if key not in best or rank < best[key][0]:
            best[key] = (rank, r)
    return [{"code": "B", "net": r["ip"], "pref": r["pref"], "source": "bgp",
             "iface": None, "viaNh": r["nh"], "ad": "20", "metric": "0",
             "asPath": r["asPath"]}
            for _, r in best.values()]


def ospf_routes(topo: dict, dev: dict) -> list[dict]:
    """Multi-area OSPF: (router, area) graph with ABR stitching."""
    if not dev.get("ospf"):
        return []

    def key(host, area):
        return f"{host}|{area}"

    def dev_areas(d):
        areas = set()
        for name in d["intf"]:
            ar = iface_area(d, name)
            if ar is not None:
                areas.add(ar)
            elif name.startswith("Lo") and d["intf"][name].get("ip") and \
                    (d["intf"][name].get("ospfIf") or d["intf"][name].get("ospfIfArea") is not None):
                v = d["intf"][name].get("ospfIfArea")
                areas.add(v if v is not None else d["ospf"].get("area", 0))
        return areas

    nodes: dict[str, set] = {}

    weights: dict[tuple[str, str], int] = {}

    def link(a, b, w=1):
        nodes.setdefault(a, set()).add(b)
        nodes.setdefault(b, set()).add(a)
        # Cost is directional: it is the cost of the *sending* router's outgoing
        # interface. Writing it both ways lets a cheap interface at the far end
        # overwrite an expensive one at this end and hides the cost change.
        if (a, b) not in weights or w < weights[(a, b)]:
            weights[(a, b)] = w

    first_hop: dict[str, list[dict]] = {}
    for d in topo["devices"]:
        if not d.get("ospf"):
            continue
        for a in ospf_adj(topo, d, d["ospf"]["pid"]):
            if a["state"] != "FULL":
                continue          # a stuck/DOWN adjacency carries no routes
            ka, kb = key(d["hostname"], a["area"]), key(a["nbrDev"]["hostname"], a["nArea"])
            link(ka, kb, iface_cost(d["intf"].get(a["name"]) or {}))
            if d is dev:
                # A segment can be reached through more than one neighbour: every
                # such next-hop is a candidate equal-cost path, so keep them all.
                bucket = first_hop.setdefault(kb, [])
                hop = {"ip": a["nbrIp"], "iface": a["name"]}
                if hop not in bucket:
                    bucket.append(hop)
        areas = sorted(dev_areas(d))
        for i in range(len(areas)):
            for j in range(i + 1, len(areas)):
                link(key(d["hostname"], areas[i]), key(d["hostname"], areas[j]))

    my_areas = dev_areas(dev)
    # Dijkstra over interface cost, exactly as SPF does. `hops` is kept only for
    # display; every decision uses `cost`.
    dist: dict[str, dict] = {}
    import heapq
    heap = []
    for a in my_areas:
        k = key(dev["hostname"], a)
        dist[k] = {"area": a, "hops": 0, "cost": 0}
        heapq.heappush(heap, (0, k))
    queue = None
    while heap:
        cost_k, k = heapq.heappop(heap)
        if cost_k > dist[k]["cost"]:
            continue
        for n in nodes.get(k, ()):
            w = weights.get((k, n), 1)
            cand = {"area": dist[k]["area"],
                    "hops": dist[k]["hops"] + 1,
                    "cost": dist[k]["cost"] + w}
            if n in dist:
                if cand["cost"] == dist[n]["cost"] and k in first_hop:
                    # Equal-cost path: IOS keeps every first hop that ties.
                    bucket = first_hop.setdefault(n, [])
                    for hop in first_hop[k]:
                        if hop not in bucket:
                            bucket.append(hop)
                continue
            dist[n] = cand
            if n not in first_hop and k in first_hop:
                first_hop[n] = list(first_hop[k])
            heapq.heappush(heap, (cand["cost"], n))

    out, seen = [], set()
    for d in topo["devices"]:
        if d is dev or not d.get("ospf"):
            continue
        for p in advertised_prefixes(d, "ospf"):
            p_area = None
            if p["pref"] == 0:
                areas = sorted(dev_areas(d))
                p_area = areas[0] if areas else 0
            else:
                for name, c in d["intf"].items():
                    if not c.get("ip") or not c.get("adminUp"):
                        continue
                    if p.get("loop"):
                        match = name.startswith("Lo") and c["ip"] == p["ip"]
                    else:
                        match = net_addr(c["ip"], c["pref"]) == p["ip"] and c["pref"] == p["pref"]
                    if not match:
                        continue
                    ar = iface_area(d, name)
                    if ar is None and name.startswith("Lo") and \
                            (c.get("ospfIf") or c.get("ospfIfArea") is not None):
                        ar = c["ospfIfArea"] if c.get("ospfIfArea") is not None else d["ospf"].get("area", 0)
                    if ar is not None:
                        p_area = ar
                        break
            if p_area is None:
                continue
            node_key = key(d["hostname"], p_area)
            if node_key not in dist:
                continue
            # Equal-cost multipath: IOS installs every next-hop that shares the
            # best metric, so dedupe per (prefix, next-hop) — not per prefix, and
            # not before the next-hop is known. Done inside _ecmp below.
            same_area = p_area in my_areas
            code = "O*E2" if p["pref"] == 0 else ("O" if same_area else "O IA")
            hops = first_hop.get(node_key) or [{"ip": p["ip"], "iface": None}]
            for via in hops:
                out.append({"code": code, "net": p["ip"], "pref": p["pref"], "source": "ospf",
                            "iface": via["iface"], "viaNh": via["ip"], "ad": "110",
                            "metric": str(1 + dist[node_key]["hops"]), "sameArea": same_area,
                            "hops": dist[node_key]["hops"], "area": p_area})
    return _ecmp(out)


def _ecmp(routes: list[dict]) -> list[dict]:
    """Keep every path that ties on the best metric; drop the losers.

    Two paths through the *same* first hop are the same path, so those collapse
    to one entry. Two paths through different first hops are genuine equal-cost
    multipath and both stay installed, exactly as IOS shows them.
    """
    best: dict[str, int] = {}
    for r in routes:
        k = f"{r['net']}/{r['pref']}"
        m = int(r["metric"])
        if k not in best or m < best[k]:
            best[k] = m
    kept, seen = [], set()
    for r in routes:
        k = f"{r['net']}/{r['pref']}"
        if int(r["metric"]) != best[k]:
            continue
        uid = (k, r.get("viaNh"))
        if uid in seen:
            continue
        seen.add(uid)
        kept.append(r)
    return kept


def eigrp_routes(topo: dict, dev: dict) -> list[dict]:
    return learnt_routes(topo, dev, "eigrp", dev["eigrp"]["as"]) if dev.get("eigrp") else []


def routing_table(topo: dict, dev: dict) -> list[dict]:
    """Mirror the IOS rule: only best paths are installed."""
    conn = connected_routes(dev)
    stat = static_routes(dev)
    claimed = {f"{r['net']}/{r['pref']}" for r in conn}
    stat_keys = {f"{r['net']}/{r['pref']}" for r in stat}
    learned = eigrp_routes(topo, dev) + ospf_routes(topo, dev) + bgp_routes(topo, dev)
    kept = [r for r in learned
            if f"{r['net']}/{r['pref']}" not in claimed
            and f"{r['net']}/{r['pref']}" not in stat_keys]
    return conn + stat + kept


def lookup_route(topo: dict, dev: dict, ip: str):
    target = ip_to_int(ip)
    cands = [r for r in routing_table(topo, dev)
             if r["pref"] == 0 or net_of(target, r["pref"]) == net_of(ip_to_int(r["net"]), r["pref"])]
    if not cands:
        return None
    order = {"connected": 0, "static": 1, "bgp": 20, "eigrp": 90, "ospf": 110}
    cands.sort(key=lambda r: (-r["pref"], order.get(r["source"], 99)))
    return cands[0]


def route_via_protocol(topo: dict, dev: dict, net: str, pref: int, proto: str) -> bool:
    want = {
        "ospf": {"ospf"}, "eigrp": {"eigrp"}, "bgp": {"bgp"},
        "static": {"static"}, "connected": {"connected"},
    }.get(proto, {"ospf", "eigrp", "bgp"})
    target = net_of(ip_to_int(net), pref)
    cands = [r for r in routing_table(topo, dev)
             if r["pref"] > 0 and net_of(ip_to_int(r["net"]), r["pref"]) == net_of(target, r["pref"])]
    if not cands:
        return False
    cands.sort(key=lambda r: -r["pref"])
    return cands[0]["source"] in want


def can_reach(topo: dict, dev: dict, target: str) -> bool:
    """Walk the simulated forwarding table hop by hop."""
    if not is_valid_ip(target):
        return False
    seen, cur = set(), dev
    for _ in range(16):
        if any(a["ip"] == target for a in all_addressed(cur)):
            return True
        if cur["hostname"] in seen:
            return False
        seen.add(cur["hostname"])
        r = lookup_route(topo, cur, target)
        if not r:
            return False
        if r["source"] == "connected":
            return True
        if r["pref"] == 0 and not r["viaNh"]:
            return False
        nxt = None
        if r["viaNh"]:
            nxt = next((o for o in topo["devices"]
                        if o is not cur and any(a["ip"] == r["viaNh"] for a in all_addressed(o))), None)
        if not nxt:
            return False
        cur = nxt
    return False
__KC_EOF_7f3a91__
write_file 'engine/cli.py' <<'__KC_EOF_7f3a91__'
"""IOS-like command parser and handlers."""
from __future__ import annotations

import re

from .net import (
    in_subnet, int_to_ip, ip_to_int, is_valid_ip, mask_to_prefix, net_addr,
    net_of, parse_ip, prefix_to_mask, wild_to_prefix, pref_to_wild,
)
from . import model as M
from . import render as R

TOKEN_EXPAND = {
    "sh": "show", "conf": "configure", "int": "interface", "e": "exit",
    "ex": "exit", "en": "enable", "dis": "disable", "wr": "write",
    "ro": "router", "net": "network", "pass": "passive-interface",
    "desc": "description",
}

_PROMPT_MODE = {"user": ">", "privileged": "#"}


def new_session(hostname: str) -> dict:
    return {"hostname": hostname, "mode": "user", "submode": None,
            "submodeId": None, "history": []}


def full_prompt(topo: dict, hostname: str, sess: dict) -> str:
    dev = M.by_name(topo, hostname)
    host = dev["hostname"] if dev else hostname
    mode = sess["mode"]
    if mode == "user":
        return host + ">"
    if mode == "privileged":
        return host + "#"
    sub = sess.get("submode")
    label = {
        "interface": "config-if", "router": "config-router",
        "router-ospf": "config-router", "router-eigrp": "config-router",
        "router-bgp": "config-router", "line": "config-line",
        "vlan": "config-vlan", "acl-std": "config-std-nacl",
        "acl-ext": "config-ext-nacl", "ip": "config-dhcp",
    }.get(sub, "config")
    return f"{host}({label})#"


# ------------------------------------------------------------------ tokenize
def tokenize(line: str) -> list[dict]:
    return [{"s": m.group(1), "i": m.start()} for m in re.finditer(r"(\S+)", line)]


def expand(tok: str) -> str:
    return TOKEN_EXPAND.get(tok.lower(), tok.lower())


# -------------------------------------------------------------------- matcher
def try_match(tokens: list[dict], pat: list[str]):
    """Return a list of captured args, or None. Supports :ip :mask :num :name
    :word :iface :rest and {optional} segments."""
    args: list[str] = []
    ti = 0
    for raw in pat:
        optional = raw.startswith("{") and raw.endswith("}")
        body = raw[1:-1] if optional else raw

        if body == ":rest":
            if ti < len(tokens):
                args.append(" ".join(t["s"] for t in tokens[ti:]))
                ti = len(tokens)
            continue

        if body.startswith(":"):
            if ti >= len(tokens):
                if optional:
                    continue
                return None
            tok = tokens[ti]["s"]
            nxt = tokens[ti + 1]["s"] if ti + 1 < len(tokens) else None
            if body == ":ip":
                if not is_valid_ip(tok):
                    return None
                args.append(tok)
                ti += 1
            elif body == ":mask":
                if not is_valid_ip(tok):
                    return None
                args.append(tok)
                ti += 1
            elif body == ":num":
                if not tok.isdigit():
                    return None
                args.append(tok)
                ti += 1
            elif body == ":name":
                if not re.fullmatch(r"[\w.\-]+", tok):
                    return None
                args.append(tok)
                ti += 1
            elif body == ":word":
                if not tok or tok.startswith("?"):
                    return None
                args.append(tok)
                ti += 1
            elif body == ":iface":
                if not re.fullmatch(r"[A-Za-z][A-Za-z\-/0-9.]*", tok):
                    return None
                args.append(tok)
                ti += 1
            else:
                return None
            continue

        if ti >= len(tokens):
            if optional:
                continue
            return None
        tok = tokens[ti]["s"].lower()
        full = expand(tok)
        lit = body.lower()
        if not (tok == lit or full == lit or (lit.startswith(tok) and tok)):
            if optional:
                continue
            return None
        ti += 1

    if ti < len(tokens):
        return None
    return args


def match_command(tokens: list[dict], patterns: list[tuple]):
    """First match wins, but literal keywords beat parameter placeholders.

    Without this ranking ``show ip interface brief`` would be captured by
    ``show ip interface :word`` before the literal pattern is ever tried.
    """
    best = None
    best_rank = None
    for pat, handler in patterns:
        args = try_match(tokens, pat)
        if args is None:
            continue
        params = sum(1 for p in pat if p.strip("{}").startswith(":"))
        rank = (params, -len(pat))
        if best_rank is None or rank < best_rank:
            best, best_rank = (handler, args), rank
        if params == 0:
            break  # fully literal match is optimal
    if best is None:
        return None, None
    return best


# --------------------------------------------------------------- mode tables
def cmds_for(mode: str, sub=None):
    """Return [(pattern, handler)] for the given mode/submode."""
    P = lambda *lits: list(lits)

    show_common = [
        (P("show", "version"), "showVersion"),
        (P("show", "clock"), "showClock"),
        (P("show", "running-config"), "showRun"),
        (P("show", "ip", "interface", "brief"), "showIpIntBrief"),
        (P("show", "ip", "ospf", "neighbor"), "showOspfNbr"),
        (P("show", "ip", "route"), "showIpRoute"),
        (P("show", "vlan", "brief"), "showVlanBrief"),
        (P("show", "interfaces"), "showInterfacesAll"),
        (P("show", "interfaces", ":word"), "showInterface"),
    ]

    if mode == "user":
        return [(P("enable"), "enable")] + show_common

    if mode == "privileged":
        return [
            (P("enable"), "enable"),
            (P("configure", "terminal"), "configTerm"),
            (P("configure"), "configTerm"),
            (P("write", "memory"), "writeMem"),
            (P("write"), "writeMem"),
            (P("disable"), "disable"),
            (P("show", "startup-config"), "showStartup"),
            (P("show", "running-config", "interface", ":word"), "showRunIf"),
            (P("show", "ip", "interface", ":word"), "showIpInterface"),
            (P("show", "ip", "ospf", "interface", "brief"), "showOspfIntBrief"),
            (P("show", "ip", "ospf", "interface", ":iface"), "showOspfIntOne"),
            (P("show", "ip", "ospf", "interface"), "showOspfInt"),
            (P("show", "ip", "ospf", "database"), "showOspfDb"),
            (P("show", "ip", "ospf"), "showOspf"),
            (P("show", "ip", "route", "ospf"), "showIpRouteOspf"),
            (P("show", "ip", "route", "eigrp"), "showIpRouteEigrp"),
            (P("show", "ip", "route", "bgp"), "showIpRouteBgp"),
            (P("show", "ip", "route", "static"), "showIpRouteStatic"),
            (P("show", "ip", "route", "connected"), "showIpRouteConnected"),
            (P("show", "ip", "route", ":ip"), "showIpRouteFor"),
            (P("show", "ip", "protocols"), "showIpProto"),
            (P("show", "ip", "eigrp", "neighbors"), "showEigrpNbr"),
            (P("show", "ip", "eigrp", "topology"), "showEigrpTopo"),
            (P("show", "ip", "bgp", "summary"), "showBgpSum"),
            (P("show", "ip", "bgp"), "showBgpSum"),
            (P("show", "ip", "dhcp", "binding"), "showDhcpBind"),
            (P("show", "ip", "dhcp", "pool"), "showDhcpPool"),
            (P("show", "vlan"), "showVlanBrief"),
            (P("show", "interfaces", "switchport"), "showSwitchport"),
            (P("show", "interfaces", ":word", "switchport"), "showSwitchportIf"),
            (P("show", "access-lists"), "showAcls"),
            (P("show", "arp"), "showArp"),
            (P("show", "ntp", "status"), "showNtp"),
            (P("show", "ntp", "associations"), "showNtpAssoc"),
            (P("show", "spanning-tree"), "showSpanning"),
            (P("ping", ":ip"), "ping"),
            (P("traceroute", ":ip"), "traceroute"),
            (P("clear", "ip", "ospf", "process"), "clearOspf"),
            (P("terminal", "length", ":num"), "termLen"),
            (P("undebug", "all"), "undebugAll"),
        ] + show_common

    global_cfg = [
        (P("hostname", ":name"), "cfgHostname"),
        (P("no", "hostname"), "cfgNoHostname"),
        (P("ip", "routing"), "cfgIpRouting"),
        (P("interface", ":iface"), "cfgInterface"),
        (P("no", "interface", ":iface"), "cfgNoInterface"),
        (P("router", "ospf", ":num"), "cfgRouterOspf"),
        (P("router", "eigrp", ":num"), "cfgRouterEigrp"),
        (P("router", "bgp", ":num"), "cfgRouterBgp"),
        (P("no", "router", "ospf", ":num"), "cfgNoRouter"),
        (P("no", "router", "eigrp", ":num"), "cfgNoRouter"),
        (P("ip", "route", ":ip", ":mask", ":ip"), "cfgIpRoute"),
        (P("ip", "route", ":ip", ":mask", ":word"), "cfgIpRouteIf"),
        (P("no", "ip", "route", ":ip", ":mask", ":ip"), "cfgNoIpRoute"),
        (P("no", "ip", "route", ":ip", ":mask", ":word"), "cfgNoIpRoute"),
        (P("ip", "default-gateway", ":ip"), "cfgDefaultGw"),
        (P("vlan", ":num"), "cfgVlan"),
        (P("no", "vlan", ":num"), "cfgNoVlan"),
        (P("ip", "access-list", "standard", ":name"), "cfgAclStd"),
        (P("no", "ip", "access-list", "standard", ":name"), "cfgNoAclStd"),
        (P("ip", "access-list", "extended", ":name"), "cfgAclExt"),
        (P("no", "ip", "access-list", "extended", ":name"), "cfgNoAclExt"),
        (P("line", "vty", ":num", ":num"), "cfgLineVty"),
        (P("line", "vty", ":num"), "cfgLineVty"),
        (P("line", "vty"), "cfgLineVty"),
        (P("line", "console", ":num"), "cfgLineCon"),
        (P("line", "console"), "cfgLineCon"),
        (P("service", "password-encryption"), "cfgSvcPwd"),
        (P("no", "service", "password-encryption"), "cfgNoSvcPwd"),
        (P("ip", "dhcp", "pool", ":name"), "cfgDhcpPool"),
        (P("no", "ip", "dhcp", "pool", ":name"), "cfgNoDhcpPool"),
        (P("ip", "dhcp", "excluded-address", ":ip", ":ip"), "cfgDhcpExcl"),
        (P("ip", "dhcp", "excluded-address", ":ip"), "cfgDhcpExcl"),
        (P("no", "ip", "dhcp", "excluded-address"), "cfgNoDhcpExcl"),
        (P("ntp", "server", ":ip"), "cfgNtp"),
        (P("no", "ntp", "server"), "cfgNoNtp"),
        (P("banner", "motd", ":rest"), "cfgBanner"),
        (P("no", "banner", "motd"), "cfgNoBanner"),
        (P("username", ":name", "privilege", ":num", "secret", ":word"), "cfgUserAdv"),
        (P("username", ":name", "secret", ":word"), "cfgUser"),
        (P("username", ":name", "privilege", ":num", "password", ":word"), "cfgUserAdv"),
        (P("username", ":name", "password", ":word"), "cfgUser"),
        (P("no", "username", ":name"), "cfgNoUser"),
        (P("do", ":rest"), "cfgDo"),
        (P("end"), "cfgEnd"),
        (P("exit"), "cfgExit"),
    ]

    if mode == "config" and sub is None:
        return global_cfg

    if mode == "config" and sub == "interface":
        return [
            (P("ip", "address", ":ip", ":mask"), "ifIpAddr"),
            (P("no", "ip", "address"), "ifNoIp"),
            (P("ip", "ospf", ":num", "area", ":num"), "ifIpOspf"),
            (P("no", "ip", "ospf", ":num", "area", ":num"), "ifNoIpOspf"),
            (P("ip", "ospf", "cost", ":num"), "ifOspfCost"),
            (P("no", "ip", "ospf", "cost"), "ifNoOspfCost"),
            (P("ip", "ospf", "network", "point-to-point"), "ifOspfP2P"),
            (P("ip", "ospf", "network", "broadcast"), "ifOspfBcast"),
            (P("no", "ip", "ospf", "network", "point-to-point"), "ifNoOspfNet"),
            (P("no", "ip", "ospf", "network", "broadcast"), "ifNoOspfNet"),
            (P("no", "ip", "ospf", "network"), "ifNoOspfNet"),
            (P("ip", "ospf", "hello-interval", ":num"), "ifOspfHello"),
            (P("ip", "ospf", "dead-interval", ":num"), "ifOspfDead"),
            (P("ip", "ospf", "priority", ":num"), "ifOspfPrio"),
            (P("ip", "ospf", "mtu-ignore"), "ifOspfMtu"),
            (P("no", "ip", "ospf", "mtu-ignore"), "ifNoOspfMtu"),
            (P("ip", "ospf", "passive-interface"), "ifOspfPassive"),
            (P("no", "ip", "ospf", "passive-interface"), "ifNoOspfPassive"),
            (P("ip", "summary-address", ":ip", ":mask"), "ifSummary"),
            (P("no", "ip", "summary-address", ":ip", ":mask"), "ifNoSummary"),
            (P("description", ":rest"), "ifDesc"),
            (P("no", "description"), "ifNoDesc"),
            (P("shutdown"), "ifShut"),
            (P("no", "shutdown"), "ifNoShut"),
            (P("mtu", ":num"), "ifMtu"),
            (P("ip", "mtu", ":num"), "ifIpMtu"),
            (P("duplex", "auto"), "ifNoop"),
            (P("speed", "auto"), "ifNoop"),
            (P("bandwidth", ":num"), "ifBw"),
            (P("switchport", "mode", "access"), "swModeAccess"),
            (P("switchport", "mode", "trunk"), "swModeTrunk"),
            (P("switchport", "access", "vlan", ":num"), "swAccVlan"),
            (P("switchport", "trunk", "encapsulation", "dot1q"), "ifNoop"),
            (P("switchport", "trunk", "native", "vlan", ":num"), "swTrunkNative"),
            (P("no", "switchport"), "swNoSwitchport"),
            (P("ip", "helper-address", ":ip"), "ifHelper"),
            (P("no", "ip", "helper-address"), "ifNoHelper"),
            (P("ip", "access-group", ":name", "in"), "ifAclIn"),
            (P("ip", "access-group", ":name", "out"), "ifAclOut"),
            (P("no", "ip", "access-group", ":name", "in"), "ifNoAclIn"),
            (P("no", "ip", "access-group", ":name", "out"), "ifNoAclOut"),
            (P("ip", "policy-route-map", ":word"), "ifNoop"),
        ] + global_cfg

    if mode == "config" and sub == "router-ospf":
        return [
            (P("network", ":ip", ":mask", "area", ":num"), "ospfNetwork"),
            (P("network", ":ip", "area", ":num"), "ospfNetworkClassful"),
            (P("no", "network", ":ip", ":mask", "area", ":num"), "ospfNoNetwork"),
            (P("no", "network", ":ip", ":mask"), "ospfNoNetwork"),
            (P("no", "network", ":ip"), "ospfNoNetworkClassful"),
            (P("router-id", ":ip"), "ospfRouterId"),
            (P("no", "router-id"), "ospfNoRouterId"),
            (P("passive-interface", "default"), "ospfPassiveDefault"),
            (P("passive-interface", ":word"), "ospfPassive"),
            (P("no", "passive-interface", "default"), "ospfNoPassive"),
            (P("no", "passive-interface", ":word"), "ospfNoPassive"),
            (P("default-information", "originate"), "ospfDefaultOrig"),
            (P("no", "default-information", "originate"), "ospfNoDefaultOrig"),
            (P("auto-cost", "reference-bandwidth", ":num"), "ospfAutoCost"),
            (P("maximum-paths", ":num"), "ospfMaxPaths"),
            (P("distance", ":num"), "ospfDistance"),
            (P("area", ":num", "nssa"), "ospfNssa"),
            (P("area", ":num", "stub"), "ospfStub"),
            (P("area", ":num", "virtual-link", ":ip"), "ospfVlink"),
        ] + global_cfg

    if mode == "config" and sub == "router-eigrp":
        return [
            (P("network", ":ip", ":mask"), "eigrpNetwork"),
            (P("network", ":ip"), "eigrpNetworkClassful"),
            (P("no", "network", ":ip", ":mask"), "eigrpNoNetwork"),
            (P("no", "network", ":ip"), "eigrpNoNetworkClassful"),
            (P("eigrp", "router-id", ":ip"), "eigrpRouterId"),
            (P("passive-interface", "default"), "eigrpPassiveDefault"),
            (P("passive-interface", ":word"), "eigrpPassive"),
            (P("no", "passive-interface", "default"), "eigrpNoPassive"),
            (P("no", "passive-interface", ":word"), "eigrpNoPassive"),
            (P("variance", ":num"), "eigrpVariance"),
            (P("maximum-paths", ":num"), "eigrpMaxPaths"),
            (P("no", "auto-summary"), "eigrpNoAutoSummary"),
            (P("auto-summary"), "eigrpAutoSummary"),
            (P("eigrp", "stub", "connected", "summary", "redistributed"), "eigrpStub"),
            (P("eigrp", "stub", "connected", "summary"), "eigrpStub"),
            (P("eigrp", "stub", "connected"), "eigrpStub"),
            (P("eigrp", "stub"), "eigrpStub"),
            (P("no", "eigrp", "stub"), "eigrpNoStub"),
        ] + global_cfg

    if mode == "config" and sub == "router-bgp":
        return [
            (P("bgp", "router-id", ":ip"), "bgpRouterId"),
            (P("neighbor", ":ip", "remote-as", ":num"), "bgpNeighbor"),
            (P("no", "neighbor", ":ip"), "bgpNoNeighbor"),
            (P("neighbor", ":ip", "next-hop-self"), "bgpNextHopSelf"),
            (P("network", ":ip", "mask", ":mask"), "bgpNetwork"),
            (P("network", ":ip"), "bgpNetworkClassful"),
            (P("no", "network", ":ip", "mask", ":mask"), "bgpNoNetwork"),
            (P("default-metric", ":num"), "bgpDefaultMetric"),
            (P("bgp", "log-neighbor-changes"), "ifNoop"),
            (P("address-family", "ipv4"), "ifNoop"),
        ] + global_cfg

    if mode == "config" and sub == "line":
        return [
            (P("password", ":word"), "linePassword"),
            (P("no", "password"), "lineNoPassword"),
            (P("transport", "input", "ssh"), "lineTransportSsh"),
            (P("transport", "input", "telnet"), "lineTransportTelnet"),
            (P("transport", "input", "none"), "lineTransportNone"),
            (P("login", "local"), "lineLoginLocal"),
            (P("login"), "lineLogin"),
            (P("no", "login"), "lineNoLogin"),
            (P("exec-timeout", ":num", ":num"), "ifNoop"),
            (P("logging", "synchronous"), "ifNoop"),
        ]

    if mode == "config" and sub == "vlan":
        return [
            (P("name", ":name"), "vlanName"),
            (P("no", "name"), "vlanNoName"),
        ]

    if mode == "config" and sub == "ip":
        return [
            (P("network", ":ip", ":mask"), "dhcpNetwork"),
            (P("no", "network", ":ip", ":mask"), "dhcpNoNetwork"),
            (P("default-router", ":ip"), "dhcpDefRouter"),
            (P("no", "default-router"), "dhcpNoDefRouter"),
            (P("dns-server", ":ip"), "dhcpDns"),
            (P("no", "dns-server"), "dhcpNoDns"),
            (P("domain-name", ":name"), "dhcpDomain"),
            (P("lease", ":num", ":num", ":num"), "dhcpLease"),
            (P("lease", ":num"), "dhcpLease"),
        ] + [(P("exit"), "cfgExit"), (P("end"), "cfgEnd")]

    return []


# --------------------------------------------------------------- help output
def help_for(tokens, sess, patterns):
    if not tokens or len(tokens) <= 1:
        firsts = sorted({p[0][0].strip("{}") for p, _ in patterns})
        return ["Exec commands:"] + ["  " + f for f in firsts] + [""]
    words = [t["s"].lower() for t in tokens[:-1]]
    options = []
    for pat, _ in patterns:
        if len(pat) < len(tokens):
            continue
        ok = True
        for i, w in enumerate(words):
            lit = pat[i].strip("{}")
            if lit.startswith(":"):
                continue
            if not (expand(w) == lit.lower() or lit.lower().startswith(expand(w))):
                ok = False
                break
        if not ok:
            continue
        lit = pat[len(tokens) - 1].strip("{}")
        if lit.startswith(":"):
            continue
        if lit not in options:
            options.append(lit)
    return [", ".join(options)] if options else ["% Unrecognized command"]


# ------------------------------------------------------------------ handlers
def _if(dev, sess):
    return dev["intf"].get(sess["submodeId"])


def _pool(dev, sess):
    if not dev.get("dhcp"):
        return None
    return next((p for p in dev["dhcp"]["pools"] if p["name"] == sess["submodeId"]), None)


def _acl(dev, sess):
    pool = dev["aclStandard"] if sess["submode"] == "acl-std" else dev["aclExtended"]
    return next((a for a in pool if a["name"] == sess["submodeId"]), None)


def _wild_from_mask(mask: str) -> str:
    return int_to_ip((~ip_to_int(mask)) & 0xFFFFFFFF)


def acl_rule(ctx, tokens):
    sess, dev = ctx["sess"], ctx["dev"]
    acl = _acl(dev, sess)
    if not acl:
        return {"out": ["% ACL not found"], "err": True}
    toks = [t["s"] for t in tokens]
    if not toks:
        return {"out": ["% Incomplete command."], "err": True}
    if toks[0] == "no":
        if acl["rules"]:
            acl["rules"].pop()
        return {"out": []}
    action = toks[0]
    if action not in ("permit", "deny"):
        return {"out": ["% Invalid input detected at '^' marker."], "err": True}

    if sess["submode"] == "acl-std":
        rest = toks[1:]
        if rest and rest[0] == "any":
            acl["rules"].append({"action": action, "src": "any", "wild": "0.0.0.0"})
            return {"out": []}
        if len(rest) >= 2 and is_valid_ip(rest[0]) and is_valid_ip(rest[1]):
            acl["rules"].append({"action": action, "src": rest[0], "wild": rest[1]})
            return {"out": []}
        return {"out": ["% Invalid input detected at '^' marker."], "err": True}

    # extended
    i = 1
    if i >= len(toks):
        return {"out": ["% Incomplete command."], "err": True}
    proto = toks[i]
    i += 1
    if proto not in ("ip", "tcp", "udp", "icmp", "eigrp", "ospf", "gre", "esp"):
        return {"out": ["% Invalid input detected at '^' marker."], "err": True}

    def parse_addr():
        nonlocal i
        if i < len(toks) and toks[i] == "any":
            i += 1
            return {"ip": "any", "wild": "255.255.255.255"}
        if i < len(toks) and toks[i] == "host":
            if i + 1 >= len(toks) or not is_valid_ip(toks[i + 1]):
                raise ValueError
            ip = toks[i + 1]
            i += 2
            return {"ip": ip, "wild": "0.0.0.0"}
        if i + 1 >= len(toks) or not is_valid_ip(toks[i]) or not is_valid_ip(toks[i + 1]):
            raise ValueError
        ip, wild = toks[i], toks[i + 1]
        i += 2
        return {"ip": ip, "wild": wild}

    try:
        src = parse_addr()
        sport = None
        if i < len(toks) and toks[i] == "eq":
            sport = toks[i + 1]
            i += 2
        dst = parse_addr()
        dport = None
        if i < len(toks) and toks[i] == "eq":
            dport = toks[i + 1]
            i += 2
    except (ValueError, IndexError):
        return {"out": ["% Invalid input detected at '^' marker."], "err": True}
    if i != len(toks):
        return {"out": ["% Invalid input detected at '^' marker."], "err": True}
    acl["rules"].append({"action": action, "proto": proto, "src": src, "dst": dst,
                         "srcPort": sport, "dstPort": dport})
    return {"out": []}


HANDLERS = {
    # --- exec
    "enable": lambda c: {"mode": "privileged", "submode": None, "submodeId": None},
    "disable": lambda c: {"mode": "user", "submode": None, "submodeId": None},
    "configTerm": lambda c: {"mode": "config", "submode": None, "submodeId": None},
    "cfgEnd": lambda c: {"mode": "privileged", "submode": None, "submodeId": None},
    "cfgExit": lambda c: {"mode": "privileged", "submode": None, "submodeId": None},
    "writeMem": lambda c: {"out": ["Building configuration...", "", "[OK]"]},
    "showVersion": lambda c: {"out": R.show_version(c["dev"])},
    "showClock": lambda c: {"out": ["*09:12:44.318 UTC Sat Nov 28 2026"]},
    "showRun": lambda c: {"out": R.render_running(c["topo"], c["dev"])},
    "showStartup": lambda c: {"out": ["Using 1234 out of 65536 bytes", "!", "end"]},
    "showIpIntBrief": lambda c: {"out": R.show_ip_int_brief(c["dev"])},
    "showInterface": lambda c: {"out": R.show_interface(c["dev"], c["args"][0])},
    "showInterfacesAll": lambda c: {"out": R.show_interface(c["dev"], None)},
    "showIpInterface": lambda c: {"out": R.show_interface(c["dev"], c["args"][0])},
    "showOspfNbr": lambda c: {"out": R.show_ospf_neighbors(c["topo"], c["dev"])},
    "showOspfIntBrief": lambda c: {"out": R.show_ospf_int_brief(c["topo"], c["dev"])},
    "showOspfIntOne": lambda c: {"out": R.show_ospf_interface(
        c["topo"], c["dev"], M.norm_if(c["dev"], c["args"][0]))},
    "showOspfInt": lambda c: {"out": R.show_ospf_interface(c["topo"], c["dev"])},
    "showOspfDb": lambda c: {"out": R.show_ospf_db(c["dev"])},
    "showOspf": lambda c: {"out": R.show_ospf_process(c["dev"])},
    "showIpRoute": lambda c: {"out": R.show_ip_route(c["topo"], c["dev"])},
    "showIpRouteFor": lambda c: {"out": R.show_ip_route(c["topo"], c["dev"], c["args"][0])},
    "showIpRouteOspf": lambda c: {"out": R.show_ip_route_filtered(c["topo"], c["dev"], "ospf")},
    "showIpRouteEigrp": lambda c: {"out": R.show_ip_route_filtered(c["topo"], c["dev"], "eigrp")},
    "showIpRouteBgp": lambda c: {"out": R.show_ip_route_filtered(c["topo"], c["dev"], "bgp")},
    "showIpRouteStatic": lambda c: {"out": R.show_ip_route_filtered(c["topo"], c["dev"], "static")},
    "showIpRouteConnected": lambda c: {"out": R.show_ip_route_filtered(c["topo"], c["dev"], "connected")},
    "showIpProto": lambda c: {"out": R.show_ip_protocols(c["topo"], c["dev"])},
    "showEigrpNbr": lambda c: {"out": R.show_eigrp_neighbors(c["topo"], c["dev"])},
    "showEigrpTopo": lambda c: {"out": R.show_eigrp_topology(c["topo"], c["dev"])},
    "showBgpSum": lambda c: {"out": R.show_bgp_summary(c["topo"], c["dev"])},
    "showVlanBrief": lambda c: {"out": R.show_vlan(c["dev"])},
    "showSwitchport": lambda c: {"out": R.show_switchport(c["dev"], None)},
    "showSwitchportIf": lambda c: {"out": R.show_switchport(c["dev"], c["args"][0])},
    "showAcls": lambda c: {"out": R.show_access_lists(c["dev"])},
    "showArp": lambda c: {"out": R.show_arp(c["topo"], c["dev"])},
    "showDhcpBind": lambda c: {"out": R.show_dhcp_binding(c["dev"])},
    "showDhcpPool": lambda c: {"out": R.show_dhcp_pool(c["dev"])},
    "showNtp": lambda c: {"out": R.show_ntp(c["dev"])},
    "showNtpAssoc": lambda c: {"out": R.show_ntp_assoc(c["dev"])},
    "showSpanning": lambda c: {"out": ["", "VLAN0001", "  Spanning tree enabled protocol ieee",
                                       "  Root ID    Priority    32769"]},
    "termLen": lambda c: {"out": []},
    "undebugAll": lambda c: {"out": ["All possible debugging has been turned off"]},
    "clearOspf": lambda c: ({"out": ["OSPF process reset"]} if c["dev"].get("ospf")
                            else {"out": ["%OSPF: Clear received for an instance not running"], "err": True}),
    "ping": lambda c: {"out": R.ping(c["topo"], c["dev"], c["args"][0])},
    "traceroute": lambda c: {"out": R.traceroute(c["topo"], c["dev"], c["args"][0])},
    "ifNoop": lambda c: {"out": []},

    # --- global config
    "cfgHostname": lambda c: _set_hostname(c, c["args"][0]),
    "cfgNoHostname": lambda c: _set_hostname(c, "Router"),
    "cfgIpRouting": lambda c: {"out": []},
    "cfgInterface": lambda c: _cfg_interface(c),
    "cfgNoInterface": lambda c: _cfg_no_interface(c),
    "cfgRouterOspf": lambda c: _cfg_router_ospf(c),
    "cfgRouterEigrp": lambda c: _cfg_router_eigrp(c),
    "cfgRouterBgp": lambda c: _cfg_router_bgp(c),
    "cfgNoRouter": lambda c: _cfg_no_router(c),
    "cfgIpRoute": lambda c: _cfg_ip_route(c, iface_route=False),
    "cfgIpRouteIf": lambda c: _cfg_ip_route(c, iface_route=True),
    "cfgNoIpRoute": lambda c: _cfg_no_ip_route(c),
    "cfgDefaultGw": lambda c: _cfg_default_gw(c),
    "cfgVlan": lambda c: _cfg_vlan(c),
    "cfgNoVlan": lambda c: _cfg_no_vlan(c),
    "vlanName": lambda c: _vlan_name(c),
    "vlanNoName": lambda c: _vlan_name(c, None),
    "cfgAclStd": lambda c: _cfg_acl(c, "standard"),
    "cfgNoAclStd": lambda c: _cfg_no_acl(c, "standard"),
    "cfgAclExt": lambda c: _cfg_acl(c, "extended"),
    "cfgNoAclExt": lambda c: _cfg_no_acl(c, "extended"),
    "cfgLineVty": lambda c: _cfg_line(c, "vty"),
    "cfgLineCon": lambda c: _cfg_line(c, "con"),
    "cfgSvcPwd": lambda c: c["dev"].update(svcPwd=True) or {"out": []},
    "cfgNoSvcPwd": lambda c: c["dev"].update(svcPwd=False) or {"out": []},
    "cfgDhcpPool": lambda c: _cfg_dhcp_pool(c),
    "cfgNoDhcpPool": lambda c: _cfg_no_dhcp_pool(c),
    "cfgDhcpExcl": lambda c: _cfg_dhcp_excl(c),
    "cfgNoDhcpExcl": lambda c: _cfg_no_dhcp_excl(c),
    "cfgNtp": lambda c: c["dev"].update(ntpServer=c["args"][0]) or {"out": []},
    "cfgNoNtp": lambda c: c["dev"].update(ntpServer=None) or {"out": []},
    "cfgBanner": lambda c: c["dev"].update(banner=c["args"][0]) or {"out": []},
    "cfgNoBanner": lambda c: c["dev"].update(banner=None) or {"out": []},
    "cfgUser": lambda c: _cfg_user(c, c["args"][0], c["args"][1]),
    "cfgUserAdv": lambda c: _cfg_user(c, c["args"][0], c["args"][2]),
    "cfgNoUser": lambda c: _cfg_no_user(c),
    "cfgDo": lambda c: _cfg_do(c),

    # --- interface
    "ifIpAddr": lambda c: _if_ip(c),
    "ifNoIp": lambda c: _clear_ip(c),
    "ifIpOspf": lambda c: _if_ospf(c),
    "ifNoIpOspf": lambda c: _if_no_ospf(c),
    "ifOspfCost": lambda c: _set_if(c, "ospfCost", int(c["args"][0])),
    "ifNoOspfCost": lambda c: _set_if(c, "ospfCost", None),
    "ifOspfP2P": lambda c: _set_if(c, "ospfNet", "point-to-point"),
    "ifOspfBcast": lambda c: _set_if(c, "ospfNet", "broadcast"),
    # `no ip ospf network ...` reverts to the interface default (broadcast on Ethernet)
    "ifNoOspfNet": lambda c: _clr_if(c, "ospfNet"),
    "ifOspfHello": lambda c: _set_if(c, "ospfHello", int(c["args"][0])),
    "ifOspfDead": lambda c: _set_if(c, "ospfDead", int(c["args"][0])),
    "ifOspfPrio": lambda c: _set_if(c, "ospfPrio", int(c["args"][0])),
    "ifOspfMtu": lambda c: _set_if(c, "mtuIgnore", True),
    "ifNoOspfMtu": lambda c: _set_if(c, "mtuIgnore", False),
    "ifOspfPassive": lambda c: _set_if(c, "ospfPassive", True),
    "ifNoOspfPassive": lambda c: _set_if(c, "ospfPassive", False),
    "ifSummary": lambda c: _if_summary(c),
    "ifNoSummary": lambda c: _set_if(c, "summary", None),
    "ifDesc": lambda c: _set_if(c, "desc", c["args"][0]),
    "ifNoDesc": lambda c: _set_if(c, "desc", None),
    "ifShut": lambda c: _set_if(c, "adminUp", False),
    "ifNoShut": lambda c: _set_if(c, "adminUp", True),
    "ifMtu": lambda c: _set_if(c, "mtu", int(c["args"][0])),
    "ifIpMtu": lambda c: _set_if(c, "mtu", int(c["args"][0]) + 14),
    "ifBw": lambda c: _set_if(c, "bw", int(c["args"][0])),
    "swModeAccess": lambda c: _sw_mode(c, "access"),
    "swModeTrunk": lambda c: _sw_mode(c, "trunk"),
    "swAccVlan": lambda c: _sw_vlan(c, int(c["args"][0])),
    "swTrunkNative": lambda c: _sw_native(c, int(c["args"][0])),
    "swNoSwitchport": lambda c: c["dev"]["vlanPorts"].update({c["sess"]["submodeId"]: {"mode": "routed", "vlan": 1}}) or {"out": []},
    "ifHelper": lambda c: _set_if(c, "helper", c["args"][0]),
    "ifNoHelper": lambda c: _set_if(c, "helper", None),
    "ifAclIn": lambda c: _set_if(c, "aclIn", c["args"][0]),
    "ifAclOut": lambda c: _set_if(c, "aclOut", c["args"][0]),
    "ifNoAclIn": lambda c: _set_if(c, "aclIn", None),
    "ifNoAclOut": lambda c: _set_if(c, "aclOut", None),

    # --- ospf
    "ospfNetwork": lambda c: _ospf_network(c),
    "ospfNetworkClassful": lambda c: _ospf_network_classful(c),
    "ospfNoNetwork": lambda c: _ospf_no_network(c),
    "ospfNoNetworkClassful": lambda c: _ospf_no_network_classful(c),
    "ospfRouterId": lambda c: _ospf_set(c, "rid", c["args"][0]),
    "ospfNoRouterId": lambda c: _ospf_set(c, "rid", None),
    "ospfPassive": lambda c: _ospf_passive(c, True),
    "ospfPassiveDefault": lambda c: _ospf_passive_default(c),
    "ospfNoPassive": lambda c: _ospf_passive(c, False),
    "ospfDefaultOrig": lambda c: _ospf_set(c, "defaultOriginate", True),
    "ospfNoDefaultOrig": lambda c: _ospf_set(c, "defaultOriginate", False),
    "ospfAutoCost": lambda c: _ospf_set(c, "autoCost", int(c["args"][0])),
    "ospfMaxPaths": lambda c: _ospf_set(c, "maxPaths", int(c["args"][0])),
    "ospfDistance": lambda c: _ospf_set(c, "distance", int(c["args"][0])),
    "ospfNssa": lambda c: _ospf_set(c, "nssa", int(c["args"][0])),
    "ospfStub": lambda c: _ospf_set(c, "stub", int(c["args"][0])),
    "ospfVlink": lambda c: _ospf_set(c, "vlinks", [c["args"][1]]),

    # --- eigrp
    "eigrpNetwork": lambda c: _eigrp_network(c),
    "eigrpNetworkClassful": lambda c: _eigrp_network_classful(c),
    "eigrpNoNetwork": lambda c: _eigrp_no_network(c),
    "eigrpNoNetworkClassful": lambda c: _eigrp_no_network_classful(c),
    "eigrpRouterId": lambda c: _eigrp_set(c, "rid", c["args"][0]),
    "eigrpPassive": lambda c: _eigrp_passive(c, True),
    "eigrpPassiveDefault": lambda c: _eigrp_passive_default(c),
    "eigrpNoPassive": lambda c: _eigrp_passive(c, False),
    "eigrpVariance": lambda c: _eigrp_set(c, "variance", int(c["args"][0])),
    "eigrpMaxPaths": lambda c: _eigrp_set(c, "maxPaths", int(c["args"][0])),
    "eigrpNoAutoSummary": lambda c: _eigrp_set(c, "autoSummary", False),
    "eigrpAutoSummary": lambda c: _eigrp_set(c, "autoSummary", True),
    "eigrpStub": lambda c: _eigrp_set(c, "stub", "connected"),
    "eigrpNoStub": lambda c: _eigrp_set(c, "stub", None),

    # --- bgp
    "bgpRouterId": lambda c: _bgp_set(c, "routerId", c["args"][0]),
    "bgpNeighbor": lambda c: _bgp_neighbor(c),
    "bgpNoNeighbor": lambda c: _bgp_no_neighbor(c),
    "bgpNextHopSelf": lambda c: _bgp_set(c, "nextHopSelf", True),
    "bgpNetwork": lambda c: _bgp_network(c),
    "bgpNetworkClassful": lambda c: _bgp_network_classful(c),
    "bgpNoNetwork": lambda c: _bgp_no_network(c),
    "bgpDefaultMetric": lambda c: _bgp_set(c, "defaultMetric", int(c["args"][0])),

    # --- line
    "linePassword": lambda c: _line_password(c),
    "lineNoPassword": lambda c: _line_password(c, None),
    "lineTransportSsh": lambda c: c["dev"]["lineVty"].update(transport="ssh") or {"out": []},
    "lineTransportTelnet": lambda c: c["dev"]["lineVty"].update(transport="telnet") or {"out": []},
    "lineTransportNone": lambda c: c["dev"]["lineVty"].update(transport="none") or {"out": []},
    "lineLogin": lambda c: c["dev"]["lineVty"].update(login=True) or {"out": []},
    "lineNoLogin": lambda c: c["dev"]["lineVty"].update(login=False) or {"out": []},
    "lineLoginLocal": lambda c: c["dev"]["lineVty"].update(loginLocal=True) or {"out": []},

    # --- dhcp pool
    "dhcpNetwork": lambda c: _dhcp_network(c),
    "dhcpNoNetwork": lambda c: _dhcp_network(c, clear=True),
    "dhcpDefRouter": lambda c: _dhcp_field(c, "router", c["args"][0]),
    "dhcpNoDefRouter": lambda c: _dhcp_field(c, "router", None),
    "dhcpDns": lambda c: _dhcp_field(c, "dns", c["args"][0]),
    "dhcpNoDns": lambda c: _dhcp_field(c, "dns", None),
    "dhcpDomain": lambda c: _dhcp_field(c, "domain", c["args"][0]),
    "dhcpLease": lambda c: _dhcp_field(c, "leaseRaw", " ".join(c["args"])),
}


# ---- small config helpers -------------------------------------------------
def _set_hostname(ctx, name):
    dev = ctx["dev"]
    dev["hostname"] = name
    sess = ctx["sess"]
    sess["hostname"] = name          # prompt follows the new name
    return {"out": []}


def _clr_if(ctx, key):
    c = ctx["dev"]["intf"].get(ctx["sess"]["submodeId"])
    if c is not None:
        c.pop(key, None)
    return {"out": []}


def _set_if(ctx, key, val):
    c = _if(ctx["dev"], ctx["sess"])
    if c is not None:
        c[key] = val
    return {"out": []}


def _cfg_interface(ctx):
    dev, tok = ctx["dev"], ctx["args"][0]
    canonical = M.canon_if(tok)
    if not canonical:
        return {"out": ["% Invalid input detected at '^' marker."], "err": True}
    name = M.norm_if(dev, tok)
    if name not in dev["intf"]:
        if not re.match(r"^(GigabitEthernet|FastEthernet|Serial|Loopback|VLAN|Tunnel)", name):
            return {"out": ["% Invalid input detected at '^' marker."], "err": True}
        dev["intf"][name] = {"ip": None, "mask": None, "pref": None, "adminUp": False,
                             "desc": None, "kind": "loopback" if name.startswith("Lo") else "physical",
                             "mtu": 1500, "_created": True}
    return {"mode": "config", "submode": "interface", "submodeId": name}


def _cfg_no_interface(ctx):
    dev, name = ctx["dev"], M.norm_if(ctx["dev"], ctx["args"][0])
    if dev["intf"].get(name, {}).get("_created"):
        del dev["intf"][name]
    return {"out": []}


def _cfg_router_ospf(ctx):
    dev, pid = ctx["dev"], int(ctx["args"][0])
    if not dev.get("ospf"):
        dev["ospf"] = {"pid": pid, "area": 0, "routers": [], "rid": None, "passive": [],
                       "defaultOriginate": False, "distance": 110, "enabled": [], "autoCost": 100}
    elif dev["ospf"]["pid"] != pid:
        return {"out": [f"% OSPF is already running with process id {dev['ospf']['pid']}"], "err": True}
    return {"mode": "config", "submode": "router-ospf", "submodeId": "ospf"}


def _cfg_router_eigrp(ctx):
    dev, asn = ctx["dev"], int(ctx["args"][0])
    if not dev.get("eigrp"):
        dev["eigrp"] = {"as": asn, "networks": [], "rid": None, "passive": [], "variance": 1}
    elif dev["eigrp"]["as"] != asn:
        return {"out": [f"% EIGRP is already running with AS {dev['eigrp']['as']}"], "err": True}
    return {"mode": "config", "submode": "router-eigrp", "submodeId": "eigrp"}


def _cfg_router_bgp(ctx):
    dev, asn = ctx["dev"], int(ctx["args"][0])
    if not dev.get("bgp"):
        dev["bgp"] = {"as": asn, "routerId": M.rid_of(dev) or "0.0.0.0",
                      "neighbors": [], "networks": [], "nextHopSelf": False}
    elif dev["bgp"]["as"] != asn:
        return {"out": [f"% BGP is already running with AS {dev['bgp']['as']}"], "err": True}
    return {"mode": "config", "submode": "router-bgp", "submodeId": "bgp"}


def _cfg_no_router(ctx):
    ctx["dev"]["ospf"] = None
    ctx["dev"]["eigrp"] = None
    return {"out": []}


def _cfg_ip_route(ctx, iface_route: bool):
    dev = ctx["dev"]
    net, mask, target = ctx["args"][0], ctx["args"][1], ctx["args"][2]
    pref = mask_to_prefix(mask)
    if pref < 0:
        return {"out": ["% Invalid input detected at '^' marker."], "err": True}
    if iface_route:
        dev["statics"].append({"net": net, "pref": pref, "iface": M.norm_if(dev, target), "ad": 0})
    else:
        if not is_valid_ip(target):
            return {"out": ["% Invalid input detected at '^' marker."], "err": True}
        dev["statics"].append({"net": net, "pref": pref, "nh": target, "ad": 1})
    return {"out": []}


def _cfg_no_ip_route(ctx):
    dev, net, mask, target = ctx["dev"], ctx["args"][0], ctx["args"][1], ctx["args"][2]
    pref = mask_to_prefix(mask)
    if pref >= 0:
        dev["statics"] = [s for s in dev["statics"]
                          if not (s["net"] == net and s["pref"] == pref
                                  and (s.get("nh") == target or s.get("iface") == target))]
    return {"out": []}


def _cfg_default_gw(ctx):
    dev = ctx["dev"]
    dev["statics"] = [s for s in dev["statics"] if not s.get("defaultGw")]
    dev["statics"].append({"net": "0.0.0.0", "pref": 0, "nh": ctx["args"][0], "ad": 1, "defaultGw": True})
    return {"out": []}


def _cfg_vlan(ctx):
    dev, vid = ctx["dev"], int(ctx["args"][0])
    if not any(v["id"] == vid for v in dev["vlans"]):
        dev["vlans"].append({"id": vid, "name": None, "active": True})
    return {"mode": "config", "submode": "vlan", "submodeId": int(vid)}


def _cfg_no_vlan(ctx):
    ctx["dev"]["vlans"] = [v for v in ctx["dev"]["vlans"] if v["id"] != int(ctx["args"][0])]
    return {"out": []}


def _vlan_name(ctx, name="__keep__"):
    vid = ctx["sess"].get("submodeId")
    try:
        vid = int(vid)
    except (TypeError, ValueError):
        return {"out": ["% VLAN submode not active"], "err": True}
    if name == "__keep__":
        name = ctx["args"][0]
    for v in ctx["dev"]["vlans"]:
        if v["id"] == vid:
            v["name"] = name
    return {"out": []}


def _cfg_acl(ctx, kind):
    dev = ctx["dev"]
    pool = dev["aclStandard"] if kind == "standard" else dev["aclExtended"]
    if not any(a["name"] == ctx["args"][0] for a in pool):
        pool.append({"name": ctx["args"][0], "rules": []})
    return {"mode": "config",
            "submode": "acl-std" if kind == "standard" else "acl-ext",
            "submodeId": ctx["args"][0]}


def _cfg_no_acl(ctx, kind):
    dev = ctx["dev"]
    key = "aclStandard" if kind == "standard" else "aclExtended"
    dev[key] = [a for a in dev[key] if a["name"] != ctx["args"][0]]
    return {"out": []}


def _cfg_line(ctx, kind):
    args = ctx["args"]
    try:
        start = int(args[0])
    except (IndexError, ValueError):
        start = 0
    end = int(args[1]) if len(args) > 1 else start
    return {"mode": "config", "submode": "line", "submodeId": {"kind": kind, "from": start, "to": end}}


def _line_password(ctx, value="__keep__"):
    dev = ctx["dev"]
    if value == "__keep__":
        value = ctx["args"][0]
    if isinstance(ctx["sess"]["submodeId"], dict) and ctx["sess"]["submodeId"]["kind"] == "vty":
        dev["lineVty"]["password"] = value
    return {"out": []}


def _cfg_dhcp_pool(ctx):
    dev = ctx["dev"]
    if not dev.get("dhcp"):
        dev["dhcp"] = {"pools": [], "excluded": []}
    dev["dhcp"]["pools"].append({"name": ctx["args"][0], "net": None, "pref": 24,
                                 "router": None, "dns": None, "lease": 1})
    return {"mode": "config", "submode": "ip", "submodeId": ctx["args"][0]}


def _cfg_no_dhcp_pool(ctx):
    if ctx["dev"].get("dhcp"):
        ctx["dev"]["dhcp"]["pools"] = [p for p in ctx["dev"]["dhcp"]["pools"]
                                       if p["name"] != ctx["args"][0]]
    return {"out": []}


def _cfg_dhcp_excl(ctx):
    dev = ctx["dev"]
    if not dev.get("dhcp"):
        dev["dhcp"] = {"pools": [], "excluded": []}
    low = ctx["args"][0]
    high = ctx["args"][1] if len(ctx["args"]) > 1 else low
    dev["dhcp"]["excluded"].append({"low": low, "high": high})
    return {"out": []}


def _cfg_no_dhcp_excl(ctx):
    if ctx["dev"].get("dhcp"):
        ctx["dev"]["dhcp"]["excluded"] = []
    return {"out": []}


def _cfg_user(ctx, name, secret):
    ctx["dev"]["users"].append({"name": name, "secret": secret})
    return {"out": []}


def _cfg_no_user(ctx):
    ctx["dev"]["users"] = [u for u in ctx["dev"]["users"] if u["name"] != ctx["args"][0]]
    return {"out": []}


def _cfg_do(ctx):
    tmp = {"hostname": ctx["dev"]["hostname"], "mode": "privileged",
           "submode": None, "submodeId": None, "history": []}
    res = run_command(ctx["topo"], ctx["dev"]["hostname"], tmp, ctx["args"][0])
    return {"out": res.get("out", [])}


def _if_ip(ctx):
    c = _if(ctx["dev"], ctx["sess"])
    if c is None:
        return {"out": ["% Interface not present"], "err": True}
    ip, mask = ctx["args"][0], ctx["args"][1]
    pref = mask_to_prefix(mask)
    if pref < 0:
        return {"out": ["% Invalid input detected at '^' marker."], "err": True}
    c.update(ip=ip, mask=mask, pref=pref)
    return {"out": []}


def _clear_ip(ctx):
    c = _if(ctx["dev"], ctx["sess"])
    if c is not None:
        c.update(ip=None, mask=None, pref=None)
    return {"out": []}


def _if_ospf(ctx):
    dev, name = ctx["dev"], ctx["sess"]["submodeId"]
    if not dev.get("ospf"):
        dev["ospf"] = {"pid": int(ctx["args"][0]), "area": int(ctx["args"][1]), "routers": [],
                       "rid": None, "passive": [], "defaultOriginate": False,
                       "distance": 110, "enabled": [], "autoCost": 100}
    c = dev["intf"].get(name)
    if c is not None:
        c["ospfIf"] = True
        c["ospfIfArea"] = int(ctx["args"][1])
    if name not in dev["ospf"]["enabled"]:
        dev["ospf"]["enabled"].append(name)
    return {"out": []}


def _if_no_ospf(ctx):
    dev, name = ctx["dev"], ctx["sess"]["submodeId"]
    if dev.get("ospf"):
        dev["ospf"]["enabled"] = [n for n in dev["ospf"]["enabled"] if n != name]
    c = dev["intf"].get(name)
    if c is not None:
        c["ospfIf"] = False
        c["ospfIfArea"] = None
    return {"out": []}


def _if_summary(ctx):
    c = _if(ctx["dev"], ctx["sess"])
    if c is not None:
        c["summary"] = {"ip": ctx["args"][0], "pref": mask_to_prefix(ctx["args"][1])}
    return {"out": []}


def _sw_mode(ctx, mode):
    dev = ctx["dev"]
    name = ctx["sess"]["submodeId"]
    cur = dev["vlanPorts"].get(name) or {}
    dev["vlanPorts"][name] = {"mode": mode, "vlan": cur.get("vlan", 1)}
    return {"out": []}


def _sw_vlan(ctx, vid):
    dev = ctx["dev"]
    name = ctx["sess"]["submodeId"]
    cur = dev["vlanPorts"].get(name) or {}
    dev["vlanPorts"][name] = {"mode": "access", "vlan": vid,
                              "native": cur.get("native")}
    return {"out": []}


def _sw_native(ctx, vid):
    dev = ctx["dev"]
    name = ctx["sess"]["submodeId"]
    cur = dev["vlanPorts"].get(name) or {}
    dev["vlanPorts"][name] = {"mode": "trunk", "vlan": cur.get("vlan", 1), "native": vid}
    return {"out": []}


def _ospf_network(ctx):
    dev = ctx["dev"]
    pref = wild_to_prefix(ctx["args"][1])
    if pref < 0:
        return {"out": ["% Invalid input detected at '^' marker."], "err": True}
    area = int(ctx["args"][2])
    net = net_addr(ctx["args"][0], pref)
    dev["ospf"]["routers"].append({"net": net, "pref": pref, "area": area,
                                   "wild": pref_to_wild(pref)})
    dev["ospf"]["area"] = area
    return {"out": []}


def _ospf_network_classful(ctx):
    dev = ctx["dev"]
    parsed = parse_ip(ctx["args"][0])
    if not parsed:
        return {"out": ["% Invalid input detected at '^' marker."], "err": True}
    ip, pref = parsed
    area = int(ctx["args"][1])
    dev["ospf"]["routers"].append({"net": net_addr(ip, pref), "pref": pref,
                                   "area": area, "wild": pref_to_wild(pref)})
    dev["ospf"]["area"] = area
    return {"out": []}


def _ospf_no_network(ctx):
    dev = ctx["dev"]
    pref = wild_to_prefix(ctx["args"][1])
    net = net_addr(ctx["args"][0], pref) if pref >= 0 else ctx["args"][0]
    dev["ospf"]["routers"] = [r for r in dev["ospf"]["routers"]
                              if not (r["net"] == net and r["pref"] == pref)]
    return {"out": []}


def _ospf_no_network_classful(ctx):
    parsed = parse_ip(ctx["args"][0])
    if parsed:
        ip, pref = parsed
        ctx["dev"]["ospf"]["routers"] = [
            r for r in ctx["dev"]["ospf"]["routers"]
            if not (r["net"] == net_addr(ip, pref) and r["pref"] == pref)]
    return {"out": []}


def _ospf_set(ctx, key, val):
    ctx["dev"]["ospf"][key] = val
    return {"out": []}


def _ospf_passive(ctx, enable):
    dev, name = ctx["dev"], M.norm_if(ctx["dev"], ctx["args"][0])
    passive = dev["ospf"].setdefault("passive", [])
    if enable:
        if name not in passive:
            passive.append(name)
    else:
        dev["ospf"]["passive"] = [n for n in passive if n != name and ctx["args"][0] != "default"]
    return {"out": []}


def _ospf_passive_default(ctx):
    ctx["dev"]["ospf"]["passive"] = list(ctx["dev"]["intf"].keys())
    return {"out": []}


def _eigrp_network(ctx):
    dev = ctx["dev"]
    pref = wild_to_prefix(ctx["args"][1])
    if pref < 0:
        return {"out": ["% Invalid input detected."], "err": True}
    dev["eigrp"]["networks"].append({"net": net_addr(ctx["args"][0], pref), "pref": pref,
                                     "wild": pref_to_wild(pref)})
    return {"out": []}


def _eigrp_network_classful(ctx):
    parsed = parse_ip(ctx["args"][0])
    ip, pref = parsed
    ctx["dev"]["eigrp"]["networks"].append({"net": net_addr(ip, pref), "pref": pref,
                                            "wild": pref_to_wild(pref)})
    return {"out": []}


def _eigrp_no_network(ctx):
    pref = wild_to_prefix(ctx["args"][1])
    net = net_addr(ctx["args"][0], pref) if pref >= 0 else ctx["args"][0]
    ctx["dev"]["eigrp"]["networks"] = [
        n for n in ctx["dev"]["eigrp"]["networks"] if not (n["net"] == net and n["pref"] == pref)]
    return {"out": []}


def _eigrp_no_network_classful(ctx):
    parsed = parse_ip(ctx["args"][0])
    if parsed:
        ip, pref = parsed
        ctx["dev"]["eigrp"]["networks"] = [
            n for n in ctx["dev"]["eigrp"]["networks"]
            if not (n["net"] == net_addr(ip, pref) and n["pref"] == pref)]
    return {"out": []}


def _eigrp_set(ctx, key, val):
    ctx["dev"]["eigrp"][key] = val
    return {"out": []}


def _eigrp_passive(ctx, enable):
    dev, name = ctx["dev"], M.norm_if(ctx["dev"], ctx["args"][0])
    passive = dev["eigrp"].setdefault("passive", [])
    if enable:
        if name not in passive:
            passive.append(name)
    else:
        dev["eigrp"]["passive"] = [n for n in passive if n != name]
    return {"out": []}


def _eigrp_passive_default(ctx):
    ctx["dev"]["eigrp"]["passive"] = list(ctx["dev"]["intf"].keys())
    return {"out": []}


def _bgp_set(ctx, key, val):
    ctx["dev"]["bgp"][key] = val
    return {"out": []}


def _bgp_neighbor(ctx):
    ip, remote_as = ctx["args"][0], int(ctx["args"][1])
    bgp = ctx["dev"]["bgp"]
    peers = [n for n in bgp["neighbors"] if n["ip"] != ip]   # re-adding replaces
    peers.append({"ip": ip, "pref": 24, "remoteAs": remote_as})
    bgp["neighbors"] = peers
    return {"out": []}


def _bgp_no_neighbor(ctx):
    ctx["dev"]["bgp"]["neighbors"] = [n for n in ctx["dev"]["bgp"]["neighbors"]
                                      if n["ip"] != ctx["args"][0]]
    return {"out": []}


def _bgp_network(ctx):
    pref = mask_to_prefix(ctx["args"][1])
    if pref < 0:
        return {"out": ["% Invalid input detected."], "err": True}
    ctx["dev"]["bgp"]["networks"].append({"net": net_addr(ctx["args"][0], pref), "pref": pref})
    return {"out": []}


def _bgp_network_classful(ctx):
    parsed = parse_ip(ctx["args"][0])
    ip, pref = parsed
    ctx["dev"]["bgp"]["networks"].append({"net": net_addr(ip, pref), "pref": pref})
    return {"out": []}


def _bgp_no_network(ctx):
    pref = mask_to_prefix(ctx["args"][1])
    net = net_addr(ctx["args"][0], pref)
    ctx["dev"]["bgp"]["networks"] = [n for n in ctx["dev"]["bgp"]["networks"]
                                     if not (n["net"] == net and n["pref"] == pref)]
    return {"out": []}


def _dhcp_network(ctx, clear=False):
    pool = _pool(ctx["dev"], ctx["sess"])
    if pool:
        if clear:
            pool["net"] = None
        else:
            pool["net"] = ctx["args"][0]
            pool["pref"] = mask_to_prefix(ctx["args"][1])
    return {"out": []}


def _dhcp_field(ctx, key, val):
    pool = _pool(ctx["dev"], ctx["sess"])
    if pool:
        pool[key] = val
    return {"out": []}


# --------------------------------------------------------------- entry point
def _run_command(topo: dict, hostname: str, sess: dict, raw_line: str) -> dict:
    line = raw_line.strip()
    if not line:
        return {"out": []}
    dev = M.by_name(topo, hostname)
    if dev is None:
        return {"out": ["% device not found"], "err": True}

    if re.fullmatch(r"(exit|quit)", line, re.I):
        if sess["mode"] == "config" and sess.get("submode"):
            return {"mode": "config", "submode": None, "submodeId": sess["submodeId"]}
        if sess["mode"] == "config":
            return {"mode": "privileged", "submode": None, "submodeId": None}
        if sess["mode"] == "privileged":
            return {"mode": "user", "submode": None, "submodeId": None}
        return {"out": ["% Press ENTER to get started"]}

    if re.fullmatch(r"end", line, re.I):
        return {"mode": "privileged", "submode": None, "submodeId": None}

    tokens = tokenize(line)
    first = tokens[0]["s"].lower()

    if sess["mode"] == "user" and expand(first) == "enable":
        return {"mode": "privileged", "submode": None, "submodeId": None}

    mode = sess["mode"]
    sub = None
    if mode == "config":
        sub = {
            "interface": "interface", "router-ospf": "router-ospf",
            "router-eigrp": "router-eigrp", "router-bgp": "router-bgp",
            "line": "line", "vlan": "vlan", "ip": "ip",
            "acl-std": "acl", "acl-ext": "acl",
        }.get(sess.get("submode"))

    patterns = cmds_for("config" if mode == "config" else mode, sub)
    if mode == "config" and sess.get("submode") in ("acl-std", "acl-ext"):
        patterns = [(["permit", ":rest"], "__acl"), (["deny", ":rest"], "__acl"),
                    (["no", ":rest"], "__aclNo"), (["no"], "__aclNo"),
                    (["exit"], "__exit_ac"), (["end"], "__end_ac")] + patterns

    if any(t["s"] == "?" for t in tokens):
        return {"out": help_for(tokens, sess, patterns)}

    handler, args = match_command(tokens, patterns)
    if handler is None:
        return _invalid(line, tokens, patterns)
    if handler == "__acl":
        return acl_rule({"topo": topo, "dev": dev, "sess": sess}, _merged_acl_tokens(tokens))
    if handler in ("__aclNo",):
        return acl_rule({"topo": topo, "dev": dev, "sess": sess}, tokens)
    if handler == "__exit_ac":
        return {"mode": "config", "submode": None, "submodeId": sess.get("submodeId")}
    if handler == "__end_ac":
        return {"mode": "privileged", "submode": None, "submodeId": None}

    fn = HANDLERS.get(handler)
    if fn is None:
        return {"out": [f'% " {line} " is not a valid command'], "err": True}

    ctx = {"topo": topo, "dev": dev, "sess": sess, "args": args,
           "tokens": tokens, "line": line}
    result = fn(ctx) or {}
    if result.get("err"):
        return result
    out = result.get("out", [])
    res = {"out": out}
    if "mode" in result:
        res.update(mode=result["mode"], submode=result.get("submode"),
                   submodeId=result["submodeId"] if "submodeId" in result
                   else sess.get("submodeId"))
    return res


def _merged_acl_tokens(tokens):
    """permit/deny handlers want the whole line including the action word."""
    return tokens


def _invalid(line: str, tokens: list[dict], patterns) -> dict:
    best, caret_at = 0, len(line)
    for pat, _ in patterns:
        matched = 0
        for i, raw in enumerate(pat):
            body = raw.strip("{}")
            if body.startswith(":") or body == ":rest":
                break
            if i >= len(tokens):
                break
            tok = expand(tokens[i]["s"].lower())
            if tok == body.lower() or body.lower().startswith(tok):
                matched += 1
            else:
                break
        if matched > best:
            best = matched
            caret_at = tokens[matched]["i"] if matched < len(tokens) else len(line)
    return {"out": ["% Invalid input detected at '^' marker."], "err": True, "caret": caret_at}


# ------------------------------------------------------------ output filters
_FILTERS = {"include": "include", "exclude": "exclude", "begin": "begin",
            "section": "section", "count": "count"}


def _apply_filter(lines, kind, pattern):
    try:
        rx = re.compile(pattern)
    except re.error:
        return None
    if kind == "include":
        return [l for l in lines if rx.search(l)]
    if kind == "exclude":
        return [l for l in lines if not rx.search(l)]
    if kind == "begin":
        for i, l in enumerate(lines):
            if rx.search(l):
                return lines[i:]
        return []
    if kind == "section":
        blocks, cur = [], []
        for l in lines:
            if cur and l[:1] not in (" ", "\t"):
                blocks.append(cur); cur = []
            cur.append(l)
        if cur:
            blocks.append(cur)
        out = []
        for blk in blocks:
            if any(rx.search(l) for l in blk):
                out += [l for l in blk if l.strip() != "!"]
        return out
    return lines


def run_command(topo: dict, hostname: str, sess: dict, raw_line: str) -> dict:
    """Run a command, honouring IOS output modifiers: `| include|exclude|
    begin|section|count <regex>` (any unambiguous prefix, e.g. `| i`, `| sec`)."""
    if "|" not in raw_line or "?" in raw_line:
        return _run_command(topo, hostname, sess, raw_line)
    base, _, tail = raw_line.partition("|")
    parts = tail.strip().split(None, 1)
    if not parts:
        return {"out": ["% Incomplete command."], "err": True}
    word = parts[0].lower()
    kinds = [k for k in _FILTERS if k.startswith(word)]
    if not kinds:
        return {"out": ["% Invalid input detected at '^' marker."], "err": True}
    kind = kinds[0]
    if len(parts) < 2:
        return {"out": ["% Incomplete command."], "err": True}
    pattern = parts[1].strip()
    res = _run_command(topo, hostname, sess, base)
    if res.get("err") or "out" not in res:
        return res
    if kind == "count":
        rx_lines = _apply_filter(res["out"], "include", pattern)
        n = len(rx_lines) if rx_lines is not None else 0
        res["out"] = [f"Number of lines which match regexp = {n}"]
        return res
    filtered = _apply_filter(res["out"], kind, pattern)
    if filtered is None:
        return {"out": ["% Invalid regular expression"], "err": True}
    res["out"] = filtered
    return res
__KC_EOF_7f3a91__
write_file 'engine/render.py' <<'__KC_EOF_7f3a91__'
"""IOS-style 'show' output rendering, all derived from live device state."""
from __future__ import annotations

from .net import (
    in_subnet, int_to_ip, ip_to_int, mask_to_prefix, net_addr, net_of,
    prefix_to_mask,
)
from . import model as M


def _pad(text, width):
    text = str(text)
    return (text + " " * width)[:width]


def _lpad(text, width):
    text = str(text)
    return (" " * width + text)[-width:]


# ------------------------------------------------------------------- version
def show_version(dev):
    is_sw = dev.get("role") == "switch"
    kind = "Virtual Ethernet Switch" if is_sw else "Virtual Router"
    model = "C9300-24T (X86) processor with 1633452K/6147K bytes of memory." if is_sw \
        else "ISR4331/K9 (1RU) processor with 1796239K/6147K bytes of memory."
    return [
        "Cisco IOS XE Software, Version 17.09.04a",
        f"Cisco IOS Software [Cupertino], {kind} Software (X86_64_LINUX_IOSD-UNIVERSALK9-M), "
        "Version 17.9.4a, RELEASE SOFTWARE (fc2)",
        "Copyright (c) 1986-2023 by Cisco Systems, Inc.",
        "CCNP-NetSim virtual instance",
        "",
        f"{dev['hostname']} uptime is 4 days, 2 hours, 17 minutes",
        "System returned to ROM by reload",
        'System image file is "bootflash:cat9k_iosxe.17.09.04a.SPA.bin"',
        "",
        f"cisco {model}",
        "Processor board ID CCNPNSIM0001",
        "4 Gigabit Ethernet interfaces",
        "32768K bytes of non-volatile configuration memory.",
        "8388608K bytes of physical memory.",
        "Configuration register is 0x2102",
    ]


def _ifarea(dev, name):
    """Area of this interface (its own `ip ospf N area A` or matching network
    statement), falling back to the process default."""
    a = M.iface_area(dev, name)
    return a if a is not None else dev["ospf"].get("area", 0)


# --------------------------------------------------------------- ip int brief
def show_ip_int_brief(dev):
    rows = ["Interface              IP-Address      OK? Method Status                Protocol"]
    for name, c in dev["intf"].items():
        if name.startswith(("Lo", "vlan", "Vlan")) and not c.get("ip"):
            continue
        if name.startswith("e") and c.get("kind") == "mgmt" and not c.get("ip"):
            continue
        ip = c.get("ip") or "unassigned"
        method = "manual" if c.get("ip") else "unset"
        status = "up" if c.get("adminUp") else "administratively down"
        proto = "up" if c.get("adminUp") else "down"
        rows.append(_pad(name, 23) + _pad(ip, 16) + "YES "
                    + _pad(method, 22) + _pad(status, 22) + proto)
    return rows


# ----------------------------------------------------------------- interfaces
def show_interface(dev, name):
    if not name:
        return [ln for n in dev["intf"] for ln in _iface_block(dev, n)]
    resolved = M.norm_if(dev, name)
    if resolved not in dev["intf"]:
        return ["% Invalid input detected at '^' marker."]
    return _iface_block(dev, resolved)


def _iface_block(dev, name):
    c = dev["intf"][name]
    up = c.get("adminUp")
    speed = "1000" if name.startswith("Gig") else "100" if name.startswith("Fa") else "1544"
    mtu = c.get("mtu") or 1500
    bw = "1000000" if name.startswith("Gig") else "1544" if name.startswith("Serial") else "100000"
    return [
        f"{name} is {'up' if up else 'administratively down'}, "
        f"line protocol is {'up' if (up and c.get('ip')) else 'down'}",
        f"  Hardware is {'Loopback' if name.startswith('Lo') else 'WIC-2T serial' if name.startswith('Serial') else 'iGbE'}",
        f"  Description: {c.get('desc') or ''}",
        f"  Internet address is {c['ip']}/{c['pref']}" if c.get("ip") else "  Internet address is unassigned",
        f"  MTU {mtu} bytes, BW {bw} Kbit/sec, DLY 10 usec,",
        "     reliability 255/255, txload 1/255, rxload 1/255",
        f"  Encapsulation {'HDLC' if name.startswith('Serial') else 'ARPA'}, loopback not set",
        "  Keepalive set (10 sec)",
        f"  Full-duplex, {speed}{'Kbit' if name.startswith('Serial') else 'Mb/s'}, media type is RJ45",
        "  output flow-control is unsupported, input flow-control is unsupported",
        "  ARP type: ARPA, ARP Timeout 04:00:00",
        "  Last input 00:00:00, output 00:00:00, output hang never",
        '  Last clearing of "show interface" counters never',
        "  Input queue: 0/75/0/0 (size/max/drops/flushes); Total output drops: 0",
        "  Queueing strategy: fifo",
        "  Output queue: 0/40 (size/max)",
        "  5 minute input rate 0 bits/sec, 0 packets/sec",
        "  5 minute output rate 0 bits/sec, 0 packets/sec",
        "     0 packets input, 0 bytes, 0 no buffer",
        "     0 input errors, 0 CRC, 0 frame, 0 overrun, 0 ignored",
        "     0 output errors, 0 collisions, 0 interface resets",
        "     0 unknown protocol drops",
    ]


# ---------------------------------------------------------------------- OSPF
REASONS = {
    "AREA": "area mismatch",
    "MTU": "MTU mismatch (use ip ospf mtu-ignore)",
    "RID": "router-id conflict",
    "PASSIVE": "passive interface suppresses hellos",
    "NO_OSPF": "neighbor not running OSPF",
    "DUP_IP": "duplicate IP address",
    "HELLO": "hello/dead interval mismatch",
}


def show_ospf_neighbors(topo, dev):
    if not dev.get("ospf"):
        return ["% OSPF is not enabled"]
    nbrs = M.ospf_neighbors(topo, dev)
    out = ["Neighbor ID     Pri   State           Dead Time   Address         Interface"]
    for n in nbrs:
        if n["state"] == "FULL":
            state = "FULL/" + n["role"].rjust(7) if n["role"] != "-" else "FULL/  -"
        else:
            state = "DOWN/   -"
        out.append(_pad(n["nbrRid"], 16) + str(n.get("prio", 1)).ljust(4)
                   + _pad(state, 16)
                   + _pad(n["dead"], 12) + _pad(n["nbrIp"], 16) + n["iface"])
    if not nbrs:
        out.append("")
    bad = next((n for n in nbrs if n["state"] != "FULL"), None)
    if bad:
        why = REASONS.get(bad["reason"], "adjacency failed")
        out += ["", f"%OSPF-5-ADJCHG: Neighbor {bad['nbrRid']} on {bad['iface']} "
                     f"stuck DOWN ({why})"]
    return out


def show_ospf_int_brief(topo, dev):
    if not dev.get("ospf"):
        return ["% OSPF is not enabled"]
    out = ["Interface              PID   Area            IP Address/Mask    Cost  State Nbrs F/C"]
    nbrs = M.ospf_neighbors(topo, dev)
    for name, c in dev["intf"].items():
        if not c.get("ip"):
            continue
        matched = any(in_subnet(c["ip"], r["net"], r["pref"]) for r in dev["ospf"]["routers"])
        enabled = matched or name in dev["ospf"]["enabled"] or c.get("ospfIf")
        if not enabled and not name.startswith("Lo"):
            continue
        passive = name.startswith("Lo") or name in dev["ospf"].get("passive", []) or c.get("ospfPassive")
        full = sum(1 for n in nbrs if n["iface"] == name and n["state"] == "FULL")
        out.append(_pad(name, 23) + _pad(dev["ospf"]["pid"], 6)
                   + _pad(_ifarea(dev, name), 16)
                   + _pad(f"{c['ip']}/{c['pref']}", 19)
                   + _pad(c.get("ospfCost") or 1, 6)
                   + ("PASSIVE " if passive else "DR      ")
                   + f"  {full}/{full}")
    return out


def show_ospf_interface(topo, dev, only=None):
    if not dev.get("ospf"):
        return ["% OSPF is not enabled"]
    nbrs = M.ospf_neighbors(topo, dev)
    out = []
    for name, c in dev["intf"].items():
        if only and name != only:
            continue
        if not c.get("ip") or (name.startswith("e") and c.get("kind") == "mgmt"):
            continue
        matched = any(in_subnet(c["ip"], r["net"], r["pref"]) for r in dev["ospf"]["routers"])
        if not matched and name not in dev["ospf"]["enabled"] and not name.startswith("Lo"):
            continue
        here = [n for n in nbrs if n["iface"] == name]
        passive = name.startswith("Lo") or name in dev["ospf"].get("passive", []) or c.get("ospfPassive")
        out += [
            f"{name} is {'up' if c.get('adminUp') else 'administratively down'}, "
            f"line protocol is {'up' if c.get('adminUp') else 'down'}",
            f"  Internet Address {c['ip']}/{c['pref']}"
            + (f", Area {_ifarea(dev, name)}, Attached via Interface Enable" if c.get("ospfIf")
               else f", Area {_ifarea(dev, name)}, Attached via Network Statement"),
            f"  Process ID {dev['ospf']['pid']}, Router ID {M.rid_of(dev) or '0.0.0.0'}, "
            f"Network Type {'POINT_TO_POINT' if c.get('ospfNet') == 'point-to-point' else 'BROADCAST'}",
            f"  Cost: {c.get('ospfCost') or 1}, Transmit Delay is 1 sec, "
            f"State {'LOOPBACK' if passive else (here[0]['role'].strip() if here else 'DR')}, "
            f"Priority {c.get('ospfPrio') if c.get('ospfPrio') is not None else (0 if passive else 1)}",
            f"  Timer intervals configured, Hello {c.get('ospfHello') or 10}, "
            f"Dead {(c.get('ospfHello') or 10) * 4}, Wait 40, Retransmit 5",
            "  Hello due in 00:00:03",
            "  Index 1/1, flood queue length 0",
            "  Next 0x0(0)/0x0(0)",
            "  Last flood scan length is 1, maximum is 1",
            "  Last flood scan time is 0 msec, maximum is 0 msec",
            f"  Neighbor Count is {len(here)}, Adjacent neighbor count is "
            f"{sum(1 for n in here if n['state'] == 'FULL')}",
            "  Suppress hello for 0 neighbor(s)",
            "",
        ]
    return out


def show_ospf_db(dev):
    if not dev.get("ospf"):
        return ["% OSPF is not enabled"]
    area = dev["ospf"].get("area", 0)
    rid = M.rid_of(dev) or "0.0.0.0"
    out = [f"            OSPF Router with ID ({rid}) (Process ID {dev['ospf']['pid']})", ""]
    if dev["ospf"]["routers"]:
        out += [f"                Router Link States (Area {area})", "",
                "Link ID         ADV Router      Age         Seq#       Checksum Link count"]
        for _ in dev["ospf"]["routers"]:
            out.append(_pad(rid, 16) + _pad(rid, 16) + _pad("34", 12)
                       + _pad("0x80000005", 11) + "0xA3F1" + "    1")
        out += ["", f"                Net Link States (Area {area})", "",
                "Link ID         ADV Router      Age         Seq#       Checksum"]
        for r in dev["ospf"]["routers"]:
            out.append(_pad(r["net"], 16) + _pad(rid, 16) + _pad("34", 12)
                       + _pad("0x80000003", 11) + "0x77C2")
        out.append("")
    return out


def show_ospf_process(dev):
    if not dev.get("ospf"):
        return ["% OSPF is not enabled"]
    o = dev["ospf"]
    return [
        f" Routing Process \"ospf {o['pid']}\" with ID {M.rid_of(dev) or '0.0.0.0'}",
        " Start time: 00:00:12.188, Time elapsed: 4d02h",
        " Supports only single TOS(TOS0) routes",
        " Supports opaque LSA",
        " Supports Link-local Signaling (LLS)",
        " Supports area transit capability",
        " Router is not originating router-LSAs with maximum metric",
        " Initial SPF schedule delay 5000 msecs",
        " Minimum hold time between two consecutive SPFs 10000 msecs",
        " Maximum wait time between two consecutive SPFs 10000 msecs",
        " Incremental-SPF disabled",
        " Minimum LSA interval 5 secs",
        " Number of external LSA 0. Checksum Sum 0x000000",
        " Number of areas in this router is 1. 1 normal 0 stub 0 nssa",
        f" Area {o.get('area', 0)}",
        f"     Number of interfaces in this area is "
        f"{sum(1 for c in dev['intf'].values() if c.get('ip'))}",
        "     Area has no authentication",
        "     It is a normal area",
        "     SPF algorithm last executed 00:12:31.124 ago",
        "     SPF algorithm executed 8 times",
        "     Reference bandwidth unit is 100 mbps",
        "     Number of LSA 3. Checksum Sum 0x00E635",
        "     Number of DCbitless LSA 0",
        "     Number of indication LSA 0",
        "     Number of DoNotAge LSA 0",
        "     Flood list length 0",
    ]


# --------------------------------------------------------------- show ip route
def show_ip_route(topo, dev, filter_ip=None):
    routes = M.routing_table(topo, dev)
    out = [
        "Codes: L - local, C - connected, S - static, R - RIP, M - mobile, B - BGP",
        "       D - EIGRP, EX - EIGRP external, O - OSPF, IA - OSPF inter area",
        "       N1 - OSPF NSSA external type 1, N2 - OSPF NSSA external type 2",
        "       E1 - OSPF external type 1, E2 - OSPF external type 2",
        "       i - IS-IS, su - IS-IS summary, L1 - IS-IS level-1, L2 - IS-IS level-2",
        "       ia - IS-IS inter area, * - candidate default, U - per-user static route",
        "",
    ]
    default = next((r for r in routes if r["pref"] == 0), None)
    out += [f"Gateway of last resort is {default['viaNh'] if default else 'not set'}", ""]

    if filter_ip:
        best = M.lookup_route(topo, dev, filter_ip)
        if not best:
            return ["% Subnet not in table"]
        if best["source"] == "connected":
            via = f"directly connected, {best['iface']}"
        elif best.get("viaNh"):
            via = f"[{best['ad']}/{best['metric']}] via {best['viaNh']}"
            if best.get("iface"):
                via += f", {best['iface']}"
        else:
            via = ""
        out += [f"Routing entry for {best['net']}/{best['pref']}",
                f"  Known via \"{best['source']}\", distance {best['ad']}, "
                f"metric {best['metric']}, type intra area",
                "  Routing Descriptor Blocks:",
                f"  * {via}"]
        return out

    ordered = sorted(routes, key=lambda r: (ip_to_int(r["net"]), -r["pref"]))
    for r in ordered:
        if r["source"] == "connected":
            via = f"is directly connected, {r['iface']}"
        elif r.get("viaNh"):
            via = f"[{r['ad']}/{r['metric']}] via {r['viaNh']}"
            if r.get("iface"):
                via += f", {r['iface']}"
        else:
            via = ""
        code = r["code"]
        out.append(_pad(code, 6) + f"{r['net']}/{r['pref']} {via}")
    if not ordered:
        out.append("      (empty table)")
    return out


def show_ip_route_filtered(topo, dev, proto):
    codes = {"ospf": ("O ",), "eigrp": ("D ",), "bgp": ("B ",),
             "static": ("S ", "S*"), "connected": ("C ",)}
    table = M.routing_table(topo, dev)
    rows = []
    for r in sorted(table, key=lambda r: (ip_to_int(r["net"]), -r["pref"])):
        if r["source"] != proto:
            continue
        if r["source"] == "connected":
            via = f"is directly connected, {r['iface']}"
        elif r.get("viaNh"):
            via = f"[{r['ad']}/{r['metric']}] via {r['viaNh']}"
            if r.get("iface"):
                via += f", {r['iface']}"
        else:
            via = ""
        rows.append(_pad(r["code"], 6) + f"{r['net']}/{r['pref']} {via}")
    label = codes[proto][0].strip()
    out = [f"Codes: {label} - {proto}", "",
           "Gateway of last resort is not set", ""]
    return out + (rows or [""])


def show_ip_protocols(topo, dev):
    out = ["*** IP Routing is NSF aware ***", "",
           'Routing Protocol is "application"', "  Routing for Networks:", "",
           'Routing Protocol is "connected"']
    if dev.get("ospf"):
        o = dev["ospf"]
        nets = "\n    ".join(f"{r['net']} {r.get('wild', prefix_to_mask(r['pref']))} {r['area']}"
                             for r in o["routers"])
        passive = "\n    ".join(o.get("passive", [])) or "none"
        out += ["", f'Routing Protocol is "ospf {o["pid"]}"',
                "  Outgoing update filter list for all interfaces is not set",
                f"  Router ID {M.rid_of(dev) or '0.0.0.0'}",
                "  Number of areas in this router is 1. 1 normal 0 stub 0 nssa",
                "  Maximum path: 4",
                "  Routing for Networks:",
                f"    {nets}",
                "  Passive Interface(s):",
                f"    {passive}",
                "  Routing Information Sources:",
                "    Gateway         Distance      Last Update",
                "    0.0.0.0              110      00:03:14",
                "  Distance: (default is 110)"]
    return out


# --------------------------------------------------------------------- EIGRP
def show_eigrp_neighbors(topo, dev):
    if not dev.get("eigrp"):
        return [" % EIGRP is not enabled"]
    asn = dev["eigrp"]["as"]
    nbrs = M.eigrp_neighbors(topo, dev)
    out = [f"EIGRP-IPv4 Neighbors for AS({asn})",
           "H   Address                 Interface              Hold Uptime   SRTT   RTO  Q  Seq",
           "                                                   (sec)         (ms)       Cnt Num"]
    for i, n in enumerate(nbrs):
        out.append(f"{i + 1}   " + _pad(n["nbrIp"], 24) + _pad(n["iface"], 23)
                   + n["hold"] + " " + n["uptime"] + _lpad(n["srtt"], 7)
                   + _lpad(n["rto"], 6) + f"  {n['q']}  {n['seq']}")
    if not nbrs:
        out.append("")
    return out


def show_eigrp_topology(topo, dev):
    if not dev.get("eigrp"):
        return ["% EIGRP is not enabled"]
    out = [f"EIGRP-IPv4 Topology Table for AS({dev['eigrp']['as']})/ID({M.rid_of(dev) or '0.0.0.0'})",
           "Codes: P - Passive, A - Active, U - Update, Q - Query, R - Reply,",
           "       r - Reply status, s - sia status", ""]
    seen = set()
    for r in M.routing_table(topo, dev):
        if r["source"] == "connected":
            out += [f"P {r['net']}/{r['pref']}, 1 successors, FD is 0",
                    f"        via Connected, {r['iface']}"]
        elif r["source"] == "eigrp" and f"{r['net']}/{r['pref']}" not in seen:
            seen.add(f"{r['net']}/{r['pref']}")
            out += [f"P {r['net']}/{r['pref']}, 1 successors, FD is {r['metric']}",
                    f"        via {r['viaNh']} ({r['metric']}/0), {r['iface']}"]
    return out


# ----------------------------------------------------------------------- BGP
def show_bgp_summary(topo, dev):
    if not dev.get("bgp"):
        return ["% BGP not active"]
    b = dev["bgp"]
    out = [f"BGP router identifier {b.get('routerId') or M.rid_of(dev) or '0.0.0.0'}, "
           f"local AS number {b['as']}",
           "BGP table version is 3, main routing table version 3", "",
           "Neighbor        V           AS MsgRcvd MsgSent   TblVer  InQ OutQ Up/Down  State/PfxRcd"]
    for n in b["neighbors"]:
        up = M.bgp_session_up(topo, dev, n) is not None
        out.append(_pad(n["ip"], 16) + "4 " + _lpad(n["remoteAs"], 12)
                   + "      12      12        3    0    0 "
                   + ("00:04:22" if up else "never   ") + " " + ("1" if up else "Idle"))
    out += ["", f"Total number of neighbors {len(b['neighbors'])}"]
    return out


# --------------------------------------------------------------------- VLANs
def show_vlan(dev):
    out = ["VLAN Name                             Status    Ports"]
    vlans = [{"id": 1, "name": "default", "active": True}] + list(dev.get("vlans") or [])
    seen = set()
    for v in vlans:
        if v["id"] in seen:
            continue
        seen.add(v["id"])
        ports = ", ".join(n for n, vp in dev["vlanPorts"].items()
                          if vp.get("mode") == "access" and vp.get("vlan") == v["id"])
        name = v.get("name") or f"VLAN{str(v['id']).zfill(4)}            "
        out.append(_pad(v["id"], 4) + " " + _pad(name, 32) + " "
                   + _pad("active" if v.get("active", True) else "act/unsup", 9) + " " + ports)
    out += ["", "VLAN Type  SAID       MTU   Parent RingNo BridgeNo Stp  BrdgMode Trans1 Trans2",
            " ---- ----- ---------- ----- ------ ------ -------- ---- -------- ------ ------",
            " 1    enet  100001     1500  -      -      -        -    -        0      0"]
    return out


def show_switchport(dev, name):
    names = [M.norm_if(dev, name)] if name else \
        [n for n in dev["intf"] if n.startswith(("Gig", "Fa", "Eth"))]
    out = []
    for n in names:
        vp = dev["vlanPorts"].get(n) or {"mode": "access", "vlan": 1}
        out += [f"Name: {n}",
                f"Switchport: {'Disabled' if vp.get('mode') == 'routed' else 'Enabled'}",
                f"Administrative Mode: {'trunk' if vp.get('mode') == 'trunk' else 'static access'}",
                f"Operational Mode: {'trunk' if vp.get('mode') == 'trunk' else 'static access'}",
                "Administrative Trunking Encapsulation: dot1q",
                "Operational Trunking Encapsulation: dot1q",
                "Negotiation of Trunking: On",
                f"Access Mode VLAN: {vp.get('vlan', 1)} ((default))",
                f"Trunking Native Mode VLAN: {vp.get('native', 1)} (default)", ""]
    return out or ["% No switchports"]


# ---------------------------------------------------------------------- ACLs
def _rule_text(rule):
    if isinstance(rule.get("src"), dict):
        def addr(a):
            if a["ip"] == "any":
                return "any"
            if a["wild"] == "0.0.0.0":
                return f"host {a['ip']}"
            return f"{a['ip']} {a['wild']}"
        text = f"{rule['action']} {rule['proto']} {addr(rule['src'])}"
        if rule.get("srcPort"):
            text += f" eq {rule['srcPort']}"
        text += f" {addr(rule['dst'])}"
        if rule.get("dstPort"):
            text += f" eq {rule['dstPort']}"
        return text
    if rule.get("src") == "any":
        return f"{rule['action']} any"
    if rule.get("wild") == "0.0.0.0":
        return f"{rule['action']} host {rule['src']}"
    return f"{rule['action']} {rule['src']} {rule.get('wild', '')}".rstrip()


def show_access_lists(dev):
    out = []
    for a in dev.get("aclStandard") or []:
        out.append(f"Standard IP access list {a['name']}")
        out += [f"    {i + 1} {_rule_text(r)}" for i, r in enumerate(a["rules"])]
    for a in dev.get("aclExtended") or []:
        out.append(f"Extended IP access list {a['name']}")
        out += [f"    {i + 1} {_rule_text(r)}" for i, r in enumerate(a["rules"])]
    return out or [""]


# ----------------------------------------------------------------------- misc
def show_arp(topo, dev):
    out = ["Protocol  Address          Age (min)  Hardware Addr   Type   Interface"]
    for mine in M.up_ifs(dev):
        for other in topo["devices"]:
            if other is dev:
                continue
            for theirs in M.up_ifs(other):
                if in_subnet(theirs["ip"], mine["ip"], mine["pref"]):
                    out.append("Internet  " + _pad(theirs["ip"], 16)
                               + "      2      aabb.cc00.0a01  ARPA   " + mine["name"])
    return out


def show_dhcp_binding(dev):
    if not dev.get("dhcp"):
        return [""]
    out = ["IP address      Client-ID/              Lease expiration        Type",
           "                Hardware address"]
    for p in dev["dhcp"]["pools"]:
        if p.get("net"):
            out.append(f"---- pool {p['name']} {p['net']}  (dynamic)")
    return out


def show_dhcp_pool(dev):
    if not dev.get("dhcp") or not dev["dhcp"]["pools"]:
        return [""]
    out = [f"Total number of pools: {len(dev['dhcp']['pools'])}"]
    for e in dev["dhcp"].get("excluded") or []:
        out.append("ip dhcp excluded-address "
                   + (e["low"] if e["low"] == e["high"] else f"{e['low']} {e['high']}"))
    for p in dev["dhcp"]["pools"]:
        out += [f"Pool {p['name']} :",
                f"  Network : {p['net']} {prefix_to_mask(p['pref'])}" if p.get("net")
                else "  Network : <no network>"]
        if p.get("router"):
            out.append(f"  Default router : {p['router']}")
        if p.get("dns"):
            out.append(f"  DNS server : {p['dns']}")
        out.append(f"  Lease : {p.get('leaseRaw') or '1 day'}")
    return out


def show_ntp(dev):
    if not dev.get("ntpServer"):
        return ["     assoc     address        ref clock        st   when   poll reach  delay  offset   disp",
                " * sys.peer 0.0.0.0"]
    return [f"Clock is synchronized, stratum 3, reference is {dev['ntpServer']}",
            "nominal freq is 250.0000 Hz, actual freq is 250.0000 Hz, precision is 2**20",
            "ntp uptime is 124000 (1/100 of seconds), resolution is 4000",
            "reference time is E5D4A2C1.24F9B4C0 (14:12:31.144 UTC Tue Nov 24 2026)",
            "clock offset is 0.0071 msec, root delay is 4.13 msec",
            "root dispersion is 8.82 msec, peer dispersion is 3.25 msec",
            "loopfilter state is 'CTRL' (Normal), drift is 0.000000 s/s"]


def show_ntp_assoc(dev):
    return ["  address         ref clock     st   when   poll reach  delay  offset   disp",
            f"* {dev.get('ntpServer') or '10.1.1.1'}      .NTP.         3     28     64   377   4.13   0.007   8.71",
            " * sys.peer"]


def ping(topo, dev, target):
    if not M.is_valid_ip(target):
        return ["% Unrecognized host or address"]
    ok = M.can_reach(topo, dev, target)
    return ["Type escape sequence to abort.",
            f"Sending 5, 100-byte ICMP Echos to {target}, timeout is 2 seconds:",
            "!!!!!" if ok else ".....",
            "Success rate is 100 percent (5/5), round-trip min/avg/max = 1/2/4 ms" if ok
            else "Success rate is 0 percent (0/5)"]


def traceroute(topo, dev, target):
    ok = M.can_reach(topo, dev, target)
    head = ["Type escape sequence to abort.", f"Tracing the route to {target}", "",
            "VRF info: (vrf in name/id, vrf out tag/id)"]
    if ok:
        return head + [f" 1 {target} 1 msec 1 msec 1 msec"]
    return head + [" 1  *  *  *", " 2  *  *  *", " 3  *  *  *"]


# ------------------------------------------------------------- running config
def render_running(topo, dev):
    L = ["Building configuration...", "", "Current configuration : 2148 bytes", "!", "version 17.9"]
    if dev.get("svcPwd"):
        L.append("service password-encryption")
    L += ["!", f"hostname {dev['hostname']}", "!"]

    for v in dev.get("vlans") or []:
        L.append(f"vlan {v['id']}")
        if v.get("name"):
            L.append(f" name {v['name']}")
    if dev.get("vlans"):
        L.append("!")

    for u in dev.get("users") or []:
        L.append(f"username {u['name']} privilege 15 secret 9 $9${str(u['secret'])[:10]}$encrypted")
    if dev.get("users"):
        L.append("!")

    if dev.get("ntpServer"):
        L += [f"ntp server {dev['ntpServer']}", "!"]

    if dev.get("dhcp"):
        for e in dev["dhcp"].get("excluded") or []:
            L.append("ip dhcp excluded-address "
                     + (e["low"] if e["low"] == e["high"] else f"{e['low']} {e['high']}"))
        for p in dev["dhcp"]["pools"]:
            L += ["!", f"ip dhcp pool {p['name']}"]
            if p.get("net"):
                L.append(f" network {p['net']} {prefix_to_mask(p['pref'])}")
            if p.get("router"):
                L.append(f" default-router {p['router']}")
            if p.get("dns"):
                L.append(f" dns-server {p['dns']}")
            if p.get("domain"):
                L.append(f" domain-name {p['domain']}")
            L.append(f" lease {p.get('leaseRaw') or '1'}")
        L.append("!")

    for name, c in dev["intf"].items():
        if name.startswith(("Lo", "vlan", "Vlan")) and not c.get("ip"):
            continue
        L.append(f"interface {name}")
        if not c.get("adminUp"):
            L.append(" shutdown")
        if c.get("desc"):
            L.append(f" description {c['desc']}")
        if c.get("ip"):
            L.append(f" ip address {c['ip']} {c.get('mask') or prefix_to_mask(c['pref'])}")
        if c.get("mtu") and c["mtu"] != 1500:
            L.append(f" mtu {c['mtu']}")
        if c.get("helper"):
            L.append(f" ip helper-address {c['helper']}")
        if c.get("ospfCost"):
            L.append(f" ip ospf cost {c['ospfCost']}")
        if c.get("ospfHello"):
            L.append(f" ip ospf hello-interval {c['ospfHello']}")
        if c.get("ospfPrio") is not None:
            L.append(f" ip ospf priority {c['ospfPrio']}")
        if c.get("ospfNet") == "point-to-point":
            L.append(" ip ospf network point-to-point")
        if c.get("ospfPassive"):
            L.append(" ip ospf passive-interface")
        if c.get("mtuIgnore"):
            L.append(" ip ospf mtu-ignore")
        if c.get("summary"):
            L.append(" ip summary-address ospf "
                     + f"{dev['ospf']['pid'] if dev.get('ospf') else 1} "
                     + f"{c['summary']['ip']} {prefix_to_mask(c['summary']['pref'])}")
        if dev.get("ospf") and name in dev["ospf"]["enabled"] and not any(
                c.get("ip") and in_subnet(c["ip"], r["net"], r["pref"])
                for r in dev["ospf"]["routers"]):
            L.append(f" ip ospf {dev['ospf']['pid']} area {_ifarea(dev, name)}")
        if c.get("aclIn"):
            L.append(f" ip access-group {c['aclIn']} in")
        if c.get("aclOut"):
            L.append(f" ip access-group {c['aclOut']} out")

        vp = dev["vlanPorts"].get(name)
        if vp and vp.get("mode") == "trunk":
            L += [" switchport trunk encapsulation dot1q", " switchport mode trunk"]
            if vp.get("native") is not None:
                L.append(f" switchport trunk native vlan {vp['native']}")
        elif vp and vp.get("mode") == "access":
            L += [f" switchport access vlan {vp['vlan']}", " switchport mode access"]
        elif vp and vp.get("mode") == "routed":
            L.append(" no switchport")
        elif dev.get("role") == "switch" and name.startswith(("Gig", "Fa")):
            L += [" switchport mode access", " switchport access vlan 1"]
        L.append("!")

    if dev.get("ospf"):
        o = dev["ospf"]
        L.append(f"router ospf {o['pid']}")
        for r in o["routers"]:
            L.append(f" network {r['net']} {r.get('wild', prefix_to_mask(r['pref']))} "
                     f"area {r['area']}")
        if o.get("rid"):
            L.append(f" router-id {o['rid']}")
        if o.get("defaultOriginate"):
            L.append(" default-information originate")
        for p in o.get("passive") or []:
            L.append(f" passive-interface {p}")
        if o.get("autoCost") and o["autoCost"] != 100:
            L.append(f" auto-cost reference-bandwidth {o['autoCost']}")
        if o.get("distance") and o["distance"] != 110:
            L.append(f" distance {o['distance']}")
        L.append("!")

    if dev.get("eigrp"):
        e = dev["eigrp"]
        L += [f"router eigrp {e['as']}", f" address-family ipv4 autonomous-system {e['as']}"]
        for n in e["networks"]:
            L.append(f"  network {n['net']} {n.get('wild', prefix_to_mask(n['pref']))}")
        if e.get("rid"):
            L.append(f"  eigrp router-id {e['rid']}")
        for p in e.get("passive") or []:
            L.append(f"  passive-interface {p}")
        if e.get("variance") and e["variance"] > 1:
            L.append(f"  variance {e['variance']}")
        if e.get("stub"):
            L.append(f"  eigrp stub {e['stub']}")
        L += [" exit-address-family", "!"]

    if dev.get("bgp"):
        b = dev["bgp"]
        L += [f"router bgp {b['as']}",
              f" bgp router-id {b.get('routerId') or M.rid_of(dev) or '0.0.0.0'}"]
        for n in b["neighbors"]:
            L.append(f" neighbor {n['ip']} remote-as {n['remoteAs']}")
        for n in b["networks"]:
            L.append(f" network {n['net']} mask {prefix_to_mask(n['pref'])}")
        L.append("!")

    for s in dev["statics"]:
        if s.get("defaultGw"):
            L.append(f"ip default-gateway {s['nh']}")
        elif s.get("iface"):
            L.append(f"ip route {s['net']} {prefix_to_mask(s['pref'])} {s['iface']}")
        else:
            L.append(f"ip route {s['net']} {prefix_to_mask(s['pref'])} {s['nh']}")
    if dev["statics"]:
        L.append("!")

    for a in dev.get("aclStandard") or []:
        L.append(f"ip access-list standard {a['name']}")
        L += [f" {_rule_text(r)}" for r in a["rules"]]
        L.append("!")
    for a in dev.get("aclExtended") or []:
        L.append(f"ip access-list extended {a['name']}")
        L += [f" {_rule_text(r)}" for r in a["rules"]]
        L.append("!")

    L += ["line con 0", " logging synchronous", "line vty 0 4"]
    vty = dev["lineVty"]
    if vty.get("password"):
        L.append(f" password {vty['password']}")
    if vty.get("loginLocal"):
        L.append(" login local")
    elif vty.get("login") is False:
        L.append(" no login")
    else:
        L.append(" login")
    L += [f" transport input {vty.get('transport', 'telnet')}", "!"]
    L += ["end", ""]
    return L
__KC_EOF_7f3a91__
write_file 'engine/labs.py' <<'__KC_EOF_7f3a91__'
"""ENARSI lab catalogue: topology, preconfig, checks, solutions."""
from __future__ import annotations

from . import model as M


def R(hostname, x, y, intf):
    return {"hostname": hostname, "x": x, "y": y, "intf": intf, "role": "router"}


def SW(hostname, x, y, intf):
    return {"hostname": hostname, "x": x, "y": y, "intf": intf, "role": "switch"}


def _dev(topo, name):
    return M.by_name(topo, name)


def _nbrs(topo, name):
    return M.ospf_neighbors(topo, _dev(topo, name))


# ---------------------------------------------------------------- Lab 1
def _pre1(devices):
    return None  # nothing preconfigured


def _chk1_nbr_r1(t):
    return any(n["state"] == "FULL" for n in _nbrs(t, "R1"))


def _chk1_nbr_r2(t):
    return len([n for n in _nbrs(t, "R2") if n["state"] == "FULL"]) == 2


def _chk1_nbr_r3(t):
    return any(n["state"] == "FULL" for n in _nbrs(t, "R3"))


def _chk1_r1_lo(t):
    return M.can_reach(t, _dev(t, "R1"), "10.33.33.33")


def _chk1_r3_lo(t):
    return M.can_reach(t, _dev(t, "R3"), "10.10.10.10")


def _chk1_route(t):
    return M.route_via_protocol(t, _dev(t, "R3"), "10.10.10.10", 32, "ospf")


# ---------------------------------------------------------------- Lab 2
def _pre2(devices):
    by = {d["hostname"]: d for d in devices}
    by["R1"]["ospf"] = {"pid": 1, "area": 0, "passive": ["Loopback0"], "routers": [
        {"net": "10.12.0.0", "pref": 24, "area": 0, "wild": "0.0.0.255"},
        {"net": "10.10.10.10", "pref": 32, "area": 0, "wild": "0.0.0.0"}]}
    by["R2"]["ospf"] = {"pid": 1, "area": 0, "passive": ["Loopback0"], "routers": [
        {"net": "10.12.0.0", "pref": 24, "area": 0, "wild": "0.0.0.255"},
        {"net": "10.22.22.22", "pref": 32, "area": 0, "wild": "0.0.0.0"},
        {"net": "10.23.0.0", "pref": 24, "area": 1, "wild": "0.0.0.255"}]}
    by["R3"]["ospf"] = {"pid": 1, "area": 0, "passive": ["Loopback0"], "routers": [
        {"net": "10.23.0.0", "pref": 24, "area": 0, "wild": "0.0.0.255"},
        {"net": "10.33.33.33", "pref": 32, "area": 0, "wild": "0.0.0.0"}]}


def _chk2_full(t):
    return any(n["state"] == "FULL" and n["nbrRid"] == "10.33.33.33" for n in _nbrs(t, "R2"))


def _chk2_area(t):
    def in_a0(d, net):
        return any(r["net"] == net and r["pref"] == 24 and r["area"] == 0
                   for r in (d.get("ospf") or {}).get("routers", []))
    return in_a0(_dev(t, "R2"), "10.23.0.0") and in_a0(_dev(t, "R3"), "10.23.0.0")


def _chk2_intact(t):
    return any(n["state"] == "FULL" for n in _nbrs(t, "R1"))


def _chk2_r1_r3(t):
    return M.route_via_protocol(t, _dev(t, "R1"), "10.33.33.33", 32, "ospf")


def _chk2_mtu(t):
    a = _dev(t, "R2")["intf"]["GigabitEthernet0/1"]
    b = _dev(t, "R3")["intf"]["GigabitEthernet0/1"]
    return a.get("mtu") == b.get("mtu") or (a.get("mtuIgnore") and b.get("mtuIgnore"))


# ---------------------------------------------------------------- Lab 3
def _pre3(devices):
    by = {d["hostname"]: d for d in devices}
    by["R1"]["eigrp"] = {"as": 100, "passive": [], "networks": [
        {"net": "10.12.0.0", "pref": 24, "wild": "0.0.0.255"},
        {"net": "10.10.10.0", "pref": 24, "wild": "0.0.0.255"}]}
    by["R2"]["eigrp"] = {"as": 100, "passive": [], "networks": [
        {"net": "10.12.0.0", "pref": 24, "wild": "0.0.0.255"},
        {"net": "10.23.0.0", "pref": 24, "wild": "0.0.0.255"},
        {"net": "10.22.22.0", "pref": 24, "wild": "0.0.0.255"}]}
    by["R3"]["eigrp"] = {"as": 100, "passive": [], "networks": [
        {"net": "10.23.0.0", "pref": 24, "wild": "0.0.0.255"},
        {"net": "192.168.33.0", "pref": 24, "wild": "0.0.0.255"}]}


def _chk3_reach(t):
    return M.route_via_protocol(t, _dev(t, "R3"), "10.10.10.10", 32, "eigrp")


def _chk3_lo_passive(name):
    def inner(t):
        e = _dev(t, name).get("eigrp") or {}
        passive = e.get("passive") or []
        return "Loopback0" in passive or "default" in passive
    return inner


def _chk3_wan(t):
    return any(n["iface"].startswith("GigabitEthernet0/")
               for n in M.eigrp_neighbors(t, _dev(t, "R3")))


def _chk3_two_nbrs(t):
    return len(M.eigrp_neighbors(t, _dev(t, "R2"))) == 2


def _chk3_stub(t):
    return bool((_dev(t, "R3").get("eigrp") or {}).get("stub"))


# ---------------------------------------------------------------- Lab 4
def _pre4(devices):
    by = {d["hostname"]: d for d in devices}
    by["R1"]["ospf"] = {"pid": 1, "area": 0, "passive": ["Loopback0"], "routers": [
        {"net": "10.12.0.0", "pref": 24, "area": 0, "wild": "0.0.0.255"}]}
    by["R2"]["ospf"] = {"pid": 1, "area": 0, "passive": ["Loopback0"], "routers": [
        {"net": "10.12.0.0", "pref": 24, "area": 0, "wild": "0.0.0.255"}]}
    by["R2"]["bgp"] = {"as": 65001, "routerId": "10.22.22.22", "neighbors": [],
                       "networks": [], "nextHopSelf": False}
    by["R3"]["bgp"] = {"as": 65002, "routerId": "10.33.33.33", "neighbors": [],
                       "networks": [], "nextHopSelf": False}


def _chk4_up(name):
    def inner(t):
        d = _dev(t, name)
        b = d.get("bgp")
        return bool(b) and any(M.bgp_session_up(t, d, n) for n in b["neighbors"])
    return inner


def _chk4_orig(t):
    b = _dev(t, "R2").get("bgp") or {}
    return any(n["net"] == "10.10.10.10" and n["pref"] == 32 for n in b.get("networks", []))


def _chk4_learn(t):
    return M.route_via_protocol(t, _dev(t, "R3"), "10.10.10.10", 32, "bgp")


def _chk4_ospf(t):
    return any(n["state"] == "FULL" for n in _nbrs(t, "R1"))


# ---------------------------------------------------------------- Lab 5
def _pre5(devices):
    by = {d["hostname"]: d for d in devices}
    by["R1"]["ospf"] = {"pid": 1, "area": 0, "passive": ["Loopback0"], "routers": [
        {"net": "10.12.0.0", "pref": 24, "area": 0, "wild": "0.0.0.255"}]}
    by["R2"]["ospf"] = {"pid": 1, "area": 0, "passive": ["Loopback0"], "routers": [
        {"net": "10.12.0.0", "pref": 24, "area": 0, "wild": "0.0.0.255"}]}
    by["R3"]["ospf"] = {"pid": 1, "area": 0, "passive": ["Loopback0"], "routers": [
        {"net": "10.23.0.0", "pref": 24, "area": 0, "wild": "0.0.0.255"}]}


def _chk5_full(t):
    return any(n["state"] == "FULL" for n in _nbrs(t, "R2"))


def _chk5_area1(t):
    d = _dev(t, "R3")
    return any(r["net"] == "10.23.0.0" and r["area"] == 1
               for r in (d.get("ospf") or {}).get("routers", []))


def _chk5_abr(t):
    routers = (_dev(t, "R2").get("ospf") or {}).get("routers", [])
    return any(r["area"] == 0 for r in routers) and any(r["area"] == 1 for r in routers)


def _chk5_ia(t):
    return any(r["net"] == "172.31.3.1" and r["pref"] == 32 and "IA" in r["code"]
               for r in M.routing_table(t, _dev(t, "R1")))


def _chk5_ping(t):
    return M.can_reach(t, _dev(t, "R1"), "172.31.3.1")


# ---------------------------------------------------------------- Lab 6
def _pre6(devices):
    by = {d["hostname"]: d for d in devices}
    by["R1"]["ospf"] = {"pid": 1, "area": 0, "passive": ["Loopback0"], "routers": [
        {"net": "10.12.0.0", "pref": 24, "area": 0, "wild": "0.0.0.255"}]}
    by["R2"]["ospf"] = {"pid": 1, "area": 0, "passive": ["Loopback0"], "routers": [
        {"net": "10.12.0.0", "pref": 24, "area": 0, "wild": "0.0.0.255"}]}
    by["R3"]["ospf"] = {"pid": 1, "area": 0, "passive": ["Loopback0"], "routers": [
        {"net": "10.23.0.0", "pref": 24, "area": 0, "wild": "0.0.0.255"}]}


def _chk6_nbrs(t):
    return len([n for n in _nbrs(t, "R2") if n["state"] == "FULL"]) == 2


def _chk6_static(t):
    return any(s["net"] == "0.0.0.0" and s["pref"] == 0 and s.get("nh") == "203.0.113.254"
               for s in _dev(t, "R1")["statics"])


def _chk6_orig(t):
    return bool((_dev(t, "R1").get("ospf") or {}).get("defaultOriginate"))


def _chk6_r3_default(t):
    return any(r["pref"] == 0 and r["source"] == "ospf"
               for r in M.routing_table(t, _dev(t, "R3")))


def _chk6_ping(t):
    return M.can_reach(t, _dev(t, "R3"), "203.0.113.254")


LABS = [
    {
        "id": "ospf-single-area",
        "chapter": "ch19",
        "title": "Lab 1 — OSPF Single Area Enablement",
        "difficulty": "Warm-up",
        "blueprint": "ENARSI 3.1 — OSPF neighbor adjacencies & single-area OSPFv2",
        "minutes": 20,
        "brief": "Three routers are cabled in a line. Bring OSPF process 1 up in area 0 "
                 "across every link so that every router can reach every loopback.",
        "topology": {
            "devices": [
                R("R1", 120, 90, {"Loopback0": {"ip": "10.10.10.10/32"},
                                  "GigabitEthernet0/0": {"ip": "10.12.0.1/24"}}),
                R("R2", 340, 90, {"Loopback0": {"ip": "10.22.22.22/32"},
                                  "GigabitEthernet0/0": {"ip": "10.12.0.2/24"},
                                  "GigabitEthernet0/1": {"ip": "10.23.0.2/24"}}),
                R("R3", 560, 90, {"Loopback0": {"ip": "10.33.33.33/32"},
                                  "GigabitEthernet0/1": {"ip": "10.23.0.3/24"}}),
            ],
        },
        "tasks": [
            "On each router, start OSPF process 1 and enable it on all connected links in area 0.",
            "Use interface-level (ip ospf 1 area 0) or network statements — either is accepted.",
            "Enroll each loopback in OSPF as well — it has no neighbor, so it is naturally leak-free.",
            "Verify: all three routers should learn every /32 loopback as an OSPF route.",
        ],
        "hint": "Fast path: on each router enter each interface and use ip ospf 1 area 0. "
                "Do not forget the loopbacks or you will fail the reachability checks.",
        "solution": [
            "! R1", "conf t", "interface g0/0", " ip ospf 1 area 0", "exit",
            "interface loopback0", " ip ospf 1 area 0", "exit", "end",
            "show ip ospf neighbor", "show ip route ospf",
            "! R2", "conf t", "interface g0/0", " ip ospf 1 area 0", "exit",
            "interface g0/1", " ip ospf 1 area 0", "exit",
            "interface loopback0", " ip ospf 1 area 0", "exit", "end",
            "show ip ospf neighbor",
            "! R3", "conf t", "interface g0/1", " ip ospf 1 area 0", "exit",
            "interface loopback0", " ip ospf 1 area 0", "exit", "end",
            "show ip ospf neighbor", "show ip route ospf",
        ],
        "checks": [
            {"id": "nbr-r1", "desc": "R1 has a FULL OSPF adjacency", "test": _chk1_nbr_r1},
            {"id": "nbr-r2", "desc": "R2 has TWO FULL adjacencies", "test": _chk1_nbr_r2},
            {"id": "nbr-r3", "desc": "R3 has a FULL OSPF adjacency", "test": _chk1_nbr_r3},
            {"id": "r1-lo", "desc": "R1 can reach 10.33.33.33", "test": _chk1_r1_lo},
            {"id": "r3-lo", "desc": "R3 can reach 10.10.10.10", "test": _chk1_r3_lo},
            {"id": "ospf-route", "desc": "R3 shows 10.10.10.10/32 as an OSPF route",
             "test": _chk1_route},
        ],
    },

    {
        "id": "lab-ospf-mtu",
        "chapter": "ch20",
        "title": "Lab 2 — OSPF Adjacency Troubleshooting (MTU & Area)",
        "difficulty": "Core skill",
        "blueprint": "ENARSI 3.2 — Troubleshoot OSPF neighbor adjacencies",
        "minutes": 25,
        "brief": "Engineering says R2→R3 dropped out of the routing domain. Both routers are "
                 "configured for OSPF but the adjacency is stuck. Diagnose the reason on each "
                 "link and fix it without breaking what already works.",
        "topology": {
            "devices": [
                R("R1", 120, 90, {"Loopback0": {"ip": "10.10.10.10/32"},
                                  "GigabitEthernet0/0": {"ip": "10.12.0.1/24"}}),
                R("R2", 340, 90, {"Loopback0": {"ip": "10.22.22.22/32"},
                                  "GigabitEthernet0/0": {"ip": "10.12.0.2/24"},
                                  "GigabitEthernet0/1": {"ip": "10.23.0.2/24", "mtu": 1500}}),
                R("R3", 560, 90, {"Loopback0": {"ip": "10.33.33.33/32"},
                                  "GigabitEthernet0/1": {"ip": "10.23.0.3/24", "mtu": 1400}}),
            ],
            "preconfig": _pre2,
        },
        "tasks": [
            "Verify the R1↔R2 adjacency is FULL (that one is fine — do not break it).",
            'On R2 or R3, identify why the R2↔R3 adjacency never reaches FULL. Use "show ip ospf neighbor".',
            "Fix the area mismatch on R2 so 10.23.0.0/24 sits in area 0 with its neighbor.",
            'Fix the MTU mismatch (align MTU, or use "ip ospf mtu-ignore" on both sides).',
            "Confirm R1 learns R3's loopback 10.33.33.33 via OSPF.",
        ],
        "hint": "show ip ospf neighbor shows DOWN and the reason. Interface MTU is visible with "
                "show interfaces g0/1 (MTU 1400 on R3). Both sides need mtu-ignore if you take that route.",
        "solution": [
            "! R2", "conf t", "router ospf 1",
            " no network 10.23.0.0 0.0.0.255 area 1",
            " network 10.23.0.0 0.0.0.255 area 0",
            " exit", "interface g0/1", " ip ospf mtu-ignore", " exit", "end",
            "show ip ospf neighbor",
            "! R3", "conf t", "interface g0/1", " ip ospf mtu-ignore", " exit", "end",
            "show ip ospf neighbor", "show ip route 10.33.33.33",
        ],
        "checks": [
            {"id": "r2r3-full", "desc": "R2 and R3 form a FULL adjacency", "test": _chk2_full},
            {"id": "r2r3-area0", "desc": "10.23.0.0/24 is in area 0 on both R2 and R3",
             "test": _chk2_area},
            {"id": "r1r2-intact", "desc": "R1↔R2 adjacency still FULL (no collateral damage)",
             "test": _chk2_intact},
            {"id": "r1-learns-r3", "desc": "R1 has an OSPF route to 10.33.33.33",
             "test": _chk2_r1_r3},
            {"id": "mtu-fixed", "desc": "MTU mismatch resolved (aligned or mtu-ignore on both sides)",
             "test": _chk2_mtu},
        ],
    },

    {
        "id": "lab-eigrp-ospf",
        "chapter": "ch20",
        "title": "Lab 3 — EIGRP Stub, Passive Interfaces & WAN Efficiency",
        "difficulty": "Intermediate",
        "blueprint": "ENARSI 2.2/2.3 — EIGRP neighbor relationships & path control",
        "minutes": 30,
        "brief": "A branch site (R3) is a spoke off R2. You must stop useless EIGRP hellos "
                 "leaving access links and loopbacks, while keeping full reachability.",
        "topology": {
            "devices": [
                R("R1", 120, 90, {"Loopback0": {"ip": "10.10.10.10/32"},
                                  "GigabitEthernet0/0": {"ip": "10.12.0.1/24"}}),
                R("R2", 340, 90, {"Loopback0": {"ip": "10.22.22.22/32"},
                                  "GigabitEthernet0/0": {"ip": "10.12.0.2/24"},
                                  "GigabitEthernet0/1": {"ip": "10.23.0.2/24"}}),
                R("R3", 560, 90, {"Loopback0": {"ip": "10.33.33.33/32"},
                                  "Loopback1": {"ip": "192.168.33.1/24"},
                                  "GigabitEthernet0/1": {"ip": "10.23.0.3/24"}}),
            ],
            "preconfig": _pre3,
        },
        "tasks": [
            "Baseline: confirm R3 is learning 10.10.10.10 via EIGRP through R2.",
            "On every router, make all loopbacks passive so no EIGRP hellos are sent on them.",
            "On R3, keep the WAN link (g0/1) sending hellos — do not make it passive.",
            "Bonus: make R3 an EIGRP stub so it stops being a transit path while still advertising connected networks.",
        ],
        "hint": 'Under router eigrp 100 use "passive-interface loopback0" per interface, or '
                '"passive-interface default" then "no passive-interface g0/1". '
                '"eigrp stub connected" finishes the bonus task.',
        "solution": [
            "! R1", "conf t", "router eigrp 100", " passive-interface default",
            " no passive-interface g0/0", " exit", "end", "show ip eigrp neighbors",
            "! R2", "conf t", "router eigrp 100", " passive-interface default",
            " no passive-interface g0/0", " no passive-interface g0/1", " exit", "end",
            "show ip eigrp neighbors",
            "! R3", "conf t", "router eigrp 100", " passive-interface default",
            " no passive-interface g0/1", " eigrp stub connected", " exit", "end",
            "show ip eigrp neighbors", "show ip route eigrp",
        ],
        "checks": [
            {"id": "base-reach", "desc": "R3 reaches 10.10.10.10 via EIGRP", "test": _chk3_reach},
            {"id": "lo-passive-r1", "desc": "R1 loopback is passive", "test": _chk3_lo_passive("R1")},
            {"id": "lo-passive-r2", "desc": "R2 loopback is passive", "test": _chk3_lo_passive("R2")},
            {"id": "wan-active", "desc": "R3 WAN link stays active (adjacency FULL both ways)",
             "test": _chk3_wan},
            {"id": "r2-two-nbrs", "desc": "R2 keeps both EIGRP neighbors", "test": _chk3_two_nbrs},
            {"id": "stub", "desc": "R3 is configured as an EIGRP stub", "test": _chk3_stub},
        ],
    },

    {
        "id": "lab-bgp-ebgp",
        "chapter": "ch20",
        "title": "Lab 4 — eBGP Peering & Network Advertisement",
        "difficulty": "Intermediate",
        "blueprint": "ENARSI 4.1 — BGP peering, route origination",
        "minutes": 30,
        "brief": "Two autonomous systems meet at the edge. Bring up an eBGP session between R2 "
                 "(AS 65001) and R3 (AS 65002) and advertise the internal loopback of R1 into BGP.",
        "topology": {
            "devices": [
                R("R1", 120, 90, {"Loopback0": {"ip": "10.10.10.10/32"},
                                  "GigabitEthernet0/0": {"ip": "10.12.0.1/24"}}),
                R("R2", 340, 90, {"Loopback0": {"ip": "10.22.22.22/32"},
                                  "GigabitEthernet0/0": {"ip": "10.12.0.2/24"},
                                  "GigabitEthernet0/1": {"ip": "172.16.23.2/30"}}),
                R("R3", 560, 90, {"Loopback0": {"ip": "10.33.33.33/32"},
                                  "GigabitEthernet0/1": {"ip": "172.16.23.3/30"}}),
            ],
            "preconfig": _pre4,
        },
        "tasks": [
            "R2 runs BGP AS 65001 and R3 is AS 65002. Add the eBGP neighbor statements on both sides.",
            "On R2, originate 10.10.10.10 into BGP with a network statement (OSPF already provides the route).",
            'Inspect with "show ip bgp summary" then "show ip route 10.10.10.10".',
            "Challenge: if R3 shows the prefix without a usable next hop, resolve it as you would in production.",
        ],
        "hint": "eBGP sessions need remote-as to match on both ends. "
                '"network 10.10.10.10 mask 255.255.255.255" only works when that exact route '
                "is present on R2 (it learns it through OSPF).",
        "solution": [
            "! R2", "conf t", "router bgp 65001",
            " neighbor 172.16.23.3 remote-as 65002",
            " network 10.10.10.10 mask 255.255.255.255", " exit", "end",
            "show ip bgp summary", "show ip bgp",
            "! R3", "conf t", "router bgp 65002",
            " neighbor 172.16.23.2 remote-as 65001", " exit", "end",
            "show ip bgp summary", "show ip route bgp",
        ],
        "checks": [
            {"id": "r2-nbr", "desc": "R2 has an established session to AS 65002",
             "test": _chk4_up("R2")},
            {"id": "r3-nbr", "desc": "R3 has an established session to AS 65001",
             "test": _chk4_up("R3")},
            {"id": "r2-originates", "desc": "R2 originates 10.10.10.10/32 into BGP",
             "test": _chk4_orig},
            {"id": "r3-learns", "desc": "R3 has a BGP route to 10.10.10.10/32",
             "test": _chk4_learn},
            {"id": "r1-ospf-intact", "desc": "R1↔R2 OSPF adjacency intact", "test": _chk4_ospf},
        ],
    },

    {
        "id": "lab-ospf-multiarea",
        "chapter": "ch20",
        "title": "Lab 5 — OSPF Multi-Area with an ABR",
        "difficulty": "Exam level",
        "blueprint": "ENARSI 3.4 — Multi-area OSPF, ABRs, inter-area routes",
        "minutes": 35,
        "brief": "R2 is the ABR between Area 0 (R1) and Area 1 (R3). Get both adjacencies up, "
                 "then confirm R1 sees Area 1 networks as inter-area (O IA) routes.",
        "topology": {
            "devices": [
                R("R1", 120, 90, {"Loopback0": {"ip": "10.10.10.10/32"},
                                  "GigabitEthernet0/0": {"ip": "10.12.0.1/24"}}),
                R("R2", 340, 90, {"Loopback0": {"ip": "10.22.22.22/32"},
                                  "GigabitEthernet0/0": {"ip": "10.12.0.2/24"},
                                  "GigabitEthernet0/1": {"ip": "10.23.0.2/24"}}),
                R("R3", 560, 90, {"Loopback0": {"ip": "10.33.33.33/32"},
                                  "Loopback1": {"ip": "172.31.3.1/24"},
                                  "GigabitEthernet0/1": {"ip": "10.23.0.3/24"}}),
            ],
            "preconfig": _pre5,
        },
        "tasks": [
            "R1 and R2 are already in area 0. Put R2's g0/1 and R3 in area 1 (both sides must agree).",
            "Make R3 advertise its Loopback0 and Loopback1 inside area 1.",
            "Make sure R2 becomes an ABR (one interface in area 0, one in area 1).",
            'Verify on R1: show ip route should list R3 prefixes as "O IA".',
        ],
        "hint": 'On R2: "no network 10.23.0.0 0.0.0.255 area 0" then '
                '"network 10.23.0.0 0.0.0.255 area 1". Do the same on R3, and add the loopbacks '
                "with a 0.0.0.0 wildcard.",
        "solution": [
            "! R2", "conf t", "router ospf 1",
            " no network 10.23.0.0 0.0.0.255 area 0",
            " network 10.23.0.0 0.0.0.255 area 1", " exit", "end",
            "show ip ospf neighbor",
            "! R3", "conf t", "router ospf 1",
            " no network 10.23.0.0 0.0.0.255 area 0",
            " network 10.23.0.0 0.0.0.255 area 1",
            " network 10.33.33.33 0.0.0.0 area 1",
            " network 172.31.3.1 0.0.0.0 area 1", " exit", "end",
            "show ip ospf neighbor", "show ip route ospf",
        ],
        "checks": [
            {"id": "r2r3-full", "desc": "R2↔R3 adjacency is FULL (same area)", "test": _chk5_full},
            {"id": "r3-area1", "desc": "R3 advertises 10.23.0.0/24 in area 1", "test": _chk5_area1},
            {"id": "abr", "desc": "R2 is an ABR (interfaces in area 0 and area 1)", "test": _chk5_abr},
            {"id": "r1-ia", "desc": "R1 learns R3's loopback /32 as an inter-area route (O IA)",
             "test": _chk5_ia},
            {"id": "r1-reach", "desc": "R1 can ping 172.31.3.1", "test": _chk5_ping},
        ],
    },

    {
        "id": "lab-ospf-default",
        "chapter": "ch20",
        "title": "Lab 6 — OSPF Default-Information Originate",
        "difficulty": "Exam level",
        "blueprint": "ENARSI 3.5 — OSPF path selection & default routing",
        "minutes": 25,
        "brief": "The branch (R3) has no route to the internet prefix 203.0.113.0/24, which "
                 "hangs off R1. Push a default route into OSPF from the edge so every router "
                 "can reach it — but only after R1 itself has a valid default.",
        "topology": {
            "devices": [
                R("R1", 120, 90, {"Loopback0": {"ip": "10.10.10.10/32"},
                                  "GigabitEthernet0/0": {"ip": "10.12.0.1/24"},
                                  "GigabitEthernet0/2": {"ip": "203.0.113.1/24"}}),
                R("R2", 340, 90, {"Loopback0": {"ip": "10.22.22.22/32"},
                                  "GigabitEthernet0/0": {"ip": "10.12.0.2/24"},
                                  "GigabitEthernet0/1": {"ip": "10.23.0.2/24"}}),
                R("R3", 560, 90, {"Loopback0": {"ip": "10.33.33.33/32"},
                                  "GigabitEthernet0/1": {"ip": "10.23.0.3/24"}}),
            ],
            "preconfig": _pre6,
        },
        "tasks": [
            "Bring the remaining links into OSPF area 0 (R2 g0/1 and R3 g0/1) so all three are adjacent.",
            "On R1, create a static default route pointing to the internet gateway 203.0.113.254.",
            'Inject that default with "default-information originate" so R2 and R3 learn 0.0.0.0/0.',
            'Verify on R3: "show ip route" shows O*E2 0.0.0.0/0.',
        ],
        "hint": "A static default alone does not propagate. Under router ospf 1 on R1: "
                "default-information originate. Without the always keyword it only advertises "
                "if a default already exists locally — that is the exam trap.",
        "solution": [
            "! R2", "conf t", "interface g0/1", " ip ospf 1 area 0", " exit", "end",
            "show ip ospf neighbor",
            "! R3", "conf t", "interface g0/1", " ip ospf 1 area 0", " exit", "end",
            "show ip ospf neighbor",
            "! R1", "conf t", "ip route 0.0.0.0 0.0.0.0 203.0.113.254",
            "router ospf 1", " default-information originate", " exit", "end",
            "show ip route",
        ],
        "checks": [
            {"id": "nbrs", "desc": "All three routers are adjacent (R2 has two FULL neighbors)",
             "test": _chk6_nbrs},
            {"id": "r1-static", "desc": "R1 has a static default route via 203.0.113.254",
             "test": _chk6_static},
            {"id": "originate", "desc": "R1 is configured with default-information originate",
             "test": _chk6_orig},
            {"id": "r3-default", "desc": "R3 learns 0.0.0.0/0 as an OSPF external (O*E2) route",
             "test": _chk6_r3_default},
            {"id": "r3-internet", "desc": "R3 can ping 203.0.113.254", "test": _chk6_ping},
        ],
    },
]


def build_lab(lab: dict) -> dict:
    topo = M.init_lab(lab["topology"])
    # preconfig callbacks may install partial dicts; normalise once more
    for dev in topo["devices"]:
        if dev.get("ospf"):
            dev["ospf"] = M.normalize_ospf(dev["ospf"])
        if dev.get("eigrp"):
            dev["eigrp"] = M.normalize_eigrp(dev["eigrp"])
        if dev.get("bgp"):
            dev["bgp"].setdefault("neighbors", [])
            dev["bgp"].setdefault("networks", [])
    return topo


def public_lab(lab: dict) -> dict:
    """Serialisable description for the API (no callables)."""
    topo_devs = lab["topology"]["devices"]
    return {
        "id": lab["id"], "title": lab["title"], "difficulty": lab["difficulty"],
        "blueprint": lab["blueprint"], "minutes": lab["minutes"], "brief": lab["brief"],
        "tasks": lab["tasks"], "hint": lab["hint"], "solution": lab["solution"],
        "devices": [{"hostname": d["hostname"], "x": d["x"], "y": d["y"],
                     "role": d.get("role", "router"),
                     "intf": {k: {kk: vv for kk, vv in v.items() if kk != "mtu" or vv != 1500}
                              for k, v in d["intf"].items()}}
                    for d in topo_devs],
        "checks": [{"id": c["id"], "desc": c["desc"]} for c in lab["checks"]],
    }


# The routing protocol each hand-written lab drills. A chapter may only show
# walk-throughs of its own subject: Lab 4 is a BGP lab and has no business
# appearing in an OSPF chapter's menu, however it was originally filed.
LAB_PROTOCOL: dict[str, str] = {
    "ospf-single-area": "ospf",
    "lab-ospf-mtu": "ospf",
    "lab-eigrp-ospf": "eigrp",
    "lab-bgp-ebgp": "bgp",
    "lab-ospf-multiarea": "ospf",
    "lab-ospf-default": "ospf",
}


def labs_for_chapter(chapter_id: str) -> list[dict]:
    """The hand-written labs whose subject matches this chapter.

    The written ``chapter`` field is where a lab was filed; the protocol is what
    it actually teaches, and the protocol is what a student studying a topic
    should be shown. Labs remain reachable by id regardless of this filter.
    """
    from . import genlabs

    proto = genlabs.chapter_protocol(chapter_id)
    return [l for l in LABS if l.get("chapter") == chapter_id
            and (proto is None or LAB_PROTOCOL.get(l["id"]) == proto)]
__KC_EOF_7f3a91__
write_file 'engine/genlabs.py' <<'__KC_EOF_7f3a91__'
"""
Randomised lab generator.

Produces labs structurally identical to the hand-written ones (same dict shape,
same check contract) but with a fresh random seed: different addressing,
process IDs, loopbacks, area splits and — for the troubleshooting template — a
different pre-injected fault each attempt.

Guaranteed properties, asserted in tests:
  * a generated lab builds without error
  * it does NOT start at 100%
  * its own `solution` reaches 100%
  * re-drawing with the same seed is reproducible
"""
from __future__ import annotations

import random

from . import model as M


def _R(hostname, x, y, intf):
    return {"hostname": hostname, "x": x, "y": y, "intf": intf, "role": "router"}


# --------------------------------------------------- protocol-neutral template
def _static_routes(rng: random.Random, lab_id: str) -> dict:
    """Chapter-agnostic: reach a remote loopback with static routes only.

    Used by chapters whose subject is not a routing protocol (static routing,
    default routes, path selection) so they still get a lab that is on-topic
    instead of an OSPF or BGP drill.
    """
    p2 = rng.choice([19, 27, 33, 48, 61])
    lo = [rng.randint(1, 223) for _ in range(3)]
    lo_ip = lambda i: f"{lo[i]}.{lo[i]}.{lo[i]}.{lo[i]}"      # noqa: E731
    r1_lo, r2_lo, r3_lo = lo_ip(0), lo_ip(1), lo_ip(2)
    net12, net23 = f"10.{p2}.12", f"10.{p2}.23"

    topo_devs = [
        _R("R1", 120, 90, {"Loopback0": {"ip": f"{r1_lo}/32"},
                           "GigabitEthernet0/0": {"ip": f"{net12}.1/24"}}),
        _R("R2", 340, 90, {"Loopback0": {"ip": f"{r2_lo}/32"},
                           "GigabitEthernet0/0": {"ip": f"{net12}.2/24"},
                           "GigabitEthernet0/1": {"ip": f"{net23}.2/24"}}),
        _R("R3", 560, 90, {"Loopback0": {"ip": f"{r3_lo}/32"},
                           "GigabitEthernet0/1": {"ip": f"{net23}.3/24"}}),
    ]

    chk = [
        {"id": "r1-reaches-r3",
         "desc": f"R1 can reach {r3_lo}",
         "test": lambda t: M.can_reach(t, M.by_name(t, "R1"), r3_lo)},
        {"id": "r3-reaches-r1",
         "desc": f"R3 can reach {r1_lo}",
         "test": lambda t: M.can_reach(t, M.by_name(t, "R3"), r1_lo)},
        {"id": "r1-route-static",
         "desc": f"R1 reaches {r3_lo}/32 through a static route",
         "test": lambda t: M.route_via_protocol(t, M.by_name(t, "R1"), r3_lo, 32, "static")},
        {"id": "r3-route-static",
         "desc": f"R3 reaches {r1_lo}/32 through a static route",
         "test": lambda t: M.route_via_protocol(t, M.by_name(t, "R3"), r1_lo, 32, "static")},
    ]

    return {
        "id": lab_id,
        "title": f"Generated — Static Routes Across Two Hops (10.{p2}.0.0)",
        "difficulty": "Warm-up",
        "blueprint": "CCNA 2.2 — static routing and next-hop resolution",
        "minutes": 12,
        "brief": f"R1 and R3 are not connected to each other — R2 sits between them. With no "
                 f"routing protocol running, give R1 a path to {r3_lo}/32 and R3 a path to "
                 f"{r1_lo}/32 using static routes. R2 already knows both links.",
        "topology": {"devices": topo_devs},
        "tasks": [
            f"On R1 add a static route to the R3 side: {r3_lo}/32 via {net12}.2.",
            f"On R3 add a static route to the R1 side: {r1_lo}/32 via {net23}.2.",
            f"R2 is not the destination but it must forward: give it routes to both "
            f"{r1_lo}/32 (via {net12}.1) and {r3_lo}/32 (via {net23}.3).",
            "Verify every prefix shows as S in show ip route static.",
            f"Confirm R1 can ping {r3_lo} and R3 can ping {r1_lo}.",
        ],
        "hint": "A static route needs a next hop the router already has a connected route "
                "for. R1 points at R2 on the shared /24 rather than straight at R3, and the "
                "return path matters as much as the forward one — a ping that leaves but "
                "cannot come back looks exactly like no route at all.",
        "solution": [
            "! R1", "conf t",
            f" ip route {r3_lo} 255.255.255.255 {net12}.2", " end", "show ip route static",
            "! R2", "conf t",
            f" ip route {r1_lo} 255.255.255.255 {net12}.1",
            f" ip route {r3_lo} 255.255.255.255 {net23}.3", " end", "show ip route static",
            "! R3", "conf t",
            f" ip route {r1_lo} 255.255.255.255 {net23}.2", " end", "show ip route static",
        ],
        "checks": chk,
    }


# ---------------------------------------------------------------- template A
def _single_area(rng: random.Random, lab_id: str) -> dict:
    """Ch19-level: build OSPF area 0 across a three-router line."""
    pid = rng.choice([1, 1, 10, 42, 100])
    p2 = rng.choice([17, 24, 30, 44])                # second octet of the /24 links
    lo = [rng.randint(1, 223) for _ in range(3)]

    def lo_ip(i):
        return f"{lo[i]}.{lo[i]}.{lo[i]}.{lo[i]}"

    r1_lo, r2_lo, r3_lo = lo_ip(0), lo_ip(1), lo_ip(2)
    net12 = f"10.{p2}.12"       # 3-octet prefix; host octet added at use
    net23 = f"10.{p2}.23"

    topo_devs = [
        _R("R1", 120, 90, {"Loopback0": {"ip": f"{r1_lo}/32"},
                           "GigabitEthernet0/0": {"ip": f"{net12}.1/24"}}),
        _R("R2", 340, 90, {"Loopback0": {"ip": f"{r2_lo}/32"},
                           "GigabitEthernet0/0": {"ip": f"{net12}.2/24"},
                           "GigabitEthernet0/1": {"ip": f"{net23}.2/24"}}),
        _R("R3", 560, 90, {"Loopback0": {"ip": f"{r3_lo}/32"},
                           "GigabitEthernet0/1": {"ip": f"{net23}.3/24"}}),
    ]

    # ---- checks: closures over the generated values
    def nbr(t, host):
        return M.ospf_neighbors(t, M.by_name(t, host))

    chk = [
        {"id": "nbr-r1",
         "desc": "R1 has a FULL OSPF adjacency",
         "test": lambda t: any(n["state"] == "FULL" for n in nbr(t, "R1"))},
        {"id": "nbr-r2",
         "desc": "R2 has TWO FULL adjacencies",
         "test": lambda t: len([n for n in nbr(t, "R2") if n["state"] == "FULL"]) == 2},
        {"id": "nbr-r3",
         "desc": "R3 has a FULL OSPF adjacency",
         "test": lambda t: any(n["state"] == "FULL" for n in nbr(t, "R3"))},
        {"id": "r1-to-r3",
         "desc": f"R1 can reach {r3_lo}",
         "test": lambda t: M.can_reach(t, M.by_name(t, "R1"), r3_lo)},
        {"id": "r3-to-r1",
         "desc": f"R3 can reach {r1_lo}",
         "test": lambda t: M.can_reach(t, M.by_name(t, "R3"), r1_lo)},
        {"id": "ospf-route",
         "desc": f"R3 installs {r1_lo}/32 as an OSPF route",
         "test": lambda t: M.route_via_protocol(t, M.by_name(t, "R3"), r1_lo, 32, "ospf")},
        {"id": "pid",
         "desc": f"All three routers run OSPF process {pid}",
         "test": lambda t: all(
             (M.by_name(t, h).get("ospf") or {}).get("pid") == pid for h in ("R1", "R2", "R3"))},
    ]

    solution = ["! R1", "conf t", f"router ospf {pid}",
                f" network {net12}.0 0.0.0.255 area 0",
                f" network {r1_lo} 0.0.0.0 area 0", " exit", "end",
                "show ip ospf neighbor", "show ip route ospf",
                "! R2", "conf t", f"router ospf {pid}",
                f" network {net12}.0 0.0.0.255 area 0",
                f" network {net23}.0 0.0.0.255 area 0",
                f" network {r2_lo} 0.0.0.0 area 0", " exit", "end",
                "show ip ospf neighbor",
                "! R3", "conf t", f"router ospf {pid}",
                f" network {net23}.0 0.0.0.255 area 0",
                f" network {r3_lo} 0.0.0.0 area 0", " exit", "end",
                "show ip ospf neighbor", "show ip route ospf"]

    return {
        "id": lab_id,
        "title": f"Generated — OSPF Single-Area ({pid}, 10.{p2}.0.0)",
        "difficulty": "Warm-up",
        "blueprint": "CCNA 3.4 / ENARSI 3.1 — single-area OSPFv2",
        "minutes": 15,
        "brief": f"Three routers are cabled in a line. Bring up OSPF process {pid} in area 0 on "
                 f"every link so each router can reach the other two loopbacks. Every router must "
                 f"run process {pid}.",
        "topology": {"devices": topo_devs},
        "tasks": [
            f"Start OSPF process {pid} on all three routers.",
            f"Enable OSPF on both links in area 0 (10.{p2}.12.0/24 and 10.{p2}.23.0/24).",
            "Include every loopback — they have no neighbours, so they are safe to advertise.",
            "Verify every loopback appears as an O route on the far side.",
        ],
        "hint": f"Fastest path is `router ospf {pid}` then a network statement per interface, "
                f"wildcard 0.0.0.255 for the /24s and 0.0.0.0 for the /32 loopbacks.",
        "solution": solution,
        "checks": chk,
        "generated": True,
    }


# ---------------------------------------------------------------- template B
def _mtu_fault(rng: random.Random, lab_id: str) -> dict:
    """Ch20-level: pre-inject an adjacency fault, ask the student to find and fix it."""
    pid = rng.choice([1, 1, 7, 33])
    p2 = rng.choice([17, 24, 30, 44])
    bad_mtu = rng.choice([1400, 1450, 900, 1200])
    fault = rng.choice(["mtu", "area"])
    lo = [rng.randint(1, 223) for _ in range(3)]
    lo_ip = lambda i: f"{lo[i]}.{lo[i]}.{lo[i]}.{lo[i]}"  # noqa: E731
    r1_lo, r2_lo, r3_lo = lo_ip(0), lo_ip(1), lo_ip(2)
    net12, net23 = f"10.{p2}.12", f"10.{p2}.23"

    topo_devs = [
        _R("R1", 120, 90, {"Loopback0": {"ip": f"{r1_lo}/32"},
                           "GigabitEthernet0/0": {"ip": f"{net12}.1/24"}}),
        _R("R2", 340, 90, {"Loopback0": {"ip": f"{r2_lo}/32"},
                           "GigabitEthernet0/0": {"ip": f"{net12}.2/24"},
                           "GigabitEthernet0/1": {"ip": f"{net23}.2/24",
                                                  "mtu": bad_mtu if fault == "mtu" else 1500}}),
        _R("R3", 560, 90, {"Loopback0": {"ip": f"{r3_lo}/32"},
                           "GigabitEthernet0/1": {"ip": f"{net23}.3/24", "mtu": 1500}}),
    ]

    def preconfig(devices):
        by = {d["hostname"]: d for d in devices}
        area23 = 1 if fault == "area" else 0
        by["R1"]["ospf"] = {"pid": pid, "area": 0, "routers": [
            {"net": net12 + ".0", "pref": 24, "area": 0, "wild": "0.0.0.255"},
            {"net": r1_lo, "pref": 32, "area": 0, "wild": "0.0.0.0"}]}
        by["R2"]["ospf"] = {"pid": pid, "area": 0, "routers": [
            {"net": net12 + ".0", "pref": 24, "area": 0, "wild": "0.0.0.255"},
            {"net": r2_lo, "pref": 32, "area": 0, "wild": "0.0.0.0"},
            {"net": net23 + ".0", "pref": 24, "area": area23, "wild": "0.0.0.255"}]}
        by["R3"]["ospf"] = {"pid": pid, "area": 0, "routers": [
            {"net": net23 + ".0", "pref": 24, "area": 0, "wild": "0.0.0.255"},
            {"net": r3_lo, "pref": 32, "area": 0, "wild": "0.0.0.0"}]}

    chk = [
        {"id": "r2r3-full",
         "desc": "R2 and R3 form a FULL adjacency",
         "test": lambda t: any(n["state"] == "FULL" and n["nbrRid"] == r3_lo
                               for n in M.ospf_neighbors(t, M.by_name(t, "R2")))},
        {"id": "no-collateral",
         "desc": "R1↔R2 stays FULL — the working adjacency is untouched",
         "test": lambda t: any(n["state"] == "FULL"
                               for n in M.ospf_neighbors(t, M.by_name(t, "R1")))},
        {"id": "r1-learns-r3",
         "desc": f"R1 learns {r3_lo}/32 over OSPF",
         "test": lambda t: M.route_via_protocol(t, M.by_name(t, "R1"), r3_lo, 32, "ospf")},
        {"id": "area0",
         "desc": f"{net23}.0/24 is in area 0 on both R2 and R3",
         "test": lambda t: all(
             any(r["net"] == net23 + ".0" and r["pref"] == 24 and r["area"] == 0
                 for r in (M.by_name(t, h).get("ospf") or {}).get("routers", []))
             for h in ("R2", "R3"))},
        {"id": "reach",
         "desc": f"R3 can reach {r1_lo}",
         "test": lambda t: M.can_reach(t, M.by_name(t, "R3"), r1_lo)},
    ]

    sol = []
    if fault == "area":
        sol += ["! R2", "conf t", f"router ospf {pid}",
                f" no network {net23}.0 0.0.0.255 area 1",
                f" network {net23}.0 0.0.0.255 area 0", " exit", "end"]
    else:
        sol += ["! R2", "conf t", "interface g0/1", " ip ospf mtu-ignore", " exit", "end"]
        sol += ["! R3", "conf t", "interface g0/1", " ip ospf mtu-ignore", " exit", "end"]
    sol += ["show ip ospf neighbor", "show ip route ospf"]

    fault_text = (
        f"R2's interface toward R3 was left in area 1 while R3 is in area 0, so the pair never "
        f"becomes adjacent."
        if fault == "area" else
        f"R2's interface toward R3 has an MTU of {bad_mtu} while R3 uses 1500, so the pair stalls "
        f"in EXSTART/EXCHANGE."
    )

    return {
        "id": lab_id,
        "title": f"Generated — OSPF Troubleshooting ({'area' if fault == 'area' else 'MTU'} fault)",
        "difficulty": "Core skill",
        "blueprint": "CCNA 3.4.a / ENARSI 3.2 — troubleshoot OSPF adjacencies",
        "minutes": 20,
        "brief": "R1↔R2 is healthy. R2↔R3 never reaches FULL. Find out why and fix it without "
                 "breaking the adjacency that already works.",
        "topology": {"devices": topo_devs, "preconfig": preconfig},
        "tasks": [
            "Confirm R1↔R2 is FULL and leave it alone.",
            "Run `show ip ospf neighbor` on R2 and R3 and read the state.",
            "Identify the mismatched parameter and correct it.",
            "Recheck that all three routers can reach every loopback.",
        ],
        "hint": "Compare the two sides of the R2↔R3 link: area number, MTU, and hello timers. "
                "Remember `show ip ospf interface` prints the MTU and area per interface.",
        "solution": sol,
        "checks": chk,
        "generated": True,
        "_fault": fault,
        "_answer_text": fault_text,
    }


# ---------------------------------------------------------------- template C
def _multiarea(rng: random.Random, lab_id: str) -> dict:
    """Ch19/Ch20 multi-area: R2 becomes an ABR between area 0 and area 1."""
    pid = rng.choice([1, 1, 5, 20])
    p2 = rng.choice([17, 24, 30, 44])
    area_x = rng.choice([1, 2, 3])
    lo = [rng.randint(1, 223) for _ in range(3)]
    lo_ip = lambda i: f"{lo[i]}.{lo[i]}.{lo[i]}.{lo[i]}"  # noqa: E731
    r1_lo, r2_lo, r3_lo = lo_ip(0), lo_ip(1), lo_ip(2)
    net12, net23 = f"10.{p2}.12", f"10.{p2}.23"

    topo_devs = [
        _R("R1", 120, 90, {"Loopback0": {"ip": f"{r1_lo}/32"},
                           "GigabitEthernet0/0": {"ip": f"{net12}.1/24"}}),
        _R("R2", 340, 90, {"Loopback0": {"ip": f"{r2_lo}/32"},
                           "GigabitEthernet0/0": {"ip": f"{net12}.2/24"},
                           "GigabitEthernet0/1": {"ip": f"{net23}.2/24"}}),
        _R("R3", 560, 90, {"Loopback0": {"ip": f"{r3_lo}/32"},
                           "GigabitEthernet0/1": {"ip": f"{net23}.3/24"}}),
    ]

    def nbr(t, host):
        return M.ospf_neighbors(t, M.by_name(t, host))

    def area_of(t, host, net):
        return [r["area"] for r in (M.by_name(t, host).get("ospf") or {}).get("routers", [])
                if r["net"] == net and r["pref"] == 24]

    chk = [
        {"id": "r1-area0",
         "desc": f"R1 has a FULL adjacency in area 0",
         "test": lambda t: any(n["state"] == "FULL" for n in nbr(t, "R1"))},
        {"id": "r2-both",
         "desc": f"R2 forms TWO FULL adjacencies (it is the ABR)",
         "test": lambda t: len([n for n in nbr(t, "R2") if n["state"] == "FULL"]) == 2},
        {"id": "r3-areax",
         "desc": f"R3 has a FULL adjacency to R2",
         "test": lambda t: any(n["state"] == "FULL" for n in nbr(t, "R3"))},
        {"id": "split",
         "desc": f"{net12}.0/24 sits in area 0 and {net23}/24 sits in area {area_x} on R2",
         "test": lambda t: area_of(t, "R2", net12 + ".0") == [0]
                           and area_of(t, "R2", net23 + ".0") == [area_x]},
        {"id": "inter-area",
         "desc": f"R1 reaches {r3_lo} across the area boundary (an O IA route)",
         "test": lambda t: any(r["net"] == r3_lo and r["pref"] == 32 and "IA" in r["code"]
                               for r in M.routing_table(t, M.by_name(t, "R1")))},
        {"id": "reach",
         "desc": f"R3 can reach {r1_lo}",
         "test": lambda t: M.can_reach(t, M.by_name(t, "R3"), r1_lo)},
    ]

    solution = ["! R1", "conf t", f"router ospf {pid}",
                f" network {net12}.0 0.0.0.255 area 0",
                f" network {r1_lo} 0.0.0.0 area 0", " exit", "end",
                "! R2 (ABR)", "conf t", f"router ospf {pid}",
                f" network {net12}.0 0.0.0.255 area 0",
                f" network {r2_lo} 0.0.0.0 area 0",
                f" network {net23}.0 0.0.0.255 area {area_x}", " exit", "end",
                "! R3", "conf t", f"router ospf {pid}",
                f" network {net23}.0 0.0.0.255 area {area_x}",
                f" network {r3_lo} 0.0.0.0 area {area_x}", " exit", "end",
                "show ip ospf neighbor", "show ip route ospf"]

    return {
        "id": lab_id,
        "title": f"Generated — OSPF Multi-Area (ABR, area {area_x})",
        "difficulty": "Core skill",
        "blueprint": "CCNA 3.4 / ENARSI 3.1 — multi-area OSPF and ABRs",
        "minutes": 20,
        "brief": f"R2 must become an Area Border Router: {net12}.0/24 and its loopback in area 0, "
                 f"{net23}.0/24 and R3's loopback in area {area_x}. R1 must learn R3's loopback as "
                 f"an inter-area (O IA) route.",
        "topology": {"devices": topo_devs},
        "tasks": [
            f"Put {net12}.0/24 and {r1_lo}/32 in area 0 on R1.",
            f"On R2, put the R1-facing link in area 0 and the R3-facing link in area {area_x}.",
            f"Put {net23}.0/24 and {r3_lo}/32 in area {area_x} on R3.",
            "Verify R1 sees R3's loopback as O IA — not O.",
        ],
        "hint": "An ABR has at least one interface in area 0 and at least one in another area. "
                "The area number goes at the end of each network statement.",
        "solution": solution,
        "checks": chk,
        "generated": True,
    }


# ---------------------------------------------------------------- template D
def _network_types(rng: random.Random, lab_id: str) -> dict:
    """Ch21: fix a mixed broadcast / point-to-point network type on one link.

    A network-type mismatch is the chapter's signature failure: the adjacency
    reaches FULL but no routes are installed. The check pins that behaviour.
    """
    pid = rng.choice([1, 1, 4, 12])
    p2 = rng.choice([17, 24, 30, 44])
    lo = [rng.randint(1, 223) for _ in range(3)]
    lo_ip = lambda i: f"{lo[i]}.{lo[i]}.{lo[i]}.{lo[i]}"  # noqa: E731
    r1_lo, r2_lo, r3_lo = lo_ip(0), lo_ip(1), lo_ip(2)
    net12, net23 = f"10.{p2}.12", f"10.{p2}.23"

    topo_devs = [
        _R("R1", 120, 90, {"Loopback0": {"ip": f"{r1_lo}/32"},
                           "GigabitEthernet0/0": {"ip": f"{net12}.1/24"}}),
        _R("R2", 340, 90, {"Loopback0": {"ip": f"{r2_lo}/32"},
                           "GigabitEthernet0/0": {"ip": f"{net12}.2/24"},
                           "GigabitEthernet0/1": {"ip": f"{net23}.2/24"}}),
        _R("R3", 560, 90, {"Loopback0": {"ip": f"{r3_lo}/32"},
                           "GigabitEthernet0/1": {"ip": f"{net23}.3/24"}}),
    ]

    def preconfig(devices):
        by = {d["hostname"]: d for d in devices}
        for h, nets in (("R1", [(net12 + ".0", r1_lo)]),
                        ("R2", [(net12 + ".0", r2_lo), (net23 + ".0", None)]),
                        ("R3", [(net23 + ".0", r3_lo)])):
            routers = []
            for net, l in nets:
                routers.append({"net": net, "pref": 24, "area": 0, "wild": "0.0.0.255"})
            for ip in ([r1_lo] if h == "R1" else [r2_lo] if h == "R2" else [r3_lo]):
                routers.append({"net": ip, "pref": 32, "area": 0, "wild": "0.0.0.0"})
            by[h]["ospf"] = {"pid": pid, "area": 0, "routers": routers}
        # inject the fault: R2's R3-facing link is point-to-point, R3 is broadcast
        by["R2"]["intf"]["GigabitEthernet0/1"]["ospfNet"] = "point-to-point"

    chk = [
        {"id": "r2r3-full",
         "desc": "R2 and R3 are FULL neighbours (this already works — do not break it)",
         "test": lambda t: any(n["state"] == "FULL" and n["nbrRid"] == r3_lo
                               for n in M.ospf_neighbors(t, M.by_name(t, "R2")))},
        {"id": "types-match",
         "desc": f"Both ends of {net23}.0/24 use the same OSPF network type",
         "test": lambda t: (M.by_name(t, "R2")["intf"]["GigabitEthernet0/1"]
                            .get("ospfNet", "broadcast")
                            == M.by_name(t, "R3")["intf"]["GigabitEthernet0/1"]
                            .get("ospfNet", "broadcast"))},
        {"id": "r1-learns-r3",
         "desc": f"R1 installs {r3_lo}/32 as an OSPF route (this is what the mismatch broke)",
         "test": lambda t: M.route_via_protocol(t, M.by_name(t, "R1"), r3_lo, 32, "ospf")},
        {"id": "r3-learns-r1",
         "desc": f"R3 installs {r1_lo}/32 as an OSPF route",
         "test": lambda t: M.route_via_protocol(t, M.by_name(t, "R3"), r1_lo, 32, "ospf")},
        {"id": "reach",
         "desc": f"R3 can reach {r1_lo}",
         "test": lambda t: M.can_reach(t, M.by_name(t, "R3"), r1_lo)},
    ]

    solution = ["! R2 — make the R3 link match R3 (broadcast is the default)",
                "conf t", "interface g0/1", " no ip ospf network point-to-point",
                " exit", "end",
                "show ip ospf neighbor", "show ip route ospf"]

    return {
        "id": lab_id,
        "title": "Generated — OSPF Network Type Mismatch",
        "difficulty": "Tricky",
        "blueprint": "CCNA 3.4.b/c — point-to-point and broadcast network types",
        "minutes": 15,
        "brief": f"R1↔R2 routes fine. R2 and R3 are FULL neighbours but R1 never learns "
                 f"R3's loopback. A network type on one side of {net23}.0/24 was changed by hand.",
        "topology": {"devices": topo_devs, "preconfig": preconfig},
        "tasks": [
            "Confirm R2↔R3 is FULL — this fault does NOT break the adjacency.",
            "Compare the OSPF network type on both ends: `show ip ospf interface g0/1`.",
            "Make both ends the same network type.",
            "Verify R1 now installs R3's loopback as an O route.",
        ],
        "hint": "A network-type mismatch lets the adjacency reach FULL and still installs no "
                "routes, because each side expects different LSA detail (a DR on one side, none "
                "on the other). `show ip ospf interface g0/1` reports the type as the State field.",
        "solution": solution,
        "checks": chk,
        "generated": True,
        "_fault": "network-type",
    }


# ================================================================ helpers
def _loop(i: int) -> str:
    """Deterministic-looking but seed-random loopback, always a valid /32."""
    return f"{i}.{i}.{i}.{i}"


def _line_topology(rng, names=("R1", "R2", "R3"), p2=None):
    """Three routers cabled R1—R2—R3, fresh addressing."""
    p2 = p2 or rng.choice([17, 24, 30, 44, 61, 88])
    lo = [rng.randint(2, 220) for _ in names]
    ips = {h: _loop(lo[i]) for i, h in enumerate(names)}
    n12, n23 = f"10.{p2}.12", f"10.{p2}.23"     # prefixes; ".0" added where a network is meant
    devs = [
        _R(names[0], 120, 90, {"Loopback0": {"ip": f"{ips[names[0]]}/32"},
                               "GigabitEthernet0/0": {"ip": f"{n12}.1/24"}}),
        _R(names[1], 340, 90, {"Loopback0": {"ip": f"{ips[names[1]]}/32"},
                               "GigabitEthernet0/0": {"ip": f"{n12}.2/24"},
                               "GigabitEthernet0/1": {"ip": f"{n23}.2/24"}}),
        _R(names[2], 560, 90, {"Loopback0": {"ip": f"{ips[names[2]]}/32"},
                               "GigabitEthernet0/1": {"ip": f"{n23}.3/24"}}),
    ]
    return devs, ips, n12, n23


# ---------------------------------------------------------------- template E
def _passive_interface(rng: random.Random, lab_id: str) -> dict:
    """Ch20: OSPF is up everywhere but the loopbacks are still advertised by
    a network statement — the student must make the loopbacks passive."""
    pid = rng.choice([1, 1, 10, 42])
    devs, ips, n12, n23 = _line_topology(rng)
    r1_lo, r2_lo, r3_lo = ips["R1"], ips["R2"], ips["R3"]

    def preconfig(devices):
        by = {d["hostname"]: d for d in devices}
        spec = {"R1": ([(n12 + ".0", 24)], r1_lo),
                "R2": ([(n12 + ".0", 24), (n23 + ".0", 24)], r2_lo),
                "R3": ([(n23 + ".0", 24)], r3_lo)}
        for h, (nets, lo) in spec.items():
            routers = [{"net": n, "pref": p, "area": 0, "wild": "0.0.0.255"}
                       for n, p in nets]
            routers.append({"net": lo, "pref": 32, "area": 0, "wild": "0.0.0.0"})
            by[h]["ospf"] = {"pid": pid, "area": 0, "routers": routers}

    def passive_on(t, host):
        d = M.by_name(t, host)
        o = d.get("ospf") or {}
        return any(str(x).startswith(("Lo", "loop", "Loop"))
                   for x in (o.get("passive") or [])) or all(
            c.get("ospfPassive") for n, c in d["intf"].items()
            if n.startswith(("Lo", "loop", "Loop")) and c.get("ip"))

    chk = [
        {"id": "nbrs", "desc": "All three adjacencies are FULL",
         "test": lambda t: all(len([n for n in M.ospf_neighbors(t, M.by_name(t, h))
                                    if n["state"] == "FULL"]) == (2 if h == "R2" else 1)
                               for h in ("R1", "R2", "R3"))},
        {"id": "lo-r1", "desc": "R1's loopback is passive",
         "test": lambda t: passive_on(t, "R1")},
        {"id": "lo-r2", "desc": "R2's loopback is passive",
         "test": lambda t: passive_on(t, "R2")},
        {"id": "lo-r3", "desc": "R3's loopback is passive",
         "test": lambda t: passive_on(t, "R3")},
        {"id": "still-advertised",
         "desc": f"R3 still learns {r1_lo}/32 (passive does not stop advertisement)",
         "test": lambda t: M.route_via_protocol(t, M.by_name(t, "R3"), r1_lo, 32, "ospf")},
        {"id": "reach", "desc": f"R3 can reach {r1_lo}",
         "test": lambda t: M.can_reach(t, M.by_name(t, "R3"), r1_lo)},
    ]

    solution = []
    for h, lo in (("R1", r1_lo), ("R2", r2_lo), ("R3", r3_lo)):
        solution += [f"! {h}", "conf t", f"router ospf {pid}",
                     " passive-interface Loopback0", " exit", "end",
                     "show ip ospf interface brief"]

    return {
        "id": lab_id,
        "title": f"Generated — Passive Interface on the Loopbacks (process {pid})",
        "difficulty": "Warm-up",
        "blueprint": "ENARSI 3.1.d / CCNA 3.4 — passive interfaces",
        "minutes": 12,
        "brief": "OSPF is already running everywhere and every loopback is advertised by a "
                 "network statement. Hellos are being sent out of loopbacks that have no possible "
                 "neighbour. Stop that without dropping the loopback from OSPF.",
        "topology": {"devices": devs, "preconfig": preconfig},
        "tasks": [
            "Confirm every adjacency is FULL before you change anything.",
            "Make the loopback on each router passive.",
            "Prove the loopback subnets are still advertised after the change.",
            "Check `show ip ospf interface brief` — a passive interface shows no neighbours.",
        ],
        "hint": "`passive-interface Loopback0` under `router ospf` stops Hellos on that "
                "interface but the network statement still places the prefix in OSPF. It is not "
                "the same as removing the network statement.",
        "solution": solution,
        "checks": chk,
        "generated": True,
    }


# ---------------------------------------------------------------- template F
def _default_route(rng: random.Random, lab_id: str) -> dict:
    """Ch20: R2 has no OSPF at all on the R2-R3 side; R3 must learn a default."""
    pid = rng.choice([1, 1, 7, 55])
    devs, ips, n12, n23 = _line_topology(rng)
    r1_lo, r2_lo, r3_lo = ips["R1"], ips["R2"], ips["R3"]

    def preconfig(devices):
        by = {d["hostname"]: d for d in devices}
        by["R1"]["ospf"] = {"pid": pid, "area": 0, "routers": [
            {"net": n12 + ".0", "pref": 24, "area": 0, "wild": "0.0.0.255"},
            {"net": r1_lo, "pref": 32, "area": 0, "wild": "0.0.0.0"}]}
        by["R2"]["ospf"] = {"pid": pid, "area": 0, "routers": [
            {"net": n12 + ".0", "pref": 24, "area": 0, "wild": "0.0.0.255"},
            {"net": n23 + ".0", "pref": 24, "area": 0, "wild": "0.0.0.255"},
            {"net": r2_lo, "pref": 32, "area": 0, "wild": "0.0.0.0"}]}
        by["R3"]["ospf"] = {"pid": pid, "area": 0, "routers": [
            {"net": n23 + ".0", "pref": 24, "area": 0, "wild": "0.0.0.255"},
            {"net": r3_lo, "pref": 32, "area": 0, "wild": "0.0.0.0"}]}

    chk = [
        {"id": "full", "desc": "R1↔R2 and R2↔R3 are FULL",
         "test": lambda t: all(len([n for n in M.ospf_neighbors(t, M.by_name(t, h))
                                    if n["state"] == "FULL"]) == (2 if h == "R2" else 1)
                               for h in ("R1", "R2", "R3"))},
        {"id": "default-orig", "desc": "R1 runs `default-information originate`",
         "test": lambda t: bool((M.by_name(t, "R1").get("ospf") or {}).get("defaultOriginate"))},
        {"id": "r3-default", "desc": "R3 installs a default route learned over OSPF",
         "test": lambda t: any(r["net"] == "0.0.0.0" and r["pref"] == 0 and "O" in r["code"]
                               for r in M.routing_table(t, M.by_name(t, "R3")))},
        {"id": "r3-reach-r1lo", "desc": f"R3 can reach {r1_lo} through the default",
         "test": lambda t: M.can_reach(t, M.by_name(t, "R3"), r1_lo)},
    ]

    solution = [
        "! R1 — originate the default that already points at R2",
        "conf t",
        f"ip route 0.0.0.0 0.0.0.0 {n12}.2   ! the default the router should advertise",
        "router ospf " + str(pid),
        " default-information originate",
        " exit", "end",
        "show ip ospf database",
        "! R3 — verify you now have a /0 via OSPF",
        "show ip route ospf",
    ]

    return {
        "id": lab_id,
        "title": "Generated — OSPF Default Route Injection",
        "difficulty": "Core skill",
        "blueprint": "ENARSI 3.1.e / CCNA 3.4 — default-information originate",
        "minutes": 15,
        "brief": f"OSPF is fully converged but R3 has no path to anything outside the OSPF domain. "
                 f"R1 already has a static default pointing at R2; make R3 learn a default over OSPF.",
        "topology": {"devices": devs, "preconfig": preconfig},
        "tasks": [
            "Verify the adjacencies are FULL and R3 has only OSPF routes.",
            "Give R1 a static default route pointing at R2.",
            "Inject the default into OSPF on R1.",
            "Confirm R3 installs a default (0.0.0.0/0) learned over OSPF.",
        ],
        "hint": "`default-information originate` under `router ospf` only advertises a default "
                "if the router already has one. Add `always` if you want to advertise it without "
                "a local default route.",
        "solution": solution,
        "checks": chk,
        "generated": True,
    }


# ---------------------------------------------------------------- template G
def _router_id(rng: random.Random, lab_id: str) -> dict:
    """Ch20: duplicate router-ids break the OSPF domain. Fix and pin the RID."""
    pid = rng.choice([1, 1, 9, 27])
    devs, ips, n12, n23 = _line_topology(rng)
    r1_lo, r2_lo, r3_lo = ips["R1"], ips["R2"], ips["R3"]
    want_rid = rng.choice(["99.99.99.99", "100.100.100.100", "200.200.200.200"])

    def preconfig(devices):
        by = {d["hostname"]: d for d in devices}
        spec = {"R1": ([(n12 + ".0", 24)], r1_lo, None),
                "R2": ([(n12 + ".0", 24), (n23 + ".0", 24)], r2_lo, r1_lo),   # duplicate!
                "R3": ([(n23 + ".0", 24)], r3_lo, None)}
        for h, (nets, lo, rid) in spec.items():
            routers = [{"net": n, "pref": p, "area": 0, "wild": "0.0.0.255"}
                       for n, p in nets]
            routers.append({"net": lo, "pref": 32, "area": 0, "wild": "0.0.0.0"})
            by[h]["ospf"] = {"pid": pid, "area": 0, "routers": routers, "rid": rid}

    chk = [
        {"id": "no-conflict", "desc": "No two routers share a router-id",
         "test": lambda t: not M.ospf_rid_conflict(t)},
        {"id": "r2-rid", "desc": f"R2 has the explicit router-id {want_rid}",
         "test": lambda t: (M.by_name(t, "R2").get("ospf") or {}).get("rid") == want_rid},
        {"id": "nbrs", "desc": "All adjacencies are FULL again",
         "test": lambda t: all(len([n for n in M.ospf_neighbors(t, M.by_name(t, h))
                                    if n["state"] == "FULL"]) == (2 if h == "R2" else 1)
                               for h in ("R1", "R2", "R3"))},
        {"id": "reach", "desc": f"R3 can reach {r1_lo}",
         "test": lambda t: M.can_reach(t, M.by_name(t, "R3"), r1_lo)},
    ]

    return {
        "id": lab_id,
        "title": "Generated — Duplicate Router-ID",
        "difficulty": "Tricky",
        "blueprint": "ENARSI 3.2.c / CCNA 3.4 — OSPF router-id",
        "minutes": 15,
        "brief": "R2 was cloned from R1's configuration and kept its router-id. Nothing forms. "
                 "Give R2 the router-id the design calls for and bring the domain back.",
        "topology": {"devices": devs, "preconfig": preconfig},
        "tasks": [
            "Read each router's RID with `show ip ospf` and spot the clash.",
            f"Set R2's router-id explicitly to {want_rid}.",
            "Confirm every adjacency returns to FULL.",
            f"Verify R3 has an OSPF route to {r1_lo}.",
        ],
        "hint": f"Under `router ospf {pid}` run `router-id {want_rid}`. A duplicate RID means both "
                f"routers claim the same identity, so neither accepts the other's LSAs. In real IOS "
                f"you need `clear ip ospf process` for a new RID to take effect.",
        "solution": ["! R2", "conf t", f"router ospf {pid}", f" router-id {want_rid}",
                     " exit", "end", "clear ip ospf process", "show ip ospf",
                     "show ip ospf neighbor"],
        "checks": chk,
        "generated": True,
        "_fault": "router-id",
    }


# ---------------------------------------------------------------- template H
def _cost_routing(rng: random.Random, lab_id: str) -> dict:
    """Ch19: two equal-cost paths already exist; make one the primary by cost."""
    pid = rng.choice([1, 1, 12, 33])
    p2 = rng.choice([10, 20, 40])
    lo = [rng.randint(2, 220) for _ in range(4)]
    l1, l2, l3, l4 = (_loop(x) for x in lo)
    b12, b23 = f"10.{p2}.12", f"10.{p2}.23"
    b14, b43 = f"10.{p2}.14", f"10.{p2}.43"
    a12, a23, a14, a43 = f"{b12}.0", f"{b23}.0", f"{b14}.0", f"{b43}.0"

    devs = [
        _R("R1", 110, 60, {"Loopback0": {"ip": f"{l1}/32"},
                           "GigabitEthernet0/0": {"ip": f"{b12}.1/24"},
                           "GigabitEthernet0/1": {"ip": f"{b14}.1/24"}}),
        _R("R2", 330, 60, {"Loopback0": {"ip": f"{l2}/32"},
                           "GigabitEthernet0/0": {"ip": f"{b12}.2/24"},
                           "GigabitEthernet0/1": {"ip": f"{b23}.2/24"}}),
        _R("R3", 550, 60, {"Loopback0": {"ip": f"{l3}/32"},
                           "GigabitEthernet0/1": {"ip": f"{b23}.3/24"},
                           "GigabitEthernet0/0": {"ip": f"{b43}.3/24"}}),
        _R("R4", 330, 210, {"Loopback0": {"ip": f"{l4}/32"},
                            "GigabitEthernet0/1": {"ip": f"{b14}.4/24"},
                            "GigabitEthernet0/0": {"ip": f"{b43}.4/24"}}),
    ]

    def preconfig(devices):
        by = {k["hostname"]: k for k in devices}
        spec = {"R1": ([a12, a14], l1), "R2": ([a12, a23], l2),
                "R3": ([a23, a43], l3), "R4": ([a14, a43], l4)}
        for h, (nets, l) in spec.items():
            routers = [{"net": n, "pref": 24, "area": 0, "wild": "0.0.0.255"} for n in nets]
            routers.append({"net": l, "pref": 32, "area": 0, "wild": "0.0.0.0"})
            by[h]["ospf"] = {"pid": pid, "area": 0, "routers": routers}

    def next_hop_ifs(t, host, target_lo):
        rows = [r for r in M.routing_table(t, M.by_name(t, host))
                if r["net"] == target_lo and r["pref"] == 32]
        return rows

    def next_hops(t, host, target_lo):
        """Both next-hops R1's SPF can reach the prefix through."""
        return {r["viaNh"] for r in M.ospf_routes(t, M.by_name(t, host))
                if r["net"] == target_lo and r["pref"] == 32}

    # Every check must describe the FINISHED state: the lab already starts at
    # partial credit (the solvability test asserts it does not start solved), so
    # a check asserting the broken starting condition would fail on success.
    chk = [
        {"id": "cost", "desc": "The R1↔R2↔R3 path is cheaper than R1↔R4↔R3",
         "test": lambda t: (M.by_name(t, "R1")["intf"]["GigabitEthernet0/0"].get("ospfCost", 1)
                            < M.by_name(t, "R1")["intf"]["GigabitEthernet0/1"].get("ospfCost", 1))},
        {"id": "one-path", "desc": "R1 now shows a single path to R3's loopback",
         "test": lambda t: len(next_hops(t, "R1", l3)) == 1},
        {"id": "via-r2", "desc": f"The surviving path to {l3} is via R2",
         "test": lambda t: any(str(r.get("viaNh", "")).startswith(f"{b12}.2")
                               for r in next_hop_ifs(t, "R1", l3))},
        {"id": "reach", "desc": f"R3 can still reach {l1}",
         "test": lambda t: M.can_reach(t, M.by_name(t, "R3"), l1)},
    ]

    return {
        "id": lab_id,
        "title": "Generated — OSPF Cost and Path Selection",
        "difficulty": "Core skill",
        "blueprint": "ENARSI 3.1.c / CCNA 3.4 — OSPF cost",
        "minutes": 18,
        "brief": f"R1 reaches R3's loopback {l3} over two equal-cost paths, R1→R2→R3 and "
                 f"R1→R4→R3, so it load-balances. Engineering wants all traffic to prefer the "
                 f"upper path through R2.",
        "topology": {"devices": devs, "preconfig": preconfig},
        "tasks": [
            "Confirm R1 currently installs two equal-cost paths.",
            "Raise the cost of R1's interface towards R4 so it is no longer preferred.",
            "Confirm R1 keeps a single path and that it goes via R2.",
        ],
        "hint": "Cost is additive per interface: total = sum of the outgoing interface costs "
                "along the path. Changing `ip ospf cost` on R1's R4-facing interface makes that "
                "whole path more expensive. The default cost is reference-bandwidth/bandwidth, "
                "with a 100 Mbps reference so anything 100 Mbps or faster is cost 1.",
        "solution": ["! R1", "conf t", "interface g0/1",
                     " ip ospf cost 100", " exit", "end",
                     "show ip route ospf", "show ip ospf interface brief"],
        "checks": chk,
        "generated": True,
    }


# ------------------------------------------------------------------- BGP
# Every imported topic used to be handed an OSPF lab, whichever subject it was
# about. These templates give BGP chapters labs that exercise BGP itself, so a
# surprise draw in a BGP topic stays in scope.


def _bgp_line(rng, ebgp_on_left: bool):
    """Three routers where R1 is in its own AS and R2/R3 share one."""
    as_org, as_isp = rng.sample([100, 200, 300, 65000, 65001, 65100, 65200, 64500], 2)
    p2 = rng.choice([17, 24, 30, 44, 61, 88])
    lo = [rng.randint(2, 220) for _ in range(3)]
    r1_lo, r2_lo, r3_lo = (_loop(x) for x in lo)
    n12, n23 = f"10.{p2}.12", f"10.{p2}.23"
    devs = [
        _R("R1", 120, 90, {"Loopback0": {"ip": f"{r1_lo}/32"},
                           "GigabitEthernet0/0": {"ip": f"{n12}.1/24"}}),
        _R("R2", 340, 90, {"Loopback0": {"ip": f"{r2_lo}/32"},
                           "GigabitEthernet0/0": {"ip": f"{n12}.2/24"},
                           "GigabitEthernet0/1": {"ip": f"{n23}.2/24"}}),
        _R("R3", 560, 90, {"Loopback0": {"ip": f"{r3_lo}/32"},
                           "GigabitEthernet0/1": {"ip": f"{n23}.3/24"}}),
    ]
    return devs, dict(as_org=as_org, as_isp=as_isp, n12=n12, n23=n23,
                      r1_lo=r1_lo, r2_lo=r2_lo, r3_lo=r3_lo)


def _bgp_dict(asn, neighbors, networks=None) -> dict:
    """A preconfigured BGP process in the exact shape the model expects."""
    return {"as": asn, "routerId": None, "neighbors": list(neighbors),
            "networks": list(networks or []), "nextHopSelf": False}


def _bgp_sessions(rng: random.Random, lab_id: str) -> dict:
    """Ch: bring up one eBGP session and one iBGP session."""
    devs, v = _bgp_line(rng, True)
    as_org, as_isp = v["as_org"], v["as_isp"]
    n12, n23 = v["n12"], v["n23"]
    r1_lo, r2_lo, r3_lo = v["r1_lo"], v["r2_lo"], v["r3_lo"]

    def sess(t, host, ip):
        d = M.by_name(t, host)
        for n in (d.get("bgp") or {}).get("neighbors") or []:
            if n["ip"] == ip:
                return M.bgp_session_up(t, d, n)
        return None

    chk = [
        {"id": "ebgp-up", "desc": f"R1 and R2 have an established eBGP session",
         "test": lambda t: sess(t, "R1", f"{n12}.2") is not None},
        {"id": "ibgp-up", "desc": f"R2 and R3 have an established iBGP session",
         "test": lambda t: sess(t, "R2", f"{n23}.3") is not None},
        {"id": "as-org", "desc": f"R2 and R3 both run AS {as_org}",
         "test": lambda t: all(int((M.by_name(t, h).get("bgp") or {}).get("as", -1)) == as_org
                               for h in ("R2", "R3"))},
        {"id": "as-isp", "desc": f"R1 runs AS {as_isp}",
         "test": lambda t: int((M.by_name(t, "R1").get("bgp") or {}).get("as", -1)) == as_isp},
        {"id": "r2-learns-r1", "desc": f"R2 learns {r1_lo}/32 over BGP",
         "test": lambda t: M.route_via_protocol(t, M.by_name(t, "R2"), r1_lo, 32, "bgp")},
    ]

    solution = [
        "! R1", "conf t", f"router bgp {as_isp}",
        f" neighbor {n12}.2 remote-as {as_org}",
        f" network {r1_lo} mask 255.255.255.255", " exit", "end",
        "show ip bgp summary",
        "! R2", "conf t", f"router bgp {as_org}",
        f" neighbor {n12}.1 remote-as {as_isp}",
        f" neighbor {n23}.3 remote-as {as_org}", " exit", "end",
        "show ip bgp summary",
        "! R3", "conf t", f"router bgp {as_org}",
        f" neighbor {n23}.2 remote-as {as_org}", " exit", "end",
        "show ip bgp summary",
    ]

    return {
        "id": lab_id,
        "title": f"Generated — eBGP and iBGP sessions (AS {as_isp} to AS {as_org})",
        "difficulty": "Warm-up",
        "blueprint": "ENARSI 3.2 — eBGP and iBGP neighbor relationships",
        "minutes": 15,
        "brief": f"R1 is in AS {as_isp}; R2 and R3 are both in AS {as_org}. The cable R1-R2 "
                 f"must carry an eBGP session and R2-R3 an iBGP session. Advertise R1's "
                 f"loopback and confirm R2 learns it over BGP.",
        "topology": {"devices": devs},
        "tasks": [
            f"Start BGP on R1 with AS {as_isp}, R2 and R3 with AS {as_org}.",
            f"Peer R1 with {n12}.2 (eBGP: different AS numbers).",
            f"Peer R2 with {n23}.3 and R3 with {n23}.2 (iBGP: same AS number).",
            f"Advertise {r1_lo}/32 with a network statement so R2 installs it.",
            "Check with show ip bgp summary — the state must read Established.",
        ],
        "hint": "A session comes up only when BOTH sides list each other with matching AS "
                "numbers. eBGP here is R1<->R2 because the AS numbers differ.",
        "solution": solution,
        "checks": chk,
        "generated": True,
    }


def _bgp_remote_as(rng: random.Random, lab_id: str) -> dict:
    """Troubleshooting: one side has the wrong remote-as, so the session hangs."""
    devs, v = _bgp_line(rng, True)
    as_org, as_isp = v["as_org"], v["as_isp"]
    n12, n23, r1_lo = v["n12"], v["n23"], v["r1_lo"]
    wrong_as = as_org + 100 if as_org < 65000 else as_org + 7

    def preconfig(devices):
        by = {d["hostname"]: d for d in devices}
        by["R1"]["bgp"] = _bgp_dict(as_isp, [{"ip": f"{n12}.2", "pref": 24, "remoteAs": as_org}],
                                    [{"net": r1_lo, "pref": 32}])
        # R2 peers with R1 but names the WRONG remote AS
        by["R2"]["bgp"] = _bgp_dict(as_org, [{"ip": f"{n12}.1", "pref": 24, "remoteAs": wrong_as},
                                             {"ip": f"{n23}.3", "pref": 24, "remoteAs": as_org}])
        by["R3"]["bgp"] = _bgp_dict(as_org, [{"ip": f"{n23}.2", "pref": 24, "remoteAs": as_org}])

    def sess(t, host, ip):
        d = M.by_name(t, host)
        for n in (d.get("bgp") or {}).get("neighbors") or []:
            if n["ip"] == ip:
                return M.bgp_session_up(t, d, n)
        return None

    chk = [
        {"id": "r2-remote-as", "desc": f"R2 names R1 with remote-as {as_isp}",
         "test": lambda t: any(n["ip"] == f"{n12}.1" and int(n["remoteAs"]) == as_isp
                               for n in ((M.by_name(t, "R2").get("bgp") or {})
                                         .get("neighbors") or []))},
        {"id": "ebgp-up", "desc": "The R1-R2 eBGP session is established",
         "test": lambda t: sess(t, "R1", f"{n12}.2") is not None},
        {"id": "r2-learns-r1", "desc": f"R2 learns {r1_lo}/32 over BGP",
         "test": lambda t: M.route_via_protocol(t, M.by_name(t, "R2"), r1_lo, 32, "bgp")},
    ]

    return {
        "id": lab_id,
        "title": f"Generated — Wrong remote-as breaks eBGP (AS {as_isp})",
        "difficulty": "Troubleshooting",
        "blueprint": "ENARSI 3.2 — BGP neighbor state and remote-as mismatch",
        "minutes": 12,
        "brief": f"R1 and R2 refuse to establish eBGP. R2's show ip bgp summary lists R1 but "
                 f"the session never leaves Active. Find the mismatch and fix it without "
                 f"changing R1's configuration.",
        "topology": {"devices": devs, "preconfig": preconfig},
        "tasks": [
            "Check show ip bgp summary on both routers.",
            "Compare the AS number each side expects.",
            f"Set R2's neighbour {n12}.1 to remote-as {as_isp}, matching R1's real AS.",
            f"Confirm R2 installs {r1_lo}/32 over BGP.",
        ],
        "hint": "remote-as must name the AS the REMOTE router actually runs — R1 runs "
                f"AS {as_isp}, so R2 must say remote-as {as_isp}.",
        "solution": ["! R2", "conf t", "router bgp " + str(as_org),
                     # re-entering the neighbour replaces it, which is IOS-like:
                     # a second `neighbor x remote-as y` overwrites the first
                     f" neighbor {n12}.1 remote-as {as_isp}", " exit", "end",
                     "show ip bgp summary", "show ip route bgp"],
        "checks": chk,
        "generated": True,
    }


def _bgp_advertise(rng: random.Random, lab_id: str) -> dict:
    """Ch: advertise loopbacks with network statements so the far side installs them."""
    devs, v = _bgp_line(rng, True)
    as_org, as_isp = v["as_org"], v["as_isp"]
    n12, n23 = v["n12"], v["n23"]
    r1_lo, r2_lo, r3_lo = v["r1_lo"], v["r2_lo"], v["r3_lo"]

    def preconfig(devices):
        by = {d["hostname"]: d for d in devices}
        by["R1"]["bgp"] = _bgp_dict(as_isp, [{"ip": f"{n12}.2", "pref": 24, "remoteAs": as_org}])
        by["R2"]["bgp"] = _bgp_dict(as_org, [{"ip": f"{n12}.1", "pref": 24, "remoteAs": as_isp},
                                             {"ip": f"{n23}.3", "pref": 24, "remoteAs": as_org}])
        by["R3"]["bgp"] = _bgp_dict(as_org, [{"ip": f"{n23}.2", "pref": 24, "remoteAs": as_org}])

    chk = [
        {"id": "r1-session", "desc": "The R1-R2 eBGP session is up",
         "test": lambda t: bool(M.by_name(t, "R1").get("bgp")) and any(
             M.bgp_session_up(t, M.by_name(t, "R1"), n)
             for n in M.by_name(t, "R1")["bgp"]["neighbors"])},
        {"id": "r1-advertises", "desc": f"R1 advertises {r1_lo}/32 with a network statement",
         "test": lambda t: any(n["net"] == r1_lo for n in
                               (M.by_name(t, "R1").get("bgp") or {}).get("networks") or [])},
        {"id": "r3-learns", "desc": f"R3 learns {r1_lo}/32 over BGP",
         "test": lambda t: M.route_via_protocol(t, M.by_name(t, "R3"), r1_lo, 32, "bgp")},
        {"id": "r2-pass-through", "desc": f"R2 passes the prefix to its iBGP peer R3",
         "test": lambda t: any(r["net"] == r1_lo for r in M.bgp_routes(t, M.by_name(t, "R2")))},
    ]

    return {
        "id": lab_id,
        "title": f"Generated — Advertise prefixes with BGP network statements",
        "difficulty": "Intermediate",
        "blueprint": "ENARSI 3.2 — BGP network statement and prefix advertisement",
        "minutes": 18,
        "brief": f"All three sessions are already established, but no prefixes are being "
                 f"advertised — every neighbour table is empty. Advertise {r1_lo}/32 on R1 "
                 f"and confirm it reaches R3 two hops away.",
        "topology": {"devices": devs, "preconfig": preconfig},
        "tasks": [
            "Verify all sessions are Established with show ip bgp summary.",
            f"Advertise {r1_lo}/32 on R1 using a network statement.",
            "Watch the prefix arrive on R2 over eBGP.",
            f"On R2 set next-hop-self for its iBGP neighbour {n23}.3 so R3 can reach the "
            "prefix, then confirm R3 installs it.",
        ],
        "hint": "BGP only advertises a prefix that exists as an exact match in the routing "
                "table — a /32 loopback needs `network x.x.x.x mask 255.255.255.255`. "
                "By default iBGP also leaves NEXT_HOP untouched, so R3 cannot resolve "
                "R1's 10.x address: fix that with `neighbor x next-hop-self` on R2.",
        "solution": ["! R1", "conf t", f"router bgp {as_isp}",
                     f" network {r1_lo} mask 255.255.255.255", " exit", "end",
                     "show ip bgp",
                     "! R2", "conf t", f"router bgp {as_org}",
                     f" neighbor {n23}.3 next-hop-self", " exit", "end",
                     "show ip bgp", "show ip route bgp",
                     "! R3", "show ip route bgp"],
        "checks": chk,
        "generated": True,
    }


TEMPLATES = {
    "gen-static-routes": _static_routes,
    "gen-bgp-sessions": _bgp_sessions,
    "gen-bgp-remote-as": _bgp_remote_as,
    "gen-bgp-advertise": _bgp_advertise,
    "gen-ospf-single-area": _single_area,
    "gen-ospf-mtu": _mtu_fault,
    "gen-ospf-multiarea": _multiarea,
    "gen-ospf-nettype": _network_types,
    "gen-ospf-passive": _passive_interface,
    "gen-ospf-default-inject": _default_route,
    "gen-ospf-router-id": _router_id,
    "gen-ospf-cost": _cost_routing,
}


def generate(template_id: str = "gen-ospf-single-area",
             seed: int | None = None) -> dict:
    """Build a fresh random lab from a template."""
    if template_id not in TEMPLATES:
        raise KeyError(f"unknown lab template {template_id!r}")
    rng = random.Random(seed)
    lab = TEMPLATES[template_id](rng, template_id)
    lab["seed"] = seed
    lab["label"] = f"seed {seed}" if seed is not None else "random"
    return lab


# Each chapter owns a set of lab templates. A chapter offers a *choice* of lab
# (build / troubleshoot / multi-area) rather than a single fixed one.
# Each chapter owns a set of lab templates, filtered to what that chapter
# actually teaches. Every chapter offers several so a student can re-draw a
# different lab, the same way each chapter has its own question bank.
CHAPTER_LABS: dict[str, list[str]] = {
    "ch19": ["gen-ospf-single-area", "gen-ospf-multiarea",
             "gen-ospf-cost", "gen-ospf-default-inject"],
    "ch20": ["gen-ospf-single-area", "gen-ospf-multiarea", "gen-ospf-mtu",
             "gen-ospf-passive", "gen-ospf-router-id", "gen-ospf-default-inject"],
    "ch21": ["gen-ospf-nettype", "gen-ospf-mtu",
             "gen-ospf-passive", "gen-ospf-single-area"],
}

# Chapters whose protocol we worked out at import time, so the answer survives a
# restart without re-parsing the document.
CHAPTER_PROTOCOL: dict[str, str] = {}

# One-line descriptions shown under the lab name in the menu.
LAB_LABELS: dict[str, str] = {
    "gen-ospf-single-area": "Build single-area OSPF",
    "gen-ospf-mtu": "Troubleshoot a broken adjacency",
    "gen-ospf-multiarea": "Multi-area with an ABR",
    "gen-ospf-nettype": "Fix a network-type mismatch",
    "gen-ospf-passive": "Passive interfaces on loopbacks",
    "gen-ospf-default-inject": "Inject a default route",
    "gen-ospf-router-id": "Duplicate router-id",
    "gen-ospf-cost": "Steer traffic with OSPF cost",
    "gen-bgp-sessions": "Build eBGP and iBGP sessions",
    "gen-bgp-remote-as": "Fix a wrong remote-as",
    "gen-bgp-advertise": "Advertise prefixes with network",
    "gen-static-routes": "Reach a remote loopback with static routes",
}


# ------------------------------------------------------------------ protocols
# Which routing protocol a lab template drills. A chapter may only hand out
# labs whose protocol it actually teaches: drawing an OSPF adjacency exercise
# while the student is on a BGP chapter is the bug this table prevents.
TEMPLATE_PROTOCOL: dict[str, str] = {
    "gen-ospf-single-area": "ospf",
    "gen-ospf-mtu": "ospf",
    "gen-ospf-multiarea": "ospf",
    "gen-ospf-nettype": "ospf",
    "gen-ospf-passive": "ospf",
    "gen-ospf-default-inject": "ospf",
    "gen-ospf-router-id": "ospf",
    "gen-ospf-cost": "ospf",
    "gen-bgp-sessions": "bgp",
    "gen-bgp-remote-as": "bgp",
    "gen-bgp-advertise": "bgp",
    "gen-static-routes": "static",
}

# Heading/prose evidence for each protocol. These are *topic* words — things a
# chapter is about — not generic networking vocabulary, or every chapter would
# light up for every protocol.
PROTOCOL_WORDS: dict[str, list[str]] = {
    "bgp": [
        r"\bbgp\b", r"\bibgp\b", r"\bebgp\b", r"\bexternal bgp\b", r"\binternal bgp\b",
        r"autonomous system", r"\bas\s?number\b", r"\basn\b", r"\bas_path\b|\bas path\b",
        r"\bpeering\b", r"\bpeer group\b", r"\broute reflector\b", r"\bconfederation\b",
        r"\bnext[- ]hop[- ]self\b", r"\bprefix list\b", r"\bcommunities\b",
        r"\bmultihomed\b|\bmulti-homed\b", r"\brouter bgp\b",
    ],
    "static": [
        r"\bstatic route", r"\bip route\b", r"\bdefault route\b", r"\bfloating static\b",
        r"\badministrative distance\b", r"\bnext[- ]hop\b",
    ],
    "ospf": [
        r"\bospf\b", r"\bospfv2\b", r"\bospfv3\b", r"\blsa\b", r"\blsdb\b",
        r"\bspf\b", r"\barea 0\b", r"\barea\b", r"\bhello\b", r"\bdead interval\b",
        r"\bdr\b|\bbdr\b", r"\babr\b", r"\basbr\b", r"\brouter-id\b",
        r"\bpassive interface\b", r"\bnetwork type\b", r"\bpoint-to-point\b",
    ],
}

# Protocol families the generator can build today. A chapter teaching a protocol
# with no templates ships no generated labs rather than the wrong ones.
def detect_protocol(chapter: dict) -> str | None:
    """Work out which routing protocol a chapter is about, from headings + prose.

    Diagrams are ignored: an ASCII picture that happens to contain "area" or
    "AS 65000" is not evidence that the chapter teaches that protocol.
    """
    import re
    from .pdfimport import DIAGRAMISH, _walk

    nodes = [n for n in _walk(chapter.get("summary") or [])
             if not DIAGRAMISH.match(n.get("body") or "")]
    # Headings are stronger evidence than prose, so weight them accordingly.
    # The chapter *title* is deliberately not counted: someone who retitles a
    # chapter "BGP, revised" and then rewrites the body about OSPF still wants
    # OSPF labs, and the body is the better evidence of what the chapter now
    # teaches. The title is only consulted when the body says nothing at all.
    heading_text = " ".join(n.get("heading") or "" for n in nodes)
    prose_text = " ".join(n.get("body") or "" for n in nodes)

    def score(text_h, text_b):
        out = {}
        for proto, words in PROTOCOL_WORDS.items():
            out[proto] = (sum(len(re.findall(w, text_h, re.I)) * 3 for w in words)
                          + sum(len(re.findall(w, text_b, re.I)) for w in words))
        return out

    scores = score(heading_text, prose_text)
    if not scores or max(scores.values()) == 0:
        # nothing in the body: the title is the only clue left
        scores = score("", chapter.get("title") or "")
    if not scores:
        return None
    best = max(scores, key=lambda k: scores[k])
    return best if scores[best] > 0 else None


def templates_for_protocol(proto: str | None) -> list[str]:
    """Every template that drills `proto`, in menu order."""
    if proto is None:
        return []
    return [t for t, p in TEMPLATE_PROTOCOL.items() if p == proto]


def chapter_protocol(chapter_id: str) -> str | None:
    """Which routing protocol this chapter is about, if we can tell.

    Explicit registrations win; otherwise the importer's stored verdict, and
    finally the chapter's own title/prose.
    """
    if chapter_id in CHAPTER_PROTOCOL:
        return CHAPTER_PROTOCOL[chapter_id]
    declared = CHAPTER_LABS.get(chapter_id) or []
    protos = {TEMPLATE_PROTOCOL[t] for t in declared if t in TEMPLATE_PROTOCOL}
    if len(protos) == 1:
        return protos.pop()
    from . import chapters as _chapters
    ch = _chapters.by_id(chapter_id)
    return detect_protocol(ch) if ch else None


def lab_pool(chapter_id: str) -> list[str]:
    """The exact set of templates a chapter may draw from.

    Explicit pools are kept as curation (a chapter that only wants four of the
    eight OSPF drills); chapters with no explicit pool inherit every template
    of their own protocol. A chapter teaching a protocol we cannot generate
    labs for gets an empty pool — never a lab from a different protocol.
    """
    explicit = CHAPTER_LABS.get(chapter_id)
    if explicit:
        return list(explicit)
    return templates_for_protocol(chapter_protocol(chapter_id))


def labs_for_chapter(chapter_id: str) -> list[dict]:
    """The lab menu a chapter should display."""
    return [{"id": t, "label": LAB_LABELS.get(t, t)}
            for t in lab_pool(chapter_id)]


def generate_for_chapter(chapter_id: str, seed: int | None = None,
                         template: str | None = None,
                         avoid: str | None = None) -> dict:
    """Build a lab for a chapter.

    `template` names a specific lab (what the menu buttons do). With no template
    the draw is random from the chapter's own pool and will avoid repeating
    `avoid` — the lab the student just finished — so "another one" really is
    a different lab, the same way re-drawing a quiz gives fresh questions.
    """
    pool = lab_pool(chapter_id)
    if not pool:
        raise KeyError(f"chapter {chapter_id} offers no generated labs")
    if template is not None:
        if template not in pool:
            raise KeyError(f"{template!r} is not offered by chapter {chapter_id}")
        return generate(template, seed)
    import random as _r
    choices = [t for t in pool if t != avoid] or list(pool)
    return generate(_r.choice(choices), seed)
__KC_EOF_7f3a91__
write_file 'engine/chapters.py' <<'__KC_EOF_7f3a91__'
"""Chapter curriculum: brief -> deep dive -> quiz -> labs.

Structure follows the source book exactly, including sub-headings:

    chapter.summary[]      = the BRIEF layer (one card per top-level section)
    summary[].deep         = the DEEP layer (nested sub-headings, recursively)

Each node in either layer carries:
    heading  — the book's own heading text
    body     — plain-language explanation
    keys     — facts worth memorising
    detail   — finer points, rendered as bullets
    deep     — (optional) child nodes, same shape

A test walks every heading in the source outline and asserts a node exists, so
nothing can be dropped silently.
"""
from __future__ import annotations

CHAPTERS: list[dict] = []


def _node(heading, body, keys=None, detail=None, deep=None):
    n = {"heading": heading, "body": body, "keys": list(keys or []),
         "detail": list(detail or [])}
    if deep:
        n["deep"] = deep
    return n


# ============================================================== CHAPTER 19
CH19_SUMMARY = [
    _node(
        "Comparing Dynamic Routing Protocol Features",
        "Before OSPF makes sense as a protocol, you need the frame it sits in. Every dynamic "
        "routing protocol does the same four jobs, splits into the same two families (inside one "
        "company or between companies), and is compared using the same handful of features — "
        "algorithm, metric, classful or classless, and administrative distance. This section is "
        "that frame.",
        keys=["four routing-protocol functions", "IGP vs EGP", "distance vector vs link-state",
              "metric", "administrative distance"],
        detail=[
            "Four functions: learn routes, advertise routes, choose the best route, converge.",
            "IGPs run inside one autonomous system; EGPs run between them — BGP is the only EGP in use.",
            "OSPF is link-state, uses cost as its metric, is classless, and has AD 110.",
        ],
        deep=[
            _node(
                "Routing Protocol Functions",
                "A router does not forward a packet because a route exists — it forwards because the "
                "routing process put a route in the table. Every IP routing protocol performs the "
                "same four functions to make that happen. Learn them as one list; every question "
                "about 'why does a router need a routing protocol' is answered by this list.",
                keys=["learn", "advertise", "choose best by metric", "converge on change"],
                detail=[
                    "Learn routing information about IP subnets from neighbouring routers.",
                    "Advertise routing information about IP subnets to neighbouring routers.",
                    "If more than one route reaches a subnet, pick the best one by metric.",
                    "When the topology changes, advertise the failure and pick a new best route — "
                    "this is convergence.",
                ]),
            _node(
                "Interior and Exterior Routing Protocols",
                "Routing protocols split into two families by scope. An interior gateway protocol "
                "(IGP) is designed to run inside a single autonomous system (AS) — a network under "
                "one organisation's administrative control. An exterior gateway protocol (EGP) is "
                "designed to run between different autonomous systems. Today BGP is the only EGP "
                "in real use, so 'IGP versus BGP' is the practical version of this distinction.",
                keys=["IGP = inside one AS", "EGP = between ASes", "BGP is the only EGP in use",
                      "AS = one organisation's network under one admin control"],
                detail=[
                    "An AS can be given an AS number (ASN); IANA and the regional registries "
                    "(ARIN, RIPE, AFRINIC and so on) control who gets one.",
                    "'Gateway' survives in these names because routers used to be called gateways.",
                    "Typical design: OSPF or EIGRP inside each AS, BGP between the ASes.",
                ]),
            _node(
                "Comparing IGPs",
                "Once you are choosing an IGP, you are choosing between algorithm families. Three "
                "branches exist: distance vector (Bellman-Ford), advanced distance vector (the old "
                "'balanced hybrid' label), and link-state. Distance vector protocols were invented "
                "first and converged slowly with a real risk of routing loops; link-state protocols "
                "— OSPF and IS-IS — fixed those problems at the cost of more CPU, more memory and "
                "more design work.",
                keys=["distance vector = Bellman-Ford", "advanced distance vector = hybrid",
                      "link-state = OSPF, IS-IS", "link-state costs CPU/memory/planning"],
                detail=[
                    "RIP was the first popular IP distance vector protocol; IGRP came shortly after.",
                    "OSPF and IS-IS solved the slow-convergence and looping problems of distance vector.",
                    "Unless stated otherwise, OSPF in this book means OSPFv2 (IPv4).",
                ],
                deep=[
                    _node(
                        "IGP Routing Protocol Algorithms",
                        "The algorithm decides how a router turns what it learns from neighbours into "
                        "a routing table. Distance vector routers learn only what their neighbours "
                        "tell them ('routing by rumour'), so they can loop. Link-state routers each "
                        "build a complete map and compute their own answer, so they cannot loop on "
                        "that map.",
                        keys=["distance vector: learn from neighbours only",
                              "link-state: build a map, run SPF",
                              "advanced distance vector: EIGRP"],
                        detail=[
                            "Distance vector (Bellman-Ford): periodic full-table advertisements to "
                            "direct neighbours.",
                            "Advanced distance vector (hybrid): EIGRP — neighbour-centric behaviour "
                            "with much faster convergence.",
                            "Link-state: reliable flooding of LSAs so every router holds the same "
                            "database, then Dijkstra SPF per router.",
                        ]),
                    _node(
                        "Metrics",
                        "A metric is the number a protocol uses to compare two routes to the same "
                        "subnet — lower wins. The trap is that each protocol counts something "
                        "different, so 'best' can differ between protocols. RIP counts hops and "
                        "ignores speed, so it happily prefers a one-hop slow serial link over a "
                        "two-hop Gigabit path. OSPF counts the cumulative cost of outgoing "
                        "interfaces, so it prefers the link with the most bandwidth.",
                        keys=["lower metric wins", "RIP = hop count (ignores bandwidth)",
                              "OSPF = cumulative interface cost",
                              "EIGRP = composite (bandwidth + delay)"],
                        detail=[
                            "The classic comparison: a 1544 kbps serial link is one RIP hop but a "
                            "much worse path than two Gigabit links.",
                            "The `bandwidth` interface command does not change the actual link "
                            "speed — it changes what the routing protocol believes, which is what "
                            "the metric is computed from.",
                            "IGP metric comparison (Table 19-2): RIP hops, EIGRP composite, "
                            "OSPF cost.",
                        ]),
                    _node(
                        "Other IGP Comparisons",
                        "Beyond the algorithm and the metric, a few practical features separate the "
                        "IGPs. The two that get tested are classless-versus-classful and how the "
                        "protocol sends its updates. RIPv1 and IGRP are classful: they do not send "
                        "subnet masks, so they cannot carry VLSM. RIPv2, EIGRP, OSPF and IS-IS are "
                        "classless. The newer protocols also use IP multicast instead of broadcast.",
                        keys=["RIPv1 and IGRP are classful",
                              "RIPv2, EIGRP, OSPF, IS-IS are classless",
                              "classful cannot carry VLSM or manual summarisation",
                              "newer IGPs use multicast, not broadcast"],
                        detail=[
                            "Classless protocols include the mask in the message, enabling VLSM and "
                            "manual route summarisation.",
                            "Multicast destinations (224.0.0.5 and 224.0.0.6 for OSPF) are more "
                            "efficient than broadcast and disturb non-routing hosts less.",
                        ]),
                ]),
            _node(
                "Administrative Distance",
                "Administrative distance (AD) answers a question the metric cannot: when two "
                "*different* routing sources offer a route to the same subnet, which one wins? AD "
                "is a trust ranking from 0 to 255 where lower is more trusted. Within one protocol "
                "the metric decides; between protocols the AD decides first, and the metric only "
                "matters inside the winning protocol.",
                keys=["lower AD is more trusted", "connected 0", "static 1", "eBGP 20", "EIGRP 90",
                      "IGRP 100", "OSPF 110", "IS-IS 115", "RIP 120", "EIGRP external 170",
                      "iBGP 200", "DHCP default route 254", "255 = never used"],
                detail=[
                    "`show ip route` prints AD as the first number inside the brackets and the "
                    "metric as the second: [110/2] means AD 110, metric 2.",
                    "You can set a static route's AD: `ip route 10.1.3.0 255.255.255.0 10.1.130.253 "
                    "210` makes it a backup, used only when a routing protocol has no route.",
                    "Floating static routes work exactly this way: a static with a high AD sits "
                    "unused until the primary route disappears.",
                ]),
        ]),
    _node(
        "OSPF Concepts and Operation",
        "This is the heart of chapter 19: what OSPF actually does. Each router floods small "
        "descriptions of the network (LSAs) into a shared database (the LSDB), every router ends "
        "up with an identical map, and then each router independently runs Dijkstra's SPF "
        "algorithm over that map to work out its own best routes. Neighbours are the mechanism "
        "that makes flooding possible, so the section also covers how neighbours form, how "
        "databases are exchanged, and why Ethernet links elect a designated router.",
        keys=["LSAs -> LSDB -> SPF -> routing table", "neighbour states",
              "DR/BDR on Ethernet", "cost = sum of outgoing interface costs"],
        detail=[
            "Flooding makes the databases identical; SPF turns that database into routes.",
            "The metric for an OSPF route is the sum of the OSPF cost of every outgoing interface "
            "along the path.",
            "On Ethernet, neighbours reach FULL only with the DR and BDR; DROthers stay 2-WAY "
            "with each other.",
        ],
        deep=[
            _node(
                "OSPF Overview",
                "OSPF is a link-state IGP. Rather than neighbours telling each other whole routing "
                "tables, every router describes its own links, those descriptions are flooded "
                "everywhere, and each router calculates routes from the resulting map. That is why "
                "OSPF never 'routes by rumour' — a router only trusts its own calculation over a "
                "database it can verify is identical to everyone else's.",
                keys=["link-state IGP", "flood then calculate", "no hop-count limit"],
                detail=[
                    "Three phases: become neighbours, exchange and flood LSAs, run SPF to build "
                    "routes.",
                    "Because every router has the same LSDB, SPF is computed independently on each "
                    "router — which is what makes convergence predictable.",
                ]),
            _node(
                "Topology Information and LSAs",
                "A link-state protocol has to tell everyone almost everything. Each LSA is a small "
                "data structure describing one piece of topology — a router and its links, or a "
                "network segment and the routers attached to it. The link-state database (LSDB) is "
                "simply the collection of all the LSAs that router knows. Flooding is what makes "
                "every router's LSDB identical.",
                keys=["LSA = one piece of topology", "LSDB = all LSAs a router knows",
                      "flooding makes LSDBs identical", "LSA aging timer 30 minutes"],
                detail=[
                    "Routers ask 'do you already have this LSA?' before forwarding it, so LSAs do "
                    "not circulate forever.",
                    "An LSA is reflooded when the topology changes and again when its age timer "
                    "expires (default 30 minutes).",
                ]),
            _node(
                "Applying Dijkstra SPF Math to Find the Best Routes",
                "An identical LSDB still contains no routes — it contains a map. To turn the map "
                "into routes each router runs Dijkstra's shortest path first algorithm, rooted at "
                "itself. You do not need the maths, but you do need to predict the answer: OSPF's "
                "metric for a route is the sum of the interface costs of every outgoing interface "
                "along it, and the lowest total wins.",
                keys=["SPF = Dijkstra, rooted at this router",
                      "route metric = sum of outgoing interface costs", "lowest total wins"],
                detail=[
                    "Worked example (Table 19-6): three candidate paths cost 200, 100 and 125 — SPF "
                    "installs the 100 path.",
                    "Anyone with a diagram, the per-interface costs and a pencil can predict what "
                    "SPF will choose; that is the exam skill.",
                ]),
            _node(
                "Becoming OSPF Neighbors",
                "Before a router can exchange a database it has to find someone to exchange it "
                "with. Neighbours are discovered by sending Hello packets to the multicast address "
                "224.0.0.5 (all OSPF routers). Two routers that agree on the parameters in their "
                "Hellos form a neighbour relationship, and Hellos continue for as long as the "
                "relationship lasts — which is also how a failure is detected.",
                keys=["Hello to 224.0.0.5", "IP protocol 89", "neighbour discovery is dynamic",
                      "failed neighbour triggers reflood and SPF"],
                detail=[
                    "Neighbour relationships let OSPF notice a dead neighbour and recalculate.",
                    "New routers are discovered automatically — no reconfiguration of existing "
                    "routers is needed.",
                ],
                deep=[
                    _node(
                        "The Basics of OSPF Neighbors",
                        "Hellos are small periodic packets. On broadcast and point-to-point links "
                        "the hello interval is 10 seconds and the dead interval is 40 seconds — "
                        "dead is always four times hello. If four Hellos go missing the neighbour "
                        "is declared dead, the LSAs affected by that link are reflooded and SPF "
                        "runs again.",
                        keys=["hello 10s / dead 40s on broadcast and point-to-point",
                              "dead interval = 4 x hello", "224.0.0.5 = all OSPF routers",
                              "224.0.0.6 = all OSPF DRs"],
                        detail=[
                            "The Hello carries the router ID, area, hello/dead timers and the list "
                            "of neighbours already seen — mismatches prevent adjacency.",
                        ]),
                    _node(
                        "Meeting Neighbors and Learning Their Router ID",
                        "Neighbour formation is a sequence of states, not a single event. Two routers "
                        "first reach INIT (I hear you), then 2-WAY (you hear me hearing you). 2-WAY "
                        "is the important milestone: it means the router is available to exchange "
                        "its database. On Ethernet, whether you stay at 2-WAY or progress to FULL "
                        "depends on whether you are the DR or BDR.",
                        keys=["INIT: one-way hello seen", "2-WAY: both directions confirmed",
                              "2-WAY means ready to exchange databases",
                              "FULL = databases exchanged"],
                        detail=[
                            "Each router keeps a state variable per neighbour, which is what "
                            "`show ip ospf neighbor` displays.",
                            "Table 19-5: a 2-WAY neighbour is a neighbour; a FULL neighbour is an "
                            "adjacent neighbour. The two words are not interchangeable.",
                        ]),
                ]),
            _node(
                "Exchanging the LSDB Between Neighbors",
                "Once routers reach 2-WAY they are ready to swap databases. They do not dump the "
                "whole database at each other. They first send each other a summarised list of "
                "what they hold (Database Description packets), compare lists, and then request "
                "only the missing entries. When the last missing LSA has been received the "
                "neighbours are in the FULL state.",
                keys=["DD packets = LSA checklist", "then request only what is missing",
                      "FULL = databases synchronised"],
                detail=[
                    "Intermediate states are EXSTART, EXCHANGE and LOADING.",
                    "EXSTART failing usually means an MTU mismatch — the classic 'stuck in EXSTART' "
                    "symptom.",
                ],
                deep=[
                    _node(
                        "Fully Exchanging LSAs with Neighbors",
                        "The database exchange is a three-step conversation: send a list of LSA "
                        "headers, compare, request what you lack. This is why an OSPF adjacency "
                        "reaches FULL quickly on a healthy link but can sit in EXCHANGE for ever "
                        "when the two sides disagree on something structural like MTU.",
                        keys=["Database Description -> Link State Request -> Link State Update",
                              "FULL means the LSDBs match"],
                        detail=[
                            "ExStart: master/slave and initial sequence numbers are negotiated.",
                            "Exchange: the LSA heading lists are swapped.",
                            "Loading: missing LSAs are requested with LSR and delivered with LSU, "
                            "then both sides go FULL.",
                        ]),
                    _node(
                        "Maintaining Neighbors and the LSDB",
                        "Reaching FULL is not the end. Three small tasks keep the relationship "
                        "healthy: keep sending Hellos so the dead timer never expires, flood any "
                        "changed LSA immediately, and reflood unchanged LSAs when their age timer "
                        "expires.",
                        keys=["keep sending Hellos", "flood changed LSAs at once",
                              "reflood unchanged LSAs every 30 minutes"],
                        detail=[
                            "Silence for the dead interval means the neighbour is declared dead.",
                            "LSA ageing defaults to 30 minutes, which is separate from the Hello "
                            "and dead timers.",
                        ]),
                ]),
            _node(
                "Using Designated Routers on Ethernet Links",
                "On an Ethernet LAN, flooding between every pair of routers would be a mesh of "
                "adjacencies. OSPF avoids that by electing a designated router (DR) and a backup "
                "designated router (BDR) per broadcast segment. Everyone sends to the DR and BDR; "
                "the DR distributes to everyone. DR/BDR election is chapter 21's topic, but the "
                "concept starts here because it explains why not every neighbour is FULL.",
                keys=["DR and BDR elected per broadcast segment",
                      "DR sends one set of updates to all",
                      "DROthers stay 2-WAY with each other", "224.0.0.6 = all OSPF DRs"],
                detail=[
                    "The DR originates the network LSA for that segment.",
                    "Because DROthers never exchange databases directly, `show ip ospf neighbor` on "
                    "a DROther normally lists neighbours stuck at 2-WAY — that is healthy, not a "
                    "fault.",
                ],
                deep=[
                    _node(
                        "BDR",
                        "The backup designated router listens to everything the DR does and keeps a "
                        "complete picture, so that if the DR fails the BDR can take over without a "
                        "new election and without re-flooding the segment from scratch.",
                        keys=["BDR is fully adjacent with all routers on the segment",
                              "takes over if the DR fails"],
                        detail=[
                            "Every router on the segment is fully adjacent with both the DR and "
                            "the BDR.",
                        ]),
                    _node(
                        "Designated Router",
                        "The DR is the segment's hub. It collects LSAs from the routers on the link "
                        "and re-advertises them, and it originates the network LSA that represents "
                        "the segment itself. It is fully adjacent with every router on the link, "
                        "so the segment needs one adjacency per neighbour rather than the N-squared "
                        "mesh.",
                        keys=["DR = flooding hub for the segment",
                              "originates the network LSA",
                              "fully adjacent with every router on the segment"],
                        detail=[
                            "Routers send to 224.0.0.5 (all SPF routers) and 224.0.0.6 (all DRs).",
                            "Because only the DR generates the network LSA, the segment appears "
                            "exactly once in every LSDB.",
                        ]),
                    _node(
                        "Database Exchange Flows",
                        "Put together, the flow on an Ethernet segment is: Hellos discover "
                        "neighbours, a DR/BDR is elected, each router forms a full adjacency with "
                        "the DR and BDR, and only the DR re-advertises the segment's LSAs. Two "
                        "DROthers on the same link deliberately stop at 2-WAY.",
                        keys=["DROther <-> DR: FULL", "DROther <-> BDR: FULL",
                              "DROther <-> DROther: 2-WAY"],
                        detail=[
                            "This is why an Ethernet segment with five routers shows each router "
                            "with two FULL neighbours and the rest at 2-WAY.",
                        ]),
                ]),
            _node(
                "Calculating the Best Routes with SPF",
                "SPF computes every possible path from the router to a subnet, sums the outgoing "
                "interface costs on each path, and installs the lowest total. Two paths with the "
                "same total are both installed — equal-cost multipath. The exam skill is being "
                "able to add up the costs along each candidate path and predict the winner.",
                keys=["metric = sum of outgoing interface costs", "lowest total wins",
                      "equal totals = equal-cost multipath"],
                detail=[
                    "A path's cost depends on the direction of travel: only the interfaces the "
                    "packet leaves count.",
                    "Default cost is reference bandwidth divided by interface bandwidth: a 100 Mbps "
                    "reference, so anything 100 Mbps or faster has cost 1.",
                ]),
        ]),
    _node(
        "OSPF Areas and LSAs",
        "A single flat OSPF domain does not scale: every router holds every LSA and reruns SPF "
        "for every change. Areas fix that by splitting one large database into several smaller "
        "ones. SPF only processes detailed topology inside your own area; other areas are "
        "represented by brief summary LSAs. Three LSA types do almost all of this work: router "
        "LSAs, network LSAs and summary LSAs.",
        keys=["areas shrink the LSDB", "area 0 = backbone",
              "ABR joins an area to the backbone",
              "LSA type 1 router, type 2 network, type 3 summary"],
        detail=[
            "Splitting 1000 routers into 100 areas means each router runs SPF over about 10 "
            "routers instead of 1000.",
            "Every area must connect to the backbone (area 0) directly or through a virtual link.",
            "Routers still learn every subnet — summary LSAs carry subnet IDs and masks, just not "
            "detailed topology.",
        ],
        deep=[
            _node(
                "OSPF Areas",
                "An area is a set of routers and links that shares the same detailed LSDB and does "
                "not share that detail with other areas. Each link belongs to exactly one area. "
                "Area 0 is the backbone; every other area must attach to it through an area border "
                "router (ABR).",
                keys=["one link = one area", "area 0 is the backbone",
                      "ABR: interfaces in area 0 and at least one other area",
                      "backbone router: any router with an interface in area 0",
                      "internal router: all interfaces in one non-backbone area"],
                detail=[
                    "Table 19-7 gives the design vocabulary: ABR, backbone router, internal router "
                    "and area.",
                    "There is no fixed rule for when to use areas — it depends on SPF load, router "
                    "count and stability.",
                ]),
            _node(
                "How Areas Reduce SPF Calculation Time",
                "The mechanism is simple arithmetic. Instead of one LSDB describing the whole "
                "network, each area has an LSDB describing only its own routers and links. SPF then "
                "runs over a much smaller graph, so it completes faster and a flap in one area "
                "does not force a recalculation in every other area.",
                keys=["smaller LSDB = faster SPF",
                      "a flap is contained inside its area",
                      "other areas are summary entries, not topology"],
                detail=[
                    "An ABR keeps a separate LSDB per area, plus summary information for the rest.",
                    "Containing change is the real benefit as networks grow — stability, not just "
                    "raw CPU.",
                ]),
            _node(
                "(OSPFv2) Link-State Advertisements",
                "Three LSA types cover almost everything in a two-level design. Type 1 (router LSA) "
                "is generated by every router and describes its own interfaces and neighbours. Type "
                "2 (network LSA) is generated by the DR on a broadcast segment and represents that "
                "segment. Type 3 (summary LSA) is generated by an ABR and advertises a subnet from "
                "one area into another — a subnet ID and mask, not topology.",
                keys=["type 1 router LSA — one per router",
                      "type 2 network LSA — one per DR segment",
                      "type 3 summary LSA — one per subnet in another area, from the ABR"],
                detail=[
                    "Router LSAs build the intra-area topology; network LSAs complete it by "
                    "representing multi-access segments.",
                    "Summary LSAs are how a router in area 1 learns a subnet that lives in area 2 "
                    "without learning area 2's topology.",
                ],
                deep=[
                    _node(
                        "Router LSAs Build Most of the Intra-Area Topology",
                        "Every router in an area floods exactly one router LSA describing itself: "
                        "its router ID, its interfaces and, for each interface, which neighbours "
                        "sit on it. Collect all the router LSAs in an area and you have enough "
                        "information to draw most of that area's topology map.",
                        keys=["one router LSA per router per area",
                              "lists interfaces and their neighbours",
                              "enough to build most of the area's map"],
                        detail=[
                            "Router LSAs point at network LSAs where a broadcast segment exists, "
                            "which is how SPF stitches the two types together.",
                        ]),
                    _node(
                        "Network LSAs Complete the Intra-Area Topology",
                        "A router LSA can say 'R2 connects to this segment', but on a LAN the "
                        "segment itself needs representing, and the router LSA alone cannot say "
                        "which other routers share it. The DR generates a network LSA listing every "
                        "router on the segment, which completes the picture.",
                        keys=["generated by the DR of the segment",
                              "lists all routers on the segment",
                              "one per broadcast segment, not per router"],
                        detail=[
                            "A point-to-point link needs no network LSA — there is no DR and only "
                            "two routers.",
                            "The book's example: one LAN plus two Ethernet WANs produce three "
                            "network LSAs in area 0.",
                        ]),
                ]),
        ]),
    _node(
        "Chapter Review",
        "The book closes each chapter with a review step — the key topics list, the key terms, and "
        "the instruction to re-answer the 'Do I Know This Already?' questions. Treat this as the "
        "checklist for whether you actually own chapter 19: if you cannot explain each key topic "
        "from memory, you have not finished it.",
        keys=["review key topics", "review key terms", "re-answer the DIKTA questions"],
        detail=[
            "Chapter 19's key topics: the four routing protocol functions, IGP/EGP definitions, "
            "IGP types, the IGP metric table, the 2-WAY state facts, the neighbour state table, "
            "and how OSPF calculates a route's cost.",
        ]),
]


# ============================================================== CHAPTER 20
CH20_SUMMARY = [
    _node(
        "Implementing Single-Area OSPFv2",
        "Chapter 19 explained what OSPF does; chapter 20 is about making it do it. Configuration "
        "comes down to two things: start a process with `router ospf <process-id>`, then tell "
        "that process which interfaces belong to which area. Everything after that is "
        "verification — proving the adjacencies formed and the right routes appeared.",
        keys=["`router ospf process-id`", "`network net wildcard area area-id`",
              "process-id is locally significant (1-65535)",
              "verify with neighbour and route output"],
        detail=[
            "The process ID does not have to match between routers.",
            "A network command both enables OSPF on matching interfaces and assigns them to an "
            "area.",
        ],
        deep=[
            _node(
                "OSPF Single-Area Configuration",
                "Two commands enable OSPF on a router: `router ospf 1` enters OSPF configuration "
                "mode, and one or more `network` commands select which interfaces join which area. "
                "The process ID distinguishes OSPF processes on this router only — it is not a "
                "domain-wide number and neighbours do not need to agree on it.",
                keys=["`router ospf <1-65535>`", "one or more `network` commands",
                      "process ID is locally significant"],
                detail=[
                    "`network 10.1.13.0 0.0.0.255 area 0` enables OSPF on any interface whose IP "
                    "falls inside that range and puts it in area 0.",
                    "The book's sample network gives R1 two subinterfaces (ROAS), so a single "
                    "network statement can cover several subinterfaces at once.",
                ]),
            _node(
                "Wildcard Matching with the network Command",
                "The second parameter of the network command is a wildcard mask, not a subnet "
                "mask. A 0 bit means 'must match', a 1 bit means 'ignore'. That is why "
                "0.0.0.255 matches a /24 and 0.0.0.0 matches exactly one address. Getting this "
                "backwards is the single most common OSPF configuration error.",
                keys=["wildcard: 0 = must match, 1 = ignore", "0.0.0.0 matches one address",
                      "0.0.0.255 matches a /24", "255.255.255.255 matches everything"],
                detail=[
                    "Table 20-2 compares the results of five different network commands on the "
                    "same router — reading it is the fastest way to internalise wildcard logic.",
                    "OSPF uses the same wildcard logic as IOS ACLs.",
                    "A per-interface alternative exists (`ip ospf 1 area 0` under the interface) "
                    "which avoids wildcard maths entirely — see 'OSPF Interface Configuration "
                    "Example'.",
                ]),
            _node(
                "Verifying OSPF Operation",
                "Verification follows the order in which OSPF itself works: configuration exists, "
                "interfaces are enabled, neighbours form, LSAs flood, SPF runs, routes appear. "
                "Start with `show ip ospf neighbor` — if the neighbour list is wrong, nothing "
                "further down the chain can be right.",
                keys=["`show ip ospf neighbor` first", "`show ip ospf interface brief`",
                      "`show ip route ospf`", "`show ip protocols`"],
                detail=[
                    "Neighbour states decoded: FULL/ - means no DR/BDR (point-to-point), FULL/DR "
                    "means the neighbour is the DR, FULL/BDR means it is the backup, FULL/DROTHER "
                    "means neither, and 2WAY/DROTHER is the normal DROther-to-DROther state.",
                    "`show ip ospf interface brief` is the quickest way to see which interfaces "
                    "actually got OSPF and in which area.",
                ]),
            _node(
                "Verifying OSPF Configuration",
                "When adjacencies look wrong, prove what was actually configured. With enable "
                "access use `show running-config`; without it use `show ip protocols`, which "
                "rebuilds the OSPF settings — including the networks being advertised — from the "
                "running process.",
                keys=["`show running-config` with enable access",
                      "`show ip protocols` without enable access",
                      "`show ip ospf interface [brief]` shows per-interface area"],
                detail=[
                    "'Routing for Networks:' in `show ip protocols` closely mirrors the configured "
                    "network statements.",
                    "Exam simlets often restrict you to user mode, which is exactly why "
                    "`show ip protocols` matters.",
                ]),
            _node(
                "Configuring the OSPF Router ID",
                "Every OSPF router needs a unique 32-bit ID, written as a dotted quad. It is chosen "
                "once, when the process starts, by a fixed three-step rule — and uniqueness is one "
                "of the requirements for forming an adjacency, so duplicates break everything.",
                keys=["1. explicit `router-id` wins",
                      "2. else highest IP on an up loopback",
                      "3. else highest IP on any other up interface",
                      "first match wins — the search stops there"],
                detail=[
                    "The rule is applied at process start; a new router-id needs the OSPF process "
                    "restarted (or `clear ip ospf process`) to take effect.",
                    "`show ip ospf` prints the RID on its first line: `Routing Process \"ospf 1\" "
                    "with ID 1.1.1.1`.",
                ]),
        ]),
    _node(
        "Implementing Multiarea OSPF",
        "Multi-area OSPF needs exactly one extra idea beyond single-area: the area number at the "
        "end of each network statement. Put some interfaces in area 0 and others in a different "
        "area and that router becomes an area border router. The exam blueprint only mentions "
        "single-area, but the configuration difference is one number per command.",
        keys=["area number is the last parameter of the network command",
              "a router with interfaces in area 0 and another area is an ABR",
              "inter-area routes show as O IA"],
        detail=[
            "The book's example puts R1's G0/0.1 and G0/0.2 and the R2/R3 links in area 0, the "
            "R1-to-R2 and R1-to-R3 links in area 23, and the R4-facing links in area 4.",
            "An ABR must have at least one interface in area 0; that is a requirement, not a "
            "convention.",
        ],
        deep=[
            _node(
                "OSPF Interface Configuration Example",
                "The modern alternative to `network` commands is to enable OSPF on each interface "
                "directly with `ip ospf <process-id> area <area-id>`. This is unambiguous — the "
                "interface is either in the area you typed or it is not — and it removes all "
                "wildcard arithmetic. Migration usually removes the old network command first, "
                "which briefly drops the adjacencies, then adds the per-interface commands one at "
                "a time.",
                keys=["`ip ospf 1 area 0` under the interface", "no wildcard maths needed",
                      "removing the network command clears OSPF from all matched interfaces"],
                detail=[
                    "The book's migration log shows `%OSPF-5-ADJCHG ... from LOADING to FULL` as "
                    "each interface is re-enabled — proof the adjacency came back.",
                    "Both styles produce the same result; do not mix them by accident.",
                ]),
            _node(
                "Verifying OSPF Interface Configuration",
                "After a per-interface configuration the verification commands still work, but the "
                "output changes shape. `show ip protocols` no longer lists 'Routing for Networks:' "
                "entries (there are no network commands), and `show ip ospf interface` reports "
                "whether OSPF was attached via a network statement or an interface subcommand.",
                keys=["no 'Routing for Networks' block with interface config",
                      "`show ip ospf interface` shows how OSPF was attached",
                      "`show ip ospf interface brief` lists area per interface"],
                detail=[
                    "`show ip protocols` with interface config still shows the OSPF process, its "
                    "RID and its distance — just not the network list.",
                ]),
        ]),
    _node(
        "Additional OSPFv2 Features",
        "Three further features round out the chapter: passive interfaces (stop sending Hellos "
        "where nobody is listening, without removing the subnet from OSPF), default routes "
        "(inject a default into the domain from one edge router), and cost (the metric OSPF uses, "
        "and how to change it deliberately).",
        keys=["passive-interface", "default-information originate", "ip ospf cost",
              "auto-cost reference-bandwidth"],
        detail=[
            "These are the three knobs most OSPF troubleshooting questions revolve around.",
        ],
        deep=[
            _node(
                "OSPF Passive Interfaces",
                "Once OSPF is enabled on an interface the router keeps sending Hellos out of it "
                "looking for neighbours. On a link with no other routers — a loopback, or a LAN "
                "with only hosts — that is wasted effort and unnecessary overhead. A passive "
                "interface stops Hellos and adjacency attempts while keeping the interface's "
                "subnet in OSPF.",
                keys=["`passive-interface <intf>`",
                      "`passive-interface default` plus `no passive-interface <intf>`",
                      "subnet stays advertised", "Hellos stop"],
                detail=[
                    "Choosing the style is arithmetic: with 20 interfaces where 18 are passive, "
                    "`passive-interface default` plus two `no` statements is shorter.",
                    "Verification is awkward by design — `show ip ospf interface` is where you "
                    "confirm passive state.",
                ]),
            _node(
                "OSPF Default Routes",
                "Inside an enterprise, routers need specific routes for internal subnets and one "
                "default route for everything else. `default-information originate` on the edge "
                "router injects a default into OSPF, and every other router installs it as O*E2.",
                keys=["`default-information originate`",
                      "requires a local default route to exist",
                      "`always` injects even without one", "learners show the route as O*E2"],
                detail=[
                    "Design goal: specific routes inside, a single default out to the ISP.",
                    "`default-information originate always` advertises regardless of whether the "
                    "router's own default is working — useful, but it can black-hole traffic if "
                    "the ISP link is down.",
                ]),
            _node(
                "OSPF Metrics (Cost)",
                "OSPF compares paths by cost, and cost is computed per interface from its "
                "bandwidth: reference bandwidth divided by interface bandwidth, minimum 1. With "
                "the default 100 Mbps reference, every interface from Fast Ethernet upwards "
                "scores 1, so OSPF cannot tell a Fast Ethernet from a 100 Gigabit link. That is "
                "why engineers either set cost directly or raise the reference bandwidth.",
                keys=["cost = reference bandwidth / interface bandwidth",
                      "default reference 100 Mbps",
                      "anything at or above 100 Mbps defaults to cost 1",
                      "route cost = sum of outgoing interface costs"],
                detail=[
                    "Table 20-3: Serial 1544 kbps = 64, Ethernet 10 Mbps = 10, Fast Ethernet and "
                    "above = 1.",
                    "The interface `bandwidth` value is a label used by the metric — it does not "
                    "change actual link speed.",
                ],
                deep=[
                    _node(
                        "Setting the Cost Directly",
                        "`ip ospf cost <value>` on the interface overrides the computed value "
                        "entirely. This is the most explicit and predictable way to steer traffic: "
                        "set a high cost on a link you do not want used, and OSPF routes around it.",
                        keys=["`ip ospf cost <1-65535>` per interface",
                              "overrides the bandwidth calculation",
                              "higher cost = less preferred"],
                        detail=[
                            "Because the metric is the sum of outgoing interface costs, changing "
                            "one interface changes every route that leaves through it.",
                        ]),
                    _node(
                        "Setting the Cost Based on Interface and Reference Bandwidth",
                        "The alternative is to fix the formula rather than each interface: raise "
                        "`auto-cost reference-bandwidth` so that faster links finally score "
                        "differently. At the default 100 Mbps a Gigabit link and a 100 Gigabit link "
                        "both cost 1; at 10000 Mbps (10 Gbps) they separate properly.",
                        keys=["`auto-cost reference-bandwidth <mbps>` under `router ospf`",
                              "must match on every router or metrics disagree",
                              "raises the ceiling so fast links differ"],
                        detail=[
                            "A mismatch in reference bandwidth between routers produces "
                            "inconsistent metrics — a subtle fault to watch for.",
                            "Setting cost directly suits a few links; changing the reference "
                            "bandwidth suits a network that has outgrown 100 Mbps everywhere.",
                        ]),
                ]),
        ]),
    _node(
        "Chapter Review",
        "Chapter 20's review turns on configuration and verification: can you write the network "
        "commands from a diagram, read a neighbour table, explain how a RID is chosen, and "
        "predict which path OSPF will pick from a set of costs.",
        keys=["network commands and wildcards", "verification output",
              "RID selection order", "cost calculation"],
        detail=[
            "If you can do those four things on paper, the chapter's command references are just "
            "confirmation.",
        ]),
]


# ============================================================== CHAPTER 21
CH21_SUMMARY = [
    _node(
        "OSPF Network Types",
        "OSPF behaves differently on different kinds of link, and the switch that changes the "
        "behaviour is the per-interface OSPF network type. Two types matter for the CCNA: "
        "broadcast (the Ethernet default, which elects a DR and BDR) and point-to-point (serial "
        "and other two-device links, which elect nothing). Both discover neighbours dynamically; "
        "only broadcast uses a DR/BDR.",
        keys=["network type is per interface",
              "broadcast = Ethernet default, elects DR/BDR",
              "point-to-point = no DR/BDR", "both discover neighbours with Hellos"],
        detail=[
            "Table 21-2 is the whole comparison: broadcast discovers neighbours and uses DR/BDR; "
            "point-to-point discovers neighbours and does not.",
            "A mismatch of network types between two ends is a classic fault — see the last "
            "section of the chapter.",
        ],
        deep=[
            _node(
                "The OSPF Broadcast Network Type",
                "Broadcast is what OSPF assumes on every Ethernet interface. On a broadcast "
                "segment each router sends Hellos to 224.0.0.5, elects a DR and BDR for the "
                "segment, and forms a full adjacency with those two. Routers that end up as "
                "neither DR nor BDR are DROthers, and DROthers deliberately stop at 2-WAY with "
                "each other.",
                keys=["Ethernet default", "Hellos to 224.0.0.5",
                      "elect DR and BDR per segment", "DROther to DROther stays 2-WAY"],
                detail=[
                    "On an interface with no other OSPF routers (say a stub LAN) the local router "
                    "becomes DR simply because it is the only candidate.",
                    "`show ip ospf neighbor` lists `FULL/DR` or `FULL/BDR` for the two special "
                    "roles and `2WAY/DROTHER` between ordinary routers.",
                ],
                deep=[
                    _node(
                        "Verifying Operations with Network Type Broadcast",
                        "Verification centres on two commands. `show ip ospf interface` prints the "
                        "network type, the DR/BDR identity, the priority, the timers and — most "
                        "usefully — the neighbour count versus the adjacent neighbour count. "
                        "`show ip ospf neighbor` shows the per-neighbour state and role.",
                        keys=["`show ip ospf interface` shows type, DR/BDR, priority, timers",
                              "Neighbor Count versus Adjacent neighbor count",
                              "`show ip ospf neighbor` shows role per neighbour"],
                        detail=[
                            "On a DROther, 'Neighbor Count is 3, Adjacent neighbor count is 2' is "
                            "the signature of a healthy broadcast segment.",
                        ]),
                    _node(
                        "BDR",
                        "The backup designated router is fully adjacent with every router on the "
                        "segment and receives all the same updates as the DR, so it can take over "
                        "instantly if the DR fails. It exists so recovery does not require a new "
                        "election and a full re-flood.",
                        keys=["fully adjacent with every router on the segment",
                              "receives the same updates as the DR",
                              "takes over if the DR fails"],
                        detail=[
                            "Election order is highest priority, then highest router ID — the "
                            "same rule picks both DR and BDR.",
                        ]),
                    _node(
                        "DROther",
                        "A DROther is any router on the segment that is neither DR nor BDR. It "
                        "forms FULL adjacencies with the DR and the BDR but stays at 2-WAY with "
                        "other DROthers, because those pairs never need to exchange databases "
                        "directly.",
                        keys=["neither DR nor BDR", "FULL with DR and BDR only",
                              "2-WAY with other DROthers"],
                        detail=[
                            "Seeing 2WAY/DROTHER in `show ip ospf neighbor` on a multi-router "
                            "Ethernet segment is normal, not a fault. This is the most commonly "
                            "misdiagnosed OSPF output.",
                        ]),
                ]),
            _node(
                "Configuring to Influence the DR/BDR Election",
                "The DR is chosen by highest OSPF interface priority (0-255, default 1), with the "
                "highest router ID breaking ties. Priority 0 means 'never elect me'. The election "
                "is not preemptive: a router that comes up later with a higher priority does not "
                "take the DR role away from an existing DR — you have to force a new election.",
                keys=["highest `ip ospf priority` wins", "default priority 1",
                      "priority 0 = never DR or BDR", "tie broken by highest router ID",
                      "not preemptive"],
                detail=[
                    "`ip ospf priority 99` on an interface raises that router's chance of winning "
                    "on that segment.",
                    "Forcing a fresh election means clearing the OSPF process or bouncing the "
                    "segment, exactly as the book demonstrates by failing the LAN switch.",
                ]),
            _node(
                "The OSPF Point-to-Point Network Type",
                "Some links have exactly two devices and do not support data-link broadcasts — "
                "classic serial links running HDLC or PPP. On those, a DR/BDR adds a step for no "
                "benefit, so the point-to-point network type turns the election off entirely. "
                "`ip ospf network point-to-point` is the command; the neighbour then shows "
                "`FULL/ -` with no DR role.",
                keys=["`ip ospf network point-to-point`", "no DR/BDR elected",
                      "neighbour shows FULL/ -", "suits serial/HDLC/PPP links"],
                detail=[
                    "'FULL/ -' in `show ip ospf neighbor` means the link does not use DR/BDR — "
                    "the dash is not an error.",
                    "Only two devices exist on such a link, so full-mesh flooding is impossible "
                    "and there is nothing for a DR to optimise.",
                ]),
        ]),
    _node(
        "OSPF Neighbor Relationships",
        "Everything OSPF does depends on two routers becoming neighbours, and there is a fixed "
        "list of requirements both must satisfy. The chapter splits failures into two very "
        "different groups: problems that PREVENT the adjacency (the neighbour never appears), and "
        "problems that ALLOW the adjacency but prevent routes (the neighbour shows FULL, yet the "
        "routing table stays empty). Knowing which group a symptom belongs to is the diagnostic "
        "skill.",
        keys=["a fixed list of neighbour requirements",
              "prevent adjacency: area, RID, timers, shutdown",
              "allow adjacency but prevent routes: MTU, network type"],
        detail=[
            "Table 21-3 lists every requirement and whether a mistake prevents the adjacency or "
            "just the routes.",
            "Table 21-4 pairs each requirement with the show command that diagnoses it.",
        ],
        deep=[
            _node(
                "OSPF Neighbor Requirements",
                "Eight conditions must hold before two routers become adjacent: interfaces up/up, "
                "no ACL filtering OSPF, same subnet, matching authentication, matching hello/dead "
                "timers, unique router IDs, same area, and the OSPF process not shut down. Two "
                "more affect routes: matching MTU and matching network type.",
                keys=["interfaces up/up", "same subnet", "same area", "unique router IDs",
                      "matching hello/dead timers", "process not shut down",
                      "no ACL filtering", "matching authentication", "matching MTU",
                      "matching network type"],
                detail=[
                    "Diagnostic pairings from Table 21-4: timers -> `show ip ospf interface`; "
                    "area -> `show ip ospf interface brief`; router IDs -> `show ip ospf`; "
                    "shutdown -> `show ip ospf` and `show ip ospf interface`; authentication -> "
                    "`show ip ospf interface`.",
                    "MTU and network-type mismatches do NOT stop the neighbour appearing — they "
                    "stop routes appearing. That asymmetry is the whole point of the last section.",
                ]),
            _node(
                "Issues That Prevent Neighbor Adjacencies",
                "These faults keep the neighbour from ever reaching FULL. The three the book walks "
                "through — area mismatch, duplicate router ID and timer mismatch — plus shutting "
                "down the process share a signature: the neighbour does not appear (or sits in a "
                "pre-FULL state) and no routes are learned.",
                keys=["symptom: neighbour missing or not FULL",
                      "check area, RID, timers, process state in that order"],
                detail=[
                    "Area mismatch: `show ip ospf interface brief` lists area per interface — a "
                    "wrong number stands out immediately.",
                    "Duplicate RID: `show ip ospf` shows the RID on its first line; the log "
                    "carries `%OSPF-4-DUP_RTRID_NBR`.",
                    "Timer mismatch: `show ip ospf interface` prints Hello and Dead intervals per "
                    "interface.",
                ],
                deep=[
                    _node(
                        "Finding Area Mismatches",
                        "An area mismatch happens when one interface is configured into the wrong "
                        "area. The command is syntactically valid, so the router accepts it "
                        "happily — it is a design error, not a syntax error. The two sides then "
                        "send Hellos that disagree on the area and the adjacency never forms.",
                        keys=["valid syntax, wrong number", "neighbour never forms",
                              "`show ip ospf interface brief` shows the area per interface"],
                        detail=[
                            "In the book's example R2 has both interfaces in area 1 when they "
                            "should be area 0.",
                            "Fix by re-entering the network statement (or `ip ospf area`) with the "
                            "correct area.",
                        ]),
                    _node(
                        "Finding Duplicate OSPF Router IDs",
                        "Router IDs must be unique within the OSPF domain. Two routers claiming the "
                        "same RID cannot both be believed, so neither accepts the other's LSAs and "
                        "no adjacency forms. The log is explicit about it.",
                        keys=["RIDs must be unique", "`show ip ospf` first line shows the RID",
                              "log: %OSPF-4-DUP_RTRID_NBR",
                              "fix with `router-id` plus a process restart"],
                        detail=[
                            "Changing a router-id does not take effect until the OSPF process is "
                            "restarted (`clear ip ospf process`).",
                            "Duplicates are most common when a router template is cloned to a new "
                            "device and the loopback addressing is not updated.",
                        ]),
                    _node(
                        "Finding OSPF Hello and Dead Timer Mismatches",
                        "Hellos carry the hello and dead intervals, and both must match before an "
                        "adjacency forms. If one side says hello every 10 seconds and the other "
                        "every 5, they are not speaking the same language and the neighbour never "
                        "comes up.",
                        keys=["hello and dead must match", "dead = 4 x hello by default",
                              "10/40 broadcast and point-to-point, 30/120 NBMA and point-to-multipoint",
                              "check with `show ip ospf interface`"],
                        detail=[
                            "Change the hello interval and IOS adjusts the dead interval to four "
                            "times it unless you set the dead interval explicitly.",
                            "Timer mismatch is one of the few faults invisible in "
                            "`show ip ospf neighbor` because no neighbour ever appears.",
                        ]),
                    _node(
                        "Shutting Down the OSPF Process",
                        "`shutdown` under `router ospf` disables the whole process on that router. "
                        "Every adjacency drops, the routing table loses all OSPF routes, and both "
                        "`show ip ospf` and `show ip ospf database` come back nearly empty — which "
                        "is the giveaway.",
                        keys=["`shutdown` under `router ospf`", "all adjacencies drop",
                              "`show ip ospf` reports the process is shutdown",
                              "`show ip ospf database` shows headings and no LSAs"],
                        detail=[
                            "Sequence: `router ospf 1` -> `shutdown`, then confirm with "
                            "`show ip ospf neighbor` (empty) and `show ip ospf` (shutdown state).",
                            "Because the process is off, no LSAs are generated or received at "
                            "all — a much more complete failure than a per-interface fault.",
                        ]),
                ]),
            _node(
                "Issues That Allow Adjacencies but Prevent IP Routes",
                "The nastiest OSPF faults are the ones where everything looks fine. A mismatched "
                "MTU or a mismatched network type can leave the neighbour list showing FULL while "
                "the routing table stays empty. If `show ip ospf neighbor` is happy but "
                "`show ip route ospf` is not, look at these two.",
                keys=["symptom: FULL neighbour, no routes",
                      "suspects: MTU mismatch, network type mismatch"],
                detail=[
                    "MTU mismatch shows as a neighbour stuck in EXSTART/EXCHANGE and never FULL "
                    "unless `ip ospf mtu-ignore` is set; a network-type mismatch leaves FULL but "
                    "prevents routes.",
                    "Both are configuration mismatches between the two ends of one link.",
                ],
                deep=[
                    _node(
                        "Mismatched MTU Settings",
                        "The MTU is a per-interface setting for the largest packet that interface "
                        "will send. OSPF's database exchange assumes both sides agree on it; if "
                        "they do not, the exchange stalls around EXSTART/EXCHANGE and the "
                        "adjacency never reaches FULL.",
                        keys=["MTU is per interface", "mismatch stalls database exchange",
                              "`ip ospf mtu-ignore` works around it",
                              "check with `show ip ospf interface`"],
                        detail=[
                            "`show ip ospf interface` prints the MTU next to the other interface "
                            "parameters, which is where you compare the two ends.",
                            "Fixing the MTU to match the design is better than ignoring the check.",
                        ]),
                    _node(
                        "Mismatched OSPF Network Types",
                        "If one end of a link is broadcast and the other is point-to-point, the two "
                        "routers disagree about whether a DR exists. The neighbour can still list "
                        "as FULL, but the LSAs they generate do not fit together, so no routes are "
                        "installed. The log warns about it and the priority reads 0 on one side.",
                        keys=["one end broadcast, other point-to-point",
                              "neighbour shows FULL but no routes appear",
                              "log: %OSPF-4-NET_TYPE_MISMATCH",
                              "priority shows 0 on the point-to-point side"],
                        detail=[
                            "Fix by making both ends the same type — usually by removing the "
                            "`ip ospf network point-to-point` override on the link that should be "
                            "broadcast.",
                            "This is the fault the chapter-21 lab in this simulator reproduces.",
                        ]),
                ]),
        ]),
    _node(
        "Chapter Review",
        "Chapter 21's review is a diagnostic checklist: Table 21-3 (which requirement breaks the "
        "adjacency and which breaks only the routes), Table 21-4 (the command that finds each "
        "problem), and the symptom list for a network-type mismatch.",
        keys=["Table 21-3 requirements", "Table 21-4 diagnostic commands",
              "network-type mismatch symptoms", "DR/BDR election rules"],
        detail=[
            "If you can say which command proves each requirement, you can troubleshoot any "
            "neighbour problem the exam presents.",
        ]),
]


CHAPTERS = [
    {
        "id": "ch19", "number": 19, "title": "Understanding OSPF Concepts",
        "part": "Part VI — OSPF", "tab": "OSPF",
        "source": "CCNA 200-301 OCG Vol 1, Chapter 19",
        "exam_topics": [
            "3.2 Determine how a router makes a forwarding decision by default (AD, metric)",
            "3.4 Configure and verify single area OSPFv2 (adjacencies, point-to-point, DR/BDR, RID)",
        ],
        "summary": CH19_SUMMARY,
        "lab_ids": ["ospf-single-area"],
    },
    {
        "id": "ch20", "number": 20, "title": "Implementing OSPF",
        "part": "Part VI — OSPF", "tab": "OSPF",
        "source": "CCNA 200-301 OCG Vol 1, Chapter 20",
        "exam_topics": [
            "3.4 Configure and verify single area OSPFv2 "
            "(network command, RID, passive, default route)",
        ],
        "summary": CH20_SUMMARY,
        "lab_ids": ["lab-ospf-mtu", "lab-ospf-multiarea", "lab-ospf-default",
                    "lab-eigrp-ospf", "lab-bgp-ebgp"],
    },
    {
        "id": "ch21", "number": 21, "title": "OSPF Network Types and Neighbors",
        "part": "Part VI — OSPF", "tab": "OSPF",
        "source": "CCNA 200-301 OCG Vol 1, Chapter 21",
        "exam_topics": [
            "3.4.b OSPF network types (broadcast, point-to-point)",
            "3.4.c OSPF neighbor adjacency and DR/BDR election",
        ],
        "summary": CH21_SUMMARY,
        "lab_ids": ["lab-ospf-mtu"],
    },
]


# ------------------------------------------- chapters you wrote yourself
# Everything below comes from the small SQLite library (engine/library.py).
# It is merged in on demand rather than at import time, so a database problem
# can never stop the app from booting with its shipped chapters.
def library_chapters() -> list[dict]:
    from . import library

    try:
        return [library.payload_of(r) for r in library.list_chapters()]
    except Exception:                                    # noqa: BLE001
        return []


def all_chapters() -> list[dict]:
    """Shipped chapters first, then your own, grouped by topic."""
    return CHAPTERS + library_chapters()


# ----------------------------------------------------------------- helpers
def by_id(cid: str):
    found = next((c for c in CHAPTERS if c["id"] == cid), None)
    if found is not None:
        return found
    from . import library

    try:
        row = library.get_chapter(cid)
    except Exception:                                    # noqa: BLE001
        return None
    return library.payload_of(row) if row else None


def is_library_chapter(cid: str) -> bool:
    from . import library

    try:
        return library.get_chapter(cid) is not None
    except Exception:                                    # noqa: BLE001
        return False


def tabs() -> list[str]:
    seen = []
    for c in all_chapters():
        if c["tab"] not in seen:
            seen.append(c["tab"])
    return seen


def walk(node, depth=1):
    """Yield (depth, heading) for a section node and every nested child."""
    yield depth, node["heading"]
    for child in node.get("deep") or []:
        yield from walk(child, depth + 1)


def all_headings(chapter) -> list[tuple[int, str]]:
    """Every heading in a chapter, in book order, with its depth."""
    out = []
    for sec in chapter["summary"]:
        out.extend(walk(sec))
    return out
__KC_EOF_7f3a91__
write_file 'engine/questions.py' <<'__KC_EOF_7f3a91__'
"""
Question bank for the chapter curriculum.

Two sources, mixed per the user's choice:

  AUTHORED   hand-written questions keyed to the book's own sections
             (Ch 19 "Understanding OSPF Concepts", Ch 20 "Implementing OSPF").
  GENERATED  templates with randomised values, so the pool is unbounded —
             wildcard matching, administrative distance, OSPF cost, RID
             selection, hello/dead timers, subnet arithmetic.

Every question is a dict:
    {id, q, options:[str], answer:int, why:str, chapter:str, topic:str, kind:str}

`serve()` draws a fresh random set each attempt, avoiding repeats within a quiz.
"""
from __future__ import annotations

import random

# ---------------------------------------------------------------- authored
# Chapter 19 — Understanding OSPF Concepts
CH19: list[dict] = [
    {
        "q": "Which of the following routing protocols uses link-state logic?",
        "options": ["RIPv1", "RIPv2", "EIGRP", "OSPF"],
        "answer": 3,
        "why": "OSPF builds a topological database and runs Dijkstra's SPF algorithm. "
               "RIPv1/v2 use distance vector; EIGRP is an advanced distance vector protocol.",
        "topic": "Routing protocol algorithms",
    },
    {
        "q": "Which two routing protocols use a metric that is, by default, at least partially "
             "affected by link bandwidth? (Choose two.)",
        "options": ["RIPv1", "RIPv2", "EIGRP", "OSPF"],
        "answer": None,  # multi-select
        "answers": [2, 3],
        "why": "EIGRP's composite metric includes bandwidth and delay; OSPF's cost is derived "
               "from bandwidth (reference bandwidth / interface bandwidth). RIP uses hop count only.",
        "topic": "IP IGP metrics",
    },
    {
        "q": "Which interior routing protocols support VLSM? (Choose three.)",
        "options": ["RIPv1", "RIPv2", "EIGRP", "OSPF"],
        "answers": [1, 2, 3],
        "why": "Classless protocols send the mask in their updates and therefore support VLSM. "
               "RIPv1 and IGRP are classful and do not.",
        "topic": "Classless vs classful",
    },
    {
        "q": "Which OSPF neighbor state is expected when the exchange of topology information "
             "is complete between two neighbors?",
        "options": ["2-way", "Full", "Up/up", "Final"],
        "answer": 1,
        "why": "Full means the neighbors' link-state databases are synchronised. 2-way means "
               "Hello parameters matched but database exchange has not completed.",
        "topic": "Neighbour states",
    },
    {
        "q": "A company has 15 routers and 40 subnets in one OSPF area. Which is an advantage of "
             "a single-area design over a multiarea design?",
        "options": [
            "It reduces the processing overhead on most routers.",
            "Status changes to one link may not require SPF to run on all other routers.",
            "It allows for simpler planning and operations.",
            "It allows for route summarization, reducing the size of IP routing tables.",
        ],
        "answer": 2,
        "why": "Areas exist to reduce SPF work, contain change, and enable summarisation — those "
               "are multiarea benefits. Single-area's benefit is that it is simply easier to plan "
               "and operate. In a small network the SPF cost is negligible.",
        "topic": "OSPF areas",
    },
    {
        "q": "What is the default administrative distance of OSPF?",
        "options": ["90", "100", "110", "120"],
        "answer": 2,
        "why": "OSPF is 110. EIGRP internal is 90, IGRP is 100, RIP is 120.",
        "topic": "Administrative distance",
    },
    {
        "q": "Which two route types have an administrative distance lower than OSPF's 110? "
             "(Choose two.)",
        "options": ["eBGP", "iBGP", "EIGRP external", "Static"],
        "answers": [0, 3],
        "why": "eBGP is 20 and static is 1, both better than OSPF. iBGP is 200 and EIGRP "
               "external is 170, both worse.",
        "topic": "Administrative distance",
    },
    {
        "q": "A router has a static route and an OSPF-learned route for the same prefix, both "
             "with the same mask. Which route is installed in the routing table?",
        "options": [
            "The OSPF route, because dynamic routes are preferred.",
            "The static route, because AD 1 beats AD 110.",
            "Both, and they load-balance.",
            "Neither until the timers expire.",
        ],
        "answer": 1,
        "why": "When prefix length is equal, the lowest administrative distance wins. Static (1) "
               "beats OSPF (110). Equal-cost load balancing only happens between routes from the "
               "same protocol with identical metrics.",
        "topic": "Administrative distance",
    },
    {
        "q": "Which routing protocol is Cisco-proprietary in origin?",
        "options": ["OSPF", "IS-IS", "EIGRP", "RIPv2"],
        "answer": 2,
        "why": "Cisco created EIGRP, though it published it as an informational RFC in 2013 so "
               "other vendors can implement it.",
        "topic": "IGP comparison",
    },
    {
        "q": "Which two statements about interior and exterior routing protocols are true? "
             "(Choose two.)",
        "options": [
            "IGPs exchange routes within a single autonomous system.",
            "EGPs are used between autonomous systems.",
            "OSPF is an exterior gateway protocol.",
            "BGP is an interior gateway protocol.",
        ],
        "answers": [0, 1],
        "why": "IGPs (OSPF, EIGRP, RIP) operate inside one AS. EGPs — in practice BGP — operate "
               "between autonomous systems.",
        "topic": "IGP vs EGP",
    },
    {
        "q": "What are the four basic functions of a routing protocol?",
        "options": [
            "Encrypt, authenticate, compress, forward",
            "Learn routes, advertise routes, choose the best route, react to topology changes",
            "Discover neighbours, elect a DR, run SPF, summarise",
            "Assign addresses, resolve ARP, fragment packets, retransmit",
        ],
        "answer": 1,
        "why": "The book lists: learn routing information, advertise routing information, pick "
               "the best route by metric, and converge when the topology changes.",
        "topic": "Routing protocol functions",
    },
    {
        "q": "Which LSA type describes a router and is flooded within a single area?",
        "options": ["Type 1 (Router)", "Type 2 (Network)", "Type 3 (Summary)", "Type 5 (External)"],
        "answer": 0,
        "why": "Type 1 Router LSAs describe a router's RID, interfaces, addresses, masks and "
               "interface states. Every router generates one per area it belongs to.",
        "topic": "LSA types",
    },
    {
        "q": "Which LSA type is generated by a DR to describe a multi-access network?",
        "options": ["Type 1", "Type 2", "Type 3", "Type 4"],
        "answer": 1,
        "why": "Type 2 Network LSAs describe networks that have a DR, and list the DR and BDR "
               "interface addresses, the subnet ID and mask.",
        "topic": "LSA types",
    },
    {
        "q": "What does a Type 3 Summary LSA contain?",
        "options": [
            "The full topology of the neighbouring area",
            "A subnet ID and mask, plus the RID of the ABR that advertised it",
            "The external route and its forwarding address",
            "The DR and BDR addresses of the segment",
        ],
        "answer": 1,
        "why": "ABRs generate one Type 3 LSA per subnet that lives in a different area — just the "
               "subnet ID, mask and the advertising ABR's RID. Detail stays inside the area.",
        "topic": "LSA types",
    },
    {
        "q": "Two routers reach 2-way state. Which statement is true?",
        "options": [
            "They have exchanged complete topology databases.",
            "They have matched Hello parameters but have not necessarily completed database exchange.",
            "They are adjacent neighbours.",
            "They have both become the DR.",
        ],
        "answer": 1,
        "why": "2-way means Hello parameters match and the relationship is stable, but the pair is "
               "not necessarily fully adjacent. Adjacency means reaching Full.",
        "topic": "Neighbour states",
    },
    {
        "q": "On a broadcast multi-access segment, which pair of routers becomes fully adjacent?",
        "options": [
            "Every router with every other router",
            "The DR and BDR with every other router",
            "Only the DR with the BDR",
            "Only the two highest RIDs",
        ],
        "answer": 1,
        "why": "Non-DR routers form Full adjacencies with the DR and BDR and stay in 2-way with "
               "each other. This is what keeps n(n-1)/2 adjacencies from exploding.",
        "topic": "DR/BDR election",
    },
    {
        "q": "How is the OSPF cost of a route calculated?",
        "options": [
            "The lowest interface cost along the path",
            "The sum of the outgoing interface costs along the path",
            "The sum of all interface costs, incoming and outgoing",
            "The highest interface cost along the path",
        ],
        "answer": 1,
        "why": "OSPF adds the cost of every outgoing interface in the route. Incoming interface "
               "cost is not counted.",
        "topic": "OSPF cost",
    },
    {
        "q": "By default, what is the OSPF cost of a 100 Mbps interface on a Cisco router?",
        "options": ["1", "10", "100", "1000"],
        "answer": 0,
        "why": "Cost = reference bandwidth (100 Mbps by default) / interface bandwidth. "
               "100/100 = 1. Gigabit also computes to 1, which is why the reference bandwidth is "
               "often raised.",
        "topic": "OSPF cost",
    },
    {
        "q": "Why does OSPF on a broadcast segment elect a DR and BDR?",
        "options": [
            "To encrypt Hellos",
            "To reduce the number of adjacencies and LSAs flooded on the segment",
            "To elect the router with the best metric",
            "To distribute routes between areas",
        ],
        "answer": 1,
        "why": "Without a DR every router would pair with every other (n(n-1)/2 adjacencies). "
               "Sending updates only to the DR/BDR keeps flooding manageable.",
        "topic": "DR/BDR election",
    },
    {
        "q": "Which rule must an OSPF area design obey?",
        "options": [
            "Each router belongs to exactly one area",
            "All interfaces on the same subnet must be in the same area",
            "Every area must have at least three routers",
            "Area 0 may be omitted if one area is large",
        ],
        "answer": 1,
        "why": "Two interfaces in the same subnet assigned to different areas will never form a "
               "FULL adjacency. That is one of the most common real-world OSPF faults.",
        "topic": "OSPF areas",
    },
    {
        "q": "What is an Area Border Router (ABR)?",
        "options": [
            "A router that connects OSPF to another routing protocol",
            "A router with interfaces in the backbone area and in at least one non-backbone area",
            "A router that only floods Type 1 LSAs",
            "A router that originates the default route",
        ],
        "answer": 1,
        "why": "An ABR sits on the edge of an area: at least one interface in area 0 and at least "
               "one in another area. It generates Type 3 LSAs between them. A router that "
               "redistributes between protocols is an ASBR instead.",
        "topic": "OSPF areas",
    },
    {
        "q": "Why does OSPF use multicast rather than broadcast for Hello packets?",
        "options": [
            "Multicast is routable; broadcast is not",
            "Devices on the segment that do not run OSPF are not interrupted by the traffic",
            "Multicast encrypts the payload",
            "Broadcast requires a DR",
        ],
        "answer": 1,
        "why": "Multicast makes the protocol more efficient and avoids disturbing hosts that are "
               "not part of the OSPF routing domain.",
        "topic": "IGP comparison",
    },
    {
        "q": "What does the second number inside the brackets of a `show ip route` entry represent?",
        "options": ["Administrative distance", "Metric", "Hop count", "Interface index"],
        "answer": 1,
        "why": "The format is [administrative distance/metric]. For OSPF a typical entry reads "
               "[110/2], meaning AD 110 and cost 2.",
        "topic": "Administrative distance",
    },
    {
        "q": "What is the default administrative distance of a connected route?",
        "options": ["0", "1", "20", "255"],
        "answer": 0,
        "why": "Connected is 0 — it can never be overridden. Static is 1 and 255 means the route "
               "is never used.",
        "topic": "Administrative distance",
    },
    {
        "q": "Which two of these routing protocols are classless? (Choose two.)",
        "options": ["RIPv1", "RIPv2", "OSPF", "IGRP"],
        "answers": [1, 2],
        "why": "RIPv2, EIGRP and OSPF are classless. RIPv1 and IGRP are classful: they do not "
               "send masks and do not support VLSM.",
        "topic": "Classless vs classful",
    },
    {
        "q": "A router's LSDB contains LSAs but the router still needs to compute routes. Why?",
        "options": [
            "LSAs are encrypted until SPF runs",
            "LSAs describe topology, not ready-made routes — SPF must build the shortest-path tree",
            "The LSDB only holds neighbours, not links",
            "Routes are copied directly from the LSDB",
        ],
        "answer": 1,
        "why": "Individual LSAs are piece-of-a-jigsaw information. Each router runs SPF to find "
               "the shortest path from itself to every subnet, then installs those routes.",
        "topic": "SPF",
    },
    {
        "q": "Which two link-state terms are accurate? (Choose two.)",
        "options": [
            "A neighbour is any router on the link that reaches 2-way.",
            "An adjacent neighbour is one that reaches Full.",
            "All neighbours are adjacent.",
            "Adjacency means 2-way.",
        ],
        "answers": [0, 1],
        "why": "All routers on the link reaching 2-way are neighbours. Only the subset that "
               "reaches Full are adjacent neighbours — the book's phrasing is that adjacency and "
               "Full are synonyms.",
        "topic": "Neighbour states",
    },
    {
        "q": "Which metric does RIP use by default?",
        "options": ["Bandwidth", "Delay", "Hop count", "Cost based on 100 Mbps"],
        "answer": 2,
        "why": "RIP counts hops, maximum 15. That is why it cannot tell a 10 Mbps link from a "
               "10 Gbps one.",
        "topic": "IP IGP metrics",
    },
]

# Chapter 20 — Implementing OSPF
CH20: list[dict] = [
    {
        "q": "What does the OSPF process ID in `router ospf 1` actually do?",
        "options": [
            "It must match the neighbour's process ID or no adjacency forms",
            "It is locally significant, distinguishing processes on the same router",
            "It sets the autonomous system number",
            "It must equal the area number",
        ],
        "answer": 1,
        "why": "The process ID is locally significant. Two neighbours can run process 1 and "
               "process 51 and still become fully adjacent.",
        "topic": "OSPF configuration",
    },
    {
        "q": "In the OSPF `network 10.1.13.0 0.0.0.255 area 0` command, what does the second "
             "address do?",
        "options": [
            "It is the subnet mask",
            "It is a wildcard mask telling IOS which octets to compare",
            "It is the next-hop address",
            "It is the area range",
        ],
        "answer": 1,
        "why": "OSPF uses a wildcard mask, not a subnet mask. A 0 octet means 'compare this "
               "octet', a 255 octet means 'ignore this octet'.",
        "topic": "network command",
    },
    {
        "q": "With `network 10.1.0.0 0.0.255.255 area 0`, which interfaces are matched?",
        "options": [
            "Only 10.1.0.0/16 exactly",
            "Every interface whose address begins with 10.1",
            "Every interface whose address begins with 10",
            "No interfaces — the wildcard is invalid",
        ],
        "answer": 1,
        "why": "0.0.255.255 compares the first two octets and ignores the last two, so any address "
               "starting 10.1 matches.",
        "topic": "network command",
    },
    {
        "q": "With `network 0.0.0.0 255.255.255.255 area 0`, what happens?",
        "options": [
            "The command is rejected",
            "It matches all interfaces on the router",
            "It matches only the first interface",
            "It creates a default route",
        ],
        "answer": 1,
        "why": "Wildcard 255.255.255.255 compares nothing, so every interface matches. It is the "
               "'enable OSPF everywhere' shortcut.",
        "topic": "network command",
    },
    {
        "q": "What does `network 10.1.13.1 0.0.0.0 area 0` match?",
        "options": [
            "The whole 10.1.13.0/24 subnet",
            "Every interface in 10.0.0.0/8",
            "Exactly the interface holding 10.1.13.1",
            "Nothing, because a 0.0.0.0 wildcard is illegal",
        ],
        "answer": 2,
        "why": "Wildcard 0.0.0.0 compares all four octets, so only that single address matches. "
               "It is a common way to enable OSPF on one interface without affecting others.",
        "topic": "network command",
    },
    {
        "q": "You type `network 1.2.3.4 0.0.255.255 area 0`. What appears in the running config?",
        "options": [
            "network 1.2.3.4 0.0.255.255 area 0",
            "network 1.2.0.0 0.0.255.255 area 0",
            "network 1.0.0.0 0.0.255.255 area 0",
            "The command is rejected",
        ],
        "answer": 1,
        "why": "By convention, any octet the wildcard ignores should be 0. IOS accepts the "
               "command but rewrites the ignored octet to 0 in the configuration.",
        "topic": "network command",
    },
    {
        "q": "Which command must be configured before the OSPF interface command "
             "`ip ospf 1 area 0` will work on Cisco IOS?",
        "options": [
            "router ospf 1",
            "ip routing",
            "no shutdown on the process",
            "None — interface-level configuration creates the process implicitly",
        ],
        "answer": 0,
        "why": "`ip ospf 1 area 0` under an interface requires a matching `router ospf 1` process "
               "to already exist. The interface command does not create it.",
        "topic": "OSPF configuration",
    },
    {
        "q": "Which command verifies that two neighbours reached a stable adjacency?",
        "options": [
            "show ip ospf database",
            "show ip ospf neighbour",
            "show ip route ospf",
            "show ip protocols",
        ],
        "answer": 1,
        "why": "`show ip ospf neighbor` shows each neighbour's ID, state (2WAY, FULL/DR, FULL/BDR) "
               "and dead timer. It is the first command to reach for in a troubleshooting workflow.",
        "topic": "OSPF verification",
    },
    {
        "q": "In `show ip ospf neighbor` output, you see state `FULL/DR`. What does this tell you?",
        "options": [
            "The neighbour is the DR and you are fully adjacent to it",
            "You are the DR",
            "The adjacency failed",
            "The neighbour is a backup designated router",
        ],
        "answer": 0,
        "why": "The format is state/role-of-that-neighbour. FULL/DR means the listed neighbour is "
               "the DR and the adjacency is complete. A hyphen in place of letters means no DR "
               "was elected, normal on point-to-point links.",
        "topic": "OSPF verification",
    },
    {
        "q": "Which order does a Cisco router use to choose its OSPF router ID?",
        "options": [
            "Highest loopback IP → configured router-id → highest interface IP",
            "Configured router-id → highest loopback IP → highest non-loopback interface IP",
            "Highest interface IP → configured router-id → lowest loopback",
            "MAC address → configured router-id → highest IP",
        ],
        "answer": 1,
        "why": "The router stops at the first of: the `router-id` subcommand, then the highest IP "
               "on an up loopback, then the highest IP on any other up interface.",
        "topic": "Router ID",
    },
    {
        "q": "A router has `router-id 1.1.1.1` configured and a Loopback0 of 9.9.9.9. "
             "Which becomes the RID?",
        "options": ["9.9.9.9", "1.1.1.1", "The highest physical interface IP", "The lower of the two"],
        "answer": 1,
        "why": "An explicitly configured router-id always wins over any interface address, "
               "loopback or otherwise.",
        "topic": "Router ID",
    },
    {
        "q": "You change the OSPF router ID on a live router. When does the change take effect?",
        "options": [
            "Immediately",
            "After the next Hello interval",
            "Only after the OSPF process is restarted",
            "Never without a reload",
        ],
        "answer": 2,
        "why": "The RID is chosen when OSPF initialises. Change it and you must clear the process "
               "(`clear ip ospf process`) or reload.",
        "topic": "Router ID",
    },
    {
        "q": "What does making an interface passive do for OSPF?",
        "options": [
            "Stops advertising the connected subnet",
            "Continues advertising the subnet but stops sending and processing Hellos",
            "Removes OSPF from the interface entirely",
            "Sets the interface cost to infinity",
        ],
        "answer": 1,
        "why": "Passive keeps the subnet in the LSDB — that is the point. It just stops Hello "
               "exchange, so no adjacency can form over that interface.",
        "topic": "Passive interfaces",
    },
    {
        "q": "Which command makes every interface passive except the two WAN links?",
        "options": [
            "passive-interface default, then no passive-interface on the WAN links",
            "passive-interface all, then passive-interface none",
            "ip ospf passive on each LAN",
            "no passive-interface default",
        ],
        "answer": 0,
        "why": "Flip the default with `passive-interface default`, then exempt the interfaces you "
               "actually want adjacencies on. Fewer commands when most interfaces are passive.",
        "topic": "Passive interfaces",
    },
    {
        "q": "Which command shows whether an interface is passive without needing enable mode?",
        "options": [
            "show ip ospf interface",
            "show running-config",
            "show ip route",
            "debug ip ospf adj",
        ],
        "answer": 0,
        "why": "`show ip ospf interface` states that an interface is passive, and "
               "`show ip ospf interface brief` lists every OSPF-enabled interface including "
               "passive ones. (show running-config also works but needs privilege 15.)",
        "topic": "Passive interfaces",
    },
    {
        "q": "Which two parameters must match for two OSPF routers to become neighbours? "
             "(Choose two.)",
        "options": [
            "Process ID",
            "Area ID",
            "Hello and dead intervals",
            "Router priority",
        ],
        "answers": [1, 2],
        "why": "Area ID, Hello/dead timers, authentication and MTU must agree. Process ID is "
               "locally significant and router priority only affects DR election.",
        "topic": "Adjacency requirements",
    },
    {
        "q": "R1 is in area 1 and R2 is in area 2 on a shared link. What is the adjacency state?",
        "options": ["FULL", "2WAY", "INIT", "DOWN — no adjacency forms"],
        "answer": 3,
        "why": "Area mismatch is fatal: the routers will not form an adjacency at all. This is "
               "the classic 'both sides configured but nothing comes up' fault.",
        "topic": "Adjacency requirements",
    },
    {
        "q": "What is the default OSPF Hello interval on a GigabitEthernet broadcast interface?",
        "options": ["5 seconds", "10 seconds", "30 seconds", "40 seconds"],
        "answer": 1,
        "why": "Broadcast and point-to-point links use a 10 second Hello and a 40 second dead "
               "interval. NBMA and point-to-multipoint use 30/120.",
        "topic": "Hello and dead timers",
    },
    {
        "q": "What is the default OSPF dead interval on a broadcast interface?",
        "options": ["10 seconds", "30 seconds", "40 seconds", "120 seconds"],
        "answer": 2,
        "why": "Dead is four times Hello by default: 10×4 = 40 seconds on broadcast links.",
        "topic": "Hello and dead timers",
    },
    {
        "q": "Two routers are cabled directly but sit at INIT. What is the most likely cause?",
        "options": [
            "One router is not receiving the other's Hello",
            "The area IDs differ in a way that prevents matching",
            "MTU mismatch",
            "Duplicate router IDs",
        ],
        "answer": 0,
        "why": "INIT means 'I heard you, but you have not heard me'. So the flow is one-way — a "
               "filter, a passive interface on one side, or a multicast problem.",
        "topic": "Adjacency requirements",
    },
    {
        "q": "Which command lists the LSAs a router has received, by type?",
        "options": [
            "show ip ospf neighbor",
            "show ip ospf database",
            "show ip route ospf",
            "show ip protocols",
        ],
        "answer": 1,
        "why": "`show ip ospf database` prints every LSA grouped by type — router, network, "
               "summary, external — which is how you confirm what is actually being flooded.",
        "topic": "OSPF verification",
    },
    {
        "q": "What does `show ip ospf interface brief` show that `show ip interfaces brief` does not?",
        "options": [
            "The interface MAC addresses",
            "Only interfaces where OSPF is enabled, with area and neighbour counts",
            "The routing table entries",
            "Interface error counters",
        ],
        "answer": 1,
        "why": "It is filtered to OSPF-enabled interfaces and adds Area, Cost, State and the "
               "Nbrs F/C counts, so you can see at a glance which links are actually running OSPF.",
        "topic": "OSPF verification",
    },
    {
        "q": "Which command originates a default route into OSPF from a router that already has "
             "a static default?",
        "options": [
            "default-information originate",
            "redistribute static",
            "ip route 0.0.0.0 0.0.0.0 ospf",
            "network 0.0.0.0 0.0.0.0 area 0",
        ],
        "answer": 0,
        "why": "Inside the OSPF process, `default-information originate` injects 0.0.0.0/0. Add "
               "the `always` keyword if you want it advertised even without a local default.",
        "topic": "OSPF default route",
    },
    {
        "q": "What does the `always` keyword add to `default-information originate`?",
        "options": [
            "It makes the default metric 0",
            "It advertises the default even if the router has no default route installed",
            "It forces the default into area 0 only",
            "It removes the default on reload",
        ],
        "answer": 1,
        "why": "Without `always`, OSPF only originates 0.0.0.0/0 if the router already has a "
               "default route. With it, the LSA is generated unconditionally — useful but "
               "dangerous if you have no real path out.",
        "topic": "OSPF default route",
    },
    {
        "q": "Which command displays the OSPF process ID, RID and reference bandwidth?",
        "options": [
            "show ip ospf",
            "show ip ospf neighbor",
            "show ip ospf interface",
            "show ip protocols",
        ],
        "answer": 0,
        "why": "`show ip ospf` prints 'Routing Process \"ospf 1\" with ID 1.1.1.1' plus the "
               "reference bandwidth, SPF timers and area information.",
        "topic": "OSPF verification",
    },
    {
        "q": "How many areas does a single-area OSPFv2 design use, and which one?",
        "options": [
            "Any one area, chosen by the engineer",
            "Area 0, the backbone",
            "Area 1, the default",
            "Areas 0 and 1",
        ],
        "answer": 0,
        "why": "A single-area design puts everything in one area. It does not have to be area 0 — "
               "though by convention and for future growth area 0 is normal.",
        "topic": "OSPF areas",
    },
    {
        "q": "Which two show commands confirm OSPF learned a specific prefix? (Choose two.)",
        "options": [
            "show ip route ospf",
            "show ip ospf neighbor",
            "show ip route <prefix>",
            "show ip interface brief",
        ],
        "answers": [0, 2],
        "why": "`show ip route ospf` filters the table to OSPF routes; `show ip route <prefix>` "
               "shows the longest match for that address including who advertised it.",
        "topic": "OSPF verification",
    },
    {
        "q": "A router shows `%OSPF-5-ADJCHG ... from LOADING to FULL`. What just happened?",
        "options": [
            "The adjacency failed",
            "The routers finished exchanging databases and are now fully adjacent",
            "The area was deleted",
            "The interface was made passive",
        ],
        "answer": 1,
        "why": "That syslog message is the good news: database exchange (Exchange/ Loading) "
               "completed and the neighbours reached Full.",
        "topic": "Neighbour states",
    },
]



# Chapter 21 — OSPF Network Types and Neighbors
CH21: list[dict] = [
    {
        "q": "Which two network types are on the CCNA OSPF blueprint? (Choose two.)",
        "options": ["broadcast", "point-to-point", "non-broadcast (NBMA)", "point-to-multipoint"],
        "answers": [0, 1],
        "why": "Only broadcast and point-to-point appear in the exam topics. NBMA and "
               "point-to-multipoint exist on IOS but are outside the CCNA scope.",
        "topic": "Network types",
    },
    {
        "q": "Which network type uses a DR/BDR election?",
        "options": ["point-to-point", "broadcast", "loopback", "point-to-multipoint"],
        "answer": 1,
        "why": "Broadcast is the multi-access type, so it elects a DR and BDR. Point-to-point has "
               "exactly two routers and needs no election, which is why its state shows FULL/ -.",
        "topic": "Network types",
    },
    {
        "q": "Both network types on the blueprint do which of the following?",
        "options": [
            "Elect a DR and BDR",
            "Dynamically discover neighbours via Hello packets",
            "Require a manually configured neighbour statement",
            "Use a 30-second Hello interval",
        ],
        "answer": 1,
        "why": "Broadcast and point-to-point both discover neighbours dynamically. Only NBMA "
               "requires static neighbour statements, and that is off-blueprint.",
        "topic": "Network types",
    },
    {
        "q": "On a broadcast segment with four routers all at default settings, which router "
             "becomes the DR?",
        "options": [
            "The one with the lowest RID",
            "The one with the highest RID",
            "The first one to boot",
            "The one with the highest interface IP address",
        ],
        "answer": 1,
        "why": "All priorities default to 1, so the tie is broken by the highest OSPF router ID. "
               "With RIDs 1.1.1.1-4.4.4.4, R4 wins the DR and R3 the BDR.",
        "topic": "DR/BDR election",
    },
    {
        "q": "What is the default OSPF interface priority?",
        "options": ["0", "1", "100", "255"],
        "answer": 1,
        "why": "Default priority is 1. Range is 0-255, and 0 means the router will never become "
               "DR or BDR.",
        "topic": "DR/BDR election",
    },
    {
        "q": "A router's interface is set to `ip ospf priority 0`. What is the effect?",
        "options": [
            "It becomes the DR immediately",
            "It can never become DR or BDR",
            "It is excluded from OSPF",
            "It gets the lowest metric",
        ],
        "answer": 1,
        "why": "Priority 0 means the router abstains from the election permanently. It still "
               "becomes fully adjacent with the DR and BDR, and still passes routes.",
        "topic": "DR/BDR election",
    },
    {
        "q": "Which two statements about the DR/BDR election are true? (Choose two.)",
        "options": [
            "Highest interface priority wins.",
            "If priorities tie, the highest RID wins.",
            "The election is preemptive, so a better router takes over immediately.",
            "Priority is configured globally, not per interface.",
        ],
        "answers": [0, 1],
        "why": "Priority first, then RID as tiebreak. The election is NOT preemptive — a new "
               "router with a higher priority waits until the DR role is next contested. Priority "
               "is per-interface (`ip ospf priority`).",
        "topic": "DR/BDR election",
    },
    {
        "q": "You set a higher OSPF priority on a working router. When does it become DR?",
        "options": [
            "Immediately",
            "After the next Hello interval",
            "Only when the DR role is next contested",
            "Never",
        ],
        "answer": 2,
        "why": "The election is not preemptive. Existing DR/BDR roles persist until they are "
               "lost — usually by clearing the OSPF process or flapping the link.",
        "topic": "DR/BDR election",
    },
    {
        "q": "In `show ip ospf neighbor` you see state `FULL/DR`. What does the DR refer to?",
        "options": [
            "This router is the DR",
            "The listed neighbour is the DR",
            "The neighbour is a DROther",
            "The adjacency is degraded",
        ],
        "answer": 1,
        "why": "The part after the slash describes the NEIGHBOUR's role. To see your own role, "
               "look at the State column of `show ip ospf interface brief`.",
        "topic": "Verification",
    },
    {
        "q": "In `show ip ospf interface brief`, a State of DROTH means what?",
        "options": [
            "This router is neither DR nor BDR",
            "The interface is down",
            "This router is the BDR",
            "The neighbour is a DROther",
        ],
        "answer": 0,
        "why": "interface brief shows YOUR role. DROTH (DROther) means this router is neither "
               "the DR nor the BDR on that segment.",
        "topic": "Verification",
    },
    {
        "q": "On a broadcast segment, what is the state between two DROther routers?",
        "options": ["FULL", "2-way", "INIT", "DOWN"],
        "answer": 1,
        "why": "DROthers stay at 2-way with each other and become FULL only with the DR and BDR. "
               "That is what keeps the adjacency count from exploding.",
        "topic": "DR/BDR election",
    },
    {
        "q": "Which command overrides an Ethernet interface to behave as point-to-point?",
        "options": [
            "ip ospf network point-to-point",
            "ip ospf point-to-point",
            "ip ospf mode p2p",
            "no ip ospf network broadcast",
        ],
        "answer": 0,
        "why": "`ip ospf network point-to-point` under the interface. It removes the DR/BDR "
               "election from that link.",
        "topic": "Network types",
    },
    {
        "q": "How does a point-to-point OSPF neighbour's role appear in `show ip ospf neighbor`?",
        "options": ["FULL/DR", "FULL/BDR", "FULL/DROTHER", "FULL/ -"],
        "answer": 3,
        "why": "A hyphen appears because no DR or BDR was elected on the link.",
        "topic": "Verification",
    },
    {
        "q": "Which two mismatches allow an adjacency to form but stop routes being installed? "
             "(Choose two.)",
        "options": ["MTU mismatch", "OSPF network type mismatch", "Area mismatch",
                    "Hello timer mismatch"],
        "answers": [0, 1],
        "why": "These two are the chapter's central lesson. Area and timer mismatches prevent the "
               "adjacency from forming at all; MTU and network-type mismatches let it form and "
               "still give you no routes.",
        "topic": "Neighbour requirements",
    },
    {
        "q": "Which two mismatches prevent an adjacency from forming at all? (Choose two.)",
        "options": ["Area mismatch", "Hello/dead timer mismatch", "MTU mismatch",
                    "Network type mismatch"],
        "answers": [0, 1],
        "why": "Area and timer mismatches stop the neighbour appearing entirely. MTU and network "
               "type are the 'sneaky' ones that let the adjacency form.",
        "topic": "Neighbour requirements",
    },
    {
        "q": "Two routers have different IPv4 MTUs on a shared link. What happens?",
        "options": [
            "No adjacency ever forms",
            "They reach 2-way but fail to exchange LSDBs, and the relationship eventually fails",
            "They become FULL and everything works",
            "They become FULL but install no routes",
        ],
        "answer": 1,
        "why": "An MTU mismatch lets them become neighbours and reach 2-way, but the database "
               "exchange fails, so the adjacency collapses. Note this is different from a network "
               "type mismatch, which stays FULL.",
        "topic": "Neighbour requirements",
    },
    {
        "q": "One router is broadcast and the other point-to-point on the same link. What happens?",
        "options": [
            "They stay FULL but no IP routes are installed",
            "No adjacency forms",
            "They form FULL and route normally",
            "They reload",
        ],
        "answer": 0,
        "why": "They become FULL and exchange LSDBs, but each expects different LSA detail — with "
               "a DR on one side and none on the other — so SPF cannot trust the LSAs and installs "
               "nothing.",
        "topic": "Neighbour requirements",
    },
    {
        "q": "Which command shows OSPF network type, hello/dead timers and the interface area?",
        "options": [
            "show ip ospf neighbor",
            "show ip ospf interface",
            "show ip protocols",
            "show ip route ospf",
        ],
        "answer": 1,
        "why": "`show ip ospf interface` prints the State (network type), 'Timer intervals "
               "configured, Hello 10, Dead 40', and the Area — three of the mismatch checks in one "
               "command.",
        "topic": "Verification",
    },
    {
        "q": "What does `shutdown` inside `router ospf 1` configuration mode do?",
        "options": [
            "Shuts down every interface on the router",
            "Stops OSPF on the router while the interfaces stay up",
            "Deletes the OSPF configuration",
            "Sets all costs to infinity",
        ],
        "answer": 1,
        "why": "It stops the OSPF process only — all adjacencies drop and OSPF routes vanish, but "
               "the interfaces remain up/up. `show ip ospf` reports 'Routing Process is shutdown'.",
        "topic": "Process shutdown",
    },
    {
        "q": "`show ip ospf interface brief` shows an interface state of DOWN while "
             "`show ip interfaces brief` shows it up/up. What is the likely cause?",
        "options": [
            "The OSPF process is shut down",
            "The cable is faulty",
            "The interface is passive",
            "The area is wrong",
        ],
        "answer": 0,
        "why": "Interface up but OSPF state DOWN is the signature of a shut-down OSPF process. A "
               "passive interface still shows its normal OSPF state.",
        "topic": "Process shutdown",
    },
    {
        "q": "Which command reveals duplicate OSPF router IDs?",
        "options": ["show ip ospf", "show ip ospf neighbor", "show ip route", "show ip protocols"],
        "answer": 0,
        "why": "`show ip ospf` prints the routing process and its ID. Run it on both routers: "
               "the same ID on two routers is the duplicate.",
        "topic": "Neighbour requirements",
    },
    {
        "q": "What does a DROther router do on a broadcast segment?",
        "options": [
            "Nothing — it is excluded from OSPF",
            "Becomes FULL with the DR and BDR, 2-way with other DROthers",
            "Becomes full neighbours with every router",
            "Always becomes the BDR",
        ],
        "answer": 1,
        "why": "DROther means 'not the DR'. These routers flood their LSAs to the DR/BDR, which "
               "redistributes them across the segment.",
        "topic": "DR/BDR election",
    },
    {
        "q": "Which two are requirements that must be correct for an OSPF neighbour to form? "
             "(Choose two.)",
        "options": ["Interfaces in the same subnet", "Unique router IDs",
                    "Matching interface MTU", "Matching network type"],
        "answers": [0, 1],
        "why": "Same subnet and unique RIDs are in the 'no neighbour at all' group. MTU and "
               "network type are required for correct operation but still let the adjacency form.",
        "topic": "Neighbour requirements",
    },
    {
        "q": "Which sequence shows how OSPF neighbours progress to full adjacency?",
        "options": [
            "Down → Init → 2-way → ExStart → Exchange → Loading → Full",
            "Down → 2-way → Init → Full",
            "Init → Down → Exchange → Full",
            "Down → Full",
        ],
        "answer": 0,
        "why": "The documented order. Loading is where LSAs are requested and received; the "
               "adjacency is complete at Full.",
        "topic": "Verification",
    },
]

# --------------------------------------------------------------- generators
def _q_wildcard(rng: random.Random) -> dict:
    """Which interface addresses match a given network + wildcard?"""
    base = rng.choice([10, 172, 192])
    if base == 10:
        a = 10
        b = rng.randint(0, 20)
    elif base == 172:
        a = 172
        b = rng.randint(16, 31)
    else:
        a = 192
        b = 168

    octets_to_match = rng.choice([2, 3])           # 0.0.255.255 (2) or 0.0.0.255 (3)
    if octets_to_match == 2:
        wild = "0.0.255.255"
        net = f"{a}.{b}.0.0"
    else:
        c = rng.randint(0, 30)
        wild = "0.0.0.255"
        net = f"{a}.{b}.{c}.0"

    good, bad = [], []
    if octets_to_match == 2:
        for _ in range(6):
            addr = f"{a}.{b}.{rng.randint(1,254)}.{rng.randint(1,254)}"
            good.append(addr)
        for _ in range(6):
            off = f"{a}.{b + rng.choice([-3,-2,-1,1,2,3])}.{rng.randint(0,20)}.1"
            bad.append(off)
    else:
        c = int(net.split(".")[2])
        for _ in range(6):
            good.append(f"{a}.{b}.{c}.{rng.randint(1,254)}")
        for _ in range(6):
            off_c = c + rng.choice([-3,-2,-1,1,2,3])
            if off_c < 0:
                off_c = c + 4
            bad.append(f"{a}.{b}.{off_c}.{rng.randint(1,254)}")

    pick_good = rng.choice(good)
    picks = rng.sample(bad, 3)
    options = picks + [pick_good]
    rng.shuffle(options)
    ans = options.index(pick_good)
    return {
        "q": f"Which interface address would be matched by `network {net} {wild} area 0`?",
        "options": options,
        "answer": ans,
        "why": f"A wildcard of {wild} means: compare the first {octets_to_match} octets, ignore "
               f"the rest. Only {pick_good} shares that prefix.",
        "topic": "network command",
        "kind": "generated",
    }


def _q_ad(rng: random.Random) -> dict:
    """Which protocol's route wins for the same prefix?"""
    table = {
        "connected": 0, "static": 1, "eBGP": 20, "EIGRP internal": 90,
        "IGRP": 100, "OSPF": 110, "IS-IS": 115, "RIP": 120,
        "EIGRP external": 170, "iBGP": 200, "DHCP default": 254,
    }
    picks = rng.sample(list(table), 4)
    picks.sort(key=lambda p: table[p])
    winner = picks[0]
    options = list(picks)
    rng.shuffle(options)
    pref = f"10.{rng.randint(1,250)}.{rng.randint(1,250)}.0/24"
    return {
        "q": f"A router learns a route to {pref} from four sources simultaneously. "
             f"Which route is installed in the routing table?",
        "options": options,
        "answer": options.index(winner),
        "why": "Same prefix length, so the lowest administrative distance wins: "
               + ", ".join(f"{p}={table[p]}" for p in picks) + f". {winner} wins.",
        "topic": "Administrative distance",
        "kind": "generated",
    }


def _q_cost(rng: random.Random) -> dict:
    """Pick the cheapest of several OSPF paths given per-link costs."""
    target = f"172.{rng.randint(16,31)}.{rng.randint(0,255)}.0/24"
    paths = []
    names = ["R1–R7–R8", "R1–R5–R6–R8", "R1–R2–R3–R4–R8", "R1–R9–R8"]
    rng.shuffle(names)
    for name in names[:3]:
        hops = name.count("–")
        costs = [rng.choice([1, 5, 10, 20, 30, 40, 60, 100, 180]) for _ in range(hops)]
        paths.append((name, costs, sum(costs)))
    best = min(paths, key=lambda p: p[2])
    options = [f"{n} (total {t})" for n, _c, t in paths]
    rng.shuffle(options)
    label = [f"{n} (total {t})" for n, _c, t in paths]
    return {
        "q": f"Three OSPF paths exist from R1 to {target}. Using the interface costs below, "
             f"which path does SPF install?",
        "options": options,
        "answer": options.index(f"{best[0]} (total {best[2]})"),
        "why": " — ".join(f"{n}: {'+'.join(map(str, c))} = {t}" for n, c, t in paths)
               + f". Lowest cumulative cost wins, so {best[0]}.",
        "topic": "OSPF cost",
        "kind": "generated",
    }


def _q_rid(rng: random.Random) -> dict:
    """Router ID selection with randomised inputs."""
    loops = [f"{rng.randint(1,200)}.{rng.randint(0,255)}.{rng.randint(0,255)}.{rng.randint(1,254)}"
             for _ in range(rng.randint(0, 2))]
    phys = [f"{rng.randint(1,200)}.{rng.randint(0,255)}.{rng.randint(0,255)}.{rng.randint(1,254)}"
            for _ in range(rng.randint(1, 3))]
    use_cfg = rng.random() < 0.4
    cfg = f"{rng.randint(1,223)}.{rng.randint(0,255)}.{rng.randint(0,255)}.{rng.randint(1,254)}"

    def ipkey(ip):
        return tuple(int(x) for x in ip.split("."))

    if use_cfg:
        expect = cfg
        why = "A configured `router-id` always wins over any interface address."
    elif loops:
        expect = max(loops, key=ipkey)
        why = "No router-id configured, so IOS takes the highest IP among loopback interfaces."
    else:
        expect = max(phys, key=ipkey)
        why = "No router-id and no loopbacks, so IOS takes the highest IP among other up interfaces."

    cands = set([expect] + loops[:1] + phys[:2])
    options = list(cands)
    while len(options) < 4:
        options.append(f"{rng.randint(1,223)}.{rng.randint(0,255)}.{rng.randint(0,255)}.{rng.randint(1,254)}")
    options = options[:4]
    rng.shuffle(options)
    if expect not in options:
        options[0] = expect
        rng.shuffle(options)
    detail = (f"router-id {'configured as ' + cfg if use_cfg else 'not configured'}; "
              f"loopbacks {loops or 'none'}; other interfaces {phys}.")
    return {
        "q": f"What OSPF router ID will this router use? ({detail})",
        "options": options,
        "answer": options.index(expect),
        "why": why + f" Therefore the RID is {expect}.",
        "topic": "Router ID",
        "kind": "generated",
    }


def _q_timers(rng: random.Random) -> dict:
    """Hello / dead interval by network type."""
    data = {
        "broadcast (GigabitEthernet)": (10, 40),
        "point-to-point (serial/PPP)": (10, 40),
        "non-broadcast (Frame Relay NBMA)": (30, 120),
        "point-to-multipoint": (30, 120),
    }
    kind = rng.choice(list(data))
    hello, dead = data[kind]
    ask_dead = rng.random() < 0.5
    if ask_dead:
        q = f"On an OSPF {kind} interface, what is the default dead interval?"
        expect = dead
        why = f"Dead is 4× Hello by default: {hello} × 4 = {dead} seconds."
    else:
        q = f"On an OSPF {kind} interface, what is the default Hello interval?"
        expect = hello
        why = f"The default Hello is {hello} s and the dead interval is {dead} s on this type."
    opts = {expect, dead, hello, expect // 2, expect * 2}
    opts.discard(0)
    options = list(opts)[:4]
    if expect not in options:
        options[0] = expect
    rng.shuffle(options)
    return {
        "q": q,
        "options": [f"{o} seconds" for o in options],
        "answer": options.index(expect),
        "why": why,
        "topic": "Hello and dead timers",
        "kind": "generated",
    }


def _q_mask(rng: random.Random) -> dict:
    """Given a prefix length, what wildcard mask matches that subnet?"""
    pref = rng.choice([22, 23, 24, 25, 26, 27, 28, 29, 30])
    bits = 32 - pref
    val = (1 << bits) - 1
    o = [(val >> s) & 0xFF for s in (24, 16, 8, 0)]
    wild = ".".join(map(str, o))
    mask = ".".join(str((0xFFFFFFFF << bits >> s) & 0xFF) for s in (24, 16, 8, 0))
    net = f"{rng.choice([10,172,192])}.{rng.randint(0,255)}.{rng.randint(0,255)}.0".replace(
        ".0", ".0", 1)
    wrong = []
    for delta in (1, -1, 2, -2):
        b2 = bits + delta
        if 0 <= b2 <= 32:
            v = (1 << b2) - 1
            w = ".".join(str((v >> s) & 0xFF) for s in (24, 16, 8, 0))
            if w != wild:
                wrong.append(w)
    options = list(dict.fromkeys([wild] + wrong[:3]))
    rng.shuffle(options)
    return {
        "q": f"Which wildcard mask matches a /{pref} subnet in an OSPF `network` command?",
        "options": options,
        "answer": options.index(wild),
        "why": f"A /{pref} has {bits} host bits, so the wildcard is {bits} ones: {wild}. "
               f"(The subnet mask itself would be {mask}; OSPF uses the wildcard.)",
        "topic": "network command",
        "kind": "generated",
    }


GENERATORS = [_q_wildcard, _q_ad, _q_cost, _q_rid, _q_timers, _q_mask]

# A chapter's pool has to be deep enough that repeat draws feel different, so the
# extra theme generators in engine/qgen.py join the list here. They are scoped by
# topic in exactly the same way.
from .qgen import EXTRA_GENERATORS          # noqa: E402

GENERATORS = GENERATORS + EXTRA_GENERATORS

AUTHORED = {"ch19": CH19, "ch20": CH20, "ch21": CH21}


# --------------------------------------------------------------------- API
def _normalise(raw: dict, chapter: str, n: int) -> dict:
    q = dict(raw)
    q.setdefault("kind", "authored")
    q["chapter"] = chapter
    # An imported question already carries a stable id; renumbering it would
    # break check(), which looks the question up by the id the client sent back.
    q.setdefault("id", f"{chapter}-q{n}")
    if "answers" in q and "answer" not in q:
        q["answer"] = q["answers"][0]           # keep a scalar for the client
    if q.get("answer") is None and "answers" in q:
        q["answer"] = q["answers"][0]
    # check() compares against `answers` (a list) so multi-select works, so a
    # question that only carries a scalar index must get the list form too.
    if "answers" not in q and q.get("answer") is not None:
        q["answers"] = [q["answer"]]
    return q


# Strict chapter scoping for generated questions.
#
# The rule is the book's own: a question belongs to the chapter that TEACHES its
# topic. Sharing a topic because a later chapter "assumes" it is how a Ch21 quiz
# ends up asking about wildcard masks (Ch20) or administrative distance (Ch19).
#
#   ch19 teaches concepts      -> cost, AD, IGPs, LSAs, areas, states, SPF
#   ch20 teaches configuration -> network cmd, router-id, timers, verification
#   ch21 teaches network types -> DR/BDR roles, neighbour requirements, faults
# Which generated topics belong to which chapter. This is what keeps a Ch21 quiz
# from asking about wildcard masks (Ch20), and it is also what decides how deep a
# chapter's pool can get: a chapter cut off from its generators falls back to its
# 25-odd authored questions and every draw looks the same.
CHAPTER_TOPICS: dict[str, list[str]] = {
    "ch19": ["OSPF cost", "Administrative distance", "IGP comparison",
             "Classless vs classful", "LSA types", "OSPF areas", "SPF",
             "IP routing", "Routing protocol algorithms"],
    "ch20": ["network command", "Router ID", "Hello and dead timers",
             "OSPF default route", "Passive interfaces", "OSPF areas",
             "OSPF verification", "Verification", "Neighbour states",
             "Network types", "IP routing"],
    "ch21": ["Hello and dead timers", "Network types", "Neighbour requirements",
             "Neighbour states", "DR/BDR election", "OSPF areas", "Process shutdown",
             "Verification", "OSPF verification", "Passive interfaces"],
}


# Imported chapters bring their own drafted questions. They are kept in a side
# table rather than in AUTHORED so a re-import can replace them cleanly and so
# the shipped chapters keep their hand-written banks.
INJECT: dict[str, dict] = {"chapters": {}, "topics": {}}


def _generators_for(chapter: str) -> list:
    """Only the generators whose topic belongs to this chapter.

    Returning an empty list is correct when a chapter has no generated topics —
    `serve()` then draws 100% authored questions. Falling back to *every*
    generator would quietly break the chapter scoping this exists to enforce.
    """
    allowed = set(CHAPTER_TOPICS.get(chapter, []))
    picked = []
    # probe each generator once to read the topic it produces
    for g in GENERATORS:
        q = g(random.Random(0))
        if q["topic"] in allowed:
            picked.append(g)
    return picked


TARGET_POOL = 100          # questions a chapter should be able to draw from


def pool(chapter: str, seed: int | None = None,
         generated: int | None = None) -> list[dict]:
    """The candidate pool for a chapter: its own authored questions plus
    generated variants.

    Generated questions are drawn **round-robin across the chapter's generators**
    rather than by picking a generator at random. Picking at random meant one
    generator could be chosen over and over, which is how a "large" pool turned
    out to contain the same eight questions repeated — ch21 held 32 distinct
    questions behind 324 entries.

    Variants are deduplicated by wording, so ``generated=200`` really does mean
    "up to 200 different questions", not 200 attempts at them.
    """
    rng = random.Random(seed)
    # Questions you wrote yourself are authored material for that chapter, and
    # always come first: if you went to the trouble of writing one, it should
    # turn up in the next draw rather than competing with 150 generated ones.
    mine = []
    try:
        from . import library
        mine = library.questions_for(chapter)
    except Exception:                                    # noqa: BLE001
        mine = []                                        # never break a quiz on this
    bank = mine + list(AUTHORED.get(chapter) or INJECT["chapters"].get(chapter, []))
    authored = [_normalise(q, chapter, i) for i, q in enumerate(bank)]
    if generated is None:
        generated = max(TARGET_POOL - len(authored), len(authored) // 3)
    # An *imported* chapter has no generators of its own — its bank is whatever
    # was extracted from its text. A shipped chapter keeps its generators even
    # after _refresh_chapter_scope() copies its bank into INJECT, otherwise
    # adding one question would shrink its pool from ~130 to its 32 authored
    # ones and make every draw identical.
    imported = chapter in INJECT["chapters"] and chapter not in AUTHORED
    gens = [] if imported else _generators_for(chapter)
    gen, seen = [], set()
    # Cap the attempts so a generator with few possible variants cannot spin
    # forever trying to produce a new wording it has already used.
    attempts, i, gi = 0, 0, 0
    limit = max(generated * 12, 200)
    while len(gen) < generated and gens and attempts < limit:
        attempts += 1
        g = gens[gi % len(gens)]
        gi += 1
        raw = g(rng)
        # A question whose options repeat gives itself away, so never let one
        # into the pool — the generator is re-rolled instead.
        if len(set(raw["options"])) != len(raw["options"]):
            continue
        q = _normalise(raw, chapter, 1000 + i)
        i += 1
        text = q["q"]
        if text in seen:
            continue
        seen.add(text)
        gen.append(q)
    return authored + gen


def serve(chapter: str, count: int = 10, seed: int | None = None) -> list[dict]:
    """Draw a quiz of up to ``count`` questions, fresh on every call.

    Two rules, and the old version broke both:

    * **A big draw is served.** An imported chapter has a handful of drafted
      questions, so pinning generation to a quarter of the quiz left it serving
      the same two or three every time. The bank is now topped up with generated
      variants until it can fill the request.
    * **No repeats within one draw.** Questions are picked by identity and
      shuffled, so a re-draw is a different paper rather than the same one in a
      new order.
    """
    rng = random.Random(seed)
    pool_ = pool(chapter, seed=rng.randrange(1 << 30),
                 generated=max(0, count))       # enough variants to fill the draw

    # Take your own questions out of the shuffle *before* it runs — a shuffled
    # list is no longer ordered by "yours first", and pool() already put them
    # there deliberately.
    mine = [q for q in pool_ if q.get("mine")]
    authored = [q for q in pool_ if q["kind"] == "authored"]
    mine_sel = mine[:min(len(mine), max(1, count // 3))]
    rng.shuffle(authored)
    gen = [q for q in pool_ if q["kind"] != "authored"]
    rng.shuffle(gen)

    # Mix so every draw has both flavours when both exist, but never pad a short
    # bank with repeats just to reach `count`. Half the paper is generated
    # variety and the rest is authored; your own questions get reserved slots,
    # capped at a third of the paper so writing twenty does not turn every quiz
    # into your twenty. Without the reservation they land beyond `count` and
    # never appear, which is exactly the disappointment the feature exists to
    # remove.
    mine_ids = {id(q) for q in mine_sel}
    rest_authored = [q for q in authored if id(q) not in mine_ids]
    # Generated questions stay a minority of any paper: at most 40%, and never
    # more than half of what is left after your own questions take their slots.
    budget = max(0, count - len(mine_sel))
    picks = (mine_sel + gen[:max(0, min(budget // 2, int(count * 0.4))) ]
             + rest_authored)
    # Dedupe on the question TEXT as well as the id. A generator that draws the
    # same variant twice produces two ids with identical wording, which used to
    # reach the student as the same question asked twice.
    seen, uniq = set(), []

    def take(q):
        text = (q.get("q") or "").strip().lower()
        key = (q.get("id") or text, text)
        if text and (key[0] in seen or text in seen):
            return False
        seen.add(key[0]); seen.add(text)
        uniq.append(q)
        return True

    # Build exactly one paper. `picks` is ordered, so stop at `count` rather
    # than collating 33 candidates and slicing 10 off the top of a shuffle —
    # that threw away the reserved slots (and their answers) at random.
    for q in picks:
        if len(uniq) >= count:
            break
        take(q)
    if len(uniq) < count:                       # a short chapter: top up
        for q in gen:
            if len(uniq) >= count:
                break
            take(q)
    if len(uniq) < count:
        for q in authored:
            if len(uniq) >= count:
                break
            take(q)
    rng.shuffle(uniq)
    return uniq[:count]


def check(submission: dict, chapter: str) -> dict:
    """Grade a submitted quiz. submission = {question_id: [selected indices]}."""
    bank = {q["id"]: q for q in pool(chapter, seed=0, generated=0)}
    # served questions carry their own copy; recompute from the client's payload
    results, correct = [], 0
    for qid, chosen in submission.items():
        q = bank.get(qid)
        if not q:
            continue
        want = q.get("answers") or [q["answer"]]
        ok = sorted(chosen) == sorted(want)
        correct += ok
        results.append({"id": qid, "correct": ok, "want": want, "why": q["why"]})
    return {"correct": correct, "total": len(results), "results": results}
__KC_EOF_7f3a91__
write_file 'engine/qgen.py' <<'__KC_EOF_7f3a91__'
"""Extra question generators, one theme each, scoped by topic.

These exist because a chapter's pool has to be deep enough that repeat draws feel
different. ch21 previously had a single generator, so its "pool" of 324 entries
held only 32 distinct questions. Each function here returns one question dict in
the same shape as the originals: ``q``, ``options``, ``answer``, ``why``,
``topic``, ``kind``.

Every generator is purely arithmetic over its own ``rng``, so the same seed gives
the same question and different seeds give different ones. Scoping works the same
way as before: ``_generators_for`` probes each generator once and keeps those
whose ``topic`` belongs to the chapter.
"""
from __future__ import annotations

import ipaddress
import random


def _mc(q, options, answer, why, topic, multi=False):
    item = {"q": q, "options": options, "answer": answer, "why": why,
            "topic": topic, "kind": "generated"}
    if multi:
        item["answers"] = answer if isinstance(answer, list) else [answer]
        item["multi"] = True
    return item


def _net(pref_len: int, rng: random.Random) -> str:
    """A random network with the given prefix length, written as network/len."""
    base = rng.choice(["10", "172.16", "192.168"])
    if base == "10":
        n = ipaddress.ip_network(f"10.{rng.randint(0,255)}.{rng.randint(0,255)}.0/{pref_len}",
                                 strict=False)
    elif base == "172.16":
        n = ipaddress.ip_network(
            f"172.{rng.randint(16,31)}.{rng.randint(0,255)}.0/{pref_len}", strict=False)
    else:
        n = ipaddress.ip_network(f"192.168.{rng.randint(0,255)}.0/{pref_len}", strict=False)
    return f"{n.network_address}/{n.prefixlen}"


# ------------------------------------------------------------ ch21: network types
def _q_nettype_hello(rng: random.Random) -> dict:
    """Which timers belong to a given OSPF network type?"""
    table = {
        "broadcast": (10, 40),
        "point-to-point": (10, 40),
        "non-broadcast (NBMA)": (30, 120),
        "point-to-multipoint": (30, 120),
    }
    kind = rng.choice(list(table))
    hello, dead = table[kind]
    want = f"hello {hello}s / dead {dead}s"
    # The four types share only two timer pairs, so collect *distinct* strings —
    # otherwise the same answer appears twice and the question gives itself away.
    distinct = []
    for h, d in table.values():
        text = f"hello {h}s / dead {d}s"
        if text != want and text not in distinct:
            distinct.append(text)
    rng.shuffle(distinct)
    opts = [want] + distinct[:3]
    if len(opts) < 3:
        return _q_nettype_dr(rng)          # not enough contrast to ask this one
    rng.shuffle(opts)
    return _mc(f"On an OSPF {kind} interface, what are the default hello and dead timers?",
               opts, opts.index(want),
               f"{kind} defaults to hello {hello}s and dead {dead}s. "
               f"Broadcast and point-to-point share one timer pair; NBMA and "
               f"point-to-multipoint share the other.",
               "Network types")


def _q_nettype_dr(rng: random.Random) -> dict:
    """Which network type elects a DR/BDR?"""
    elects = [("broadcast", True), ("non-broadcast (NBMA)", True),
              ("point-to-point", False), ("point-to-multipoint", False)]
    kind, does = rng.choice(elects)
    opts = ["Yes", "No"]
    return _mc(f"Does an OSPF {kind} network elect a DR and BDR?",
               opts, opts.index("Yes" if does else "No"),
               ("Broadcast and NBMA are multi-access, so they elect a DR/BDR. "
                "Point-to-point and point-to-multipoint form full adjacencies "
                "with every neighbour and elect nobody."),
               "DR/BDR election")


def _q_nettype_adj(rng: random.Random) -> dict:
    """How many adjacencies form on a given network type?"""
    cases = [
        ("broadcast with 4 routers on the segment", 6,
         "A DR/BDR is elected, so the others form FULL adjacencies only to the "
         "DR and BDR, not to each other."),
        ("point-to-point with 2 routers", 1, "One link, one adjacency."),
        ("point-to-multipoint with 3 neighbours", 3,
         "Point-to-multipoint treats every neighbour as a host route, so all "
         "three become FULL."),
        ("broadcast with 3 routers on the segment", 3,
         "Each of the two DROTHERs pairs with the DR and BDR; the DR/BDR pair "
         "counts once."),
    ]
    case, want, why = rng.choice(cases)
    spread = sorted({want, want - 1, want + 1, want + 3})
    opts = [str(x) for x in spread]
    rng.shuffle(opts)
    return _mc(f"How many FULL OSPF adjacencies form on a {case}?",
               opts, opts.index(str(want)), why, "Network types")


def _q_timer_derive(rng: random.Random) -> dict:
    """Given hello, what is dead — or the reverse?"""
    pairs = [(10, 40), (30, 120), (5, 20), (15, 60)]
    hello, dead = rng.choice(pairs)
    ask_dead = rng.random() < 0.5
    if ask_dead:
        opts = sorted({dead, dead // 2, dead * 2, dead + 10})
        want = dead
        q = (f"An OSPF interface sends hellos every {hello} seconds. What is its default "
             f"dead interval?")
        why = f"Dead is four times hello by default: {hello} x 4 = {dead} seconds."
    else:
        opts = sorted({hello, hello // 2, hello * 2, hello * 3})
        want = hello
        q = (f"An OSPF interface has a dead interval of {dead} seconds. What is its default "
             f"hello interval?")
        why = f"Dead is four times hello, so hello = {dead} / 4 = {hello} seconds."
    opts = [str(x) for x in opts]
    rng.shuffle(opts)
    return _mc(q, opts, opts.index(str(want)), why, "Hello and dead timers")


def _q_timer_mismatch(rng: random.Random) -> dict:
    """Which timer mismatch actually stops the adjacency?"""
    h1 = rng.choice([10, 30, 5])
    h2 = rng.choice([x for x in (10, 30, 5, 15) if x != h1])
    opts = ["The hello timer", "The dead timer", "Both timers", "Neither timer"]
    return _mc(f"R1 uses hello {h1} and R2 uses hello {h2} on the same segment. "
               f"Which mismatched value stops them becoming neighbours?",
               opts, opts.index("The dead timer"),
               "IOS will not form an adjacency when the hello or dead timers differ, "
               "but the dead interval is the value the exam tests: matching hello "
               "with a different dead value still fails.",
               "Hello and dead timers")


# ------------------------------------------------------- ch21: DR/BDR election
def _q_dr_priority(rng: random.Random) -> dict:
    """Who becomes DR, given priorities and router IDs?"""
    names = ["R1", "R2", "R3", "R4"]
    rng.shuffle(names)
    prios = [rng.choice([0, 1, 1, 5, 10, 50, 100, 255]) for _ in names]
    table = list(zip(names, prios))
    eligible = [(n, p) for n, p in table if p > 0]
    if not eligible:
        eligible = [(table[0][0], 1)]
        table[0] = (table[0][0], 1)
    best_prio = max(p for _, p in eligible)
    top = [n for n, p in eligible if p == best_prio]
    # router ID breaks the tie; R1 is numerically the highest by name here
    winner = max(top)
    listing = ", ".join(f"{n} priority {p}" for n, p in table)
    opts = [n for n, _ in table]
    rng.shuffle(opts)
    return _mc(f"Four routers on one broadcast segment: {listing}. Which becomes DR?",
               opts, opts.index(winner),
               f"Highest OSPF priority wins; priority 0 never becomes DR. The highest "
               f"priority here is {best_prio}, and a tie is broken by the highest router "
               f"ID, so {winner} is DR.",
               "DR/BDR election")


def _q_dr_zero(rng: random.Random) -> dict:
    """What does priority 0 mean?"""
    n = rng.choice(["R2", "R3", "R4"])
    opts = ["It can still become DR but not BDR",
            "It can never become DR or BDR",
            "It is elected DR only if all others fail",
            "It disables OSPF on the interface"]
    return _mc(f"{n}'s interface is configured with `ip ospf priority 0`. What does that mean?",
               opts, opts.index("It can never become DR or BDR"),
               "Priority 0 removes the router from the DR/BDR election entirely. It "
               "still becomes a DROTHER and still forms a FULL adjacency with the DR "
               "and BDR. It does not disable OSPF.",
               "DR/BDR election")


def _q_dr_sticky(rng: random.Random) -> dict:
    """Does a better router preempt the existing DR?"""
    opts = ["Yes — the higher priority is elected immediately",
            "No — a new router does not preempt the current DR",
            "Only after the dead timer expires",
            "Only if the new router has a higher router ID"]
    return _mc("A new router with priority 255 joins a segment that already has a DR. "
               "What happens?",
               opts, opts.index("No — a new router does not preempt the current DR"),
               "There is no preemption in OSPF DR/BDR election. The existing DR keeps the "
               "role until it fails or OSPF is restarted, which is why the exam answer is "
               "always tied to non-preemption.",
               "DR/BDR election")


# ----------------------------------------------------- ch21: neighbour problems
def _q_nbr_troubleshoot(rng: random.Random) -> dict:
    """Match a symptom to its cause."""
    cases = [
        ("the adjacency is stuck in EXSTART/EXCHANGE",
         "An MTU mismatch on the two interfaces",
         "EXSTART/EXCHANGE is the classic MTU-mismatch signature: the exchange starts "
         "but the DBD packets are too large for the smaller MTU."),
        ("the neighbours stay in DOWN",
         "The interfaces are in different subnets",
         "If the two addresses are not in the same subnet, the hello is sent but the "
         "receiver cannot treat the sender as on-link."),
        ("the adjacency reaches 2-WAY and stops",
         "One side has priority 0 and neither is DR/BDR",
         "Two DROTHERs keep a 2-WAY relationship with each other by design; they only "
         "become FULL with the DR and BDR."),
        ("the neighbours flap every 40 seconds",
         "A hello/dead timer mismatch",
         "A dead-interval mismatch ends the relationship repeatedly; the adjacency forms "
         "and then times out in a loop."),
        ("the adjacency does not form though the ping succeeds",
         "OSPF is enabled on only one side",
         "Reachability is not OSPF. If the neighbour never receives a hello it stays "
         "DOWN no matter how well the interfaces can ping."),
        ("the session sits in INIT",
         "The hello is received but our address is not in the neighbour list",
         "INIT means we hear them but they have not heard us; usually a one-way link or "
         "a filter dropping hellos in one direction."),
    ]
    symptom, cause, why = rng.choice(cases)
    others = [c for s, c, w in cases if c != cause]
    rng.shuffle(others)
    opts = [cause] + others[:3]
    rng.shuffle(opts)
    return _mc(f"Two routers report {symptom}. What is the most likely cause?",
               opts, opts.index(cause), why, "Neighbour requirements")


def _q_nbr_state(rng: random.Random) -> dict:
    """What does a given neighbour state mean?"""
    states = {
        "DOWN": "No hello has been received from the neighbour",
        "INIT": "A hello was received, but our own router ID was not in it",
        "2-WAY": "Bi-directional communication is confirmed; DR/BDR may still be undecided",
        "EXSTART": "Master/slave is being negotiated via empty DBD packets",
        "EXCHANGE": "Database description packets are being exchanged",
        "LOADING": "Link-state requests are outstanding",
        "FULL": "The LSDB is synchronised and the adjacency is complete",
    }
    state = rng.choice(list(states))
    want = states[state]
    others = [v for k, v in states.items() if k != state]
    rng.shuffle(others)
    opts = [want] + others[:3]
    rng.shuffle(opts)
    return _mc(f"What does the OSPF neighbour state {state} mean?",
               opts, opts.index(want), want, "Neighbour states")


def _q_passive(rng: random.Random) -> dict:
    """What passive interface actually does."""
    opts = ["It stops OSPF hellos but still advertises the subnet",
            "It removes the interface from OSPF entirely",
            "It shuts the interface down",
            "It makes the interface a stub network only"]
    return _mc("What does `passive-interface g0/0` do under an OSPF process?",
               opts, opts.index("It stops OSPF hellos but still advertises the subnet"),
               "Passive suppresses hellos on that interface — no neighbour can form — "
               "while the connected subnet is still advertised. That is exactly what a "
               "loopback or a LAN with no other router needs.",
               "Passive interfaces")


def _q_verification(rng: random.Random) -> dict:
    """Which command proves a given fact?"""
    cases = [
        ("which neighbours are FULL", "show ip ospf neighbor",
         "`show ip ospf neighbor` lists each neighbour with its state."),
        ("which interfaces run OSPF and their cost", "show ip ospf interface brief",
         "The interface brief gives area, cost and state per interface."),
        ("the contents of the link-state database", "show ip ospf database",
         "The LSDB holds every LSA the router knows."),
        ("the OSPF process ID and router ID", "show ip ospf",
         "`show ip ospf` shows the process, router ID and area configuration."),
        ("the timers in use on an interface", "show ip ospf interface",
         "The long form lists hello and dead timers per interface."),
        ("routes learned through OSPF", "show ip route ospf",
         "The route filter shows only O entries."),
    ]
    need, cmd, why = rng.choice(cases)
    others = [c for _, c, _ in cases if c != cmd]
    rng.shuffle(others)
    opts = [cmd] + others[:3]
    rng.shuffle(opts)
    return _mc(f"Which command verifies {need}?", opts, opts.index(cmd), why, "Verification")


def _q_process_shutdown(rng: random.Random) -> dict:
    """What `shutdown` under the process does."""
    pid = rng.choice([1, 10, 42, 100])
    opts = ["Every OSPF adjacency for that process drops immediately",
            "Only new adjacencies are blocked; existing ones stay up",
            "The interfaces are shut down",
            "The router ID is cleared"]
    return _mc(f"Under `router ospf {pid}`, the command `shutdown` is issued. What happens?",
               opts, opts.index("Every OSPF adjacency for that process drops immediately"),
               "Shutting the process stops hellos on all its interfaces, so every "
               "adjacency for that process goes down at once. It is the fast way to "
               "prove a neighbour problem is local to one process.",
               "Process shutdown")


# ------------------------------------------------------- ch19: areas and LSAs
def _q_lsa_type(rng: random.Random) -> dict:
    """Which LSA is described?"""
    lsas = {
        "Type 1 (router LSA)": "Describes a router's own links and is flooded within one area",
        "Type 2 (network LSA)": "Produced by the DR and lists the routers on a multi-access segment",
        "Type 3 (summary LSA)": "Advertises a prefix from another area, generated by an ABR",
        "Type 4 (ASBR summary)": "Tells other areas how to reach an ASBR",
        "Type 5 (external LSA)": "Carries a redistributed prefix from outside OSPF",
    }
    kind = rng.choice(list(lsas))
    want = lsas[kind]
    others = [v for k, v in lsas.items() if k != kind]
    rng.shuffle(others)
    opts = [want] + others[:3]
    rng.shuffle(opts)
    return _mc(f"Which LSA is described: {kind}?", opts, opts.index(want), want, "LSA types")


def _q_area_rule(rng: random.Random) -> dict:
    """The area rules."""
    rules = [
        ("Every area must connect to area 0 through an ABR",
         "Area 0 is the backbone; other areas reach it through an ABR"),
        ("An internal router has all its interfaces in one area",
         "A router with interfaces in two or more areas is an ABR"),
        ("A prefix from another area appears as O IA",
         "O IA marks an inter-area route learned from an ABR"),
        ("Type 3 LSAs do not cross from one non-backbone area to another",
         "Non-backbone areas are stubs of the backbone, so routing goes via area 0"),
    ]
    stmt, why = rng.choice(rules)
    others = [o for s, o in rules if o != why]
    rng.shuffle(others)
    opts = [why] + others[:3]
    rng.shuffle(opts)
    return _mc(f"Which statement explains this rule: {stmt}?", opts, opts.index(why),
               why, "OSPF areas")


def _q_igp_compare(rng: random.Random) -> dict:
    """Compare the IGPs on a feature."""
    features = {
        "algorithm": {"OSPF": "link-state (Dijkstra)", "EIGRP": "advanced distance vector (DUAL)",
                      "RIP": "distance vector (Bellman-Ford)", "IS-IS": "link-state"},
        "metric": {"OSPF": "cost from bandwidth", "EIGRP": "bandwidth and delay",
                   "RIP": "hop count", "IS-IS": "wide metric"},
    }
    feature = rng.choice(list(features))
    table = features[feature]
    proto = rng.choice(list(table))
    want = f"{proto}: {table[proto]}"
    others = [f"{p}: {v}" for p, v in table.items() if p != proto]
    rng.shuffle(others)
    opts = [want] + others[:3]
    rng.shuffle(opts)
    return _mc(f"Which pairing of protocol and {feature} is correct?", opts,
               opts.index(want), f"{proto} uses {table[proto]}.", "IGP comparison")


def _q_classful(rng: random.Random) -> dict:
    """Classful vs classless behaviour."""
    opts = ["It is dropped, because OSPF is classless",
            "It is summarised to the classful boundary",
            "It is accepted as a host route",
            "It is converted to a static route"]
    prefix = rng.choice(["10.1.1.0/24", "172.16.5.0/24", "192.168.7.0/24"])
    return _mc(f"A routing protocol that supports VLSM receives {prefix}. "
               f"How is it handled?",
               opts, opts.index("It is accepted as a host route"),
               "A classless protocol carries the mask with the prefix, so a /24 inside "
               "a class A, B or C space is used exactly as advertised. Only classful "
               "protocols summarise to the classful boundary.",
               "Classless vs classful")


def _q_spf(rng: random.Random) -> dict:
    """Facts about SPF."""
    facts = [
        ("When is SPF run?", "Only when the LSDB changes",
         "SPF is expensive, so IOS runs it on a database change rather than on a timer."),
        ("What does the SPF tree represent?", "The shortest path to every prefix in the area",
         "Each router computes its own tree rooted at itself."),
        ("What is the LSDB within an area?", "Identical on every router in the area",
         "Link-state routers flood LSAs until every router holds the same database."),
    ]
    q, want, why = rng.choice(facts)
    others = [o for _, o, w in facts if o != want]
    rng.shuffle(others)
    opts = [want] + others[:3]
    rng.shuffle(opts)
    return _mc(q, opts, opts.index(want), why, "SPF")


# ------------------------------------------------- ch20: configuration and ID
def _q_network_cmd(rng: random.Random) -> dict:
    """network + wildcard, several shapes."""
    third = rng.randint(1, 200)
    mode = rng.choice(["exact-host", "whole-24", "pair"])
    if mode == "exact-host":
        ip = f"10.{rng.randint(1,250)}.{third}.{rng.randint(1,250)}"
        want = f"network {ip} 0.0.0.0 area 0"
        why = "A wildcard of 0.0.0.0 matches exactly one address, so the interface must carry it."
    elif mode == "whole-24":
        ip = f"10.{rng.randint(1,250)}.{third}.0"
        want = f"network {ip} 0.0.0.255 area 0"
        why = "0.0.0.255 matches the whole /24: the first three octets must be equal."
    else:
        ip = f"10.{rng.randint(1,250)}.{third}.0"
        want = f"network {ip} 0.0.1.255 area 0"
        why = "0.0.1.255 matches the first three octets with the last bit of the third free, covering two /24s."
    # Build the wrong answers from masks that differ from the right one —
    # "exact host" and "0.0.0.0" are the same command, so listing both makes the
    # answer appear twice.
    wrong = [f"network {ip} 255.255.255.0 area 0",
             f"network {ip} 0.0.0.0 area 0",
             f"network {ip} 0.255.255.255 area 0",
             f"network {ip} 0.0.0.127 area 0",
             f"network {ip} 0.0.3.255 area 0"]
    opts = [want] + [w for w in wrong if w != want][:3]
    rng.shuffle(opts)
    return _mc(f"Which network command enables OSPF on the interface holding {ip} "
               f"and nothing wider?", opts, opts.index(want), why, "network command")


def _q_rid_choice(rng: random.Random) -> dict:
    """Which router ID is chosen?"""
    loop = f"{rng.randint(1,223)}.{rng.randint(1,223)}.{rng.randint(1,223)}.{rng.randint(1,223)}"
    phys = [f"10.{rng.randint(1,250)}.{rng.randint(1,250)}.{rng.randint(1,250)}" for _ in range(3)]
    explicit = f"{rng.randint(1,223)}.{rng.randint(1,223)}.0.{rng.randint(1,223)}"
    # the highest loopback IP wins unless an explicit router-id is set
    explicit_highest = int("".join(f"{int(x):03d}" for x in explicit.split(".")))
    loop_highest = int("".join(f"{int(x):03d}" for x in loop.split(".")))
    if explicit_highest > loop_highest:
        winner, why = explicit, "An explicit router-id always beats the interface-derived value."
    else:
        winner, why = loop, "With no router-id set, the highest loopback address is used."
    opts = sorted({explicit, loop, phys[0], max(phys)})
    rng.shuffle(opts)
    return _mc(f"A router has Loopback0 {loop}, physical addresses {', '.join(phys)}, "
               f"and `router-id {explicit}` under the OSPF process. Which router ID is used?",
               opts, opts.index(winner), why, "Router ID")


def _q_default_originate(rng: random.Random) -> dict:
    """What default-information originate needs."""
    HAVE = "It injects a default route into OSPF as an external LSA"
    NOHAVE = "Nothing is advertised until a default route exists or `always` is added"
    others = ["It creates a static default route pointing to the OSPF backbone",
              "It makes the router an ABR",
              "It has no effect in a single-area network"]
    if rng.random() < 0.5:
        q = ("Under `router ospf 1`, `default-information originate` is configured on a "
             "router that already has a default route in its table. What happens?")
        want, why = HAVE, ("With a default route already present, the command advertises it "
                           "as a Type 5 external LSA.")
    else:
        q = ("Under `router ospf 1`, `default-information originate` is configured on a "
             "router with no default route in its table and no `always` keyword. What "
             "happens?")
        want, why = NOHAVE, ("default-information originate only injects a default when one "
                             "already exists in the table; `always` removes that condition.")
    opts = [want] + others
    rng.shuffle(opts)
    return _mc(q, opts, opts.index(want), why, "OSPF default route")


# --------------------------------------------------- ch19: distances and routing
def _q_ad_value(rng: random.Random) -> dict:
    """Which protocol has this administrative distance?"""
    table = {"Connected": 0, "Static": 1, "eBGP": 20, "EIGRP (internal)": 90,
             "OSPF": 110, "IS-IS": 115, "RIP": 120, "iBGP": 200}
    proto = rng.choice(list(table))
    want = str(table[proto])
    others = {str(v) for k, v in table.items() if k != proto}
    pool_ = sorted(others - {want}, key=lambda x: int(x))
    picks = rng.sample(pool_, 3)
    opts = [want] + picks
    rng.shuffle(opts)
    return _mc(f"What is the default administrative distance of {proto}?",
               opts, opts.index(want),
               f"{proto} has AD {table[proto]}. Lower wins, and connected is always 0.",
               "Administrative distance")


def _q_longest_match(rng: random.Random) -> dict:
    """Longest prefix match beats AD."""
    a, b = rng.sample(range(1, 250), 2)
    shorter = f"10.{a}.0.0/16"
    longer = f"10.{a}.{b}.0/24"
    host = f"10.{a}.{b}.{rng.randint(1, 250)}"
    opts = [shorter, longer, "The default route", "Equal-cost load balance between them"]
    rng.shuffle(opts)
    return _mc(f"The table holds {shorter} via OSPF and {longer} via RIP. "
               f"Which route forwards a packet to {host}?",
               opts, opts.index(longer),
               "The longest matching prefix always wins, regardless of administrative "
               "distance. Only prefixes of the same length are compared by AD.",
               "IP routing")


def _q_metric_calc(rng: random.Random) -> dict:
    """OSPF cost from bandwidth."""
    ref = rng.choice([100, 10])
    bw = rng.choice([1, 10, 100, 1000, 10000])
    cost = max(1, ref * 1_000_000 // (bw * 1_000_000)) if ref == 100 else max(1, ref * 1_000_000 // (bw * 1_000_000))
    cost = max(1, round(ref * 1000 / bw))
    opts = sorted({cost, max(1, cost // 2), cost * 2, cost + 1})
    opts = [str(x) for x in opts]
    rng.shuffle(opts)
    q = (f"With `auto-cost reference-bandwidth {ref}` (Mbps), what is the OSPF cost of a "
         f"{bw} Mbps interface?")
    return _mc(q, opts, opts.index(str(cost)),
               f"Cost = reference bandwidth / interface bandwidth = {ref} / {bw * 1000 if bw >= 1 else bw} "
               f"-> {cost}. Anything below 1 is rounded up to 1.",
               "OSPF cost")


def _q_equal_cost(rng: random.Random) -> dict:
    """What happens with equal costs?"""
    n = rng.choice([2, 3, 4])
    opts = [f"All {n} paths are installed and traffic is load-balanced",
            "Only the first path is installed",
            "Only the path with the lowest next-hop IP is installed",
            "OSPF refuses to install any of them"]
    rng.shuffle(opts)
    want = f"All {n} paths are installed and traffic is load-balanced"
    return _mc(f"{n} OSPF routes to the same prefix have identical cost. What does IOS do?",
               opts, opts.index(want),
               "OSPF supports equal-cost multipath: every path with the same cost is "
               "installed, which is what ECMP means on the exam.",
               "OSPF cost")


EXTRA_GENERATORS = [
    _q_nettype_hello, _q_nettype_dr, _q_nettype_adj,
    _q_timer_derive, _q_timer_mismatch,
    _q_dr_priority, _q_dr_zero, _q_dr_sticky,
    _q_nbr_troubleshoot, _q_nbr_state, _q_passive, _q_verification,
    _q_process_shutdown,
    _q_lsa_type, _q_area_rule, _q_igp_compare, _q_classful, _q_spf,
    _q_network_cmd, _q_rid_choice, _q_default_originate,
    _q_ad_value, _q_longest_match, _q_metric_calc, _q_equal_cost,
]
__KC_EOF_7f3a91__
write_file 'engine/qbank.py' <<'__KC_EOF_7f3a91__'
"""Import a whole question bank from one file.

Adding a hundred or two hundred questions one at a time through the editor is
not realistic, so this reads a single file and produces plain question dicts for
:func:`engine.library.add_question` to store.

The format is Markdown with checkbox options, because that is the one format
that survives being pasted into a chat window, written in Notepad, e-mailed, or
opened in Word::

    ## Q: What does a Type 3 LSA advertise?

    - [x] A prefix from another area
    - [ ] A redistributed prefix
    - [ ] The routers on a segment

    > A summary LSA is generated by the ABR.

    Topic: LSA types

Design decisions worth knowing
------------------------------
**Checkboxes are the default, not the only, notation.** ``[x]`` means correct
and ``[ ]`` means wrong. A question with one ``[x]`` is single-answer; with two
or more it is multiple-answer. This is the only rule that matters, and it is
self-evident when reading the file — which is what you want when proof-reading
200 questions.

But most question banks in the wild mark the answer differently: ``Answer: B``,
``Correct: 2``, a trailing ``*``, ``~~`` around the wrong ones. Rather than make
a person rewrite their file, a second notation is accepted: options with no
checkboxes at all, plus one ``Answer:``/``Correct:`` line per question, giving
letter, number or text. The two cannot be mixed inside one question — doing so
is an error, not a guess.

**Nothing is guessed silently.** A question with no marked answer, two marked
alternatives in a single-answer file, an answer index outside the option list,
or an option list with a duplicate — each is reported with the line number and
skipped, while the rest of the file still imports. At two hundred questions a
single typo must not throw the batch away, and a question with the wrong answer
marked is worse than a question that never arrived.

**The stem can be prose.** ``Q:`` may be followed by free text on the following
lines, so a question that needs a short paragraph, a config snippet or a table
is fine. The stem ends at the first option.
"""
from __future__ import annotations

import re

# "## Q: ..." or "## Question: ..." or "Q1. ..." — the heading is a separator,
# not the question; the text follows it.
_SEP = re.compile(r"^\s*(?:#{2,6}\s*)?(?:Q|Question)\s*\d*\s*[:.)]\s*(.*)$", re.I)
_PLAIN_SEP = re.compile(r"^\s*#{2,6}\s*$")           # a bare "##" also separates
_OPTION = re.compile(r"^\s*[-*+]\s*(.*)$")
_CHECKBOX = re.compile(r"^\[( |x|X)\]\s*(.*)$")
_LETTERED = re.compile(r"^([A-Ha-h])[).]\s*(.*)$")
_NUMBERED = re.compile(r"^(\d{1,2})[).]\s*(.*)$")
_ANSWER = re.compile(r"^\s*(?:answer|correct(?:\s*answer)?|answer\s*key)\s*[:.]\s*(.+)$",
                     re.I)
_FIELD = re.compile(r"^\s*(topic|reference|ref|explanation|why)\s*[:.]\s*(.+)$", re.I)
_RULE = re.compile(r"^\s*(?:-{3,}|={3,}|\*{3,})\s*$")

# Word's Insert-Symbol boxes are what people actually type, so accept them
# alongside " ". One definition, used by the normaliser and by parse_docx —
# keeping two copies is how "✗" once got read as "ticked".
_TICKED = "\u2611\u2612\u2714\u2713"                 # ☑ ☒ ✔ ✓
_UNTICKED = "\u2610\u25A2\u2751\u25FB\u25CB\u274F\u2717\u2718"   # ☐ ▢ ✗ ✘
_BOX_CHARS = _TICKED + _UNTICKED + "[]xX "


class Draft:
    """One question being assembled while the file is read."""

    __slots__ = ("stem", "options", "marked", "why", "topic", "ref",
                 "answer_line", "line_no", "lettered", "numbered")

    def __init__(self, line_no: int, first: str = ""):
        self.stem: list[str] = [first] if first else []
        self.options: list[str] = []
        self.marked: list[int] = []
        self.why: list[str] = []
        self.topic = ""
        self.ref = ""
        self.answer_line = ""
        self.line_no = line_no
        self.lettered = False
        self.numbered = False


def parse(text: str) -> tuple[list[dict], list[dict]]:
    """Read a bank file.

    Returns ``(questions, problems)``. ``problems`` entries carry ``line``,
    ``error`` and the text of the question, so the UI can show exactly what was
    skipped and why.
    """
    text = re.sub(f"[{_TICKED}]", "[x]", text)
    text = re.sub(f"[{_UNTICKED}]", "[ ]", text)

    drafts: list[Draft] = []
    cur: Draft | None = None
    pending_sep = False          # saw a heading, waiting for its text
    stem_open = False            # stem may still take free text lines
    captured_before_first = False

    for i, raw in enumerate(text.splitlines(), start=1):
        line = raw.rstrip()

        # --- separators -------------------------------------------------
        if _RULE.match(line):
            if cur and (cur.options or cur.stem):
                drafts.append(cur)
            cur, pending_sep, stem_open = None, True, False
            captured_before_first = True
            continue

        m = _SEP.match(line)
        if m:
            if cur and (cur.options or cur.stem):
                drafts.append(cur)
            cur = Draft(i, m.group(1).strip())
            pending_sep, stem_open = False, True
            captured_before_first = True
            continue

        if _PLAIN_SEP.match(line):
            if cur and (cur.options or cur.stem):
                drafts.append(cur)
            cur, pending_sep, stem_open = None, True, False
            captured_before_first = True
            continue

        if not captured_before_first:
            continue                      # free text above the first question

        if cur is None:
            continue

        # --- options ----------------------------------------------------
        m = _OPTION.match(line)
        if m:
            stem_open = False
            body = m.group(1).strip()
            box = _CHECKBOX.match(body)
            if box:
                cur.options.append(box.group(2).strip())
                if box.group(1).lower() == "x":
                    cur.marked.append(len(cur.options) - 1)
                continue
            letter = _LETTERED.match(body)
            number = _NUMBERED.match(body)
            if letter:
                cur.lettered = True
                cur.options.append(letter.group(2).strip())
                continue
            if number:
                cur.numbered = True
                cur.options.append(number.group(2).strip())
                continue
            cur.options.append(body)
            continue

        # --- explicit answer line ---------------------------------------
        m = _ANSWER.match(line)
        if m:
            cur.answer_line = m.group(1).strip()
            stem_open = False
            continue

        # --- metadata ---------------------------------------------------
        m = _FIELD.match(line)
        if m:
            key = m.group(1).lower()
            value = m.group(2).strip()
            if key == "topic":
                cur.topic = value
            elif key in ("reference", "ref"):
                cur.ref = value
            else:
                cur.why.append(value)
            stem_open = False
            continue

        stripped = line.strip()
        if not stripped:
            stem_open = False
            continue
        if stripped.startswith(">"):
            cur.why.append(stripped.lstrip("> ").strip())
            stem_open = False
            continue
        if stem_open:
            cur.stem.append(stripped)     # a stem that runs over several lines
            continue
        if cur.options:
            # text after the options that is not a recognised field: append to
            # the explanation rather than lose it
            cur.why.append(stripped)

    if cur and (cur.options or cur.stem):
        drafts.append(cur)

    questions, problems = [], []
    for d in drafts:
        q, err = _finish(d)
        if err:
            problems.append({"line": d.line_no,
                             "error": err,
                             "q": " ".join(d.stem)[:120]})
        else:
            questions.append(q)
    return questions, problems


def _finish(d: Draft) -> tuple[dict | None, str | None]:
    stem = " ".join(d.stem).strip()
    stem = re.sub(r"\s+", " ", stem)
    if not stem:
        return None, "This question has no text."

    options = [o.strip() for o in d.options if o.strip()]
    if len(options) < 2:
        return None, f"Only {len(options)} option(s); a question needs at least two."

    lower = [o.lower() for o in options]
    for o in set(lower):
        if lower.count(o) > 1:
            return None, f"“{options[lower.index(o)]}” appears twice as an option."

    marked = sorted(set(d.marked))
    if marked and d.answer_line:
        return None, ("Both checkboxes and an Answer: line — use one notation per "
                      "question, otherwise it is ambiguous which one counts.")
    if d.answer_line:
        marked, err = _answer_from_line(d.answer_line, options, d)
        if err:
            return None, err
    if not marked:
        return None, ("No answer is marked. Tick the correct option with [x], "
                      "or add a line like “Answer: B”.")
    if any(i < 0 or i >= len(options) for i in marked):
        return None, "The marked answer is not one of the options."

    return {
        "q": stem,
        "options": options,
        "answers": marked,
        "multi": len(marked) > 1,
        "why": " ".join(x.strip() for x in d.why if x.strip()).strip(),
        "topic": d.topic.strip(),
        "ref": d.ref.strip(),
    }, None


def _answer_from_line(text: str, options: list[str], d: Draft) -> tuple[list[int], str | None]:
    """Turn "Answer: B" / "2,4" / "the second one" into option indices."""
    raw = text.strip().rstrip(".")

    # 1. exact option text first: "Answer: Local preference" is unambiguous
    exact = [i for i, o in enumerate(options) if o.lower() == raw.lower()]
    if len(exact) == 1:
        return exact, None

    # 2. a comma/and separated list of letters or numbers
    chunks = [c.strip() for c in re.split(r"[,;/&]|\band\b", raw) if c.strip()]
    picked: list[int] = []
    for chunk in chunks:
        idx = None
        letter = re.fullmatch(r"([A-Ha-h])", chunk.strip("() ").rstrip(")"))
        number = re.fullmatch(r"(\d{1,2})", chunk.strip("() "))
        if letter:
            idx = ord(letter.group(1).lower()) - ord("a")
        elif number:
            idx = int(number.group(1)) - 1
        else:
            # a letter written against a lettered option list is the common case
            m = re.fullmatch(r"[A-Ha-h]", chunk.strip("() "))
            if m:
                idx = ord(chunk.strip("() ").lower()) - ord("a")
        if idx is None:
            # last resort: a unique prefix of one option
            pref = [i for i, o in enumerate(options)
                    if o.lower().startswith(chunk.lower()) and len(chunk) > 2]
            if len(pref) == 1:
                idx = pref[0]
        if idx is None:
            return [], (f"“{text}” does not name one of the options "
                        "(I tried the option text, letters and numbers).")
        if 0 <= idx < len(options):
            picked.append(idx)
        else:
            return [], (f"“{text}” points at option {idx + 1}, but there are "
                        f"only {len(options)}.")
    if not picked:
        return [], f"“{text}” does not name one of the options."
    return sorted(set(picked)), None


# ---------------------------------------------------------------- docx input
def parse_docx(path) -> tuple[list[dict], list[dict]]:
    """Read the same structure out of a Word file.

    Each question is a heading ("Q: ...") and each option is a paragraph,
    numbered-list item or bullet whose text starts with " A)" / "[x]" / "*".
    Word's own list numbering is not used, because a numbered list restarts and
    makes the letters unreliable — the letter is read from the text.
    """
    try:
        from docx import Document
    except ImportError:                                  # pragma: no cover
        raise RuntimeError(
            "Reading .docx question banks needs python-docx. Install it with "
            "`pip install -r requirements.txt`.") from None

    lines: list[str] = []
    for para in Document(path).paragraphs:
        text = para.text.strip()
        if not text:
            continue
        style = (para.style.name or "").lower()
        if style.startswith("heading") or style == "title":
            lines.append(f"## {text}" if text.lower().startswith(("q:", "question")) else text)
        elif re.match(rf"^\s*(?:[-*+]|\d{{1,2}}[).]|[A-Ha-h][).]|[{_TICKED}{_UNTICKED}\[\]])\s*",
                      para.text.strip()):
            # a paragraph that already looks like an option; keep its own prefix
            lines.append(f"- {text}" if not text.lstrip().startswith(("-", "*", "+"))
                         else text)
        else:
            lines.append(text)
    # A Word paragraph is already an option once it carries a bullet, a letter,
    # a number or a checkbox. Anything else in a .docx is prose (the stem, the
    # explanation), so it must NOT be turned into an option.
    text = "\n".join(lines)
    return parse(text)
__KC_EOF_7f3a91__
write_file 'engine/library.py' <<'__KC_EOF_7f3a91__'
"""Your own topics and chapters, kept in a small SQLite database.

The shipped ch19–ch21 chapters live in ``engine/chapters.py`` as Python data.
Anything you write yourself — a topic you name, the chapters you type into it,
the notes for each one — lives here instead, in ``library.db`` next to the app.

Why a database rather than JSON files:

* a chapter is edited in place, and SQLite gives that an atomic transaction;
* deleting a topic removes its chapters in the same transaction, so a crash
  halfway through cannot leave orphans;
* the whole library is one file you can copy, back up or delete.

Every chapter is stored as *both*:

``source_md``   the Markdown you typed — the thing the editor reopens, and the
                thing a re-parse regenerates everything else from;
``payload``     the parsed chapter dict (sections, sub-headings, diagrams).

Keeping the payload means a chapter renders even if the parser changes shape,
and keeping the Markdown means editing never has to reverse-engineer structure
out of the rendered form. Imported PDF chapters have no Markdown source, so their
payload is stored and their body is read-only; imported Markdown chapters keep
their source and stay fully editable.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import sqlite3
import threading
import time
from contextlib import contextmanager

DB_PATH = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                       "library.db")

_LOCK = threading.RLock()

SCHEMA = """
CREATE TABLE IF NOT EXISTS topics (
    name       TEXT PRIMARY KEY,
    position   INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS chapters (
    id         TEXT PRIMARY KEY,
    topic      TEXT NOT NULL,
    number     INTEGER NOT NULL,
    title      TEXT NOT NULL,
    source_md  TEXT,
    payload    TEXT NOT NULL,
    origin     TEXT NOT NULL DEFAULT 'library',
    position   INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS chapters_topic ON chapters (topic, position);
CREATE TABLE IF NOT EXISTS questions (
    id         TEXT PRIMARY KEY,
    chapter    TEXT NOT NULL,
    q          TEXT NOT NULL,
    options    TEXT NOT NULL,
    answers    TEXT NOT NULL,
    why        TEXT,
    topic      TEXT,
    position   INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS questions_chapter ON questions (chapter, position);
CREATE TABLE IF NOT EXISTS labs (
    id         TEXT PRIMARY KEY,
    chapter    TEXT NOT NULL,
    title      TEXT NOT NULL,
    spec       TEXT NOT NULL,
    created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS labs_chapter ON labs (chapter);
"""


# ------------------------------------------------------------------ plumbing
def _now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


@contextmanager
def connect():
    """A connection with rows as dicts. Commits on success, rolls back on error."""
    conn = sqlite3.connect(DB_PATH, timeout=10)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA foreign_keys = ON")
    try:
        conn.executescript(SCHEMA)
        yield conn
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def _row(r) -> dict:
    return dict(r) if r is not None else None


# --------------------------------------------------------------------- topics
def clean_name(name: str) -> str:
    """Topic names are shown on a tab, so collapse whitespace and trim."""
    return re.sub(r"\s+", " ", (name or "").strip())[:60]


def list_topics() -> list[dict]:
    with connect() as c:
        rows = c.execute(
            "SELECT t.name, t.created_at, t.updated_at,"
            "       (SELECT COUNT(*) FROM chapters WHERE topic = t.name) AS chapters"
            "  FROM topics t ORDER BY t.position, t.name").fetchall()
        return [_row(r) for r in rows]


def get_topic(name: str) -> dict | None:
    with connect() as c:
        return _row(c.execute("SELECT * FROM topics WHERE name = ?",
                              (clean_name(name),)).fetchone())


def create_topic(name: str) -> dict:
    name = clean_name(name)
    if not name:
        raise ValueError("A topic needs a name.")
    with _LOCK, connect() as c:
        if c.execute("SELECT 1 FROM topics WHERE name = ?", (name,)).fetchone():
            raise ValueError(f"You already have a topic called “{name}”.")
        pos = (c.execute("SELECT COALESCE(MAX(position), -1) + 1 FROM topics")
               .fetchone()[0])
        now = _now()
        c.execute("INSERT INTO topics (name, position, created_at, updated_at)"
                  " VALUES (?, ?, ?, ?)", (name, pos, now, now))
        return {"name": name, "created_at": now, "updated_at": now, "chapters": 0}


def rename_topic(old: str, new: str) -> dict:
    old, new = clean_name(old), clean_name(new)
    if not new:
        raise ValueError("A topic needs a name.")
    with _LOCK, connect() as c:
        row = c.execute("SELECT 1 FROM topics WHERE name = ?", (old,)).fetchone()
        if not row:
            raise KeyError(f"There is no topic called “{old}”.")
        if new != old and c.execute("SELECT 1 FROM topics WHERE name = ?",
                                    (new,)).fetchone():
            raise ValueError(f"You already have a topic called “{new}”.")
        now = _now()
        c.execute("UPDATE topics SET name = ?, updated_at = ? WHERE name = ?",
                  (new, now, old))
        c.execute("UPDATE chapters SET topic = ? WHERE topic = ?", (new, old))
        return {"name": new, "renamed_from": old}


def delete_topic(name: str) -> list[str]:
    """Delete a topic and its chapters. Returns the deleted chapter ids."""
    name = clean_name(name)
    with _LOCK, connect() as c:
        ids = [r[0] for r in c.execute(
            "SELECT id FROM chapters WHERE topic = ?", (name,)).fetchall()]
        got = c.execute("DELETE FROM topics WHERE name = ?", (name,)).rowcount
        if not got and not ids:
            raise KeyError(f"There is no topic called “{name}”.")
        c.execute("DELETE FROM chapters WHERE topic = ?", (name,))
        for cid in ids:
            c.execute("DELETE FROM labs WHERE chapter = ?", (cid,))
        return ids


# ------------------------------------------------------------------- chapters
def _next_number(c, topic: str) -> int:
    got = c.execute("SELECT COALESCE(MAX(number), 0) + 1 FROM chapters WHERE topic = ?",
                    (topic,)).fetchone()[0]
    return int(got)


def _next_position(c, topic: str) -> int:
    got = c.execute("SELECT COALESCE(MAX(position), -1) + 1 FROM chapters WHERE topic = ?",
                    (topic,)).fetchone()[0]
    return int(got)


def _chapter_id(topic: str, title: str, number: int) -> str:
    """Stable-ish, readable, and namespaced so it can never clash with ch19."""
    seed = f"{topic}|{title}|{number}|{time.time()}".encode()
    return "lib" + hashlib.sha1(seed).hexdigest()[:8] + f"-ch{number}"


def add_chapter(topic: str, title: str, markdown: str, build,
                number: int | None = None, origin: str = "library") -> dict:
    """Store a chapter. ``build(title, markdown)`` returns the parsed payload.

    The callback keeps parsing in :mod:`engine.mdimport` where it belongs, so
    this module stays about storage.
    """
    topic = clean_name(topic)
    title = (title or "").strip()
    if not title:
        raise ValueError("A chapter needs a title.")
    with _LOCK, connect() as c:
        if not c.execute("SELECT 1 FROM topics WHERE name = ?", (topic,)).fetchone():
            raise KeyError(f"There is no topic called “{topic}”.")
        num = int(number) if number is not None else _next_number(c, topic)
        cid = _chapter_id(topic, title, num)
        payload = build(title, markdown)
        now = _now()
        c.execute(
            "INSERT INTO chapters (id, topic, number, title, source_md, payload,"
            "                      origin, position, created_at, updated_at)"
            " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (cid, topic, num, title, markdown, json.dumps(payload), origin,
             _next_position(c, topic), now, now))
    # read it back only once the insert is committed: get_chapter opens its own
    # connection and would see nothing inside this transaction
    return get_chapter(cid)


def update_chapter(cid: str, title: str | None = None, markdown: str | None = None,
                   number: int | None = None, build=None) -> dict:
    with _LOCK, connect() as c:
        row = _row(c.execute("SELECT * FROM chapters WHERE id = ?", (cid,)).fetchone())
        if not row:
            raise KeyError(f"There is no chapter called {cid}.")
        new_title = (title or row["title"]).strip() or row["title"]
        new_md = row["source_md"] if markdown is None else markdown
        new_num = int(number) if number is not None else row["number"]
        payload = row["payload"]
        # Only re-parse when the text actually changed, or when the title did
        # and there is no Markdown to re-parse (imported PDF chapters).
        if build is not None and (markdown is not None or new_title != row["title"]):
            if new_md is not None:
                payload = json.dumps(build(new_title, new_md))
            else:
                # no source: keep the parsed body, just refresh the title
                body = json.loads(payload)
                body["title"] = new_title
                payload = json.dumps(body)
        c.execute(
            "UPDATE chapters SET title = ?, source_md = ?, number = ?, payload = ?,"
            "                    updated_at = ? WHERE id = ?",
            (new_title, new_md, new_num, payload, _now(), cid))
    return get_chapter(cid)


def delete_chapter(cid: str) -> dict:
    with _LOCK, connect() as c:
        row = _row(c.execute("SELECT * FROM chapters WHERE id = ?", (cid,)).fetchone())
        if not row:
            raise KeyError(f"There is no chapter called {cid}.")
        c.execute("DELETE FROM chapters WHERE id = ?", (cid,))
        c.execute("DELETE FROM labs WHERE chapter = ?", (cid,))
        return row


def get_chapter(cid: str) -> dict | None:
    with connect() as c:
        return _row(c.execute("SELECT * FROM chapters WHERE id = ?", (cid,)).fetchone())


def list_chapters(topic: str | None = None) -> list[dict]:
    with connect() as c:
        if topic is None:
            rows = c.execute("SELECT * FROM chapters ORDER BY topic, position, number")
        else:
            rows = c.execute("SELECT * FROM chapters WHERE topic = ?"
                             " ORDER BY position, number", (clean_name(topic),))
        return [_row(r) for r in rows]


def payload_of(row: dict) -> dict:
    """The stored chapter dict, with its stored title/number reapplied."""
    ch = json.loads(row["payload"])
    ch["id"] = row["id"]
    ch["title"] = row["title"]
    ch["number"] = row["number"]
    ch["tab"] = row["topic"]
    ch["imported"] = True          # deletable + editable, unlike ch19–ch21
    ch["editable"] = row["source_md"] is not None
    ch.setdefault("part", "My library")
    ch.setdefault("source", "My library")
    ch.setdefault("exam_topics", [])
    ch.setdefault("lab_ids", [])
    ch.setdefault("summary", [])
    return ch


def import_payload(topic: str, payload: dict, source_md: str | None = None,
                   origin: str = "import") -> dict:
    """Store an already-parsed chapter (what /api/import produces)."""
    topic = clean_name(topic)
    with _LOCK, connect() as c:
        if not c.execute("SELECT 1 FROM topics WHERE name = ?", (topic,)).fetchone():
            now = _now()
            pos = c.execute("SELECT COALESCE(MAX(position), -1) + 1 FROM topics"
                            ).fetchone()[0]
            c.execute("INSERT INTO topics (name, position, created_at, updated_at)"
                      " VALUES (?, ?, ?, ?)", (topic, pos, now, now))
        stripped = _jsonable(payload)
        cid = payload["id"]
        c.execute(
            "INSERT OR REPLACE INTO chapters (id, topic, number, title, source_md,"
            "        payload, origin, position, created_at, updated_at)"
            " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (cid, topic, int(payload.get("number") or 1), payload["title"],
             source_md, json.dumps(stripped), origin,
             _next_position(c, topic), _now(), _now()))
    return get_chapter(cid)


def _jsonable(obj):
    if isinstance(obj, dict):
        return {k: _jsonable(v) for k, v in obj.items() if not callable(v)}
    if isinstance(obj, (list, tuple)):
        return [_jsonable(v) for v in obj]
    return obj


# ------------------------------------------------------------------ questions
def add_question(chapter: str, q: str, options: list[str], answers: list[int],
                 why: str = "", topic: str = "") -> dict:
    """Store a question someone wrote by hand for a chapter.

    ``answers`` holds one or more option indices, so a multiple-answer question
    is stored the same way a single-answer one is.
    """
    q = (q or "").strip()
    options = [(o or "").strip() for o in (options or [])]
    options = [o for o in options if o]
    answers = sorted({int(a) for a in (answers or [])
                      if isinstance(a, int) or str(a).isdigit()})
    if not q:
        raise ValueError("A question needs some text.")
    if len(options) < 2:
        raise ValueError("Give at least two answer options.")
    # Two identical options give the answer away: "Weight" cannot be right if
    # the same string appears twice.
    _seen_opt = set()
    for o in options:
        if o.lower() in _seen_opt:
            raise ValueError("Give two different answer options — "
                             f"“{o}” appears twice.")
        _seen_opt.add(o.lower())
    if not answers:
        raise ValueError("Mark which option is correct.")
    if any(a < 0 or a >= len(options) for a in answers):
        raise ValueError("The correct answer must be one of the options.")
    with _LOCK, connect() as c:
        # No chapter row is required. The built-in chapters (ch19–ch21) live in
        # code, not in this table, and the whole point of a hand-written
        # question is that it works on any chapter you can open. The caller
        # (app.py) is what knows the chapter exists; it 404s before we get here.
        pos = c.execute("SELECT COALESCE(MAX(position), -1) + 1 FROM questions"
                        " WHERE chapter = ?", (chapter,)).fetchone()[0]
        qid = "uq" + hashlib.sha1(f"{chapter}|{q}|{time.time()}".encode()).hexdigest()[:10]
        now = _now()
        c.execute("INSERT INTO questions (id, chapter, q, options, answers, why, topic,"
                  "        position, created_at, updated_at)"
                  " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                  (qid, chapter, q, json.dumps(options), json.dumps(answers),
                   why.strip(), topic.strip(), pos, now, now))
    return get_question(qid)


def add_questions(chapter: str, items: list[dict],
                  skip_duplicates: bool = True) -> dict:
    """Store many questions for one chapter in a single transaction.

    Each item is what :func:`engine.qbank.parse` produces: ``q``, ``options``,
    ``answers``, and optional ``why``/``topic``/``multi``. Validation is the same
    as :func:`add_question` — this does not take a shortcut, because 200
    questions imported unchecked is 200 chances to ship a wrong answer key.

    Already-present questions (same chapter, same text, case and spacing
    ignored) are skipped by default. Importing the same file twice is a common
    accident, and silently doubling a bank is worse than a no-op.

    Returns ``{"added": [...], "skipped": [...], "errors": [...]}``. A bad item
    does not roll back the good ones: at this size, refusing the whole file
    because question 147 has a typo helps nobody.
    """
    added, skipped, errors = [], [], []
    with _LOCK, connect() as c:
        existing = {r["q"].strip().lower() for r in
                    c.execute("SELECT q FROM questions WHERE chapter = ?",
                              (chapter,)).fetchall()}
        pos = c.execute("SELECT COALESCE(MAX(position), -1) + 1 FROM questions"
                        " WHERE chapter = ?", (chapter,)).fetchone()[0]
        now = _now()
        for index, item in enumerate(items):
            text = (item.get("q") or "").strip()
            options = [(o or "").strip() for o in (item.get("options") or [])]
            options = [o for o in options if o]
            answers = sorted({int(a) for a in (item.get("answers") or [])
                              if isinstance(a, int) or str(a).isdigit()})
            try:
                if not text:
                    raise ValueError("A question needs some text.")
                if len(options) < 2:
                    raise ValueError("Give at least two answer options.")
                seen = set()
                for o in options:
                    if o.lower() in seen:
                        raise ValueError(f"“{o}” appears twice as an option.")
                    seen.add(o.lower())
                if not answers:
                    raise ValueError("Mark which option is correct.")
                if any(a < 0 or a >= len(options) for a in answers):
                    raise ValueError("The correct answer must be one of the options.")
            except ValueError as exc:
                errors.append({"q": text[:120], "error": str(exc)})
                continue

            key = text.lower()
            if key in existing:
                if skip_duplicates:
                    skipped.append({"q": text[:120], "reason": "already in this chapter"})
                    continue
            qid = "uq" + hashlib.sha1(
                f"{chapter}|{text}|{time.time()}|{index}".encode()).hexdigest()[:10]
            c.execute("INSERT INTO questions (id, chapter, q, options, answers, why,"
                      "        topic, position, created_at, updated_at)"
                      "        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                      (qid, chapter, text, json.dumps(options), json.dumps(answers),
                       (item.get("why") or "").strip(),
                       (item.get("topic") or "").strip(), pos, now, now))
            existing.add(key)
            pos += 1
            added.append({"id": qid, "q": text[:120]})
    return {"added": added, "skipped": skipped, "errors": errors}


def get_question(qid: str) -> dict | None:
    with connect() as c:
        row = _row(c.execute("SELECT * FROM questions WHERE id = ?", (qid,)).fetchone())
    return _question_out(row) if row else None


def _question_out(row: dict) -> dict:
    out = dict(row)
    out["options"] = json.loads(out["options"])
    out["answers"] = json.loads(out["answers"])
    out["kind"] = "authored"          # reads as a hand-written question
    out["mine"] = True                # marks it as user-added in the UI
    # The UI renders radios or checkboxes from `multi`, so it has to be present
    # on every question, not only the ones with several answers.
    out["multi"] = len(out["answers"]) > 1
    return out


def list_questions(chapter: str | None = None) -> list[dict]:
    with connect() as c:
        if chapter is None:
            rows = c.execute("SELECT * FROM questions ORDER BY chapter, position").fetchall()
        else:
            rows = c.execute("SELECT * FROM questions WHERE chapter = ?"
                             " ORDER BY position", (chapter,)).fetchall()
    return [_question_out(_row(r)) for r in rows]


def update_question(qid: str, **fields) -> dict:
    with _LOCK, connect() as c:
        row = _row(c.execute("SELECT * FROM questions WHERE id = ?", (qid,)).fetchone())
        if not row:
            raise KeyError(f"There is no question called {qid}.")
        q = (fields.get("q") or row["q"]).strip()
        options = fields.get("options")
        options = ([str(o).strip() for o in options if str(o).strip()]
                   if options is not None else json.loads(row["options"]))
        answers = fields.get("answers")
        answers = (sorted({int(a) for a in answers}) if answers is not None
                   else json.loads(row["answers"]))
        if not q:
            raise ValueError("A question needs some text.")
        if len(options) < 2:
            raise ValueError("Give at least two answer options.")
        if len({o.lower() for o in options}) != len(options):
            raise ValueError("Give two different answer options.")
        if not answers or any(a < 0 or a >= len(options) for a in answers):
            raise ValueError("Mark which option is correct.")
        c.execute("UPDATE questions SET q = ?, options = ?, answers = ?, why = ?,"
                  "       topic = ?, updated_at = ? WHERE id = ?",
                  (q, json.dumps(options), json.dumps(answers),
                   (fields.get("why") or row["why"] or "").strip(),
                   (fields.get("topic") or row["topic"] or "").strip(),
                   _now(), qid))
    return get_question(qid)


def delete_question(qid: str) -> dict:
    with _LOCK, connect() as c:
        row = _row(c.execute("SELECT * FROM questions WHERE id = ?", (qid,)).fetchone())
        if not row:
            raise KeyError(f"There is no question called {qid}.")
        c.execute("DELETE FROM questions WHERE id = ?", (qid,))
    return _question_out(row)


def questions_for(chapter: str) -> list[dict]:
    """The user's own questions for a chapter, in the shape questions.py wants."""
    out = []
    for row in list_questions(chapter):
        item = {"q": row["q"], "options": row["options"], "answer": row["answers"][0],
                "why": row.get("why") or "Added by you.",
                "topic": row.get("topic") or "My questions",
                "kind": "authored", "id": row["id"], "mine": True,
                "chapter": chapter}
        if len(row["answers"]) > 1:
            item["answers"] = row["answers"]
            item["multi"] = True
        out.append(item)
    return out


def stats() -> dict:
    """What the database holds — shown in the UI footer."""
    with connect() as c:
        topics = c.execute("SELECT COUNT(*) FROM topics").fetchone()[0]
        chaps = c.execute("SELECT COUNT(*) FROM chapters").fetchone()[0]
        qs = c.execute("SELECT COUNT(*) FROM questions").fetchone()[0]
    return {"topics": topics, "chapters": chaps, "questions": qs,
            "path": os.path.basename(DB_PATH),
            "bytes": os.path.getsize(DB_PATH) if os.path.exists(DB_PATH) else 0}


# ----------------------------------------------------------------------- labs
# Labs written in Markdown (engine/labmd.py). Only plain data is stored; the
# callables are rebuilt from it on demand, so nothing here needs migrating when
# the grader changes.
def add_labs(chapter: str, specs: list[dict], replace: bool = True) -> dict:
    """Store parsed lab specs for a chapter. A lab with the same title replaces
    the old one (re-importing an edited file updates it)."""
    added, updated = [], []
    with _LOCK, connect() as c:
        for spec in specs:
            lid = f"my-{hashlib.sha1(chapter.encode()).hexdigest()[:6]}-{spec['slug']}"
            exists = c.execute("SELECT 1 FROM labs WHERE id = ?", (lid,)).fetchone()
            if exists and not replace:
                continue
            c.execute("INSERT OR REPLACE INTO labs (id, chapter, title, spec, created_at) "
                      "VALUES (?,?,?,?,?)",
                      (lid, chapter, spec["title"], json.dumps(spec), _now()))
            (updated if exists else added).append({"id": lid, "title": spec["title"]})
    return {"added": added, "updated": updated}


def list_labs(chapter: str | None = None) -> list[dict]:
    with connect() as c:
        if chapter:
            rows = c.execute("SELECT * FROM labs WHERE chapter = ? ORDER BY created_at, id",
                             (chapter,)).fetchall()
        else:
            rows = c.execute("SELECT * FROM labs ORDER BY created_at, id").fetchall()
    return [{"id": r["id"], "chapter": r["chapter"], "title": r["title"],
             "spec": json.loads(r["spec"])} for r in rows]


def get_lab(lab_id: str) -> dict | None:
    with connect() as c:
        r = c.execute("SELECT * FROM labs WHERE id = ?", (lab_id,)).fetchone()
    return None if r is None else {"id": r["id"], "chapter": r["chapter"],
                                   "title": r["title"], "spec": json.loads(r["spec"])}


def delete_lab(lab_id: str) -> dict:
    with _LOCK, connect() as c:
        row = c.execute("SELECT * FROM labs WHERE id = ?", (lab_id,)).fetchone()
        if not row:
            raise KeyError(f"There is no lab called {lab_id}.")
        c.execute("DELETE FROM labs WHERE id = ?", (lab_id,))
        return {"id": lab_id, "chapter": row["chapter"], "title": row["title"]}
__KC_EOF_7f3a91__
write_file 'engine/mdimport.py' <<'__KC_EOF_7f3a91__'
"""Import a chapter from Markdown.

Markdown is the *recommended* input for importing. A PDF has to be reverse
engineered — font sizes, margins, running headers, diagram labels that look like
headings — and a chapter full of ASCII topology diagrams (``+-----+``, ``|``,
``[ R1 ]``) poisons any typographic guess. Markdown states its structure
explicitly, so the parse is exact:

    # Chapter title            -> chapter
    ## Section                 -> level 1 note
    ### Sub-section            -> level 2, nested under the section
    #### Deeper                -> level 3, nested
    ```...```, tables, indented code blocks
                               -> kept verbatim as a diagram/preformatted block,
                                  never mistaken for a heading
    - item / * item / 1. item  -> bullet in the node's detail list
    > quote                    -> detail bullet
    plain paragraph            -> body prose

Paragraphs are then split into `body` (the plain explanation), `detail` (the
remaining points) and `keys` (the short, fact-like lines), which is exactly the
shape `engine/chapters.py` uses, so an imported chapter renders and quizzes
through the same code path as the shipped ones.
"""
from __future__ import annotations

import hashlib
import random
import re

from .pdfimport import ImportReport, _walk

# ---------------------------------------------------------------- block model
FENCE = re.compile(r"^\s*(```|~~~)")
ATX = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
SETEXT = re.compile(r"^\s*(=+|-{2,})\s*$")
BULLET = re.compile(r"^\s{0,3}(?:[-*+]|\d+[.)])\s+(.*)$")
QUOTE = re.compile(r"^\s{0,3}>\s?(.*)$")
TABLE_ROW = re.compile(r"^\s*\|.*\|\s*$")
HRULE = re.compile(r"^\s*(?:\*\s*){3,}$|^\s*(?:-\s*){3,}$|^\s*(?:_\s*){3,}$")

# lines that are diagram ASCII or indented code: never headings, never prose
ASCII_ART = re.compile(r"^\s*(?:[|+\-=/\\<>^v*#.()\[\]{}:_s'`~]{3,}|\[[^\]]*\]|\|.*)$")


def _strip_md(text: str) -> str:
    """Drop inline markup so headings and prose read cleanly in the UI."""
    t = text.strip()
    t = re.sub(r"!\[([^\]]*)\]\([^)]*\)", r"\1", t)      # image -> alt
    t = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", t)       # link -> text
    t = re.sub(r"(\*\*|__)(.+?)\1", r"\2", t)            # bold
    t = re.sub(r"(?<!\w)([*_])(.+?)\1(?!\w)", r"\2", t)  # italics
    t = t.replace("`", "")
    return re.sub(r"\s+", " ", t).strip()


def _is_furniture(text: str) -> bool:
    """Book front/back matter, or a page header leaked into the export."""
    t = _strip_md(text).lower().rstrip(":")
    if t in {
        "brief", "deep dive", "deep-dive", "what the exam asks for",
        "foundation topics", "review all the key topics",
        "key terms you should know", "command references", "chapter review",
        "summary", "introduction", "objectives", "references",
    }:
        return True
    if t.startswith("do i know this already"):
        return True
    if re.fullmatch(r"page \d+( of \d+)?", t):
        return True
    if re.fullmatch(r"\d{1,4}", t):                      # stray page number
        return True
    return False


class _Node:
    __slots__ = ("heading", "level", "body", "bullets", "blocks")

    def __init__(self, heading: str, level: int):
        self.heading = heading
        self.level = level
        self.body: list[str] = []
        self.bullets: list[str] = []
        self.blocks: list[str] = []                      # verbatim code/diagram


HTML_COMMENT = re.compile(r"<!--.*?-->", re.S)


def _parse(md: str) -> tuple[list[_Node], ImportReport]:
    report = ImportReport(method="markdown")
    # HTML comments are notes to the author, not content: strip them first so a
    # commented-out heading or a header block cannot become a chapter.
    md = HTML_COMMENT.sub("", md)
    lines = md.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    # YAML front matter at the top of a file (--- key: value ---) is metadata
    if lines and lines[0].strip() == "---":
        for j in range(1, min(len(lines), 40)):
            if lines[j].strip() == "---":
                lines = lines[j + 1:]
                break

    nodes: list[_Node] = []
    current: _Node | None = None
    fence: str | None = None
    code_buf: list[str] = []
    para: list[str] = []
    prev_text = ""

    def flush_para():
        nonlocal para
        if para and current is not None:
            joined = _strip_md(" ".join(para))
            if joined:
                current.body.append(joined)
        para = []

    def flush_code():
        nonlocal code_buf
        if code_buf and current is not None:
            block = "\n".join(code_buf).rstrip("\n")
            if block.strip():
                current.blocks.append(block)
        code_buf = []

    i = 0
    while i < len(lines):
        raw = lines[i]
        line = raw.rstrip("\n")

        # ---- fenced code: capture verbatim, never look inside for headings
        m = FENCE.match(line)
        if m:
            if fence is None:
                flush_para()
                fence = m.group(1)
            elif line.strip().startswith(fence):
                flush_code()
                fence = None
            else:
                code_buf.append(line)
            i += 1
            continue
        if fence is not None:
            code_buf.append(line)
            i += 1
            continue

        # ---- blank line ends a paragraph
        if not line.strip():
            flush_para()
            prev_text = ""
            i += 1
            continue

        # ---- ATX heading
        h = ATX.match(line)
        if h:
            flush_para()
            level = len(h.group(1))
            title = _strip_md(h.group(2))
            if title and not _is_furniture(title):
                current = _Node(title, level)
                nodes.append(current)
            i += 1
            continue

        # ---- setext heading: the PREVIOUS line is the title, this one is the
        #      ==== / ---- underline. The title line is still sitting in `para`
        #      because no blank line has arrived yet, so consume it from there.
        s = SETEXT.match(line)
        if s and len(para) == 1 and len(para[0]) <= 90:
            title = _strip_md(para[0])
            para = []
            level = 1 if line.strip().startswith("=") else 2
            if title and not _is_furniture(title):
                current = _Node(title, level)
                nodes.append(current)
            i += 1
            continue
        if HRULE.match(line):
            flush_para()
            i += 1
            continue

        # ---- verbatim block: a table, an ASCII diagram, or indented code
        if TABLE_ROW.match(line) or (raw.startswith("    ") and current is not None):
            flush_para()
            buf = []
            while i < len(lines) and lines[i].strip() and (
                    TABLE_ROW.match(lines[i]) or lines[i].startswith("    ")):
                buf.append(lines[i])
                i += 1
            flush_code_buf(buf, current)
            continue

        # ---- bullets and quotes become detail
        b = BULLET.match(line)
        if b:
            flush_para()
            item = _strip_md(b.group(1))
            if item and current is not None:
                current.bullets.append(item)
            i += 1
            continue
        q = QUOTE.match(line)
        if q:
            flush_para()
            item = _strip_md(q.group(1))
            if item and current is not None:
                current.bullets.append(item)
            i += 1
            continue

        # ---- ASCII diagram block: three or more art lines in a row
        if current is not None and ASCII_ART.match(line):
            look = i
            art = []
            while look < len(lines) and lines[look].strip() and (
                    ASCII_ART.match(lines[look]) or not _looks_prose(lines[look])):
                art.append(lines[look])
                look += 1
            if len(art) >= 2:
                flush_para()
                flush_code_buf(art, current)
                i = look
                continue

        # ---- ordinary prose
        para.append(line.strip())
        prev_text = line.strip()
        i += 1

    flush_para()
    flush_code()

    if not nodes:
        report.warnings.append(
            "No Markdown headings found. Use # for the chapter, ## for sections "
            "and ### for sub-sections — see PDF_FORMAT_GUIDE.md.")
    return nodes, report


def _looks_prose(line: str) -> bool:
    t = line.strip()
    return bool(re.search(r"[a-z]{3,}\s+[a-z]{3,}\s+[a-z]{3,}", t, re.I))


def flush_code_buf(buf, current):
    if current is not None and buf:
        block = "\n".join(buf).rstrip()
        if block.strip():
            current.blocks.append(block)


# ---------------------------------------------------------------- node build
def _split_prose(node: _Node) -> dict:
    """body = the plain explanation; detail = the rest; keys = short facts."""
    paras = [p for p in node.body if p]
    body = paras[0] if paras else ""
    detail: list[str] = []

    for p in paras[1:]:
        detail.extend(_sentences(p))

    detail.extend(node.bullets)

    keys = []
    for item in list(detail):
        # a short, fact-like line makes a better chip than a full sentence
        if len(item) <= 70 and not item.endswith((".", "?", "!")) or len(item) <= 42:
            keys.append(item.rstrip("."))
    keys = _dedupe(keys)[:8]
    detail = [d for d in detail if d not in keys]

    if not body and detail:
        body = detail.pop(0)
    if not body:
        body = f"This heading is covered in this chapter: {node.heading}."
    return {"body": body, "detail": _dedupe(detail), "keys": keys}


def _sentences(text: str, limit: int = 8) -> list[str]:
    parts = re.split(r"(?<=[.!?])\s+(?=[A-Z0-9\[(])", text)
    return [p.strip() for p in parts if len(p.strip()) > 20][:limit]


def _dedupe(items):
    seen, out = set(), []
    for it in items:
        k = it.lower().strip()
        if k and k not in seen:
            seen.add(k)
            out.append(it)
    return out


def _mk(heading: str, data: dict, blocks=None) -> dict:
    return {
        "heading": heading,
        "body": data["body"],
        "keys": data["keys"],
        "detail": data["detail"],
        "deep": [],
        "blocks": blocks or [],
    }


def build_chapters(md: str, fallback_title: str = "Imported document"):
    """Markdown -> (chapters, ImportReport), shaped exactly like chapters.py."""
    raw_nodes, report = _parse(md)
    report.words = len(md.split())
    if not raw_nodes:
        return [], report

    # level 1 headings start chapters; if there are none, everything is one
    h1 = [n for n in raw_nodes if n.level == 1]
    if h1:
        groups: list[list[_Node]] = []
        for n in raw_nodes:
            if n.level == 1:
                groups.append([n])
            elif groups:
                groups[-1].append(n)
        multi = len(groups) > 1
    else:
        groups = [raw_nodes]
        multi = False

    chapters = []
    for gi, group in enumerate(groups, start=1):
        title_node = group[0] if group[0].level == 1 else None
        title = title_node.heading if title_node else fallback_title
        rest = group[1:] if title_node else group
        number = gi
        # A title with no sub-headings is still a chapter: its prose belongs to
        # the title itself, so give it one synthetic node.
        if not rest and title_node:
            rest = [_Node(title, 2)]
            rest[0].body = list(title_node.body)
            rest[0].bullets = list(title_node.bullets)
            rest[0].blocks = list(title_node.blocks)
        ch = _assemble(title, number, rest, fallback_title)
        if ch:
            chapters.append(ch)

    report.chapters = len(chapters)
    allnodes = [n for c in chapters for n in _walk(c["summary"])]
    report.headings = len(allnodes)
    report.sub_headings = len(allnodes) - sum(len(c["summary"]) for c in chapters)
    if multi:
        report.notes.append(
            f"Found {len(chapters)} level-1 headings, so each became its own chapter.")
    else:
        report.notes.append(
            "No level-1 headings, so the whole file was imported as one chapter.")
    if any(n.get("blocks") for c in chapters for n in _walk(c["summary"])):
        report.notes.append(
            "Diagram / code blocks were kept verbatim and shown as preformatted text.")
    return chapters, report


def _assemble(title: str, number: int, nodes: list[_Node], fallback: str) -> dict | None:
    # Nest by heading level, flattening gaps so a level-4 under a level-2 still
    # lands under the level-2 rather than floating loose.
    used = sorted({n.level for n in nodes})
    remap = {lvl: i + 1 for i, lvl in enumerate(used)} if used else {}

    top: list[dict] = []
    stack: list[tuple[int, dict]] = []
    for n in nodes:
        lvl = remap[n.level]
        node = _mk(n.heading, _split_prose(n), n.blocks)
        while stack and stack[-1][0] >= lvl:
            stack.pop()
        if stack:
            stack[-1][1]["deep"].append(node)
        else:
            top.append(node)
        stack.append((lvl, node))

    if not top:
        return None

    return {
        "id": f"ch{number}", "number": number, "title": title,
        "part": "Imported", "tab": "Imported", "source": "Imported Markdown",
        "exam_topics": [], "summary": top, "lab_ids": [], "imported": True,
    }


def build_one(title: str, md: str, fallback: str = "My chapter") -> dict:
    """One chapter's worth of Markdown -> the chapter dict the app renders.

    This is the editor's parser. It accepts the same input as a bulk import but
    never splits on level-1 headings: whatever the author typed is *this*
    chapter. A leading ``#`` line, if present, is treated as the chapter title
    and stripped from the body so it does not become a duplicate section.
    """
    md = md or ""
    raw_nodes, _report = _parse(md)
    if raw_nodes and raw_nodes[0].level == 1:
        title = raw_nodes[0].heading or title
        raw_nodes = raw_nodes[1:]
    if not raw_nodes or all(not (n.body or n.bullets or n.blocks) for n in raw_nodes):
        # No headings at all: put the prose under one card of its own so the
        # chapter still renders instead of coming out empty. ``_parse`` keeps
        # heading-less prose on a synthetic level-0 node, so re-read it here.
        prose = "\n\n".join(p.strip() for p in re.split(r"\n\s*\n", md) if p.strip())
        seeded = _Node(title or fallback, 2)
        seeded.body = [prose] if prose else []
        raw_nodes = [seeded]

    built = _assemble(title or fallback, 1, raw_nodes, fallback)
    if not built:
        built = {"summary": []}
    out = {
        "id": "ch1", "number": 1, "title": title or fallback,
        "part": "My library", "tab": "My library", "source": "My library",
        "exam_topics": [], "summary": built["summary"], "lab_ids": [],
        "imported": True,
    }
    return out


# ------------------------------------------------------------------ one-shot
def import_markdown(raw: bytes | str, fallback_title: str = "Uploaded document") -> dict:
    """Markdown bytes -> chapters + drafted quizzes + a lab plan."""
    from .pdfimport import _lab_templates_for, questions_from_nodes

    text = raw.decode("utf-8", "replace") if isinstance(raw, bytes) else raw
    chapters, report = build_chapters(text, fallback_title)
    token = hashlib.sha1(text.encode("utf-8", "replace")[:4096]).hexdigest()[:8]
    for ch in chapters:
        ch["id"] = f"imp{token}-{ch['id']}"
        ch["doc"] = fallback_title
        ch["tab"] = fallback_title[:28]

    questions, lab_plan = {}, {}
    for ch in chapters:
        # markdown gives us enough structure for real questions; fall back to
        # the generic "which sentence belongs here" draft only if none emerge
        qs = draft_questions(ch) or questions_from_nodes([ch])
        questions[ch["id"]] = qs
        lab_plan[ch["id"]] = list(_lab_templates_for(ch, qs))
    return {
        "chapters": chapters,
        "questions": questions,
        "lab_plan": lab_plan,
        "report": report.as_dict(),
        "token": token,
    }


# --------------------------------------------------------------- better quiz
# A markdown source is structured enough to draft *real* questions instead of
# "which sentence belongs to this heading". Three patterns cover most textbook
# prose: a term defined in a sentence, a number stated in a sentence, and a list
# whose members are all the answer.
DEF_PATTERNS = [
    re.compile(r"^(?P<term>[A-Z][\w ()/.,'\-]{2,60}?)\s+(?:is|are)\s+(?P<def>.{20,200})$"),
    re.compile(r"^(?P<term>[A-Z][\w ()/.,'\-]{2,60}?)\s+operates\s+(?P<def>.{20,200})$"),
    re.compile(r"^(?P<term>[A-Z][\w ()/.,'\-]{2,60}?)\s+(?:refers to|means)\s+(?P<def>.{20,200})$"),
]
NUM_PATTERN = re.compile(r"\b(?:port|AD|TTL|distance|sessions?|routers?|hops?)\D{0,24}?(\d{1,5})", re.I)


def _clean_term(t: str) -> str:
    t = t.strip(" ,;:-")
    t = re.sub(r"^(?:the|a|an)\s+", "", t, flags=re.I)
    return t


def _sentences_of(node: dict) -> list[str]:
    out = []
    for text in [node.get("body") or ""] + list(node.get("detail") or []):
        out.extend(p.strip() for p in re.split(r"(?<=[.!?])\s+(?=[A-Z0-9])", text) if len(p.strip()) > 30)
    return out


def draft_questions(chapter: dict, max_q: int = 12) -> list[dict]:
    """Draft multiple-choice questions from a chapter's own prose and lists."""
    rng = random.Random(f"mq-{chapter['id']}")
    nodes = [n for n in _walk(chapter["summary"]) if _usable(n)]
    pool_sentences = [s for n in nodes for s in _sentences_of(n)]
    if not pool_sentences:
        return []

    out: list[dict] = []
    n = 0

    # 1. definitions: "X is ..." -> which of these describes X?
    for node in nodes:
        for sent in _sentences_of(node):
            term = definition_term(sent)
            if not term:
                continue
            wrong = _other_sentences(pool_sentences, sent, 3, rng)
            if len(wrong) < 3:
                continue
            out.append(_q(chapter, n, f"Which statement best describes {term}?",
                          [sent] + wrong, sent, node["heading"], "definition"))
            n += 1
            break

    # 2. numbers: "TCP port 179" -> which number?
    for node in nodes:
        for sent in _sentences_of(node):
            m = NUM_PATTERN.search(sent)
            if not m:
                continue
            value = m.group(1)
            others = {str(int(value) + d) for d in (1, 7, 10, 90, 110, 179, 200)}
            others = [o for o in others if o != value]
            rng.shuffle(others)
            opts = [value] + others[:3]
            if len(set(opts)) < 4:
                continue
            out.append(_q(chapter, n, f"According to the chapter: {_blank(sent, value)}",
                          opts, value, node["heading"], "number"))
            n += 1
            break

    # 3. lists: all members are the answer (multi-select when >= 3 items)
    for node in nodes:
        items = [d for d in (node.get("keys") or []) if 2 < len(d) <= 70]
        if len(items) < 3 or len(items) > 5:
            continue
        wrong = _other_sentences(pool_sentences, " ".join(items), 3, rng)
        if len(wrong) < 3:
            continue
        opts = items + wrong
        rng.shuffle(opts)
        answers = sorted(opts.index(i) for i in items)
        out.append({
            "chapter": chapter["id"], "id": f"{chapter['id']}-md{n}",
            "q": f"Which of these belong to \u201c{node['heading']}\u201d? (select all that apply)",
            "options": opts, "answers": answers, "answer": answers[0],
            "why": f"All of these come from \u201c{node['heading']}\u201d.",
            "topic": node["heading"], "kind": "imported", "auto": True, "multi": True,
        })
        n += 1

    rng.shuffle(out)
    return out[:max_q]


def draft_from_notes(chapter: dict, max_q: int = 10) -> list[dict]:
    """Questions that work even when the author wrote only a line or two.

    ``draft_questions`` needs a definition, a number or a list of five bullets
    to build a real multiple choice. Notes someone types by hand are often much
    shorter than that, and an empty quiz under a chapter you just wrote reads
    like a bug. This fallback asks about the one thing every note has — which
    section does a fact belong to — using the chapter's own headings and key
    facts as both the question and the distractors.
    """
    rng = random.Random(f"nq-{chapter['id']}")
    nodes = [n for n in _walk(chapter["summary"]) if (n.get("heading") or "").strip()]
    if not nodes:
        return []
    if len(nodes) == 1:
        return _draft_true_false(chapter, nodes[0], rng, max_q)

    heads = [n["heading"] for n in nodes]
    # Distractors may be other headings or other facts from the chapter; a short
    # note often has only two headings, and one true option still needs three
    # wrong ones to make a four-way multiple choice.
    everything = []
    for node in nodes:
        everything += [f for f in list(node.get("keys") or []) + list(node.get("detail") or [])
                       if 12 < len(f) <= 90]

    out, n = [], 0
    for node in nodes:
        facts = [f for f in list(node.get("keys") or []) + list(node.get("detail") or [])
                 if 12 < len(f) <= 90]
        if not facts:
            body = (node.get("body") or "").strip()
            facts = [x.strip() for x in re.split(r"(?<=[.!?])\s+", body)
                     if 12 < len(x.strip()) <= 90]
        if not facts:
            continue
        fact = rng.choice(facts)
        others = [h for h in heads if h != node["heading"]]
        rng.shuffle(others)
        opts = [node["heading"]] + others[:3]
        if len(opts) < 4:
            extra = [f for f in everything if f != fact and f not in opts]
            rng.shuffle(extra)
            opts += extra[:4 - len(opts)]
        if len(opts) < 4:
            continue
        rng.shuffle(opts)
        out.append({
            "chapter": chapter["id"], "id": f"{chapter['id']}-note{n}",
            "q": f"Under which heading does this belong: \u201c{fact}\u201d?",
            "options": opts, "answer": opts.index(node["heading"]),
            "why": f"That line comes from \u201c{node['heading']}\u201d.",
            "topic": node["heading"], "kind": "imported", "auto": True, "multi": False,
        })
        n += 1
        if n >= max_q:
            break
    return out


def _draft_true_false(chapter: dict, node: dict, rng, max_q: int) -> list[dict]:
    """Last resort for a one-section chapter: is this line from the chapter?

    With one heading there is no "which section" question to ask, so quote the
    chapter's own lines and ask the student to recognise the real ones. Options
    are built from the note's own wording, not invented.
    """
    body = (node.get("body") or "").strip()
    lines = list(node.get("keys") or []) + [s.strip() for s in re.split(r"(?<=[.!?])\s+", body)]
    lines = [x for x in lines if 15 <= len(x) <= 120]
    if len(lines) < 2:
        return []
    # Whole lines make the cleanest options; only split into clauses when a
    # thin chapter has too few of them, because a clause is a giveaway when it
    # is a substring of an option sitting beside it.
    pool_ = list(lines)
    if len(pool_) < 4:
        for line in lines:
            for part in re.split(r",\s+|;\s+|\s+(?:and|but|so)\s+", line):
                part = part.strip(" .")
                if 15 <= len(part) <= 90 and part not in pool_:
                    pool_.append(part)
    seen = set()

    def key(x):
        return re.sub(r"[^a-z0-9]+", "", x.lower())

    asks = list(lines[:max_q])            # never ask about a bare clause
    out = []
    for i, line in enumerate(asks):
        mine = key(line)
        # A distractor must not contain the answer, nor be contained by it:
        # either way the option is a giveaway.
        other = [x for x in pool_
                 if key(x) != mine and mine not in key(x) and key(x) not in mine]
        rng.shuffle(other)
        opts = [line] + other[:3]
        if len(opts) < 4 or mine in seen:
            continue
        seen.add(mine)
        rng.shuffle(opts)
        out.append({
            "chapter": chapter["id"], "id": f"{chapter['id']}-tf{i}",
            "q": f"Which of these comes from \u201c{node['heading']}\u201d?",
            "options": opts, "answer": opts.index(line),
            "why": f"\u201c{line}\u201d is a line from that section.",
            "topic": node["heading"], "kind": "imported", "auto": True, "multi": False,
        })
    return out


# --------------------------------------------------- a bank, not a sampler
# draft_questions() asks one question per heading — good questions, but only a
# handful. These builders use *every* fact in the chapter so a 20-question quiz
# is possible from notes of a single page. Each one is deterministic given a
# seed, so the same notes give a stable bank while a fresh draw still varies.
def _facts(node: dict, _into: list | None = None, _seen: set | None = None) -> list[str]:
    """Every quotable line in one section, including its subsections.

    Notes vary a lot: a bullet list of short facts, one long paragraph, or a mix.
    To build a large bank the extractor takes all three levels — bullets, whole
    sentences, and then the clauses inside long sentences — because a 40-word
    sentence often holds two or three separate testable statements.

    Subsections count too. A chapter written as ``## 2. Scaling iBGP`` holding
    ``### 2.1``, ``### 2.2``, ``### 2.3`` kept all of its material in the
    children, and only the parents' own sparse text was ever mined — which is
    why an added chapter stalled around 50 questions when its text could
    support 129.
    """
    out = _into if _into is not None else []
    seen = _seen if _seen is not None else set()

    def push(text, lo=12, hi=120):
        text = " ".join(text.split()).strip(" .;,-")
        if lo < len(text) <= hi and text.lower() not in seen:
            seen.add(text.lower())
            out.append(text)

    for f in list(node.get("keys") or []) + list(node.get("detail") or []):
        push(f)
    body = (node.get("body") or "").strip()
    for sent in re.split(r"(?<=[.!?])\s+", body):
        push(sent, 20, 140)
    # Clause level: split long sentences on commas/semicolons/"so"/"but". These
    # fragments are useful as search material but read badly as answer options
    # ("it discards the route", "contains its own global ASN."), so they are
    # recorded separately and never offered to the student as a standalone
    # statement.
    whole = list(out)
    for sent in whole:
        if len(sent) <= 90:
            continue
        for part in re.split(r"[,;]\s+|\s+(?:so|but|because|which|while)\s+", sent):
            push(part, 18, 110)
    FRAGMENTS.update(x.lower() for x in out if x not in whole)
    for kid in (node.get("deep") or []):
        _facts(kid, out, seen)
    return out


_BLANK_RE = re.compile(r"____")

_RE_ACRONYM = re.compile(r"^[A-Z]{2,}")
_RE_DIGIT = re.compile(r"\d")
_RE_WORD = re.compile(r"\b[A-Za-z][A-Za-z0-9_.-]{2,}\b")

# Every distinct word in the chapter, collected once per bank build. The cloze
# shape draws distractors from here instead of rescanning the whole chapter for
# each question.
_WORD_BUCKETS: dict[str, list[str]] = {}


# Clauses cut out of longer sentences. They are still facts, but a question that
# shows one as an option reads like a sentence someone truncated — because it is.
FRAGMENTS: set[str] = set()


_FRAGMENT_START = re.compile(
    r"^(?:and|but|so|because|which|while|it|its|they|this|that)\b", re.I)
_STATEMENT_CACHE: dict[str, bool] = {}


def _statement(text: str) -> bool:
    """True when ``text`` can stand on its own as an answer option.

    Memoised: the same facts are tested repeatedly while a bank is built, and
    the check is a string strip plus a regex.
    """
    cached = _STATEMENT_CACHE.get(text)
    if cached is not None:
        return cached
    t = (text or "").strip()
    ok = True
    if t.lower() in FRAGMENTS:
        ok = False
    elif _FRAGMENT_START.match(t):
        ok = False
    elif not t[:1].isupper():
        ok = False
    else:
        ok = len(t) >= 20
    _STATEMENT_CACHE[text] = ok
    return ok


def _numbers(sent: str) -> list[str]:
    return [m.group(0) for m in re.finditer(r"\b\d{1,5}\b", sent)]


def build_question_bank(chapter: dict, max_q: int = 250) -> list[dict]:
    """Generate as many questions as the chapter's own text can support.

    Seven kinds, in rough order of quality:

    1. **definition** — "Which statement best describes eBGP?"
    2. **number** — "... carries BGP over TCP port ____."
    3. **list membership** — "Which of these belong to <heading>?"
    4. **which section** — "Under which heading does this belong?"
    5. **true/false about a fact** — "Is this true of <heading>?"
    6. **which is NOT a fact** — one real fact hidden among three from elsewhere
    7. **cloze** — a key term blanked out of its own sentence

    The bank is deduplicated by question text, so a chapter that supports 30
    distinct questions yields 30 and never pads with repeats.
    """
    rng = random.Random(f"bank-{chapter['id']}")
    nodes = [n for n in _walk(chapter["summary"]) if (n.get("heading") or "").strip()]
    if not nodes:
        return []

    heads = [n["heading"] for n in nodes]
    by_node = {n["heading"]: _facts(n) for n in nodes}
    all_facts = [(h, f) for h in heads for f in by_node[h]]
    # One pass over every fact, reused by every cloze question below. Rebuilding
    # this per question is what made a 250-question bank take 15 seconds.
    _WORD_BUCKETS["all"] = _RE_WORD.findall(" ".join(f for _, f in all_facts))

    seen_q, out = set(), []

    seen_stems = set()

    def add(q, options, answer_index, why, topic, multi=False, answers=None):
        if q in seen_q or len(options) < 3:
            return
        # Two cloze questions with the same stem and different blanks are
        # effectively one question, so compare the stem with the blank removed.
        # This is kept in a set rather than re-derived from every earlier
        # question: the old loop was O(n^2) and dominated the build once a
        # chapter could produce 250 questions.
        stem = _BLANK_RE.sub("", q).strip().lower()
        if stem in seen_stems:
            return
        dupes = {o.lower() for o in options}
        if len(dupes) != len(options):
            return                                   # two identical options
        seen_q.add(q)
        seen_stems.add(stem)
        item = {"chapter": chapter["id"], "id": f"{chapter['id']}-bk{len(out)}",
                "q": q, "options": options, "answer": answer_index,
                "why": why, "topic": topic, "kind": "generated", "auto": True,
                "multi": multi}
        if answers is not None:
            item["answers"] = answers
        out.append(item)

    def distractors(correct, pool, k=3, whole=False):
        """k options from `pool` that are not the answer and not a substring.

        ``whole`` keeps only lines that read as complete statements. When every
        option in a question is a full sentence, one truncated clause among them
        is a giveaway — it is visibly not the same kind of thing.
        """
        c = correct.lower()
        cand = [x for x in pool
                if x.lower() != c and c not in x.lower() and x.lower() not in c]
        if whole:
            cand = [x for x in cand if _statement(x)]
        rng.shuffle(cand)
        return cand[:k]

    # 1. definitions: "X is ..." / "X runs ..." / "X operates ..."
    for node in nodes:
        for sent in by_node[node["heading"]]:
            term = definition_term(sent)
            if not term:
                continue
            wrong = distractors(sent, [f for _, f in all_facts], 3, whole=True)
            if len(wrong) < 3:
                continue
            opts = [sent] + wrong
            rng.shuffle(opts)
            add(f"Which statement best describes {term}?", opts, opts.index(sent),
                f"\u201c{sent}\u201d is the chapter's own description of {term}.",
                node["heading"])
            break

    # 2. numbers: keep the sentence, blank the figure.
    # Mark EVERY figure, not just the first: a sentence holding two numbers is
    # two questions, and blanking only the first wasted half of them.
    for node in nodes:
        for sent in by_node[node["heading"]]:
            for value in _numbers(sent):
                if value not in sent:
                    continue
                pool_n = {str(int(value) + d) for d in (1, 2, 5, 10, 60, 90, 110, 179, 200)}
                pool_n = [x for x in pool_n if x != value]
                rng.shuffle(pool_n)
                opts = [value] + pool_n[:3]
                if len(opts) < 4:
                    continue
                rng.shuffle(opts)
                add(f"According to the chapter: {_blank(sent, value)}", opts,
                    opts.index(value), f"The chapter states {value}.", node["heading"])

    # 3. list membership
    for node in nodes:
        items = [f for f in (node.get("keys") or []) if 3 < len(f) <= 70]
        if not (3 <= len(items) <= 5):
            continue
        wrong = distractors(" ".join(items), [f for _, f in all_facts], 3)
        if len(wrong) < 3:
            continue
        opts = items + wrong
        rng.shuffle(opts)
        idx = sorted(opts.index(i) for i in items)
        add(f"Which of these belong to \u201c{node['heading']}\u201d? (select all that apply)",
            opts, idx[0], f"All of these come from \u201c{node['heading']}\u201d.",
            node["heading"], multi=True, answers=idx)

    # 4. which section does this fact belong to
    if len(heads) >= 2:
        for host, fact in all_facts:
            if len(fact) > 100:
                continue
            others = [h for h in heads if h != host]
            rng.shuffle(others)
            opts = [host] + others[:3]
            if len(opts) < 4:
                continue
            rng.shuffle(opts)
            add(f"Under which heading does this belong: \u201c{fact}\u201d?", opts,
                opts.index(host), f"That line comes from \u201c{host}\u201d.", host)

    # 5. which of these is NOT from this section
    for node in nodes:
        mine = by_node[node["heading"]]
        if len(mine) < 1:
            continue
        foreign = [f for h, f in all_facts if h != node["heading"]]
        if len(foreign) < 3:
            continue
        whole_mine = [f for f in mine if _statement(f)]
        if not whole_mine:
            continue
        keep = whole_mine[0]
        wrong = distractors(keep, foreign, 3, whole=True)
        if len(wrong) < 3:
            continue
        opts = [keep] + wrong
        rng.shuffle(opts)
        add(f"Which of these is NOT part of \u201c{node['heading']}\u201d?", opts,
            opts.index(keep), f"The other three come from elsewhere in the chapter.",
            node["heading"])

    # 6. cloze on a term worth knowing — a protocol name, an acronym, a
    #    hyphenated IOS keyword. Blanking "runs" would test nothing.
    STOP = set("""about above after again against because been before being below
        between both carry carries could does doing down during each either
        every from further having here into itself just like made make many
        more most must only other over same should since some such than that
        their them then there these they this those through under until very
        were what when where which while with within without would your""".split())
    KEYISH = re.compile(r"^(?:[A-Z]{2,}[A-Za-z_.\d-]*|[A-Za-z]+-[A-Za-z-]+"
                        r"|[A-Za-z]*\d[A-Za-z\d./]*)$")
    for host, fact in all_facts:
        words = [w for w in re.findall(r"\b[A-Za-z][A-Za-z0-9_.-]{2,}\b", fact)
                 if w.lower() not in STOP and KEYISH.match(w)]
        if not words:
            continue
        target = rng.choice(words)
        # Distractors should look like the answer: an acronym competes with
        # acronyms, a hyphenated keyword with other keywords. Pulling any word
        # from the chapter gives options like "its" and "prepends", which is a
        # giveaway and tests nothing.
        #
        # The candidate words are bucketed ONCE per chapter rather than
        # rescanned per question: the old version re-ran findall over every fact
        # for every cloze question, which is why a 250-question bank took 15s.
        want_acronym = bool(_RE_ACRONYM.match(target))
        want_hyphen = "-" in target
        want_digit = bool(_RE_DIGIT.search(target))
        pool_words = [w for w in _WORD_BUCKETS["all"]
                      if w.lower() != target.lower() and w.lower() not in STOP
                      and ((_RE_ACRONYM.match(w) and want_acronym) if want_acronym
                           else ("-" in w if want_hyphen
                                 else (_RE_DIGIT.search(w) if want_digit
                                       else w[0].isupper())))]
        seen_w = {target.lower()}
        opts = [target]
        for other in pool_words:
            if other.lower() not in seen_w:
                seen_w.add(other.lower())
                opts.append(other)
            if len(opts) == 4:
                break
        if len(opts) < 4:
            continue
        rng.shuffle(opts)
        blanked = re.sub(rf"\b{re.escape(target)}\b", "____", fact, count=1)
        add(f"Fill the gap: {blanked}", opts, opts.index(target),
            f"The chapter's wording is: \u201c{fact}\u201d", host)

    # 7. pairing: which option correctly pairs two things the chapter mentions
    for host, fact in all_facts:
        halves = re.split(r"\s+(?:uses|is|are|means|carries|runs|requires|"
                          r"gets|leaves|prepends|needs)\s+", fact, maxsplit=1)
        if len(halves) != 2:
            continue
        left, right = halves[0].strip(" .,"), halves[1].strip(" .")
        if not (6 <= len(left) <= 60 and 12 <= len(right) <= 110):
            continue
        want = f"{left} -> {right}"
        wrong_right = distractors(right, [f.split(" -> ")[-1] for f in [] ] or
                                  [r for h, f in all_facts for r in
                                   (re.split(r"\s+(?:uses|is|are|means|carries|runs|requires|"
                                             r"gets|leaves|prepends|needs)\s+", f, maxsplit=1))[1:]],
                                  3)
        if len(wrong_right) < 3:
            continue
        opts = [want] + [f"{left} -> {r}" for r in wrong_right[:3]]
        rng.shuffle(opts)
        add(f"Which pairing is correct?", opts, opts.index(want),
            f"The chapter states: \u201c{fact}\u201d", host)

    # 8. "which of these appears in the section" — the positive twin of shape 5
    for node in nodes:
        mine = by_node[node["heading"]]
        if not mine:
            continue
        foreign = [f for h, f in all_facts if h != node["heading"]]
        if len(foreign) < 3:
            continue
        # the answer itself must read as a statement, or the odd option out is
        # the broken-looking one and the question answers itself
        whole_mine = [f for f in mine if _statement(f)]
        if not whole_mine:
            continue
        keep = whole_mine[0]
        wrong = distractors(keep, foreign, 3, whole=True)
        if len(wrong) < 3:
            continue
        opts = [keep] + wrong
        rng.shuffle(opts)
        add(f"Which statement belongs to \u201c{node['heading']}\u201d?", opts,
            opts.index(keep), f"Only that line comes from \u201c{node['heading']}\u201d.",
            node["heading"])

    # 9. "which statement is FALSE" — three of the chapter's own lines and one
    #    that has been quietly altered. Different question from shape 5 (which
    #    asks you to place a *true* line) and it reuses the fact text rather
    #    than needing anything new.
    for node in nodes:
        mine = by_node[node["heading"]]
        if len(mine) < 2:
            continue
        for true_line in mine:
            if not _statement(true_line):
                continue
            lie = _corrupt(true_line)
            if not lie:
                continue
            wrong = distractors(true_line, [f for _, f in all_facts], 3, whole=True)
            if len(wrong) < 3:
                continue
            opts = [lie] + wrong
            rng.shuffle(opts)
            add(f"Which of these is NOT stated in \u201c{node['heading']}\u201d?",
                opts, opts.index(lie),
                f"The chapter says \u201c{true_line}\u201d — the option marked here was altered.",
                node["heading"])

    # 10. section summary: "which heading covers X?" — the same facts as shape 4
    #     but asked the other way round, with the heading as the answer instead
    #     of the question. Cheap, and it reads completely differently.
    if len(heads) >= 3:
        for head, fact in all_facts:
            wrong = [h for h in heads if h != head]
            rng.shuffle(wrong)
            if len(wrong) < 3:
                continue
            opts = [head] + wrong[:3]
            rng.shuffle(opts)
            add(f"Which section covers this: \u201c{_clip(fact, 240)}\u201d?",
                opts, opts.index(head), f"That line is from \u201c{head}\u201d.", head)

    # Cap each shape so no single pattern floods the bank: a 40-question quiz
    # that is 19 "which heading" questions is technically varied and practically
    # repetitive.
    # How many questions each shape may contribute. These scale with the amount
    # of material: a one-page note yields ~20 questions, a chapter-length import
    # yields ~100+. The floors keep short notes useful; the ceilings stop one
    # shape dominating a long chapter.
    F = max(len(all_facts), 1)
    # Shapes compete for the same facts, and a reader notices a repeated *shape*
    # long before a repeated fact. Keep any one shape to roughly its share so the
    # draw stays varied — but let the ceiling grow with the material, or a rich
    # note stops at ~100 questions purely because of the cap rather than because
    # it had nothing left to ask.
    per = max(8, min(40, -(-F * 3 // 4)))
    # A heading question's options are the section titles, so it is bounded by
    # the number of sections as well as by the fact count.
    CAPS = {"Under which heading": min(per, max(8, len(heads) * 4)),
            "Fill the gap": per,
            "Which of these is NOT": max(6, per // 2),
            "According to the chapter": per,
            "Which of these belong": max(6, per // 2),
            "Which statement best describes": max(6, per),
            "Which pairing": max(6, per),
            "Which statement belongs": per,
            "Which of these is NOT stated": max(6, per // 2),
            "Which section covers this": min(per, max(6, len(heads) * 5))}
    kept, used = [], {}
    for q in out:
        shape = next((k for k in CAPS if q["q"].startswith(k)), None)
        if shape and used.get(shape, 0) >= CAPS[shape]:
            continue
        if shape:
            used[shape] = used.get(shape, 0) + 1
        kept.append(q)
    rng.shuffle(kept)
    return kept[:max_q]


def _usable(node: dict) -> bool:
    body = (node.get("body") or "").strip()
    return len(body) >= 40 and not re.match(r"^\s*[|+\-=/\\<>^v*#.()\[\]{}:_~]+", body)


def definition_term(sent: str) -> str | None:
    for pat in DEF_PATTERNS:
        m = pat.match(sent.strip())
        if m:
            term = _clean_term(m.group("term"))
            if 2 < len(term) < 60 and " " in term or term.isupper():
                return term
    return None


def _clip(text: str, n: int) -> str:
    """Shorten to n characters on a word boundary."""
    text = (text or "").strip()
    if len(text) <= n:
        return text
    cut = text[:n].rsplit(" ", 1)[0]
    return (cut or text[:n]).rstrip(" ,;:.") + "\u2026"


# Swaps that turn a true statement into a false one while keeping it readable.
# Reversing or negating a sentence wholesale produces obvious nonsense ("not
# eBGP prepends its own ASN"), which tests nothing; swapping one term for its
# opposite is the kind of error a student actually makes.
_OPPOSITES = [
    (r"\bprepends?\b", "removes"), (r"\bremoves?\b", "prepends"),
    (r"\blocal\b", "global"), (r"\bglobal\b", "local"),
    (r"\binside\b", "outside"), (r"\boutside\b", "inside"),
    (r"\binternal\b", "external"), (r"\bexternal\b", "internal"),
    (r"\bhighest\b", "lowest"), (r"\blowest\b", "highest"),
    (r"\bbefore\b", "after"), (r"\bafter\b", "before"),
    (r"\bnever\b", "always"), (r"\balways\b", "never"),
    (r"\bonly\b", "also"), (r"\baccepts?\b", "drops"),
    (r"\bdrops?\b", "accepts"), (r"\bdo(?:es)? not\b", "always"),
    (r"\bincreas(e|es)\b", "decrease"), (r"\bdecreas(e|es)\b", "increase"),
    # short technical lines ("Learned from eBGP: advertised to everyone")
    (r"\beveryone\b", "nobody"), (r"\bnobody\b", "everyone"),
    (r"\bany\b", "no"), (r"\ball\b", "none"), (r"\bnone\b", "all"),
    (r"\bsafe\b", "unsafe"), (r"\bmanual(?:ly)?\b", "automatic"),
    (r"\bautomatic(?:ally)?\b", "manual"), (r"\bconfigured by hand\b", "learned dynamically"),
    (r"\brequires?\b", "avoids"), (r"\bavoids?\b", "requires"),
    (r"\bdiscards?\b", "keeps"), (r"\bkeeps?\b", "discards"),
    (r"\badvertised\b", "withheld"), (r"\bwithheld\b", "advertised"),
    (r"\btoward\b", "away from"), (r"\bselects?\b", "rejects"),
    (r"\bprimary\b", "backup"), (r"\bbackup\b", "primary"),
    (r"\bsolves?\b", "creates"), (r"\bcreates?\b", "solves"),
    (r"\bwithout\b", "with"), (r"\bwith\b", "without"),
]


def _corrupt(sent: str) -> str | None:
    """Return a version of ``sent`` with one term swapped for its opposite.

    Returns None when nothing sensible can be swapped, so the caller can skip
    the fact rather than emit a nonsense option.
    """
    sent = (sent or "").strip().rstrip(".")
    for pattern, repl in _OPPOSITES:
        m = re.search(pattern, sent, flags=re.I)
        if not m:
            continue
        # keep the original casing when the swap only changes the word
        word = m.group(0)
        new = repl
        if word[0].isupper():
            new = repl[0].upper() + repl[1:]
        out = sent[:m.start()] + new + sent[m.end():]
        if out.lower() != sent.lower() and len(out) > 12:
            return out + "."
    # no antonym to swap: flip a figure if there is one
    nums = _numbers(sent)
    if nums:
        value = nums[0]
        try:
            bumped = str(int(value) + 1)
        except ValueError:
            bumped = None
        if bumped and bumped not in sent:
            return (sent.replace(value, bumped, 1) + ".")
    return None


def _blank(sent: str, value: str) -> str:
    return re.sub(rf"\b{re.escape(value)}\b", "____", sent, count=1)


def _other_sentences(pool, answer, k, rng) -> list[str]:
    cands = [s for s in pool if s != answer and s not in answer]
    rng.shuffle(cands)
    picked, seen = [], set()
    for s in cands:
        key = s[:60].lower()
        if key in seen:
            continue
        seen.add(key)
        picked.append(s)
        if len(picked) == k:
            break
    return picked


def _q(chapter, n, question, options, answer, topic, kind) -> dict:
    opts = list(dict.fromkeys(options))[:4]
    return {
        "chapter": chapter["id"], "id": f"{chapter['id']}-md{n}",
        "q": question, "options": opts, "answer": opts.index(answer),
        "why": f"From the source text under \u201c{topic}\u201d.",
        "topic": topic, "kind": "imported", "auto": True, "multi": False,
    }
__KC_EOF_7f3a91__
write_file 'engine/pdfimport.py' <<'__KC_EOF_7f3a91__'
"""
Import a chapter from a PDF.

The user asked whether a specific PDF format is required. The honest answer is
"no, but the more structure you give it the better the result". This module
works in tiers, best first:

  1. The PDF carries **real outline bookmarks** (a Word/LaTeX export with
     "Heading 1/2/3" mapped to bookmarks). Unambiguous, so the outline is exact.
  2. No bookmarks, but the file uses **consistent heading sizes** (e.g. 16pt
     heading, 13pt sub-heading, 11pt sub-sub-heading), which is what a word
     processor produces. Levels are inferred from font size and weight.
  3. Neither — a wall of same-size text. We fall back to **numbered headings**
     ("1.2 Something", "Chapter 5") and finally to paragraph shape. It still
     works, but the outline is a best guess and the import report says so.

Everything here is local text analysis: no network, no cloud model. That keeps
imports deterministic and testable.
"""
from __future__ import annotations

import hashlib
import random
import re
from dataclasses import dataclass, field

MAX_HEADING_CHARS = 110
MAX_HEADING_WORDS = 14

# A real label is "CHAPTER 19", "Chapter 19: Title" or "Chapter 19". Prose such as
# "Chapter 16, \"Configuring IPv4...\" showed..." and running headers such as
# "Chapter 20: Implementing OSPF" (which sits outside the text margin) must not
# be mistaken for a chapter start, so a title needs an explicit separator.
CH_HEADING = re.compile(
    r"^\s*(?:chapter|ch\.?)\s+(\d{1,3})\s*(?:(?::|\u2014|\u2013|-)\s*([^,.;:]{1,70}))?\s*$",
    re.I)
NUMBERED = re.compile(r"^\s*(\d+(?:\.\d+)*)\.?\s+(\S.{2,})$")
SECTION_WORD = re.compile(
    r"^\s*(?:section|part|lesson|unit|module|appendix)\s+[\w\d]+\b", re.I)
SENTENCE_START = re.compile(
    r"^\s*(?:the|a|an|this|that|these|those|when|if|for|to|in|on|with|as|it|its|"
    r"you|we|they|there|however|note|figure|table)\b", re.I)


@dataclass
class Block:
    """One line of extracted text, with the typography that carries meaning."""
    text: str
    size: float
    bold: bool
    page: int
    y: float
    x0: float = 0.0
    x1: float = 0.0
    page_w: float = 0.0


@dataclass
class ImportReport:
    method: str = "unknown"
    chapters: int = 0
    headings: int = 0
    sub_headings: int = 0
    words: int = 0
    warnings: list = field(default_factory=list)
    notes: list = field(default_factory=list)

    def as_dict(self) -> dict:
        return {"method": self.method, "chapters": self.chapters,
                "headings": self.headings, "subHeadings": self.sub_headings,
                "words": self.words, "warnings": list(self.warnings),
                "notes": list(self.notes)}


# --------------------------------------------------------------------- extract
class PDFEngineMissing(RuntimeError):
    """Raised when no PDF text-extraction engine is installed."""

    def __init__(self, detail: str = ""):
        self.detail = detail
        super().__init__(
            "PDF reading needs the PyMuPDF package, which is not installed. "
            "Install it with:  pip install pymupdf")


def _load_engine():
    """Import PyMuPDF under whichever name the installed version ships.

    The PyPI project is `pymupdf`; it exposes both `pymupdf` and the older
    `fitz` module name. Installing the *package* called `fitz` is not possible
    any more — that name was deactivated and pip tells you to install `pymupdf`
    instead — so `pip install fitz` can never work, and the app must not depend
    on the old name being importable.
    """
    problems = []
    for name in ("pymupdf", "fitz"):
        try:
            mod = __import__(name)
        except Exception as exc:                          # noqa: BLE001
            problems.append(f"{name}: {exc}")
            continue
        if hasattr(mod, "open") and hasattr(mod, "Document"):
            return mod
        problems.append(f"{name}: module found but it is not PyMuPDF "
                        f"(no open()/Document)")
    raise PDFEngineMissing("; ".join(problems))


def extract_blocks(pdf_bytes: bytes):
    """Read a PDF into (blocks, outline) with outline = [(level, title, page)]."""
    fitz = _load_engine()

    doc = fitz.open(stream=pdf_bytes, filetype="pdf")
    blocks: list[Block] = []
    for pno, page in enumerate(doc, start=1):
        for b in page.get_text("dict")["blocks"]:
            for line in b.get("lines", []):
                spans = [s for s in line.get("spans", []) if s.get("text", "").strip()]
                if not spans:
                    continue
                text = re.sub(r"\s+", " ", "".join(s["text"] for s in spans)).strip()
                if not text:
                    continue
                big = max(spans, key=lambda s: s["size"])
                blocks.append(Block(
                    text=text,
                    size=round(float(big["size"]), 1),
                    bold=any(bool(s.get("flags", 0) & 16) for s in spans),
                    page=pno,
                    y=float(line["bbox"][1]),
                    x0=float(line["bbox"][0]),
                    x1=float(line["bbox"][2]),
                    page_w=float(page.rect.width),
                ))
    outline = []
    try:
        for level, title, page in doc.get_toc(simple=True):
            if title and title.strip():
                outline.append((int(level), title.strip(), int(page or 1)))
    except Exception:                                     # pragma: no cover
        pass
    doc.close()
    return blocks, outline


# ------------------------------------------------------------------- classify
def _looks_like_heading(text: str) -> bool:
    t = text.strip()
    if not t or len(t) > MAX_HEADING_CHARS or len(t.split()) > MAX_HEADING_WORDS:
        return False
    if re.fullmatch(r"[\d\s.\-–—]+", t):
        return False
    if t.endswith((".", ",", ";")) and len(t.split()) > 6:
        return False
    if SENTENCE_START.match(t) and not t.endswith("?"):
        return False
    return True


def dominant_size(blocks) -> float:
    """The size that carries most of the characters: that is body text.

    Everything relative to this is measurable, which is what stops diagram
    labels (which are often *larger* than body text) being read as headings.
    """
    weight: dict = {}
    for b in blocks:
        weight[b.size] = weight.get(b.size, 0) + len(b.text)
    return max(weight, key=weight.get) if weight else 10.0


def _heading_gate(blocks) -> float:
    """Minimum font size that can be a heading.

    Body text plus a margin, so callout text at body size never qualifies.
    Measured on the real book: body is 9pt, sub-headings 11pt, sections 14pt.
    """
    return dominant_size(blocks) * 1.18


def _levels_from_sizes(blocks) -> dict:
    """Map font size -> heading level, largest first, ignoring rare sizes."""
    gate = _heading_gate(blocks)
    counts: dict = {}
    for b in blocks:
        if b.size >= gate and _looks_like_heading(b.text):
            counts[b.size] = counts.get(b.size, 0) + 1
    real = sorted((s for s, n in counts.items() if n >= 2), reverse=True)
    if not real:
        real = sorted(counts, reverse=True)
    return {s: i + 1 for i, s in enumerate(real)}


def _level_for(size: float, map_: dict, gate: float) -> int:
    """Heading level for a font size: exact match, else interpolate by rank."""
    if size in map_:
        return map_[size]
    bigger = [s for s in map_ if s > size]
    return len(bigger) + 1 if bigger else len(map_)


def _paragraphish(blocks):
    out = []
    for b in blocks:
        t = b.text.strip()
        if 3 <= len(t) <= 70 and not t.endswith((".", ",", ";", ":")) \
                and t.isupper() and len(t.split()) > 2:
            out.append(b)
    return out


PART_ONLY = re.compile(r"^\s*(?:part|appendix)\s+[\w\d]+(?:\s+review)?\s*$", re.I)


def _drop_running_lines(blocks):
    """Books repeat the chapter title and page number on every page.

    A short line that appears on three or more pages is a running header or
    footer, not a heading, and it would otherwise become a duplicate section.
    """
    pages_of: dict = {}
    for b in blocks:
        if len(b.text) <= 60:
            pages_of.setdefault(b.text.strip(), set()).add(b.page)
    repeated = {t for t, ps in pages_of.items() if len(ps) >= 3}
    return [b for b in blocks if b.text.strip() not in repeated]


def _drop_contents_pages(blocks, report: ImportReport):
    """Remove table-of-contents pages.

    A contents page lists many headings *and nothing else* — no prose. A real
    chapter page can also carry many headings, so counting headings alone
    throws away genuine chapters. The discriminator is prose: a contents page
    has almost none.
    """
    gate = _heading_gate(blocks)
    by_page: dict = {}
    for b in blocks:
        by_page.setdefault(b.page, []).append(b)
    drop = set()
    for page, rows in by_page.items():
        hits = sum(1 for b in rows
                   if b.size >= gate and _looks_like_heading(b.text))
        prose = sum(len(b.text) for b in rows if b.size < gate)
        # A contents page is a *list of chapters*, so chapter references are the
        # giveaway that survives even when most entries fail the heading tests.
        chapter_refs = sum(1 for b in rows if CH_HEADING.match(b.text))
        if (hits >= 4 and prose < 300) or (chapter_refs >= 1 and prose < 300):
            drop.add(page)
    listed = [b.text.strip() for p in sorted(drop) for b in by_page[p]]
    if drop:
        report.notes.append(
            f"Skipped {len(drop)} contents/divider page(s) so the outline starts from "
            f"the real chapter headings.")
    return listed, [b for b in blocks if b.page not in drop]


def _find_headings(blocks, outline, report: ImportReport):
    found = []
    if outline:
        report.method = "bookmarks"
        report.notes.append(
            f"Used the PDF's own outline bookmarks ({len(outline)} entries) — the most "
            "reliable source available.")
        for level, title, page in outline:
            found.append({"text": title, "level": min(level, 3), "page": page,
                          "chapterish": bool(CH_HEADING.match(title))})
        return found

    gate = _heading_gate(blocks)
    body_size = dominant_size(blocks)
    by_size = _levels_from_sizes(blocks)
    used_size = used_numbering = False
    for b in blocks:
        text = b.text.strip()
        is_ch = bool(CH_HEADING.match(text))
        if is_ch:
            # A "CHAPTER n" label always outranks body headings: it opens a
            # chapter, whatever font size it happens to use.
            found.append({"text": text, "level": 1, "page": b.page,
                          "x1": b.x1, "page_w": b.page_w, "chapterish": True})
            continue
        if not _looks_like_heading(text):
            continue
        # 1. must be visibly bigger than body text
        if b.size < gate:
            continue
        # 2. a heading is wider than a few words — diagram labels are short
        if (b.x1 - b.x0) < 110 and len(text.split()) <= 2:
            continue
        # 3. numbered exam-topic sidebars ("3.0 IP Connectivity") sit in the
        #    outer margin; so do running headers and page numbers ("Chapter 20:
        #    Implementing OSPF" at x0 350). Headings start at the text block.
        if not is_ch and (b.x0 < 62 or b.x0 > 300):
            continue
        lvl = by_size.get(b.size)
        numbered = NUMBERED.match(text)
        wordish = SECTION_WORD.match(text)
        if lvl is not None:
            used_size = True
            level = min(_level_for(b.size, by_size, gate), 4)
        elif numbered:
            used_numbering, level = True, min(numbered.group(1).count(".") + 1, 3)
        elif wordish:
            used_numbering, level = True, 1
        elif b.bold and len(text) <= 70 and not text.endswith((".", ",")):
            used_numbering, level = True, 2
        else:
            continue
        found.append({"text": text, "level": level, "page": b.page,
                      "x1": b.x1, "page_w": b.page_w,
                      "chapterish": bool(CH_HEADING.match(text))})

    if found:
        if used_size:
            report.method = "font size"
            report.notes.append(
                "No outline bookmarks, so heading levels were inferred from font size.")
        elif used_numbering:
            report.method = "numbering"
            report.notes.append(
                "Heading levels were inferred from numbered/bold lines. Exporting the "
                "PDF with bookmarks gives a cleaner outline.")
    else:
        guess = _paragraphish(blocks)
        if guess:
            report.method = "paragraph shape"
            report.warnings.append(
                "Neither bookmarks, font sizes nor numbering identified headings. The "
                "outline was guessed from short standalone lines and is likely wrong. "
                "Re-export the source with real headings.")
            for b in guess:
                found.append({"text": b.text.strip(), "level": 2, "page": b.page,
                              "chapterish": False})
    if not found:
        report.method = "none"
    return found


# ------------------------------------------------------------------ prose map
def _collect_bodies(blocks, heads) -> dict:
    """Body text under each heading: everything after it until the next heading."""
    head_texts = {h["text"] for h in heads}
    bodies: dict = {}
    current = None
    for b in blocks:
        t = b.text.strip()
        if t in head_texts:
            current = t
            bodies.setdefault(current, [])
            continue
        if current is not None:
            # skip running headers/footers and page numbers
            if re.fullmatch(r"[\d\s.\-–—]+", t) or len(t) < 3:
                continue
            bodies[current].append(t)
    return bodies


def _sentences(body: str, limit: int = 4):
    out = []
    for sent in re.split(r"(?<=[.!?])\s+", body):
        s = sent.strip()
        if len(s) >= 25:
            out.append(s)
        if len(out) >= limit:
            break
    return out


def _keys_from(body: str, limit: int = 5):
    cands = []
    for sent in re.split(r"(?<=[.!?])\s+", body):
        s = sent.strip(" .;:")
        if not (4 <= len(s) <= 90):
            continue
        score = 0
        if re.search(r"\d", s):
            score += 2
        if re.search(r"\b(?:OSPF|EIGRP|BGP|RIP|LSA|DR|BDR|RID|MTU|IGP|EGP|AS)\b", s):
            score += 1
        if re.search(r"`[^`]+`|\bip \w+|\bshow \w+|\brouter \w+", s):
            score += 2
        cands.append((score, s))
    cands.sort(key=lambda x: -x[0])
    out, seen = [], set()
    for _, s in cands:
        short = s if len(s) <= 60 else s[:57].rstrip() + "..."
        if short.lower() in seen:
            continue
        seen.add(short.lower())
        out.append(short)
        if len(out) >= limit:
            break
    return out or ["See the explanation above"]


def _mk(heading: str, body: str) -> dict:
    body = re.sub(r"\s+", " ", body or "").strip()
    if len(body) < 40:
        body = (f"{heading} is covered in this chapter but the source text under this "
                "heading is very short.")
    return {"heading": heading, "body": body,
            "keys": _keys_from(body), "detail": _sentences(body)}


# ---------------------------------------------------------------- build tree
def build_chapters(blocks, outline, fallback_title: str):
    """Assemble curriculum chapters from extracted blocks."""
    report = ImportReport()
    report.words = len(" ".join(b.text for b in blocks).split())
    blocks = _drop_running_lines(blocks)
    contents_titles, blocks = _drop_contents_pages(blocks, report)
    heads = _find_headings(blocks, outline, report)
    # "Part VI" and bare appendix labels are structure, not teachable chapters.
    heads = [h for h in heads if not PART_ONLY.match(h["text"])]
    heads = _normalise_levels(heads)
    heads = _merge_wrapped_titles(heads)
    if not heads:
        report.warnings.append(
            "No headings found — the PDF may be scanned images or unformatted text.")
        return [], report

    bodies = _collect_bodies(blocks, heads)
    chapters = []
    groups = [[]]
    for h in heads:
        if h["chapterish"] and groups[-1]:
            # Real books print the chapter title *above* the "CHAPTER n" label,
            # so move that title (and the lines after it) into the new group.
            cur = groups[-1]
            cut = None
            for i in range(len(cur) - 1, -1, -1):
                cand = cur[i]
                if cand["level"] == 1 and cand["page"] == h["page"] \
                        and not cand["chapterish"]:
                    cut = i
                    break
            moved = cur[cut:] if cut is not None else []
            if cut is not None:
                del cur[cut:]
            groups.append(moved)
        groups[-1].append(h)
    groups = [g for g in groups if g]
    if len(groups) == 1:
        report.notes.append(
            "No 'Chapter N' heading found, so the whole file was imported as one chapter.")

    titles = _titles_from_contents(contents_titles)
    for gi, group in enumerate(groups, start=1):
        chapter = _assemble(group, gi, fallback_title, bodies, titles)
        if not chapter:
            continue
        # A chapter whose only content is its own title (a page reference such
        # as "Chapter 20: Implementing OSPF") is a pointer, not a chapter.
        only = chapter["summary"]
        if len(only) == 1 and only[0]["heading"].strip() == chapter["title"].strip():
            continue
        chapters.append(chapter)

    report.chapters = len(chapters)
    allnodes = [n for c in chapters for n in _walk(c["summary"])]
    report.headings = len(allnodes)
    report.sub_headings = len(allnodes) - sum(len(c["summary"]) for c in chapters)
    return chapters, report


TOC_CHAPTER = re.compile(r"^\s*chapter\s+(\d+)\s*[:\-–—]\s*(.+)$", re.I)


def _titles_from_contents(listed) -> dict:
    """Chapter number -> title, recovered from a contents page listing."""
    out = {}
    for line in listed or []:
        m = TOC_CHAPTER.match(line)
        if m:
            out[int(m.group(1))] = m.group(2).strip()
    return out


def _walk(nodes):
    for n in nodes:
        yield n
        yield from _walk(n.get("deep") or [])


FRONT_MATTER = re.compile(
    r"^\s*(?:[\u201c\"]?do i know this already\??[\u201d\"]?\s*quiz|foundation topics|"
    r"review all the key topics|key terms you should know|command references|"
    r"chapter review|answers? to the .{0,30}quiz)\b", re.I)

PART_ONLY2 = re.compile(r"^\s*(?:part|appendix)\s+[\w\d]+(?:\s+review)?\s*$", re.I)


def _normalise_levels(heads) -> list:
    """Make levels start at 1 and step by one.

    A wedge of 21.9pt titles plus 14/11pt sections can leave sections at level 2
    or 3 depending on what else the file contains, which changes nesting for no
    good reason. Ranking the levels actually used keeps the shape stable.
    """
    used = sorted({h["level"] for h in heads})
    remap = {lvl: i + 1 for i, lvl in enumerate(used)}
    for h in heads:
        h["level"] = remap[h["level"]]
    return heads


def _merge_wrapped_titles(heads) -> list:
    """Join heading fragments split across lines ("...Network Types and" / "Neighbors")."""
    out = []
    for h in heads:
        prev = out[-1] if out else None
        joins = (
            prev is not None
            and prev["level"] == h["level"]
            and h["page"] == prev["page"]
            and not PART_ONLY2.match(prev["text"])
            and not FRONT_MATTER.match(prev["text"])
            and not CH_HEADING.match(h["text"])
            # a wrapped title never ends a sentence, runs to the margin, and its
            # continuation starts mid-phrase (lowercase or a link word)
            and not re.search(r"[.;:!?]$", prev["text"])
            and (prev.get("x1", 0) >= 0.86 * prev.get("page_w", 9999)
                 or re.search(r"\b(?:and|or|of|the|in|for|with|to|a|an|on|"
                              r"at|by|from|into|using|vs)$", prev["text"], re.I))
            and (h["text"][:1].islower() or len(h["text"].split()) == 1
                 or re.search(r"\b(?:and|or|of|the|in|for|with|to|a|an|on|"
                              r"at|by|from|into|using|vs)$", prev["text"], re.I))
        )
        if joins:
            prev["text"] = f"{prev['text']} {h['text']}".strip()
            prev["x1"] = h.get("x1", prev.get("x1", 0))
        else:
            out.append(h)
    return out


def _assemble(group, index, fallback_title, bodies, titles=None) -> dict | None:
    """Turn one run of headings into a chapter.

    Layout in real books interleaves levels: the chapter title is printed above
    the "CHAPTER 19" label, so a naive level stack makes the title a sibling of
    its own sections. The title page always sits before the label, so the title
    is taken as the chapter name and everything else nests underneath it.
    """
    titles = titles or {}
    if not group:
        return None

    label_i = next((i for i, h in enumerate(group) if CH_HEADING.match(h["text"])), None)
    if label_i is not None:
        m = CH_HEADING.match(group[label_i]["text"])
        number = int(m.group(1))
        title = (m.group(2) or "").strip(" :-\u2014").strip()
        if not title:
            # "CHAPTER 19" alone: the printed title is the heading just above it.
            above = [h for h in group[:label_i] if h["level"] == 1]
            title = above[-1]["text"] if above else titles.get(number, f"Chapter {number}")
        rest = [h for i, h in enumerate(group) if i != label_i]
        if title and title in [h["text"] for h in rest]:
            rest = [h for h in rest if h["text"] != title]
    else:
        number = index
        title = (group[0]["text"] if group[0]["level"] == 1 else fallback_title)
        rest = group[1:] if group[0]["level"] == 1 else group

    # Drop front matter and part dividers: they are not teachable sections.
    rest = [h for h in rest if not FRONT_MATTER.match(h["text"])
            and not PART_ONLY2.match(h["text"])]

    if number in titles and (title.startswith("Chapter ") or title == fallback_title):
        title = titles[number]

    if not rest:
        rest = [{"text": title, "level": 2, "page": group[0]["page"]}]

    # Nest by level, but flatten any gaps: a level-3 heading with no level-2
    # parent attaches to its nearest ancestor instead of floating loose.
    top, stack = [], []
    for h in rest:
        node = _mk(h["text"], " ".join(bodies.get(h["text"], [])))
        lvl = h["level"]
        while stack and stack[-1][0] >= lvl:
            stack.pop()
        if not stack and lvl > 2:
            lvl = 2                                  # no parent: promote to top level
        if stack:
            stack[-1][1].setdefault("deep", []).append(node)
        else:
            top.append(node)
        stack.append((lvl, node))

    return {"id": f"ch{number}", "number": number, "title": title,
            "part": "Imported", "tab": "Imported", "source": "Imported PDF",
            "exam_topics": [], "summary": top, "lab_ids": [], "imported": True}


# --------------------------------------------------------------- quiz + labs
def questions_from_nodes(chapters, per_heading: int = 1):
    """Draft multiple-choice questions from the prose under each heading.

    These are deliberately cheap and honest: they test whether you know which
    idea belongs to which heading, and they carry an `auto: True` flag so the UI
    can label them as auto-drafted rather than hand-written.
    """
    out = []
    for ch in chapters:
        n = 0
        usable = [nd for nd in _walk(ch["summary"]) if _quizworthy(nd)]
        for node in usable:
            sents = _sentences(node["body"], limit=6)
            if len(sents) < 2:
                continue
            answer = sents[0]
            distractors = []
            for other in usable:
                if other["heading"] == node["heading"]:
                    continue
                pool = _sentences(other["body"], limit=2)
                if pool:
                    distractors.append(_trim(pool[0]))
                if len(distractors) >= 3:
                    break
            if len(distractors) < 3:
                continue
            options = [_trim(answer)] + distractors
            rng = random.Random(f"{ch['id']}-{node['heading']}")
            rng.shuffle(options)
            out.append({
                "chapter": ch["id"], "id": f"{ch['id']}-auto{n}",
                "q": f"Which statement belongs to \u201c{node['heading']}\u201d?",
                "options": options, "answer": options.index(_trim(answer)),
                "why": f"From the source text under \u201c{node['heading']}\u201d.",
                "topic": node["heading"], "kind": "imported", "auto": True,
            })
            n += 1
            if n >= per_heading * 8:
                break
    return out


# ------------------------------------------------------------------ one-shot
def import_pdf(raw: bytes, fallback_title: str = "Uploaded document") -> dict:
    """PDF bytes -> chapters + drafted quizzes + a lab plan, in one call."""
    blocks, outline = extract_blocks(raw)
    chapters, report = build_chapters(blocks, outline, fallback_title)
    # Namespace the ids: an upload of the same book must never overwrite the
    # shipped ch19-ch21, which carry hand-written quizzes and fixed labs.
    token = hashlib.sha1(raw[:4096] + raw[-4096:]).hexdigest()[:8]
    for ch in chapters:
        ch["id"] = f"imp{token}-{ch['id']}"
        ch["doc"] = fallback_title
        # One tab per uploaded document, so two PDFs never share a tab.
        ch["tab"] = fallback_title[:28]
    questions = {}
    lab_plan = {}
    for ch in chapters:
        # Draft from the chapter's own prose only: questions may never reach
        # into another chapter's text.
        qs = questions_from_nodes([ch])
        questions[ch["id"]] = qs
        lab_plan[ch["id"]] = list(_lab_templates_for(ch, qs))
    return {
        "chapters": chapters,
        "questions": questions,
        "lab_plan": lab_plan,
        "report": report.as_dict(),
        "token": token,
    }


def _lab_templates_for(chapter: dict, questions: list) -> list[str]:
    """Pick the generated lab templates that match what a chapter teaches.

    Scoping lives in :mod:`engine.genlabs` so the import, the lab menu and the
    surprise draw can never disagree about which protocol a chapter covers.
    """
    from . import genlabs

    proto = genlabs.detect_protocol(chapter)
    return genlabs.templates_for_protocol(proto)[:4]


def _quizworthy(node: dict) -> bool:
    """A heading is quiz material only if it has real prose, not just a diagram.

    ASCII topology art ("+----+", "[ R1 ]") survives import as preformatted
    blocks; turning that into a multiple-choice option produces the nonsense
    questions that made PDF imports unhelpful.
    """
    body = (node.get("body") or "").strip()
    if len(body) < 40:
        return False
    if DIAGRAMISH.match(body):
        return False
    letters = sum(ch.isalpha() for ch in body)
    return letters >= 0.55 * len(body)


DIAGRAMISH = re.compile(r"^\s*[|+\-=\\/<>^v*#._\[\]{}:~\s]+")


def _trim(s: str, limit: int = 400) -> str:
    s = re.sub(r"\s+", " ", s).strip()
    return s if len(s) <= limit else s[:limit - 3].rstrip() + "..."
__KC_EOF_7f3a91__
write_file 'engine/labmd.py' <<'__KC_EOF_7f3a91__'
"""Write your own labs in Markdown.

One file may hold several labs. Each lab starts with a ``# `` heading::

    # Lab: OSPF area mismatch
    Difficulty: Core skill
    Minutes: 20
    Blueprint: ENARSI 3.2

    ## Brief
    R2 and R3 are stuck. Find out why and fix it.

    ## Topology
    R1: router @ 120,90
      Loopback0: 10.10.10.10/32
      GigabitEthernet0/0: 10.12.0.1/24
    R2: router @ 340,90
      GigabitEthernet0/0: 10.12.0.2/24
      GigabitEthernet0/1: 10.23.0.2/24 mtu 1500

    ## Preconfig
    ### R1
    ```
    router ospf 1
     network 10.12.0.0 0.0.0.255 area 0
    ```

    ## Tasks
    - Bring the R2-R3 adjacency to FULL.

    ## Hint
    Compare the area on both ends.

    ## Solution
    ```
    ! R2
    conf t
    ...
    ```

    ## Checks
    - R1 has a FULL neighbor :: ospf-neighbors R1 >= 1
    - R1 can reach R3's loopback :: reach R1 10.33.33.33
    - R3 learns R1's loopback by OSPF :: route R3 10.10.10.10/32 ospf
    - Area 1 shows on R2 :: output R2: show ip ospf interface brief => \\s1\\s
    - No area 5 left :: no-output R2: show running-config => area 5
    - Config has it :: config R1 => default-information originate

Interfaces and links
    Links are discovered from shared subnets, exactly as in the built-in labs.

Preconfig
    Ordinary IOS commands, run through the same engine you type into, so a
    preconfig line that the simulator would reject is reported at import time
    rather than silently doing nothing.

Checks
    The text after ``::`` is one of:

    ``ospf-neighbors HOST [>=|==|<=|>|<] N``   FULL OSPF neighbours
    ``reach HOST IP``                           HOST can reach IP
    ``route HOST NET/LEN PROTO``                route learned via ospf/eigrp/bgp/static
    ``output HOST: COMMAND => REGEX``           a show command's output matches
    ``no-output HOST: COMMAND => REGEX``        ... does NOT match
    ``config HOST => REGEX``                    running-config matches
    ``no-config HOST => REGEX``                 running-config does NOT match
"""
from __future__ import annotations

import re

from . import cli, model as M

__all__ = ["parse", "to_lab", "validate"]

_HEAD = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
_IP = re.compile(r"^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})/(\d{1,2})$")
_OPS = {">=": lambda a, b: a >= b, "==": lambda a, b: a == b,
        "<=": lambda a, b: a <= b, ">": lambda a, b: a > b,
        "<": lambda a, b: a < b}
_SKIP_PRE = {"enable", "conf t", "configure terminal", "end", "exit", "en"}


def _slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")[:40] or "lab"


def _valid_ip(cidr: str) -> bool:
    m = _IP.match(cidr)
    return bool(m) and all(0 <= int(g) <= 255 for g in m.groups()[:4]) \
        and 0 <= int(m.group(5)) <= 32


def _items(lines: list[str]) -> list[str]:
    out = []
    for ln in lines:
        s = ln.strip()
        if not s:
            continue
        s = re.sub(r"^(?:[-*+]|\d+[.)])\s+", "", s)
        out.append(s)
    return out


def _code_or_lines(lines: list[str]) -> list[str]:
    """Contents of the fenced block(s) if any, otherwise every non-blank line."""
    fenced, inside, got = [], False, False
    for ln in lines:
        if ln.strip().startswith("```"):
            inside, got = not inside, True
            continue
        if inside:
            fenced.append(ln.rstrip())
    if got:
        return fenced
    return [ln.rstrip() for ln in lines if ln.strip()]


# ---------------------------------------------------------------- parsing
def _split_labs(md: str):
    """[(title, start_line_no, [lines])], ignoring '#' inside fenced blocks."""
    labs, cur, fence = [], None, False
    for no, ln in enumerate(md.replace("\r\n", "\n").split("\n"), 1):
        if ln.strip().startswith("```"):
            fence = not fence
        m = None if fence else _HEAD.match(ln)
        if m and len(m.group(1)) == 1:
            title = re.sub(r"^(?:lab\s*\d*\s*[:\-—.]\s*)", "", m.group(2), flags=re.I) or m.group(2)
            cur = (title.strip(), no, [])
            labs.append(cur)
        elif cur is not None:
            cur[2].append(ln)
    return labs


def _sections(lines: list[str]):
    """meta lines, then {name: [lines]} for '##' sections ('###' stays inside)."""
    meta, secs, cur, fence = [], {}, None, False
    for ln in lines:
        if ln.strip().startswith("```"):
            fence = not fence
        m = None if fence else _HEAD.match(ln)
        if m and len(m.group(1)) == 2:
            cur = m.group(2).strip().lower()
            secs.setdefault(cur, [])
        elif cur is None:
            meta.append(ln)
        else:
            secs[cur].append(ln)
    return meta, secs


def _parse_topology(lines, problems, where):
    devices, cur = [], None
    for ln in lines:
        s = re.sub(r"^\s*[-*+]\s+", "", ln).strip()
        if not s:
            continue
        m = re.match(r"^([A-Za-z][^\s:]*)\s*:\s*(.*)$", s)
        if not m:
            problems.append(f"{where}: cannot read topology line {s!r}")
            continue
        name, rest = m.group(1), m.group(2).strip()
        dm = re.match(r"^(router|switch)\b\s*(?:@\s*(\d+)\s*,\s*(\d+))?\s*$", rest, re.I)
        if dm:
            n = len(devices)
            cur = {"hostname": name, "role": dm.group(1).lower(),
                   "x": int(dm.group(2)) if dm.group(2) else 120 + 220 * (n % 4),
                   "y": int(dm.group(3)) if dm.group(3) else 90 + 150 * (n // 4),
                   "intf": {}}
            if any(d["hostname"] == name for d in devices):
                problems.append(f"{where}: device {name} is defined twice")
            devices.append(cur)
            continue
        if cur is None:
            problems.append(f"{where}: interface {name!r} appears before any device")
            continue
        im = re.match(r"^(\S+?)(?:\s+mtu\s+(\d+))?$", rest, re.I)
        ip = im.group(1) if im else rest
        if not _valid_ip(ip):
            problems.append(f"{where}: {cur['hostname']} {name}: {rest!r} is not a.b.c.d/len")
            continue
        conf = {"ip": ip}
        if im and im.group(2):
            conf["mtu"] = int(im.group(2))
        cur["intf"][name] = conf
    return devices


def _parse_preconfig(lines):
    out, host, buf = {}, None, []

    def flush():
        if host is not None:
            cmds = [c for c in _code_or_lines(buf)
                    if c.strip() and not c.strip().startswith("!")
                    and c.strip().lower() not in _SKIP_PRE]
            out.setdefault(host, []).extend(cmds)

    for ln in lines:
        m = _HEAD.match(ln)
        if m and len(m.group(1)) >= 3:
            flush()
            host, buf = m.group(2).strip(), []
        else:
            buf.append(ln)
    flush()
    return out


_CHK = [
    (re.compile(r"^(?:ospf-)?neighbors?\s+(\S+)(?:\s*(>=|==|<=|>|<)\s*(\d+))?\s*$", re.I), "nbr"),
    (re.compile(r"^reach\s+(\S+)\s+(\d+\.\d+\.\d+\.\d+)\s*$", re.I), "reach"),
    (re.compile(r"^route\s+(\S+)\s+(\d+\.\d+\.\d+\.\d+)/(\d+)\s+(\w+)\s*$", re.I), "route"),
    (re.compile(r"^(no-)?output\s+(\S+?)\s*:\s*(.+?)\s*=>\s*(.+?)\s*$", re.I), "output"),
    (re.compile(r"^(no-)?config\s+(\S+)\s*=>\s*(.+?)\s*$", re.I), "config"),
]


def _parse_check(text, problems, where):
    desc, sep, expr = text.partition("::")
    if not sep:
        problems.append(f"{where}: check {text!r} needs '<description> :: <test>'")
        return None
    desc, expr = desc.strip(), expr.strip()
    for rx, kind in _CHK:
        m = rx.match(expr)
        if not m:
            continue
        g = m.groups()
        if kind == "nbr":
            return {"desc": desc, "kind": kind, "host": g[0],
                    "op": g[1] or ">=", "n": int(g[2]) if g[2] else 1}
        if kind == "reach":
            return {"desc": desc, "kind": kind, "host": g[0], "ip": g[1]}
        if kind == "route":
            return {"desc": desc, "kind": kind, "host": g[0], "net": g[1],
                    "pref": int(g[2]), "proto": g[3].lower()}
        if kind == "output":
            cmd, pat = g[2], g[3]
            chk = {"desc": desc, "kind": "output", "neg": bool(g[0]),
                   "host": g[1], "cmd": cmd, "re": pat}
        else:
            chk = {"desc": desc, "kind": "output", "neg": bool(g[0]), "host": g[1],
                   "cmd": "show running-config", "re": g[2]}
        try:
            re.compile(chk["re"])
        except re.error as exc:
            problems.append(f"{where}: bad regex {chk['re']!r} ({exc})")
            return None
        return chk
    problems.append(f"{where}: unknown check {expr!r}")
    return None


def parse(md: str):
    """Markdown -> ([lab spec dicts], [problem strings]). Never raises on bad input."""
    labs, problems = [], []
    found = _split_labs(md or "")
    if not found:
        return [], ["No lab found: start each lab with a line like  # Lab: My title"]
    seen = set()
    for title, line_no, body in found:
        where = f"line {line_no} ({title})"
        mine: list[str] = []
        meta, secs = _sections(body)
        info = {}
        for ln in meta:
            m = re.match(r"^\s*(difficulty|minutes|blueprint)\s*:\s*(.+?)\s*$", ln, re.I)
            if m:
                info[m.group(1).lower()] = m.group(2)
        topo = _parse_topology(secs.get("topology", []), mine, where)
        if not topo:
            mine.append(f"{where}: a lab needs a '## Topology' with at least one device")
        pre = _parse_preconfig(secs.get("preconfig", []))
        for h in pre:
            if not any(d["hostname"] == h for d in topo):
                mine.append(f"{where}: preconfig is for unknown device {h!r}")
        checks = []
        for i, item in enumerate(_items(secs.get("checks", [])), 1):
            c = _parse_check(item, mine, where)
            if c:
                c["id"] = f"c{i}"
                if not any(d["hostname"] == c["host"] for d in topo):
                    mine.append(f"{where}: check {c['desc']!r} names unknown device {c['host']!r}")
                checks.append(c)
        if not checks and not mine:
            mine.append(f"{where}: add a '## Checks' list so the lab can be graded")
        brief = " ".join(s.strip() for s in _code_or_lines(secs.get("brief", [])))
        minutes = info.get("minutes", "20")
        spec = {
            "title": title, "difficulty": info.get("difficulty", "Custom"),
            "blueprint": info.get("blueprint", "My lab"),
            "minutes": int(re.sub(r"\D", "", minutes) or 20),
            "brief": brief or title,
            "devices": topo, "preconfig": pre,
            "tasks": _items(secs.get("tasks", [])),
            "hint": " ".join(s.strip() for s in secs.get("hint", []) if s.strip()),
            "solution": _code_or_lines(secs.get("solution", [])),
            "checks": checks,
        }
        slug = _slug(title)
        n = 2
        base = slug
        while slug in seen:
            slug, n = f"{base}-{n}", n + 1
        seen.add(slug)
        spec["slug"] = slug
        if mine:
            problems.extend(mine)
            continue
        bad = validate(spec)
        if bad:
            problems.extend(f"{where}: {b}" for b in bad)
            continue
        labs.append(spec)
    return labs, problems


# ------------------------------------------------------------ build & test
def _apply_preconfig(devices: list[dict], pre: dict) -> list[str]:
    """Run preconfig through the CLI. Returns the commands the engine rejected."""
    topo = {"devices": devices}
    rejected = []
    for host, cmds in pre.items():
        sess = cli.new_session(host)
        for line in ("enable", "configure terminal", *cmds):
            r = cli.run_command(topo, host, sess, line)
            for k in ("mode", "submode", "submodeId"):
                if k in r:
                    sess[k] = r[k]
            if r.get("err"):
                rejected.append(f"{host}: {line.strip()}  ->  {' '.join(r.get('out') or ['rejected'])}")
    return rejected


def validate(spec: dict) -> list[str]:
    """Build the lab once and make sure its preconfig is accepted."""
    try:
        lab = to_lab(spec, chapter="x", lab_id="x")
        topo = M.init_lab(lab["topology"])
        return [f"preconfig rejected: {r}" for r in lab.get("_rejected", [])] or \
            ([] if topo else ["could not build topology"])
    except Exception as exc:  # noqa: BLE001
        return [f"could not build the lab: {type(exc).__name__}: {exc}"]


def _make_test(c: dict):
    k = c["kind"]
    if k == "nbr":
        op = _OPS[c["op"]]
        return lambda t: op(sum(1 for n in M.ospf_neighbors(t, M.by_name(t, c["host"]))
                                if n["state"] == "FULL"), c["n"])
    if k == "reach":
        return lambda t: M.can_reach(t, M.by_name(t, c["host"]), c["ip"])
    if k == "route":
        return lambda t: M.route_via_protocol(t, M.by_name(t, c["host"]), c["net"],
                                              c["pref"], c["proto"])
    rx = re.compile(c["re"], re.M)

    def test(t):
        sess = cli.new_session(c["host"])
        sess["mode"] = "privileged"
        out = cli.run_command(t, c["host"], sess, c["cmd"]).get("out") or []
        hit = bool(rx.search("\n".join(out)))
        return (not hit) if c["neg"] else hit
    return test


def to_lab(spec: dict, chapter: str, lab_id: str) -> dict:
    """spec (plain data) -> the lab dict the rest of the app already understands."""
    pre = spec.get("preconfig") or {}
    rejected: list[str] = []

    def preconfig(devices):
        rejected[:] = _apply_preconfig(devices, pre)

    devs = [{"hostname": d["hostname"], "x": d["x"], "y": d["y"], "role": d["role"],
             "intf": {k: dict(v) for k, v in d["intf"].items()}}
            for d in spec["devices"]]
    lab = {
        "id": lab_id, "chapter": chapter, "custom": True,
        "title": spec["title"], "difficulty": spec["difficulty"],
        "blueprint": spec["blueprint"], "minutes": spec["minutes"],
        "brief": spec["brief"], "tasks": spec["tasks"], "hint": spec["hint"],
        "solution": spec["solution"],
        "topology": {"devices": devs, **({"preconfig": preconfig} if pre else {})},
        "checks": [{"id": c["id"], "desc": c["desc"], "test": _make_test(c)}
                   for c in spec["checks"]],
        "_rejected": rejected,
    }
    return lab
__KC_EOF_7f3a91__
write_file 'examples/my-lab-example.md' <<'__KC_EOF_7f3a91__'
# Lab: OSPF area mismatch on the WAN link
Difficulty: Core skill
Minutes: 20
Blueprint: ENARSI 3.2 - Troubleshoot OSPF neighbor adjacencies

## Brief
R1 and R2 are in area 0, but R2 and R3 will not become neighbors. Find out why
and fix it without breaking the R1-R2 adjacency.

## Topology
R1: router @ 120,90
  Loopback0: 10.10.10.10/32
  GigabitEthernet0/0: 10.12.0.1/24
R2: router @ 340,90
  Loopback0: 10.22.22.22/32
  GigabitEthernet0/0: 10.12.0.2/24
  GigabitEthernet0/1: 10.23.0.2/24
R3: router @ 560,90
  Loopback0: 10.33.33.33/32
  GigabitEthernet0/1: 10.23.0.3/24

## Preconfig
### R1
```
router ospf 1
 network 10.12.0.0 0.0.0.255 area 0
 network 10.10.10.10 0.0.0.0 area 0
```
### R2
```
router ospf 1
 network 10.12.0.0 0.0.0.255 area 0
 network 10.22.22.22 0.0.0.0 area 0
 network 10.23.0.0 0.0.0.255 area 1
```
### R3
```
router ospf 1
 network 10.23.0.0 0.0.0.255 area 0
 network 10.33.33.33 0.0.0.0 area 0
```

## Tasks
- Check the neighbor table on R2 with show ip ospf neighbor.
- Find which area each end of the R2-R3 link is in.
- Fix the mismatch on R2.
- Confirm R1 can reach 10.33.33.33.

## Hint
Compare show ip ospf interface brief on R2 and R3. The Area column should match.

## Solution
```
! R2
conf t
router ospf 1
 no network 10.23.0.0 0.0.0.255 area 1
 network 10.23.0.0 0.0.0.255 area 0
end
show ip ospf neighbor
```

## Checks
- R2 has two FULL neighbors :: ospf-neighbors R2 == 2
- R1 can reach R3's loopback :: reach R1 10.33.33.33
- R1 learns R3's loopback through OSPF :: route R1 10.33.33.33/32 ospf
- R2 no longer uses area 1 :: no-config R2 => area 1
__KC_EOF_7f3a91__
ok "$CREATED file(s) written, $KEPT already present"
for f in "$APP_FILE" engine/library.py engine/model.py engine/cli.py \
         engine/questions.py templates/index.html; do
  [ -e "$f" ] || die "could not create $f"
done

# ------------------------------------------------------------------- python
step "Checking Python"
command -v python3 >/dev/null 2>&1 || die "python3 is not installed.
  Ubuntu/Debian:  sudo apt install -y python3 python3-venv
  macOS:          brew install python@3.12"
PY_VER="$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
PY_MAJOR="${PY_VER%%.*}"; PY_MINOR="${PY_VER##*.}"
if [ "$PY_MAJOR" -lt 3 ] || { [ "$PY_MAJOR" -eq 3 ] && [ "$PY_MINOR" -lt 10 ]; }; then
  die "Python $PY_VER is too old; this app needs 3.10 or newer."
fi
ok "python3 $PY_VER"

# ------------------------------------------------------------------- venv
step "Virtual environment"
if [ ! -d "$VENV" ]; then
  info "creating .venv (first run only)"
  python3 -m venv "$VENV" 2>/dev/null || die "could not create the virtual environment.
  On Debian/Ubuntu this usually means the venv module is missing:
    sudo apt install -y python3-venv"
  ok "created .venv"
else
  ok ".venv already exists"
fi

# shellcheck disable=SC1091
. "$VENV/bin/activate"
ok "using $(command -v python)"

# ------------------------------------------------------------------- deps
step "Dependencies"
REQ_HASH="$( { cat "$REQS"; python3 --version; } | sha256sum | cut -d' ' -f1)"
if [ "$REINSTALL" = 0 ] && [ -f "$STAMP_FILE" ] && [ "$(cat "$STAMP_FILE")" = "$REQ_HASH" ]; then
  ok "already installed (requirements.txt unchanged since last run)"
else
  info "installing from requirements.txt — this is the slow step, ~30 s"
  python -m pip install --quiet --upgrade pip >/dev/null 2>&1 || true
  if ! python -m pip install --quiet -r "$REQS"; then
    die "dependency install failed.
  If you are offline, install these by hand into .venv:
$(grep -v '^#' "$REQS" | grep -v '^$' | sed 's/^/    /')"
  fi
  echo "$REQ_HASH" > "$STAMP_FILE"
  ok "installed: $(grep -v '^#' "$REQS" | grep -v '^$' | sed 's/ *[><=].*//;s/#.*//' | tr '\n' ' ')"
fi

# ------------------------------------------------------------------- database
step "Database"
if [ "$RESET_DB" = 1 ] && [ -f "$DB_FILE" ]; then
  BACKUP="$DB_FILE.$(date +%Y%m%d-%H%M%S).bak"
  mv "$DB_FILE" "$BACKUP"
  ok "backed up to $(basename "$BACKUP")"
fi

DB_REPORT="$(python - <<'PY'
import sys
sys.path.insert(0, ".")
try:
    from engine import library
    with library.connect() as c:
        q = c.execute("SELECT COUNT(*) FROM questions").fetchone()[0]
        ch = c.execute("SELECT COUNT(*) FROM chapters").fetchone()[0]
        tp = c.execute("SELECT COUNT(*) FROM topics").fetchone()[0]
    s = library.stats()
    size = s.get("bytes") or s.get("size") or 0
    # bare numbers: the shell adds the words, so they are spelled once
    print(f"{q}|{ch}|{tp}|{size}")
except Exception as exc:
    print(f"ERR|{type(exc).__name__}: {exc}")
PY
)"
case "$DB_REPORT" in
  ERR*)
    die "the database could not be opened: ${DB_REPORT#ERR|}
  If it is corrupt, start over with:  ./run.sh --reset-db" ;;
esac

IFS='|' read -r N_Q N_CH N_TP N_BYTES <<< "$DB_REPORT"
if [ -f "$DB_FILE" ]; then
  KB=$(( ${N_BYTES:-0} / 1024 ))
  ok "library.db  ·  ${N_Q} questions · ${N_CH} chapters · ${N_TP} topics  ·  ${KB} KB"
  if [ "$N_CH" = "0" ]; then
    info "no chapters yet — add one in the app, or load a bank with ⇪ Import"
  fi
else
  ok "library.db created on demand"
fi

# ------------------------------------------------------------------- modes
if [ "$MODE" = "test" ]; then
  step "Test suite"
  [ -d tests ] && ls tests/*.py >/dev/null 2>&1 || die "tests/ is not included in this script; copy your tests folder here first"
  python -m pytest tests/ -q || die "tests failed"
  ok "all tests passed"
  exit 0
fi

if [ "$MODE" = "docs" ]; then
  step "Source documentation"
  [ -f make_docs.py ] || die "make_docs.py is not included in this script; copy it here first"
  python make_docs.py
  ok "written to the workspace root"
  exit 0
fi

if [ "$MODE" = "check" ]; then
  step "Verify only"
  python -c "import app; print('  ✓ app imports cleanly')"
  [ -d tests ] && python -m pytest tests/ -q --collect-only >/dev/null 2>&1 \
    && ok "test suite collects" || warn "test suite did not collect"
  ok "ready — start it with ./run.sh"
  exit 0
fi

# ------------------------------------------------------------------- serve
step "Starting the server"

# an old instance started by this script should not block the new one
if [ -f "$PID_FILE" ]; then
  old="$(cat "$PID_FILE" 2>/dev/null || true)"
  if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then
    info "stopping the previous instance (pid $old)"
    kill "$old" 2>/dev/null || true
    for _ in $(seq 1 20); do kill -0 "$old" 2>/dev/null || break; sleep 0.2; done
    kill -9 "$old" 2>/dev/null || true
  fi
  rm -f "$PID_FILE"
fi

# is something else already on the port?
port_free() {
  python - "$1" <<'PY'
import socket, sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind(("127.0.0.1", int(sys.argv[1]))); s.close(); raise SystemExit(0)
except OSError:
    raise SystemExit(1)
PY
}

if ! port_free "$PORT"; then
  for p in $(seq $((PORT + 1)) $((PORT + 40))); do
    if port_free "$p"; then
      warn "port $PORT is taken by something else — using $p"
      PORT="$p"; break
    fi
  done
  port_free "$PORT" || die "no free port near $PORT"
fi

: > "$LOG_FILE"
PORT="$PORT" python "$APP_FILE" >>"$LOG_FILE" 2>&1 &
APP_PID=$!
echo "$APP_PID" > "$PID_FILE"

cleanup() {
  if kill -0 "$APP_PID" 2>/dev/null; then
    kill "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
  fi
  rm -f "$PID_FILE"
  printf '\n%s  stopped%s\n\n' "$DIM" "$OFF"
}
trap cleanup INT TERM EXIT

# wait for it to answer
ready=0
for _ in $(seq 1 100); do
  if ! kill -0 "$APP_PID" 2>/dev/null; then
    printf '\n%s  the server exited. Last lines:%s\n\n' "$RED" "$OFF"
    tail -20 "$LOG_FILE" | sed 's/^/    /'
    die "startup failed — see $LOG_FILE"
  fi
  if python - "$PORT" <<'PY' 2>/dev/null; then
import sys, urllib.request
urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/", timeout=1).read(64)
PY
    ready=1; break
  fi
  sleep 0.2
done
[ "$ready" = 1 ] || die "the server never answered on port $PORT — see $LOG_FILE"

URL="http://127.0.0.1:$PORT"
printf '\n%s╭──────────────────────────────────────────────────────────╮%s\n' "$GRN" "$OFF"
printf '%s│%s  %sCCNP NetSim is running%s                                  %s│%s\n' "$GRN" "$OFF" "$B" "$OFF" "$GRN" "$OFF"
printf '%s│%s                                                          %s│%s\n' "$GRN" "$OFF" "$GRN" "$OFF"
printf '%s│%s    %s%-52s%s  %s│%s\n' "$GRN" "$OFF" "$B" "$URL" "$OFF" "$GRN" "$OFF"
printf '%s│%s                                                          %s│%s\n' "$GRN" "$OFF" "$GRN" "$OFF"
printf '%s│%s    database  %-44s%s│%s\n' "$GRN" "$OFF" "library.db ($N_CH chapters, $N_Q questions)" "$GRN" "$OFF"
printf '%s│%s    log       %-44s%s│%s\n' "$GRN" "$OFF" "$(basename "$LOG_FILE")" "$GRN" "$OFF"
printf '%s│%s    stop      %-44s%s│%s\n' "$GRN" "$OFF" "Ctrl-C, or ./run.sh --stop" "$GRN" "$OFF"
printf '%s╰──────────────────────────────────────────────────────────╯%s\n' "$GRN" "$OFF"
printf '\n%s  live log follows — every request the app serves%s\n\n' "$DIM" "$OFF"

tail -f "$LOG_FILE" &
TAIL_PID=$!
wait "$APP_PID"
