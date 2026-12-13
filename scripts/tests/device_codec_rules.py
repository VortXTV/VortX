"""The written rules of the device link command codec and the send-to-TV envelope, as one Python oracle.

Every app twin (Swift, Kotlin, TypeScript) must reach the same outcome as these functions for every shared vector.
The functions favour plain reading over speed. Nothing here touches a network, a relay or a real key.
"""
import hashlib
import json
import re

import device_codec_oracle as o

MAX_SAFE = 9_007_199_254_740_991
MAX_DEPTH = 3

DL = {
    "version": 1,
    "keySalt": "vortx-device-link-salt-v1",
    "keyInfo": "vortx-device-link-v1",
    "domain": "vortx/device-link/v1",
    "deviceIdDomain": "vortx/device-link/device/v1\n",
    "deviceIdBytes": 16,
    "nonceBytes": 12,
    "tagBytes": 16,
    "signatureBytes": 64,
    "publicKeyBytes": 32,
    "maxCommandBytes": 8192,
    "maxWireBytes": 16384,
    "freshnessWindowMs": 120_000,
    "nonceMemory": 1024,
    "senderMemory": 64,
    "maxPositionMs": 86_400_000,
    "maxSubtitleDelayMs": 600_000,
    "maxSleepMinutes": 720,
    "maxIdBytes": 256,
    "maxSourceKeyBytes": 4096,
    "maxTrackIdBytes": 128,
    "maxKeyboardBytes": 512,
    "subtitleSizePercent": [50, 300],
    "backgroundOpacityPercent": [0, 100],
    "audioPresets": ["normal", "dialogue", "night"],
    "maxSafeInteger": MAX_SAFE,
}
DL_REASONS = ["malformed", "unsupportedVersion", "tooLarge", "notForThisDevice", "unknownSender", "badSignature",
              "unreadable", "invalidCommand", "stale", "replayed"]
# type: (required fields, optional fields)
DL_COMMANDS = {
    "play": ([], []), "pause": ([], []), "stop": ([], []),
    "seek": (["positionMs"], []), "seekBy": (["deltaMs"], []),
    "open": (["mediaId"], ["positionMs", "sourceKey", "videoId"]),
    "nextEpisode": ([], []), "previousEpisode": ([], []), "skipIntro": ([], []),
    "audioTrack": (["trackId"], []), "subtitleTrack": (["trackId"], []), "subtitleDelay": (["delayMs"], []),
    "subtitleStyle": ([], ["backgroundOpacityPercent", "sizePercent", "textColor"]),
    "audioPreset": (["preset"], []), "sleepTimer": (["minutes"], []),
    "keyboardText": (["submit", "text"], []), "movePlaybackHere": ([], []),
}

ST = {
    "version": 1,
    "salt": "vortx-send-to-tv-salt-v1",
    "info": "vortx-send-to-tv-v1",
    "matchInfo": "vortx-send-to-tv-match-v1",
    "aad": "vortx/send-to-tv/v1",
    "matchDigits": 6,
    "publicKeyBytes": 32,
    "nonceBytes": 12,
    "tagBytes": 16,
    "maxPayloadBytes": 3_145_728,
    "maxEnvelopeBytes": 4_195_328,
    "maxSubtitleBytes": 2_097_152,
    "maxItems": 32,
    "maxUsenetProviders": 16,
    "maxIndexers": 16,
    "maxAddons": 30,
    "maxSubtitleFiles": 1,
    "maxNameBytes": 128,
    "maxHostBytes": 253,
    "maxCredentialBytes": 256,
    "maxUrlBytes": 2048,
    "maxApiKeyBytes": 512,
    "maxFileNameBytes": 255,
    "maxConnections": 100,
    "apiKeyServices": ["allDebrid", "fanart", "mdblist", "premiumize", "realDebrid", "skipdb", "tmdb", "torBox"],
}
ST_REASONS = ["malformed", "unsupportedVersion", "tooLarge", "badKey", "unreadable", "invalidPayload"]
ST_ITEMS = {
    "usenetProvider": (["host", "maxConnections", "name", "password", "port", "useSSL", "username"], []),
    "indexer": (["apiKey", "endpoint", "name"], []),
    "addon": (["url"], []),
    "apiKey": (["key", "service"], []),
    "subtitleFile": (["data", "fileName"], ["language"]),
}

# ---- canonical JSON ----


class _Reject(Exception):
    pass


def _no_float(_):
    raise _Reject()


def _pairs(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            raise _Reject()
        out[key] = value
    return out


def _plain(value, depth):
    if isinstance(value, bool) or value is None or isinstance(value, str):
        return True
    if isinstance(value, int):
        return -MAX_SAFE <= value <= MAX_SAFE
    if isinstance(value, (list, dict)):
        if depth + 1 > MAX_DEPTH:
            return False
        children = value.values() if isinstance(value, dict) else value
        return all(_plain(child, depth + 1) for child in children)
    return False


def canonical_parse(data):
    """The value when `data` is exactly its own canonical form, else None."""
    try:
        text = data.decode("utf-8")
        value = json.loads(text, parse_float=_no_float, parse_constant=_no_float, object_pairs_hook=_pairs)
        if not _plain(value, 0):
            return None
        return value if o.canonical(value) == data else None
    except (UnicodeError, ValueError, _Reject, RecursionError):
        return None


# ---- shared value rules ----


def utf8_len(text):
    return len(text.encode("utf-8"))


def is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def has_control(text):
    return any(ord(ch) <= 0x1F or 0x7F <= ord(ch) <= 0x9F for ch in text)


def printable_ascii(text, low=0x21):
    return all(low <= ord(ch) <= 0x7E for ch in text)


def bounded_text(value, minimum, maximum):
    return isinstance(value, str) and minimum <= utf8_len(value) <= maximum and not has_control(value)


def token(value, maximum):
    return isinstance(value, str) and 1 <= utf8_len(value) <= maximum and printable_ascii(value) \
        and '"' not in value and "\\" not in value


def in_range(value, low, high):
    return is_int(value) and low <= value <= high


def device_id_ok(value):
    data = o.unb64url(value) if isinstance(value, str) else None
    return data is not None and len(data) == DL["deviceIdBytes"]


# ---- device link ----


def test_bytes(label, count=32):
    return hashlib.sha256(("vortx test vector: " + label).encode("utf-8")).digest()[:count]


def command_key(vault_key):
    return o.hkdf_sha256(vault_key, DL["keySalt"].encode(), DL["keyInfo"].encode(), 32)


def device_id(public_key):
    return o.b64url(hashlib.sha256(DL["deviceIdDomain"].encode() + public_key).digest()[:DL["deviceIdBytes"]])


def header_text(sender, receiver, sequence, sent_at, nonce):
    return "\n".join([DL["domain"], sender, receiver, str(sequence), str(sent_at), nonce])


def next_sequence(previous, now_ms):
    if not (is_int(previous) and is_int(now_ms)) or not (0 <= previous < MAX_SAFE and 0 <= now_ms <= MAX_SAFE):
        return None
    return max(previous + 1, now_ms)


def command_ok(command):
    if not isinstance(command, dict) or not isinstance(command.get("type"), str) or command["type"] not in DL_COMMANDS:
        return False
    required, optional = DL_COMMANDS[command["type"]]
    fields = set(command) - {"type"}
    if not set(required) <= fields or not fields <= set(required) | set(optional):
        return False
    kind = command["type"]
    if kind == "seek":
        return in_range(command["positionMs"], 0, DL["maxPositionMs"])
    if kind == "seekBy":
        return in_range(command["deltaMs"], -DL["maxPositionMs"], DL["maxPositionMs"]) and command["deltaMs"] != 0
    if kind == "open":
        return token(command["mediaId"], DL["maxIdBytes"]) \
            and ("videoId" not in command or token(command["videoId"], DL["maxIdBytes"])) \
            and ("sourceKey" not in command or bounded_text(command["sourceKey"], 1, DL["maxSourceKeyBytes"])) \
            and ("positionMs" not in command or in_range(command["positionMs"], 0, DL["maxPositionMs"]))
    if kind == "audioTrack":
        return token(command["trackId"], DL["maxTrackIdBytes"])
    if kind == "subtitleTrack":
        return command["trackId"] is None or token(command["trackId"], DL["maxTrackIdBytes"])
    if kind == "subtitleDelay":
        return in_range(command["delayMs"], -DL["maxSubtitleDelayMs"], DL["maxSubtitleDelayMs"])
    if kind == "subtitleStyle":
        size, opacity = DL["subtitleSizePercent"], DL["backgroundOpacityPercent"]
        return bool(fields) \
            and ("sizePercent" not in command or in_range(command["sizePercent"], *size)) \
            and ("backgroundOpacityPercent" not in command or in_range(command["backgroundOpacityPercent"], *opacity)) \
            and ("textColor" not in command or (isinstance(command["textColor"], str)
                                                and re.fullmatch(r"[0-9A-F]{6}", command["textColor"]) is not None))
    if kind == "audioPreset":
        return command["preset"] in DL["audioPresets"]
    if kind == "sleepTimer":
        return in_range(command["minutes"], 0, DL["maxSleepMinutes"])
    if kind == "keyboardText":
        return isinstance(command["submit"], bool) and bounded_text(command["text"], 0, DL["maxKeyboardBytes"])
    return True


def dl_open(wire, key, receiver, registry):
    """Outcome of opening one wire: ("opened", header dict, command bytes) or (reason, None, None)."""
    data = wire.encode("utf-8")
    if len(data) > DL["maxWireBytes"]:
        return "tooLarge", None, None
    envelope = canonical_parse(data)
    if not isinstance(envelope, dict) or not is_int(envelope.get("v")) or envelope["v"] < 1:
        return "malformed", None, None
    if envelope["v"] != DL["version"]:
        return "unsupportedVersion", None, None
    if set(envelope) != {"box", "from", "nonce", "sentAt", "seq", "sig", "to", "v"}:
        return "malformed", None, None
    nonce, box, sig = (o.unb64url(envelope[k]) if isinstance(envelope[k], str) else None for k in ("nonce", "box", "sig"))
    if not (device_id_ok(envelope["from"]) and device_id_ok(envelope["to"])
            and in_range(envelope["seq"], 1, MAX_SAFE) and in_range(envelope["sentAt"], 1, MAX_SAFE)
            and nonce is not None and len(nonce) == DL["nonceBytes"]
            and sig is not None and len(sig) == DL["signatureBytes"]
            and box is not None and DL["tagBytes"] + 1 <= len(box) <= DL["maxCommandBytes"] + DL["tagBytes"]):
        return "malformed", None, None
    if envelope["to"] != receiver:
        return "notForThisDevice", None, None
    public = registry.get(envelope["from"])
    if public is None or device_id(public) != envelope["from"]:
        return "unknownSender", None, None
    header = header_text(envelope["from"], envelope["to"], envelope["seq"], envelope["sentAt"], envelope["nonce"])
    if not o.ed25519_verify(public, (header + "\n" + envelope["box"]).encode(), sig):
        return "badSignature", None, None
    plain = o.aes_gcm_open(key, nonce, box, header.encode())
    if plain is None:
        return "unreadable", None, None
    command = canonical_parse(plain)
    if len(plain) > DL["maxCommandBytes"] or not command_ok(command):
        return "invalidCommand", None, None
    fields = {"from": envelope["from"], "sequence": envelope["seq"], "sentAtMs": envelope["sentAt"],
              "nonce": envelope["nonce"]}
    return "opened", fields, plain


class Guard:
    """Replay refusal: a freshness window, a per-sender high-water sequence and a memory of recent nonces."""

    def __init__(self, high_water=None):
        self.high_water = dict(high_water or {})
        self.order = list(self.high_water)
        self.nonces = []

    def admit(self, sender, sequence, nonce, sent_at, now):
        window = DL["freshnessWindowMs"]
        if sent_at < now - window or sent_at > now + window:
            return "stale"
        if sender in self.high_water and sequence <= self.high_water[sender]:
            return "replayed"
        if any(seen == nonce for seen, _ in self.nonces):
            return "replayed"
        if sender in self.order:
            self.order.remove(sender)
        elif len(self.order) >= DL["senderMemory"]:
            del self.high_water[self.order.pop(0)]
        self.order.append(sender)
        self.high_water[sender] = sequence
        self.nonces = [(seen, at) for seen, at in self.nonces if at >= now - window]
        if len(self.nonces) >= DL["nonceMemory"]:
            self.nonces.pop(0)
        self.nonces.append((nonce, sent_at))
        return "opened"


# ---- send to TV ----


def bare_host(host):
    if not isinstance(host, str) or not 1 <= len(host) <= ST["maxHostBytes"] or not printable_ascii(host):
        return False
    labels = host.split(".")
    return all(1 <= len(label) <= 63 and not label.startswith("-") and not label.endswith("-")
               and re.fullmatch(r"[A-Za-z0-9-]+", label) is not None for label in labels)


def url_ok(value, schemes):
    return isinstance(value, str) and utf8_len(value) <= ST["maxUrlBytes"] and printable_ascii(value) \
        and any(value.startswith(s) and len(value) > len(s) and value[len(s)] != "/" for s in schemes)


# One explicit set so every twin agrees on what a blank name is: the Unicode space separators, the line and
# paragraph separators and the byte order mark. Controls are refused before this check. Each platform's own trim
# differs (only JavaScript drops U+FEFF), so no twin uses it.
BLANK_CODE_POINTS = frozenset([0x20, 0xA0, 0x1680, *range(0x2000, 0x200B), 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF])


def blank(value):
    return all(ord(ch) in BLANK_CODE_POINTS for ch in value)


def name_ok(value):
    return bounded_text(value, 1, ST["maxNameBytes"]) and not blank(value)


def item_ok(item):
    if not isinstance(item, dict) or item.get("type") not in ST_ITEMS:
        return False
    required, optional = ST_ITEMS[item["type"]]
    fields = set(item) - {"type"}
    if not set(required) <= fields or not fields <= set(required) | set(optional):
        return False
    kind = item["type"]
    if kind == "usenetProvider":
        return name_ok(item["name"]) and bare_host(item["host"]) and in_range(item["port"], 1, 65535) \
            and isinstance(item["useSSL"], bool) and in_range(item["maxConnections"], 1, ST["maxConnections"]) \
            and bounded_text(item["username"], 1, ST["maxCredentialBytes"]) \
            and bounded_text(item["password"], 1, ST["maxCredentialBytes"])
    if kind == "indexer":
        return name_ok(item["name"]) and url_ok(item["endpoint"], ["https://"]) \
            and isinstance(item["apiKey"], str) and 1 <= len(item["apiKey"]) <= ST["maxCredentialBytes"] \
            and printable_ascii(item["apiKey"])
    if kind == "addon":
        return url_ok(item["url"], ["https://", "http://"])
    if kind == "apiKey":
        return item["service"] in ST["apiKeyServices"] and isinstance(item["key"], str) \
            and 1 <= len(item["key"]) <= ST["maxApiKeyBytes"] and printable_ascii(item["key"])
    data = o.unb64url(item["data"]) if isinstance(item["data"], str) else None
    name = item["fileName"]
    return bounded_text(name, 1, ST["maxFileNameBytes"]) and not blank(name) and "/" not in name \
        and "\\" not in name and name not in (".", "..") \
        and ("language" not in item or (isinstance(item["language"], str)
                                        and re.fullmatch(r"[A-Za-z0-9-]{2,35}", item["language"]) is not None)) \
        and data is not None and 1 <= len(data) <= ST["maxSubtitleBytes"]


def payload_reason(plain):
    """None when the payload bytes are a valid v1 payload, else the refusal reason."""
    if len(plain) > ST["maxPayloadBytes"]:
        return "tooLarge"
    payload = canonical_parse(plain)
    if not isinstance(payload, dict) or not is_int(payload.get("v")) or payload["v"] < 1:
        return "invalidPayload"
    if payload["v"] != ST["version"]:
        return "unsupportedVersion"
    items = payload.get("items")
    if set(payload) != {"items", "v"} or not isinstance(items, list) or not 1 <= len(items) <= ST["maxItems"]:
        return "invalidPayload"
    if not all(item_ok(item) for item in items):
        return "invalidPayload"
    count = lambda kind: sum(1 for item in items if item["type"] == kind)
    services = [item["service"] for item in items if item["type"] == "apiKey"]
    urls = [item["url"] for item in items if item["type"] == "addon"]
    if count("usenetProvider") > ST["maxUsenetProviders"] or count("indexer") > ST["maxIndexers"] \
            or count("addon") > ST["maxAddons"] or count("subtitleFile") > ST["maxSubtitleFiles"] \
            or len(set(services)) != len(services) or len(set(urls)) != len(urls):
        return "invalidPayload"
    return None


def canonical_public(key):
    """X25519 public keys must be canonical: top bit clear and below 2^255 - 19."""
    return len(key) == 32 and key[31] & 0x80 == 0 and int.from_bytes(key, "little") < o.P


def st_secret(private, peer_public):
    if not canonical_public(peer_public):
        return None
    shared = o.x25519(private, peer_public)
    return None if shared == bytes(32) else shared


def st_keys(shared, tv_public, sender_public):
    salt = ST["salt"].encode()
    key = o.hkdf_sha256(shared, salt, ST["info"].encode() + tv_public + sender_public, 32)
    code = o.hkdf_sha256(shared, salt, ST["matchInfo"].encode() + tv_public + sender_public, 4)
    return key, str(int.from_bytes(code, "big") % 10 ** ST["matchDigits"]).zfill(ST["matchDigits"])


def st_open(envelope_text, tv_private):
    data = envelope_text.encode("utf-8")
    if len(data) > ST["maxEnvelopeBytes"]:
        return "tooLarge", None, None
    envelope = canonical_parse(data)
    if not isinstance(envelope, dict) or not is_int(envelope.get("v")) or envelope["v"] < 1:
        return "malformed", None, None
    if envelope["v"] != ST["version"]:
        return "unsupportedVersion", None, None
    if set(envelope) != {"box", "sender", "v"}:
        return "malformed", None, None
    sender = o.unb64url(envelope["sender"]) if isinstance(envelope["sender"], str) else None
    box = o.unb64url(envelope["box"]) if isinstance(envelope["box"], str) else None
    if sender is None or len(sender) != 32 or box is None \
            or not ST["nonceBytes"] + ST["tagBytes"] + 1 <= len(box) <= ST["nonceBytes"] + ST["maxPayloadBytes"] + ST["tagBytes"]:
        return "malformed", None, None
    tv_public = o.x25519_public(tv_private)
    shared = st_secret(tv_private, sender)
    if shared is None:
        return "badKey", None, None
    key, code = st_keys(shared, tv_public, sender)
    plain = o.aes_gcm_open(key, box[:12], box[12:], ST["aad"].encode())
    if plain is None:
        return "unreadable", None, None
    reason = payload_reason(plain)
    if reason is not None:
        return reason, None, None
    return "opened", code, plain
