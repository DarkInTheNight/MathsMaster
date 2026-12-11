#!/usr/bin/env python3
"""Stand-in for the `agy` binary speaking Antigravity CLI stream-json NDJSON.

Supports both one-shot and multi-turn warm `--input-format stream-json --output-format stream-json`
sessions, `--json-schema`, `--conversation`, and failure modes via FAKE_AGY_MODE:
  ok (default) | auth | limit | crash | hang | bad_cards
Each turn logs argv, pid, turn index, and prompt to FAKE_AGY_LOG (JSON lines) if set.
"""
import json
import os
import re
import sys
import time
import uuid


def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def main():
    argv = sys.argv[1:]
    mode = os.environ.get("FAKE_AGY_MODE", "ok")
    log = os.environ.get("FAKE_AGY_LOG")
    model = argv[argv.index("--model") + 1] if "--model" in argv else "gemini-4-neon-low"
    effort = argv[argv.index("--effort") + 1] if "--effort" in argv else ""
    conv_id = argv[argv.index("--conversation") + 1] if "--conversation" in argv else str(uuid.uuid4())
    has_schema = "--json-schema" in argv

    for suffix in ("none", "low", "medium", "high", "xhigh", "max"):
        if effort and model.lower().endswith(f"-{suffix}") and effort.lower() != suffix:
            emit({
                "event": "result",
                "result": {
                    "conversation_id": conv_id,
                    "status": "ERROR",
                    "response": "",
                    "error": f'invalid model selection (--model "{model}" --effort "{effort}"): --model {model} conflicts with --effort={effort}',
                    "duration_seconds": 0.01,
                    "num_turns": 0,
                },
            })
            return

    emit({
        "event": "init",
        "conversation_id": conv_id,
        "init": {"model": model, "cwd": os.getcwd(), "tools": ["view_file", "write_to_file"], "permission_mode": "always-proceed"},
    })

    if mode == "crash":
        sys.stderr.write("agy boom: unexpected failure\n")
        sys.exit(3)

    turn = 0
    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        turn += 1
        msg = json.loads(raw)
        content = (msg.get("message") or {}).get("content", "")
        if isinstance(content, list):
            prompt = "".join(b.get("text", "") for b in content if isinstance(b, dict))
        else:
            prompt = str(content)

        if log:
            with open(log, "a") as fh:
                fh.write(json.dumps({"pid": os.getpid(), "turn": turn, "argv": argv, "prompt": prompt, "cwd": os.getcwd(), "conv_id": conv_id}) + "\n")

        if mode == "hang":
            time.sleep(30)

        if mode == "auth":
            emit({"event": "result", "result": {"conversation_id": conv_id, "status": "ERROR", "response": "",
                  "error": "authentication required: run agy login", "duration_seconds": 0.01, "num_turns": turn}})
            return

        if mode == "limit":
            emit({"event": "result", "result": {"conversation_id": conv_id, "status": "ERROR", "response": "",
                  "error": "quota exhausted: 5-hour limit reached", "duration_seconds": 0.01, "num_turns": turn}})
            return

        emit({
            "event": "step_update",
            "step_update": {
                "conversation_id": conv_id, "step_index": turn * 3, "state": "ACTIVE",
                "step_type": "tool", "tool_name": "view_file",
                "tool_info": {"name": "view_file", "parameters": {"AbsolutePath": os.path.join(os.getcwd(), "course", "cards.json")}},
            },
        })

        structured = None
        if has_schema and "detect numbered questions" in prompt:
            structured = {
                "questions": [
                    {"number": 1, "label": "1.", "regions": [{"page": 0, "box": [198, 97, 286, 911]}]},
                    {"number": 2, "label": "2*", "regions": [
                        {"page": 0, "box": [800, 97, 940, 911]},
                        {"page": 1, "box": [80, 97, 220, 911]},
                    ]},
                ]
            }
            reply = json.dumps(structured)
        elif has_schema and "gather flashcards for topic" in prompt:
            structured = {
                "cardIds": ["c-1", "c-2", "hallucinated-id"],
                "summary": "Found 2 cards covering Markov hitting times.",
                "missingConcepts": ["Absorption probabilities"],
            }
            reply = json.dumps(structured)
        elif has_schema and "identify theory flashcards needed" in prompt:
            structured = {
                "cardIds": ["c-1"],
                "summary": "Key theory needed: rank-nullity theorem.",
                "missingConcepts": ["Change of basis"],
            }
            reply = json.dumps(structured)
        elif has_schema and "prepare hidden reference solutions" in prompt:
            structured = {
                "questions": [
                    {
                        "questionNumber": 1,
                        "solution": "Extend a basis of \\(\\ker T\\) to \\(V\\) and apply rank-nullity.",
                        "keyTheorems": ["Rank-nullity theorem", "Basis extension theorem"],
                        "hints": [
                            "Level 1: What relates \\(\\dim \\ker T\\) and \\(\\dim \\operatorname{im} T\\)?",
                            "Level 2: Start from a basis of the kernel and think about extending it.",
                            "Level 3: Show the images of the added vectors span \\(\\operatorname{im} T\\) independently.",
                        ],
                    }
                ]
            }
            reply = json.dumps(structured)
        elif has_schema and "give a Level " in prompt and "Socratic hint" in prompt:
            structured = {
                "hint": "Look at your choice of basis for \\(\\ker T\\): can you extend it to \\(V\\)?",
            }
            reply = json.dumps(structured)
        elif has_schema and "generate a blind targeted practice question" in prompt:
            structured = {
                "questionMarkdown": "Let \\(T: V \\to W\\) be a linear map between vector spaces. Suppose \\(T\\) is injective and \\(\\dim V = \\dim W\\). Must \\(T\\) be surjective? Prove or give a counterexample.",
                "targetWeaknessIds": ["w-1"],
                "hiddenTrapNote": "Student often assumes V and W are finite-dimensional without checking the hypothesis.",
                "hints": [
                    "Level 1: Does the question state that \\(V\\) is finite-dimensional?",
                    "Level 2: Consider the right-shift operator on an infinite-dimensional sequence space.",
                    "Level 3: Compare the finite-dimensional rank-nullity case with \\(\\ell^2\\) or \\(\\mathbb{R}[x]\\).",
                ],
            }
            reply = json.dumps(structured)
        elif has_schema and "evaluate a student's blind practice attempt" in prompt:
            structured = {
                "verdict": "correct",
                "feedbackMarkdown": "Clear and rigorous! You spotted the missing finite-dimensionality hypothesis and gave a clean counterexample using \\(p(x) \\mapsto x p(x)\\) on \\(\\mathbb{R}[x]\\).",
                "resolvedWeaknessIds": ["w-1"],
                "newWeaknesses": [],
            }
            reply = json.dumps(structured)
        elif has_schema and "generate_cards" in prompt:
            is_fix = "The server's checks found problems" in prompt
            front = "Definition of a $bad$ group" if mode == "bad_cards" and not is_fix else "Definition of a group"
            payload = {
                "cards": [{"front": front, "back": "A set \\(G\\) with a binary operation.", "label": "Definition",
                           "lecture": 1, "source": None, "tags": [], "status": "new"}],
                "report": {"summary": "1 card", "possibleErrors": [], "unclear": [], "notDone": []},
            }
            if mode == "text_json":
                # Simulate agy returning JSON only in result text (no structured_output).
                reply = "```json\n" + json.dumps(payload) + "\n```"
                structured = None
            else:
                structured = payload
                reply = json.dumps(structured)
        else:
            reply = f"Agy turn {turn} reply \\(x={turn}\\)."
            if "propose" in prompt:
                reply += '\n<!-- mm:proposals [{"cardId": "card-1", "back": "ORIGINAL BACK<br>Agy addition.", "summary": "adds clarity"}] -->'
            for part in (f"Agy turn {turn} ", f"reply \\(x={turn}\\)."):
                emit({
                    "event": "step_update",
                    "step_update": {"conversation_id": conv_id, "step_index": turn * 3 + 1, "state": "ACTIVE",
                                    "step_type": "agent_response", "text_delta": part},
                })

        res = {
            "conversation_id": conv_id, "status": "SUCCESS", "response": reply,
            "duration_seconds": 0.05, "num_turns": turn,
            "usage": {"input_tokens": 100, "output_tokens": 20, "thinking_tokens": 5, "cache_read_tokens": 80 if turn > 1 else 0},
        }
        if structured is not None:
            res["structured_output"] = structured
        emit({"event": "result", "result": res})


if __name__ == "__main__":
    main()
