"""Arena: live rooms (Challenge), squads and their async challenges.

    GET  /v1/arena/status                         what the app may show
    GET  /v1/arena/rooms                          my active/recent rooms
    POST /v1/arena/rooms                          host: open a live room
    POST /v1/arena/rooms/join                     join by 6-character code
    GET  /v1/arena/rooms/{id}                     room state + live question
    GET  /v1/arena/rooms/{id}/question            lightweight live question
    POST /v1/arena/rooms/{id}/start               host: start the countdown
    POST /v1/arena/rooms/{id}/answer              answer the live question
    POST /v1/arena/rooms/{id}/leave               leave / host ends the room
    GET  /v1/arena/squads                         my squads
    POST /v1/arena/squads                         make a squad
    POST /v1/arena/squads/join                    join with an invite code
    GET  /v1/arena/squads/{id}                    one squad + members
    POST /v1/arena/squads/{id}/update             owner: name / ranked stats
    POST /v1/arena/squads/{id}/leave              leave (hands over ownership)
    GET  /v1/arena/squads/{id}/board              week / month / all-time
    GET  /v1/arena/squads/{id}/challenges         open + pending proposals
    POST /v1/arena/squads/{id}/challenges         propose or (owner) post one
    POST /v1/arena/challenges/{id}/decide         owner: approve / reject
    GET  /v1/arena/challenges/{id}                challenge + results board
    POST /v1/arena/challenges/{id}/start          begin my play
    GET  /v1/arena/challenges/{id}/question       next question (one at a time)
    POST /v1/arena/challenges/{id}/answer         answer the open question
    GET  /v1/arena/notices                        inbox
    POST /v1/arena/notices/read                   mark notices read
    GET  /v1/arena/blocks                         my block list
    POST /v1/arena/blocks                         block someone
    POST /v1/arena/blocks/remove                  unblock someone
    POST /v1/arena/reports                        report someone in a room/squad

Every call is signed in and goes through a service-role database function
(0029_arena_squads.sql, 0030_arena_live_rooms.sql). The phone never reads
Arena tables directly, never receives an answer key before it answers, and
never sees an email address.
"""

import logging
import re
import unicodedata
from datetime import datetime, timezone
from typing import Annotated, Literal
from uuid import UUID

from fastapi import APIRouter, BackgroundTasks, HTTPException, Request
from pydantic import BaseModel, Field, StringConstraints, field_validator, model_validator

from .store import RpcError, Store, User

log = logging.getLogger("brainwake.arena")

ShortText = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=120)]


# --------------------------------------------------------------- models

class RoomCreate(BaseModel):
    topics: list[ShortText] = Field(default_factory=list, max_length=50)
    units: list[ShortText] = Field(default_factory=list, max_length=50)
    question_count: int = Field(ge=1, le=50)
    seconds_per_question: int = Field(ge=1, le=300)
    reveal_mode: Literal["each", "end"] = "each"

    @model_validator(mode="after")
    def needs_choice(self):
        if not self.topics and not self.units:
            raise ValueError("Choose at least one topic or unit.")
        return self


class RoomJoin(BaseModel):
    code: Annotated[str, StringConstraints(strip_whitespace=True, min_length=6, max_length=20)]


class RoomAnswer(BaseModel):
    question_id: ShortText
    answer: str = Field("", max_length=1000)
    client_answer_id: UUID


class SquadCreate(BaseModel):
    name: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=60)]
    ranking_stats: list[ShortText] = Field(
        default_factory=lambda: ["correct_answers"], min_length=1, max_length=4)


class SquadJoin(BaseModel):
    code: Annotated[str, StringConstraints(strip_whitespace=True, min_length=6, max_length=20)]


class SquadUpdate(BaseModel):
    name: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=60)] | None = None
    ranking_stats: list[ShortText] | None = Field(default=None, min_length=1, max_length=4)


class ChallengePropose(BaseModel):
    topics: list[ShortText] = Field(min_length=1, max_length=20)
    question_count: int = Field(ge=1, le=50)
    deadline: datetime

    @field_validator("deadline")
    @classmethod
    def needs_timezone(cls, value: datetime) -> datetime:
        if value.tzinfo is None:
            raise ValueError("Include a time zone on the deadline.")
        return value.astimezone(timezone.utc)


class ChallengeDecide(BaseModel):
    approve: bool


class ChallengeAnswer(BaseModel):
    question_id: ShortText
    answer: str = Field("", max_length=1000)
    client_answer_id: UUID


class NoticesRead(BaseModel):
    ids: list[UUID] | None = Field(default=None, max_length=100)


class BlockRequest(BaseModel):
    user_id: UUID


class ReportRequest(BaseModel):
    source: Literal["room", "squad", "challenge"]
    source_id: UUID
    user_id: UUID
    reason: Literal["cheating", "abuse", "spam", "impersonation", "other"]
    note: Annotated[str, StringConstraints(strip_whitespace=True, max_length=500)] = ""


# -------------------------------------------------------- answer marking

_GREEK = {
    "α": "alpha", "β": "beta", "γ": "gamma", "δ": "delta", "ε": "epsilon",
    "κ": "kappa", "λ": "lambda", "ω": "omega", "σ": "sigma", "ς": "sigma",
    "θ": "theta", "ζ": "zeta", "π": "pi", "µ": "mu", "μ": "mu",
}
_FILLERS = {"a", "an", "the", "of", "to", "is", "are", "it", "its", "by", "in",
            "on", "for", "with", "and", "or"}
_DESIGNATORS = {"vitamin", "vit", "hepatitis", "hep", "type", "factor", "group",
                "class", "protein", "grade", "stage", "phase", "complex", "ig",
                "subunit", "chain", "nerve", "level", "zone", "toxin"}
_CONFUSABLES = [
    ("hyper", "hypo"), ("inter", "intra"), ("abduct", "adduct"),
    ("afferent", "efferent"), ("agonist", "antagonist"), ("increas", "decreas"),
    ("systol", "diastol"), ("brady", "tachy"), ("anterior", "posterior"),
    ("superior", "inferior"), ("proximal", "distal"), ("flexion", "extension"),
    ("flexor", "extensor"), ("endo", "exo"), ("macro", "micro"), ("ante", "anti"),
    ("itis", "osis"), ("ectomy", "ostomy"), ("ectomy", "otomy"),
    ("otomy", "ostomy"), ("depolar", "repolar"), ("ileum", "ilium"),
    ("ileum", "ileus"), ("insulin", "inulin"), ("renin", "rennin"),
    ("creatine", "creatinine"), ("melanin", "melatonin"),
    ("digoxin", "digitoxin"), ("lactase", "lactose"), ("amylase", "amylose"),
    ("maltase", "maltose"), ("nitrate", "nitrite"), ("sulfate", "sulfite"),
    ("chloride", "chlorine"), ("iodide", "iodine"), ("ureter", "urethra"),
]


def _fold_spelling(word: str) -> str:
    if any(ch.isdigit() for ch in word):
        return word
    word = word.replace("ae", "e").replace("oe", "e")
    if len(word) >= 5 and word.endswith("our"):
        word = word[:-3] + "or"
    if len(word) >= 5 and word.endswith("ours"):
        word = word[:-4] + "ors"
    return word


def _normalize_tokens(text: str) -> list[str]:
    """Lower case, accents and Greek stripped to plain words, punctuation to
    spaces. Keeps a decimal point inside a number."""
    lowered = text.lower()
    lowered = lowered.replace("n't", " not")
    lowered = "".join(_GREEK.get(ch, ch) for ch in lowered)
    decomposed = unicodedata.normalize("NFKD", lowered)
    plain = "".join(ch for ch in decomposed if not unicodedata.combining(ch))
    plain = plain.replace(",", "") if re.search(r"\d,\d{3}(?!\d)", plain) else plain
    plain = re.sub(r"(?<=\d)\.(?=\d)", "\u0001", plain)
    plain = re.sub(r"[^a-z0-9\s\u0001]", " ", plain)
    plain = plain.replace("\u0001", ".")
    raw = [w for w in plain.split() if w]
    words: list[str] = []
    for word in raw:
        if re.fullmatch(r"\d+\.\d+", word):
            word = word.rstrip("0").rstrip(".")
        elif re.fullmatch(r"\d+", word):
            word = word.lstrip("0") or "0"
        words.append(word)
    tokens: list[str] = []
    for i, word in enumerate(words):
        after_name = bool(tokens) and words[i - 1] in _DESIGNATORS
        filler = word in _FILLERS and not (word == "a" and (i == len(words) - 1 or after_name))
        if not filler:
            tokens.append(_fold_spelling(word))
    return tokens or [_fold_spelling(w) for w in words]


def _levenshtein(a: str, b: str) -> int:
    if a == b:
        return 0
    if len(a) < len(b):
        a, b = b, a
    previous = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        current = [i]
        for j, cb in enumerate(b, 1):
            current.append(min(
                previous[j] + 1,
                current[j - 1] + 1,
                previous[j - 1] + (ca != cb),
            ))
        previous = current
    return previous[-1]


def _split_concepts(text: str) -> list[str]:
    """Split an answer into the parts that must all be said: on + ; , or
    'and', but not inside brackets or between digits."""
    parts: list[str] = []
    buf: list[str] = []
    depth = 0
    i = 0
    while i < len(text):
        ch = text[i]
        if ch in "([":
            depth += 1
        elif ch in ")]" and depth:
            depth -= 1
        if depth == 0:
            if ch in "+;,":
                pieces = "".join(buf).strip()
                if pieces:
                    parts.append(pieces)
                buf = []
                i += 1
                continue
            if text[i:i + 5].lower() == " and " and "".join(buf).strip():
                parts.append("".join(buf).strip())
                buf = []
                i += 5
                continue
        buf.append(ch)
        i += 1
    tail = "".join(buf).strip()
    if tail:
        parts.append(tail)
    return [p for p in parts if p]


def _with_bracket_synonyms(concept: str) -> list[str]:
    result = [concept]
    match = re.search(r"\(([^()]+)\)\s*$", concept)
    if match:
        inner = match.group(1).strip()
        base = concept[:match.start()].strip()
        if inner:
            result.append(inner)
        if base:
            result[0] = base
    return result


def _concept_synonyms(concept: str, alts: list[str] | None = None) -> list[tuple[list[str], str]]:
    wordings: list[str] = _with_bracket_synonyms(concept)
    if alts:
        wordings.extend(a for a in alts if a and a.strip())
    out: list[tuple[list[str], str]] = []
    for wording in wordings:
        tokens = _normalize_tokens(wording)
        if tokens:
            out.append((tokens, "".join(tokens)))
    return out


def _allowed_typos(length: int) -> int:
    return 0 if length <= 4 else (1 if length <= 8 else 2)


def _word_matches(syn: tuple[list[str], str], user_tokens: list[str]) -> tuple[int, int] | None:
    """Returns (start, distance) if a wording appears in the reply."""
    syn_tokens, syn_key = syn
    if not syn_key:
        return None
    lengths = {
        max(1, len(syn_tokens) - 1),
        max(1, len(syn_tokens)),
        len(syn_tokens) + 1,
    }
    allowed = _allowed_typos(sum(ch.isalpha() for ch in syn_key))
    best: tuple[int, int] | None = None
    for width in sorted(lengths):
        if width > len(user_tokens):
            continue
        for start in range(0, len(user_tokens) - width + 1):
            window = user_tokens[start:start + width]
            if start > 0 and user_tokens[start - 1] == "not":
                continue
            key = "".join(window)
            distance = _levenshtein(syn_key, key)
            if distance > allowed:
                continue
            if distance > 0:
                blocked = False
                for left, right in _CONFUSABLES:
                    if ((left in syn_key and right in key) or
                            (right in syn_key and left in key)):
                        blocked = True
                        break
                if blocked:
                    continue
            if best is None or (distance, start) < (best[1], best[0]):
                best = (start, distance)
    return best


def _forms(answer: str, alts: list[str]) -> list[list[list[tuple[list[str], str]]]]:
    base_parts = _split_concepts(answer)
    if not base_parts:
        return []
    base = [_concept_synonyms(p) for p in base_parts]
    forms = [base]
    for alt in alts:
        alt_parts = _split_concepts(alt)
        if not alt_parts:
            continue
        if len(alt_parts) == len(base_parts):
            for i, part in enumerate(alt_parts):
                base[i].extend(_concept_synonyms(part))
        else:
            forms.append([_concept_synonyms(p) for p in alt_parts])
    return forms


def grade_answer(user_answer: str, answer: str, alt_answers: list[str] | None = None,
                 kind: str = "saq") -> bool:
    """Marks a reply on the server. MCQ options must match; short answers
    accept the stored answer, alternatives, concept order and small typos."""
    if not user_answer or not user_answer.strip() or not answer or not answer.strip():
        return False
    if kind == "mcq":
        return _normalize_tokens(user_answer) == _normalize_tokens(answer)
    reply = _normalize_tokens(user_answer)
    if not reply:
        return False
    forms = _forms(answer, list(alt_answers or []))
    for form in forms:
        if all(any(_word_matches(syn, reply) is not None for syn in concept)
               for concept in form):
            # A list of guesses ("A or B or C") earns nothing.
            if len(reply) > 6 and (" or " in user_answer.lower() or "/" in user_answer):
                return False
            return True
    return False


# --------------------------------------------------------------- helpers

def _status_for(code: str) -> int:
    if code == "P0002":
        return 404
    if code == "42501":
        return 403
    if code in ("55000", "23505"):
        return 409
    if code.startswith("23") or code.startswith("22"):
        return 400
    if code.startswith("HTTP"):
        return 400
    return 503


async def _call(store: Store, name: str, **params):
    try:
        return await store.rpc(name, params)
    except RpcError as error:
        status = _status_for(error.code)
        if status == 503:
            log.error("arena rpc %s failed: %s %s", name, error.code, error.message)
            raise HTTPException(503, "Arena is unavailable right now. Try again shortly.")
        raise HTTPException(status, error.message)


def _room_channel(room_id: str) -> str:
    return f"arena:room:{room_id}"


def _squad_channel(squad_id: str) -> str:
    return f"arena:squad:{squad_id}"


def _user_channel(user_id: str) -> str:
    return f"arena:user:{user_id}"


def _hint(tasks: BackgroundTasks, store: Store, kind: str, *channels: str) -> None:
    """Queues a refresh hint after the response so Realtime latency never
    slows down a game action."""
    tasks.add_task(store.broadcast_hints, kind, list(channels))


def build_router(caller) -> APIRouter:
    router = APIRouter(prefix="/v1/arena")

    async def status(request: Request, user: User):
        return await _call(request.app.state.store, "arena_status", actor=user.id)

    # --------------------------------------------------------- live rooms
    @router.get("/rooms")
    async def list_rooms(request: Request, user: User = caller):
        return await _call(request.app.state.store, "arena_list_rooms", actor=user.id)

    @router.post("/rooms")
    async def create_room(body: RoomCreate, request: Request,
                          background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_create_room",
                             actor=user.id, topics=body.topics, units=body.units,
                             question_count=body.question_count,
                             seconds_per_question=body.seconds_per_question,
                             reveal_mode=body.reveal_mode)
        room_id = result["room"]["id"]
        _hint(background_tasks, store, "room_created",
              _room_channel(room_id), _user_channel(user.id))
        return result

    @router.post("/rooms/join")
    async def join_room(body: RoomJoin, request: Request,
                        background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_join_room",
                             actor=user.id, code=body.code)
        room_id = result["room"]["id"]
        _hint(background_tasks, store, "room_joined",
              _room_channel(room_id), _user_channel(user.id))
        return result

    @router.get("/rooms/{room_id}")
    async def get_room(room_id: UUID, request: Request, user: User = caller):
        return await _call(request.app.state.store, "arena_get_room",
                           actor=user.id, room=str(room_id))

    @router.get("/rooms/{room_id}/question")
    async def room_question(room_id: UUID, request: Request, user: User = caller):
        return await _call(request.app.state.store, "arena_room_question",
                           actor=user.id, room=str(room_id))

    @router.post("/rooms/{room_id}/start")
    async def start_room(room_id: UUID, request: Request,
                         background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_start_room",
                             actor=user.id, room=str(room_id))
        _hint(background_tasks, store, "room_started", _room_channel(str(room_id)))
        return result

    @router.post("/rooms/{room_id}/leave")
    async def leave_room(room_id: UUID, request: Request,
                         background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_leave_room",
                             actor=user.id, room=str(room_id))
        _hint(background_tasks, store, "room_left",
              _room_channel(str(room_id)), _user_channel(user.id))
        return result

    @router.post("/rooms/{room_id}/answer")
    async def answer_room(room_id: UUID, body: RoomAnswer, request: Request,
                          background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        key = await _call(store, "arena_room_answer_key",
                          actor=user.id, room=str(room_id),
                          client_answer_id=str(body.client_answer_id))
        if not key or key.get("question_id") != body.question_id:
            raise HTTPException(409, "That is not the live question.")
        correct = grade_answer(body.answer, key.get("answer") or "",
                               key.get("alt_answers") or [], key.get("type") or "saq")
        result = await _call(store, "arena_answer_room_question",
                             actor=user.id, room=str(room_id),
                             question_id=body.question_id, answer=body.answer,
                             correct=correct,
                             client_answer_id=str(body.client_answer_id))
        _hint(background_tasks, store, "room_answered", _room_channel(str(room_id)))
        # In reveal-at-end rooms, hide the verdict and key while the game
        # is still running. The database state does the same on reads.
        if (result.get("reveal_mode") == "end"
                and result.get("room_status") not in ("finished", "cancelled", "expired")):
            answer = result.get("answer")
            if isinstance(answer, dict):
                result["answer"] = {
                    k: answer[k] for k in
                    ("position", "question_id", "answered_at", "submitted")
                    if k in answer
                }
        return result

    # ------------------------------------------------------------- squads
    @router.get("/status")
    async def arena_status(request: Request, user: User = caller):
        return await status(request, user)

    @router.get("/squads")
    async def list_squads(request: Request, user: User = caller):
        return await _call(request.app.state.store, "arena_list_squads", actor=user.id)

    @router.post("/squads")
    async def create_squad(body: SquadCreate, request: Request,
                           background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_create_squad",
                             actor=user.id, squad_name=body.name, stats=body.ranking_stats)
        squad_id = result["squad"]["id"]
        _hint(background_tasks, store, "squad_created",
              _squad_channel(squad_id), _user_channel(user.id))
        return result

    @router.post("/squads/join")
    async def join_squad(body: SquadJoin, request: Request,
                         background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_join_squad",
                             actor=user.id, code=body.code)
        squad_id = result["squad"]["id"]
        _hint(background_tasks, store, "squad_joined",
              _squad_channel(squad_id), _user_channel(user.id))
        return result

    @router.get("/squads/{squad_id}")
    async def get_squad(squad_id: UUID, request: Request, user: User = caller):
        return await _call(request.app.state.store, "arena_get_squad",
                           actor=user.id, squad_id=str(squad_id))

    @router.post("/squads/{squad_id}/update")
    async def update_squad(squad_id: UUID, body: SquadUpdate, request: Request,
                           background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_update_squad",
                             actor=user.id, squad_id=str(squad_id),
                             new_name=body.name, new_stats=body.ranking_stats)
        _hint(background_tasks, store, "squad_updated", _squad_channel(str(squad_id)))
        return result

    @router.post("/squads/{squad_id}/leave")
    async def leave_squad(squad_id: UUID, request: Request,
                          background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_leave_squad",
                             actor=user.id, squad_id=str(squad_id))
        channels = [_squad_channel(str(squad_id)), _user_channel(user.id)]
        if result.get("new_owner_id"):
            channels.append(_user_channel(str(result["new_owner_id"])))
        _hint(background_tasks, store, "squad_left", *channels)
        return result

    @router.get("/squads/{squad_id}/board")
    async def squad_board(squad_id: UUID, request: Request, period: str = "week",
                          user: User = caller):
        return await _call(request.app.state.store, "arena_squad_board",
                           actor=user.id, squad_id=str(squad_id), period=period)

    @router.get("/squads/{squad_id}/challenges")
    async def list_challenges(squad_id: UUID, request: Request, user: User = caller):
        return await _call(request.app.state.store, "arena_list_challenges",
                           actor=user.id, squad_id=str(squad_id))

    @router.post("/squads/{squad_id}/challenges")
    async def propose_challenge(squad_id: UUID, body: ChallengePropose, request: Request,
                                background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_propose_challenge",
                             actor=user.id, squad_id=str(squad_id),
                             topics=body.topics, question_count=body.question_count,
                             deadline=body.deadline.isoformat())
        _hint(background_tasks, store, "challenge_proposed",
              _squad_channel(str(squad_id)), _user_channel(user.id))
        return result

    # --------------------------------------------------------- challenges
    @router.post("/challenges/{challenge_id}/decide")
    async def decide_challenge(challenge_id: UUID, body: ChallengeDecide, request: Request,
                               background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_decide_challenge",
                             actor=user.id, challenge_id=str(challenge_id),
                             approve=body.approve)
        channels = [_squad_channel(str(result["squad_id"]))]
        proposer = result.get("proposed_by")
        if proposer and str(proposer) != user.id:
            channels.append(_user_channel(str(proposer)))
        _hint(background_tasks, store, "challenge_decided", *channels)
        return result

    @router.get("/challenges/{challenge_id}")
    async def challenge_board(challenge_id: UUID, request: Request, user: User = caller):
        return await _call(request.app.state.store, "arena_challenge_board",
                           actor=user.id, challenge_id=str(challenge_id))

    @router.post("/challenges/{challenge_id}/start")
    async def start_challenge(challenge_id: UUID, request: Request,
                              background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_start_challenge_play",
                             actor=user.id, challenge=str(challenge_id))
        channels = [_user_channel(user.id)]
        squad_id = (result.get("challenge") or {}).get("squad_id")
        if squad_id:
            channels.append(_squad_channel(str(squad_id)))
        _hint(background_tasks, store, "challenge_started", *channels)
        return result

    @router.get("/challenges/{challenge_id}/question")
    async def next_question(challenge_id: UUID, request: Request, user: User = caller):
        return await _call(request.app.state.store, "arena_next_challenge_question",
                           actor=user.id, challenge=str(challenge_id))

    @router.post("/challenges/{challenge_id}/answer")
    async def answer_question(challenge_id: UUID, body: ChallengeAnswer, request: Request,
                              background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        key = await _call(store, "arena_challenge_answer_key",
                          actor=user.id, challenge=str(challenge_id),
                          client_answer_id=str(body.client_answer_id))
        if not key or key.get("question_id") != body.question_id:
            raise HTTPException(409, "That is not the next question.")
        correct = grade_answer(body.answer, key.get("answer") or "",
                               key.get("alt_answers") or [], key.get("type") or "saq")
        result = await _call(store, "arena_answer_challenge_question",
                             actor=user.id, challenge=str(challenge_id),
                             question_id=body.question_id, answer=body.answer,
                             correct=correct,
                             client_answer_id=str(body.client_answer_id))
        _hint(background_tasks, store, "challenge_answered", _user_channel(user.id))
        return result

    # ------------------------------------------------------------ notices
    @router.get("/notices")
    async def list_notices(request: Request, user: User = caller):
        return await _call(request.app.state.store, "arena_list_notices", actor=user.id)

    @router.post("/notices/read")
    async def read_notices(body: NoticesRead, request: Request,
                           background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_read_notices",
                             actor=user.id,
                             notice_ids=[str(i) for i in body.ids] if body.ids is not None else None)
        _hint(background_tasks, store, "notices_read", _user_channel(user.id))
        return result

    # ------------------------------------------------- blocks and reports
    @router.get("/blocks")
    async def list_blocks(request: Request, user: User = caller):
        return await _call(request.app.state.store, "arena_list_blocks", actor=user.id)

    @router.post("/blocks")
    async def block_user(body: BlockRequest, request: Request,
                         background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_block_user",
                             actor=user.id, target=str(body.user_id))
        _hint(background_tasks, store, "block_added", _user_channel(user.id))
        return result

    @router.post("/blocks/remove")
    async def unblock_user(body: BlockRequest, request: Request,
                           background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_unblock_user",
                             actor=user.id, target=str(body.user_id))
        _hint(background_tasks, store, "block_removed", _user_channel(user.id))
        return result

    @router.post("/reports")
    async def report_user(body: ReportRequest, request: Request,
                          background_tasks: BackgroundTasks, user: User = caller):
        store = request.app.state.store
        result = await _call(store, "arena_report_user",
                             actor=user.id, source=body.source, source_id=str(body.source_id),
                             reported=str(body.user_id), reason=body.reason, note=body.note)
        _hint(background_tasks, store, "report_submitted", _user_channel(user.id))
        return result

    return router
