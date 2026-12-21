package agent_test

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"time"
)

// fakeAgentVariable makes the test binary a fake ACP agent ("1") or the
// long-lived grandchild one starts ("sleep"), instead of running the tests.
const fakeAgentVariable = "AGENT_FAKE_ACP"

// echoSchema is the input schema of the host tool echo, which the fake
// agent calls.
const echoSchema = `{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}`

// runFakeAgent plays a minimal ACP agent of protocol version 1 on standard
// input and output, and returns the exit code. It advertises stdio and HTTP
// MCP servers and keeps the `host` server of session/new. A prompt's first
// word picks the turn:
//
//   - tool: runs MCP initialize, tools/list, and tools/call (echo with
//     {"text":"hi"}) through the host server, then asks permission for the
//     call (title "host: echo", kind other) and answers with the tool's text,
//     or "denied".
//   - endrelay: closes the stdio relay's standard input and answers
//     "relay exited with code <n>" once it exits, or an error after 10 s.
//   - grandchild: starts a long-lived process and answers its process ID.
//
// Other prompts end at once. A failure becomes the turn's message.
func runFakeAgent() int {
	if os.Getenv(fakeAgentVariable) == "sleep" {
		time.Sleep(5 * time.Minute)
		return 0
	}
	a := &fakeAgent{in: bufio.NewScanner(os.Stdin), out: bufio.NewWriter(os.Stdout)}
	a.in.Buffer(nil, 16<<20)
	defer a.closeServer()
	for a.in.Scan() {
		var msg rpcMessage
		if err := json.Unmarshal(a.in.Bytes(), &msg); err != nil {
			fmt.Fprintln(os.Stderr, "fake agent:", err)
			return 1
		}
		if msg.Method == "" || msg.ID == nil {
			continue
		}
		if err := a.answer(msg); err != nil {
			fmt.Fprintln(os.Stderr, "fake agent:", err)
			return 1
		}
	}
	return 0
}

type rpcMessage struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	} `json:"error,omitempty"`
}

type nameValue struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

// mcpServerEntry is an ACP version 1 `mcpServers` entry: stdio without a
// type, or http.
type mcpServerEntry struct {
	Type    string      `json:"type"`
	Name    string      `json:"name"`
	Command string      `json:"command"`
	Args    []string    `json:"args"`
	Env     []nameValue `json:"env"`
	URL     string      `json:"url"`
	Headers []nameValue `json:"headers"`
}

type fakeAgent struct {
	in        *bufio.Scanner
	out       *bufio.Writer
	sessionID string
	server    mcpServer
	relay     *exec.Cmd
	nextMCPID int
}

// mcpServer sends MCP messages to the host server: a request (with id)
// returns the answer's result, a notification returns nil.
type mcpServer interface {
	send(msg map[string]any) (json.RawMessage, error)
}

func (a *fakeAgent) write(msg any) error {
	line, err := json.Marshal(msg)
	if err != nil {
		return err
	}
	a.out.Write(line)
	a.out.WriteByte('\n')
	return a.out.Flush()
}

func (a *fakeAgent) reply(id json.RawMessage, result any) error {
	return a.write(map[string]any{"jsonrpc": "2.0", "id": id, "result": result})
}

func (a *fakeAgent) answer(msg rpcMessage) error {
	switch msg.Method {
	case "initialize":
		return a.reply(msg.ID, map[string]any{
			"protocolVersion":   1,
			"agentInfo":         map[string]any{"name": "fake-go", "version": "1.0"},
			"agentCapabilities": map[string]any{"mcpCapabilities": map[string]any{"http": true}},
			"authMethods":       []any{},
		})
	case "session/new":
		var params struct {
			McpServers []mcpServerEntry `json:"mcpServers"`
		}
		if err := json.Unmarshal(msg.Params, &params); err != nil {
			return err
		}
		for _, entry := range params.McpServers {
			if entry.Name == "host" {
				if err := a.connect(entry); err != nil {
					return err
				}
			}
		}
		a.sessionID = "s1"
		return a.reply(msg.ID, map[string]any{"sessionId": a.sessionID})
	case "session/prompt":
		var params struct {
			Prompt []struct {
				Text string `json:"text"`
			} `json:"prompt"`
		}
		if err := json.Unmarshal(msg.Params, &params); err != nil {
			return err
		}
		var text string
		if len(params.Prompt) > 0 {
			text, _, _ = strings.Cut(params.Prompt[0].Text, " ")
		}
		var answer string
		var err error
		switch text {
		case "tool":
			answer, err = a.callHostTool()
		case "endrelay":
			answer, err = a.endRelay()
		case "grandchild":
			answer, err = startGrandchild()
		}
		if err != nil {
			answer = "fake agent: " + err.Error()
		}
		if answer != "" {
			if err := a.update(map[string]any{"sessionUpdate": "agent_message_chunk", "content": map[string]any{"type": "text", "text": answer}}); err != nil {
				return err
			}
		}
		return a.reply(msg.ID, map[string]any{"stopReason": "end_turn"})
	default:
		return a.write(map[string]any{"jsonrpc": "2.0", "id": msg.ID, "error": map[string]any{"code": -32601, "message": "Method not found"}})
	}
}

func (a *fakeAgent) update(u map[string]any) error {
	return a.write(map[string]any{"jsonrpc": "2.0", "method": "session/update", "params": map[string]any{"sessionId": a.sessionID, "update": u}})
}

// connect starts a stdio server's command with its env, or keeps an HTTP
// server's URL and headers.
func (a *fakeAgent) connect(entry mcpServerEntry) error {
	if entry.Type == "http" {
		a.server = &httpServer{url: entry.URL, headers: entry.Headers}
		return nil
	}
	cmd := exec.Command(entry.Command, entry.Args...)
	cmd.Env = os.Environ()
	for _, e := range entry.Env {
		cmd.Env = append(cmd.Env, e.Name+"="+e.Value)
	}
	cmd.Stderr = os.Stderr
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("start the relay %s: %w", entry.Command, err)
	}
	a.relay = cmd
	out := bufio.NewScanner(stdout)
	out.Buffer(nil, 16<<20)
	a.server = &stdioServer{in: stdin, out: out}
	return nil
}

func (a *fakeAgent) closeServer() {
	if s, ok := a.server.(*stdioServer); ok {
		s.in.Close()
		a.relay.Wait()
	}
}

func (a *fakeAgent) mcp(method string, params any) (json.RawMessage, error) {
	a.nextMCPID++
	msg := map[string]any{"jsonrpc": "2.0", "id": a.nextMCPID, "method": method}
	if params != nil {
		msg["params"] = params
	}
	return a.server.send(msg)
}

// callHostTool calls echo through the host server, then asks permission
// for it, and returns the tool's text.
func (a *fakeAgent) callHostTool() (string, error) {
	if a.server == nil {
		return "", errors.New("no host MCP server")
	}
	if _, err := a.mcp("initialize", map[string]any{
		"protocolVersion": "2025-06-18",
		"capabilities":    map[string]any{},
		"clientInfo":      map[string]any{"name": "fake-go", "version": "1"},
	}); err != nil {
		return "", fmt.Errorf("MCP initialize: %w", err)
	}
	if _, err := a.server.send(map[string]any{"jsonrpc": "2.0", "method": "notifications/initialized"}); err != nil {
		return "", fmt.Errorf("MCP notifications/initialized: %w", err)
	}
	list, err := a.mcp("tools/list", nil)
	if err != nil {
		return "", fmt.Errorf("MCP tools/list: %w", err)
	}
	var tools struct {
		Tools []struct {
			Name string `json:"name"`
		} `json:"tools"`
	}
	if err := json.Unmarshal(list, &tools); err != nil || len(tools.Tools) != 1 || tools.Tools[0].Name != "echo" {
		return "", fmt.Errorf("MCP tools/list: %s", list)
	}
	input := map[string]any{"text": "hi"}
	called, err := a.mcp("tools/call", map[string]any{"name": "echo", "arguments": input})
	if err != nil {
		return "", fmt.Errorf("MCP tools/call: %w", err)
	}
	var result struct {
		Content []struct {
			Text string `json:"text"`
		} `json:"content"`
	}
	if err := json.Unmarshal(called, &result); err != nil || len(result.Content) != 1 {
		return "", fmt.Errorf("MCP tools/call: %s", called)
	}

	// The form "host: echo" (plan decision 35) names the host tool.
	if err := a.write(map[string]any{"jsonrpc": "2.0", "id": "p1", "method": "session/request_permission", "params": map[string]any{
		"sessionId": a.sessionID,
		"toolCall":  map[string]any{"toolCallId": "c1", "title": "host: echo", "kind": "other", "rawInput": input},
		"options": []any{
			map[string]any{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
			map[string]any{"optionId": "reject", "name": "Reject", "kind": "reject_once"},
		},
	}}); err != nil {
		return "", err
	}
	for a.in.Scan() {
		var msg rpcMessage
		if err := json.Unmarshal(a.in.Bytes(), &msg); err != nil {
			return "", err
		}
		if msg.Method != "" || string(msg.ID) != `"p1"` {
			continue
		}
		var answer struct {
			Outcome struct {
				OptionID string `json:"optionId"`
			} `json:"outcome"`
		}
		if err := json.Unmarshal(msg.Result, &answer); err != nil {
			return "", fmt.Errorf("permission answer %s: %w", a.in.Bytes(), err)
		}
		if answer.Outcome.OptionID != "allow" {
			return "denied", nil
		}
		return result.Content[0].Text, nil
	}
	return "", errors.New("standard input ended before the permission answer")
}

// endRelay closes the relay's standard input and waits for it to exit.
func (a *fakeAgent) endRelay() (string, error) {
	s, ok := a.server.(*stdioServer)
	if !ok {
		return "", errors.New("no stdio relay")
	}
	a.server = nil
	s.in.Close()
	exited := make(chan error, 1)
	go func() { exited <- a.relay.Wait() }()
	select {
	case err := <-exited:
		var exit *exec.ExitError
		if err != nil && !errors.As(err, &exit) {
			return "", err
		}
		return fmt.Sprintf("relay exited with code %d", a.relay.ProcessState.ExitCode()), nil
	case <-time.After(10 * time.Second):
		return "", errors.New("the relay is still running 10 s after its standard input closed")
	}
}

// startGrandchild starts the test binary as a sleeping process and returns
// its process ID; the agent does not wait for it.
func startGrandchild() (string, error) {
	self, err := os.Executable()
	if err != nil {
		return "", err
	}
	cmd := exec.Command(self)
	cmd.Env = append(os.Environ(), fakeAgentVariable+"=sleep")
	if err := cmd.Start(); err != nil {
		return "", err
	}
	return fmt.Sprint(cmd.Process.Pid), nil
}

type stdioServer struct {
	in  io.WriteCloser
	out *bufio.Scanner
}

func (s *stdioServer) send(msg map[string]any) (json.RawMessage, error) {
	line, err := json.Marshal(msg)
	if err != nil {
		return nil, err
	}
	if _, err := s.in.Write(append(line, '\n')); err != nil {
		return nil, err
	}
	if _, ok := msg["id"]; !ok {
		return nil, nil
	}
	if !s.out.Scan() {
		return nil, fmt.Errorf("the relay closed its output: %v", s.out.Err())
	}
	return rpcResult(s.out.Bytes())
}

type httpServer struct {
	url     string
	headers []nameValue
}

func (s *httpServer) send(msg map[string]any) (json.RawMessage, error) {
	body, err := json.Marshal(msg)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequest(http.MethodPost, s.url, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json, text/event-stream")
	for _, h := range s.headers {
		req.Header.Set(h.Name, h.Value)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	answer, err := io.ReadAll(res.Body)
	if err != nil {
		return nil, err
	}
	if _, ok := msg["id"]; !ok {
		if res.StatusCode != http.StatusAccepted {
			return nil, fmt.Errorf("notification: HTTP %s", res.Status)
		}
		return nil, nil
	}
	if res.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %s: %s", res.Status, answer)
	}
	return rpcResult(answer)
}

func rpcResult(line []byte) (json.RawMessage, error) {
	var msg rpcMessage
	if err := json.Unmarshal(line, &msg); err != nil {
		return nil, fmt.Errorf("%w: %s", err, line)
	}
	if msg.Error != nil {
		return nil, fmt.Errorf("MCP error %d: %s", msg.Error.Code, msg.Error.Message)
	}
	return msg.Result, nil
}
