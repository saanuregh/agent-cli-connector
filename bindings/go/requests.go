package agent

import (
	"context"
	"fmt"
)

// Handlers answer requests with callbacks. A request with a handler still
// appears in Session.Events, Turn.Events, and Subscribe listeners;
// Session.Handled reports it, so the reader does not answer it again. Each
// call runs on its own goroutine; its context ends when the client closes.
// A handler that panics fails closed: a permission is denied, user input
// and an elicitation are cancelled, and a native request gets error code
// -32603 with the panic text. Claude dialogs are native requests with
// method "request_user_dialog".
type Handlers struct {
	Permission  func(ctx context.Context, req *PermissionRequest) PermissionResponse
	UserInput   func(ctx context.Context, req *UserInputRequest) UserInputResponse
	Elicitation func(ctx context.Context, req *ElicitationRequest) ElicitationResponse
	Native      func(ctx context.Context, req *NativeRequest) NativeResponse
}

// startHandler starts the handler for a request event, if the session has
// one. It never blocks.
func (s *Session) startHandler(ev Event) {
	h := s.opts.handlers
	switch p := ev.Payload.(type) {
	case PermissionRequest:
		if h.Permission != nil {
			go s.runHandler(p.ID, func(ctx context.Context) ResponsePayload { return h.Permission(ctx, &p) },
				func(failure any) ResponsePayload {
					return PermissionResponse{Decision: PermissionDecisionDeny, Message: fmt.Sprint(failure)}
				})
		}
	case UserInputRequest:
		if h.UserInput != nil {
			go s.runHandler(p.ID, func(ctx context.Context) ResponsePayload { return h.UserInput(ctx, &p) },
				func(any) ResponsePayload { return UserInputResponse{Cancelled: true} })
		}
	case ElicitationRequest:
		if h.Elicitation != nil {
			go s.runHandler(p.ID, func(ctx context.Context) ResponsePayload { return h.Elicitation(ctx, &p) },
				func(any) ResponsePayload { return ElicitationResponse{Action: ElicitationResponseActionCancel} })
		}
	case NativeRequest:
		if h.Native != nil {
			go s.runHandler(p.ID, func(ctx context.Context) ResponsePayload { return h.Native(ctx, &p) },
				func(failure any) ResponsePayload {
					return NativeResponse{Error: &NativeResponseError{Code: -32603, Message: fmt.Sprint(failure)}}
				})
		}
	}
}

// runHandler answers a request with a handler; a panic answers with
// fallback(panic value).
func (s *Session) runHandler(requestID string, run func(context.Context) ResponsePayload, fallback func(failure any) ResponsePayload) {
	var resp ResponsePayload
	func() {
		defer func() {
			if failure := recover(); failure != nil {
				resp = fallback(failure)
			}
		}()
		resp = run(s.client.ctx)
	}()
	_ = s.Respond(s.client.ctx, requestID, resp)
}

// Handled reports whether ev is a request that one of the session's
// Handlers answers, so a reader of the event stream must not answer it.
func (s *Session) Handled(ev Event) bool {
	h := s.opts.handlers
	switch ev.Payload.(type) {
	case PermissionRequest:
		return h.Permission != nil
	case UserInputRequest:
		return h.UserInput != nil
	case ElicitationRequest:
		return h.Elicitation != nil
	case NativeRequest:
		return h.Native != nil
	}
	return false
}

// Respond answers request requestID with the response of its kind: a
// PermissionResponse, UserInputResponse, ElicitationResponse, or
// NativeResponse. The requests' own helpers, such as
// PermissionRequest.Allow, call it.
func (s *Session) Respond(ctx context.Context, requestID string, resp ResponsePayload) error {
	if resp == nil {
		return &Error{ErrorInfo: ErrorInfo{Kind: ErrorKindInvalidAnswer, Message: "no response"}, Method: MethodSessionRespond}
	}
	p := RespondParams{Session: s.handle, RequestID: requestID, Response: Response{Payload: resp}}
	return s.client.call(ctx, MethodSessionRespond, p, nil)
}

// Respond answers the request on session s.
func (r *PermissionRequest) Respond(ctx context.Context, s *Session, resp PermissionResponse) error {
	return s.Respond(ctx, r.ID, resp)
}

// Allow allows the call once.
func (r *PermissionRequest) Allow(ctx context.Context, s *Session) error {
	return r.Respond(ctx, s, PermissionResponse{Decision: PermissionDecisionAllow})
}

// Deny refuses the call; message tells the model why.
func (r *PermissionRequest) Deny(ctx context.Context, s *Session, message string) error {
	return r.Respond(ctx, s, PermissionResponse{Decision: PermissionDecisionDeny, Message: message})
}

// Cancel refuses the call and stops the turn.
func (r *PermissionRequest) Cancel(ctx context.Context, s *Session) error {
	return r.Respond(ctx, s, PermissionResponse{Decision: PermissionDecisionCancel})
}

// Respond answers the request on session s.
func (r *UserInputRequest) Respond(ctx context.Context, s *Session, resp UserInputResponse) error {
	return s.Respond(ctx, r.ID, resp)
}

// Answer answers the questions: answers maps question IDs to the chosen
// option labels or free text.
func (r *UserInputRequest) Answer(ctx context.Context, s *Session, answers map[string][]string) error {
	return r.Respond(ctx, s, UserInputResponse{Answers: answers})
}

// Cancel answers none of the questions.
func (r *UserInputRequest) Cancel(ctx context.Context, s *Session) error {
	return r.Respond(ctx, s, UserInputResponse{Cancelled: true})
}

// Respond answers the request on session s.
func (r *ElicitationRequest) Respond(ctx context.Context, s *Session, resp ElicitationResponse) error {
	return s.Respond(ctx, r.ID, resp)
}

// Accept accepts with form content (any JSON value; nil for none).
func (r *ElicitationRequest) Accept(ctx context.Context, s *Session, content any) error {
	contentJSON, err := marshalRaw(content)
	if err != nil {
		return err
	}
	return r.Respond(ctx, s, ElicitationResponse{Action: ElicitationResponseActionAccept, Content: contentJSON})
}

// Decline declines the request.
func (r *ElicitationRequest) Decline(ctx context.Context, s *Session) error {
	return r.Respond(ctx, s, ElicitationResponse{Action: ElicitationResponseActionDecline})
}

// Cancel dismisses the request without a choice.
func (r *ElicitationRequest) Cancel(ctx context.Context, s *Session) error {
	return r.Respond(ctx, s, ElicitationResponse{Action: ElicitationResponseActionCancel})
}

// Respond answers the request on session s.
func (r *NativeRequest) Respond(ctx context.Context, s *Session, resp NativeResponse) error {
	return s.Respond(ctx, r.ID, resp)
}

// Reply answers the request with result (any JSON value; nil for none).
func (r *NativeRequest) Reply(ctx context.Context, s *Session, result any) error {
	resultJSON, err := marshalRaw(result)
	if err != nil {
		return err
	}
	return r.Respond(ctx, s, NativeResponse{Result: resultJSON})
}

// Fail answers the request with a JSON-RPC error.
func (r *NativeRequest) Fail(ctx context.Context, s *Session, code int64, message string) error {
	return r.Respond(ctx, s, NativeResponse{Error: &NativeResponseError{Code: code, Message: message}})
}

// Cancel answers the request with error -32603 "cancelled"; Claude dialogs
// read it as cancelled.
func (r *NativeRequest) Cancel(ctx context.Context, s *Session) error {
	return r.Fail(ctx, s, -32603, "cancelled")
}
