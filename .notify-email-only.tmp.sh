#!/bin/bash
# notify.sh - 슬랙 알림 + Brevo 이메일 캠페인 발송
set -eo pipefail

cd "$(dirname "$0")"

# cron 환경에서 PATH 보장
export PATH="/opt/homebrew/bin:$PATH"

TODAY=$(date +%Y-%m-%d)

# .env 로드
if [ ! -f ".env" ]; then
  echo "ERROR: .env not found"
  exit 1
fi
source .env
SLACK_WEBHOOK_URL=""

# 운영 알림 함수
# JSON 이스케이프 (2026-08-15 추가) — 이유는 generate.sh의 같은 함수 주석 참고.
json_escape() {
  printf '%s' "$1" | tr -d '\r' \
    | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
    | awk 'BEGIN{ORS=""} {print (NR>1 ? "\\n" : "") $0}'
}

ops_notify() {
  local emoji="$1" title="$2" msg="$3"
  [ -z "$OPS_SLACK_WEBHOOK" ] && return
  curl -s -X POST "$OPS_SLACK_WEBHOOK" \
    -H 'Content-Type: application/json' \
    -d "$(printf '{"text": "%s *[notify]* %s\\n%s"}' \
          "$(json_escape "$emoji")" "$(json_escape "$title")" "$(json_escape "$msg")")" \
    >/dev/null 2>&1 || {
      # 전송 실패를 로그에 남긴다 (2026-08-18 추가).
      # 예전에는 `|| true`로 삼켜서 흔적이 없었다. 2026-08-18에 DNS가 죽어
      # wrangler 배포가 실패했는데, 같은 이유로 이 웹훅도 못 나가 슬랙이 침묵했다.
      # 네트워크가 끊긴 걸 네트워크로 알릴 수는 없지만, 최소한 "알림도 못 갔다"는
      # 사실은 로컬 로그에 남아야 나중에 원인을 짚을 수 있다.
      echo "WARNING: ops_notify 전송 실패 (curl exit=$?) — title=${title}" >&2
    }
}

# 에러 트랩 - 실패 시 알림 후 종료
trap 'ops_notify "🔴" "FAILED (${TODAY})" "notify.sh에서 에러 발생. 로그를 확인하세요."; exit 1' ERR

# 이전 단계(publish) 성공 확인
if [ ! -f "logs/publish-${TODAY}.done" ]; then
  echo "publish not completed for ${TODAY}. Skipping."
  exit 1
fi

# 최신 브리핑 찾기
latest_file=$(ls -r src/content/ko/briefing-*.md 2>/dev/null | head -1)
if [ -z "$latest_file" ]; then
  echo "No briefing files found."
  exit 1
fi
latest_date=$(basename "$latest_file" | sed 's/briefing-//;s/\.md//')

if [ "$latest_date" != "$TODAY" ]; then
  echo "WARNING: latest briefing date (${latest_date}) differs from today (${TODAY})"
fi

echo "=== Sending notifications for ${latest_date} ==="

# 슬랙 알림 (구독자용)
if [ -n "$SLACK_WEBHOOK_URL" ]; then
  # 브리핑에서 주요 헤드라인 추출
  headlines=$(grep -E '^### ' "$latest_file" | sed 's/^### [0-9]*\. /- /;s/^### /- /' | head -6 || true)
  if [ -z "$headlines" ]; then
    headlines="- 새로운 브리핑이 발행되었습니다."
  fi

  # python3으로 JSON payload 전체 생성 (이스케이프 문제 방지)
  slack_payload=$(python3 -c "
import json, sys
headlines = sys.stdin.read().strip()
text = '*오늘의 주요 내용:*\n' + headlines
payload = {
    'blocks': [
        {'type': 'header', 'text': {'type': 'plain_text', 'text': 'Claude Code 데일리 브리핑 - $latest_date'}},
        {'type': 'section', 'text': {'type': 'mrkdwn', 'text': text}},
        {'type': 'actions', 'elements': [{'type': 'button', 'text': {'type': 'plain_text', 'text': '전체 브리핑 보기'}, 'url': 'https://claude-news.today/briefings/briefing-$latest_date/', 'style': 'primary'}]}
    ]
}
print(json.dumps(payload, ensure_ascii=False))
" <<< "$headlines")

  curl -s -X POST "$SLACK_WEBHOOK_URL" \
    -H 'Content-Type: application/json' \
    -d "$slack_payload"
  echo ""
  echo "Slack notification sent."
else
  echo "SLACK_WEBHOOK_URL not set. Skipping Slack."
fi

# Brevo 캠페인 발송
if [ -z "$BREVO_API_KEY" ]; then
  echo "Brevo API key not set. Skipping email campaign."
  # .done 마커만 정리 (로그는 보존)
  rm -f "logs/generate-${TODAY}.done" "logs/publish-${TODAY}.done"
  ops_notify "🟡" "부분 완료 (${latest_date})" "Slack 발송 완료, Brevo API 키 없어 이메일 스킵"
  exit 0
fi

BREVO_KEY="$BREVO_API_KEY"
SITE_URL="https://claude-news.today"

# MD 파일에서 카테고리(##) + 헤드라인(###) + 테이블 추출 → HTML 변환
html_escape() {
  echo "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'
}

extract_headlines_html() {
  local md_file="$1"
  local html=""
  local pending_category=""
  local category_items=""

  flush_category() {
    if [ -n "$pending_category" ] && [ -n "$category_items" ]; then
      html+="<p style=\"color:#7c3aed;font-weight:700;font-size:14px;margin:16px 0 6px;\">$pending_category</p>"
      html+="<ul style=\"margin:0 0 4px;padding-left:20px;\">$category_items</ul>"
    fi
    pending_category=""
    category_items=""
  }

  while IFS= read -r line; do
    if [[ "$line" =~ ^##\  ]] && [[ ! "$line" =~ ^###\  ]]; then
      flush_category
      pending_category=$(echo "$line" | sed 's/^## //')
    elif [[ "$line" =~ ^###\  ]]; then
      headline=$(echo "$line" | sed 's/^### //' | sed 's/^[0-9]*\. //')
      headline=$(html_escape "$headline")
      category_items+="<li style=\"color:#334155;font-size:13px;line-height:1.6;margin-bottom:2px;\">$headline</li>"
    elif [[ "$line" =~ ^-\ \*\* ]]; then
      headline=$(echo "$line" | sed 's/^- \*\*//' | sed 's/\*\*.*//')
      headline=$(html_escape "$headline")
      category_items+="<li style=\"color:#334155;font-size:13px;line-height:1.6;margin-bottom:2px;\">$headline</li>"
    elif [[ "$line" =~ ^\|\ \*\* ]]; then
      version=$(echo "$line" | sed 's/^| *\*\*//' | sed 's/\*\*.*//')
      changes=$(echo "$line" | awk -F'|' '{gsub(/^[ \t]+|[ \t]+$/, "", $4); print $4}')
      version=$(html_escape "$version")
      changes=$(html_escape "$changes")
      if [ -n "$version" ] && [ -n "$changes" ]; then
        category_items+="<li style=\"color:#334155;font-size:13px;line-height:1.6;margin-bottom:2px;\">${version} — ${changes}</li>"
      fi
    fi
  done < "$md_file"

  flush_category

  echo "$html"
}

send_campaign() {
  local lang="$1"
  local subject="$2"
  local heading="$3"
  local cta_text="$4"
  local url="$5"
  local md_file="$6"
  local list_id="$7"

  if [ ! -f "$md_file" ]; then
    echo "File not found: ${md_file}. Skipping ${lang} campaign."
    return 0
  fi

  # 구독자 0명이면 캠페인을 만들지 않는다 (2026-08-20 추가).
  # Brevo는 수신자가 없으면 생성을 거부한다("There are no contacts associated
  # with the given recipients info"). 예전에는 생성을 받아주고 조용히 suspended로
  # 돌렸기 때문에, ja는 몇 달간 '성공'으로 기록되면서 실제로는 한 통도 나가지
  # 않았다(list 5의 캠페인 이력 0건, 캠페인 361·364 status=suspended).
  # 구독자가 생기면 이 검사는 저절로 통과하므로 나중에 되돌릴 필요가 없다.
  # 조회가 실패하면 빈 값이 되어 그냥 진행한다 — 점검 실패로 발송을 막지 않는다.
  # HTTP 상태코드까지 봐야 한다: 존재하지 않는 리스트도 본문에는 count가 없어
  # 파싱하면 0이 되는데(실측: id 999 → HTTP 404 "List ID does not exist"),
  # 그걸 '구독자 0명'으로 오인하면 리스트 ID를 잘못 적었을 때 37명짜리 ko 캠페인이
  # 조용히 건너뛰어진다. 지금 고치는 것과 똑같은 종류의 거짓 성공이 된다.
  # 200 + count=0 일 때만 건너뛰고, 그 밖의 응답은 진행시켜 생성 단계가 판단하게 한다.
  local subs_body subs_code subs
  subs_body=$(curl -s -m 20 -w '\n%{http_code}' \
    "https://api.brevo.com/v3/contacts/lists/${list_id}/contacts?limit=1" \
    -H "api-key: ${BREVO_KEY}" 2>/dev/null || echo "")
  subs_code=$(printf '%s' "$subs_body" | tail -1)
  subs=$(printf '%s' "$subs_body" | sed '$d' \
    | python3 -c "import sys,json; print(json.load(sys.stdin).get('count',''))" 2>/dev/null || echo "")
  if [ "$subs_code" = "200" ] && [ "$subs" = "0" ]; then
    echo "${lang} 리스트(id=${list_id})에 구독자가 없어 캠페인을 건너뜁니다."
    return 0
  fi
  if [ "$subs_code" != "200" ]; then
    echo "WARNING: ${lang} 리스트(id=${list_id}) 조회 실패(HTTP ${subs_code:-?}) — 그대로 진행합니다."
  fi

  local headlines_html
  headlines_html=$(extract_headlines_html "$md_file")

  local html="<div style=\"font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;max-width:560px;margin:0 auto;padding:32px 20px;background:#ffffff;\">
<h1 style=\"color:#1e293b;font-size:22px;margin-bottom:4px;\">${heading}</h1>
<p style=\"color:#64748b;font-size:14px;margin-bottom:20px;\">${latest_date}</p>
<div style=\"background:#f8fafc;border-radius:10px;padding:16px 20px;margin-bottom:24px;\">
${headlines_html}
</div>
<a href=\"${url}\" style=\"display:inline-block;background:#7c3aed;color:#ffffff;padding:12px 28px;border-radius:8px;text-decoration:none;font-weight:600;font-size:15px;\">${cta_text}</a>
<p style=\"color:#94a3b8;font-size:12px;margin-top:32px;\">Claude News &mdash; <a href=\"${SITE_URL}\" style=\"color:#94a3b8;\">${SITE_URL}</a></p>
</div>"

  echo "Creating ${lang} campaign..."

  local json_html
  json_html=$(python3 -c "import sys,json; print(json.dumps(sys.stdin.read()))" <<< "$html")

  local create_res
  create_res=$(curl -s -X POST "https://api.brevo.com/v3/emailCampaigns" \
    -H "api-key: ${BREVO_KEY}" \
    -H 'Content-Type: application/json' \
    -d "{
      \"name\": \"Briefing ${latest_date} (${lang})\",
      \"subject\": \"${subject}\",
      \"sender\": {\"name\": \"${BREVO_SENDER_NAME}\", \"email\": \"${BREVO_SENDER_EMAIL}\"},
      \"htmlContent\": ${json_html},
      \"recipients\": {\"listIds\": [${list_id}]}
    }")

  local campaign_id
  campaign_id=$(echo "$create_res" | python3 -c "import sys,json; print(json.load(sys.stdin).get('id',''))" 2>/dev/null || echo "")

  if [ -z "$campaign_id" ]; then
    echo "Failed to create ${lang} campaign: ${create_res}"
    return 1
  fi

  echo "Sending ${lang} campaign (${campaign_id})..."

  local send_res
  send_res=$(curl -s -o /dev/null -w "%{http_code}" -X POST "https://api.brevo.com/v3/emailCampaigns/${campaign_id}/sendNow" \
    -H "api-key: ${BREVO_KEY}")

  if [ "$send_res" != "204" ]; then
    echo "Failed to send ${lang} campaign (HTTP ${send_res})"
    return 1
  fi

  # 204를 받았다고 실제로 나간 것은 아니다 (2026-08-20 추가).
  # Brevo는 sendNow에 204를 주고도 수신자가 없으면 캠페인을 suspended로 돌린다.
  # 그 상태를 확인하지 않아 ja가 몇 달간 거짓 성공으로 기록됐다 —— 알림 체계에서
  # 가장 위험한 종류의 버그다. 실패는 언젠가 드러나지만 거짓 성공은 안 드러난다.
  # 상태 전이에 잠깐 걸리므로 조금 기다렸다 확인하고, 명시적으로 suspended일 때만
  # 실패로 본다(조회 실패나 과도기 상태를 실패로 오판하지 않기 위해).
  sleep 3
  local cstatus
  cstatus=$(curl -s -m 20 "https://api.brevo.com/v3/emailCampaigns/${campaign_id}" \
    -H "api-key: ${BREVO_KEY}" \
    | python3 -c "import sys,json; print(json.load(sys.stdin).get('status',''))" 2>/dev/null || echo "")
  if [ "$cstatus" = "suspended" ]; then
    echo "Failed: ${lang} campaign ${campaign_id} suspended — 수신자가 없어 실제 발송되지 않았습니다."
    return 1
  fi

  echo "${lang} campaign sent successfully (status=${cstatus:-unknown})."
}

# 캠페인 발송 — 개별 실패 시 알림 후 계속 진행
campaign_failed=0

if ! send_campaign "ko" \
  "Claude Code 데일리 브리핑 - ${latest_date}" \
  "Claude Code 데일리 브리핑" \
  "브리핑 읽기" \
  "${SITE_URL}/briefings/briefing-${latest_date}/" \
  "src/content/ko/briefing-${latest_date}.md" \
  "$BREVO_LIST_KO"; then
  ops_notify "🟡" "KO 캠페인 실패 (${latest_date})" "한국어 이메일 발송 실패"
  campaign_failed=1
fi

if ! send_campaign "en" \
  "Claude Code Daily Briefing - ${latest_date}" \
  "Claude Code Daily Briefing" \
  "Read Briefing" \
  "${SITE_URL}/en/briefings/briefing-${latest_date}/" \
  "src/content/en/briefing-${latest_date}.md" \
  "$BREVO_LIST_EN"; then
  ops_notify "🟡" "EN 캠페인 실패 (${latest_date})" "영어 이메일 발송 실패"
  campaign_failed=1
fi

if ! send_campaign "ja" \
  "Claude Code デイリーブリーフィング - ${latest_date}" \
  "Claude Code デイリーブリーフィング" \
  "ブリーフィングを読む" \
  "${SITE_URL}/ja/briefings/briefing-${latest_date}/" \
  "src/content/ja/briefing-${latest_date}.md" \
  "$BREVO_LIST_JA"; then
  ops_notify "🟡" "JA 캠페인 실패 (${latest_date})" "일본어 이메일 발송 실패"
  campaign_failed=1
fi

echo ""
echo "=== All notifications sent ==="

# .done 마커만 정리 (로그는 보존)
rm -f "logs/generate-${TODAY}.done" "logs/publish-${TODAY}.done"

# 로그 정리는 여기서 하지 않는다 (2026-08-15에 watchdog.sh로 이관).
# 이 지점은 평일 + publish 성공일 때만 도달한다. 실패가 이어져 로그가 가장 많이
# 쌓이는 상황에서 정작 정리가 멈추는 구조였다. 감시자(~/.claude-news-ops/watchdog.sh)는
# 요일·성공 여부와 무관하게 매일 11:00에 돌므로 그쪽이 맞다.

# 최종 알림
if [ "$campaign_failed" -eq 0 ]; then
  ops_notify "🟢" "전체 완료 (${latest_date})" "Slack + 이메일(한/영/일) 발송 완료"
else
  ops_notify "🟡" "부분 완료 (${latest_date})" "일부 이메일 캠페인 실패. 로그를 확인하세요."
fi
