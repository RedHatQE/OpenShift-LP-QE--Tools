//go:build unit

package handler

import (
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/slack-go/slack"
	"github.com/slack-go/slack/slackevents"

	"github.com/RedHatQE/OpenShift-LP-QE--Tools/apps/prow-analyzer/pkg/analyzer"
)

// In-memory test doubles avoid external services.

// doerFunc adapts a function to analyzer.HTTPDoer so tests can drive the
// analyzer's HTTP responses without a network.
type doerFunc func(*http.Request) (*http.Response, error)

func (f doerFunc) Do(r *http.Request) (*http.Response, error) { return f(r) }

// mockSlackDoer is an in-memory Slack HTTP transport. It records chat.postMessage
// text and, when ok is false, makes PostMessage return an error so the caller's
// post-error branch is exercised — all without opening a socket.
type mockSlackDoer struct {
	mu        sync.Mutex
	texts     []string
	threadTSs []string // thread_ts of each post, in arrival order (for FIFO assertions)
	ok        bool
	posted    chan string   // optional: receives each posted text for channel-based test sync
	panicOnce bool          // when true, panic on the first chat.postMessage, then behave normally
	panicked  bool
	block     chan struct{} // when non-nil, each chat.postMessage blocks until this is closed/sent
}

func (m *mockSlackDoer) Do(req *http.Request) (*http.Response, error) {
	if strings.Contains(req.URL.Path, "chat.postMessage") {
		m.mu.Lock()
		if m.panicOnce && !m.panicked {
			m.panicked = true
			m.mu.Unlock()
			panic("mock postMessage panic") // exercises the worker's panic recovery
		}
		m.mu.Unlock()
		if m.block != nil {
			// Simulate a slow/blocked Slack post, but honor the request context so a
			// caller's deadline (reply/notice timeout) can still unblock it.
			select {
			case <-m.block:
			case <-req.Context().Done():
				return nil, req.Context().Err()
			}
		}
		_ = req.ParseForm()
		text := req.PostForm.Get("text")
		ts := req.PostForm.Get("thread_ts")
		m.mu.Lock()
		m.texts = append(m.texts, text)
		m.threadTSs = append(m.threadTSs, ts)
		m.mu.Unlock()
		if m.posted != nil {
			select {
			case m.posted <- text:
			default:
			}
		}
		if !m.ok {
			return jsonResp(`{"ok":false,"error":"posting_error"}`), nil
		}
	}
	return jsonResp(`{"ok":true,"ts":"123"}`), nil
}

func (m *mockSlackDoer) captured() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]string(nil), m.texts...)
}

func (m *mockSlackDoer) capturedTS() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]string(nil), m.threadTSs...)
}

func jsonResp(body string) *http.Response {
	return &http.Response{
		StatusCode: 200,
		Body:       io.NopCloser(strings.NewReader(body)),
		Header:     make(http.Header),
	}
}

// newMockSlack returns a *slack.Client backed by an in-memory transport.
func newMockSlack(ok bool) (*slack.Client, *mockSlackDoer) {
	d := &mockSlackDoer{ok: ok}
	return slack.New("test-token", slack.OptionHTTPClient(d)), d
}

// passingJobAnalyzer builds an analyzer whose Prow finished.json fetch reports a
// passing job, so the "skip analysis" path can be exercised.
func passingJobAnalyzer() *analyzer.Analyzer {
	stub := doerFunc(func(*http.Request) (*http.Response, error) {
		return jsonResp(`{"passed":true}`), nil
	})
	return analyzer.NewAnalyzer("", "", "", analyzer.WithHTTPClient(stub))
}

// failingJobAnalyzer builds an analyzer whose HTTP client always errors, so the
// finished.json probe is OutcomeUnknown (analysis proceeds) and AnalyzeFailure
// then errors — exercising the analysis-failure path.
func failingJobAnalyzer() *analyzer.Analyzer {
	stub := doerFunc(func(*http.Request) (*http.Response, error) {
		return nil, context.DeadlineExceeded
	})
	return analyzer.NewAnalyzer("", "", "", analyzer.WithHTTPClient(stub))
}

// successAnalyzer builds an analyzer whose MCP round-trip succeeds in memory
// (initialize returns a session id; tools/call returns SSE analysis text).
func successAnalyzer() *analyzer.Analyzer {
	stub := doerFunc(func(req *http.Request) (*http.Response, error) {
		var m struct {
			Method string `json:"method"`
		}
		if req.Body != nil {
			json.NewDecoder(req.Body).Decode(&m)
		}
		if m.Method == "initialize" {
			r := jsonResp(`{"jsonrpc":"2.0","id":0}`)
			r.Header.Set("Mcp-Session-Id", "s1")
			return r, nil
		}
		return jsonResp(`data: {"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"Analysis"}]}}` + "\n"), nil
	})
	return analyzer.NewAnalyzer("", "", "", analyzer.WithHTTPClient(stub))
}

func msgCallback(m *slackevents.MessageEvent) *slackevents.EventsAPIEvent {
	return &slackevents.EventsAPIEvent{
		Type: slackevents.CallbackEvent,
		InnerEvent: slackevents.EventsAPIInnerEvent{
			Type: string(slackevents.Message),
			Data: m,
		},
	}
}

// --- New / options / accessors ---

func TestNew(t *testing.T) {
	client := &slack.Client{}
	a := analyzer.NewAnalyzer("url", "token", "template")
	h := New(client, a, []string{"C123", "C456"})

	hh, ok := h.(*handler)
	if !ok {
		t.Fatal("Expected handler type")
	}
	if hh.client != client {
		t.Error("Client not set correctly")
	}
	if hh.analyzer != a {
		t.Error("Analyzer not set correctly")
	}
	if len(hh.monitoredChannels) != 2 {
		t.Errorf("Expected 2 monitored channels, got %d", len(hh.monitoredChannels))
	}
	if !hh.monitoredChannels["C123"] || !hh.monitoredChannels["C456"] {
		t.Error("Channels not added to map correctly")
	}
}

func TestNew_EmptyChannelsFailClosed(t *testing.T) {
	// Fail-closed: no channels and no explicit opt-in ⇒ monitor nothing.
	hh := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{}).(*handler)
	if hh.monitorAll {
		t.Error("Expected monitorAll to be false (fail-closed) when no channels are configured")
	}
	if len(hh.monitoredChannels) != 0 {
		t.Errorf("Expected empty channel map, got %d entries", len(hh.monitoredChannels))
	}
}

func TestNew_BlankChannelEntriesIgnored(t *testing.T) {
	hh := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{""}).(*handler)
	if hh.monitorAll {
		t.Error("Expected monitorAll to be false (fail-closed) when only blank channel entries are provided")
	}
	if len(hh.monitoredChannels) != 0 {
		t.Errorf("Expected empty channel map, got %d entries", len(hh.monitoredChannels))
	}
}

func TestWithMonitorAll(t *testing.T) {
	hh := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{}, WithMonitorAll(true)).(*handler)
	if !hh.monitorAll {
		t.Error("Expected monitorAll to be true when WithMonitorAll(true) is set")
	}
	// Explicitly disabling keeps the fail-closed default.
	hh = New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{}, WithMonitorAll(false)).(*handler)
	if hh.monitorAll {
		t.Error("Expected monitorAll to remain false when WithMonitorAll(false) is set")
	}
}

func TestHandle_MonitorAllAllowsUnlistedChannel(t *testing.T) {
	// With monitor-all opted in and no allow-list, a message in any channel is
	// handled (dispatched for analysis).
	client, _ := newMockSlack(true)
	h := New(client, successAnalyzer(), []string{}, WithMonitorAll(true))
	cb := msgCallback(&slackevents.MessageEvent{
		Channel:   "C-unlisted",
		TimeStamp: "123.456",
		Text:      "https://prow.ci.openshift.org/?pr=42",
	})
	handled, err := h.Handle(cb, slog.Default())
	if !handled || err != nil {
		t.Errorf("Expected the request to be handled, got handled=%v err=%v", handled, err)
	}
}

func TestNew_DedupTTLFromTimeout(t *testing.T) {
	t.Setenv("MCP_TIMEOUT_SECONDS", "1800")
	hh := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"}).(*handler)
	if want := 1800*time.Second + dedupGrace; hh.dedupTTL != want {
		t.Errorf("dedupTTL = %v, want %v", hh.dedupTTL, want)
	}
}

func TestNew_DedupTTLFollowsWithTimeoutOverride(t *testing.T) {
	// The suppression window follows WithTimeout rather than the shared env
	// default; this asserts its sizing formula, not total analysis duration.
	t.Setenv("MCP_TIMEOUT_SECONDS", "") // bare env would otherwise be DefaultMCPTimeout
	override := 3600 * time.Second
	a := analyzer.NewAnalyzer("", "", "", analyzer.WithTimeout(override))
	hh := New(&slack.Client{}, a, []string{"C123"}).(*handler)
	if want := override + dedupGrace; hh.dedupTTL != want {
		t.Errorf("dedupTTL = %v, want %v (must follow WithTimeout override, not MCP_TIMEOUT_SECONDS)", hh.dedupTTL, want)
	}
}

func TestNew_DedupTTLFloor(t *testing.T) {
	t.Setenv("MCP_TIMEOUT_SECONDS", "1")
	hh := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"}).(*handler)
	if hh.dedupTTL != minDedupTTL {
		t.Errorf("dedupTTL = %v, want floor %v", hh.dedupTTL, minDedupTTL)
	}
}

func TestIdentifier(t *testing.T) {
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{})
	if h.Identifier() != "prow-analyzer" {
		t.Errorf("Expected identifier 'prow-analyzer', got %q", h.Identifier())
	}
}

func TestActorOf(t *testing.T) {
	tests := []struct {
		name string
		msg  *slackevents.MessageEvent
		want string
	}{
		{name: "human user", msg: &slackevents.MessageEvent{User: "U1"}, want: "U1"},
		{name: "bot username", msg: &slackevents.MessageEvent{Username: "chai-bot"}, want: "chai-bot"},
		{name: "bot id only", msg: &slackevents.MessageEvent{BotID: "B1"}, want: "B1"},
		{name: "user preferred over username", msg: &slackevents.MessageEvent{User: "U1", Username: "name"}, want: "U1"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := actorOf(tt.msg); got != tt.want {
				t.Errorf("actorOf() = %q, want %q", got, tt.want)
			}
		})
	}
}

func TestExtractProwURL(t *testing.T) {
	t.Run("from text", func(t *testing.T) {
		msg := &slackevents.MessageEvent{Text: "see https://prow.ci.openshift.org/view/gs/test/job/1"}
		if got := extractProwURL(msg); got != "https://prow.ci.openshift.org/view/gs/test/job/1" {
			t.Errorf("got %q", got)
		}
	})
	t.Run("from attachment", func(t *testing.T) {
		msg := &slackevents.MessageEvent{
			Text:        "Job failed :x:",
			Attachments: []slack.Attachment{{Text: "See https://prow.ci.openshift.org/view/gs/test/job/2 for details"}},
		}
		if got := extractProwURL(msg); got != "https://prow.ci.openshift.org/view/gs/test/job/2" {
			t.Errorf("got %q", got)
		}
	})
	t.Run("none", func(t *testing.T) {
		msg := &slackevents.MessageEvent{Text: "no url here", Attachments: []slack.Attachment{{Text: "still none"}}}
		if got := extractProwURL(msg); got != "" {
			t.Errorf("expected empty, got %q", got)
		}
	})
}

func newDedupHandler() *handler {
	return &handler{
		dedupTTL:     10 * time.Minute,
		recentlySeen: make(map[string]time.Time),
		inFlight:     make(map[string]bool),
	}
}

func TestDedupStart(t *testing.T) {
	h := newDedupHandler()

	// First observation: accepted and marked in flight.
	if h.dedupStart("k1") {
		t.Error("First observation of a key must not be suppressed")
	}
	if !h.inFlight["k1"] {
		t.Error("An accepted key must be marked in flight")
	}
	// While in flight, a duplicate is suppressed — regardless of any time window.
	if !h.dedupStart("k1") {
		t.Error("A key still in flight must be suppressed")
	}

	// A key completed within the window is suppressed even once it is no longer in
	// flight.
	h.dedupDone("k1") // clears in-flight, stamps completion now
	if h.inFlight["k1"] {
		t.Error("dedupDone must clear the in-flight mark")
	}
	if !h.dedupStart("k1") {
		t.Error("A key completed within dedupTTL must be suppressed")
	}

	// A completion older than dedupTTL is pruned and no longer suppresses. Clear the
	// in-flight mark dedupStart just set so only the stale stamp is under test.
	h.dedupCancel("k1")
	h.mu.Lock()
	h.recentlySeen["k1"] = time.Now().Add(-2 * h.dedupTTL)
	h.mu.Unlock()
	if h.dedupStart("k1") {
		t.Error("A completion older than dedupTTL must not suppress")
	}
	h.mu.Lock()
	_, stale := h.recentlySeen["k1"]
	h.mu.Unlock()
	// The stale entry was replaced by the fresh in-flight acceptance; either way it
	// must not linger as an expired completion stamp.
	if stale && !h.inFlight["k1"] {
		t.Error("A stale completion entry must be pruned")
	}
}

func TestDedupCancel(t *testing.T) {
	h := newDedupHandler()
	if h.dedupStart("k") {
		t.Fatal("expected first start to be accepted")
	}
	h.dedupCancel("k")
	if h.inFlight["k"] {
		t.Error("dedupCancel must clear the in-flight mark")
	}
	if _, ok := h.recentlySeen["k"]; ok {
		t.Error("dedupCancel must not record a completion (a retry must be allowed)")
	}
	if h.dedupStart("k") {
		t.Error("after cancel, the key must be acceptable again")
	}
}

func TestDedupDone(t *testing.T) {
	h := newDedupHandler()
	h.inFlight["k"] = true
	h.dedupDone("k")
	if h.inFlight["k"] {
		t.Error("dedupDone must clear the in-flight mark")
	}
	if _, ok := h.recentlySeen["k"]; !ok {
		t.Error("dedupDone must record a completion stamp")
	}
}

// --- Handle: early-return branches (no goroutine spawned) ---

func TestHandle_NotCallbackEvent(t *testing.T) {
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"})
	handled, err := h.Handle(&slackevents.EventsAPIEvent{Type: slackevents.URLVerification}, slog.Default())
	if handled || err != nil {
		t.Errorf("handled=%v err=%v", handled, err)
	}
}

func TestHandle_NotMessageEvent(t *testing.T) {
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"})
	cb := &slackevents.EventsAPIEvent{
		Type: slackevents.CallbackEvent,
		InnerEvent: slackevents.EventsAPIInnerEvent{
			Type: string(slackevents.AppMention),
			Data: &slackevents.AppMentionEvent{},
		},
	}
	handled, err := h.Handle(cb, slog.Default())
	if handled || err != nil {
		t.Errorf("handled=%v err=%v", handled, err)
	}
}

func TestHandle_DeletedMessageIgnored(t *testing.T) {
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"})
	cb := msgCallback(&slackevents.MessageEvent{
		SubType:   "message_deleted",
		Channel:   "C123",
		TimeStamp: "123.456",
		Text:      "https://prow.ci.openshift.org/view/gs/test/job/1",
	})
	handled, err := h.Handle(cb, slog.Default())
	if handled || err != nil {
		t.Errorf("handled=%v err=%v", handled, err)
	}
}

func TestHandle_EditedMessageResolvedNoURL(t *testing.T) {
	// A message_changed event resolves the nested Message and inherits the outer
	// channel; with no Prow URL it must return unhandled — covering the resolve path
	// without spawning any analysis.
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"})
	cb := msgCallback(&slackevents.MessageEvent{
		SubType: "message_changed",
		Channel: "C123",
		Message: &slackevents.MessageEvent{TimeStamp: "123.456", Text: "no prow url"},
	})
	handled, err := h.Handle(cb, slog.Default())
	if handled || err != nil {
		t.Errorf("handled=%v err=%v", handled, err)
	}
}

func TestHandle_NonAllowedBotMessageIgnored(t *testing.T) {
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"},
		WithAllowedBotIDs([]string{"B-chai"}))
	cb := msgCallback(&slackevents.MessageEvent{
		BotID:     "B-other",
		Channel:   "C123",
		TimeStamp: "123.456",
		Text:      "https://prow.ci.openshift.org/view/gs/test/job/1",
	})
	handled, err := h.Handle(cb, slog.Default())
	if handled || err != nil {
		t.Errorf("handled=%v err=%v", handled, err)
	}
}

func TestHandle_SelfBotMessageIgnored(t *testing.T) {
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"},
		WithAllowedBotIDs([]string{"B-self"}), WithSelfBotID("B-self"))
	cb := msgCallback(&slackevents.MessageEvent{
		BotID:     "B-self",
		Channel:   "C123",
		TimeStamp: "123.456",
		Text:      "https://prow.ci.openshift.org/view/gs/test/job/1",
	})
	handled, err := h.Handle(cb, slog.Default())
	if handled || err != nil {
		t.Errorf("handled=%v err=%v", handled, err)
	}
}

func TestHandle_UnmonitoredChannel(t *testing.T) {
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"})
	cb := msgCallback(&slackevents.MessageEvent{
		Channel: "C999",
		Text:    "https://prow.ci.openshift.org/view/gs/test/job/1",
	})
	handled, err := h.Handle(cb, slog.Default())
	if handled || err != nil {
		t.Errorf("handled=%v err=%v", handled, err)
	}
}

func TestHandle_NoProwURL(t *testing.T) {
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"})
	cb := msgCallback(&slackevents.MessageEvent{
		Channel: "C123",
		Text:    "Just a regular message without a Prow URL",
	})
	handled, err := h.Handle(cb, slog.Default())
	if handled || err != nil {
		t.Errorf("handled=%v err=%v", handled, err)
	}
}

func TestHandle_DuplicateSuppressed(t *testing.T) {
	// Pre-seed the dedup set so the request is recognized as a duplicate and
	// acknowledged (handled) without spawning a second analysis.
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"}).(*handler)
	url := "https://prow.ci.openshift.org/view/gs/test/job/1"
	h.recentlySeen["C123|"+url] = time.Now()

	cb := msgCallback(&slackevents.MessageEvent{Channel: "C123", TimeStamp: "1", Text: url})
	handled, err := h.Handle(cb, slog.Default())
	if !handled || err != nil {
		t.Errorf("handled=%v err=%v", handled, err)
	}
}

func TestHandle_QueueFull(t *testing.T) {
	// The target channel's queue is full: the request is acknowledged but dropped,
	// the user is told the queue is full, and the dedup mark is forgotten. A failing
	// Slack post also exercises the post-error branch. Pre-seed a saturated queue with
	// no worker so the non-blocking send fails deterministically (nothing drains it).
	client, doer := newMockSlack(false)
	doer.posted = make(chan string, 1) // the queue-full notice is posted asynchronously
	h := New(client, analyzer.NewAnalyzer("", "", ""), []string{"C123"}).(*handler)
	fullQ := &channelQueue{ch: make(chan request, channelQueueSize)}
	for i := 0; i < channelQueueSize; i++ {
		fullQ.ch <- request{}
	}
	h.queuesMu.Lock()
	h.queues["C123"] = fullQ
	h.queuesMu.Unlock()

	url := "https://prow.ci.openshift.org/view/gs/test/job/1"
	cb := msgCallback(&slackevents.MessageEvent{Channel: "C123", TimeStamp: "123.456", Text: url})

	handled, err := h.Handle(cb, slog.Default())
	if !handled || err != nil {
		t.Errorf("handled=%v err=%v", handled, err)
	}
	select {
	case <-doer.posted:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for the asynchronous queue-full notice")
	}
	texts := doer.captured()
	if len(texts) != 1 || !strings.Contains(texts[0], "queue is currently full") {
		t.Errorf("Expected a queue-full notice, got %v", texts)
	}
	h.mu.Lock()
	inFlight := h.inFlight["C123|"+url]
	h.mu.Unlock()
	if inFlight {
		t.Error("Expected the queue-full request to be cleared from the in-flight set so a retry is allowed")
	}
}

// TestHandle_QueuedBehindBacklogAck covers the ack posted when a request is accepted
// behind an existing backlog. One request is pre-seeded with no worker, so the backlog
// is deterministic (ahead == 1) and nothing drains it; a failing Slack post (ok=false)
// also exercises the ack post-error branch.
func TestHandle_QueuedBehindBacklogAck(t *testing.T) {
	client, doer := newMockSlack(false)
	doer.posted = make(chan string, 1) // the ack is posted asynchronously
	h := New(client, analyzer.NewAnalyzer("", "", ""), []string{"C123"}).(*handler)
	seeded := &channelQueue{ch: make(chan request, channelQueueSize)}
	seeded.ch <- request{} // one request already waiting ⇒ the next is accepted with ahead == 1
	h.queuesMu.Lock()
	h.queues["C123"] = seeded
	h.queuesMu.Unlock()

	url := "https://prow.ci.openshift.org/view/gs/test/job/1"
	cb := msgCallback(&slackevents.MessageEvent{Channel: "C123", TimeStamp: "123.456", Text: url})
	handled, err := h.Handle(cb, slog.Default())
	if !handled || err != nil {
		t.Fatalf("handled=%v err=%v", handled, err)
	}
	select {
	case <-doer.posted:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for the asynchronous queued-behind ack")
	}
	texts := doer.captured()
	if len(texts) != 1 || !strings.Contains(texts[0], "queued behind 1 earlier request") {
		t.Errorf("Expected a queued-behind-backlog ack, got %v", texts)
	}
}

// TestPostNotice_DropsWhenSaturated covers the bounded notice path: once the notice
// semaphore is saturated, a further notice is dropped (best-effort) rather than
// spawning an unbounded goroutine.
func TestPostNotice_DropsWhenSaturated(t *testing.T) {
	client, doer := newMockSlack(true)
	h := New(client, analyzer.NewAnalyzer("", "", ""), []string{"C123"}).(*handler)
	for i := 0; i < maxConcurrentNotices; i++ {
		h.notices <- struct{}{} // saturate the semaphore
	}
	h.postNotice("C123", "1", "dropped", slog.New(slog.NewTextHandler(io.Discard, nil)))
	time.Sleep(20 * time.Millisecond) // a wrongly-spawned goroutine would post in this window
	if texts := doer.captured(); len(texts) != 0 {
		t.Errorf("expected the notice to be dropped when saturated, but it posted: %v", texts)
	}
}

// TestHandle_NoticeDoesNotBlockEventLoop is sg-rh's requested guard: a slow notice post
// must not stall the single Socket Mode event loop. One channel's notice post blocks;
// Handle must still return promptly for that channel and the next one. A synchronous
// post (the prior behaviour) would wedge here until the test times out.
func TestHandle_NoticeDoesNotBlockEventLoop(t *testing.T) {
	client, doer := newMockSlack(true)
	doer.block = make(chan struct{}) // every notice post blocks until closed
	defer close(doer.block)
	h := New(client, analyzer.NewAnalyzer("", "", ""), []string{"C-A", "C-B"}).(*handler)
	for _, chID := range []string{"C-A", "C-B"} {
		full := &channelQueue{ch: make(chan request, channelQueueSize)}
		for i := 0; i < channelQueueSize; i++ {
			full.ch <- request{}
		}
		h.queuesMu.Lock()
		h.queues[chID] = full // pre-fill so each Handle takes the queue-full notice path
		h.queuesMu.Unlock()
	}

	done := make(chan struct{})
	go func() {
		h.Handle(msgCallback(&slackevents.MessageEvent{Channel: "C-A", TimeStamp: "1", Text: "https://prow.ci.openshift.org/view/gs/t/job/1"}), slog.Default())
		h.Handle(msgCallback(&slackevents.MessageEvent{Channel: "C-B", TimeStamp: "2", Text: "https://prow.ci.openshift.org/view/gs/t/job/2"}), slog.Default())
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("Handle blocked the event loop while a notice post was in flight")
	}
}

// TestHandle_DuplicateSuppressedWhileInFlightPastWindow is sg-rh's requested guard for
// the in-flight dedup: the original is still queued/running and the time window has
// already elapsed, yet a repost of the same URL must still be suppressed rather than
// enqueued as a second analysis.
func TestHandle_DuplicateSuppressedWhileInFlightPastWindow(t *testing.T) {
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"}).(*handler)
	h.dedupTTL = time.Nanosecond // the time-based window is effectively already expired
	url := "https://prow.ci.openshift.org/view/gs/test/job/1"
	key := "C123|" + url
	h.mu.Lock()
	h.inFlight[key] = true // the original request is still in flight
	h.mu.Unlock()

	cb := msgCallback(&slackevents.MessageEvent{Channel: "C123", TimeStamp: "2", Text: url})
	handled, err := h.Handle(cb, slog.Default())
	if !handled || err != nil {
		t.Fatalf("handled=%v err=%v", handled, err)
	}
	// Suppressed before enqueue ⇒ no queue/worker was created for C123.
	h.queuesMu.Lock()
	_, created := h.queues["C123"]
	h.queuesMu.Unlock()
	if created {
		t.Error("a duplicate was enqueued while the original was still in flight past the dedup window")
	}
}

// TestAnalyzeAndRespond_ReplyTimeout guards that a worker-side reply post carries a
// deadline: a hung Slack post must not hold the worker (and its global semaphore slot)
// forever. The mock post blocks but honors the request context, so a short replyTimeout
// must release analyzeAndRespond.
func TestAnalyzeAndRespond_ReplyTimeout(t *testing.T) {
	h, doer := newHandler(t, passingJobAnalyzer(), true) // passing job ⇒ one skip reply
	doer.block = make(chan struct{})                     // the reply post blocks until ctx fires
	defer close(doer.block)
	h.replyTimeout = 20 * time.Millisecond

	done := make(chan struct{})
	go func() {
		h.analyzeAndRespond(context.Background(),
			&slackevents.MessageEvent{Channel: "C123", TimeStamp: "1"},
			"https://prow.ci.openshift.org/view/gs/t/job/1",
			slog.New(slog.NewTextHandler(io.Discard, nil)))
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("analyzeAndRespond hung on a blocked reply post; the reply has no deadline")
	}
}

// Exercise async dispatch with in-memory transports; response branches are
// tested directly below.
func TestHandle_SpawnsAnalysis(t *testing.T) {
	client, _ := newMockSlack(true)
	h := New(client, successAnalyzer(), []string{"C123"})

	// A "?pr=" URL matches the extractor but has no derivable finished.json, so the
	// dispatched analysis needs no separate outcome probe.
	cb := msgCallback(&slackevents.MessageEvent{
		Channel:   "C123",
		TimeStamp: "123.456",
		Text:      "https://prow.ci.openshift.org/?pr=12345",
	})
	handled, err := h.Handle(cb, slog.Default())
	if !handled || err != nil {
		t.Errorf("Expected the request to be handled, got handled=%v err=%v", handled, err)
	}
}

// --- per-channel queue dispatch ---

// TestEnqueue_PerChannelIsolation is the core of the per-channel design: a saturated
// queue for one channel must not block a different channel. Both channels are
// pre-seeded with queues and no worker, so sends are non-blocking and deterministic.
func TestEnqueue_PerChannelIsolation(t *testing.T) {
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C-A", "C-B"}).(*handler)

	full := &channelQueue{ch: make(chan request, channelQueueSize)}
	for i := 0; i < channelQueueSize; i++ {
		full.ch <- request{}
	}
	empty := &channelQueue{ch: make(chan request, channelQueueSize)}
	h.queuesMu.Lock()
	h.queues["C-A"] = full
	h.queues["C-B"] = empty
	h.queuesMu.Unlock()

	if _, ok := h.enqueue("C-A", request{}); ok {
		t.Error("Expected enqueue to a full channel queue to be rejected")
	}
	if ahead, ok := h.enqueue("C-B", request{}); !ok {
		t.Error("Expected enqueue to an idle channel queue to succeed despite another channel being full")
	} else if ahead != 0 {
		t.Errorf("Expected an idle channel to report 0 requests ahead, got %d", ahead)
	}
}

// TestEnqueue_CreatesWorkerAndDrains verifies the lazy worker: enqueueing to a new
// channel spins up a worker that drains the queue, runs the analysis, and posts.
func TestEnqueue_CreatesWorkerAndDrains(t *testing.T) {
	client, doer := newMockSlack(true)
	doer.posted = make(chan string, 1) // channel-based sync: signaled when the worker posts
	h := New(client, successAnalyzer(), []string{"C123"}).(*handler)

	// A "?pr=" URL matches the extractor but needs no separate outcome probe.
	req := request{
		ctx:     context.Background(),
		msg:     &slackevents.MessageEvent{Channel: "C123", TimeStamp: "1"},
		prowURL: "https://prow.ci.openshift.org/?pr=12345",
		logger:  slog.Default(),
	}
	if _, ok := h.enqueue("C123", req); !ok {
		t.Fatal("Expected the first enqueue to a fresh channel to succeed")
	}

	select {
	case <-doer.posted:
	case <-time.After(2 * time.Second):
		t.Error("Timed out waiting for the per-channel worker to drain the queue and post a response")
	}
}

// TestWorker_RetiresWhenIdle verifies an idle worker retires and removes its queue
// entry, so observed-but-quiet channels do not leak goroutines. Synchronized on the
// handler's test-only `retired` channel rather than sleeping.
func TestWorker_RetiresWhenIdle(t *testing.T) {
	h := New(&slack.Client{}, analyzer.NewAnalyzer("", "", ""), []string{"C123"}).(*handler)
	h.idleTimeout = time.Millisecond // retire almost immediately once the queue drains
	h.retired = make(chan string, 1)

	q := &channelQueue{ch: make(chan request, channelQueueSize)}
	h.queuesMu.Lock()
	h.queues["C123"] = q
	h.queuesMu.Unlock()
	go h.worker("C123", q) // empty queue: the worker should idle out and retire

	select {
	case got := <-h.retired:
		if got != "C123" {
			t.Errorf("Expected channel C123 to retire, got %q", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Timed out waiting for the idle worker to retire")
	}

	h.queuesMu.Lock()
	_, stillRegistered := h.queues["C123"]
	h.queuesMu.Unlock()
	if stillRegistered {
		t.Error("Expected the retired worker's queue entry to be removed from the map")
	}
}

// TestWorker_ProcessesInFIFOOrder locks in the PR's headline guarantee: a single
// channel's requests are processed in insertion order. The queue is pre-seeded in a
// known order before the worker starts, so the single worker drains it deterministically;
// each request carries a distinct thread_ts, which the mock records in post order.
// It defends the invariant against a future refactor (e.g. a slice/heap-backed queue)
// silently breaking FIFO.
func TestWorker_ProcessesInFIFOOrder(t *testing.T) {
	client, doer := newMockSlack(true)
	doer.posted = make(chan string, 3)
	// passingJobAnalyzer makes analyzeAndRespond take the fast "job passed" post path,
	// so each request resolves to exactly one deterministic PostMessage.
	h := New(client, passingJobAnalyzer(), []string{"C123"}).(*handler)

	q := &channelQueue{ch: make(chan request, channelQueueSize)}
	mkReq := func(ts string) request {
		return request{
			ctx:     context.Background(),
			msg:     &slackevents.MessageEvent{Channel: "C123", TimeStamp: ts},
			prowURL: "https://prow.ci.openshift.org/view/gs/test/job/1",
			logger:  slog.New(slog.NewTextHandler(io.Discard, nil)),
		}
	}
	want := []string{"ts-1", "ts-2", "ts-3"}
	for _, ts := range want {
		q.ch <- mkReq(ts)
	}
	h.queuesMu.Lock()
	h.queues["C123"] = q
	h.queuesMu.Unlock()
	go h.worker("C123", q)

	for i := 0; i < len(want); i++ {
		select {
		case <-doer.posted:
		case <-time.After(2 * time.Second):
			t.Fatalf("timed out waiting for post %d of %d", i+1, len(want))
		}
	}

	got := doer.capturedTS()
	if len(got) != len(want) {
		t.Fatalf("expected %d posts, got %d: %v", len(want), len(got), got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("per-channel FIFO order not preserved: got %v want %v", got, want)
		}
	}
}

// TestWorker_RecoversFromPanicAndKeepsServing locks in the panic-safety of the
// worker's semaphore handling: a panic in one analysis must not leak the global
// semaphore slot or tear down the channel's worker (which would strand every other
// request already queued for that channel). The first request's post panics; the
// worker must recover, free the slot, and still serve the second request.
func TestWorker_RecoversFromPanicAndKeepsServing(t *testing.T) {
	client, doer := newMockSlack(true)
	doer.posted = make(chan string, 1)
	doer.panicOnce = true // the first PostMessage panics
	h := New(client, passingJobAnalyzer(), []string{"C123"}).(*handler)

	q := &channelQueue{ch: make(chan request, channelQueueSize)}
	mkReq := func(ts string) request {
		return request{
			ctx:     context.Background(),
			msg:     &slackevents.MessageEvent{Channel: "C123", TimeStamp: ts},
			prowURL: "https://prow.ci.openshift.org/view/gs/test/job/1",
			logger:  slog.New(slog.NewTextHandler(io.Discard, nil)),
		}
	}
	q.ch <- mkReq("ts-panic") // this analysis panics mid-post
	q.ch <- mkReq("ts-ok")    // this one must still be served
	h.queuesMu.Lock()
	h.queues["C123"] = q
	h.queuesMu.Unlock()
	go h.worker("C123", q)

	select {
	case <-doer.posted:
		// The second request posted ⇒ the worker survived the panic and kept draining.
	case <-time.After(2 * time.Second):
		t.Fatal("worker did not survive a panicking analysis; the second queued request was never served")
	}

	// The slot the panicking analysis acquired must have been released by the
	// deferred recover, leaving the semaphore empty once the second request also
	// released. Poll briefly: the second release happens just after its post.
	deadline := time.Now().Add(time.Second)
	for len(h.semaphore) != 0 && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	if n := len(h.semaphore); n != 0 {
		t.Errorf("semaphore slot leaked after a panicking analysis: len=%d, want 0", n)
	}
}

// TestResetTimer covers both branches of the worker's timer-reuse helper: an active
// timer (Stop returns true, no drain) and an already-fired timer with a pending tick
// (Stop returns false, the drain path runs). Exercised directly so neither branch
// depends on a timing race inside worker.
func TestResetTimer(t *testing.T) {
	// Active timer: Stop succeeds, the drain select is skipped, Reset rearms it.
	active := time.NewTimer(time.Hour)
	resetTimer(active, time.Hour)
	if !active.Stop() {
		t.Error("expected the reset active timer to still be running")
	}

	// Expired timer with a pending tick: Stop returns false and the drain runs.
	fired := time.NewTimer(time.Millisecond)
	<-fired.C // consume... then re-arm it to fire again so a tick is pending
	fired.Reset(time.Millisecond)
	time.Sleep(10 * time.Millisecond) // let it fire; tick now pending in fired.C
	resetTimer(fired, time.Hour)      // exercises the !Stop() drain branch
	select {
	case <-fired.C:
		t.Error("expected resetTimer to have drained the pending tick")
	default:
	}
	fired.Stop()
}

// --- analyzeAndRespond: every outcome/post branch, called directly ---

func newHandler(t *testing.T, a *analyzer.Analyzer, ok bool) (*handler, *mockSlackDoer) {
	t.Helper()
	client, doer := newMockSlack(ok)
	h := &handler{
		client:            client,
		analyzer:          a,
		monitoredChannels: map[string]bool{"C123": true},
	}
	return h, doer
}

func TestAnalyzeAndRespond_PassingJobSkipped(t *testing.T) {
	h, doer := newHandler(t, passingJobAnalyzer(), true)
	event := &slackevents.MessageEvent{Channel: "C123", TimeStamp: "1"}
	h.analyzeAndRespond(context.Background(), event, "https://prow.ci.openshift.org/view/gs/bucket/job/1", slog.Default())

	texts := doer.captured()
	if len(texts) != 1 || !strings.Contains(texts[0], "no failure analysis needed") {
		t.Errorf("Expected a job-passed skip notice, got %v", texts)
	}
	if !strings.Contains(texts[0], analyzer.Disclaimer) {
		t.Errorf("Expected the skip notice to include the AI disclaimer, got %q", texts[0])
	}
}

func TestAnalyzeAndRespond_PassingJobPostError(t *testing.T) {
	h, _ := newHandler(t, passingJobAnalyzer(), false)
	event := &slackevents.MessageEvent{Channel: "C123", TimeStamp: "1"}
	// Must not panic even though the skip-notice post fails.
	h.analyzeAndRespond(context.Background(), event, "https://prow.ci.openshift.org/view/gs/bucket/job/1", slog.Default())
}

func TestAnalyzeAndRespond_AnalysisFailed(t *testing.T) {
	h, doer := newHandler(t, failingJobAnalyzer(), true)
	event := &slackevents.MessageEvent{Channel: "C123", TimeStamp: "1"}
	h.analyzeAndRespond(context.Background(), event, "https://prow.ci.openshift.org/view/gs/bucket/job/1", slog.Default())

	texts := doer.captured()
	if len(texts) != 1 || !strings.Contains(texts[0], "Analysis failed") {
		t.Errorf("Expected an analysis-failed notice, got %v", texts)
	}
}

func TestAnalyzeAndRespond_AnalysisFailedPostError(t *testing.T) {
	h, _ := newHandler(t, failingJobAnalyzer(), false)
	event := &slackevents.MessageEvent{Channel: "C123", TimeStamp: "1"}
	// Must not panic even though both the analysis and the Slack post fail.
	h.analyzeAndRespond(context.Background(), event, "https://prow.ci.openshift.org/view/gs/bucket/job/1", slog.Default())
}

func TestAnalyzeAndRespond_Success(t *testing.T) {
	h, doer := newHandler(t, successAnalyzer(), true)
	event := &slackevents.MessageEvent{Channel: "C123", TimeStamp: "1"}
	h.analyzeAndRespond(context.Background(), event, "https://prow.ci.openshift.org/?pr=1", slog.Default())

	texts := doer.captured()
	if len(texts) != 1 || !strings.Contains(texts[0], "Prow Analyzer Analysis") {
		t.Errorf("Expected an analysis result to be posted, got %v", texts)
	}
}

func TestAnalyzeAndRespond_SuccessPostError(t *testing.T) {
	h, _ := newHandler(t, successAnalyzer(), false)
	event := &slackevents.MessageEvent{Channel: "C123", TimeStamp: "1"}
	// Must not panic even though delivering the analysis fails (delivery_failed).
	h.analyzeAndRespond(context.Background(), event, "https://prow.ci.openshift.org/?pr=1", slog.Default())
}

// Interface compliance check.
var _ PartialHandler = (*handler)(nil)
