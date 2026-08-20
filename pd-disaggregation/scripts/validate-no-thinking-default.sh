#!/usr/bin/env bash
set -euo pipefail

namespace=${DYNAMO_NAMESPACE:-ai-serving}
model=${DYNAMO_MODEL:-Qwen/Qwen3-14B-FP8}
template_path=/etc/dynamo/chat-template/qwen3-chat-template.jinja
configmap_name=qwen3-nothinking-chat-template

die() {
  echo "FAIL: $*" >&2
  exit 1
}

command -v jq >/dev/null 2>&1 || die "jq is required"

ready_pod() {
  local app_label=$1
  kubectl -n "$namespace" get pod -l "app=$app_label" -o json |
    jq -er '
      [.items[]
       | select(.status.phase == "Running")
       | select(any(.status.containerStatuses[]?; .ready == true))]
      | if length == 1 then .[0].metadata.name
        else error("expected exactly one Ready pod") end
    '
}

template=$(kubectl -n "$namespace" get configmap "$configmap_name" \
  -o jsonpath='{.data.qwen3-chat-template\.jinja}')
first_line=${template%%$'\n'*}
[[ "$first_line" == \
  '{%- set enable_thinking = enable_thinking | default(false) %}' ]] \
  || die "$configmap_name does not default enable_thinking to false"

check_template_mount() {
  local role=$1
  local pod=$2
  local pod_spec
  pod_spec=$(kubectl -n "$namespace" get pod "$pod" -o json)
  jq -e --arg path "$template_path" --arg configmap "$configmap_name" '
    any(.spec.volumes[]?;
      .name == "qwen3-chat-template" and .configMap.name == $configmap)
    and any(
      .spec.containers[] | select(.name == "main") | .volumeMounts[]?;
      . as $mount
      | $mount.name == "qwen3-chat-template"
        and ($path | startswith($mount.mountPath + "/"))
        and $mount.readOnly == true
    )
  ' >/dev/null <<<"$pod_spec" \
    || die "$role does not have the read-only template ConfigMap mount"
  kubectl -n "$namespace" exec "$pod" -- test -r "$template_path" \
    || die "$role cannot read $template_path"
}

frontend=$(ready_pod dynamo-qwen-frontend)
check_template_mount frontend "$frontend"

for role in prefill decode; do
  pod=$(ready_pod "dynamo-qwen-$role")
  check_template_mount "$role worker" "$pod"
  args=$(kubectl -n "$namespace" get pod "$pod" -o json |
    jq -r '.spec.containers[] | select(.name == "main") | .args[]?')
  grep -Fq -- "--custom-jinja-template $template_path" <<<"$args" \
    || die "$role worker does not use the no-thinking template"
done

kubectl -n "$namespace" exec -i "$frontend" -- python3 - "$model" <<'PY'
import json
import sys
import urllib.error
import urllib.request

model = sys.argv[1]
payload = {
    "model": model,
    "messages": [
        {
            "role": "user",
            "content": "Reply with exactly OK and no other text.",
        }
    ],
    "max_tokens": 16,
    "temperature": 0,
    "stream": False,
}
assert "chat_template_kwargs" not in payload
request = urllib.request.Request(
    "http://127.0.0.1:8000/v1/chat/completions",
    data=json.dumps(payload).encode(),
    headers={"Content-Type": "application/json"},
)
try:
    with urllib.request.urlopen(request, timeout=180) as response:
        body = json.load(response)
except urllib.error.HTTPError as exc:
    detail = exc.read().decode(errors="replace")
    raise SystemExit(f"FAIL: no-thinking request returned HTTP {exc.code}: {detail}")

try:
    message = body["choices"][0]["message"]
except (KeyError, IndexError, TypeError) as exc:
    raise SystemExit(f"FAIL: malformed chat completion: {body!r}") from exc

content = message.get("content") or ""
reasoning = message.get("reasoning_content") or message.get("reasoning") or ""
if reasoning.strip():
    raise SystemExit(f"FAIL: request without chat_template_kwargs returned reasoning: {reasoning!r}")
if "<think>" in content.lower() or "</think>" in content.lower():
    raise SystemExit(f"FAIL: response content contains think tags: {content!r}")
if not content.strip():
    raise SystemExit(f"FAIL: response content is empty: {body!r}")

print(f"response_content={content!r}")
print("PASS: omitted chat_template_kwargs defaults to no-thinking mode")
PY
