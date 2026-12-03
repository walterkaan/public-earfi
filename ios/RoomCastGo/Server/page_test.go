package roomcast

import (
	"strings"
	"testing"
)

func TestListenerPageMatchesMacContract(t *testing.T) {
	html := listenerHTML(`Room <Cast> & "live"`, `Walt's <Phone>`, 1_700_000_000, false)
	for _, needle := range []string{
		"Powered by RoomCast",
		"https://roomcast.channel",
		"Keep this screen open. Earbuds work best.",
		"/reader.js",
		"/whep",
		"/earfi.json",
		"Waiting for the host to start",
		"This broadcast is full.",
		"Tap to listen",
		"video.play()",
		"The listener page could not load.",
		"JavaScript is required.",
		"100svh",
		"RoomCast Go App",
		"clamp(",
		"max-height:700px",
		"jitterBufferTarget=500",
		"playoutDelayHint=0.5",
		"statsOn",
		"concealmentEvents",
		"MediaMTXWebRTCReader",
		`readyState==="ended"`,
		"Room &lt;Cast&gt; &amp; &#34;live&#34;",
		"LIVE",
		"id=\"toggle\"",
		"id=\"wave\"",
		"1700000000",
	} {
		if !strings.Contains(html, needle) {
			t.Fatalf("page missing %q", needle)
		}
	}
	if strings.Contains(html, "<script>alert") || strings.Contains(html, `title">Room <Cast>`) {
		t.Fatalf("title was not escaped:\n%s", html)
	}
	if !strings.Contains(html, `"title":"Room \u003cCast\u003e \u0026 \"live\""`) &&
		!strings.Contains(html, `"title":"Room \u003cCast\u003e \u0026 \"live\""`) {
		// encoding/json escapes <, >, & only after our replacer. & becomes \u0026,
		// < and > become unicode escapes, quotes are JSON-escaped.
		if !strings.Contains(html, `\u003cCast\u003e`) || !strings.Contains(html, `\u0026`) {
			t.Fatalf("script title was not escaped:\n%s", html)
		}
	}
	if !strings.HasPrefix(string(readerJS), `"use strict";`) {
		t.Fatal("reader.js is not the MediaMTX file")
	}
	if !strings.Contains(string(readerJS), "class MediaMTXWebRTCReader") {
		t.Fatal("reader.js has no MediaMTXWebRTCReader")
	}
	if len(faviconPNG) < 8 {
		t.Fatal("favicon missing")
	}
}
