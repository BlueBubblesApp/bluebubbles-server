#!/usr/bin/env python3
"""Check and record Contributor License Agreement signatures via the GitHub API.

    python3 Tools/ci/cla.py              # run inside GitHub Actions (reads GITHUB_EVENT_PATH)
    python3 Tools/ci/cla.py --self-test  # verify logic against an in-memory fake GitHub API

Replaces the archived Node 20 `contributor-assistant/github-action` with a standard-library
script audited in this repository. Needs no third-party actions and no `actions: write`
permission: status is reported through a GitHub commit status (`CLA`), which both
`pull_request_target` and `issue_comment` can update directly on the pull request's head SHA.
"""

import argparse
import base64
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

SIGN_PHRASE = "I have read the CLA Document and I hereby sign the CLA"
CLA_BRANCH = "cla-signatures"
CLA_PATH = "signatures/v1/cla.json"
CLA_DOC_URL = "https://github.com/BlueBubblesApp/bluebubbles-server/blob/master/CLA.md"
STATUS_CONTEXT = "CLA"
COMMENT_MARKER = "<!-- bluebubbles-cla -->"

# Maintainers, trusted automation and accounts covered by a signed CLA-ENTITY.md.
# Explicit names only (no wildcard `*[bot]`): keep this to accounts whose rights are settled.
ALLOWLIST = frozenset({
    "zlshames",
    "dependabot[bot]",
    "github-actions[bot]",
})
ALLOWLIST_LOWER = frozenset(name.lower() for name in ALLOWLIST)


class GitHubError(Exception):
    def __init__(self, status, message):
        super().__init__(f"GitHub API HTTP {status}: {message}")
        self.status = status


class GitHubClient:
    """Minimal GitHub REST client over urllib, using only the standard library."""

    def __init__(self, token, api_url="https://api.github.com"):
        self.token = token
        self.api_url = api_url.rstrip("/")

    def request(self, method, path, body=None, allow_statuses=()):
        url = f"{self.api_url}{path}"
        headers = {
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {self.token}",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "bluebubbles-cla-check",
        }
        data = None
        if body is not None:
            data = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=30) as response:
                raw = response.read().decode("utf-8")
                return response.status, (json.loads(raw) if raw else None)
        except urllib.error.HTTPError as error:
            raw = error.read().decode("utf-8", errors="replace")
            if error.code in allow_statuses:
                return error.code, (json.loads(raw) if raw else None)
            raise GitHubError(error.code, raw) from None

    def paginate(self, path):
        items = []
        page = 1
        separator = "&" if "?" in path else "?"
        while True:
            _, chunk = self.request("GET", f"{path}{separator}per_page=100&page={page}")
            if not chunk:
                break
            items.extend(chunk)
            if len(chunk) < 100:
                break
            page += 1
        return items


def matches_sign_phrase(body):
    """True only when an unquoted line equals SIGN_PHRASE exactly."""
    if not isinstance(body, str):
        return False
    for line in body.splitlines():
        if line.strip() == SIGN_PHRASE:
            return True
    return False


def collect_contributors(pr, commits):
    """Return (contributors_by_lower_login, unlinked_short_shas) for a pull request."""
    contributors = {}

    def record(user):
        if not isinstance(user, dict):
            return
        login = user.get("login")
        if not login or login.lower() in ALLOWLIST_LOWER:
            return
        contributors.setdefault(login.lower(), {"login": login, "id": user.get("id")})

    record(pr.get("user"))
    unlinked = []
    for commit in commits:
        author = commit.get("author")
        if isinstance(author, dict) and author.get("login"):
            record(author)
        else:
            sha = str(commit.get("sha", ""))[:7]
            if sha:
                unlinked.append(sha)
    return contributors, unlinked


def is_signed(contributor, signed_records):
    user_id = contributor.get("id")
    login_lower = contributor["login"].lower()
    for entry in signed_records:
        if user_id is not None and entry.get("id") == user_id:
            return True
        name = entry.get("name")
        if isinstance(name, str) and name.lower() == login_lower:
            return True
    return False


def load_signatures(client, repo):
    """Return (data_dict, blob_sha_or_none) from CLA_PATH on CLA_BRANCH."""
    encoded_path = urllib.parse.quote(CLA_PATH)
    encoded_branch = urllib.parse.quote(CLA_BRANCH)
    status, payload = client.request(
        "GET",
        f"/repos/{repo}/contents/{encoded_path}?ref={encoded_branch}",
        allow_statuses=(404,),
    )
    if status == 404 or not isinstance(payload, dict):
        return {"signedContributors": []}, None
    raw = base64.b64decode(payload["content"]).decode("utf-8")
    parsed = json.loads(raw)
    if not isinstance(parsed, dict) or not isinstance(parsed.get("signedContributors"), list):
        raise ValueError(f"{CLA_PATH} on {CLA_BRANCH} is not a valid signatures document")
    return parsed, payload["sha"]


def save_signatures(client, repo, data, existing_sha, signer_login):
    """Persist signatures to CLA_BRANCH, creating an orphan branch on the first signature."""
    rendered = json.dumps(data, indent=2) + "\n"
    message = f"chore(cla): record signature for @{signer_login}"
    encoded_path = urllib.parse.quote(CLA_PATH)

    if existing_sha is not None:
        client.request(
            "PUT",
            f"/repos/{repo}/contents/{encoded_path}",
            body={
                "message": message,
                "content": base64.b64encode(rendered.encode("utf-8")).decode("ascii"),
                "sha": existing_sha,
                "branch": CLA_BRANCH,
            },
        )
        return

    encoded_branch = urllib.parse.quote(CLA_BRANCH)
    ref_status, _ = client.request(
        "GET",
        f"/repos/{repo}/git/ref/heads/{encoded_branch}",
        allow_statuses=(404,),
    )
    if ref_status == 200:
        client.request(
            "PUT",
            f"/repos/{repo}/contents/{encoded_path}",
            body={
                "message": message,
                "content": base64.b64encode(rendered.encode("utf-8")).decode("ascii"),
                "branch": CLA_BRANCH,
            },
        )
        return

    # First signature ever: create a true orphan branch carrying only CLA_PATH.
    _, blob = client.request(
        "POST",
        f"/repos/{repo}/git/blobs",
        body={"content": rendered, "encoding": "utf-8"},
    )
    _, tree = client.request(
        "POST",
        f"/repos/{repo}/git/trees",
        body={
            "tree": [{
                "path": CLA_PATH,
                "mode": "100644",
                "type": "blob",
                "sha": blob["sha"],
            }]
        },
    )
    _, commit = client.request(
        "POST",
        f"/repos/{repo}/git/commits",
        body={"message": message, "tree": tree["sha"], "parents": []},
    )
    client.request(
        "POST",
        f"/repos/{repo}/git/refs",
        body={"ref": f"refs/heads/{CLA_BRANCH}", "sha": commit["sha"]},
    )


def find_bot_comment(client, repo, pr_number):
    comments = client.paginate(f"/repos/{repo}/issues/{pr_number}/comments")
    for comment in comments:
        if COMMENT_MARKER in str(comment.get("body", "")):
            return comment["id"]
    return None


def upsert_comment(client, repo, pr_number, body, only_update=False):
    existing_id = find_bot_comment(client, repo, pr_number)
    full_body = f"{COMMENT_MARKER}\n{body}"
    if existing_id is not None:
        client.request(
            "PATCH",
            f"/repos/{repo}/issues/comments/{existing_id}",
            body={"body": full_body},
        )
    elif not only_update:
        client.request(
            "POST",
            f"/repos/{repo}/issues/{pr_number}/comments",
            body={"body": full_body},
        )


def set_commit_status(client, repo, sha, state, description):
    client.request(
        "POST",
        f"/repos/{repo}/statuses/{sha}",
        body={
            "state": state,
            "context": STATUS_CONTEXT,
            "description": description[:140],
            "target_url": CLA_DOC_URL,
        },
    )


def format_unsigned_comment(unsigned_logins, unlinked_shas):
    parts = [
        "Thanks for the pull request! Because it touches the Swift server, we need a "
        f"signed [Contributor License Agreement]({CLA_DOC_URL}) before it can be merged.",
    ]
    if unsigned_logins:
        mentions = ", ".join(f"@{login}" for login in unsigned_logins)
        parts.append(
            f"Waiting for signature from: {mentions}\n\n"
            "Please read the CLA and, if you agree, reply to this pull request with a line "
            f"containing exactly:\n\n> {SIGN_PHRASE}"
        )
    if unlinked_shas:
        shas = ", ".join(f"`{sha}`" for sha in unlinked_shas)
        parts.append(
            f"Commits not linked to a GitHub account: {shas}. "
            "Link the commit email address to your GitHub account (or re-author the commit "
            "with one that is) so your signature can be matched."
        )
    return "\n\n".join(parts)


def handle_event(client, repo, event_name, event):
    """Run the CLA check/recording flow. Returns process exit code (0 or 1)."""
    if event_name == "pull_request_target":
        pr = event.get("pull_request") or {}
        if pr.get("state") != "open":
            print("PR is not open; skipping CLA check.")
            return 0
        pr_number = pr["number"]
        head_sha = pr["head"]["sha"]
        commits = client.paginate(f"/repos/{repo}/pulls/{pr_number}/commits")
        contributors, unlinked = collect_contributors(pr, commits)
        signatures, _ = load_signatures(client, repo)
    elif event_name == "issue_comment":
        issue = event.get("issue") or {}
        comment = event.get("comment") or {}
        if issue.get("pull_request") is None or issue.get("state") != "open":
            print("Comment is not on an open pull request; skipping.")
            return 0
        commenter = comment.get("user") or {}
        if commenter.get("type") != "User" or not matches_sign_phrase(comment.get("body", "")):
            print("Comment is not a valid user signature; skipping.")
            return 0
        pr_number = issue["number"]
        _, pr = client.request("GET", f"/repos/{repo}/pulls/{pr_number}")
        if pr.get("state") != "open":
            print("PR is not open; skipping.")
            return 0
        head_sha = pr["head"]["sha"]
        commits = client.paginate(f"/repos/{repo}/pulls/{pr_number}/commits")
        contributors, unlinked = collect_contributors(pr, commits)
        signatures, existing_sha = load_signatures(client, repo)

        login = commenter.get("login", "")
        contributor = contributors.get(login.lower())
        if contributor is None:
            print(f"@{login} is not an unsigned contributor on PR #{pr_number}; ignoring comment.")
            return 0
        if not is_signed(contributor, signatures["signedContributors"]):
            signatures["signedContributors"].append({
                "name": contributor["login"],
                "id": contributor["id"],
                "comment_id": comment.get("id"),
                "created_at": comment.get("created_at"),
                "repoId": (event.get("repository") or {}).get("id"),
                "pullRequestNo": pr_number,
            })
            save_signatures(client, repo, signatures, existing_sha, contributor["login"])
            print(f"Recorded CLA signature for @{contributor['login']}.")
    else:
        print(f"Unsupported event `{event_name}`; skipping.")
        return 0

    unsigned = sorted(
        entry["login"]
        for entry in contributors.values()
        if not is_signed(entry, signatures["signedContributors"])
    )

    if not unsigned and not unlinked:
        upsert_comment(
            client,
            repo,
            pr_number,
            "All contributors have signed the CLA. Thanks!",
            only_update=True,
        )
        set_commit_status(
            client,
            repo,
            head_sha,
            "success",
            "All contributors have signed the CLA",
        )
        print(f"PR #{pr_number}: all contributors signed.")
        return 0

    upsert_comment(client, repo, pr_number, format_unsigned_comment(unsigned, unlinked))
    if unsigned:
        desc = f"Waiting for CLA signature from {', '.join('@' + u for u in unsigned)}"
    else:
        desc = "Commits must be linked to a GitHub account to verify the CLA"
    set_commit_status(client, repo, head_sha, "failure", desc)
    print(f"PR #{pr_number}: {desc}")
    return 1 if event_name == "pull_request_target" else 0


# --------------------------------------------------------------------------- self-test

class FakeGitHub:
    """In-memory stub of the GitHub endpoints `cla.py` calls."""

    def __init__(self, pr, commits):
        self.pr = pr
        self.commits = commits
        self.comments = []
        self.statuses = []
        self.branch_exists = False
        self.file_content = None
        self.file_sha = None
        self.save_calls = 0

    def paginate(self, path):
        if path.endswith("/commits"):
            return list(self.commits)
        if path.endswith("/comments"):
            return list(self.comments)
        raise AssertionError(f"unexpected paginate: {path}")

    def request(self, method, path, body=None, allow_statuses=()):
        if method == "GET" and path.startswith("/repos/") and "/pulls/" in path:
            return 200, self.pr
        if method == "GET" and "/contents/" in path:
            if self.file_content is None:
                return 404, {"message": "Not Found"}
            encoded = base64.b64encode(self.file_content.encode("utf-8")).decode("ascii")
            return 200, {"content": encoded, "sha": self.file_sha}
        if method == "GET" and "/git/ref/heads/" in path:
            return (200, {"ref": f"refs/heads/{CLA_BRANCH}"}) if self.branch_exists else (404, {})
        if method == "POST" and path.endswith("/git/blobs"):
            self._pending_blob = body["content"]
            return 201, {"sha": "blob-1"}
        if method == "POST" and path.endswith("/git/trees"):
            return 201, {"sha": "tree-1"}
        if method == "POST" and path.endswith("/git/commits"):
            assert body["parents"] == [], "initial cla-signatures commit must be an orphan"
            return 201, {"sha": "commit-1"}
        if method == "POST" and path.endswith("/git/refs"):
            self.branch_exists = True
            self.file_content = self._pending_blob
            self.file_sha = "sha-1"
            self.save_calls += 1
            return 201, {"ref": body["ref"]}
        if method == "PUT" and "/contents/" in path:
            assert body.get("sha") == self.file_sha, "update must pass optimistic blob sha"
            self.file_content = base64.b64decode(body["content"]).decode("utf-8")
            self.file_sha = f"sha-{self.save_calls + 1}"
            self.save_calls += 1
            return 200, {"content": {"sha": self.file_sha}}
        if method == "POST" and path.endswith("/comments"):
            comment = {"id": len(self.comments) + 1, "body": body["body"]}
            self.comments.append(comment)
            return 201, comment
        if method == "PATCH" and "/issues/comments/" in path:
            cid = int(path.rsplit("/", 1)[1])
            for comment in self.comments:
                if comment["id"] == cid:
                    comment["body"] = body["body"]
                    return 200, comment
            raise AssertionError(f"missing comment {cid}")
        if method == "POST" and "/statuses/" in path:
            self.statuses.append(body)
            return 201, body
        raise AssertionError(f"unexpected request: {method} {path}")


def self_test():
    # 1. Exact unquoted line matching
    assert matches_sign_phrase(SIGN_PHRASE)
    assert matches_sign_phrase(f"\n  {SIGN_PHRASE}  \n")
    assert not matches_sign_phrase(f"> {SIGN_PHRASE}")
    assert not matches_sign_phrase("I sign the CLA")

    # 2. Allowlisted PR passes silently
    pr_allow = {
        "number": 1,
        "state": "open",
        "user": {"login": "zlshames", "id": 1},
        "head": {"sha": "aaa111"},
    }
    fake = FakeGitHub(pr_allow, [{"sha": "c1", "author": {"login": "dependabot[bot]", "id": 2}}])
    rc = handle_event(fake, "o/r", "pull_request_target", {"pull_request": pr_allow})
    assert rc == 0 and not fake.comments and fake.statuses[-1]["state"] == "success"

    # 3. Unsigned PR fails, posts prompt, then contributor signs -> orphan branch + success
    pr = {
        "number": 42,
        "state": "open",
        "user": {"login": "alice", "id": 100},
        "head": {"sha": "bbb222"},
    }
    commits = [{"sha": "c1", "author": {"login": "alice", "id": 100}}]
    fake = FakeGitHub(pr, commits)
    rc = handle_event(fake, "o/r", "pull_request_target", {"pull_request": pr})
    assert rc == 1 and len(fake.comments) == 1 and "@alice" in fake.comments[0]["body"]
    assert fake.statuses[-1]["state"] == "failure"

    # Non-contributor comment is ignored (no spam commit to cla-signatures)
    spam_event = {
        "repository": {"id": 999},
        "issue": {"number": 42, "state": "open", "pull_request": {}},
        "comment": {
            "id": 500,
            "body": SIGN_PHRASE,
            "created_at": "2026-12-26T00:00:00Z",
            "user": {"login": "random", "id": 777, "type": "User"},
        },
    }
    rc = handle_event(fake, "o/r", "issue_comment", spam_event)
    assert rc == 0 and fake.save_calls == 0 and not fake.branch_exists

    # Actual contributor signs -> creates orphan branch and flips status to success
    sign_event = {
        "repository": {"id": 999},
        "issue": {"number": 42, "state": "open", "pull_request": {}},
        "comment": {
            "id": 501,
            "body": SIGN_PHRASE,
            "created_at": "2026-12-26T00:01:00Z",
            "user": {"login": "alice", "id": 100, "type": "User"},
        },
    }
    rc = handle_event(fake, "o/r", "issue_comment", sign_event)
    assert rc == 0 and fake.branch_exists and fake.save_calls == 1
    assert fake.statuses[-1]["state"] == "success"
    assert "All contributors have signed" in fake.comments[0]["body"]

    # 4. Renamed contributor still matches by numeric GitHub user ID
    pr_renamed = {
        "number": 43,
        "state": "open",
        "user": {"login": "alice-renamed", "id": 100},
        "head": {"sha": "ccc333"},
    }
    fake.pr = pr_renamed
    fake.commits = [{"sha": "c2", "author": {"login": "alice-renamed", "id": 100}}]
    rc = handle_event(fake, "o/r", "pull_request_target", {"pull_request": pr_renamed})
    assert rc == 0 and fake.statuses[-1]["state"] == "success"

    # 5. Multi-author PR updates existing cla.json via blob SHA
    pr_multi = {
        "number": 44,
        "state": "open",
        "user": {"login": "alice", "id": 100},
        "head": {"sha": "ddd444"},
    }
    fake.pr = pr_multi
    fake.commits = [
        {"sha": "c3", "author": {"login": "alice", "id": 100}},
        {"sha": "c4", "author": {"login": "bob", "id": 200}},
    ]
    rc = handle_event(fake, "o/r", "pull_request_target", {"pull_request": pr_multi})
    assert rc == 1 and fake.statuses[-1]["state"] == "failure"
    sign_bob = {
        "repository": {"id": 999},
        "issue": {"number": 44, "state": "open", "pull_request": {}},
        "comment": {
            "id": 502,
            "body": SIGN_PHRASE,
            "created_at": "2026-12-26T00:02:00Z",
            "user": {"login": "bob", "id": 200, "type": "User"},
        },
    }
    rc = handle_event(fake, "o/r", "issue_comment", sign_bob)
    assert rc == 0 and fake.save_calls == 2 and fake.statuses[-1]["state"] == "success"

    # 6. Unlinked commit email fails without leaking an email address
    pr_unlinked = {
        "number": 45,
        "state": "open",
        "user": {"login": "alice", "id": 100},
        "head": {"sha": "eee555"},
    }
    fake_unlinked = FakeGitHub(
        pr_unlinked,
        [{"sha": "1234567890", "author": None, "commit": {"author": {"email": "priv@example.com"}}}],
    )
    fake_unlinked.file_content = fake.file_content
    fake_unlinked.file_sha = fake.file_sha
    rc = handle_event(fake_unlinked, "o/r", "pull_request_target", {"pull_request": pr_unlinked})
    assert rc == 1 and "1234567" in fake_unlinked.comments[0]["body"]
    assert "priv@example.com" not in fake_unlinked.comments[0]["body"]

    print("cla self-test: passed (6 scenarios)")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true", help="run in-memory unit tests")
    args = parser.parse_args()
    if args.self_test:
        return self_test()

    token = os.environ.get("GITHUB_TOKEN")
    repo = os.environ.get("GITHUB_REPOSITORY")
    event_name = os.environ.get("GITHUB_EVENT_NAME")
    event_path = os.environ.get("GITHUB_EVENT_PATH")
    api_url = os.environ.get("GITHUB_API_URL", "https://api.github.com")
    if not all([token, repo, event_name, event_path]):
        print("error: GITHUB_TOKEN, GITHUB_REPOSITORY, GITHUB_EVENT_NAME and GITHUB_EVENT_PATH "
              "are required.", file=sys.stderr)
        return 2
    with open(event_path, encoding="utf-8") as handle:
        event = json.load(handle)
    client = GitHubClient(token, api_url=api_url)
    return handle_event(client, repo, event_name, event)


if __name__ == "__main__":
    sys.exit(main())
