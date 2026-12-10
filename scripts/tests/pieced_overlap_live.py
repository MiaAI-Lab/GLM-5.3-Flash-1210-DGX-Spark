#!/usr/bin/env python3
"""Live regression for TP=2 pieced-overlap tool calls (upstream issue #3)."""
import argparse
import json
import urllib.error
import urllib.request

TOOL = {
    "type": "function",
    "function": {
        "name": "multiply",
        "description": "Multiply two integers",
        "parameters": {
            "type": "object",
            "properties": {"a": {"type": "integer"}, "b": {"type": "integer"}},
            "required": ["a", "b"],
        },
    },
}


def call(base, payload):
    request = urllib.request.Request(
        base.rstrip("/") + "/chat/completions",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(request, timeout=120) as response:
            return json.loads(response.read())
    except urllib.error.HTTPError as error:
        raise AssertionError(f"HTTP {error.code}: {error.read().decode()}") from error


def check_call(base, model, forced):
    payload = {
        "model": model,
        "messages": [{
            "role": "user",
            "content": "Use the multiply tool to compute 17*19. You must call the tool." if forced
            else "What is 17*19? Use multiply if useful.",
        }],
        "tools": [TOOL],
        "tool_choice": {"type": "function", "function": {"name": "multiply"}} if forced else "auto",
        "temperature": 0,
        "max_tokens": 128,
        "chat_template_kwargs": {"enable_thinking": False},
    }
    response = call(base, payload)
    choice = response["choices"][0]
    message = choice["message"]
    calls = message.get("tool_calls") or []
    assert len(calls) == 1, f"expected one tool call, got {message!r}"
    assert calls[0]["function"]["name"] == "multiply", calls
    arguments = json.loads(calls[0]["function"]["arguments"])
    assert arguments in ({"a": 17, "b": 19}, {"a": 19, "b": 17}), arguments
    assert choice.get("finish_reason") == "tool_calls", choice
    print(f"PASS: {'forced' if forced else 'automatic'} multiply(17,19) tool call")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base-url", default="http://127.0.0.1:8888/v1")
    parser.add_argument("--model", required=True)
    args = parser.parse_args()
    check_call(args.base_url, args.model, True)
    check_call(args.base_url, args.model, False)
    print("PASS: TP=2 pieced-overlap tool-call regression")


if __name__ == "__main__":
    main()
