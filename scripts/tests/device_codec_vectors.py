"""Builds the shared device link and send-to-TV vectors from the oracle and the written rules.

Run `python3 scripts/tests/test_device_codec_twins.py --write` to rewrite the two fixture files; the twins check
fails when a fixture differs from what this builder produces. Every key here is a fixed TEST key derived from a
label, so the fixtures carry no real secret and the app never embeds one.
"""
import hashlib

import device_codec_oracle as o
import device_codec_rules as r

T0 = 1_765_432_100_000
TEST_NOTE = "Fixed test keys derived from labels, for these vectors only. Never use them in the app."


def enc(value):
    return o.canonical(value)


def nonce(label):
    return r.test_bytes("nonce " + label, 12)


# ---- device link ----

VAULT = r.test_bytes("device link vault key")
OTHER_VAULT = r.test_bytes("device link other account vault key")
KEY = r.command_key(VAULT)
SEEDS = {name: r.test_bytes("device link seed " + name) for name in ("sender", "receiver", "other", "unlisted")}
PUBLIC = {name: o.ed25519_public(seed) for name, seed in SEEDS.items()}
IDS = {name: r.device_id(key) for name, key in PUBLIC.items()}
# A registry entry whose id does not belong to its key: the id binding must refuse it.
MISBOUND_ID = r.device_id(r.test_bytes("device link misbound id"))
REGISTRY = {IDS["sender"]: PUBLIC["sender"], IDS["receiver"]: PUBLIC["receiver"], IDS["other"]: PUBLIC["other"],
            MISBOUND_ID: PUBLIC["sender"]}

COMMANDS = [
    ("play", {"type": "play"}), ("pause", {"type": "pause"}), ("stop", {"type": "stop"}),
    ("seek", {"type": "seek", "positionMs": 754_321}),
    ("seekBy back ten seconds", {"type": "seekBy", "deltaMs": -10_000}),
    ("open with the exact source", {"type": "open", "mediaId": "tt0903747", "videoId": "tt0903747:1:1",
                                    "sourceKey": "usenet:release/7f3a9c→ Breaking épisode", "positionMs": 1_250_000}),
    ("open the title only", {"type": "open", "mediaId": "tt0111161"}),
    ("next episode", {"type": "nextEpisode"}), ("previous episode", {"type": "previousEpisode"}),
    ("skip intro", {"type": "skipIntro"}),
    ("audio track", {"type": "audioTrack", "trackId": "2"}),
    ("subtitle track", {"type": "subtitleTrack", "trackId": "eng-1"}),
    ("subtitles off", {"type": "subtitleTrack", "trackId": None}),
    ("subtitle delay", {"type": "subtitleDelay", "delayMs": -1500}),
    ("subtitle style", {"type": "subtitleStyle", "sizePercent": 120, "textColor": "FFD60A", "backgroundOpacityPercent": 40}),
    ("subtitle size only", {"type": "subtitleStyle", "sizePercent": 300}),
    ("audio preset", {"type": "audioPreset", "preset": "dialogue"}),
    ("sleep timer", {"type": "sleepTimer", "minutes": 45}),
    ("sleep timer off", {"type": "sleepTimer", "minutes": 0}),
    ("phone keyboard", {"type": "keyboardText", "text": "Pâtisserie \"rêve\" \\ ⭐", "submit": False}),
    ("phone keyboard submit empty", {"type": "keyboardText", "text": "", "submit": True}),
    ("move playback here", {"type": "movePlaybackHere"}),
]

INVALID_COMMANDS = [
    ("unknown type", b'{"type":"rewind"}'),
    ("extra field", b'{"type":"play","x":1}'),
    ("position past one day", b'{"positionMs":86400001,"type":"seek"}'),
    ("negative position", b'{"positionMs":-1,"type":"seek"}'),
    ("zero seek step", b'{"deltaMs":0,"type":"seekBy"}'),
    ("missing field", b'{"type":"seek"}'),
    ("whitespace", b'{"type": "play"}'),
    ("keys out of order", b'{"type":"seek","positionMs":5}'),
    ("duplicate key", b'{"type":"play","type":"play"}'),
    ("decimal number", b'{"positionMs":1.0,"type":"seek"}'),
    ("exponent number", b'{"positionMs":1e3,"type":"seek"}'),
    ("leading zero", b'{"positionMs":05,"type":"seek"}'),
    ("negative zero", b'{"deltaMs":-0,"type":"seekBy"}'),
    ("number as text", b'{"positionMs":"5","type":"seek"}'),
    ("line break in typed text", b'{"submit":false,"text":"a\\nb","type":"keyboardText"}'),
    ("escaped slash", b'{"mediaId":"a\\/b","type":"open"}'),
    ("unicode escape for a plain letter", b'{"type":"pl\\u0061y"}'),
    ("lone surrogate", b'{"submit":false,"text":"\\ud800","type":"keyboardText"}'),
    ("raw invalid utf8", b'{"submit":false,"text":"\xff","type":"keyboardText"}'),
    ("encoded surrogate", b'{"submit":false,"text":"\xed\xa0\x80","type":"keyboardText"}'),
    ("overlong slash", b'{"submit":false,"text":"\xc0\xaf","type":"keyboardText"}'),
    ("raw tab", b'{"submit":false,"text":"a\tb","type":"keyboardText"}'),
    ("delete character", b'{"submit":false,"text":"a\x7fb","type":"keyboardText"}'),
    ("submit as text", b'{"submit":"no","text":"","type":"keyboardText"}'),
    ("empty style", b'{"type":"subtitleStyle"}'),
    ("lowercase colour", b'{"textColor":"ffd60a","type":"subtitleStyle"}'),
    ("style too small", b'{"sizePercent":49,"type":"subtitleStyle"}'),
    ("unknown preset", b'{"preset":"loud","type":"audioPreset"}'),
    ("sleep past twelve hours", b'{"minutes":721,"type":"sleepTimer"}'),
    ("space in media id", b'{"mediaId":"tt 1","type":"open"}'),
    ("empty track", b'{"trackId":"","type":"audioTrack"}'),
    ("audio track off", b'{"trackId":null,"type":"audioTrack"}'),
    ("empty source key", b'{"mediaId":"tt1","sourceKey":"","type":"open"}'),
    ("subtitle delay too far", b'{"delayMs":600001,"type":"subtitleDelay"}'),
    ("not an object", b'["play"]'),
    ("nested too deep", b'{"type":"play","x":{"y":{"z":[1]}}}'),
    ("trailing bytes", b'{"type":"play"}x'),
    ("unsafe integer", b'{"positionMs":9007199254740993,"type":"seek"}'),
    # A member named __proto__ is an ordinary member everywhere, so it is an unknown field like any other.
    ("a member named __proto__ holding an object", b'{"__proto__":{},"type":"play"}'),
    ("a member named __proto__ holding a number", b'{"__proto__":1,"type":"play"}'),
    ("a source key hidden in a member named __proto__",
     b'{"__proto__":{"sourceKey":"https://other.example/x"},"mediaId":"tt1","type":"open"}'),
]


def seal_wire(plain, sequence, sent_at, label, *, to=None, seed="sender", sign_seed=None, key=KEY,
              aad_sequence=None, sender_id=None, version=1, edit=None):
    sender = sender_id or IDS[seed]
    receiver = to or IDS["receiver"]
    nb = o.b64url(nonce(label))
    header = r.header_text(sender, receiver, sequence, sent_at, nb)
    aad = r.header_text(sender, receiver, aad_sequence, sent_at, nb) if aad_sequence else header
    box = o.b64url(o.aes_gcm_seal(key, nonce(label), plain, aad.encode()))
    signature = o.ed25519_sign(SEEDS[sign_seed or seed], (header + "\n" + box).encode())
    envelope = {"box": box, "from": sender, "nonce": nb, "sentAt": sent_at, "seq": sequence,
                "sig": o.b64url(signature), "to": receiver, "v": version}
    if edit:
        edit(envelope)
    return enc(envelope).decode("utf-8"), header, box, o.b64url(signature)


def resign(envelope):
    header = r.header_text(envelope["from"], envelope["to"], envelope["seq"], envelope["sentAt"], envelope["nonce"])
    envelope["sig"] = o.b64url(o.ed25519_sign(SEEDS["sender"], (header + "\n" + envelope["box"]).encode()))


def flip_last_char(text):
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    return text[:-1] + alphabet[(alphabet.index(text[-1]) + 1) % 64]


def malleable(signature_text):
    """The same signature with S + L: verifies on a lax checker, so every twin must refuse it."""
    signature = o.unb64url(signature_text)
    scalar = int.from_bytes(signature[32:], "little") + o.Q
    assert scalar < 2 ** 256
    return o.b64url(signature[:32] + scalar.to_bytes(32, "little"))


def device_link_vectors():
    seals, opens = [], []
    picks = ["play", "seek", "open with the exact source", "subtitles off", "phone keyboard", "move playback here"]
    table = dict(COMMANDS)
    for index, name in enumerate(picks):
        plain = enc(table[name])
        wire, header, box, signature = seal_wire(plain, 41 + index, T0 + index * 1000, "seal " + name)
        seals.append({"id": name, "command": plain.decode(), "to": IDS["receiver"], "sequence": 41 + index,
                      "sentAtMs": T0 + index * 1000, "nonce": o.b64url(nonce("seal " + name)), "header": header,
                      "box": box, "signature": signature, "wire": wire})
        opens.append({"id": "opens: " + name, "wire": wire, "receiver": "receiver", "outcome": "opened"})

    base = enc({"type": "play"})

    def variant(label, expected, **options):
        opens.append({"id": label, "wire": seal_wire(base, 7, T0, "variant " + label, **options)[0],
                      "receiver": options.pop("receiver", "receiver"), "outcome": expected})

    def edited(label, expected, edit, sign_again=False):
        def apply(envelope):
            edit(envelope)
            if sign_again:
                resign(envelope)
        variant(label, expected, edit=apply)

    def raw(label, expected, text):
        opens.append({"id": label, "wire": text, "receiver": "receiver", "outcome": expected})

    good = seal_wire(base, 7, T0, "variant good")[0]
    opens.append({"id": "a command for this device opens", "wire": good, "receiver": "receiver", "outcome": "opened"})
    opens.append({"id": "another device on the account refuses it", "wire": good, "receiver": "other",
                  "outcome": "notForThisDevice"})
    variant("sealed under another account's key", "unreadable", key=r.command_key(OTHER_VAULT))
    variant("box bound to a different sequence", "unreadable", aad_sequence=8)
    variant("signed by another device", "badSignature", sign_seed="other")
    edited("box changed after signing", "badSignature", lambda e: e.update(box=flip_last_char(e["box"][:-2]) + e["box"][-2:]))
    edited("sequence changed after signing", "badSignature", lambda e: e.update(seq=e["seq"] + 1))
    edited("signature changed", "badSignature", lambda e: e.update(sig=flip_last_char(e["sig"][:1]) + e["sig"][1:]))
    edited("signature with S plus the group order", "badSignature", lambda e: e.update(sig=malleable(e["sig"])))
    variant("a device not on the account", "unknownSender", seed="unlisted")
    variant("an id that is not its key's id", "unknownSender", sender_id=MISBOUND_ID)
    variant("a newer version", "unsupportedVersion", version=2)
    edited("a newer version with new fields", "unsupportedVersion", lambda e: e.update(v=2, route="x"))
    variant("version zero", "malformed", version=0)
    edited("version as text", "malformed", lambda e: e.update(v="1"))
    edited("extra field", "malformed", lambda e: e.update(x=1))
    edited("missing signature", "malformed", lambda e: e.pop("sig"))
    edited("sequence as text", "malformed", lambda e: e.update(seq="7"))
    edited("sequence zero", "malformed", lambda e: e.update(seq=0), sign_again=True)
    edited("negative sent time", "malformed", lambda e: e.update(sentAt=-1), sign_again=True)
    edited("sequence past the safe integer", "malformed", lambda e: e.update(seq=r.MAX_SAFE + 1))
    edited("nonce of eleven bytes", "malformed", lambda e: e.update(nonce=o.b64url(bytes(11))), sign_again=True)
    edited("signature of sixty three bytes", "malformed", lambda e: e.update(sig=o.b64url(bytes(63))))
    edited("box of only a tag", "malformed", lambda e: e.update(box=o.b64url(bytes(16))), sign_again=True)
    edited("padded nonce", "malformed", lambda e: e.update(nonce=e["nonce"] + "=="))
    edited("signature with stray bits", "malformed", lambda e: e.update(sig=flip_last_char(e["sig"])))
    edited("standard base64 letter", "malformed", lambda e: e.update(box="+" + e["box"][1:]))
    edited("short device id", "malformed", lambda e: e.update(to=e["to"][:21]), sign_again=True)
    raw("whitespace", "malformed", good.replace(",", ", ", 1))
    raw("keys out of order", "malformed", good.replace('{"box"', '{"v":1,"box"', 1).replace(',"v":1}', "}"))
    raw("leading zero", "malformed", good.replace('"seq":7', '"seq":07'))
    raw("not an object", "malformed", "[]")
    raw("empty", "malformed", "")
    raw("null", "malformed", "null")
    raw("a member named __proto__", "malformed", good.replace("{", '{"__proto__":1,', 1))

    for index, (label, plain) in enumerate(INVALID_COMMANDS):
        wire = seal_wire(plain, 300 + index, T0, "invalid " + label)[0]
        opens.append({"id": "command: " + label, "wire": wire, "receiver": "receiver", "outcome": "invalidCommand"})

    registry = {IDS["receiver"]: "receiver", IDS["other"]: "other"}
    for vector in opens:
        outcome, fields, plain = r.dl_open(vector["wire"], KEY, IDS[vector["receiver"]], REGISTRY)
        assert outcome == vector["outcome"], (vector["id"], outcome)
        if fields:
            vector.update(fields, command=plain.decode("utf-8"))
    assert set(registry.values()) == {"receiver", "other"}
    return seals, opens


def replay_vectors():
    def wire(sequence, sent_at, label, seed="sender"):
        return seal_wire(enc({"type": "pause"}), sequence, sent_at, label, seed=seed)[0]

    fresh = [
        (wire(100, T0, "r1"), T0 + 500, "opened"),
        (wire(100, T0, "r1"), T0 + 600, "replayed"),
        (wire(99, T0 + 100, "r0"), T0 + 600, "replayed"),
        (wire(101, T0 + 700, "r1"), T0 + 700, "replayed"),
        (wire(102, T0 - 121_000, "r3"), T0 + 800, "stale"),
        (wire(103, T0 + 800 + 120_001, "r4"), T0 + 800, "stale"),
        (wire(104, T0 + 800, "r5"), T0 + 800, "opened"),
        (wire(1, T0 + 900, "o1", seed="other"), T0 + 900, "opened"),
        (wire(104, T0 + 800, "r5"), T0 + 500_000, "stale"),
        (wire(105, T0 + 1000, "r6"), T0 + 1000 + 120_000, "opened"),
        (wire(106, T0 + 1000 + 2 * 120_000, "r7"), T0 + 1000 + 120_000, "opened"),
    ]
    restored = [(wire(500, T0, "h500"), T0, "replayed"), (wire(501, T0, "h501"), T0, "opened")]
    scenarios = [("a fresh guard", {}, fresh), ("a guard restored from its saved high water", {IDS["sender"]: 500}, restored)]
    out = []
    for label, high_water, steps in scenarios:
        guard = r.Guard(high_water)
        rows = []
        for text, now, expected in steps:
            outcome, fields, _ = r.dl_open(text, KEY, IDS["receiver"], REGISTRY)
            assert outcome == "opened"
            outcome = guard.admit(fields["from"], fields["sequence"], fields["nonce"], fields["sentAtMs"], now)
            assert outcome == expected, (label, outcome, expected)
            rows.append({"wire": text, "nowMs": now, "outcome": outcome})
        out.append({"id": label, "highWater": high_water, "steps": rows, "highWaterAfter": dict(guard.high_water)})
    return out


def guard_vectors():
    """Header-only steps for the memory limits: the least recently heard sender is forgotten first, its nonces are not.

    Sender 0 is heard again before the guard fills, so a guard that forgot the first sender it ever saw (first in,
    first out) would forget the sender still in use and fail these steps.
    """
    window = r.DL["freshnessWindowMs"]
    steps = []
    guard = r.Guard()

    def step(sender, sequence, label, sent_at, now, expected):
        outcome = guard.admit(sender, sequence, label, sent_at, now)
        assert outcome == expected, (sender, sequence, outcome, expected)
        steps.append({"from": sender, "sequence": sequence, "nonce": label, "sentAtMs": sent_at, "nowMs": now,
                      "outcome": outcome})

    memory = r.DL["senderMemory"]
    names = [r.device_id(r.test_bytes("guard sender %d" % i)) for i in range(memory + 1)]
    for i, name in enumerate(names[:memory]):
        step(name, 10, o.b64url(nonce("guard %d" % i)), T0, T0, "opened")
    step(names[0], 11, o.b64url(nonce("guard 0 again")), T0, T0, "opened")
    step(names[memory], 10, o.b64url(nonce("guard %d" % memory)), T0, T0, "opened")
    step(names[0], 11, o.b64url(nonce("guard 0 replay")), T0, T0 + 1, "replayed")
    step(names[1], 10, o.b64url(nonce("guard 1")), T0, T0 + 2, "replayed")
    step(names[1], 9, o.b64url(nonce("guard 1 older")), T0, T0 + 3, "opened")
    step(names[2], 10, o.b64url(nonce("guard 2")), T0, T0 + 4, "replayed")
    step(names[2], 10, o.b64url(nonce("guard 2 again")), T0, T0 + 5, "opened")
    step(names[3], 11, o.b64url(nonce("guard 3 later")), T0 + window + 6, T0 + window + 6, "opened")
    step(names[4], 10, o.b64url(nonce("guard 4")), T0, T0 + window + 7, "stale")
    step(names[4], 11, o.b64url(nonce("guard 4")), T0 + window + 7, T0 + window + 7, "opened")
    after = dict(guard.high_water)
    assert names[0] in after and names[1] in after and names[5] not in after, "least recently heard goes first"
    return {"steps": steps, "highWaterAfter": after}


def sequence_vectors():
    cases = [(0, T0), (T0 + 5, T0), (T0, T0), (0, 0), (r.MAX_SAFE - 1, 0), (r.MAX_SAFE, 0), (-1, T0), (0, -1)]
    return [{"previous": p, "nowMs": n, "next": r.next_sequence(p, n)} for p, n in cases]


def device_link_fixture():
    seals, opens = device_link_vectors()
    identities = {name: {"seed": o.b64url(SEEDS[name]), "publicKey": o.b64url(PUBLIC[name]), "deviceId": IDS[name]}
                  for name in SEEDS}
    return {
        "schema": "vortx.device-link.vectors", "version": 1, "note": TEST_NOTE,
        "constants": r.DL, "reasons": r.DL_REASONS,
        "commandTypes": {k: {"required": v[0], "optional": v[1]} for k, v in r.DL_COMMANDS.items()},
        "vaultKey": o.b64url(VAULT), "commandKey": o.b64url(KEY), "identities": identities,
        "registry": [{"deviceId": k, "publicKey": o.b64url(v)} for k, v in REGISTRY.items()],
        "nextSequence": sequence_vectors(),
        "commands": [{"id": label, "canonical": enc(value).decode("utf-8")} for label, value in COMMANDS],
        "seal": seals, "open": opens, "replay": replay_vectors(), "guard": guard_vectors(),
    }


# ---- send to TV ----

X_PRIVATE = {name: r.test_bytes("send to tv private " + name) for name in ("tv", "sender", "otherTv")}
X_PUBLIC = {name: o.x25519_public(key) for name, key in X_PRIVATE.items()}
SRT = ("1\r\n00:00:01,000 --> 00:00:03,500\r\nHello there.\r\n\r\n"
       "2\r\n00:00:04,000 --> 00:00:06,000\r\nCafé ✓\r\n").encode("utf-8")


def subtitle(data=SRT, **extra):
    item = {"type": "subtitleFile", "fileName": "Episode 1.en.srt", "data": o.b64url(data)}
    item.update(extra)
    return item


def provider(**extra):
    item = {"type": "usenetProvider", "name": "Home news", "host": "news.example.net", "port": 563, "useSSL": True,
            "username": "viewer", "password": "p@ss: \"w0rd\" ✓", "maxConnections": 20}
    item.update(extra)
    return item


INDEXER = {"type": "indexer", "name": "Indexer One", "endpoint": "https://indexer.example/api",
           "apiKey": "0123456789abcdef0123456789abcdef"}
ADDON = {"type": "addon", "url": "https://addon.example/abc123/manifest.json"}

PAYLOADS = [
    ("everything at once", [provider(), provider(name="Backup block", host="bonus.example.org", port=119,
                                                 useSSL=False, username="u2", password="x", maxConnections=8),
                            INDEXER, ADDON, {"type": "apiKey", "service": "tmdb", "key": "tmdb-test-key-1234"},
                            {"type": "apiKey", "service": "realDebrid", "key": "RDTESTKEY"},
                            subtitle(language="en")]),
    ("one add-on", [{"type": "addon", "url": "http://192.168.1.20:7000/manifest.json"}]),
    ("one subtitle file", [subtitle()]),
    # The most a TV's indexer list holds, one name at the 100 byte limit (50 two byte letters).
    ("eight indexers, one name at the limit",
     [dict(INDEXER, name="Indexer %d" % i) for i in range(7)] + [dict(INDEXER, name="\u00e9" * 50)]),
]


def bad(items, label):
    return label, enc({"items": items, "v": 1})


INVALID_PAYLOADS = [
    bad([], "no items"),
    bad([{"type": "font", "data": "AA"}], "unknown item"),
    bad([dict(ADDON, x=1)], "extra field"),
    bad([provider(port=0)], "port zero"), bad([provider(port=65536)], "port too high"),
    bad([provider(maxConnections=0)], "no connections"), bad([provider(maxConnections=101)], "too many connections"),
    bad([provider(host="news.example.net:563")], "port inside host"), bad([provider(host="news example")], "space in host"),
    bad([provider(host="-bad.example")], "label starts with a dash"), bad([provider(host="news.example.")], "trailing dot"),
    bad([provider(name="   ")], "blank name"), bad([provider(password="a\nb")], "line break in password"),
    bad([provider(name=chr(0xFEFF))], "byte order mark name"),
    bad([provider(name=chr(0xA0) + chr(0x3000) + chr(0x2028))], "no-break, ideographic and line separator name"),
    bad([provider(username="")], "empty username"), bad([provider(useSSL="yes")], "ssl as text"),
    bad([dict(INDEXER, endpoint="http://indexer.example/api")], "plain http indexer"),
    bad([dict(INDEXER, endpoint="https://indexer.example/a pi")], "space in endpoint"),
    bad([dict(INDEXER, apiKey="abc def")], "space in indexer key"),
    bad([{"type": "addon", "url": "ftp://addon.example/manifest.json"}], "add-on over ftp"),
    bad([{"type": "addon", "url": "https:///manifest.json"}], "add-on without a host"),
    bad([ADDON, ADDON], "the same add-on twice"),
    bad([{"type": "addon", "url": "https://addon.example/é/manifest.json"}], "non ascii add-on address"),
    bad([{"type": "apiKey", "service": "netflix", "key": "k"}], "unknown key service"),
    bad([{"type": "apiKey", "service": "tmdb", "key": "a"}, {"type": "apiKey", "service": "tmdb", "key": "b"}],
        "the same service twice"),
    bad([subtitle(), subtitle()], "two subtitle files"),
    bad([subtitle(fileName="../x.srt")], "path in file name"), bad([subtitle(fileName="..")], "dot dot file name"),
    bad([subtitle(fileName=chr(0xFEFF))], "byte order mark file name"),
    bad([subtitle(language="e")], "language too short"), bad([dict(subtitle(), data="")], "empty file"),
    bad([dict(subtitle(), data=o.b64url(SRT) + "=")], "padded file data"),
    bad([provider(name="Server %d" % i) for i in range(17)], "seventeen usenet servers"),
    bad([{"type": "addon", "url": "https://addon.example/%d/manifest.json" % i} for i in range(31)], "thirty one add-ons"),
    bad([dict(INDEXER, name="Indexer %d" % i) for i in range(9)], "nine indexers"),
    bad([dict(INDEXER, name="\u00e9" * 50 + "a")], "an indexer name of 101 bytes"),
    ("a newer payload", enc({"items": [ADDON], "v": 2})),
    ("whitespace", b'{"items": [{"type":"addon","url":"https://addon.example/manifest.json"}],"v":1}'),
    ("items not a list", enc({"items": ADDON, "v": 1})),
    bad([dict(ADDON, **{"__proto__": 1})], "an item member named __proto__"),
    ("a payload member named __proto__", enc({"__proto__": 1, "items": [ADDON], "v": 1})),
]


def seal_envelope(plain, label, *, tv="tv", sender="sender", sender_public=None, aad=None, edit=None, version=1):
    public = sender_public if sender_public is not None else X_PUBLIC[sender]
    shared = o.x25519(X_PRIVATE[sender], X_PUBLIC[tv])
    key, code = r.st_keys(shared, X_PUBLIC[tv], public)
    box = nonce(label) + o.aes_gcm_seal(key, nonce(label), plain, (aad or r.ST["aad"]).encode())
    envelope = {"box": o.b64url(box), "sender": o.b64url(public), "v": version}
    if edit:
        edit(envelope)
    return enc(envelope).decode("utf-8"), code


def send_to_tv_fixture():
    seals, opens = [], []
    for label, items in PAYLOADS:
        plain = enc({"items": items, "v": 1})
        envelope, code = seal_envelope(plain, "seal " + label)
        seals.append({"id": label, "payload": plain.decode("utf-8"), "nonce": o.b64url(nonce("seal " + label)),
                      "envelope": envelope, "matchCode": code})
        opens.append({"id": "opens: " + label, "envelope": envelope, "tv": "tv", "outcome": "opened"})
    plain = enc({"items": [ADDON], "v": 1})
    good, _ = seal_envelope(plain, "good")

    def add(label, expected, envelope, tv="tv"):
        opens.append({"id": label, "envelope": envelope, "tv": tv, "outcome": expected})

    low = [(bytes(32), "a zero key"), ((1).to_bytes(32, "little"), "the point one"),
           (bytes(X_PUBLIC["sender"][:31]) + bytes([X_PUBLIC["sender"][31] | 0x80]), "a key with its top bit set"),
           ((o.P).to_bytes(32, "little"), "a key past the field")]
    add("another TV cannot read it", "unreadable", good, tv="otherTv")
    add("box changed", "unreadable",
        seal_envelope(plain, "good", edit=lambda e: e.update(box=flip_last_char(e["box"][:-2]) + e["box"][-2:]))[0])
    add("sealed for another version label", "unreadable", seal_envelope(plain, "aad", aad="vortx/send-to-tv/v2")[0])
    for key, label in low:
        add("sender is " + label, "badKey", seal_envelope(plain, "low " + label, sender_public=key)[0])
    add("a newer envelope", "unsupportedVersion", seal_envelope(plain, "v2", version=2)[0])
    add("version as text", "malformed", seal_envelope(plain, "v1 text", edit=lambda e: e.update(v="1"))[0])
    add("extra field", "malformed", seal_envelope(plain, "extra", edit=lambda e: e.update(x=1))[0])
    add("missing box", "malformed", seal_envelope(plain, "nobox", edit=lambda e: e.pop("box"))[0])
    add("short sender key", "malformed", seal_envelope(plain, "short", edit=lambda e: e.update(sender=e["sender"][:42]))[0])
    add("box shorter than a nonce and tag", "malformed",
        seal_envelope(plain, "tiny", edit=lambda e: e.update(box=o.b64url(bytes(28))))[0])
    add("padded sender key", "malformed", seal_envelope(plain, "pad", edit=lambda e: e.update(sender=e["sender"] + "="))[0])
    add("whitespace", "malformed", good.replace(",", ", ", 1))
    add("not json", "malformed", "send")
    add("a member named __proto__", "malformed", good.replace("{", '{"__proto__":1,', 1))
    for label, plain_bad in INVALID_PAYLOADS:
        reason = r.payload_reason(plain_bad)
        add("payload: " + label, reason, seal_envelope(plain_bad, "invalid " + label)[0])
    for vector in opens:
        outcome, code, payload = r.st_open(vector["envelope"], X_PRIVATE[vector["tv"]])
        assert outcome == vector["outcome"], (vector["id"], outcome)
        if code:
            vector.update(matchCode=code, payload=payload.decode("utf-8"))
    keys = {name: {"privateKey": o.b64url(X_PRIVATE[name]), "publicKey": o.b64url(X_PUBLIC[name])} for name in X_PRIVATE}
    codes = [{"tv": "tv", "sender": "sender", "matchCode": r.st_keys(o.x25519(X_PRIVATE["tv"], X_PUBLIC["sender"]),
                                                                    X_PUBLIC["tv"], X_PUBLIC["sender"])[1]},
             {"tv": "otherTv", "sender": "sender", "matchCode": r.st_keys(o.x25519(X_PRIVATE["otherTv"], X_PUBLIC["sender"]),
                                                                         X_PUBLIC["otherTv"], X_PUBLIC["sender"])[1]}]
    return {
        "schema": "vortx.send-to-tv.vectors", "version": 1, "note": TEST_NOTE,
        "constants": r.ST, "reasons": r.ST_REASONS,
        "itemTypes": {k: {"required": v[0], "optional": v[1]} for k, v in r.ST_ITEMS.items()},
        "keys": keys, "matchCodes": codes,
        "payloads": [{"id": label, "canonical": enc({"items": items, "v": 1}).decode("utf-8")} for label, items in PAYLOADS],
        "seal": seals, "open": opens,
    }


def hash_of(value):
    return hashlib.sha256(enc(value)).hexdigest()
