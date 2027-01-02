#!/bin/sh
# Shows or sets the status of issues on GitHub. It needs `gh`, and the right to sort issues here.
#   scripts/issue-status.sh 12 13               shows it
#   scripts/issue-status.sh "in progress" 12 13 sets it: backlog, todo, in progress or in review
set -eu
cd "$(dirname "$0")/.."

usage() {
    sed -n '2,4s/^# \{0,1\}//p' "$0" >&2
    exit 2
}
[ $# -gt 0 ] || usage
name=
case $1 in
*[!0-9]*) name=$1; shift ;;
esac
[ $# -gt 0 ] || usage
for number; do
    case $number in
    '' | *[!0-9]*) usage ;;
    esac
done

repository=$(gh repo view --json owner,name --jq '.owner.login + " " + .name')
owner=${repository% *}
repo=${repository#* }

id=
if [ -n "$name" ]; then
    # shellcheck disable=SC2016
    statuses=$(gh api graphql -F owner="$owner" -F repo="$repo" -f query='
        query($owner: String!, $repo: String!) {
            repository(owner: $owner, name: $repo) { planningStatuses(first: 50) { nodes { id name category { state } } } }
        }' --jq '.data.repository.planningStatuses.nodes[] | [.id, .category.state, (.name | ascii_downcase)] | @tsv')
    wanted=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')
    found=$(printf '%s\n' "$statuses" | awk -F '\t' -v name="$wanted" '$3 == name')
    [ -n "$found" ] || { echo "error: there is no status \"$name\"" >&2; exit 1; }
    id=$(printf '%s' "$found" | cut -f 1)
    if [ "$(printf '%s' "$found" | cut -f 2)" != OPEN ]; then
        # Merging the pull request does it, with "Closes #12" in its text.
        echo "error: \"$name\" closes an issue, which this doesn't do" >&2
        exit 1
    fi
fi

for number; do
    # shellcheck disable=SC2016
    issue=$(gh api graphql -F owner="$owner" -F repo="$repo" -F number="$number" -f query='
        query($owner: String!, $repo: String!, $number: Int!) {
            repository(owner: $owner, name: $repo) { issue(number: $number) { id state status { name } } }
        }' --jq '.data.repository.issue | [.id, .state, (.status.name // "no status")] | @tsv')
    status=$(printf '%s' "$issue" | cut -f 3)
    if [ -n "$id" ]; then
        # A closed issue stays closed.
        [ "$(printf '%s' "$issue" | cut -f 2)" = OPEN ] || { echo "$number is closed already ($status)"; continue; }
        # shellcheck disable=SC2016
        status=$(gh api graphql -F issue="$(printf '%s' "$issue" | cut -f 1)" -F status="$id" -f query='
            mutation($issue: ID!, $status: ID!) {
                setIssueStatus(input: {issueId: $issue, statusId: $status}) { issue { status { name } } }
            }' --jq .data.setIssueStatus.issue.status.name)
    fi
    echo "$number $status"
done
