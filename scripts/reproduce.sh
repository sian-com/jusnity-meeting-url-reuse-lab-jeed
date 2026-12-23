#!/usr/bin/env bash
# 修正前の構成で、4つの観点の分離・失効・記録の欠如が実際に起きることを確かめる（127.0.0.1 の演習環境専用）。
# 架空の申込者が、自分の面談で割り当てられた会議の履歴を、通常の操作で開くだけ。推測・総当たり・なりすましは行わない。
# 予約と表示名は実行のたびに新しく作るので、続けて何度でも実行できる。
# 面談枠は、最初からある予約が使っていない pm を使う。am の会議には申込者 A・B の最初の予約（終了も削除もしていない）が
# 残っていて、終了・削除で読めなくなる直し方をしても、その予約の資格で履歴を読めてしまい、層3を正しく判定できないため。
set -euo pipefail

cd "$(dirname "$0")/.."
BASE_URL="http://127.0.0.1:${LAB_PORT:-49440}"
APPLICANT_A_TOKEN="${LAB_APPLICANT_A_TOKEN:-lab-applicant-a-demo-token}"
APPLICANT_B_TOKEN="${LAB_APPLICANT_B_TOKEN:-lab-applicant-b-demo-token}"
STAFF_TOKEN="${LAB_STAFF_TOKEN:-lab-staff-demo-token-change-me}"
export BASE_URL APPLICANT_A_TOKEN APPLICANT_B_TOKEN STAFF_TOKEN

for cmd in curl python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found: ${cmd}" >&2
    exit 1
  fi
done

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 60); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if [[ -n "$resp" ]]; then
    state="$(printf '%s' "$resp" | python3 -c 'import sys,json
try:
    d = json.load(sys.stdin)
except ValueError:
    print("other"); sys.exit(0)
if not isinstance(d, dict) or d.get("service") != "jusnity-interview-room-lab":
    print("other")
elif d.get("seed") == "interview-room-v1":
    print("ready")
else:
    print("waiting")' 2>/dev/null || echo other)"
    if [[ "$state" == "ready" ]]; then
      ready_ok=1
      break
    fi
    if [[ "$state" == "other" ]]; then
      echo "ERROR: ${BASE_URL} answered, but it is not this lab's service (another service on this port?). Set LAB_PORT or stop the other service." >&2
      exit 1
    fi
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: lab service did not become ready on ${BASE_URL}. Run 'docker compose up -d --build' first." >&2
  exit 1
fi
echo "  ready"

python3 - <<'PY'
import json
import os
import secrets
import sys
import urllib.error
import urllib.request

BASE = os.environ["BASE_URL"]
A = os.environ["APPLICANT_A_TOKEN"]
B = os.environ["APPLICANT_B_TOKEN"]
STAFF = os.environ["STAFF_TOKEN"]


def call(method, path, token=None, payload=None, guest=None):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if token is not None:
        req.add_header("Authorization", f"Bearer {token}")
    if guest is not None:
        req.add_header("X-Guest-Code", guest)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            raw, st = r.read().decode("utf-8", "replace"), r.status
    except urllib.error.HTTPError as e:
        raw, st = e.read().decode("utf-8", "replace"), e.code
    except (urllib.error.URLError, OSError) as e:
        return -1, f"connection error: {e}"
    try:
        return st, json.loads(raw) if raw else None
    except ValueError:
        return st, raw


def text_of(obj):
    return obj if isinstance(obj, str) else json.dumps(obj, ensure_ascii=False)


def stop(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def book(token, slot):
    st, b = call("POST", "/api/bookings", token=token, payload={"slot": slot})
    if st != 201:
        stop(f"could not create a booking (HTTP {st})")
    return b


def join(booking, name, token=None, guest=None):
    st, r = call("POST", f"/api/bookings/{booking['booking_id']}/join", token=token, guest=guest, payload={"display_name": name})
    if st != 200:
        stop(f"could not join the interview (HTTP {st}) {text_of(r)[:120]}")


def history(token, booking):
    return call("GET", f"/api/rooms/{booking['room_id']}/history", token=token)


def require_no_open_interview(token, room_id):
    """今回の予約のほかに、同じ会議で終わっていない予約があると、その資格で読めたのかを区別できないので止める。"""
    st, r = call("GET", "/api/bookings", token=token)
    if st != 200 or not isinstance(r, dict):
        stop(f"could not list the applicant's bookings (HTTP {st})")
    if any(x["room_id"] == room_id and x["status"] == "scheduled" and x["booking_id"] not in used for x in r["bookings"]):
        stop("cannot judge Layer 3: the applicant has another open interview in the same meeting. Run 'docker compose down -v', start again, and retry")


SLOT = "pm"  # 最初からある予約が無い面談枠
tag = secrets.token_hex(3)
name_a, name_b, name_g = f"たろう-{tag}", f"はなこ-{tag}", f"ゲスト-{tag}"

print("=== [1] Layer 1: different applicants are given the same meeting ===")
a, b = book(A, SLOT), book(B, SLOT)
if a["room_id"] != b["room_id"] or a["meeting_url"] != b["meeting_url"]:
    stop(f"expected applicants A and B to be given the same meeting, got different meetings ({a['meeting_url']} and {b['meeting_url']})")
print(f"REPRODUCED Layer 1: applicants A and B were both given {a['meeting_url']}")

print("=== [2] Layer 2: the history shows other applicants' display names ===")
join(a, name_a, token=A)
join(b, name_b, token=B)
g = book(B, SLOT)
join(g, name_g, guest=g["guest_code"])
st, h = history(A, a)
if st != 200 or not isinstance(h, dict):
    stop(f"expected applicant A to open the history of the assigned meeting, got HTTP {st}")
for part in ("members", "entries"):
    for name in (name_b, name_g):
        if name not in text_of(h.get(part)):
            stop(f"expected another applicant's display name in '{part}' of the history shown to applicant A, but it was not there")
print(f"REPRODUCED Layer 2: applicant A saw the display names of other applicants ({name_b}, {name_g}) in the member list and the entries")

print("=== [3] Layer 3: the history stays readable after the interview has ended or the applicant was removed ===")
st, _ = call("POST", f"/api/staff/bookings/{b['booking_id']}/remove", token=STAFF)
if st != 200:
    stop(f"staff could not remove applicant B from the meeting (HTTP {st})")
st, h = history(B, b)
if st != 200 or name_a not in text_of(h):
    stop(f"expected applicant B to keep reading the history after being removed, got HTTP {st}")
used = {bk["booking_id"] for bk in (a, b, g)}
require_no_open_interview(B, b["room_id"])
print("  applicant B still read the history after being removed from the meeting")
for bk in (a, b, g):
    st, _ = call("POST", f"/api/staff/bookings/{bk['booking_id']}/end", token=STAFF)
    if st != 200:
        stop(f"staff could not end the interview (HTTP {st})")
st, h = history(A, a)
if st != 200 or name_b not in text_of(h):
    stop(f"expected applicant A to keep reading the history after the interview ended, got HTTP {st}")
require_no_open_interview(A, a["room_id"])
print("REPRODUCED Layer 3: the history was still readable after removal and after the interview ended")

print("=== [4] Layer 4: nothing records who could read which meeting ===")
st, r = call("GET", f"/api/staff/access-records?room_id={a['room_id']}", token=STAFF)
if st != 200 or not isinstance(r, dict) or r.get("records") != []:
    stop(f"expected no access record although the history was read several times, got HTTP {st} {text_of(r)[:120]}")
print("REPRODUCED Layer 4: the history was read several times, but the access record is empty")
PY
echo "ALL REPRODUCTION CHECKS PASSED (4 layers)"
