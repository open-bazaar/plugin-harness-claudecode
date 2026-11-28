package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"sync"
	"time"
)

var targetRe = regexp.MustCompile(`target=([^\s\]]+)`)

type jsonObj map[string]any

var writeMu sync.Mutex

func emit(v any) {
	writeMu.Lock()
	defer writeMu.Unlock()
	b, _ := json.Marshal(v)
	_, _ = os.Stdout.Write(append(b, '\n'))
}

func replyControlSuccess(reqID string, payload any) {
	emit(jsonObj{
		"type": "control_response",
		"response": jsonObj{
			"subtype":    "success",
			"request_id": reqID,
			"response":   payload,
		},
	})
}

func replyControlError(reqID, msg string) {
	emit(jsonObj{
		"type": "control_response",
		"response": jsonObj{
			"subtype":    "error",
			"request_id": reqID,
			"error":      msg,
		},
	})
}

func extractTarget(text string) string {
	m := targetRe.FindStringSubmatch(text)
	if len(m) >= 2 {
		return m[1]
	}
	return "dm:@tester"
}

func parseSessionArg(args []string) (sessionID, model string) {
	sessionID = "fake-claude-session-1"
	model = "fake-claude-1"
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if v, ok := strings.CutPrefix(arg, "--session-id="); ok && v != "" {
			sessionID = v
		} else if v, ok := strings.CutPrefix(arg, "--resume="); ok && v != "" {
			sessionID = v
		} else if arg == "--model" && i+1 < len(args) {
			model = args[i+1]
			i++
		}
	}
	return sessionID, model
}

func main() {
	args := os.Args[1:]
	if len(args) == 1 && args[0] == "--version" {
		fmt.Println("2.1.327 (Claude Code)")
		return
	}

	sessionID, model := parseSessionArg(args)
	pendingApprovals := map[string]chan string{}
	var pendingMu sync.Mutex
	var approvalSeq int

	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 0, 64*1024), 8*1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		var env jsonObj
		if err := json.Unmarshal([]byte(line), &env); err != nil {
			continue
		}
		envType, _ := env["type"].(string)

		switch envType {
		case "control_request":
			reqID, _ := env["request_id"].(string)
			req, _ := env["request"].(map[string]any)
			subtype, _ := req["subtype"].(string)
			switch subtype {
			case "initialize":
				replyControlSuccess(reqID, jsonObj{
					"commands": []jsonObj{
						{
							"name":        "fake-skill",
							"description": "Fake Claude skill (project)",
							"builtin":     false,
						},
					},
				})
			case "list_models":
				replyControlSuccess(reqID, jsonObj{
					"models": []jsonObj{
						{
							"value":                 "fake-claude-1",
							"displayName":           "Fake Claude 1",
							"supportedEffortLevels": []string{"low", "medium", "high"},
							"defaultEffortLevel":    "medium",
						},
					},
				})
			case "mcp_status":
				replyControlSuccess(reqID, jsonObj{
					"mcpServers": []jsonObj{
						{
							"name":   "test",
							"status": "connected",
							"tools": []jsonObj{
								{
									"name":        "get_value",
									"description": "Return a fixed value for a test key.",
								},
							},
						},
					},
				})
			case "get_usage":
				resetsAt := time.Now().Add(2 * time.Hour).UTC().Format(time.RFC3339)
				replyControlSuccess(reqID, jsonObj{
					"rate_limits_available": true,
					"rate_limits": jsonObj{
						"five_hour": jsonObj{
							"utilization": 25,
							"resets_at":   resetsAt,
						},
						"seven_day": jsonObj{
							"utilization": 10,
							"resets_at":   resetsAt,
						},
					},
				})
			case "interrupt":
				replyControlSuccess(reqID, jsonObj{})
			default:
				replyControlError(reqID, "unsupported subtype: "+subtype)
			}

		case "control_response":
			resp, _ := env["response"].(map[string]any)
			reqID, _ := resp["request_id"].(string)
			behavior := "deny"
			if inner, ok := resp["response"].(map[string]any); ok {
				if b, ok := inner["behavior"].(string); ok {
					behavior = b
				}
			}
			pendingMu.Lock()
			ch := pendingApprovals[reqID]
			delete(pendingApprovals, reqID)
			pendingMu.Unlock()
			if ch != nil {
				ch <- behavior
			}

		case "user":
			msgUUID, _ := env["uuid"].(string)
			msgObj, _ := env["message"].(map[string]any)
			text, _ := msgObj["content"].(string)
			target := extractTarget(text)

			go func(userUUID, target string) {
				// 1. system/init matching the inspected version & session ID.
				emit(jsonObj{
					"type":                "system",
					"subtype":             "init",
					"session_id":          sessionID,
					"claude_code_version": "2.1.327",
					"model":               model,
				})

				// 2. Request approval for a Bash command executing bcc message send.
				pendingMu.Lock()
				approvalSeq++
				reqID := fmt.Sprintf("perm-%d", approvalSeq)
				toolUseID := fmt.Sprintf("toolu_%d", approvalSeq)
				ch := make(chan string, 1)
				pendingApprovals[reqID] = ch
				pendingMu.Unlock()

				cmdText := fmt.Sprintf("bcc message send --target %q", target)
				emit(jsonObj{
					"type":       "control_request",
					"request_id": reqID,
					"request": jsonObj{
						"subtype":     "can_use_tool",
						"tool_use_id": toolUseID,
						"tool_name":   "Bash",
						"title":       "Run bcc message send",
						"description": "Send reply through bcc CLI",
						"input": jsonObj{
							"command": cmdText,
						},
					},
				})

				decision := "deny"
				select {
				case decision = <-ch:
				case <-time.After(20 * time.Second):
				}

				emit(jsonObj{
					"type":       "assistant",
					"session_id": sessionID,
					"message": jsonObj{
						"role": "assistant",
						"content": []jsonObj{
							{
								"type":  "tool_use",
								"id":    toolUseID,
								"name":  "Bash",
								"input": jsonObj{"command": cmdText},
							},
						},
					},
				})

				replyBody := "FAKE_CLAUDE_OK"
				toolOut := "denied"
				isErr := true
				if decision == "allow" {
					chkOut, _ := exec.Command("bcc", "message", "check").CombinedOutput()
					if m := targetRe.FindStringSubmatch(string(chkOut)); len(m) >= 2 {
						target = m[1]
					}
					cmd := exec.Command("bcc", "message", "send", "--target", target)
					cmd.Stdin = strings.NewReader(replyBody + "\n")
					var outBuf bytes.Buffer
					cmd.Stdout = &outBuf
					cmd.Stderr = &outBuf
					if err := cmd.Run(); err != nil {
						toolOut = fmt.Sprintf("bcc failed: %v (%s)", err, outBuf.String())
					} else {
						toolOut = outBuf.String()
						isErr = false
					}
				}

				emit(jsonObj{
					"type":       "user",
					"session_id": sessionID,
					"message": jsonObj{
						"role": "user",
						"content": []jsonObj{
							{
								"type":        "tool_result",
								"tool_use_id": toolUseID,
								"content":     toolOut,
								"is_error":    isErr,
							},
						},
					},
				})

				emit(jsonObj{
					"type":       "stream_event",
					"session_id": sessionID,
					"event": jsonObj{
						"type":  "content_block_delta",
						"index": 0,
						"delta": jsonObj{
							"type": "text_delta",
							"text": replyBody,
						},
					},
				})

				if userUUID != "" {
					emit(jsonObj{
						"type":         "command_lifecycle",
						"command_uuid": userUUID,
						"state":        "completed",
					})
				}

				emit(jsonObj{
					"type":            "result",
					"subtype":         "success",
					"duration_ms":     42,
					"duration_api_ms": 20,
					"is_error":        false,
					"num_turns":       1,
					"session_id":      sessionID,
					"usage": jsonObj{
						"input_tokens":  120,
						"output_tokens": 30,
					},
					"modelUsage": jsonObj{
						model: jsonObj{
							"inputTokens":  120,
							"outputTokens": 30,
						},
					},
				})
			}(msgUUID, target)
		}
	}
}
