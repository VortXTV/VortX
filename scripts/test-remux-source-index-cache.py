#!/usr/bin/env python3
"""Count the HTTP range requests a DV remux remount issues, before and after the source index cache.

Serves a generated Matroska fixture from a counting loopback HTTP server and drives
app/Tests/RemuxSourceIndexCacheRemountProbe.swift through a cold mount, a far resume remount and a fresh mount
of the same URL in one process. Two layouts run: "ffmpeg" (Tags near the start, Cues after the last cluster,
as the seekable FFmpeg muxer writes them) and "tail-tags" (the same file with the Tags moved after the Cues and
the SeekHead rewritten, the mkvmerge layout most remuxes use, which makes the open itself jump to the tail).

Strategy "direct" is the pre-fix production open (libav HTTP straight on the URL). It is the control: it must
show the defect (more than one request before the remount's first packet, including a Cues re-read), or the
fixture proves nothing. Strategy "cached" is the production VortXRemuxSourceInput wrapper and must issue at
most one request before the remount's first packet, never re-read the Cues, and demux packets byte-identical
to the control on every mount. The harness also drops the third mount's first connection mid-body (libav's
reconnect must resume at the right absolute offset), serves one source that ignores Range requests (the
wrapper must pass it through), and starts a resume mount on a URL with no cache entry (one tail-window
request replaces the Cues read and the seek back).

A warm mount serves its whole open from memory, so its first network request happens later, inside a demuxer
read. The start watchdogs must still see the open-in-flight latch raised until the upstream answers that
request, exactly as they did while the pre-fix open waited on the network. The cached strategy therefore also
checks the latch hold the probe arms where VortXMKVRemuxStream.run() does: a warm mount whose first request the
harness answers late keeps the latch raised until the answer arrives; a warm mount whose requests are refused
releases it after two failed reads; a warm mount closed before it needs the network releases it on close; a mount
whose open already read from the network (cold, streamed, cold resume) never holds it. The production wiring that
connects the hold to the latch is checked in the source before anything is built.
"""
import argparse
import hashlib
import http.server
import json
from pathlib import Path
import re
import subprocess
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
PROBE_SOURCES = [
    ROOT / "app/Sources/Player/VortXRemuxSourceIndexCache.swift",
    ROOT / "app/Tests/RemuxSourceIndexCacheRemountProbe.swift",
]
LIBAV = ("Libavformat", "Libavcodec", "Libavutil", "Libswresample", "Libswscale", "Libavfilter", "Libavdevice")
TARGET_SECONDS = 45.0
TAIL_WINDOW = 2 * 1024 * 1024  # VortXRemuxTailWarm / VortXRemuxSourceIndexCache.tailWindowBytes
DROP_AFTER = 256 * 1024
MARKERS = ("MOUNT1_DONE", "MOUNT2_FIRST_PACKET", "MOUNT2_DONE", "MOUNT3_DONE", "MOUNT4_DONE",
           "MOUNT5_FIRST_PACKET", "MOUNT5_DONE", "MOUNT6_DONE", "MOUNT7_DONE", "MOUNT8_DONE")
FIRST_RESPONSE_DELAY = 1.5  # seconds the harness holds the delayed mount's first response, as a cold origin does
STREAM_SOURCE = ROOT / "app/Sources/Player/VortXMKVRemuxStream.swift"
PROBE_C_SOURCE = ROOT / "app/Sources/Player/VortXRemuxInputProbe.c"
CUES_ID = bytes.fromhex("1C53BB6B")
SEGMENT_ID = bytes.fromhex("18538067")
SEEKHEAD_ID = 0x114D9B74
VOID_ID = 0xEC
TAGS_ID = 0x1254C367
EXPECTED_HEADERS = {"User-Agent": "fixture-remux-index", "X-Fixture": "remount"}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def make_fixture(ffmpeg, path):
    # 60 s of 720p video with a keyframe every 2 s plus a stereo audio track: big enough (tens of MB) that a
    # 45 s target is a genuinely far seek, with the Cues element written after the last cluster.
    subprocess.run([ffmpeg, "-nostdin", "-y", "-hide_banner", "-loglevel", "error",
                    "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=24:duration=60",
                    "-f", "lavfi", "-i", "sine=frequency=440:duration=60:sample_rate=48000",
                    "-map", "0:v", "-map", "1:a", "-c:v", "mpeg4", "-q:v", "2", "-g", "48",
                    "-c:a", "aac", "-b:a", "128k", "-f", "matroska", str(path)],
                   check=True, timeout=300)


def ebml_id(data, index):
    length = 1
    while not data[index] & (0x80 >> (length - 1)):
        length += 1
    return int.from_bytes(data[index:index + length], "big"), length


def ebml_size(data, index):
    length = 1
    while not data[index] & (0x80 >> (length - 1)):
        length += 1
    value = data[index] & ((0x80 >> (length - 1)) - 1)
    for offset in range(1, length):
        value = (value << 8) | data[index + offset]
    return value, length


def element(identifier, payload):
    head = identifier.to_bytes((identifier.bit_length() + 7) // 8, "big")
    assert len(payload) < 0x7F
    return head + bytes([0x80 | len(payload)]) + payload


def void(total):
    # One Void element of exactly `total` bytes: ID, 8-byte size, zero payload.
    assert total >= 9
    return bytes([VOID_ID, 0x01]) + (total - 9).to_bytes(7, "big") + bytes(total - 9)


def move_tags_to_tail(source, target):
    """Rewrite an FFmpeg-muxed fixture into the mkvmerge layout: Tags after the Cues, SeekHead pointing there."""
    data = bytearray(source.read_bytes())
    segment = data.find(SEGMENT_ID)
    size_value, size_length = ebml_size(data, segment + 4)
    segment_data = segment + 4 + size_length
    assert size_length == 8 and segment_data + size_value == len(data), "fixture segment must have a known size"
    children, index = {}, segment_data
    while index < len(data):
        identifier, id_length = ebml_id(data, index)
        length, length_size = ebml_size(data, index + id_length)
        children.setdefault(identifier, []).append((index, id_length + length_size + length))
        index += id_length + length_size + length
    (seekhead_at, seekhead_length), = children[SEEKHEAD_ID]
    void_at, void_length = children[VOID_ID][0]
    (tags_at, tags_length), = children[TAGS_ID]
    assert void_at == seekhead_at + seekhead_length, "fixture SeekHead must be followed by its reserved Void"
    tags = bytes(data[tags_at:tags_at + tags_length])
    new_tags_position = len(data) - segment_data
    entries = []
    for identifier, entries_list in sorted(children.items()):
        if identifier in (SEEKHEAD_ID, VOID_ID) or identifier == 0x1F43B675:  # Clusters are not indexed
            continue
        position = new_tags_position if identifier == TAGS_ID else entries_list[0][0] - segment_data
        seek_id = element(0x53AB, identifier.to_bytes(4, "big"))
        seek_position = element(0x53AC, position.to_bytes(8, "big"))
        entries.append(element(0x4DBB, seek_id + seek_position))
    seekhead = element(SEEKHEAD_ID, b"".join(entries))
    reserved = seekhead_length + void_length
    assert len(seekhead) + 9 <= reserved, "rewritten SeekHead does not fit its reserved space"
    data[seekhead_at:seekhead_at + reserved] = seekhead + void(reserved - len(seekhead))
    data[tags_at:tags_at + tags_length] = void(tags_length)
    data += tags
    data[segment + 4:segment_data] = bytes([0x01]) + (size_value + tags_length).to_bytes(7, "big")
    target.write_bytes(bytes(data))


def build_probe(directory, artifacts, support):
    paths = []
    for name in LIBAV:
        paths += ["-F", str(artifacts / f"{name}-GPL.xcframework/macos-arm64_x86_64"), "-framework", name]
    frameworks = []
    for item in sorted(support.glob("*.framework")):
        frameworks += ["-framework", item.stem]
    probe = directory / "probe"
    command = ["nice", "-n", "15", "xcrun", "swiftc", "-j", "2", "-parse-as-library", "-swift-version", "6",
               "-strict-concurrency=complete", "-warnings-as-errors",
               *[str(source) for source in PROBE_SOURCES], *paths, "-F", str(support), *frameworks,
               str(support / "libMoltenVK.a"),
               *sum((["-framework", f] for f in ("AppKit", "AVFoundation", "CoreAudio", "AudioToolbox",
                     "CoreVideo", "CoreFoundation", "CoreMedia", "Metal", "VideoToolbox", "IOKit", "OpenGL",
                     "UniformTypeIdentifiers", "QuartzCore", "Security")), []),
               "-lbz2", "-liconv", "-lexpat", "-lresolv", "-lxml2", "-lz", "-lc++", "-o", str(probe)]
    (directory / "command.json").write_text(json.dumps(command, indent=2) + "\n")
    subprocess.run(command, check=True, timeout=600)
    return probe


def exercise(probe, fixture, strategy, directory, layout):
    body = fixture.read_bytes()
    size = len(body)
    records = []
    lock = threading.Lock()
    fault = {"armed": False, "delay": 0.0, "refuse": False}

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_):
            pass

        def do_GET(self):
            path = self.path.split("?", 1)[0]
            streamed = path == "/streamed.mkv"
            requested = None if streamed else self.headers.get("Range")
            start = 0
            if requested is not None:
                if not requested.startswith("bytes="):
                    self.send_error(416)
                    return
                try:
                    start = int(requested[6:].split("-", 1)[0])
                except ValueError:
                    self.send_error(400)
                    return
            headers_match = all(self.headers.get(k) == v for k, v in EXPECTED_HEADERS.items())
            with lock:
                drop = fault["armed"]
                fault["armed"] = False
                delay = fault["delay"]
                fault["delay"] = 0.0
                refuse = fault["refuse"]
                records.append({"offset": start, "range": requested is not None, "headersMatch": headers_match,
                                "path": path, "dropped": drop, "delayed": delay > 0, "refused": refuse})
            if refuse:
                self.send_error(503)
                return
            if path not in ("/fixture.mkv", "/streamed.mkv") or not 0 <= start < size:
                self.send_error(416)
                return
            if delay:
                time.sleep(delay)
            try:
                self.send_response(206 if requested is not None else 200)
                self.send_header("Content-Length", str(size - start))
                if not streamed:
                    self.send_header("Accept-Ranges", "bytes")
                if requested is not None:
                    self.send_header("Content-Range", f"bytes {start}-{size - 1}/{size}")
                self.send_header("Connection", "close")
                self.end_headers()
                view = memoryview(body)
                end = min(size, start + DROP_AFTER) if drop else size
                for offset in range(start, end, 65536):
                    self.wfile.write(view[offset:min(end, offset + 65536)])
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                self.close_connection = True

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    url = f"http://127.0.0.1:{server.server_port}"
    phases = {}
    output = []
    process = subprocess.Popen([str(probe), url, strategy, str(TARGET_SECONDS)], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    mark = 0
    try:
        for line in process.stdout:
            output.append(line)
            marker = line.strip()
            if marker in MARKERS:
                with lock:
                    phases[marker] = records[mark:]
                    mark = len(records)
                    # The third mount's first connection is cut mid-body; libav must reconnect in place.
                    fault["armed"] = marker == "MOUNT2_DONE"
                    # The sixth mount's first request is answered late; the seventh mount's requests are refused.
                    fault["delay"] = FIRST_RESPONSE_DELAY if marker == "MOUNT5_DONE" else 0.0
                    fault["refuse"] = marker == "MOUNT6_DONE"
                process.stdin.write("\n")
                process.stdin.flush()
        process.wait(timeout=120)
    finally:
        if process.poll() is None:
            process.kill()
        server.shutdown()
        server.server_close()
        thread.join(timeout=2)
    text = "".join(output)
    log = text + "PHASES " + json.dumps(phases, sort_keys=True) + f"\nexit={process.returncode}\n"
    (directory / f"{layout}-{strategy}.log").write_text(log)
    print(log, end="", flush=True)
    assert process.returncode == 0, (strategy, process.returncode)
    assert all(r["headersMatch"] for r in records), (strategy, "request headers were not forwarded")
    digests = {line.split()[1]: line.strip() for line in output if line.startswith("DIGEST ")}
    holds = {}
    for line in output:
        if line.startswith("HOLD "):
            fields = line.split()
            holds[fields[1]] = dict(field.split("=", 1) for field in fields[2:])
    return phases, digests, holds


def offsets(phase):
    return [r["offset"] for r in phase]


def check_production_wiring():
    """The probe exercises the hold itself; this pins the few production lines that connect it to the latch."""
    stream = STREAM_SOURCE.read_text()
    open_phase = stream[stream.index("var openRc = avformat_open_input("):stream.index('logStartupPhase("input-open")')]
    assert "holdOpenLatchUntilUpstreamAnswers(sourceInput)" in open_phase, \
        "VortXMKVRemuxStream clears the open-in-flight latch after a warm open that never reached the upstream"
    assert re.search(r"if !\w+ \{\s*VortXRemuxInputProbeSetOpenInFlight\(interruptProbe, false\)", open_phase), \
        "the post-open latch clear must be skipped while a warm mount holds it"
    helper = stream[stream.index("private func holdOpenLatchUntilUpstreamAnswers("):]
    helper = helper[:helper.index("\n    }\n")]
    observe = helper.index("VortXRemuxInputProbeObserveInputBytes(probe, deliveredBytes)")
    release = helper.index("VortXRemuxInputProbeSetOpenInFlight(probe, false)")
    assert observe < release, "the release must publish the answering bytes before it drops the latch"
    snapshot = PROBE_C_SOURCE.read_text()
    snapshot = snapshot[snapshot.index("void VortXRemuxInputProbeSnapshotRead("):]
    assert snapshot.index("snapshot->open_in_flight =") < snapshot.index("snapshot->input_bytes_read ="), \
        "the snapshot must load the latch before the byte receipt stored ahead of its release"
    print("PASS production wiring holds the open latch until a warm mount's upstream answers", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, required=True, help="MPVKit-DVFEL artifacts directory")
    parser.add_argument("--support", type=Path, required=True, help="macOS support frameworks + libMoltenVK.a")
    parser.add_argument("--ffmpeg", default="ffmpeg", help="ffmpeg CLI used only to generate the fixture")
    parser.add_argument("--attempt", type=int, required=True)
    parser.add_argument("--strategies", default="direct,cached")
    args = parser.parse_args()
    assert args.attempt > 0
    check_production_wiring()
    directory = ROOT / "app/build/remux-source-index-cache" / f"attempt-{args.attempt}"
    directory.mkdir(parents=True, exist_ok=False)
    ffmpeg_layout = directory / "fixture-ffmpeg.mkv"
    make_fixture(args.ffmpeg, ffmpeg_layout)
    tail_tags_layout = directory / "fixture-tail-tags.mkv"
    move_tags_to_tail(ffmpeg_layout, tail_tags_layout)
    inputs = {str(source): digest(source) for source in PROBE_SOURCES}
    print("INPUTS", json.dumps(inputs, sort_keys=True), flush=True)
    probe = build_probe(directory, args.artifacts, args.support)
    for layout, fixture in (("ffmpeg", ffmpeg_layout), ("tail-tags", tail_tags_layout)):
        verify_layout(layout, fixture, probe, directory, args.strategies.split(","))


def verify_layout(layout, fixture, probe, directory, strategies):
    body = fixture.read_bytes()
    cues = body.rfind(CUES_ID)
    assert cues > len(body) // 2, ("Cues element not found near the end of the fixture", cues)
    print(f"FIXTURE layout={layout} size={len(body)} cuesOffset={cues}", flush=True)
    results = {}
    for strategy in strategies:
        results[strategy] = exercise(probe, fixture, strategy, directory, layout)

    summary = {}
    for strategy, (phases, _, _) in results.items():
        summary[strategy] = {
            "coldRequests": offsets(phases["MOUNT1_DONE"]),
            "remountRequestsBeforeFirstPacket": offsets(phases["MOUNT2_FIRST_PACKET"]),
            "freshRequests": offsets(phases["MOUNT3_DONE"]),
            "streamedRequests": offsets(phases["MOUNT4_DONE"]),
            "coldResumeRequestsBeforeFirstPacket": offsets(phases["MOUNT5_FIRST_PACKET"]),
            "delayedRequests": offsets(phases["MOUNT6_DONE"]),
            "refusedRequests": offsets(phases["MOUNT7_DONE"]),
            "abandonedRequests": offsets(phases["MOUNT8_DONE"]),
        }
        fresh = phases["MOUNT3_DONE"]
        assert fresh and fresh[0]["dropped"], (strategy, "fault was not injected", fresh)
        if strategy == "cached":
            # The cached mount's first request starts where the cached range ends and is read sequentially past
            # the cut, so libav must reconnect exactly where the body stopped. (The direct open may abandon that
            # connection for a tail seek first; its digest still proves the bytes it demuxed.)
            assert len(fresh) >= 2 and fresh[1]["offset"] == fresh[0]["offset"] + DROP_AFTER, (strategy, fresh)
    tail_start = len(body) - TAIL_WINDOW
    print("SUMMARY", layout, json.dumps(summary, sort_keys=True), flush=True)

    if "direct" in results:
        before = summary["direct"]["remountRequestsBeforeFirstPacket"]
        # Control: the pre-fix open must show the defect on this fixture, or the candidate assertions are vacuous.
        assert len(before) > 1 and any(offset >= cues for offset in before), ("control shows no defect", before)
        print("CONTROL", layout, "direct remount requests", len(before), "cuesRereads",
              sum(offset >= cues for offset in before), flush=True)
    if "cached" in results:
        cached = summary["cached"]
        before = cached["remountRequestsBeforeFirstPacket"]
        assert len(before) <= 1, ("remount issued more than one request before its first packet", before)
        assert not any(offset >= cues for offset in before), ("remount re-read the Cues", before)
        assert len(cached["coldRequests"]) <= 2, ("cold mount issued extra requests", cached["coldRequests"])
        # One request where the cached range ends, plus the reconnect after the injected drop.
        assert len(cached["freshRequests"]) <= 2, ("fresh mount issued extra requests", cached["freshRequests"])
        assert cached["streamedRequests"] == [0], ("streamed source was not passed through", cached)
        resume = cached["coldResumeRequestsBeforeFirstPacket"]
        assert len(resume) <= 3, ("cold resume issued extra requests", resume)
        assert sum(offset >= tail_start for offset in resume) == 1, ("cold resume tail reads", resume)
        print("PASS", layout, "cached remount requests", len(before), "cuesRereads 0", flush=True)
        verify_holds(layout, results["cached"][0], results["cached"][2])
    if "direct" in results and "cached" in results:
        assert results["direct"][1] == results["cached"][1], ("packet digests differ", results)
        print("PASS", layout, "packet digests identical", sorted(results["cached"][1]), flush=True)


def verify_holds(layout, phases, holds):
    """The open-in-flight latch hold, as the start watchdog would observe it on each cached mount."""
    def hold(label):
        assert label in holds, ("no HOLD receipt", label, sorted(holds))
        return {key: value if key == "release" else int(value) for key, value in holds[label].items()}

    for label in ("cold", "streamed", "cold-resume"):
        # These opens read from the network, so the latch clears when the open returns, as before the cache.
        assert hold(label)["armed"] == 0 and hold(label)["release"] == "none", (label, "held without need", hold(label))
    for label in ("remount", "fresh", "delayed"):
        receipt = hold(label)
        assert receipt["armed"] == 1 and receipt["release"] == "answered", (label, "warm hold not answered", receipt)
        # The release publishes the bytes that answered it, on the same scale as the AVIOContext receipt.
        assert receipt["bytesAtArm"] < receipt["deliveredAtRelease"] <= receipt["bytesAtEnd"], \
            (label, "release bytes", receipt)
    delayed = hold("delayed")
    requests = phases["MOUNT6_DONE"]
    assert len(requests) == 1 and requests[0]["delayed"], ("delayed mount requests", requests)
    # The watchdog-like sampler still saw the latch raised a full second into the late first response.
    floor = int(FIRST_RESPONSE_DELAY * 1000) - 300
    assert delayed["heldMs"] >= floor and delayed["lastHeldSampleMs"] >= floor - 200, ("latch dropped early", delayed)
    refused = hold("refused")
    refusals = phases["MOUNT7_DONE"]
    assert refused["armed"] == 1 and refused["release"] == "failedTwice", ("refused hold", refused)
    assert len(refusals) == 2 and all(r["refused"] for r in refusals), ("refused mount requests", refusals)
    abandoned = hold("abandoned")
    assert abandoned["armed"] == 1 and abandoned["release"] == "closed", ("abandoned hold", abandoned)
    assert phases["MOUNT8_DONE"] == [], ("a warm open and probe must not touch the network", phases["MOUNT8_DONE"])
    print("PASS", layout, "open latch held until upstream answered", {
        label: (hold(label)["release"], hold(label)["heldMs"]) for label in sorted(holds)}, flush=True)


if __name__ == "__main__":
    main()
