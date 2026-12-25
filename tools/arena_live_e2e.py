#!/usr/bin/env python3
"""Live Supabase end-to-end test for Arena (Challenge + Squads).

This talks to a REAL Supabase project: it creates three disposable accounts,
signs them in with passwords, calls the FastAPI routes through TestClient
(using the real Supabase REST/RPC/Realtime services) and checks:

  * plan gating from app_config / profiles;
  * live rooms (create, join, start, timed answers, scoring, ranking,
    reveal-at-end withholding, leaving, host cancellation);
  * squads (invite join, blocks, boards, proposals/approval/rejection,
    notices, async challenge play one question at a time, 1000-point
    scoring, premium challenge staying playable after the owner's plan
    lapses, expiry, leaving/handover and stats removal);
  * reports and display-name-only privacy (emails never appear);
  * private Realtime Broadcast channel authorization + direct delivery, and
    API-originated private hints on arena:user:<id>, arena:room:<id> and
    arena:squad:<id> with minimal payloads.

Everything it creates is deleted in a finally block, and the script checks
that the disposable accounts, rooms, squads and reports are gone.

Run with credentials in the environment (never commit them):

  cd quizalarm_s
  export SUPABASE_URL=https://<project>.supabase.co
  export SUPABASE_PUBLISHABLE_KEY=sb_publishable_...
  export SUPABASE_SECRET_KEY=sb_secret_...
  python tools/arena_live_e2e.py

Needs the API requirements plus httpx and websockets (already used by the
api tests). Do NOT point this at production data you care about: it creates
real Auth users and rows in the question bank's Arena tables, then removes
them.
"""

from __future__ import annotations

import json
import os
import sys
import time
import traceback
import uuid
import warnings
from datetime import datetime, timedelta, timezone
from decimal import Decimal, ROUND_HALF_UP
from pathlib import Path
from urllib.parse import quote, urlsplit

# The live script uses TestClient only to drive the FastAPI app, and holds
# explicit websocket handles so it can send test broadcasts between joins.
warnings.filterwarnings(
    "ignore", message="Using `httpx` with `starlette.testclient` is deprecated.*")
warnings.filterwarnings(
    "ignore", message=r"connect\(\) must be used as a context manager.*")

import httpx  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402
from websockets.sync.client import connect as ws_connect  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "api"))

from app.config import Settings  # noqa: E402
from app.main import create_app  # noqa: E402

PAID_TOPIC = "path-introduction-to-haematology"
FREE_TOPIC = "path-overview-of-the-immune-response"
PAID_TOPIC_2 = "path-general-neoplasia"

# Live-room questions need generous time here because TestClient waits for
# each request's background Realtime broadcast, and the real Supabase
# broadcast API can take a few seconds round-trip from the test machine.
LIVE_SECONDS = 25

STATUS_KEYS = {
    "can_host", "premium_questions", "room_max_players", "max_live_rooms",
    "lobby_minutes", "retention_minutes", "max_questions", "min_seconds",
    "max_seconds", "squad_max_members", "squad_min_answers", "timezone",
    "code_alphabet",
}

checks = 0


def ok(what: str) -> None:
    global checks
    checks += 1
    print(f"  ok {checks:3d}  {what}")


def stage(title: str) -> None:
    print(f"\n== {title}")


def need(name: str) -> str:
    value = os.environ.get(name, "").strip()
    if not value:
        raise SystemExit(f"{name} is not set")
    return value


# --------------------------------------------------------------- direct Supabase

class Direct:
    """Service-role / Auth admin calls that the Flutter app never makes."""

    def __init__(self, url: str, publishable: str, secret: str):
        self.url = url.rstrip("/")
        self.publishable = publishable
        self.secret = secret
        self.http = httpx.Client(timeout=30.0, follow_redirects=False)

    @property
    def secret_headers(self) -> dict[str, str]:
        return {"apikey": self.secret, "Authorization": f"Bearer {self.secret}"}

    def create_user(self, email: str, password: str, name: str) -> dict:
        response = self.http.post(
            f"{self.url}/auth/v1/admin/users",
            headers={**self.secret_headers, "Content-Type": "application/json"},
            json={
                "email": email, "password": password, "email_confirm": True,
                "user_metadata": {"full_name": name},
            },
        )
        assert response.status_code in (200, 201), (
            f"create user {email}: {response.status_code} {response.text[:500]}")
        body = response.json()
        assert body.get("id"), body
        return body

    def delete_user(self, user_id: str) -> int:
        response = self.http.delete(
            f"{self.url}/auth/v1/admin/users/{user_id}", headers=self.secret_headers)
        return response.status_code

    def list_users(self) -> list[dict]:
        response = self.http.get(
            f"{self.url}/auth/v1/admin/users?per_page=1000", headers=self.secret_headers)
        if response.status_code != 200:
            raise AssertionError(f"admin list users: {response.status_code} {response.text[:300]}")
        return response.json().get("users", [])

    def sign_in(self, email: str, password: str) -> str:
        response = self.http.post(
            f"{self.url}/auth/v1/token",
            params={"grant_type": "password"},
            headers={"apikey": self.publishable, "Content-Type": "application/json"},
            json={"email": email, "password": password},
        )
        assert response.status_code == 200, (
            f"sign in {email}: {response.status_code} {response.text[:500]}")
        token = response.json().get("access_token")
        assert token, "sign-in response had no access_token"
        return token

    def patch_profile(self, user_id: str, fields: dict) -> list[dict]:
        response = self.http.patch(
            f"{self.url}/rest/v1/profiles",
            params={"id": f"eq.{user_id}"},
            headers={**self.secret_headers, "Content-Type": "application/json",
                     "Prefer": "return=representation"},
            json=fields,
        )
        assert response.status_code in (200, 204), (
            f"patch profile: {response.status_code} {response.text[:500]}")
        return response.json() if response.content else []

    def get_profile(self, user_id: str) -> dict | None:
        response = self.http.get(
            f"{self.url}/rest/v1/profiles",
            params={"id": f"eq.{user_id}", "select": "*"},
            headers=self.secret_headers,
        )
        assert response.status_code == 200, response.text[:500]
        rows = response.json()
        return rows[0] if rows else None

    def select(self, table: str, filters: dict[str, str]) -> list[dict]:
        response = self.http.get(
            f"{self.url}/rest/v1/{table}",
            params={**filters, "select": "*"},
            headers=self.secret_headers,
        )
        if response.status_code not in (200, 206):
            raise AssertionError(f"select {table}: {response.status_code} {response.text[:300]}")
        return response.json()

    def delete_rows(self, table: str, filters: dict[str, str]) -> int:
        response = self.http.delete(
            f"{self.url}/rest/v1/{table}",
            params=filters,
            headers=self.secret_headers,
        )
        if response.status_code not in (200, 204):
            raise AssertionError(
                f"delete {table} {filters}: {response.status_code} {response.text[:300]}")
        return response.status_code

    def rpc(self, name: str, params: dict):
        response = self.http.post(
            f"{self.url}/rest/v1/rpc/{name}",
            headers={**self.secret_headers, "Content-Type": "application/json"},
            json=params,
        )
        assert response.status_code == 200, (
            f"service rpc {name}: {response.status_code} {response.text[:500]}")
        return response.json()

    def broadcast(self, channel: str, event: str, payload: dict) -> None:
        response = self.http.post(
            f"{self.url}/realtime/v1/api/broadcast",
            headers={**self.secret_headers, "Content-Type": "application/json"},
            json={"messages": [{
                "topic": channel, "event": event, "payload": payload,
                "private": True,
            }]},
        )
        assert response.status_code in (200, 202), (
            f"broadcast {channel}: {response.status_code} {response.text[:500]}")

    def close(self) -> None:
        self.http.close()


# ------------------------------------------------------------------ API wrapper

class ArenaApi:
    def __init__(self, client: TestClient, emails: list[str]):
        self.client = client
        self.emails = emails

    def request(self, method: str, path: str, *, token: str | None = None,
                json_body=None, status: int = 200, contains: str | None = None):
        headers = {"Authorization": f"Bearer {token}"} if token else {}
        response = self.client.request(method, path, headers=headers, json=json_body)
        text = response.text
        for email in self.emails:
            assert email not in text, f"email leaked in {method} {path}: {email}"
        assert response.status_code == status, (
            f"{method} {path}: expected {status}, got {response.status_code}: {text[:1200]}")
        if contains:
            assert contains.lower() in text.lower(), (
                f"{method} {path}: expected {contains!r} in {text[:800]}")
        if not text:
            return None
        try:
            return response.json()
        except ValueError:
            return text

    def get(self, path: str, *, token: str | None = None, status: int = 200,
            contains: str | None = None):
        return self.request("GET", path, token=token, status=status, contains=contains)

    def post(self, path: str, *, token: str | None = None, json_body=None,
             status: int = 200, contains: str | None = None):
        return self.request("POST", path, token=token, json_body=json_body,
                            status=status, contains=contains)


# --------------------------------------------------------------- Realtime client

class RealtimeSub:
    """Same handshake as lib/services/arena_realtime.dart."""

    def __init__(self, ws_url: str, publishable: str, token: str, label: str):
        self.label = label
        uri = (f"{ws_url}/realtime/v1/websocket"
               f"?apikey={quote(publishable)}&vsn=1.0.0")
        self.ws = ws_connect(uri, open_timeout=10, proxy=None)
        self.token = token
        self.ref = 0

    def join(self, channel: str, timeout: float = 8.0) -> dict:
        self.ref += 1
        ref = str(self.ref)
        self.ws.send(json.dumps({
            "topic": f"realtime:{channel}",
            "event": "phx_join",
            "payload": {
                "config": {
                    "broadcast": {"ack": False, "self": False},
                    "presence": {"enabled": False},
                    "postgres_changes": [],
                    "private": True,
                },
                "access_token": self.token,
            },
            "ref": ref,
        }))
        deadline = time.monotonic() + timeout
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                raise AssertionError(
                    f"{self.label}: no phx_reply for join realtime:{channel}")
            message = json.loads(self.ws.recv(timeout=left))
            if (message.get("event") == "phx_reply"
                    and str(message.get("ref")) == ref):
                return message.get("payload") or {}

    def expect_hint(self, channel: str, kind: str, timeout: float = 8.0) -> dict:
        deadline = time.monotonic() + timeout
        seen_types: list[str] = []
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                raise AssertionError(
                    f"{self.label}: no broadcast hint {kind} on {channel} "
                    f"(other messages: {seen_types})")
            message = json.loads(self.ws.recv(timeout=left))
            event = message.get("event")
            topic = message.get("topic")
            if event == "broadcast" and topic == f"realtime:{channel}":
                outer = message.get("payload") or {}
                inner = outer.get("payload") if isinstance(outer, dict) else None
                if isinstance(inner, dict) and inner.get("kind") == kind:
                    return message
            seen_types.append(f"{event}@{topic}")

    def close(self) -> None:
        try:
            self.ws.close()
        except Exception:
            pass


def realtime_case(direct: Direct, ws_url: str, publishable: str, *,
                  label: str, channel: str,
                  allowed: list[tuple[str, str]],
                  denied: list[tuple[str, str]]) -> None:
    opened: list[RealtimeSub] = []
    try:
        allowed_subs = []
        for who, token in allowed:
            sub = RealtimeSub(ws_url, publishable, token, f"{label}:{who}")
            opened.append(sub)
            reply = sub.join(channel)
            assert reply.get("status") == "ok", (
                f"{label}: allowed subscriber {who} was refused: {reply}")
            allowed_subs.append(sub)
        for who, token in denied:
            sub = RealtimeSub(ws_url, publishable, token, f"{label}:{who}")
            opened.append(sub)
            reply = sub.join(channel)
            assert reply.get("status") == "error", (
                f"{label}: unauthorized subscriber {who} joined {channel}: {reply}")
            assert "unauthorized" in json.dumps(reply).lower(), (
                f"{label}: error did not explain Unauthorized: {reply}")

        kind = f"e2e-{uuid.uuid4().hex[:12]}"
        hint = {"kind": kind, "at": datetime.now(timezone.utc).isoformat()}
        direct.broadcast(channel, "hint", hint)
        for sub in allowed_subs:
            message = sub.expect_hint(channel, kind)
            outer = message.get("payload") or {}
            assert outer.get("payload") == hint, (
                f"{label}: hint payload mismatch for {sub.label}: {message}")
        ok(f"Realtime private channel {label}: allowed={len(allowed)} "
           f"rejected={len(denied)} and broadcast delivered")
    finally:
        for sub in opened:
            sub.close()


def api_hint_case(ws_url: str, publishable: str, *,
                  label: str, channel: str,
                  subscriptions: list[tuple[str, str]],
                  trigger,
                  kind: str) -> None:
    """Checks that an Arena API mutation broadcasts the private hint itself."""
    opened: list[RealtimeSub] = []
    try:
        subs = []
        for who, token in subscriptions:
            sub = RealtimeSub(ws_url, publishable, token, f"{label}:{who}")
            opened.append(sub)
            reply = sub.join(channel)
            assert reply.get("status") == "ok", (
                f"{label}: subscriber {who} was refused: {reply}")
            subs.append(sub)
        trigger()
        for sub in subs:
            message = sub.expect_hint(channel, kind)
            outer = message.get("payload") or {}
            hint = outer.get("payload") or {}
            assert set(hint) == {"kind", "at"}, (
                f"{label}: API hint payload was not minimal: {message}")
            assert datetime.fromisoformat(hint["at"]).tzinfo is not None, hint
        ok(f"API broadcast {kind} on {channel} reached {len(subs)} subscriber(s)")
    finally:
        for sub in opened:
            sub.close()


# ----------------------------------------------------------------------- helpers

def expected_live_points(elapsed_ms: int, seconds: int) -> int:
    factor = max(Decimal(0), Decimal(1) - Decimal(elapsed_ms) / Decimal(seconds * 1000))
    return 1000 + int((Decimal(500) * factor).quantize(Decimal("1"), rounding=ROUND_HALF_UP))


def future_iso(seconds: int = 0, hours: int = 0, days: int = 1) -> str:
    return (datetime.now(timezone.utc) + timedelta(
        seconds=seconds, hours=hours, days=days)).isoformat()


def ensure_no_answer_fields(question: dict, where: str) -> None:
    for field in ("answer", "alt_answers", "explanation", "correct", "points"):
        assert field not in question, f"{where}: leaked {field}: {question}"


def cleanup(direct: Direct, *, user_ids: list[str], emails: list[str],
            room_ids: list[str], squad_ids: list[str],
            challenge_ids: list[str], prefix: str) -> list[str]:
    problems: list[str] = []
    # Reports keep rows when accounts are deleted (FK is ON DELETE SET NULL),
    # so remove them first.
    for uid in user_ids:
        for field in ("reporter_id", "reported_id"):
            try:
                direct.delete_rows("user_reports", {field: f"eq.{uid}"})
            except Exception as error:
                problems.append(f"delete report {field}={uid}: {error}")
    for cid in challenge_ids:
        for field in ("source_id",):
            try:
                direct.delete_rows("user_reports", {field: f"eq.{cid}"})
            except Exception:
                pass
    for sid in squad_ids:
        try:
            direct.delete_rows("user_reports", {"source_id": f"eq.{sid}"})
        except Exception:
            pass
    for rid in room_ids:
        try:
            direct.delete_rows("user_reports", {"source_id": f"eq.{rid}"})
        except Exception:
            pass
    for uid in user_ids:
        try:
            status = direct.delete_user(uid)
            if status not in (200, 204, 404):
                problems.append(f"delete auth user {uid}: HTTP {status}")
        except Exception as error:
            problems.append(f"delete auth user {uid}: {error}")

    # Verify nothing disposable remains.
    try:
        leftovers = [u.get("email") for u in direct.list_users()
                     if (u.get("email") or "").startswith(prefix)
                     or u.get("id") in set(user_ids)]
        if leftovers:
            problems.append(f"test auth users remain: {leftovers}")
    except Exception as error:
        problems.append(f"verify auth users: {error}")
    for table, ids, name in (("arena_rooms", room_ids, "rooms"),
                             ("squads", squad_ids, "squads")):
        for item in ids:
            try:
                rows = direct.select(table, {"id": f"eq.{item}"})
                if rows:
                    problems.append(f"test {name} remain: {item}")
            except Exception as error:
                problems.append(f"verify {table} {item}: {error}")
    for uid in user_ids:
        for field in ("reporter_id", "reported_id"):
            try:
                rows = direct.select("user_reports", {field: f"eq.{uid}"})
                if rows:
                    problems.append(f"test reports remain ({field}={uid}): {len(rows)}")
            except Exception as error:
                problems.append(f"verify reports {field}={uid}: {error}")
    for rid in room_ids:
        try:
            if direct.select("arena_room_answers", {"room_id": f"eq.{rid}"}):
                problems.append(f"test room answers remain for {rid}")
        except Exception as error:
            problems.append(f"verify room answers {rid}: {error}")
    for cid in challenge_ids:
        try:
            if direct.select("squad_challenges", {"id": f"eq.{cid}"}):
                problems.append(f"test challenge remains: {cid}")
        except Exception as error:
            problems.append(f"verify challenge {cid}: {error}")
    return problems


# -------------------------------------------------------------------------- main

def run() -> None:
    url = need("SUPABASE_URL").rstrip("/")
    publishable = need("SUPABASE_PUBLISHABLE_KEY")
    secret = need("SUPABASE_SECRET_KEY")
    parsed = urlsplit(url)
    ws_url = f"{'wss' if parsed.scheme == 'https' else 'ws'}://{parsed.netloc}"

    tag = f"{int(time.time())}-{uuid.uuid4().hex[:6]}"
    prefix = f"arena-e2e-{tag}-"
    password = f"Arena!{uuid.uuid4().hex}Aa1"
    specs = {
        "paid": ("paid", "Arena Paid Host"),
        "free_a": ("free-a", "Arena Free A"),
        "free_b": ("free-b", "Arena Free B"),
    }
    emails = {key: f"{prefix}{slug}@example.com" for key, (slug, _) in specs.items()}
    names = {key: name for key, (_, name) in specs.items()}
    user_ids: dict[str, str] = {}
    room_ids: list[str] = []
    squad_ids: list[str] = []
    challenge_ids: list[str] = []
    direct = Direct(url, publishable, secret)
    failure: BaseException | None = None
    cleanup_problems: list[str] = []

    try:
        # ---------------------------------------------------------- accounts
        stage("Accounts, sign-in and plan gating")
        for key, email in emails.items():
            created = direct.create_user(email, password, names[key])
            user_ids[key] = created["id"]
        ok(f"created 3 disposable accounts tagged {prefix}")

        for key, uid in user_ids.items():
            profile = direct.get_profile(uid)
            assert profile is not None, f"profile missing for {key}"
            assert profile.get("display_name") == names[key], profile
            assert profile.get("plan") == "free", profile
        ok("new accounts got free profiles with display names")

        patched = direct.patch_profile(user_ids["paid"], {
            "plan": "premium", "plan_expires_at": "2030-01-01T00:00:00Z",
            "tier": None,
        })
        assert patched and patched[0]["plan"] == "premium", patched
        ok("paid test host profile set to premium")

        tokens = {key: direct.sign_in(email, password) for key, email in emails.items()}
        assert len(set(tokens.values())) == 3
        ok("password sign-in returned three distinct real JWTs")

        settings = Settings(url, publishable, secret)
        with TestClient(create_app(settings)) as test_client:
            api = ArenaApi(test_client, list(emails.values()))
            host, free_a, free_b = tokens["paid"], tokens["free_a"], tokens["free_b"]
            host_id, free_a_id, free_b_id = (
                user_ids["paid"], user_ids["free_a"], user_ids["free_b"])

            api.get("/v1/arena/status", status=401)
            api.get("/v1/arena/status", token="not-a-real-token", status=401)
            ok("Arena status refuses missing/invalid sign-in")

            free_status = api.get("/v1/arena/status", token=free_a)
            paid_status = api.get("/v1/arena/status", token=host)
            assert STATUS_KEYS <= set(free_status), free_status
            assert free_status["can_host"] is False
            assert free_status["premium_questions"] is False
            assert paid_status["can_host"] is True
            assert paid_status["premium_questions"] is True
            assert free_status["room_max_players"] >= 1
            assert free_status["max_questions"] >= 1
            assert free_status["min_seconds"] >= 1
            assert free_status["max_seconds"] >= free_status["min_seconds"]
            assert free_status["timezone"]
            assert free_status["code_alphabet"]
            ok("status exposes app_config limits and gates host/premium by plan")

            # ------------------------------------------------ user Realtime
            stage("Private Realtime user channel")
            realtime_case(
                direct, ws_url, publishable,
                label="user", channel=f"arena:user:{host_id}",
                allowed=[("host", host)],
                denied=[("free-a", free_a)],
            )
            api_hint_case(
                ws_url, publishable,
                label="API user hint", channel=f"arena:user:{host_id}",
                subscriptions=[("host", host)],
                trigger=lambda: api.post("/v1/arena/notices/read", token=host,
                                         json_body={}),
                kind="notices_read",
            )

            # ------------------------------------------------------ live rooms
            stage("Live rooms (Challenge)")
            api.post("/v1/arena/rooms", token=free_a, json_body={
                "topics": [PAID_TOPIC], "question_count": 2,
                "seconds_per_question": 10, "reveal_mode": "each",
            }, status=403, contains="paid plan")
            ok("free account cannot host a live room")

            created = api.post("/v1/arena/rooms", token=host, json_body={
                "topics": [PAID_TOPIC], "question_count": 2,
                "seconds_per_question": LIVE_SECONDS, "reveal_mode": "each",
            })
            room1 = created["room"]
            rid1, code1 = room1["id"], room1["code"]
            room_ids.append(rid1)
            assert room1["status"] == "lobby" and room1["is_host"] is True
            assert room1["uses_premium"] is True
            assert len(code1) == 6 and code1.isupper()
            assert created["question"] is None and created["results"] == []
            assert room1["host_name"] == names["paid"]
            assert all("@" not in p["display_name"] for p in created["players"])
            ok(f"paid host created a premium lobby with code {code1}")

            listed = api.get("/v1/arena/rooms", token=host)
            assert listed["rooms"][0]["id"] == rid1
            assert listed["rooms"][0]["is_host"] is True
            ok("host active-room list includes the new lobby")

            joined_a = api.post("/v1/arena/rooms/join", token=free_a,
                                json_body={"code": code1.lower()})
            assert len(joined_a["players"]) == 2
            assert joined_a["question"] is None
            ok("free player joined a premium room by lowercase code")

            # Room Realtime: free_b is not in the room yet.
            realtime_case(
                direct, ws_url, publishable,
                label="room", channel=f"arena:room:{rid1}",
                allowed=[("host", host), ("free-a", free_a)],
                denied=[("free-b", free_b)],
            )
            joined_b_box: dict = {}
            def join_room_b() -> None:
                joined_b_box["data"] = api.post(
                    "/v1/arena/rooms/join", token=free_b, json_body={"code": code1})
            api_hint_case(
                ws_url, publishable,
                label="API room hint", channel=f"arena:room:{rid1}",
                subscriptions=[("host", host), ("free-a", free_a)],
                trigger=join_room_b,
                kind="room_joined",
            )

            joined_b = joined_b_box["data"]
            assert len(joined_b["players"]) == 3
            ok("third free player joined the lobby")

            api.post(f"/v1/arena/rooms/{rid1}/start", token=free_a,
                     status=403, contains="Only the host")
            ok("guest cannot start a room")

            started = api.post(f"/v1/arena/rooms/{rid1}/start", token=host)
            assert started["room"]["status"] == "playing"
            assert started["room"]["current_index"] == 1
            assert started["question"] and started["question"]["position"] == 1
            ensure_no_answer_fields(started["question"], "started room question")
            assert started["question"]["id"]
            ok("host started the countdown; first live question has no key")

            state_a = api.get(f"/v1/arena/rooms/{rid1}", token=free_a)
            light = api.get(f"/v1/arena/rooms/{rid1}/question", token=free_b)
            assert light["question"]["id"] == state_a["question"]["id"]
            assert light["answered"] is False
            ensure_no_answer_fields(state_a["question"], "guest room state")
            ensure_no_answer_fields(light["question"], "room question endpoint")
            ok("all players see the same live question without answer fields")

            qid1 = state_a["question"]["id"]
            api.post(f"/v1/arena/rooms/{rid1}/answer", token=host, json_body={
                "question_id": "not-the-live-id", "answer": "x",
                "client_answer_id": str(uuid.uuid4()),
            }, status=409, contains="live question")
            ok("answer with a stale question id is refused with 409")

            key1 = direct.rpc("arena_room_answer_key", {
                "actor": free_a_id, "room": rid1, "client_answer_id": None})
            assert key1["question_id"] == qid1 and key1["answer"]
            aid_a1 = str(uuid.uuid4())
            ans_a1 = api.post(f"/v1/arena/rooms/{rid1}/answer", token=free_a,
                              json_body={"question_id": qid1,
                                         "answer": key1["answer"],
                                         "client_answer_id": aid_a1})
            assert ans_a1["answer"]["correct"] is True
            assert ans_a1["answer"]["correct_answer"] == key1["answer"]
            assert ans_a1["finished"] is False
            assert ans_a1["reveal_mode"] == "each"
            points_a1 = ans_a1["answer"]["points"]
            assert points_a1 == expected_live_points(
                ans_a1["answer"]["elapsed_ms"], LIVE_SECONDS), ans_a1
            assert 1000 <= points_a1 <= 1500
            api.post(f"/v1/arena/rooms/{rid1}/answer", token=free_a, json_body={
                "question_id": qid1, "answer": key1["answer"],
                "client_answer_id": str(uuid.uuid4()),
            }, status=400, contains="already answered")
            ok(f"correct live answer scored {points_a1} by the server formula; "
               "double answer refused")

            ans_host1 = api.post(f"/v1/arena/rooms/{rid1}/answer", token=host,
                                 json_body={"question_id": qid1,
                                            "answer": "definitely-wrong",
                                            "client_answer_id": str(uuid.uuid4())})
            assert ans_host1["answer"]["correct"] is False
            assert ans_host1["answer"]["points"] == 0
            ans_b1 = api.post(f"/v1/arena/rooms/{rid1}/answer", token=free_b,
                              json_body={"question_id": qid1,
                                         "answer": "also-wrong",
                                         "client_answer_id": str(uuid.uuid4())})
            assert ans_b1["answer"]["correct"] is False
            assert ans_b1["answer"]["points"] == 0
            ok("wrong live answers score zero")

            left_b = api.post(f"/v1/arena/rooms/{rid1}/leave", token=free_b)
            assert left_b == {"left": True, "room_ended": False, "status": "playing"}
            api.get(f"/v1/arena/rooms/{rid1}", token=free_b, status=403,
                    contains="not in this room")
            ok("free player left the premium room mid-game; state access refused")

            retry_a1 = api.post(f"/v1/arena/rooms/{rid1}/answer", token=free_a,
                                json_body={"question_id": qid1,
                                           "answer": key1["answer"],
                                           "client_answer_id": aid_a1})
            assert retry_a1["answer"] == ans_a1["answer"]
            ok("live answer retry is idempotent")

            # Wait for the next live question (LIVE_SECONDS + 1s network grace).
            deadline = time.monotonic() + LIVE_SECONDS + 18
            q2_payload = None
            while time.monotonic() < deadline:
                current = api.get(f"/v1/arena/rooms/{rid1}", token=free_a)
                question = current.get("question")
                if question and question.get("position") == 2:
                    q2_payload = question
                    break
                time.sleep(0.35)
            assert q2_payload and q2_payload["id"] != qid1, "second question never appeared"
            ensure_no_answer_fields(q2_payload, "second live question")
            ok("server timeline advanced to question 2 after the grace window")

            # free_a gets Q2 right too; host gets it wrong; they tie at zero with free_b.
            key2 = direct.rpc("arena_room_answer_key", {
                "actor": free_a_id, "room": rid1, "client_answer_id": None})
            assert key2["question_id"] == q2_payload["id"]
            aid_a2 = str(uuid.uuid4())
            ans_a2 = api.post(f"/v1/arena/rooms/{rid1}/answer", token=free_a,
                              json_body={"question_id": q2_payload["id"],
                                         "answer": key2["answer"],
                                         "client_answer_id": aid_a2})
            assert ans_a2["answer"]["correct"] is True
            points_a2 = ans_a2["answer"]["points"]
            assert points_a2 == expected_live_points(
                ans_a2["answer"]["elapsed_ms"], LIVE_SECONDS), ans_a2
            assert 1000 <= points_a2 <= 1500
            assert ans_a2["finished"] is False
            ans_host2 = api.post(f"/v1/arena/rooms/{rid1}/answer", token=host,
                                 json_body={"question_id": q2_payload["id"],
                                            "answer": "wrong-q2",
                                            "client_answer_id": str(uuid.uuid4())})
            assert ans_host2["answer"]["correct"] is False
            assert ans_host2["answer"]["points"] == 0
            ok(f"free_a scored {points_a2} on Q2; host answered wrong for 0")

            # Wait for the room to finish (2 questions * LIVE_SECONDS + grace).
            deadline = time.monotonic() + LIVE_SECONDS + 18
            finished = None
            while time.monotonic() < deadline:
                current = api.get(f"/v1/arena/rooms/{rid1}", token=free_a)
                if current["room"]["status"] == "finished":
                    finished = current
                    break
                time.sleep(0.35)
            assert finished, "room did not finish on schedule"
            results = {row["user_id"]: row for row in finished["results"]}
            assert set(results) == {host_id, free_a_id, free_b_id}
            assert results[free_a_id]["score"] == points_a1 + points_a2
            assert results[free_a_id]["correct_count"] == 2
            assert results[free_a_id]["answered_count"] == 2
            assert results[host_id]["score"] == 0
            assert results[host_id]["correct_count"] == 0
            assert results[host_id]["answered_count"] == 2
            assert results[free_b_id]["score"] == 0
            assert results[free_b_id]["left"] is True
            assert results[free_a_id]["rank"] == 1
            assert results[host_id]["rank"] == 2
            assert results[free_b_id]["rank"] == 2  # tied on zero, share rank 2
            assert all("@" not in row["display_name"] for row in finished["results"])
            assert finished["question"] is None
            ok("finished room reveals ranked results, ties share rank and left player")

            retry_finished = api.post(f"/v1/arena/rooms/{rid1}/answer", token=free_a,
                                      json_body={"question_id": q2_payload["id"],
                                                 "answer": key2["answer"],
                                                 "client_answer_id": aid_a2})
            assert retry_finished["answer"]["correct"] is True
            assert retry_finished["answer"]["points"] == points_a2
            after_retry = api.get(f"/v1/arena/rooms/{rid1}", token=free_a)
            assert {r["user_id"]: r["score"] for r in after_retry["results"]}[free_a_id] == points_a1 + points_a2
            ok("retrying a saved answer after room end does not double-score")

            # ------------------------------------------ reveal-at-end room
            stage("Reveal-at-end room and host cancellation")
            created_end = api.post("/v1/arena/rooms", token=host, json_body={
                "topics": [FREE_TOPIC], "question_count": 1,
                "seconds_per_question": LIVE_SECONDS, "reveal_mode": "end",
            })
            room2 = created_end["room"]
            rid2, code2 = room2["id"], room2["code"]
            room_ids.append(rid2)
            assert room2["reveal_mode"] == "end"
            assert room2["uses_premium"] is False
            api.post("/v1/arena/rooms/join", token=free_a, json_body={"code": code2})
            started2 = api.post(f"/v1/arena/rooms/{rid2}/start", token=host)
            assert started2["question"] and started2["room"]["status"] == "playing"
            qid_end = started2["question"]["id"]
            key_end = direct.rpc("arena_room_answer_key", {
                "actor": free_a_id, "room": rid2, "client_answer_id": None})
            assert key_end["question_id"] == qid_end
            aid_end = str(uuid.uuid4())
            ans_end = api.post(f"/v1/arena/rooms/{rid2}/answer", token=free_a,
                               json_body={"question_id": qid_end,
                                          "answer": key_end["answer"],
                                          "client_answer_id": aid_end})
            assert ans_end["reveal_mode"] == "end"
            assert ans_end["room_status"] == "playing"
            assert ans_end["answer"]["submitted"] is True
            assert set(ans_end["answer"]) == {
                "position", "question_id", "answered_at", "submitted"}
            hidden_retry = api.post(f"/v1/arena/rooms/{rid2}/answer", token=free_a,
                                    json_body={"question_id": qid_end,
                                               "answer": key_end["answer"],
                                               "client_answer_id": aid_end})
            assert set(hidden_retry["answer"]) == {
                "position", "question_id", "answered_at", "submitted"}
            live_end = api.get(f"/v1/arena/rooms/{rid2}", token=free_a)
            assert live_end["your_answer"]["submitted"] is True
            assert set(live_end["your_answer"]) == {
                "position", "question_id", "answered_at", "submitted"}
            assert "score" not in live_end["you"]
            assert all("score" not in player for player in live_end["players"])
            assert live_end["results"] == []
            ok("reveal-at-end hides verdict, key and scores while playing (incl. retry)")

            deadline = time.monotonic() + LIVE_SECONDS + 18
            finished_end = None
            while time.monotonic() < deadline:
                current = api.get(f"/v1/arena/rooms/{rid2}", token=free_a)
                if current["room"]["status"] == "finished":
                    finished_end = current
                    break
                time.sleep(0.35)
            assert finished_end, "reveal-at-end room did not finish"
            end_results = {row["user_id"]: row for row in finished_end["results"]}
            assert end_results[free_a_id]["score"] >= 1000
            assert end_results[free_a_id]["correct_count"] == 1
            assert end_results[host_id]["score"] == 0
            revealed = api.post(f"/v1/arena/rooms/{rid2}/answer", token=free_a,
                                json_body={"question_id": qid_end,
                                           "answer": key_end["answer"],
                                           "client_answer_id": aid_end})
            assert revealed["answer"]["correct"] is True
            assert revealed["answer"]["points"] == end_results[free_a_id]["score"]
            assert revealed["answer"]["correct_answer"] == key_end["answer"]
            ok("room end reveals verdict/key; retry returns the saved scoring")

            created_cancel = api.post("/v1/arena/rooms", token=host, json_body={
                "topics": [FREE_TOPIC], "question_count": 1,
                "seconds_per_question": LIVE_SECONDS, "reveal_mode": "each",
            })
            rid3 = created_cancel["room"]["id"]
            room_ids.append(rid3)
            code3 = created_cancel["room"]["code"]
            api.post("/v1/arena/rooms/join", token=free_b, json_body={"code": code3})
            cancelled = api.post(f"/v1/arena/rooms/{rid3}/leave", token=host)
            assert cancelled == {"left": True, "room_ended": True, "status": "cancelled"}
            guest_view = api.get(f"/v1/arena/rooms/{rid3}", token=free_b)
            assert guest_view["room"]["status"] == "cancelled"
            ok("host leaving cancels the room and remaining guests see cancelled state")

            # -------------------------------------------------------- squads
            stage("Squads, blocks, reports and async challenges")
            created_squad = api.post("/v1/arena/squads", token=host, json_body={
                "name": "  Arena Night Owls  ",
                "ranking_stats": ["correct_answers", "accuracy"],
            })
            squad = created_squad["squad"]
            sid, invite = squad["id"], squad["invite_code"]
            squad_ids.append(sid)
            assert squad["name"] == "Arena Night Owls"
            assert squad["is_owner"] is True and squad["your_role"] == "owner"
            assert squad["owner_name"] == names["paid"]
            assert len(squad["ranking_stats"]) == 2
            assert len(invite) == 6 and invite.isupper()
            assert len(created_squad["members"]) == 1
            ok(f"paid owner created squad with invite code {invite}")

            joined_squad_a = api.post("/v1/arena/squads/join", token=free_a,
                                      json_body={"code": invite.lower()})
            assert joined_squad_a["squad"]["your_role"] == "member"
            assert len(joined_squad_a["members"]) == 2
            api.get(f"/v1/arena/squads/{sid}", token=free_b,
                    status=403, contains="not in this squad")
            ok("member joined by lowercase invite; nonmember detail is 403")

            my_squads = api.get("/v1/arena/squads", token=free_a)
            assert my_squads["squads"][0]["id"] == sid
            assert my_squads["squads"][0]["member_count"] == 2
            ok("my squads list shows membership and member count")

            # Squad Realtime before free_b joins.
            realtime_case(
                direct, ws_url, publishable,
                label="squad", channel=f"arena:squad:{sid}",
                allowed=[("host", host), ("free-a", free_a)],
                denied=[("free-b", free_b)],
            )

            api.post(f"/v1/arena/squads/{sid}/update", token=free_a,
                     json_body={"name": "Hijacked"}, status=403,
                     contains="Only the squad owner")
            changed_box: dict = {}
            def rename_squad() -> None:
                changed_box["data"] = api.post(
                    f"/v1/arena/squads/{sid}/update", token=host,
                    json_body={"name": "Arena Owls",
                               "ranking_stats": ["accuracy", "active_days"]})
            api_hint_case(
                ws_url, publishable,
                label="API squad hint", channel=f"arena:squad:{sid}",
                subscriptions=[("host", host), ("free-a", free_a)],
                trigger=rename_squad,
                kind="squad_updated",
            )
            changed = changed_box["data"]
            assert changed["squad"]["name"] == "Arena Owls"
            assert changed["squad"]["ranking_stats"] == ["accuracy", "active_days"]
            ok("only the owner can rename/rank a squad")

            # Blocks
            blocked = api.post("/v1/arena/blocks", token=free_a,
                               json_body={"user_id": free_b_id})
            assert blocked == {"blocked": True, "user_id": free_b_id}
            listed_blocks = api.get("/v1/arena/blocks", token=free_a)
            assert listed_blocks["blocks"][0]["user_id"] == free_b_id
            assert listed_blocks["blocks"][0]["display_name"] == names["free_b"]
            api.post("/v1/arena/blocks", token=free_a,
                     json_body={"user_id": free_a_id}, status=400,
                     contains="cannot block yourself")
            ok("block list shows display name only; self-block refused")

            api.post("/v1/arena/squads/join", token=free_b,
                     json_body={"code": invite}, status=400, contains="blocked")
            ok("blocked account cannot join the blocker's squad")

            for period in ("week", "month", "all"):
                board = api.get(f"/v1/arena/squads/{sid}/board?period={period}",
                                token=free_a)
                assert board["period"] == period
                assert board["squad_id"] == sid
                assert board["ranking_stats"] == ["accuracy", "active_days"]
                assert len(board["rows"]) == 2
                assert any(row["is_you"] for row in board["rows"])
                assert all("@" not in row["display_name"] for row in board["rows"])
            api.get(f"/v1/arena/squads/{sid}/board?period=year", token=free_a,
                    status=400, contains="week, month or all")
            ok("squad board week/month/all follow ranking_stats with display names")

            unblocked = api.post("/v1/arena/blocks/remove", token=free_a,
                                 json_body={"user_id": free_b_id})
            assert unblocked == {"blocked": False, "user_id": free_b_id}
            assert api.get("/v1/arena/blocks", token=free_a)["blocks"] == []
            joined_squad_b = api.post("/v1/arena/squads/join", token=free_b,
                                      json_body={"code": invite})
            assert len(joined_squad_b["members"]) == 3
            ok("unblocked account can join; squad has three members")

            # Reports
            report = api.post("/v1/arena/reports", token=free_a, json_body={
                "source": "squad", "source_id": sid, "user_id": free_b_id,
                "reason": "spam", "note": "  posting lots  ",
            })
            assert report["status"] == "open" and report["id"]
            report_id = report["id"]
            api.post("/v1/arena/reports", token=free_a, json_body={
                "source": "squad", "source_id": sid, "user_id": free_b_id,
                "reason": "spam", "note": "again",
            }, status=409, contains="already reported")
            api.post("/v1/arena/reports", token=free_a, json_body={
                "source": "squad", "source_id": sid, "user_id": free_a_id,
                "reason": "spam",
            }, status=400)
            api.post("/v1/arena/reports", token=free_a, json_body={
                "source": "squad", "source_id": str(uuid.uuid4()),
                "user_id": free_b_id, "reason": "spam",
            }, status=403, contains="only report someone in your squad")
            api.post("/v1/arena/reports", token=free_a, json_body={
                "source": "email", "source_id": sid, "user_id": free_b_id,
                "reason": "spam",
            }, status=422)
            ok("reports validate source/reason/self, refuse duplicates and non-members")

            # ---------------------------------------- proposal / approval
            prop_open = api.post(f"/v1/arena/squads/{sid}/challenges", token=free_a,
                                 json_body={"topics": [FREE_TOPIC], "question_count": 2,
                                            "deadline": future_iso()})
            cid_approved = prop_open["id"]
            challenge_ids.append(cid_approved)
            assert prop_open["status"] == "pending"
            assert prop_open["uses_premium"] is False
            ensure_no_answer_fields(prop_open, "proposal")
            owner_list = api.get(f"/v1/arena/squads/{sid}/challenges", token=host)
            assert [c["id"] for c in owner_list["pending"]] == [cid_approved]
            proposer_list = api.get(f"/v1/arena/squads/{sid}/challenges", token=free_a)
            assert [c["id"] for c in proposer_list["pending"]] == [cid_approved]
            other_list = api.get(f"/v1/arena/squads/{sid}/challenges", token=free_b)
            assert other_list["pending"] == []
            owner_squad = api.get(f"/v1/arena/squads/{sid}", token=host)
            assert any(c["id"] == cid_approved for c in owner_squad["pending_proposals"])
            api.post(f"/v1/arena/challenges/{cid_approved}/decide", token=free_a,
                     json_body={"approve": True}, status=403,
                     contains="Only the squad owner")
            approved = api.post(f"/v1/arena/challenges/{cid_approved}/decide",
                                token=host, json_body={"approve": True})
            assert approved["status"] == "open"
            assert approved["playable"] is True
            ok("member proposal is pending; only owner approves it to open")

            notices_b = api.get("/v1/arena/notices", token=free_b)
            posted_notice = next((n for n in notices_b["notices"]
                                  if n["challenge_id"] == cid_approved
                                  and n["kind"] == "challenge_posted"), None)
            assert posted_notice is not None, notices_b
            assert posted_notice["squad_name"] == "Arena Owls"
            assert notices_b["unread"] >= 1
            before_unread = notices_b["unread"]
            marked = api.post("/v1/arena/notices/read", token=free_b,
                              json_body={"ids": [posted_notice["id"]]})
            assert marked["marked"] == 1 and marked["unread"] == before_unread - 1
            ok("approval created a notice; member can mark it read")

            prop_reject = api.post(f"/v1/arena/squads/{sid}/challenges", token=free_b,
                                   json_body={"topics": [FREE_TOPIC], "question_count": 1,
                                              "deadline": future_iso()})
            cid_rejected = prop_reject["id"]
            challenge_ids.append(cid_rejected)
            assert prop_reject["status"] == "pending"
            rejected = api.post(f"/v1/arena/challenges/{cid_rejected}/decide",
                                token=host, json_body={"approve": False})
            assert rejected["status"] == "rejected"
            rejected_notices = api.get("/v1/arena/notices", token=free_b)
            assert any(n["challenge_id"] == cid_rejected
                       and n["kind"] == "challenge_rejected"
                       for n in rejected_notices["notices"])
            ok("rejected proposal notifies the proposer with a notice")

            # -------------------------------------- async challenge play
            premium_post = api.post(f"/v1/arena/squads/{sid}/challenges", token=host,
                                    json_body={"topics": [PAID_TOPIC],
                                               "question_count": 2,
                                               "deadline": future_iso()})
            cid_premium = premium_post["id"]
            challenge_ids.append(cid_premium)
            assert premium_post["status"] == "open"
            assert premium_post["uses_premium"] is True
            ok("premium owner posted an open premium squad challenge")

            started_a = api.post(f"/v1/arena/challenges/{cid_premium}/start",
                                 token=free_a)
            assert started_a["play"]["status"] == "playing"
            assert started_a["play"]["score"] == 0
            qa1 = api.get(f"/v1/arena/challenges/{cid_premium}/question", token=free_a)
            assert qa1["finished"] is False
            assert qa1["question"]["position"] == 1
            ensure_no_answer_fields(qa1["question"], "challenge question 1")
            qa1_again = api.get(f"/v1/arena/challenges/{cid_premium}/question",
                                token=free_a)
            assert qa1_again["question"]["id"] == qa1["question"]["id"]
            ok("async play hands out question 1 only, repeating it while unanswered")

            api.post(f"/v1/arena/challenges/{cid_premium}/answer", token=free_a,
                     json_body={"question_id": "stale",
                                "answer": "x",
                                "client_answer_id": str(uuid.uuid4())},
                     status=409, contains="next question")
            key_ca1 = direct.rpc("arena_challenge_answer_key", {
                "actor": free_a_id, "challenge": cid_premium,
                "client_answer_id": None})
            assert key_ca1["question_id"] == qa1["question"]["id"]
            caid1 = str(uuid.uuid4())
            answer_a1 = api.post(f"/v1/arena/challenges/{cid_premium}/answer",
                                 token=free_a, json_body={
                                     "question_id": qa1["question"]["id"],
                                     "answer": "definitely-wrong",
                                     "client_answer_id": caid1})
            assert answer_a1["answer"]["correct"] is False
            assert answer_a1["answer"]["points"] == 0
            assert answer_a1["finished"] is False
            assert answer_a1["play"]["answered_count"] == 1
            ok("wrong async answer scores 0 and advances the play")

            qa2 = api.get(f"/v1/arena/challenges/{cid_premium}/question", token=free_a)
            assert qa2["question"]["position"] == 2
            ensure_no_answer_fields(qa2["question"], "challenge question 2")
            key_ca2 = direct.rpc("arena_challenge_answer_key", {
                "actor": free_a_id, "challenge": cid_premium,
                "client_answer_id": None})
            assert key_ca2["question_id"] == qa2["question"]["id"]
            caid2 = str(uuid.uuid4())
            answer_a2 = api.post(f"/v1/arena/challenges/{cid_premium}/answer",
                                 token=free_a, json_body={
                                     "question_id": qa2["question"]["id"],
                                     "answer": key_ca2["answer"],
                                     "client_answer_id": caid2})
            assert answer_a2["answer"]["correct"] is True
            assert answer_a2["answer"]["points"] == 1000
            assert answer_a2["finished"] is True
            assert answer_a2["play"]["status"] == "finished"
            assert answer_a2["play"]["score"] == 1000
            assert answer_a2["play"]["correct_count"] == 1
            assert answer_a2["play"]["answered_count"] == 2
            retry_a2 = api.post(f"/v1/arena/challenges/{cid_premium}/answer",
                                token=free_a, json_body={
                                    "question_id": qa2["question"]["id"],
                                    "answer": key_ca2["answer"],
                                    "client_answer_id": caid2})
            assert retry_a2["play"]["score"] == 1000
            assert retry_a2["answer"]["points"] == 1000
            done_a = api.get(f"/v1/arena/challenges/{cid_premium}/question",
                             token=free_a)
            assert done_a["finished"] is True
            ok("correct async answer scores 1000; idempotent retry finishes the play")

            started_b = api.post(f"/v1/arena/challenges/{cid_premium}/start",
                                 token=free_b)
            assert started_b["play"]["status"] == "playing"
            for expected_pos in (1, 2):
                step = api.get(f"/v1/arena/challenges/{cid_premium}/question",
                               token=free_b)
                assert step["question"]["position"] == expected_pos
                ensure_no_answer_fields(step["question"], "free_b challenge question")
                key = direct.rpc("arena_challenge_answer_key", {
                    "actor": free_b_id, "challenge": cid_premium,
                    "client_answer_id": None})
                assert key["question_id"] == step["question"]["id"]
                result = api.post(f"/v1/arena/challenges/{cid_premium}/answer",
                                  token=free_b, json_body={
                                      "question_id": step["question"]["id"],
                                      "answer": key["answer"],
                                      "client_answer_id": str(uuid.uuid4())})
                assert result["answer"]["correct"] is True
                assert result["answer"]["points"] == 1000
            assert result["finished"] is True
            assert result["play"]["score"] == 2000
            board_premium = api.get(f"/v1/arena/challenges/{cid_premium}", token=host)
            board_rows = {row["user_id"]: row for row in board_premium["board"]}
            assert board_rows[free_b_id]["score"] == 2000
            assert board_rows[free_b_id]["rank"] == 1
            assert board_rows[free_a_id]["score"] == 1000
            assert board_rows[free_a_id]["rank"] == 2
            assert board_premium["challenge"]["finished_players"] == 2
            assert all("@" not in row["display_name"]
                       for row in board_premium["board"])
            ok("challenge board ranks players by score with display names only")

            # ---------------------- plan lapse does not close posted premium
            stage("Plan lapse, expiry, leaving and ownership handover")
            direct.patch_profile(user_ids["paid"], {"plan": "free"})
            lapsed_status = api.get("/v1/arena/status", token=host)
            assert lapsed_status["can_host"] is False
            assert lapsed_status["premium_questions"] is False
            api.post("/v1/arena/rooms", token=host, json_body={
                "topics": [FREE_TOPIC], "question_count": 1,
                "seconds_per_question": 10, "reveal_mode": "each",
            }, status=403, contains="paid plan")
            api.post(f"/v1/arena/squads/{sid}/challenges", token=host, json_body={
                "topics": [PAID_TOPIC], "question_count": 1,
                "deadline": future_iso(),
            }, status=403, contains="plan does not include premium questions")
            api.post(f"/v1/arena/squads/{sid}/challenges", token=free_a, json_body={
                "topics": [PAID_TOPIC_2], "question_count": 1,
                "deadline": future_iso(),
            }, status=403, contains="plan does not include premium questions")
            ok("lapsed owner cannot host a room or post/propose a new premium challenge")

            still_open = api.get(f"/v1/arena/challenges/{cid_premium}", token=host)
            assert still_open["challenge"]["status"] == "open"
            assert still_open["challenge"]["uses_premium"] is True
            assert still_open["challenge"]["playable"] is True
            still_list = api.get(f"/v1/arena/squads/{sid}/challenges", token=free_a)
            assert any(c["id"] == cid_premium for c in still_list["open"])
            started_host = api.post(f"/v1/arena/challenges/{cid_premium}/start",
                                    token=host)
            assert started_host["play"]["status"] == "playing"
            for expected_pos in (1, 2):
                step = api.get(f"/v1/arena/challenges/{cid_premium}/question",
                               token=host)
                assert step["question"]["position"] == expected_pos
                key = direct.rpc("arena_challenge_answer_key", {
                    "actor": host_id, "challenge": cid_premium,
                    "client_answer_id": None})
                assert key["question_id"] == step["question"]["id"]
                result = api.post(f"/v1/arena/challenges/{cid_premium}/answer",
                                  token=host, json_body={
                                      "question_id": step["question"]["id"],
                                      "answer": key["answer"] if expected_pos == 1 else "wrong",
                                      "client_answer_id": str(uuid.uuid4())})
            assert result["finished"] is True
            assert result["play"]["score"] == 1000
            ok("already-posted premium challenge stays playable after plan lapse")

            # Challenge expiry
            expiring = api.post(f"/v1/arena/squads/{sid}/challenges", token=host,
                                json_body={"topics": [FREE_TOPIC], "question_count": 1,
                                           "deadline": future_iso(seconds=2, days=0)})
            cid_expire = expiring["id"]
            challenge_ids.append(cid_expire)
            assert expiring["status"] == "open"
            time.sleep(3.2)
            expired_view = api.get(f"/v1/arena/challenges/{cid_expire}", token=free_a)
            assert expired_view["challenge"]["status"] == "expired"
            assert expired_view["challenge"]["playable"] is False
            open_list = api.get(f"/v1/arena/squads/{sid}/challenges", token=free_a)
            assert all(c["id"] != cid_expire for c in open_list["open"])
            api.post(f"/v1/arena/challenges/{cid_expire}/start", token=free_a,
                     status=400, contains="not open")
            ok("challenge past its deadline expires, leaves open list and refuses play")

            # Leaving removes stats and notices, then owner handover
            left_a = api.post(f"/v1/arena/squads/{sid}/leave", token=free_a)
            assert left_a == {"left": True, "deleted": False, "new_owner_id": None}
            api.get(f"/v1/arena/squads/{sid}", token=free_a, status=403)
            api.get(f"/v1/arena/challenges/{cid_premium}", token=free_a, status=403)
            board_after_leave = api.get(f"/v1/arena/challenges/{cid_premium}",
                                        token=free_b)
            players_left = {row["user_id"] for row in board_after_leave["board"]}
            assert free_a_id not in players_left
            assert players_left == {free_b_id, host_id}
            notices_after = api.get("/v1/arena/notices", token=free_a)
            assert all(n["squad_id"] != sid for n in notices_after["notices"])
            board_surface = api.get(f"/v1/arena/squads/{sid}/board", token=free_b)
            assert all(row["user_id"] != free_a_id for row in board_surface["rows"])
            ok("leaving removes the member's challenge results, notices and board row")

            left_owner = api.post(f"/v1/arena/squads/{sid}/leave", token=host)
            assert left_owner == {"left": True, "deleted": False,
                                  "new_owner_id": free_b_id}
            taken = api.get(f"/v1/arena/squads/{sid}", token=free_b)
            assert taken["squad"]["is_owner"] is True
            assert taken["squad"]["your_role"] == "owner"
            assert taken["squad"]["owner_id"] == free_b_id
            ok("owner leaving hands ownership to the remaining member")

            last_out = api.post(f"/v1/arena/squads/{sid}/leave", token=free_b)
            assert last_out == {"left": True, "deleted": True}
            api.get(f"/v1/arena/squads/{sid}", token=free_b, status=404)
            ok("last member leaving deletes the squad")

            # Make sure the final loaded views contain no emails anywhere.
            sample_views = [
                "/v1/arena/status", "/v1/arena/rooms", "/v1/arena/squads",
                "/v1/arena/notices", "/v1/arena/blocks",
            ]
            for path in sample_views:
                api.get(path, token=free_b)
            ok("Arena views remained free of email addresses throughout")

    except BaseException as error:
        failure = error
        traceback.print_exc()
    finally:
        print("\n== Cleanup")
        cleanup_problems = cleanup(
            direct, user_ids=list(user_ids.values()), emails=list(emails.values()),
            room_ids=room_ids, squad_ids=squad_ids,
            challenge_ids=challenge_ids, prefix=prefix)
        direct.close()
        if cleanup_problems:
            print("CLEANUP PROBLEMS:")
            for problem in cleanup_problems:
                print("  -", problem)
        else:
            print(f"  ok cleanup removed test users, rooms, squads, challenges and reports "
                  f"for prefix {prefix}")

    if failure is not None:
        raise failure
    if cleanup_problems:
        raise AssertionError("cleanup left test data: " + "; ".join(cleanup_problems))
    print(f"\nPASSED: Arena live Supabase E2E ({checks} checks)")


if __name__ == "__main__":
    run()
