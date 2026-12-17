package tgapprove

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/mhmdxsadk/latch/api"
)

// This file is a small stand-in for Latch's admin socket. It keeps requests in
// memory and speaks the API documented in package api, so the tests need no
// running Latch. It copies only what the tests rely on: requests wait for the
// owner unless they are marked auto, an approval runs the change, and the
// answers use the documented status codes.

// action describes one change the fake agent asks for.
type action struct {
	kind    string
	name    string
	auto    bool // runs at once, like a restart within its rate limit
	details []string
	undo    time.Duration // set: Latch files it itself and runs it at the deadline
	runs    *atomic.Int32
}

// submittable is what the tests hand to submit.
type submittable interface{ asAction() (action, []api.Param) }

var pullParams = []api.Param{{Name: "pull", Value: "false"}}

func (a action) asAction() (action, []api.Param) { return a, pullParams }

// undoAction is an action with a deadline (set undo).
type undoAction struct{ action }

// fileAction is an action with its own parameters.
type fileAction struct {
	action
	params []api.Param
}

func (f fileAction) asAction() (action, []api.Param) { return f.action, f.params }

type fakeLatch struct {
	mu   sync.Mutex
	reqs []api.Request
	acts []action
	wg   sync.WaitGroup
}

func newFakeLatch() *fakeLatch { return &fakeLatch{} }

// Submit files a request the way Latch does for an agent's call.
func (f *fakeLatch) Submit(_ context.Context, by api.Requester, s submittable) (api.Request, error) {
	a, params := s.asAction()
	f.mu.Lock()
	defer f.mu.Unlock()
	now := time.Now()
	r := api.Request{
		ID: int64(len(f.reqs) + 1), Action: a.kind,
		Resource: api.Resource{Type: "container", Name: a.name},
		Params:   params, Details: a.details, NeedsApproval: !a.auto,
		Status: api.StatusPending, RequestedBy: by, CreatedAt: now, ExpiresAt: now.Add(time.Hour),
	}
	if a.undo > 0 {
		r.RunsOnTimeout, r.ExpiresAt = true, now.Add(a.undo)
	}
	f.reqs, f.acts = append(f.reqs, r), append(f.acts, a)
	if a.auto {
		f.startLocked(len(f.reqs) - 1)
	}
	return f.reqs[len(f.reqs)-1], nil
}

// startLocked runs request i in the background.
func (f *fakeLatch) startLocked(i int) {
	f.reqs[i].Status, f.reqs[i].StartedAt = api.StatusRunning, time.Now()
	f.wg.Add(1)
	go func() {
		defer f.wg.Done()
		if runs := f.acts[i].runs; runs != nil {
			runs.Add(1)
		}
		f.mu.Lock()
		defer f.mu.Unlock()
		f.reqs[i].Status, f.reqs[i].FinishedAt = api.StatusDone, time.Now()
		f.reqs[i].Result = &api.Result{Summary: "stopped", Details: []string{"state exited"}}
	}()
}

// Wait waits for the changes that are running.
func (f *fakeLatch) Wait() { f.wg.Wait() }

func (f *fakeLatch) Get(id int64) (api.Request, bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if id < 1 || id > int64(len(f.reqs)) {
		return api.Request{}, false
	}
	return f.reqs[id-1], true
}

// List returns the requests, or only those waiting for the owner.
func (f *fakeLatch) List(pending bool, _ int) []api.Request {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []api.Request
	for _, r := range f.reqs {
		if !pending || r.Status == api.StatusPending {
			out = append(out, r)
		}
	}
	return out
}

type fakeError struct {
	code int
	msg  string
}

func (e fakeError) Error() string { return e.msg }

func (f *fakeLatch) decide(id int64, via string, approve bool) (api.Request, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if id < 1 || id > int64(len(f.reqs)) {
		return api.Request{}, fakeError{http.StatusNotFound, "not found or expired"}
	}
	i := id - 1
	if f.reqs[i].Status != api.StatusPending {
		return api.Request{}, fakeError{http.StatusConflict, "not pending"}
	}
	uid := uint32(0)
	f.reqs[i].DecidedBy, f.reqs[i].DecidedVia, f.reqs[i].DecidedAt = &uid, via, time.Now()
	if approve {
		f.startLocked(int(i))
	} else {
		f.reqs[i].Status = api.StatusDenied
	}
	return f.reqs[i], nil
}

// Deny denies a pending request the way the owner's command line does.
func (f *fakeLatch) Deny(_ context.Context, id int64, via string) (api.Request, error) {
	return f.decide(id, via, false)
}

// Handler serves the admin API.
func (f *fakeLatch) Handler() http.Handler {
	mux := http.NewServeMux()
	reply := func(w http.ResponseWriter, code int, v any) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(code)
		_ = json.NewEncoder(w).Encode(v)
	}
	fail := func(w http.ResponseWriter, err error) {
		var fe fakeError
		errors.As(err, &fe)
		reply(w, fe.code, api.Error{Error: fe.msg})
	}
	mux.HandleFunc("GET /v1/requests", func(w http.ResponseWriter, r *http.Request) {
		reply(w, http.StatusOK, api.List{Requests: f.List(r.URL.Query().Get("status") == "pending", 50)})
	})
	mux.HandleFunc("GET /v1/requests/{id}", func(w http.ResponseWriter, r *http.Request) {
		id, _ := strconv.ParseInt(r.PathValue("id"), 10, 64)
		got, ok := f.Get(id)
		if !ok {
			fail(w, fakeError{http.StatusNotFound, "not found or expired"})
			return
		}
		reply(w, http.StatusOK, got)
	})
	for _, verb := range []string{"approve", "deny"} {
		mux.HandleFunc("POST /v1/requests/{id}/"+verb, func(w http.ResponseWriter, r *http.Request) {
			id, _ := strconv.ParseInt(r.PathValue("id"), 10, 64)
			via := r.URL.Query().Get("via")
			if via == "" {
				via = api.ViaCLI
			}
			got, err := f.decide(id, via, verb == "approve")
			if err != nil {
				fail(w, err)
				return
			}
			reply(w, http.StatusOK, got)
		})
	}
	return mux
}
