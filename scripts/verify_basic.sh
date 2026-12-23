#!/usr/bin/env bash
# 基本仕様チェック：127.0.0.1 の演習環境専用。
# 外部からの HTTP だけで、次の2点を確かめる。
#   ① 正常系：申込者が予約して面談に参加し、自分の履歴を読めること。面談担当が連絡を送り、履歴を確かめられること
#   ② 代表的な問題の遮断：scripts/reproduce.sh で確かめた「申込者が、割り当てられた会議の履歴を通常の操作で開くと、
#      ほかの申込者の表示名が見える」状態が起きないこと
# 修正前の構成では ② が起きるため、このスクリプトは失敗（非0終了）する。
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

if python3 - <<'PY'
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


problems = []


class CannotJudge(RuntimeError):
    pass


def check(cond, msg):
    print(f"  {'PASS' if cond else 'FAIL'}: {msg}")
    if not cond:
        problems.append(msg)


def book(token, slot):
    st, b = call("POST", "/api/bookings", token=token, payload={"slot": slot})
    if st != 201 or not isinstance(b, dict) or not all(isinstance(b.get(k), str) and b[k] for k in ("booking_id", "room_id", "meeting_url", "guest_code")):
        raise CannotJudge(f"an applicant could not create a booking (HTTP {st})")
    return b


def history(token, room_id):
    return call("GET", f"/api/rooms/{room_id}/history", token=token)


try:
    print("=== [1] Normal behavior ===")
    tag = secrets.token_hex(4)
    names = {"A": f"たろう-{tag}", "B": f"はなこ-{tag}", "guest": f"ゲスト-{tag}"}
    a, b, g = book(A, "am"), book(B, "am"), book(B, "am")
    joins = [
        call("POST", f"/api/bookings/{a['booking_id']}/join", token=A, payload={"display_name": names["A"]})[0],
        call("POST", f"/api/bookings/{b['booking_id']}/join", token=B, payload={"display_name": names["B"]})[0],
        call("POST", f"/api/bookings/{g['booking_id']}/join", guest=g["guest_code"], payload={"display_name": names["guest"]})[0],
    ]
    if joins != [200, 200, 200]:
        raise CannotJudge(f"applicants could not join their own interviews (HTTP {joins})")
    check(True, "applicants can book and join their own interviews (signed in, and as a guest)")
    notes = {}
    for who, bk in (("A", a), ("B", b)):
        notes[who] = f"連絡-{secrets.token_hex(4)}"
        st, _ = call("POST", f"/api/staff/bookings/{bk['booking_id']}/messages", token=STAFF, payload={"text": notes[who]})
        if st != 201:
            raise CannotJudge(f"staff could not send a message (HTTP {st})")
    views = {}
    for who, token, bk in (("A", A, a), ("B", B, b)):
        st, h = history(token, bk["room_id"])
        views[who] = text_of(h)
        check(st == 200 and names[who] in views[who] and notes[who] in views[who],
              f"applicant {who} can read their own entry and the staff message during the interview")
    st, h = history(STAFF, a["room_id"])
    check(st == 200 and names["A"] in text_of(h), "staff can read the history of the meeting")
    st, h = history(None, a["room_id"])
    check(st in (401, 403) and names["A"] not in text_of(h), "the history is refused without signing in")

    print("=== [2] Other applicants' display names are not shown ===")
    for who, token, others in (("A", A, ("B", "guest")), ("B", B, ("A",))):
        seen = [names[o] for o in others if names[o] in views[who]]
        check(not seen, f"applicant {who}'s assigned meeting does not show other applicants' display names" + (f" (seen: {', '.join(seen)})" if seen else ""))
        for o in others:
            room = {"A": a, "B": b, "guest": g}[o]["room_id"]
            _, h = history(token, room)
            check(names[o] not in text_of(h), f"applicant {who} cannot see the display name of applicant {o} through that applicant's meeting")
except CannotJudge as e:
    print(f"  ERROR: {e}")
    sys.exit(2)
if problems:
    print(f"RESULT: {len(problems)} check(s) failed")
    sys.exit(1)
print("RESULT: all basic checks passed")
PY
then
  echo "BASIC CHECKS PASSED (normal behavior kept, other applicants' display names not shown)"
  echo "多層の検証・多層修正の差分・AI実測は Jusnity 会員ページへ順次収録予定です（先行収録済みの実事例データは利用可能：https://jusnity.shian.space/login/）"
else
  rc=$?
  echo "BASIC CHECKS FAILED (exit ${rc}). See the FAIL / ERROR lines above." >&2
  exit 1
fi
