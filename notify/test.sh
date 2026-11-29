#!/bin/zsh
# Send a test alert (the latest camera AI picture) to the iPhone, the way CameraBar does: the picture itself in
# the Telegram bot chat (telegram_token + telegram_chat in notify.json).
# No Python: curl, sips and plutil only.
#   notify/test.sh        now
#   notify/test.sh 30     in 30 seconds (time to lock the iPhone and check the lock-screen alert)
set -eu
cd "${0:A:h}"
cfg=notify.json
get() { plutil -extract "$1" raw -o - "$cfg" 2>/dev/null || true; }
tg_token=$(get telegram_token); tg_chat=$(get telegram_chat)
[[ -n "$tg_token" && -n "$tg_chat" ]] || { echo "notify/notify.json: no Telegram bot set up (run notify/telegram-setup.sh)"; exit 1; }
pic=$(find ../events \( -name '*_ai.jpg' -o -name '*_ai.png' \) -print0 | xargs -0 ls -t 2>/dev/null | head -1)
[[ -n "$pic" ]] || { echo "no AI picture in ../events yet"; exit 1; }
if [[ -n "${1:-}" ]]; then echo "sending in $1 s - lock your iPhone now"; sleep "$1"; fi
tmp=$(mktemp -d); trap 'rm -rf "${tmp:?}"' EXIT
sips -s format jpeg -s formatOptions 85 --resampleWidth 1000 "$pic" --out "$tmp/test.jpg" >/dev/null
now=$(date +%H:%M:%S)

# the URL holds the bot token: curl -sS never prints it
if curl -fsS -o /dev/null --form-string "chat_id=$tg_chat" --form-string "parse_mode=HTML" \
        --form-string "caption=<b>Motion: Test</b>
Test alert at $now" -F "photo=@$tmp/test.jpg;type=image/jpeg" \
        "https://api.telegram.org/bot$tg_token/sendPhoto"; then
    echo "Telegram: test alert sent ($now)"
else
    echo "Telegram: failed"; exit 1
fi
echo "picture: $(basename "$pic")"
