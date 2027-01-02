import JavaScriptCore

// Run the real inline script in isolation. The player host and the clock are local.
@main
private enum TrailerEmbedStartTests {
    @MainActor static func main() {
        var failures = 0
        var checks = 0
        func run(_ name: String, _ events: String, mode: YouTubeEmbedView.Mode = .interactive(startSeconds: 0)) {
            let page = YouTubeEmbedHTML.page(id: "testclip123", mode: mode)
            let script = page.components(separatedBy: "<script>")[1].components(separatedBy: "</script>")[0]
            if name == "script fetch failed" {
                precondition(page.contains("onerror=\"scriptFailed()\""), "the host script must report a load error")
            }
            let context = JSContext()!
            let setup = """
                var now = 0, next = 1, jobs = [], refusals = [], plays = 0, events, state = -1, time = 0;
                function setTimeout(fn, delay) {
                  jobs.push({ id: next, at: now + delay, call: fn });
                  return next++;
                }
                function clearTimeout(id) { jobs = jobs.filter(job => job.id !== id); }
                function until(t) {
                  if (t < now) throw Error("backwards clock");
                  while (jobs.sort((a,b) => a.at - b.at).length && jobs[0].at <= t) {
                    var job = jobs.shift(); now = job.at; job.call();
                  }
                  now = t;
                }
                var window = this;
                window.webkit = { messageHandlers: { vortxYT: { postMessage: m => {
                  if (m === 'failed') refusals.push(now);
                } } } };
                function host() {
                  window.YT = { PlayerState: { PLAYING:1, BUFFERING:3, PAUSED:2, CUED:5, ENDED:0 },
                    Player: function(_, options) {
                      this.start = options.playerVars.start;
                      events = options.events;
                      this.getDuration = () => 102;
                      this.mute = this.seekTo = () => {};
                      this.playVideo = () => { plays++; };
                      this.getCurrentTime = () => time;
                      this.getPlayerState = () => state;
                    }
                  };
                  onYouTubeIframeAPIReady();
                }
                function signalReady() { events.onReady({target: player}); }
                function change(n) { state = n; events.onStateChange({target: player, data:n}); }
                function error(n) { events.onError({target: player, data:n}); }
                function expect(failedAt, count = 1) {
                  if (String(refusals) !== String(failedAt) || plays !== count)
                    throw Error("refusals " + JSON.stringify(refusals) + ", plays " + plays);
                }
                """
            checks += 1
            context.evaluateScript(setup + "\n" + script + "\n" + events)
            if let error = context.exception {
                failures += 1
                print("FAIL \(name) \(error)")
            }
        }
        run("script fetch failed", "until(250); scriptFailed(); host(); until(16000); expect([250],0);")
        run("resume exact clip", """
            host(); signalReady();
            if (player.start !== 60) throw Error("missing trailer start");
            time = 60; change(3); until(13000); change(1); until(183000); expect([]);
            """, mode: .interactive(startSeconds: 60))
        run("resume never moves", """
            host(); signalReady(); time = 60; change(3); until(28000); expect([27000]);
            """, mode: .interactive(startSeconds: 60))
        run("resume clock advances", """
            host(); signalReady(); time = 60.1; until(92000); expect([]);
            """, mode: .interactive(startSeconds: 60))
        run("fresh start", "host(); signalReady(); if (player.start !== undefined) throw Error('stale start');")
        run("script error after playback", "host(); signalReady(); change(1); scriptFailed(); until(92000); expect([]);")
        run("missing host", "until(14999); expect([],0); until(15001); expect([15000],0);")
        run("late callback", "host(); until(16000); signalReady(); change(1); until(40000); expect([15000],0);")
        run("host after timeout", """
            until(16000); host(); expect([15000], 0);
            if (player !== null) throw Error("constructed a player after failure");
            """)
        run("playing after refusal", """
            var intervals = 0;
            function clearInterval() {}
            function setInterval() { intervals++; }
            host(); signalReady(); error(150); change(1); change(0); expect([0]);
            if (intervals) throw Error("started a loop after refusal");
            """, mode: .clip(startSeconds: 7, windowSeconds: 5))
        run("slow script", "until(7500); host(); until(8550); signalReady(); until(9000); change(1); until(91000); expect([]);")
        run("slow ready", "host(); until(14999); signalReady(); until(21000); change(1); until(91000); expect([]);")
        run("ready but stuck", "until(3000); host(); signalReady(); until(9999); expect([]); until(10000); expect([10000]);")
        run("buffer before pre-roll", "host(); signalReady(); until(1000); change(3); change(-1); until(16000); change(1); until(90000); expect([]);")
        run("buffer event before ready", "host(); change(3); change(-1); until(2000); signalReady(); until(18000); change(1); until(90000); expect([]);")
        run("finite refill", "host(); signalReady(); change(3); until(26000); change(3); expect([]); until(27000); expect([27000]);")
        run("state only", "host(); signalReady(); state = 3; until(22000); change(1); until(91000); expect([]);")
        run("playing after a stalled start", "host(); signalReady(); change(3); until(12000); change(1); change(-1); until(91000); expect([]);")
        run("duplicate ready cannot delay refusal", "host(); signalReady(); until(6000); signalReady(); until(7100); expect([7000]);")
        run("refused before ready", "host(); error(150); signalReady(); until(41000); expect([0],0);")
        run("manual controls", "host(); signalReady(); change(2); until(91000); expect([]);")
        run("cued", "host(); signalReady(); change(5); until(91000); expect([]);")
        run("progress without state", "host(); signalReady(); time = 0.1; until(91000); expect([]);")
        run("transient", "host(); signalReady(); error(2); error(5); change(1); until(91000); expect([]);")
        for code in [100, 101, 150, 151, 152, 153] {
            run("refusal \(code)", "host(); signalReady(); until(500); error(\(code)); error(\(code)); until(91000); expect([500]);")
        }
        run("missing backdrop", "until(7000); expect([7000],0);", mode: .background)
        run("backdrop startup", "host(); signalReady(); change(3); until(7100); expect([]);", mode: .background)
        run("clip cover", "host(); signalReady(); change(3); until(7100); expect([]);", mode: .clip(startSeconds: 7, windowSeconds: 5))
        print("Trailer embed startup \(checks - failures)/\(checks)")
        if failures > 0 { exit(1) }
    }
}
