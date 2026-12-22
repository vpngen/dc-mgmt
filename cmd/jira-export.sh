#!/bin/sh
# jira-export.sh -- open Jira issues (To Do + In Progress) to a CSV file. Run on the laptop, not on a server.
#
#   sh cmd/jira-export.sh                                  my issues (assignee = me), asks for the API token
#   JQL='project = VG AND statusCategory in ("To Do", "In Progress")' sh cmd/jira-export.sh
# Token: https://id.atlassian.com/manage-profile/security/api-tokens (or export JIRA_TOKEN beforehand).
# Output: $OUT (jira-open-YYYYMMDD.csv in the current directory), UTF-8 with BOM so Excel shows Cyrillic.
# Network: HTTPS to $SITE only, one request per 100 issues, 1 s apart, at most MAX_PAGES requests.
set -u
SITE=${SITE:-https://vpngen.atlassian.net}
JIRA_EMAIL=${JIRA_EMAIL:-asanov.yusup@gmail.com}
JQL=${JQL:-'assignee = currentUser() AND statusCategory in ("To Do", "In Progress") ORDER BY status, updated DESC'}
OUT=${OUT:-jira-open-$(date +%Y%m%d).csv}
MAX_PAGES=${MAX_PAGES:-20}
command -v jq >/dev/null 2>&1 || { echo "[-] jq is needed (brew install jq)" >&2; exit 1; }
if [ -z "${JIRA_TOKEN:-}" ]; then
	printf 'Jira API token for %s: ' "${JIRA_EMAIL}" >&2; stty -echo; read -r JIRA_TOKEN; stty echo; echo >&2
fi
W=$(mktemp -d); trap 'rm -rf "${W}"' EXIT

tok=""; p=0
while [ "${p}" -lt "${MAX_PAGES}" ]; do
	p=$((p + 1))
	jq -nc --arg jql "${JQL}" --arg t "${tok}" '{jql: $jql, maxResults: 100,
		fields: ["summary", "status", "assignee", "reporter", "priority", "issuetype", "project", "created", "updated", "duedate"]}
		+ (if $t == "" then {} else {nextPageToken: $t} end)' > "${W}/req.json"
	# credentials go through stdin, never on the command line
	printf 'user = "%s:%s"\n' "${JIRA_EMAIL}" "${JIRA_TOKEN}" | curl -sS -f -m 60 -K - -X POST \
		-H 'Content-Type: application/json' -H 'Accept: application/json' \
		--data @"${W}/req.json" "${SITE}/rest/api/3/search/jql" > "${W}/p${p}.json" \
		|| { echo "[-] Jira API failed on page ${p} (wrong email/token, or JQL error)" >&2; exit 1; }
	tok=$(jq -r '.nextPageToken // ""' "${W}/p${p}.json")
	[ -n "${tok}" ] || break
	sleep 1
done
[ -z "${tok}" ] || echo "[!] stopped after ${MAX_PAGES} pages, more issues exist (raise MAX_PAGES)" >&2

{
	printf '\357\273\277'
	echo 'key,project,type,status,status_category,priority,assignee,reporter,summary,created,updated,due,url'
	cat "${W}"/p*.json | jq -r --arg site "${SITE}" '.issues[] | [.key, .fields.project.key, .fields.issuetype.name,
		.fields.status.name, .fields.status.statusCategory.name, (.fields.priority.name // ""),
		(.fields.assignee.displayName // ""), (.fields.reporter.displayName // ""), .fields.summary,
		(.fields.created // "" | .[0:16]), (.fields.updated // "" | .[0:16]), (.fields.duedate // ""),
		($site + "/browse/" + .key)] | @csv'
} > "${OUT}"
echo "[i] $(($(wc -l < "${OUT}") - 1)) issues -> ${OUT}"
awk -F'","' 'NR > 1 {n[$4]++} END {for (s in n) printf "    %-25s %d\n", s, n[s]}' "${OUT}" | sort
