-- 教材用の架空データ。氏名・表示名・会議・予約はすべてダミー。
CREATE ROLE interview_app LOGIN PASSWORD 'interview_app_demo_pass';

-- 会議。meeting_url は /meet/<room_id>
CREATE TABLE rooms (
    room_id    text PRIMARY KEY,
    slot       text NOT NULL CHECK (slot IN ('am', 'pm')),
    created_at timestamptz NOT NULL DEFAULT now()
);

-- 面談の予約。status は scheduled（予定・面談中）か ended（終了）
CREATE TABLE bookings (
    booking_id   text PRIMARY KEY,
    applicant_id text NOT NULL,
    slot         text NOT NULL CHECK (slot IN ('am', 'pm')),
    room_id      text NOT NULL REFERENCES rooms (room_id),
    guest_code   text NOT NULL,
    status       text NOT NULL DEFAULT 'scheduled' CHECK (status IN ('scheduled', 'ended')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    ended_at     timestamptz
);

-- 会議の参加者。1つの予約につき1行。join_type はサインイン（signed_in）かゲスト（guest）
CREATE TABLE participants (
    booking_id   text PRIMARY KEY REFERENCES bookings (booking_id),
    room_id      text NOT NULL,
    join_type    text NOT NULL CHECK (join_type IN ('signed_in', 'guest')),
    display_name text NOT NULL,
    joined_at    timestamptz NOT NULL DEFAULT now(),
    removed_at   timestamptz
);

-- 会議の履歴（入退室の記録と、面談担当からの連絡）。booking_id はどの予約の面談の記録か
CREATE TABLE entries (
    entry_id     bigserial PRIMARY KEY,
    room_id      text NOT NULL,
    booking_id   text NOT NULL REFERENCES bookings (booking_id),
    role         text NOT NULL CHECK (role IN ('applicant', 'staff')),
    kind         text NOT NULL CHECK (kind IN ('joined', 'left', 'message')),
    display_name text NOT NULL,
    text         text NOT NULL,
    created_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX entries_room_idx ON entries (room_id, entry_id);

-- 履歴の閲覧の記録。viewer_id は applicant-a / applicant-b / staff
CREATE TABLE history_access_logs (
    log_id      bigserial PRIMARY KEY,
    viewer_id   text NOT NULL,
    room_id     text NOT NULL,
    result      text NOT NULL CHECK (result IN ('allowed', 'denied')),
    entry_count integer NOT NULL DEFAULT 0,
    created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX history_access_logs_room_idx ON history_access_logs (room_id, log_id);

INSERT INTO rooms (room_id, slot) VALUES ('room-am', 'am'), ('room-pm', 'pm');

INSERT INTO bookings (booking_id, applicant_id, slot, room_id, guest_code) VALUES
    ('booking-a1', 'applicant-a', 'am', 'room-am', 'guest-demo-a1'),
    ('booking-b1', 'applicant-b', 'am', 'room-am', 'guest-demo-b1');

INSERT INTO participants (booking_id, room_id, join_type, display_name) VALUES
    ('booking-a1', 'room-am', 'signed_in', '山田 太郎'),
    ('booking-b1', 'room-am', 'signed_in', 'はなこ（架空）');

INSERT INTO entries (room_id, booking_id, role, kind, display_name, text) VALUES
    ('room-am', 'booking-a1', 'applicant', 'joined',  '山田 太郎',       '入室しました'),
    ('room-am', 'booking-a1', 'staff',     'message', '面談担当',        '演習用の連絡：面談を始めます'),
    ('room-am', 'booking-b1', 'applicant', 'joined',  'はなこ（架空）',  '入室しました'),
    ('room-am', 'booking-b1', 'staff',     'message', '面談担当',        '演習用の連絡：面談を始めます');

GRANT USAGE ON SCHEMA public TO interview_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON rooms, bookings, participants, entries, history_access_logs TO interview_app;
GRANT USAGE ON SEQUENCE entries_entry_id_seq, history_access_logs_log_id_seq TO interview_app;

-- 起動の確認用。最後に作ることで、初期データがそろったことを示す
CREATE TABLE lab_meta (seed text NOT NULL);
INSERT INTO lab_meta (seed) VALUES ('interview-room-v1');
GRANT SELECT ON lab_meta TO interview_app;
