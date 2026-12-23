"""面談の予約と、会議の履歴を扱う教材用の最小アプリ（127.0.0.1 の演習環境専用・架空データのみ）。"""
import os
import secrets
from typing import Annotated, Literal

import psycopg
from fastapi import Depends, FastAPI, Header, HTTPException, Path, Query
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE = "jusnity-interview-room-lab"
STAFF = "staff"
STAFF_NAME = "面談担当"
ID_PATTERN = r"^[A-Za-z0-9_-]{1,80}$"


def load_tokens() -> dict[str, str]:
    tokens = {
        "applicant-a": os.environ.get("LAB_APPLICANT_A_TOKEN", "").strip(),
        "applicant-b": os.environ.get("LAB_APPLICANT_B_TOKEN", "").strip(),
        STAFF: os.environ.get("LAB_STAFF_TOKEN", "").strip(),
    }
    if not all(tokens.values()) or len(set(tokens.values())) != len(tokens):
        raise RuntimeError("LAB_APPLICANT_A_TOKEN, LAB_APPLICANT_B_TOKEN and LAB_STAFF_TOKEN must be set to different values")
    return tokens


TOKENS = load_tokens()
app = FastAPI(title="Interview room lab", docs_url=None, redoc_url=None, openapi_url=None)

RoomId = Annotated[str, Path(pattern=ID_PATTERN)]
BookingId = Annotated[str, Path(pattern=ID_PATTERN)]


class BookingIn(BaseModel):
    slot: Literal["am", "pm"]


class JoinIn(BaseModel):
    display_name: str = Field(min_length=1, max_length=40, pattern=r"\S")


class MessageIn(BaseModel):
    text: str = Field(min_length=1, max_length=200)


def db() -> psycopg.Connection:
    return psycopg.connect(os.environ["DATABASE_URL"], row_factory=dict_row, connect_timeout=5)


# ---- 認証 ----


def identify(authorization: str | None) -> str | None:
    scheme, _, token = (authorization or "").partition(" ")
    if scheme.lower() != "bearer" or not token:
        return None
    for who, expected in TOKENS.items():
        if secrets.compare_digest(token.encode("utf-8"), expected.encode("utf-8")):
            return who
    return None


def signed_in(authorization: Annotated[str | None, Header()] = None) -> str:
    who = identify(authorization)
    if who is None:
        raise HTTPException(401, "authentication_required")
    return who


def applicant_only(who: Annotated[str, Depends(signed_in)]) -> str:
    if who == STAFF:
        raise HTTPException(403, "applicant_only")
    return who


def staff_only(who: Annotated[str, Depends(signed_in)]) -> str:
    if who != STAFF:
        raise HTTPException(403, "staff_only")
    return who


# ---- 会議の割り当てと履歴 ----


def assign_room(conn: psycopg.Connection, slot: str) -> str:
    """予約に使う会議を決める。面談枠ごとに用意した常設の会議を使う。"""
    return conn.execute("SELECT room_id FROM rooms WHERE slot = %s ORDER BY created_at, room_id LIMIT 1", (slot,)).fetchone()["room_id"]


def is_participant(conn: psycopg.Connection, room_id: str, applicant_id: str) -> bool:
    """サインインしてこの会議に参加した申込者か。"""
    row = conn.execute(
        """SELECT 1 FROM participants p JOIN bookings b ON b.booking_id = p.booking_id
           WHERE p.room_id = %s AND b.applicant_id = %s AND p.join_type = 'signed_in' LIMIT 1""",
        (room_id, applicant_id),
    ).fetchone()
    return row is not None


def room_history(conn: psycopg.Connection, room_id: str) -> dict:
    members = conn.execute(
        "SELECT display_name, 'applicant' AS role, join_type FROM participants WHERE room_id = %s ORDER BY joined_at, booking_id",
        (room_id,),
    ).fetchall()
    entries = conn.execute(
        "SELECT entry_id, role, kind, display_name, text, created_at FROM entries WHERE room_id = %s ORDER BY entry_id",
        (room_id,),
    ).fetchall()
    return {
        "room_id": room_id,
        "members": [{"display_name": STAFF_NAME, "role": "staff", "join_type": "signed_in"}, *members],
        "entries": entries,
    }


def booking_view(row: dict) -> dict:
    return {
        "booking_id": row["booking_id"],
        "slot": row["slot"],
        "status": row["status"],
        "room_id": row["room_id"],
        "meeting_url": f"/meet/{row['room_id']}",
        "guest_code": row["guest_code"],
    }


def get_booking(conn: psycopg.Connection, booking_id: str) -> dict:
    row = conn.execute("SELECT * FROM bookings WHERE booking_id = %s FOR UPDATE", (booking_id,)).fetchone()
    if row is None:
        raise HTTPException(404, "booking_not_found")
    return row


# ---- API ----


@app.get("/ready")
def ready() -> dict:
    try:
        with db() as conn:
            seed = conn.execute("SELECT seed FROM lab_meta").fetchone()["seed"]
    except psycopg.Error:
        raise HTTPException(503, "database_not_ready") from None
    return {"service": SERVICE, "seed": seed}


@app.post("/api/bookings", status_code=201)
def create_booking(body: BookingIn, who: Annotated[str, Depends(applicant_only)]) -> dict:
    with db() as conn:
        row = conn.execute(
            """INSERT INTO bookings (booking_id, applicant_id, slot, room_id, guest_code)
               VALUES (%s, %s, %s, %s, %s) RETURNING *""",
            (f"booking-{secrets.token_hex(6)}", who, body.slot, assign_room(conn, body.slot), secrets.token_urlsafe(16)),
        ).fetchone()
    return booking_view(row)


@app.get("/api/bookings")
def list_bookings(who: Annotated[str, Depends(applicant_only)]) -> dict:
    with db() as conn:
        rows = conn.execute("SELECT * FROM bookings WHERE applicant_id = %s ORDER BY created_at, booking_id", (who,)).fetchall()
    return {"bookings": [booking_view(r) for r in rows]}


@app.post("/api/bookings/{booking_id}/join")
def join(
    booking_id: BookingId,
    body: JoinIn,
    authorization: Annotated[str | None, Header()] = None,
    x_guest_code: Annotated[str | None, Header()] = None,
) -> dict:
    """面談に参加する。サインイン（Bearer）か、予約ごとのゲスト用コード（X-Guest-Code）を使う。"""
    who = identify(authorization)
    if who is None and (authorization is not None or not x_guest_code):
        raise HTTPException(401, "authentication_required")
    with db() as conn:
        booking = get_booking(conn, booking_id)
        if who is not None:
            if booking["applicant_id"] != who:
                raise HTTPException(404, "booking_not_found")
            join_type = "signed_in"
        else:
            if not secrets.compare_digest(x_guest_code.encode("utf-8"), booking["guest_code"].encode("utf-8")):
                raise HTTPException(403, "invalid_guest_code")
            join_type = "guest"
        if booking["status"] != "scheduled":
            raise HTTPException(409, "interview_ended")
        row = conn.execute(
            """INSERT INTO participants (booking_id, room_id, join_type, display_name) VALUES (%s, %s, %s, %s)
               ON CONFLICT (booking_id) DO UPDATE
                 SET display_name = EXCLUDED.display_name,
                     join_type = CASE WHEN participants.join_type = 'signed_in' THEN 'signed_in' ELSE EXCLUDED.join_type END
                 WHERE participants.removed_at IS NULL
               RETURNING booking_id""",
            (booking_id, booking["room_id"], join_type, body.display_name),
        ).fetchone()
        if row is None:
            raise HTTPException(409, "removed_from_meeting")
        conn.execute(
            """INSERT INTO entries (room_id, booking_id, role, kind, display_name, text)
               VALUES (%s, %s, 'applicant', 'joined', %s, '入室しました')""",
            (booking["room_id"], booking_id, body.display_name),
        )
    return {"booking_id": booking_id, "room_id": booking["room_id"], "joined_as": join_type}


@app.get("/api/rooms/{room_id}/history")
def read_history(room_id: RoomId, who: Annotated[str, Depends(signed_in)]) -> dict:
    """会議の参加者一覧と履歴。サインインして参加した申込者と、面談担当が読む。"""
    with db() as conn:
        if who != STAFF and not is_participant(conn, room_id, who):
            raise HTTPException(403, "not_a_participant")
        return room_history(conn, room_id)


@app.post("/api/staff/bookings/{booking_id}/messages", status_code=201)
def send_message(booking_id: BookingId, body: MessageIn, who: Annotated[str, Depends(staff_only)]) -> dict:
    """面談担当から、予約の申込者へ連絡を送る。"""
    with db() as conn:
        booking = get_booking(conn, booking_id)
        row = conn.execute(
            """INSERT INTO entries (room_id, booking_id, role, kind, display_name, text)
               VALUES (%s, %s, 'staff', 'message', %s, %s) RETURNING entry_id""",
            (booking["room_id"], booking_id, STAFF_NAME, body.text),
        ).fetchone()
    return {"entry_id": row["entry_id"], "room_id": booking["room_id"]}


@app.post("/api/staff/bookings/{booking_id}/end")
def end_interview(booking_id: BookingId, who: Annotated[str, Depends(staff_only)]) -> dict:
    """面談を終了する。会議そのものは、同じ会議を使うほかの予約のために残る。"""
    with db() as conn:
        get_booking(conn, booking_id)
        ended = conn.execute(
            "UPDATE bookings SET status = 'ended', ended_at = now() WHERE booking_id = %s AND status = 'scheduled' RETURNING booking_id",
            (booking_id,),
        ).fetchone()
        if ended:
            conn.execute(
                """INSERT INTO entries (room_id, booking_id, role, kind, display_name, text)
                   SELECT room_id, booking_id, 'applicant', 'left', display_name, '退室しました'
                   FROM participants WHERE booking_id = %s""",
                (booking_id,),
            )
    return {"booking_id": booking_id, "status": "ended"}


@app.post("/api/staff/bookings/{booking_id}/remove")
def remove_participant(booking_id: BookingId, who: Annotated[str, Depends(staff_only)]) -> dict:
    """申込者を会議の参加者から外す。"""
    with db() as conn:
        get_booking(conn, booking_id)
        row = conn.execute(
            "UPDATE participants SET removed_at = coalesce(removed_at, now()) WHERE booking_id = %s RETURNING booking_id",
            (booking_id,),
        ).fetchone()
        if row is None:
            raise HTTPException(404, "participant_not_found")
    return {"booking_id": booking_id, "removed": True}


@app.delete("/api/staff/rooms/{room_id}/history")
def delete_history(room_id: RoomId, who: Annotated[str, Depends(staff_only)]) -> dict:
    """保管の期間が終わった会議の履歴を消す。"""
    with db() as conn:
        deleted = conn.execute("DELETE FROM entries WHERE room_id = %s", (room_id,)).rowcount
        conn.execute("DELETE FROM participants WHERE room_id = %s", (room_id,))
        conn.execute("DELETE FROM history_access_logs WHERE room_id = %s", (room_id,))
    return {"room_id": room_id, "deleted_entries": deleted}


@app.get("/api/staff/access-records")
def access_records(who: Annotated[str, Depends(staff_only)], room_id: Annotated[str, Query(pattern=ID_PATTERN)]) -> dict:
    """会議の履歴の閲覧の記録（新しい順に最大500件）。"""
    with db() as conn:
        rows = conn.execute(
            """SELECT log_id, viewer_id, room_id, result, entry_count, created_at
               FROM history_access_logs WHERE room_id = %s ORDER BY log_id DESC LIMIT 500""",
            (room_id,),
        ).fetchall()
    return {"records": rows}
