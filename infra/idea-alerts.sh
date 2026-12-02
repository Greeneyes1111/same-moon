#!/usr/bin/env bash
# Emails Sherief whenever a grown-up sends a story idea.
#
# How: the web service already writes one log line, "story idea received", for
# each real idea (bots caught by the hidden field are not logged). A Cloud
# Monitoring log alert watches for that line and emails him a link to the
# studio's Story ideas page. No secrets, no mail provider, no code change, and
# the idea itself never leaves the private bucket: the email only says one has
# arrived. Several ideas within five minutes arrive as one email.
#
# Safe to run again: it updates the alert instead of making a second one.
# Run from Cloud Shell:  bash infra/idea-alerts.sh
set -euo pipefail
export CLOUDSDK_CORE_DISABLE_PROMPTS=1
cd "$(dirname "$0")/.."
REGION="${REGION:-europe-west1}"
ALERT_EMAIL="${ALERT_EMAIL:-elsayedspine@gmail.com}"
if [ -z "${PROJECT:-}" ]; then
  for p in $(gcloud projects list --format='value(projectId)'); do
    if gcloud run services describe web --region "$REGION" --project "$p" --format='value(metadata.name)' >/dev/null 2>&1 &&
       gcloud artifacts repositories describe samemoon --location "$REGION" --project "$p" >/dev/null 2>&1; then
      PROJECT="$p"; break
    fi
  done
fi
: "${PROJECT:?Could not find the Same Moon project; run again with PROJECT=its-id}"
echo "== Project $PROJECT"

gcloud services enable monitoring.googleapis.com --project "$PROJECT"
STUDIO_URL="$(gcloud run services describe studio --region "$REGION" --project "$PROJECT" --format='value(status.url)')"
: "${STUDIO_URL:?Could not find the studio service}"

export PROJECT ALERT_EMAIL STUDIO_URL
export TOKEN="$(gcloud auth print-access-token)"
python3 -I - <<'PY'
import json, os, sys, urllib.request, urllib.error

project, email, studio = os.environ["PROJECT"], os.environ["ALERT_EMAIL"], os.environ["STUDIO_URL"].rstrip("/")
base = f"https://monitoring.googleapis.com/v3/projects/{project}"
headers = {"Authorization": "Bearer " + os.environ["TOKEN"], "Content-Type": "application/json",
           "x-goog-user-project": project}

def call(method, url, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req) as r:
            return json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        sys.exit(f"FAILED: {method} {url.split('/v3/')[1]}: {e.code} {e.read().decode()[:600]}")

def list_all(url, key):
    out, token = [], ""
    while True:
        page = call("GET", url + (f"?pageToken={token}" if token else ""))
        out += page.get(key, [])
        token = page.get("nextPageToken", "")
        if not token:
            return out

# 1. The email address to notify.
channel = next((c["name"] for c in list_all(base + "/notificationChannels", "notificationChannels")
                if c.get("type") == "email" and c.get("labels", {}).get("email_address") == email), None)
if channel:
    print(f"== Email channel for {email} already exists")
else:
    channel = call("POST", base + "/notificationChannels", {
        "type": "email",
        "displayName": f"Same Moon story ideas ({email})",
        "labels": {"email_address": email},
    })["name"]
    print(f"== Created email channel for {email}")

# 2. The alert.
NAME = "Same Moon: new story idea"
policy = {
    "displayName": NAME,
    "documentation": {
        "subject": "Same Moon: a new story idea has arrived",
        "mimeType": "text/markdown",
        "content": (
            "A grown-up has sent a story idea through the Suggest a story page on samemoon.world.\n\n"
            f"Read it in the studio: {studio}/ideas\n\n"
            "Several ideas sent within five minutes arrive as one email."
        ),
    },
    "conditions": [{
        "displayName": "Story idea received",
        "conditionMatchedLog": {
            "filter": 'resource.type="cloud_run_revision" AND resource.labels.service_name="web" '
                      'AND (jsonPayload.message="story idea received" OR textPayload="story idea received")',
        },
    }],
    "combiner": "OR",
    "alertStrategy": {"notificationRateLimit": {"period": "300s"}, "autoClose": "1800s"},
    "notificationChannels": [channel],
    "enabled": True,
}
existing = next((p["name"] for p in list_all(base + "/alertPolicies", "alertPolicies")
                 if p.get("displayName") == NAME), None)
if existing:
    call("PATCH", f"https://monitoring.googleapis.com/v3/{existing}", policy)
    print("== Updated the story idea alert")
else:
    call("POST", base + "/alertPolicies", policy)
    print("== Created the story idea alert")
PY
echo "== Story ideas the web service received in the last 2 days (UTC times):"
gcloud logging read 'resource.type="cloud_run_revision" AND resource.labels.service_name="web" AND (jsonPayload.message="story idea received" OR textPayload="story idea received")' \
  --project "$PROJECT" --freshness=2d --limit=20 --format='value(timestamp)' | sed 's/^/   /' || true
echo "== DONE: each new story idea now emails $ALERT_EMAIL"
