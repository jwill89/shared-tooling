"""What attackApi (api.js) adds to Schemathesis, which loads this as its hooks file.

Each request comes from a loopback address of its own, 127.x.y.z, so a server that limits
how much one address may ask answers the attack as it would many visitors, with its limits
left as they are. A stream of events is left once it has answered, since it never ends.
What Hypothesis works out on its first use is done before the run's time starts. A run with
no limit of Schemathesis's on its time ends itself when it takes longer than attackApi allows.
Every answer is written to a file, for attackApi to look through for what
a server shouldn't let out.
"""

import json
import os
import threading
from collections.abc import Mapping
from pathlib import Path
from random import SystemRandom
from typing import Any

import schemathesis
from hypothesis import find, settings
from hypothesis import strategies as st
from requests.adapters import HTTPAdapter
from urllib3.connection import HTTPConnection
from urllib3.connectionpool import HTTPConnectionPool

# The longest body looked through, in bytes, and the kinds of body that are.
LARGEST_BODY = 256 * 1024
TEXT = ("json", "text/", "xml")

# Where the answers go, each on a line.
ANSWERS = Path(os.environ["ATTACK_ANSWERS"])

# The headers that sign the run's user in, by name; none for a visitor.
CREDENTIALS: dict[str, str] = json.loads(os.environ["ATTACK_CREDENTIALS"])

# The most seconds the run may take; nothing for no limit of this file's.
LONGEST = os.environ["ATTACK_LONGEST"]
# What the run then ends with, which api.js knows it by.
TOO_SLOW = 124

_lock = threading.Lock()
_connect = HTTPConnection._new_conn
_give_back = HTTPConnectionPool._put_conn
_send = HTTPAdapter.send
# Not random's own functions: Hypothesis seeds those anew for every test case, so each case
# would start from the same address again.
_random = SystemRandom()


def _from_its_own_address(connection: HTTPConnection) -> Any:
    address = ".".join(["127", *(str(_random.randint(1, 254)) for _ in range(3))])
    connection.source_address = (address, 0)
    return _connect(connection)


def _close(pool: HTTPConnectionPool, connection: HTTPConnection | None) -> None:
    # Closed on this side once the answer is read. Asked to close it itself, a server that
    # refuses a request before reading its body cuts the connection while it is still sent.
    if connection is not None:
        connection.close()
    _give_back(pool, connection)


def _leave_a_stream(adapter: HTTPAdapter, *args: Any, **kwargs: Any) -> Any:
    response = _send(adapter, *args, **kwargs)
    if response.headers.get("Content-Type", "").lower().startswith("text/event-stream"):
        # An empty body, so nothing reads on until the server ends the stream.
        response._content = b""
        response.close()
    return response


HTTPAdapter.send = _leave_a_stream
HTTPConnection._new_conn = _from_its_own_address
HTTPConnectionPool._put_conn = _close


def _values(headers: Mapping[str, Any]) -> dict[str, list[str]]:
    return {
        name.lower(): [str(v) for v in value] if isinstance(value, (list, tuple)) else [str(value)]
        for name, value in headers.items()
    }


def _signed_in(headers: Mapping[str, Any]) -> bool:
    # The checks send some requests again without the credentials, or with made-up ones.
    sent = _values(headers)
    return bool(CREDENTIALS) and all(
        value in ", ".join(sent.get(name.lower(), [])) for name, value in CREDENTIALS.items()
    )


def after_call(context: Any, case: Any, response: Any) -> None:
    headers = _values(response.headers)
    kind = headers.get("content-type", [""])[0].lower()
    body = response.content or b""
    readable = len(body) <= LARGEST_BODY and any(part in kind for part in TEXT)
    line = json.dumps(
        {
            "operation": case.operation.label,
            # Methods the path hasn't got are tried under the operation's name too.
            "itsOwn": case.operation.label.startswith(f"{response.request.method} "),
            "signedIn": _signed_in(response.request.headers),
            "status": response.status_code,
            "headers": headers,
            "body": body.decode("utf-8", "replace") if readable else "",
        }
    )
    with _lock, ANSWERS.open("a", encoding="utf-8") as answers:
        answers.write(line + "\n")


# Hypothesis builds its tables of characters for the first pattern it meets, a second or more
# of work. Each operation has a share of the run's time, often less than that, so the first one
# with a pattern would be left with next to none of the requests made for it.
find(st.from_regex(r"^[0-9]{4}-\w+$"), lambda _: True, settings=settings(database=None))

if LONGEST:
    # From in here, since ending uvx from outside leaves what it started running on Windows.
    _end = threading.Timer(float(LONGEST), os._exit, [TOO_SLOW])
    _end.daemon = True
    _end.start()

schemathesis.hook(after_call)
